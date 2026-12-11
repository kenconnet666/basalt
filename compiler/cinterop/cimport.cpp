// 读 C 头文件（syntax.md 第 17.1、17.2 节）：进程内的 clang 读模块写的头文件，把声明翻成一段 basalt 源码，之后和别的模块一样检查、生成
// （照 Zig 的 translate-c，第一版 basalt-llvm 也是这么做的；不另造一套“C 声明”的内部表示）。自己定的：
// - 只翻模块写的那几个头文件里的声明；它们用到的别处的类型：常见的 typedef（size_t、int32_t……）认出来，结构体跟着翻（没有定义的是空结构体）
// - 整数按 clang 算的大小和符号对上（long 在 Windows 是 32 位、Linux 是 64 位），char 当 u8；指针 → ?*T（C 的指针可能为空），
//   char * → ?[*]u8、void * → ?*anyopaque、函数指针 → ?*fn (…) R；数组 → [N]T
// - 结构体：布局和按顺序排的自然布局一样的照字段翻；不一样的（#pragma pack、alignas、位域）和联合翻成大小、对齐都对的一块（看不到字段）；
//   只有前置声明的是空结构体（只当指针用）
// - 枚举类型是整数类型的别名，枚举常量是同名的编译期常量（C 里它们就是整数，常拿来按位或）
// - 对象式的宏：让 clang 求值（static const __auto_type __bs_m_X = (X);），整数、浮点、字符串的成了常量，别的不翻
// - static inline 函数：生成一个 C 包装（__bs_w_名字，weak），编进程序；basalt 调包装
// - 布局不自然的结构体（packed、aligned、位域）和联合：大小对齐对的一块，字段经 C 包装读写（x() / set_x(v)，偏移和位域由 clang 算）
// - strip_prefix 去掉 basalt 这边名字的前缀，链接用的名字照旧（@link_name）；和 basalt 的关键字、基本类型名撞的后面加 _
// - 翻不了的（va_list、long double、_Complex、函数式的宏……）跳过，写在生成的源码末尾（名字 + 原因）
#include "cinterop/cinterop.h"
#include "syntax/token.h"

#include <clang/AST/ASTConsumer.h>
#include <clang/AST/ASTContext.h>
#include <clang/AST/Decl.h>
#include <clang/AST/RecordLayout.h>
#include <clang/Frontend/CompilerInstance.h>
#include <clang/Lex/MacroInfo.h>
#include <clang/Lex/Preprocessor.h>
#include <llvm/Support/Path.h>

#include <algorithm>
#include <cctype>
#include <functional>
#include <map>
#include <set>

namespace bs {

namespace {

using llvm::cast;
using llvm::dyn_cast;
using llvm::isa;

// basalt 的关键字和基本类型的名字：C 的名字撞上时后面加 _
bool reserved(llvm::StringRef s) {
    static const std::set<std::string> words = {
#define X(kind, text) text,
        BS_KEYWORDS(X)
#undef X
            "void", "noreturn", "bool", "usize", "isize", "f32", "f64", "type", "anyerror", "anyopaque", "_"};
    if (words.count(s.str())) return true;
    if (s.size() >= 2 && (s[0] == 'u' || s[0] == 'i') && llvm::all_of(s.drop_front(), [](char c) { return c >= '0' && c <= '9'; })) return true;
    return false;
}

// 常见的 typedef（别的头文件里定义的）→ basalt 的类型
const char *known_typedef(llvm::StringRef n) {
    static const std::map<std::string, const char *> m = {
        {"size_t", "usize"},     {"ssize_t", "isize"},   {"ptrdiff_t", "isize"}, {"intptr_t", "isize"}, {"uintptr_t", "usize"},
        {"int8_t", "i8"},        {"int16_t", "i16"},    {"int32_t", "i32"},     {"int64_t", "i64"},    {"uint8_t", "u8"},
        {"uint16_t", "u16"},     {"uint32_t", "u32"},   {"uint64_t", "u64"},    {"intmax_t", "i64"},   {"uintmax_t", "u64"},
    };
    auto it = m.find(n.str());
    return it == m.end() ? nullptr : it->second;
}

// 字符串常量写成 basalt 的字面量；有不好写的字节时给空（不翻这个宏）
bool string_lit(llvm::StringRef s, std::string &out) {
    out = "\"";
    for (unsigned char c : s) {
        if (c == '"' || c == '\\') out += '\\', out += (char)c;
        else if (c == '\n') out += "\\n";
        else if (c == '\t') out += "\\t";
        else if (c >= 0x20 && c < 0x7f) out += (char)c;
        else return false;
    }
    out += "\"";
    return true;
}

struct Setup {
    std::vector<std::string> headers;      // 模块写的头文件（和 #include 里的写法一样）
    std::vector<std::string> strip_prefix; // 去掉 basalt 这边名字的前缀
};

// 一趟翻译：声明 → basalt 的源码（每条一行或几行，模块级的声明和顺序无关）
class Translator {
public:
    Translator(clang::ASTContext &ctx, const Setup &s, CImport &out) : ctx_(ctx), s_(s), out_(out) {}

    void run() {
        for (clang::Decl *d : ctx_.getTranslationUnitDecl()->decls()) top(d);
        out_.source += extern_fns_; // 字段的 C 包装（不 pub，只给结构体的方法调）
    }
    bool in_module(clang::SourceLocation loc) const {
        if (loc.isInvalid()) return false;
        const clang::SourceManager &sm = ctx_.getSourceManager();
        std::string f = sm.getFilename(sm.getExpansionLoc(loc)).str();
        std::replace(f.begin(), f.end(), '\\', '/');
        for (std::string h : s_.headers) {
            std::replace(h.begin(), h.end(), '\\', '/');
            if (f == h || llvm::StringRef(f).ends_with("/" + h)) return true;
        }
        return false;
    }
    // basalt 这边的名字：去掉 strip_prefix（剩下的不是合法的名字时不去），撞上关键字时加 _
    std::string name_of(llvm::StringRef c) const {
        std::string n = c.str();
        for (const std::string &p : s_.strip_prefix)
            if (c.starts_with(p) && c.size() > p.size() && !std::isdigit((unsigned char)c[p.size()])) {
                n = c.drop_front(p.size()).str();
                break;
            }
        if (reserved(n)) n += "_";
        return n;
    }
    // 名字只能用一次：用过了给 false
    bool claim(const std::string &n) { return used_.insert(n).second; }
    const std::set<std::string> &used() const { return used_; }
    void skip(llvm::StringRef name, const std::string &why) { out_.skipped.push_back(name.str() + ": " + why); }
    void emit(const std::string &text) { out_.source += text + "\n"; }

    // C 的类型 → basalt 的写法；翻不了给空、why 说原因
    std::string type(clang::QualType qt, std::string &why) {
        if (qt.isNull()) {
            why = "unknown type";
            return "";
        }
        const clang::Type *t = qt.getTypePtr();
        if (auto *tt = dyn_cast<clang::TypedefType>(t)) {
            const clang::TypedefNameDecl *td = tt->getDecl();
            llvm::StringRef n = td->getName();
            if (const char *k = known_typedef(n)) return k;
            if (n == "va_list" || n == "__builtin_va_list" || n == "__gnuc_va_list") {
                why = "va_list can't be passed from basalt";
                return "";
            }
            if (in_module(td->getLocation())) {
                std::string a = typedef_decl(td);
                if (!a.empty()) return a;
            }
            return type(td->getUnderlyingType(), why);
        }
        if (auto *bt = dyn_cast<clang::BuiltinType>(t)) return builtin(bt, why);
        if (auto *pt = dyn_cast<clang::PointerType>(t)) {
            clang::QualType pe = pt->getPointeeType();
            std::string c = pe.isConstQualified() ? "const " : "";
            const clang::Type *pc = pe.getCanonicalType().getTypePtr();
            if (pc->isVoidType()) return "?*" + c + "anyopaque";
            if (auto *b = dyn_cast<clang::BuiltinType>(pc); b && (b->getKind() == clang::BuiltinType::Char_S || b->getKind() == clang::BuiltinType::Char_U ||
                                                                   b->getKind() == clang::BuiltinType::SChar || b->getKind() == clang::BuiltinType::UChar)) {
                // const char * 是 C 的字符串（以 0 结尾）；不带 const 的和 signed / unsigned char 的多半是缓冲区
                bool plain = b->getKind() == clang::BuiltinType::Char_S || b->getKind() == clang::BuiltinType::Char_U;
                return std::string(plain && !c.empty() ? "?[*:0]" : "?[*]") + c + "u8";
            }
            if (auto *fp = dyn_cast<clang::FunctionProtoType>(pc)) return fn_ptr(fp, why);
            if (isa<clang::FunctionType>(pc)) {
                why = "a function pointer without a prototype";
                return "";
            }
            std::string e = type(pe, why);
            return e.empty() ? "" : "?*" + c + e;
        }
        if (auto *at = dyn_cast<clang::ConstantArrayType>(t)) {
            std::string e = type(at->getElementType(), why);
            return e.empty() ? "" : "[" + std::to_string(at->getZExtSize()) + "]" + e;
        }
        if (auto *at = dyn_cast<clang::IncompleteArrayType>(t)) {
            std::string e = type(at->getElementType(), why);
            return e.empty() ? "" : "?[*]" + e;
        }
        if (auto *rt = dyn_cast<clang::RecordType>(t)) return record(rt->getDecl());
        if (auto *et = dyn_cast<clang::EnumType>(t)) {
            const clang::EnumDecl *ed = et->getDecl();
            if (in_module(ed->getLocation())) {
                std::string n = enum_decl(ed);
                if (!n.empty()) return n;
            }
            return type(ed->getIntegerType(), why);
        }
        if (clang::QualType d = qt.getSingleStepDesugaredType(ctx_); d != qt) return type(d, why); // 括号、属性、typeof 这类外壳
        why = std::string("C type '") + qt.getAsString() + "' has no basalt type";
        return "";
    }

    std::string builtin(const clang::BuiltinType *bt, std::string &why) {
        using K = clang::BuiltinType::Kind;
        uint64_t bits = ctx_.getTypeSize(bt);
        switch (bt->getKind()) {
        case K::Void: return "void";
        case K::Bool: return "bool";
        case K::Char_S: case K::Char_U: case K::UChar: return "u8";
        case K::SChar: return "i8";
        case K::Float: return "f32";
        case K::Double: return "f64";
        case K::LongDouble: case K::Float16: case K::Float128: case K::BFloat16: case K::Half:
            why = "'" + std::string(bt->getName(ctx_.getPrintingPolicy())) + "' has no basalt type";
            return "";
        default: break;
        }
        if (bt->isInteger()) return std::string(bt->isSignedInteger() ? "i" : "u") + std::to_string(bits);
        why = "'" + std::string(bt->getName(ctx_.getPrintingPolicy())) + "' has no basalt type";
        return "";
    }

    std::string fn_ptr(const clang::FunctionProtoType *fp, std::string &why) {
        if (fp->isVariadic()) {
            why = "a pointer to a variadic function";
            return "";
        }
        std::string s = "?*fn (";
        for (unsigned i = 0; i < fp->getNumParams(); i++) {
            std::string p = type(fp->getParamType(i), why);
            if (p.empty()) return "";
            s += (i ? ", " : "") + p;
        }
        std::string r = type(fp->getReturnType(), why);
        return r.empty() ? "" : s + ") " + r;
    }

    // 结构体 / 联合：第一次用到时定义，给出它在 basalt 里的名字
    std::string record(const clang::RecordDecl *rd) {
        const auto *key = cast<clang::RecordDecl>(rd->getCanonicalDecl());
        if (auto it = records_.find(key); it != records_.end()) return it->second;
        if (const clang::RecordDecl *def = rd->getDefinition()) rd = def;
        std::string cname = rd->getName().str();
        if (cname.empty())
            if (const clang::TypedefNameDecl *td = rd->getTypedefNameForAnonDecl()) cname = td->getName().str();
        std::string name = cname.empty() ? "anon_" + std::to_string(++anon_) : name_of(cname);
        if (!claim(name)) { // C 里标签和普通的名字是两个名字空间（struct stat 和 stat()）
            name = (rd->isUnion() ? "union_" : "struct_") + name;
            while (!claim(name)) name += "_";
        }
        records_[key] = name; // 先登记：字段里的指针指回它自己
        if (!rd->getDefinition()) {
            emit("pub const " + name + " = struct {};"); // 只有前置声明：只当指针用
            return name;
        }
        const clang::ASTRecordLayout &lay = ctx_.getASTRecordLayout(rd);
        uint64_t size = (uint64_t)lay.getSize().getQuantity(), align = (uint64_t)lay.getAlignment().getQuantity();
        struct Field {
            const clang::FieldDecl *decl;
            std::string name, type; // basalt 里的名字、类型（翻不了是空）
        };
        std::vector<Field> fields;
        std::string why;
        bool natural = !rd->isUnion();
        uint64_t at = 0, max_align = 1;
        for (const clang::FieldDecl *f : rd->fields()) {
            std::string fname = f->getName().str();
            if (reserved(fname)) fname += "_";
            std::string ft = fname.empty() ? "" : type(f->getType(), why);
            fields.push_back({f, fname, ft});
            if (!natural) continue;
            if (f->isBitField() || ft.empty()) {
                natural = false;
                continue;
            }
            clang::TypeInfo ti = ctx_.getTypeInfo(f->getType());
            uint64_t fa = std::max<uint64_t>(1, ti.Align / 8), fs = ti.Width / 8;
            at = (at + fa - 1) / fa * fa;
            if (at * 8 != lay.getFieldOffset(f->getFieldIndex())) natural = false;
            at += fs;
            max_align = std::max(max_align, fa);
        }
        at = (at + max_align - 1) / max_align * max_align;
        if (natural && (at != size || max_align != align)) natural = false;
        if (natural) {
            std::string body;
            for (const Field &f : fields) body += " " + f.name + ": " + f.type + ",";
            if (!body.empty()) body.back() = ' ';
            emit("pub const " + name + " = struct {" + body + "};");
            return name;
        }
        // 布局不自然的（packed、aligned、位域、联合）：大小、对齐都对的一块，字段经 C 包装读写（x() / set_x(v)）：偏移、位域由 clang 算，
        // 这边不重新推布局；按值进出 C 函数时也经 C 包装（by_value_unsafe）
        blobs_.insert(key);
        const char *unit = align >= 16 ? "u128" : align >= 8 ? "u64" : align >= 4 ? "u32" : align >= 2 ? "u16" : "u8";
        uint64_t ua = align >= 16 ? 16 : align >= 8 ? 8 : align >= 4 ? 4 : align >= 2 ? 2 : 1;
        std::string body = " _opaque: [" + std::to_string(size / ua) + "]" + unit + ",";
        std::string ctype = !rd->getName().empty() ? std::string(rd->isUnion() ? "union " : "struct ") + rd->getName().str()
                            : rd->getTypedefNameForAnonDecl()   ? rd->getTypedefNameForAnonDecl()->getName().str()
                                                                : "";
        std::string skipped;
        std::set<std::string> methods;
        for (const Field &f : fields) {
            if (f.name.empty()) continue; // 匿名的嵌套结构体 / 联合
            if (f.type.empty() || ctype.empty() || f.decl->getType()->isArrayType() || !methods.insert(f.name).second || !methods.insert("set_" + f.name).second) {
                skipped += (skipped.empty() ? "" : ", ") + f.name;
                continue;
            }
            std::string cfield = f.decl->getName().str(), stem = cname.empty() ? name : cname;
            std::string get = "__bs_get_" + stem + "_" + cfield, set = "__bs_set_" + stem + "_" + cfield;
            clang::QualType ft = f.decl->getType();
            std::string gdecl, vdecl;
            llvm::raw_string_ostream gs(gdecl), vs(vdecl);
            ft.getUnqualifiedType().print(gs, ctx_.getPrintingPolicy(), get + "(const " + ctype + " *p)");
            out_.wrappers += "__attribute__((weak)) " + gdecl + " { return p->" + cfield + "; }\n";
            body += "\n    pub fn " + f.name + "(self: *const " + name + ") " + f.type + " { return " + get + "(self); }";
            extern_fns_ += "extern fn " + get + "(p: *const " + name + ") " + f.type + ";\n";
            if (ft.isConstQualified()) continue;
            ft.getUnqualifiedType().print(vs, ctx_.getPrintingPolicy(), "v");
            out_.wrappers += "__attribute__((weak)) void " + set + "(" + ctype + " *p, " + vdecl + ") { p->" + cfield + " = v; }\n";
            body += "\n    pub fn set_" + f.name + "(self: *" + name + ", v: " + f.type + ") void { " + set + "(self, v); }";
            extern_fns_ += "extern fn " + set + "(p: *" + name + ", v: " + f.type + ") void;\n";
        }
        std::string note = std::string(" // ") + (rd->isUnion() ? "a union" : "its layout isn't the plain C one (packed, aligned or bit fields)") +
                           ": fields are read and written through C (x() / set_x(v))" + (skipped.empty() ? "" : "; not accessible: " + skipped);
        emit("pub const " + name + " = struct {" + body + (body.back() == ',' ? " };" : "\n};") + note);
        return name;
    }

    // typedef：结构体 / 枚举没有自己名字时它们就用这个名字；别的是类型的别名。给出 basalt 里的名字（翻不了给空）
    std::string typedef_decl(const clang::TypedefNameDecl *td) {
        td = td->getCanonicalDecl();
        if (auto it = typedefs_.find(td); it != typedefs_.end()) return it->second;
        typedefs_[td] = ""; // 翻的过程中又用到自己：先当翻不了
        clang::QualType u = td->getUnderlyingType();
        const clang::Type *ut = u.getCanonicalType().getTypePtr();
        std::string name = name_of(td->getName());
        if (auto *rt = dyn_cast<clang::RecordType>(ut)) { // typedef struct { … } Foo; / typedef struct Foo Foo;
            std::string r = record(rt->getDecl());
            if (r == name) return typedefs_[td] = name;
        }
        if (auto *et = dyn_cast<clang::EnumType>(ut); et && et->getDecl()->getName().empty() && in_module(et->getDecl()->getLocation())) {
            std::string e = enum_decl(et->getDecl(), td);
            if (!e.empty()) return typedefs_[td] = e;
        }
        if (isa<clang::FunctionType>(ut)) { // typedef int cb(int);：只有指向它的指针有用，用到的地方照函数类型翻
            skip(td->getName(), "a function type (its pointers are translated where they're used)");
            return "";
        }
        std::string why;
        std::string t = type(u, why);
        if (t.empty()) {
            skip(td->getName(), why);
            return "";
        }
        if (t == name) return typedefs_[td] = name;
        if (!claim(name)) {
            skip(td->getName(), "the name '" + name + "' is taken");
            return "";
        }
        emit("pub const " + name + " = " + t + ";");
        return typedefs_[td] = name;
    }

    // 枚举：类型是整数的别名，常量是同名的编译期常量；给出类型的名字（匿名的给底下的整数类型）
    std::string enum_decl(const clang::EnumDecl *ed, const clang::TypedefNameDecl *named = nullptr) {
        if (const clang::EnumDecl *def = ed->getDefinition()) ed = def;
        if (auto it = enums_.find(ed); it != enums_.end()) return it->second;
        std::string why;
        std::string it_ = type(ed->getIntegerType(), why);
        if (it_.empty()) it_ = "i32";
        std::string cname = named ? named->getName().str() : ed->getName().str();
        std::string name = it_;
        if (!cname.empty()) {
            name = name_of(cname);
            if (!claim(name)) name = "enum_" + name;
            claim(name);
            emit("pub const " + name + " = " + it_ + ";");
        }
        enums_[ed] = name;
        for (const clang::EnumConstantDecl *c : ed->enumerators()) {
            std::string cn = name_of(c->getName());
            if (!claim(cn)) {
                skip(c->getName(), "the name '" + cn + "' is taken");
                continue;
            }
            emit("pub const " + cn + ": " + name + " = " + llvm::toString(c->getInitVal(), 10) + ";");
        }
        return name;
    }

    // 按值传时调用约定照我们这边的翻译算会不对的类型：翻成一块的结构体 / 联合，和含着它们的（SysV 按字段分类：
    // packed 里没对齐的字段让整个走栈、只有浮点的走 SSE，一块字节的分类不一样）
    bool by_value_unsafe(clang::QualType qt) {
        const clang::Type *t = qt.getCanonicalType().getTypePtr();
        if (auto *at = dyn_cast<clang::ConstantArrayType>(t)) return by_value_unsafe(at->getElementType());
        auto *rt = dyn_cast<clang::RecordType>(t);
        if (!rt) return false;
        const clang::RecordDecl *rd = rt->getDecl()->getDefinition();
        if (!rd) return false;
        if (blobs_.count(cast<clang::RecordDecl>(rd->getCanonicalDecl()))) return true;
        for (const clang::FieldDecl *f : rd->fields())
            if (by_value_unsafe(f->getType())) return true;
        return false;
    }

    void function(const clang::FunctionDecl *fd) {
        fd = fd->getFirstDecl();
        if (!fns_.insert(fd).second) return;
        const clang::FunctionDecl *def = fd->getDefinition();
        bool inline_def = def && (def->isInlined() || def->getStorageClass() == clang::SC_Static); // static inline → C 包装
        if (!inline_def && fd->getStorageClass() == clang::SC_Static) {
            skip(fd->getName(), "a static function without a body");
            return;
        }
        auto *fp = fd->getType()->getAs<clang::FunctionProtoType>();
        if (!fp) {
            skip(fd->getName(), "a function without a prototype");
            return;
        }
        std::string why, ret = type(fd->getReturnType(), why);
        if (ret.empty()) {
            skip(fd->getName(), why);
            return;
        }
        struct P {
            std::string name, type;
            bool by_ptr; // 经 C 包装按指针传（by_value_unsafe）
        };
        std::vector<P> ps;
        std::set<std::string> pnames;
        for (unsigned i = 0; i < fd->getNumParams(); i++) {
            const clang::ParmVarDecl *p = fd->getParamDecl(i);
            std::string t = type(p->getType(), why);
            if (t.empty()) {
                skip(fd->getName(), why);
                return;
            }
            std::string pn = p->getName().empty() ? "p" + std::to_string(i) : p->getName().str();
            if (reserved(pn)) pn += "_";
            while (!pnames.insert(pn).second) pn += "_";
            ps.push_back({pn, t, by_value_unsafe(p->getType())});
        }
        bool ret_by_ptr = by_value_unsafe(fd->getReturnType());
        bool by_ptr = ret_by_ptr || llvm::any_of(ps, [](const P &p) { return p.by_ptr; });
        if ((inline_def || by_ptr) && fp->isVariadic()) {
            skip(fd->getName(), inline_def ? "a variadic inline function" : "a variadic function passing a packed / aligned struct by value");
            return;
        }
        std::string name = name_of(fd->getName());
        if (!claim(name)) {
            skip(fd->getName(), "the name '" + name + "' is taken");
            return;
        }
        std::string cname = fd->getName().str();
        if (!inline_def && !by_ptr) { // 直接调
            std::string params;
            for (size_t i = 0; i < ps.size(); i++) params += (i ? ", " : "") + ps[i].name + ": " + ps[i].type;
            if (fp->isVariadic()) params += ps.empty() ? "..." : ", ...";
            emit((cname != name ? "@link_name(\"" + cname + "\") " : "") + "pub extern fn " + name + "(" + params + ") " + ret + ";");
            return;
        }
        // C 包装（weak：两个包读同一个头文件时各有一份，链接时留一份）：static inline 的给它一个外部的名字（__bs_w_）；
        // 按值传布局不自然的结构体的，包装按指针收、由 clang 照真的声明按值转交（__bs_v_），basalt 这边再包一层按值的签名
        std::string sym = (by_ptr ? "__bs_v_" : "__bs_w_") + cname;
        auto cprint = [&](clang::QualType t, const std::string &id) {
            std::string s;
            llvm::raw_string_ostream os(s);
            t.print(os, ctx_.getPrintingPolicy(), id);
            return s;
        };
        std::string cparams, cargs, xparams, xargs, pre;
        if (ret_by_ptr) cparams = cprint(ctx_.getPointerType(fd->getReturnType().getUnqualifiedType()), "out");
        if (ret_by_ptr) xparams = "out: *" + ret, xargs = "&out";
        for (unsigned i = 0; i < ps.size(); i++) {
            clang::QualType pt = fd->getParamDecl(i)->getType();
            std::string a = "a" + std::to_string(i), sep = cparams.empty() ? "" : ", ", xsep = xparams.empty() ? "" : ", ";
            if (ps[i].by_ptr) {
                cparams += sep + cprint(ctx_.getPointerType(pt.getUnqualifiedType().withConst()), a);
                cargs += (i ? ", *" : "*") + a;
                xparams += xsep + ps[i].name + ": *const " + ps[i].type;
                pre += " var v" + std::to_string(i) + " = " + ps[i].name + ";";
                xargs += xsep + "&v" + std::to_string(i);
            } else {
                cparams += sep + cprint(pt, a);
                cargs += (i ? ", " : "") + a;
                xparams += xsep + ps[i].name + ": " + ps[i].type;
                xargs += xsep + ps[i].name;
            }
        }
        bool void_ret = fd->getReturnType()->isVoidType();
        std::string call = cname + "(" + cargs + ")";
        std::string cbody = ret_by_ptr ? "*out = " + call + ";" : (void_ret ? "" : "return ") + call + ";";
        std::string crt = ret_by_ptr ? "void " + sym + "(" + cparams + ")" : cprint(fd->getReturnType(), sym + "(" + (cparams.empty() ? std::string("void") : cparams) + ")");
        out_.wrappers += "__attribute__((weak)) " + crt + " { " + cbody + " }\n";
        if (!by_ptr) { // static inline：包装的签名和原来的一样
            emit("@link_name(\"" + sym + "\") pub extern fn " + name + "(" + xparams + ") " + ret + ";");
            return;
        }
        extern_fns_ += "extern fn " + sym + "(" + xparams + ") " + (ret_by_ptr ? "void" : ret) + ";\n";
        std::string params;
        for (size_t i = 0; i < ps.size(); i++) params += (i ? ", " : "") + ps[i].name + ": " + ps[i].type;
        std::string body = ret_by_ptr ? pre + " var out: " + ret + " = undefined; " + sym + "(" + xargs + "); return out;"
                                      : pre + " " + (void_ret ? "" : "return ") + sym + "(" + xargs + ");";
        emit("pub fn " + name + "(" + params + ") " + ret + " {" + body + " }");
    }

    void variable(const clang::VarDecl *vd) {
        vd = vd->getFirstDecl();
        if (!vars_.insert(vd).second) return;
        if (vd->getTLSKind() != clang::VarDecl::TLS_None) {
            skip(vd->getName(), "a thread-local variable");
            return;
        }
        if (vd->getStorageClass() == clang::SC_Static) {
            skip(vd->getName(), "a static variable (each C file has its own)");
            return;
        }
        std::string why;
        std::string t = type(vd->getType(), why);
        if (t.empty()) {
            skip(vd->getName(), why);
            return;
        }
        std::string name = name_of(vd->getName());
        if (!claim(name)) {
            skip(vd->getName(), "the name '" + name + "' is taken");
            return;
        }
        std::string attr = vd->getName() != name ? "@link_name(\"" + vd->getName().str() + "\") " : "";
        emit(attr + "pub extern var " + name + ": " + t + ";");
    }

    void top(clang::Decl *d) {
        if (auto *ls = dyn_cast<clang::LinkageSpecDecl>(d)) { // extern "C" { … }
            for (clang::Decl *x : ls->decls()) top(x);
            return;
        }
        if (!in_module(d->getLocation())) return;
        if (auto *fd = dyn_cast<clang::FunctionDecl>(d)) function(fd);
        else if (auto *vd = dyn_cast<clang::VarDecl>(d)) variable(vd);
        else if (auto *td = dyn_cast<clang::TypedefNameDecl>(d)) typedef_decl(td);
        else if (auto *rd = dyn_cast<clang::RecordDecl>(d); rd && !rd->getName().empty()) record(rd);
        else if (auto *ed = dyn_cast<clang::EnumDecl>(d); ed && !(ed->getName().empty() && ed->getTypedefNameForAnonDecl())) enum_decl(ed); // typedef enum { … } X; 留给 typedef，类型用它的名字
    }

private:
    clang::ASTContext &ctx_;
    const Setup &s_;
    CImport &out_;
    std::set<std::string> used_;
    std::map<const clang::RecordDecl *, std::string> records_;
    std::map<const clang::TypedefNameDecl *, std::string> typedefs_;
    std::map<const clang::EnumDecl *, std::string> enums_;
    std::set<const clang::FunctionDecl *> fns_;
    std::set<const clang::VarDecl *> vars_;
    std::string extern_fns_; // 字段读写、按指针转交的 C 包装的声明（不 pub）
    std::set<const clang::RecordDecl *> blobs_; // 翻成一块的结构体 / 联合
    unsigned anon_ = 0;
};

// 第一趟：翻声明，记下模块头文件里的对象式宏（第二趟让 clang 求值）
class DeclConsumer : public clang::ASTConsumer {
public:
    DeclConsumer(clang::CompilerInstance &ci, const Setup &s, CImport &out, std::vector<std::string> &macros, std::set<std::string> &used)
        : ci_(ci), s_(s), out_(out), macros_(macros), used_(used) {}
    void HandleTranslationUnit(clang::ASTContext &ctx) override {
        Translator t(ctx, s_, out_);
        t.run();
        clang::Preprocessor &pp = ci_.getPreprocessor();
        for (const auto &m : pp.macros()) {
            const clang::MacroInfo *mi = pp.getMacroInfo(m.first);
            if (!mi || mi->isBuiltinMacro() || mi->getNumTokens() == 0 || !t.in_module(mi->getDefinitionLoc())) continue;
            llvm::StringRef n = m.first->getName();
            if (n.starts_with("__")) continue;
            if (mi->isFunctionLike()) {
                t.skip(n, "a function-like macro");
                continue;
            }
            macros_.push_back(n.str());
        }
        std::sort(macros_.begin(), macros_.end());
        used_ = t.used();
    }

private:
    clang::CompilerInstance &ci_;
    const Setup &s_;
    CImport &out_;
    std::vector<std::string> &macros_;
    std::set<std::string> &used_;
};

// 第二趟：每个宏一个 static const __auto_type __bs_m_X = (X);，算得出的（整数、浮点、字符串）成了常量；算不出的跳过
class MacroConsumer : public clang::ASTConsumer {
public:
    MacroConsumer(const Setup &s, CImport &out, std::set<std::string> &used) : s_(s), out_(out), used_(used) {}
    void HandleTranslationUnit(clang::ASTContext &ctx) override {
        CImport scratch;
        Translator t(ctx, s_, scratch);
        for (clang::Decl *d : ctx.getTranslationUnitDecl()->decls()) {
            auto *vd = dyn_cast<clang::VarDecl>(d);
            if (!vd || !vd->getName().starts_with("__bs_m_")) continue;
            std::string cname = vd->getName().drop_front(7).str();
            std::string name = t.name_of(cname);
            if (used_.count(name)) continue; // 和翻过的声明同名（#define open sqlite3_open 这类别名）
            const clang::Expr *init = vd->getInit();
            if (vd->isInvalidDecl() || !init) {
                out_.skipped.push_back(cname + ": a macro that isn't a constant");
                continue;
            }
            std::string line;
            if (auto *sl = dyn_cast<clang::StringLiteral>(init->IgnoreParenImpCasts())) {
                std::string lit;
                if (sl->getCharByteWidth() == 1 && string_lit(sl->getBytes(), lit)) line = "pub const " + name + " = " + lit + ";";
            } else if (const clang::APValue *v = vd->evaluateValue()) {
                std::string why;
                std::string ty = t.type(vd->getType(), why);
                if (v->isInt() && !ty.empty()) {
                    line = "pub const " + name + ": " + ty + " = " + llvm::toString(v->getInt(), 10) + ";";
                } else if (v->isFloat() && (ty == "f32" || ty == "f64")) {
                    char buf[40];
                    snprintf(buf, sizeof buf, "%.17g", v->getFloat().convertToDouble());
                    std::string f = buf;
                    if (f.find_first_of(".eEn") == std::string::npos) f += ".0";
                    if (f.find_first_of("ni") == std::string::npos) line = "pub const " + name + ": " + ty + " = " + f + ";";
                }
            }
            if (line.empty()) {
                out_.skipped.push_back(cname + ": a macro that isn't a number or a string");
                continue;
            }
            used_.insert(name);
            out_.source += line + "\n";
        }
    }

private:
    const Setup &s_;
    CImport &out_;
    std::set<std::string> &used_;
};

// 前端动作：消费者由 make 造
class Action : public clang::ASTFrontendAction {
public:
    explicit Action(std::function<std::unique_ptr<clang::ASTConsumer>(clang::CompilerInstance &)> make) : make_(std::move(make)) {}
    std::unique_ptr<clang::ASTConsumer> CreateASTConsumer(clang::CompilerInstance &ci, llvm::StringRef) override { return make_(ci); }

private:
    std::function<std::unique_ptr<clang::ASTConsumer>(clang::CompilerInstance &)> make_;
};

} // namespace

bool import_c_module(const Toolchain &tc, const std::vector<std::string> &headers, const std::vector<std::string> &flags, const std::vector<std::string> &strip_prefix,
                     CImport &out, std::string *error, std::vector<std::string> *headers_read) {
    Setup s{headers, strip_prefix};
    std::string includes;
    for (const std::string &h : headers) includes += "#include \"" + h + "\"\n";
    std::vector<std::string> args = {std::string("--target=") + target_triple(), "-x", "c", "-std=gnu23", "-fms-extensions"};
    args.insert(args.end(), flags.begin(), flags.end());
    std::vector<std::string> macros;
    std::set<std::string> used;
    out.source = "// 读 C 头文件生成的（cinterop/cimport.cpp）：";
    for (const std::string &h : headers) out.source += " " + h;
    out.source += "\n";
    Action decls([&](clang::CompilerInstance &ci) { return std::make_unique<DeclConsumer>(ci, s, out, macros, used); });
    if (!run_clang(tc, args, "basalt-c-import.c", &includes, decls, nullptr, error, headers_read)) return false;
    if (!macros.empty()) {
        std::string probes = includes;
        for (const std::string &m : macros) probes += "static const __auto_type __bs_m_" + m + " = (" + m + ");\n";
        std::vector<std::string> quiet = args;
        quiet.push_back("-w");
        quiet.push_back("-ferror-limit=0");
        Action values([&](clang::CompilerInstance &) { return std::make_unique<MacroConsumer>(s, out, used); });
        std::string ignored;
        run_clang(tc, quiet, "basalt-c-macros.c", &probes, values, nullptr, &ignored); // 算不出的宏会报错，照样拿算得出的
    }
    if (!out.skipped.empty()) {
        out.source += "\n// 跳过的（要用就在包里写几行 C 包成对得上的函数，syntax.md 第 17.2 节）：\n";
        for (const std::string &x : out.skipped) out.source += "//   " + x + "\n";
    }
    return true;
}

} // namespace bs

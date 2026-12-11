// extern / export 的函数按 C 的调用约定传参（syntax.md 第 17 节）。做法（自己定的，spikes/cimport.h 验证过）：每个函数的签名翻成一条 C 原型
// （basalt 的结构体这些翻成同样内存布局的 C 结构体），整段交给进程内的 clang，用它的 CodeGen 算出每个参数、返回值怎么传（ABIArgInfo），
// 记成和 LLVMContext 无关的 hir::CPlan；生成时（emit_ir.cpp）照着拆参数。类型只管内存里的样子（大小、对齐、字段的种类），指针一律是 void *。
#include "cinterop/cinterop.h"

#include <clang/AST/ASTConsumer.h>
#include <clang/AST/ASTContext.h>
#include <clang/AST/Decl.h>
#include <clang/CodeGen/CGFunctionInfo.h>
#include <clang/CodeGen/CodeGenABITypes.h>
#include <clang/CodeGen/ModuleBuilder.h>
#include <clang/Frontend/CompilerInstance.h>
#include <clang/Frontend/MultiplexConsumer.h>
#include <llvm/ADT/StringExtras.h>
#include <llvm/IR/DerivedTypes.h>
#include <llvm/IR/LLVMContext.h>
#include <llvm/Support/xxhash.h>

#include <cctype>
#include <map>

namespace bs {

namespace {

using Kind = clang::CodeGen::ABIArgInfo::Kind;
using llvm::cast;
using llvm::dyn_cast;
using llvm::isa;

// basalt 的类型 → C 的写法（同 basalt 的内存布局，compiler.md 第 4 节）；结构体这些第一次用到时在 defs 里定义。
// 算调用约定时只管内存里的样子（指针一律 void *、字段叫 f0……）；readable 时是生成给人看的头文件（stdint 的名字、带类型的指针、
// 字段的原名、结构体按 basalt 的符号名起名，第 17.6 节）
class CTypes {
public:
    std::string defs;
    explicit CTypes(bool readable = false) : readable_(readable) {}

    // 参数 / 返回值的类型；C 里没有的给空，why 说原因
    std::string of(const Type *t, std::string &why) {
        if (auto it = named_.find(t); it != named_.end()) return it->second;
        if (readable_) {
            if (auto *pt = dyn_cast<PointerType>(t)) { // 带类型的指针（指向数组、函数、anyopaque 的写 void *）
                if (pt->zero_end && type_name(pt->elem) == "u8") return pt->is_const ? "const char *" : "char *"; // [*:0]const u8：C 的字符串（和读 C 头文件反过来）
                if (auto *ft = dyn_cast<FnType>(pt->elem)) {
                    std::string fp = fn_ptr(ft, why);
                    return fp.empty() ? fp : named_[t] = fp;
                }
                bool opaque = isa<ArrayType>(pt->elem) || type_name(pt->elem) == "anyopaque"; // 先看：不翻 anyopaque（会定义出一个空结构体）
                std::string ignored, e = opaque ? "" : of(pt->elem, ignored);
                if (e.empty() || e == "void") return pt->is_const ? "const void *" : "void *";
                return (pt->is_const ? "const " : "") + e + " *";
            }
            if (auto *o = dyn_cast<OptionalType>(t); o && o->is_pointer()) return of(o->elem, why);
            if (t->kind == TK::bool_) return "bool";
            if (t->kind == TK::error_set) return "bs_err";
            if (type_name(t) == "usize") return "size_t";
            if (type_name(t) == "isize") return "ptrdiff_t";
            if (auto *it = dyn_cast<IntType>(t); it && it->bits >= 8 && it->bits <= 64 && (it->bits & (it->bits - 1)) == 0)
                return std::string(it->is_signed ? "int" : "uint") + std::to_string(it->bits) + "_t";
            if (auto *et = dyn_cast<EnumType>(t)) { // 枚举：标签整数的 typedef
                std::string tag = of(et->tag, why);
                if (tag.empty()) return "";
                std::string name = c_type_name(et->alias.empty() ? et->name : et->alias);
                defs += guarded(name, "typedef " + tag + " " + name + ";\n");
                return named_[t] = name;
            }
        }
        switch (t->kind) {
        case TK::void_: case TK::noreturn: return "void";
        case TK::bool_: return "_Bool";
        case TK::pointer: return "void *";
        case TK::error_set: return "unsigned short"; // 错误的编号
        case TK::slice: return def(t, "void *ptr; unsigned long long len;");
        case TK::interface_: case TK::closure: return def(t, "void *a; void *b;"); // 两个指针
        case TK::array: why = "an array goes to C by pointer (pass '&a')"; return "";
        case TK::vector: { // clang 的 ext_vector_type：大小、对齐和 LLVM 的 <N x T> 一样（传法照 clang 算，SysV / Win64 各有各的）
            auto *vt = cast<VectorType>(t);
            if (vt->is_matrix()) {
                why = "#Matrix doesn't cross to C by value; pass a pointer to it (column-major elements)";
                return "";
            }
            if (vt->elem->kind == TK::bool_) {
                why = "a bool vector has no C type (clang packs bool vectors into bits); use #Vector(N, u8)";
                return "";
            }
            std::string e = of(vt->elem, why);
            if (e.empty()) return "";
            std::string name = "bs_vec" + std::to_string(vt->len) + "_" + type_name(vt->elem);
            defs += guarded(name, "typedef " + e + " " + name + " __attribute__((ext_vector_type(" + std::to_string(vt->len) + ")));\n");
            return named_[t] = name;
        }
        default: break;
        }
        if (auto *ft = dyn_cast<FloatType>(t)) {
            if (ft->bits == 32) return "float";
            if (ft->bits == 64) return "double";
            why = "f" + std::to_string(ft->bits) + " has no C type";
            return "";
        }
        if (IntType *it = int_repr(t)) { // 整数、枚举（标签的整数）
            const char *u = it->is_signed ? "" : "unsigned ";
            switch (it->bits) {
            case 8: return it->is_signed ? "signed char" : "unsigned char";
            case 16: return std::string(u) + "short";
            case 32: return std::string(u) + "int";
            case 64: return std::string(u) + "long long";
            case 128: return std::string(u) + "__int128";
            default: why = "a " + std::to_string(it->bits) + "-bit integer has no C type (C has 8, 16, 32, 64 and 128)"; return "";
            }
        }
        if (auto *o = dyn_cast<OptionalType>(t)) {
            if (o->is_pointer()) return "void *";
            std::string v = field(o->elem, "value", why);
            return v.empty() ? "" : def(t, v + "; unsigned char has;"); // 内存里的 { T, i8 }
        }
        if (auto *eu = dyn_cast<ErrorUnionType>(t)) {
            if (eu->payload->kind == TK::void_) return "unsigned short";
            std::string v = field(eu->payload, "value", why);
            return v.empty() ? "" : def(t, v + "; unsigned short err;"); // { T, i16 }
        }
        if (auto *st = dyn_cast<StructType>(t)) {
            if (st->backing) return of(st->backing, why); // packed struct：就是它底下的整数
            std::string body;
            for (size_t i = 0; i < st->fields.size(); i++) {
                if (st->fields[i].type->kind == TK::void_) continue; // void 的字段不占地方（IR 里是空结构体），C 里不写
                std::string fname = readable_ && !st->is_tuple() ? st->fields[i].name : "f" + std::to_string(i);
                std::string f = field(st->fields[i].type, fname, why);
                if (f.empty()) return "";
                body += f + "; ";
            }
            return def(t, body, st->byte_packed);
        }
        if (auto *ut = dyn_cast<UnionType>(t)) { // { 标签, 载荷 }：载荷是各变体的 union（大小、对齐和 basalt 的一样）
            std::string tag = of(ut->tag, why), vs;
            if (tag.empty()) return "";
            for (size_t i = 0; i < ut->variants.size(); i++) {
                if (ut->variants[i].payload->kind == TK::void_) continue;
                std::string f = field(ut->variants[i].payload, "v" + std::to_string(i), why);
                if (f.empty()) return "";
                vs += f + "; ";
            }
            return def(t, tag + " tag; " + (vs.empty() ? "" : "union { " + vs + "} payload;"));
        }
        why = type_name(t) + " only exists in basalt";
        return "";
    }

private:
    // 结构体里的一个字段：数组写成 T name[N][M]
    std::string field(const Type *t, const std::string &name, std::string &why) {
        std::string dims;
        while (auto *at = dyn_cast<ArrayType>(t)) {
            dims += "[" + std::to_string(at->len) + "]";
            t = at->elem;
        }
        std::string c = of(t, why);
        return c.empty() ? "" : c + " " + name + dims;
    }
    std::string def(const Type *t, const std::string &body, bool packed = false) {
        const char *pk = packed ? " __attribute__((packed))" : "";
        if (readable_) { // typedef struct 名字 { … } 名字;（声明的结构体 / 联合 / 接口按符号名，编译器造的叫 bs_tN）
            auto *st = dyn_cast<StructType>(t);
            auto named = [](const NamedType *n) { return n->alias.empty() ? n->name : n->alias; }; // 泛型实例有名字时用名字
            std::string sym = st && !st->structural() ? named(st) : isa<UnionType>(t) ? named(cast<UnionType>(t)) : isa<InterfaceType>(t) ? cast<InterfaceType>(t)->name : "";
            std::string name = sym.empty() ? "bs_t" + std::to_string(++n_) : c_type_name(sym);
            defs += guarded(name, "typedef struct" + std::string(pk) + " " + name + " { " + body + "} " + name + ";\n");
            return named_[t] = name;
        }
        std::string name = "struct bs_t" + std::to_string(++n_);
        defs += name + " { " + body + "}" + pk + ";\n";
        named_[t] = name;
        return name;
    }
    // basalt 的符号名→C 的名字：不是字母数字的换成 _（cpkg.main.Vec2 → cpkg_main_Vec2）
    static std::string c_name(std::string s) {
        for (char &c : s)
            if (!std::isalnum((unsigned char)c)) c = '_';
        return s;
    }
    // 生成的头文件里类型的名字：std 的叫 bs_ 加最后一段（std.core.mem.Allocator → bs_Allocator、std.core.sync.Mutex → bs_Mutex，
    // basalt_std.h 和各包的头文件里一样，std.md 第 9.1 节），别的照符号名；泛型实例的实参里的 . 不算段
    static std::string c_type_name(const std::string &sym) {
        if (!llvm::StringRef(sym).starts_with("std.")) return c_name(sym);
        size_t open = sym.find('('), dot = sym.rfind('.', open == std::string::npos ? std::string::npos : open);
        return "bs_" + c_name(sym.substr(dot + 1));
    }
    // 函数指针（*fn）：按签名起个 typedef，名字是签名的哈希（几个生成的头文件里一样）；C++ 不把函数指针隐式转成 void *
    std::string fn_ptr(const FnType *ft, std::string &why) {
        std::string ps;
        for (size_t i = 0; i < ft->params.size(); i++) {
            std::string p = of(ft->params[i], why);
            if (p.empty()) return "";
            ps += (i ? ", " : "") + p;
        }
        std::string r = of(ft->ret, why);
        if (r.empty()) return "";
        if (ft->params.empty()) ps = "void";
        std::string name = "bs_fn_" + llvm::utohexstr(llvm::xxh3_64bits(r + "(*)(" + ps + ")") & 0xffffffffu, true);
        defs += guarded(name, "typedef " + r + " (*" + name + ")(" + ps + ");\n");
        return name;
    }
    // 类型的定义包一层 #ifndef：同一个类型在几个生成的头文件里都有（basalt_std.h 和包的头文件都用 bs_Allocator）时一起 include 不重复定义
    static std::string guarded(const std::string &name, const std::string &def) {
        return "#ifndef BS_DEF_" + name + "\n#define BS_DEF_" + name + "\n" + def + "#endif\n";
    }
    bool readable_;
    std::map<const Type *, std::string> named_;
    unsigned n_ = 0;
};

// IR 类型的文字：有名字的结构体展开成字面的 { … }（生成时在别的 LLVMContext 里解析，那里没有这个名字）
std::string ir_text(llvm::Type *t) {
    if (auto *st = dyn_cast<llvm::StructType>(t); st && st->hasName()) {
        std::string s = st->isPacked() ? "<{ " : "{ ";
        for (unsigned i = 0; i < st->getNumElements(); i++) s += (i ? ", " : "") + ir_text(st->getElementType(i));
        return s + (st->isPacked() ? " }>" : " }");
    }
    if (auto *at = dyn_cast<llvm::ArrayType>(t)) return "[" + std::to_string(at->getNumElements()) + " x " + ir_text(at->getElementType()) + "]";
    std::string s;
    llvm::raw_string_ostream os(s);
    t->print(os);
    return s;
}

// clang 的 ABIArgInfo → hir::CArg；这里不处理的传法记进 unsupported
hir::CArg to_arg(const clang::CodeGen::ABIArgInfo &ai, std::string &unsupported) {
    hir::CArg a;
    switch (ai.getKind()) {
    case Kind::Direct: case Kind::Extend:
        a.kind = ai.isExtend() ? hir::CArg::Kind::extend : hir::CArg::Kind::direct;
        a.coerce = ir_text(ai.getCoerceToType());
        if (ai.getDirectOffset() != 0 || ai.getPaddingType()) unsupported = "a direct argument with an offset or padding";
        a.flatten = ai.isDirect() && ai.getCanBeFlattened() && isa<llvm::StructType>(ai.getCoerceToType());
        if (ai.isExtend()) {
            a.sext = ai.isSignExt();
            a.zext = ai.isZeroExt();
        }
        break;
    case Kind::Indirect:
        a.kind = hir::CArg::Kind::indirect;
        a.byval = ai.getIndirectByVal();
        a.align = (unsigned)ai.getIndirectAlign().getQuantity();
        if (ai.getIndirectRealign()) unsupported = "an indirect argument that needs realigning";
        break;
    case Kind::Ignore: a.kind = hir::CArg::Kind::ignore; break;
    default: unsupported = "ABI kind " + std::to_string((int)ai.getKind()); break;
    }
    return a;
}

// CodeGenerator 前面的消费者：在 clang 收尾之前按名字（bs_c0、bs_c1……）找到原型，算出传法
class PlanConsumer : public clang::ASTConsumer {
public:
    PlanConsumer(clang::CodeGenerator &cg, std::vector<hir::CPlan> &plans, std::vector<std::string> &bad) : cg_(cg), plans_(plans), bad_(bad) {}
    void HandleTranslationUnit(clang::ASTContext &ctx) override {
        std::map<std::string, clang::FunctionDecl *> fns;
        for (clang::Decl *d : ctx.getTranslationUnitDecl()->decls())
            if (auto *fd = dyn_cast<clang::FunctionDecl>(d); fd && fd->getDeclName().isIdentifier()) fns[fd->getName().str()] = fd;
        for (size_t k = 0; k < plans_.size(); k++) {
            clang::FunctionDecl *fd = fns["bs_c" + std::to_string(k)];
            if (!fd) {
                bad_[k] = "clang didn't see the prototype";
                continue;
            }
            auto fpt = clang::CanQual<clang::FunctionProtoType>::CreateUnsafe(ctx.getCanonicalType(fd->getType()));
            const clang::CodeGen::CGFunctionInfo &fi = clang::CodeGen::arrangeFreeFunctionType(cg_.CGM(), fpt);
            hir::CPlan &p = plans_[k];
            p.ret = to_arg(fi.getReturnInfo(), bad_[k]);
            p.ret.flatten = false; // 只有参数会拆开；返回值的 coerce 结构体整个返回
            for (const auto &a : fi.arguments()) p.args.push_back(to_arg(a.info, bad_[k]));
        }
    }

private:
    clang::CodeGenerator &cg_;
    std::vector<hir::CPlan> &plans_;
    std::vector<std::string> &bad_;
};

class PlanAction : public clang::ASTFrontendAction {
public:
    PlanAction(llvm::LLVMContext &lc, std::vector<hir::CPlan> &plans, std::vector<std::string> &bad) : lc_(lc), plans_(plans), bad_(bad) {}
    std::unique_ptr<clang::ASTConsumer> CreateASTConsumer(clang::CompilerInstance &ci, llvm::StringRef) override {
        std::unique_ptr<clang::CodeGenerator> cg = clang::CreateLLVMCodeGen(ci, "abi", lc_);
        clang::CodeGenerator &ref = *cg;
        std::vector<std::unique_ptr<clang::ASTConsumer>> cs;
        cs.push_back(std::make_unique<PlanConsumer>(ref, plans_, bad_));
        cs.push_back(std::move(cg));
        return std::make_unique<clang::MultiplexConsumer>(std::move(cs));
    }

private:
    llvm::LLVMContext &lc_;
    std::vector<hir::CPlan> &plans_;
    std::vector<std::string> &bad_;
};

} // namespace

// 参数名是 C / C++ 的关键字时后面加 _（basalt 里 new、class 这些是普通的名字）
static std::string c_param_name(std::string n) {
    static const char *const kw[] = {"alignas", "alignof", "auto", "bool", "catch", "char", "class", "const", "constexpr", "default", "delete", "do", "double",
                                     "explicit", "export", "extern", "float", "friend", "goto", "inline", "int", "long", "mutable", "namespace", "new",
                                     "operator", "private", "protected", "public", "register", "restrict", "short", "signed", "sizeof", "static", "template",
                                     "this", "throw", "typedef", "typename", "typeof", "union", "unsigned", "using", "virtual", "volatile", "wchar_t"};
    for (const char *k : kw)
        if (n == k) return n + "_";
    return n;
}

std::string export_header(const hir::Program &P, const std::string &name, llvm::function_ref<bool(const hir::Function &)> pick) {
    CTypes ct(true);
    std::string protos;
    for (const hir::Function *f : P.functions) {
        if (!f->is_export || !f->type || !f->body || !pick(*f)) continue;
        std::string why, line = ct.of(f->type->ret, why) + " " + f->symbol + "(";
        for (size_t i = 0; i < f->type->params.size(); i++) {
            std::string pn = f->decl && i < f->decl->params.size() ? c_param_name(f->decl->params[i].name.str()) : "p" + std::to_string(i);
            line += (i ? ", " : "") + ct.of(f->type->params[i], why) + " " + pn;
        }
        if (f->type->params.empty()) line += "void";
        if (why.empty()) protos += line + ");\n"; // C 里没有的类型在 plan_c_calls 报过了
    }
    if (protos.empty()) return "";
    std::string guard = name;
    for (char &c : guard) c = std::isalnum((unsigned char)c) ? (char)std::toupper((unsigned char)c) : '_';
    std::string h = "// 生成的（basalt build）：" + name + " 里 export 的函数，给 C / C++ 用（syntax.md 第 17.6 节）；不要手改\n";
    h += "#ifndef " + guard + "_H\n#define " + guard + "_H\n#include <stdbool.h>\n#include <stddef.h>\n#include <stdint.h>\n\n";
    h += "#ifdef __cplusplus\nextern \"C\" {\n#endif\n\n";
    h += "typedef uint16_t bs_err; // 错误的编号，0 是没错（全程序按名字排好序编的）\n";
    for (size_t i = 1; i < P.error_names.size(); i++) h += "#define BS_ERR_" + P.error_names[i] + " " + std::to_string(i) + "\n";
    h += "\n" + ct.defs + "\n" + protos + "\n#ifdef __cplusplus\n}\n#endif\n#endif\n";
    return h;
}

bool plan_c_calls(const Toolchain &tc, hir::Program &P, Diags &D) {
    // 要算的：extern / export 的函数，还有 *fn 用到的签名（这些 fn 为空）
    struct Item {
        hir::Function *fn;
        const FnType *type;
        bool variadic;
    };
    std::vector<Item> items;
    for (hir::Function *f : P.functions)
        if ((f->is_extern || f->is_export) && f->type && !f->comptime_only) items.push_back({f, f->type, f->variadic});
    for (auto &[t, plan] : P.c_fn_plans) items.push_back({nullptr, t, false});
    if (items.empty()) return true;
    CTypes ct;
    std::string protos;
    bool ok = true;
    std::vector<bool> skip(items.size(), false);
    for (size_t k = 0; k < items.size(); k++) {
        const Item &it = items[k];
        std::string why, line;
        auto c = [&](const Type *t, const char *what) {
            std::string s = ct.of(t, why);
            if (s.empty() && t->kind != TK::error) {
                if (it.fn) {
                    D.error("S030", it.fn->decl ? it.fn->decl->name_span : it.fn->span, "'" + it.fn->display + "' is called the C way, but its " + what + " is " + type_name(t) + ": " + why);
                    ok = false;
                }
                skip[k] = true; // *fn 的签名 C 里写不出来：照 basalt 之间的约定（只在 basalt 里用时也对）
            }
            return s;
        };
        line = c(it.type->ret, "result") + " bs_c" + std::to_string(k) + "(";
        for (size_t i = 0; i < it.type->params.size(); i++) line += (i ? ", " : "") + c(it.type->params[i], "parameter");
        if (it.variadic) line += it.type->params.empty() ? "..." : ", ...";
        else if (it.type->params.empty()) line += "void";
        if (!skip[k]) protos += line + ");\n";
    }
    if (!ok) return false;
    std::string text = ct.defs + protos;
    std::vector<hir::CPlan> plans(items.size());
    std::vector<std::string> bad(items.size());
    llvm::LLVMContext lc;
    PlanAction act(lc, plans, bad);
    std::string err;
    // -march 和编包里的 C 源码、生成 basalt 的一样（x86-64-v3）：SysV 上 256 位的向量开了 AVX 才放寄存器，不一样就对不上
    std::vector<std::string> args = {std::string("--target=") + target_triple(), "-x", "c", "-std=gnu23", "-w", "-march=x86-64-v3"};
    if (!run_clang(tc, args, "basalt-c-abi.c", &text, act, nullptr, &err)) {
        D.error("S030", Span{}, "working out the C calling convention failed (a compiler bug):\n" + err + "\n" + text);
        return false;
    }
    for (size_t k = 0; k < items.size(); k++) {
        if (skip[k]) continue;
        if (!bad[k].empty()) {
            if (items[k].fn) {
                D.error("S030", items[k].fn->span, "'" + items[k].fn->display + "' can't be called the C way yet: " + bad[k]);
                ok = false;
            }
            continue;
        }
        const hir::CPlan *plan = P.make<hir::CPlan>(std::move(plans[k]));
        if (items[k].fn) items[k].fn->c_plan = plan;
        else P.c_fn_plans[items[k].type] = plan;
    }
    return ok;
}

} // namespace bs

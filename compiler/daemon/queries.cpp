// LSP 的分析和查询：把编辑器里打开的文件当入口查一遍整个程序（检查时顺手记 CodeIndex），
// 诊断按文件分好；悬停、跳转、引用、改名、语义着色查索引；大纲看语法树；格式化交给 syntax/format.cpp；
// 补全按光标前的字符分位置，探针再查一遍拿能写的名字，加上关键字；行内提示是推出来的类型和调用处的参数名
#include "daemon/daemon.h"
#include "cinterop/cinterop.h"
#include "syntax/doc.h"
#include "test.h"

#include <llvm/Support/FileSystem.h>
#include <llvm/Support/Path.h>

#include <set>
#include <unordered_map>

namespace bs::daemon {

using llvm::cast;
using llvm::dyn_cast;
using llvm::dyn_cast_or_null;
using llvm::isa;
using llvm::isa_and_nonnull;

const SourceFile *Analysis::file(StringRef path) const {
    if (!fe) return nullptr;
    std::string key = canonical_path(path);
    for (u32 id = 1; id <= fe->sources.count(); id++)
        if (canonical_path(fe->sources.get(id).path) == key) return &fe->sources.get(id);
    return nullptr;
}

std::unique_ptr<Analysis> analyze(const Toolchain *tc, const std::string &path, const std::map<std::string, std::string> &overlay,
                                  CompletionProbe *probe) {
    auto a = std::make_unique<Analysis>();
    a->fe = std::make_unique<Frontend>();
    Frontend &fe = *a->fe;
    fe.tc = tc;
    fe.tests = true; // test / bench / fuzz 块也查
    if (probe) fe.probe = probe;
    else fe.index = &a->index;
    fe.sources.set_overlay(&overlay);
    std::string ignored;
    llvm::raw_string_ostream sink(ignored);
    a->loaded = fe.load(path, sink);
    if (a->loaded) fe.check_all(sink); // 诊断留在 fe.diags 里（按包的设置调过）
    fe.sources.set_overlay(nullptr);
    return a;
}

static json::Object diagnostic(const SourceFile &f, const Diags &d, const Diag &x) {
    json::Object o{{"range", range(f, x.span)}, {"severity", x.severity == Severity::error ? 1 : x.severity == Severity::warning ? 2 : 3},
                   {"source", "basalt"}, {"message", x.message}};
    if (!x.code.empty()) o["code"] = x.code;
    json::Array related;
    for (const Diag &n : x.notes) {
        if (!n.span.file) continue;
        const SourceFile &nf = d.sources().get(n.span.file);
        related.push_back(json::Object{{"location", json::Object{{"uri", path_to_uri(nf.path)}, {"range", range(nf, n.span)}}}, {"message", n.message}});
    }
    if (!related.empty()) o["relatedInformation"] = std::move(related);
    return o;
}

std::map<std::string, FileDiagnostics> diagnostics(const Analysis &a) {
    std::map<std::string, FileDiagnostics> out;
    if (!a.fe) return out;
    const Diags &d = a.fe->diags;
    for (u32 id = 1; id <= a.fe->sources.count(); id++) {
        const SourceFile &f = a.fe->sources.get(id);
        out[canonical_path(f.path)].path = f.path;
    }
    for (const Diag &x : d.all()) {
        if (!x.span.file || x.severity == Severity::note) continue;
        const SourceFile &f = d.sources().get(x.span.file);
        out[canonical_path(f.path)].items.push_back(diagnostic(f, d, x));
    }
    return out;
}

// 光标落在 [begin, end] 里（名字的末尾也算：光标常停在名字后面）
static bool covers(Span s, u32 file, u32 offset) { return s.file == file && s.begin <= offset && offset <= s.end; }

// 光标处最里面的那个名字的引用
const CodeIndex::Ref *ref_at(const Analysis &a, const SourceFile &f, u32 offset) {
    const CodeIndex::Ref *best = nullptr;
    for (const CodeIndex::Ref &r : a.index.refs)
        if (covers(r.use, f.id, offset) && (!best || r.use.end - r.use.begin < best->use.end - best->use.begin)) best = &r;
    return best;
}

// file 里的函数声明（顶层的、结构体 / 枚举 / 联合里的方法、接口里的方法）一个个给 f，f 返回 true 就停
static const FnDecl *find_fn(const Analysis &a, u32 file, llvm::function_ref<bool(const FnDecl *)> f) {
    const FnDecl *found = nullptr;
    std::function<void(const Node *)> walk = [&](const Node *n) {
        if (found || !n) return;
        if (auto *fd = dyn_cast<FnDecl>(n)) {
            if (f(fd)) found = fd;
            return;
        }
        if (auto *v = dyn_cast<VarDecl>(n)) {
            if (auto *c = dyn_cast_or_null<ContainerTypeExpr>(v->value))
                for (const Node *d : c->decls) walk(d);
            else if (auto *i = dyn_cast_or_null<InterfaceExpr>(v->value))
                for (const FnDecl *m : i->methods) walk(m);
        }
    };
    for (const ModuleUnit &u : a.fe->units)
        if (u.ast.src && u.ast.src->id == file)
            for (const Node *d : u.ast.decls) walk(d);
    return found;
}

// 声明所在的函数（参数的文档在函数的 @param 里）
const FnDecl *fn_of_param(const Analysis &a, Span decl) {
    return find_fn(a, decl.file, [&](const FnDecl *fd) {
        return llvm::any_of(fd->params, [&](const Param &p) { return p.span.begin <= decl.begin && decl.begin < p.span.end; });
    });
}

// 名字在 decl 的那个函数
const FnDecl *fn_named_at(const Analysis &a, Span decl) {
    return find_fn(a, decl.file, [&](const FnDecl *fd) { return fd->name_span.begin == decl.begin; });
}

std::string fn_signature(const Analysis &a, const FnDecl *fd, std::vector<std::pair<u32, u32>> *params) {
    return bs::fn_signature(a.fe->sources.get(fd->name_span.file), fd, params);
}

std::string doc_of(const Analysis &a, Span decl, SymbolKind kind, StringRef name) {
    if (!decl.file) return "";
    const SourceFile &src = a.fe->sources.get(decl.file);
    if (kind == SymbolKind::param) {
        const FnDecl *fd = fn_of_param(a, decl);
        if (!fd) return "";
        std::optional<DocComment> d = doc_before(src, fd->span.begin);
        const DocTag *t = d ? d->param(name) : nullptr;
        return t ? t->text : "";
    }
    if (kind == SymbolKind::local) return ""; // 局部变量上面不该有文档（语法分析报 P003），别误拿上一个声明的
    std::optional<DocComment> d = doc_before(src, decl.begin);
    return d ? d->markdown() : "";
}

std::optional<json::Value> hover(const Analysis &a, const SourceFile &f, u32 offset) {
    std::string text, doc;
    Span at{};
    if (const CodeIndex::Ref *r = ref_at(a, f, offset)) {
        text = r->detail, at = r->use;
        if (r->kind == SymbolKind::function || r->kind == SymbolKind::method)
            if (const FnDecl *fd = r->decl.file ? fn_named_at(a, r->decl) : nullptr) text = fn_signature(a, fd, nullptr); // 带参数名字的签名
        doc = doc_of(a, r->decl, r->kind, f.text.substr(r->use.begin, r->use.end - r->use.begin));
    } else { // 别的表达式：最里面的那个的类型
        const CodeIndex::ExprType *best = nullptr;
        for (const CodeIndex::ExprType &t : a.index.types)
            if (covers(t.span, f.id, offset) && (!best || t.span.end - t.span.begin < best->span.end - best->span.begin)) best = &t;
        if (!best) return std::nullopt;
        text = best->type, at = best->span;
    }
    std::string md = "```basalt\n" + text + "\n```";
    if (!doc.empty()) md += "\n---\n" + doc;
    return json::Object{{"contents", json::Object{{"kind", "markdown"}, {"value", md}}}, {"range", range(f, at)}};
}

// ---------------------------------------------------------------- 签名提示

// UTF-8 的前 n 个字节是几个 UTF-16 的单元（LSP 的参数位置按 UTF-16 数）
static u32 utf16_len(StringRef s) {
    u32 n = 0;
    for (size_t i = 0; i < s.size(); i++) {
        unsigned char c = (unsigned char)s[i];
        if ((c & 0xC0) == 0x80) continue; // 续字节
        n += c >= 0xF0 ? 2 : 1;           // 4 字节的是代理对
    }
    return n;
}

json::Value signature_help(const Analysis &a, const SourceFile *analyzed, const SourceFile &cur, u32 offset) {
    // 光标往前找没配对的 (：同一层的逗号数就是第几个参数（字符串里的括号不管：少见，错了只是提示不准）
    StringRef text = cur.text;
    int depth = 0;
    u32 commas = 0;
    std::optional<u32> open;
    for (u32 i = std::min<u32>(offset, (u32)text.size()); i > 0; i--) {
        char c = text[i - 1];
        if (c == ')' || c == ']' || c == '}') {
            depth++;
        } else if (c == '(' || c == '[' || c == '{') {
            if (depth == 0) {
                if (c == '(') open = i - 1;
                break;
            }
            depth--;
        } else if (c == ',' && depth == 0) {
            commas++;
        } else if (c == ';' && depth == 0) {
            break;
        }
    }
    if (!open) return nullptr;
    u32 e = *open;
    while (e > 0 && text[e - 1] == ' ') e--;
    u32 b = e;
    while (b > 0 && (llvm::isAlnum(text[b - 1]) || text[b - 1] == '_')) b--;
    if (b == e) return nullptr;
    StringRef name = text.slice(b, e);
    // 被调的函数：最近一次分析里这个位置的引用；编辑着位置变了的话按名字找（先找这个文件里的）
    const FnDecl *fd = nullptr;
    if (analyzed && analyzed->text == cur.text)
        if (const CodeIndex::Ref *r = ref_at(a, *analyzed, b); r && r->decl.file) fd = fn_named_at(a, r->decl);
    if (!fd) {
        auto by_name = [&](const FnDecl *x) { return x->name == name; };
        if (analyzed) fd = find_fn(a, analyzed->id, by_name);
        for (size_t i = 0; !fd && i < a.fe->units.size(); i++)
            if (a.fe->units[i].ast.src) fd = find_fn(a, a.fe->units[i].ast.src->id, by_name);
    }
    if (!fd) return nullptr;
    std::vector<std::pair<u32, u32>> ranges;
    std::string label = fn_signature(a, fd, &ranges);
    std::optional<DocComment> doc = doc_before(a.fe->sources.get(fd->name_span.file), fd->span.begin);
    json::Array params;
    for (size_t i = 0; i < fd->params.size(); i++) {
        json::Object p{{"label", json::Array{utf16_len(StringRef(label).take_front(ranges[i].first)), utf16_len(StringRef(label).take_front(ranges[i].second))}}};
        if (const DocTag *t = doc ? doc->param(fd->params[i].name) : nullptr) p["documentation"] = json::Object{{"kind", "markdown"}, {"value", t->text}};
        params.push_back(std::move(p));
    }
    u32 active = commas;
    if (b > 0 && text[b - 1] == '.' && !fd->params.empty() && fd->params[0].name == "self") active++; // x.f(…)：self 已经给了
    json::Object sig{{"label", label}, {"parameters", std::move(params)}};
    if (doc) {
        std::string md = doc->summary + (doc->body.empty() ? "" : "\n\n" + doc->body);
        if (const DocTag *r = doc->first("return")) md += "\n\n**Returns** " + r->text;
        sig["documentation"] = json::Object{{"kind", "markdown"}, {"value", md}};
    }
    return json::Object{{"signatures", json::Array{std::move(sig)}}, {"activeSignature", 0}, {"activeParameter", active}};
}

static json::Value location(const Analysis &a, Span s) {
    const SourceFile &f = a.fe->sources.get(s.file);
    return json::Object{{"uri", path_to_uri(f.path)}, {"range", range(f, s)}};
}

json::Value definition(const Analysis &a, const SourceFile &f, u32 offset) {
    const CodeIndex::Ref *r = ref_at(a, f, offset);
    if (!r || !r->decl.file) return nullptr;
    return location(a, r->decl);
}

// 光标处的名字指的声明：在用到的地方就是它的声明，在声明上就是这个声明
std::optional<Span> decl_at(const Analysis &a, const SourceFile &f, u32 offset) {
    if (const CodeIndex::Ref *r = ref_at(a, f, offset)) return r->decl.file ? std::optional<Span>(r->decl) : std::nullopt;
    for (const CodeIndex::Ref &r : a.index.refs)
        if (covers(r.decl, f.id, offset)) return r.decl;
    return std::nullopt;
}

json::Value references(const Analysis &a, const SourceFile &f, u32 offset, bool include_decl) {
    json::Array out;
    std::optional<Span> found = decl_at(a, f, offset);
    if (!found) return out;
    Span decl = *found;
    std::set<std::pair<u32, u32>> seen; // 泛型实例、贴进来的代码里同一处会记几次
    if (include_decl) {
        out.push_back(location(a, decl));
        seen.insert({decl.file, decl.begin});
    }
    for (const CodeIndex::Ref &x : a.index.refs)
        if (x.decl.file == decl.file && x.decl.begin == decl.begin && seen.insert({x.use.file, x.use.begin}).second) out.push_back(location(a, x.use));
    return out;
}

// LSP 的 SymbolKind
enum Kind { k_function = 12, k_method = 6, k_field = 8, k_constant = 14, k_variable = 13, k_struct = 23, k_enum = 10, k_member = 22, k_interface = 11 };

static json::Object symbol(const SourceFile &f, StringRef name, Kind kind, Span whole, Span sel, json::Array children = {}) {
    if (sel.begin < whole.begin || sel.end > whole.end) sel = whole;
    json::Object o{{"name", name.empty() ? "_" : name.str()}, {"kind", (int64_t)kind}, {"range", range(f, whole)}, {"selectionRange", range(f, sel)}};
    if (!children.empty()) o["children"] = std::move(children);
    return o;
}

static json::Array decl_symbols(const SourceFile &f, llvm::ArrayRef<Node *> decls, bool in_type);

static std::optional<json::Object> decl_symbol(const SourceFile &f, const Node *d, bool in_type) {
    if (auto *fd = dyn_cast<FnDecl>(d)) return symbol(f, fd->name, in_type ? k_method : k_function, fd->span, fd->name_span);
    if (auto *t = dyn_cast<TestDecl>(d)) return symbol(f, (t->is_bench ? "bench " : t->fuzz ? "fuzz " : "test ") + ("\"" + t->name.str() + "\""), k_function, t->span, t->name_span);
    auto *v = dyn_cast<VarDecl>(d);
    if (!v || v->name.empty()) return std::nullopt;
    if (auto *c = dyn_cast_or_null<ContainerTypeExpr>(v->value)) {
        json::Array kids;
        for (const FieldDecl &fd : c->fields) kids.push_back(symbol(f, fd.name, c->ckind == ContainerKind::enum_ ? k_member : k_field, fd.span, fd.span));
        for (json::Value &k : decl_symbols(f, c->decls, true)) kids.push_back(std::move(k));
        return symbol(f, v->name, c->ckind == ContainerKind::enum_ ? k_enum : k_struct, v->span, v->name_span, std::move(kids));
    }
    if (auto *i = dyn_cast_or_null<InterfaceExpr>(v->value)) {
        json::Array kids;
        for (const FnDecl *m : i->methods) kids.push_back(symbol(f, m->name, k_method, m->span, m->name_span));
        return symbol(f, v->name, k_interface, v->span, v->name_span, std::move(kids));
    }
    return symbol(f, v->name, v->is_const ? k_constant : k_variable, v->span, v->name_span);
}

static json::Array decl_symbols(const SourceFile &f, llvm::ArrayRef<Node *> decls, bool in_type) {
    json::Array out;
    for (const Node *d : decls)
        if (std::optional<json::Object> s = decl_symbol(f, d, in_type)) out.push_back(std::move(*s));
    return out;
}

json::Value document_symbols(const Analysis &a, const SourceFile &f) {
    if (a.fe)
        for (const ModuleUnit &u : a.fe->units)
            if (u.ast.src && u.ast.src->id == f.id) return decl_symbols(f, u.ast.decls, false);
    return json::Array{};
}

json::Value formatting(const SourceFile &f) {
    std::optional<std::string> out = format_source(f);
    if (!out || *out == f.text) return json::Array{};
    Span all{f.id, 0, (u32)f.text.size()};
    return json::Array{json::Object{{"range", range(f, all)}, {"newText", *out}}};
}

// ---------------------------------------------------------------- 补全

static bool ident_char(char c) { return llvm::isAlnum(c) || c == '_'; }

// LSP 的 CompletionItemKind
static int64_t completion_kind(SymbolKind k) {
    switch (k) {
    case SymbolKind::local: case SymbolKind::param: case SymbolKind::variable: return 6;
    case SymbolKind::constant: return 21;
    case SymbolKind::function: return 3;
    case SymbolKind::method: return 2;
    case SymbolKind::field: return 5;
    case SymbolKind::struct_: case SymbolKind::union_: return 22;
    case SymbolKind::enum_: return 13;
    case SymbolKind::interface: return 8;
    case SymbolKind::type: return 25;
    case SymbolKind::enum_member: return 20;
    case SymbolKind::module: return 9;
    }
    return 1;
}

static bool is_type_kind(SymbolKind k) {
    return k == SymbolKind::struct_ || k == SymbolKind::enum_ || k == SymbolKind::union_ || k == SymbolKind::interface || k == SymbolKind::type ||
           k == SymbolKind::module;
}

// 保留关键字（token.h 的 kw_…）、写在合适位置的上下文关键字、基本类型
static const char *const kTokenWords[] = {
#define X(name, text) (StringRef(#name).starts_with("kw_") ? text : nullptr),
    BS_TOKEN_KINDS(X)
#undef X
};
static const char *const kContextWords[] = {"test", "bench", "fuzz", "scope", "take", "where", "noalias", "noinline", "from"};
static const char *const kPrimitives[] = {"void", "bool", "u8", "u16", "u32", "u64", "u128", "usize", "i8", "i16", "i32", "i64", "i128",
                                          "isize", "f16", "f32", "f64", "type", "anyopaque", "anyerror", "noreturn"};
static const char *const kTypeWords[] = {"struct", "enum", "union", "interface", "opaque", "fn", "error", "Self", "distinct"};

enum class Place { none, attr, builtin, member, names };

// 光标前打了一半的名字从 start 开始：在字符串、注释里，或者正在起名字（const / var / fn 后面）不补；@ 后面是属性；
// # 后面是内建（builtin_names）；. 后面是成员（.. 是区间）
static Place place_of(const SourceFile &f, u32 start) {
    StringRef text = f.text;
    Sources scratch;
    Diags d(scratch);
    std::vector<Token> toks = lex(scratch.add(f.path, text.str()), d);
    const Token *prev = nullptr;
    for (const Token &t : toks) {
        if (t.kind == Tok::eof || t.begin >= start) break;
        bool text_like = t.kind == Tok::string_lit || t.kind == Tok::char_lit || t.kind == Tok::ml_string_line || t.kind == Tok::istring_text ||
                         t.kind == Tok::istring_begin || t.kind == Tok::doc_comment || t.kind == Tok::module_doc;
        if (text_like && start < t.end + (t.kind == Tok::ml_string_line || t.kind == Tok::doc_comment || t.kind == Tok::module_doc)) return Place::none;
        if (t.kind != Tok::doc_comment && t.kind != Tok::module_doc) prev = &t;
    }
    // 普通注释不出记号：这一行光标前有不在记号里的 //
    u32 line = start;
    while (line > 0 && text[line - 1] != '\n') line--;
    for (u32 c = line; c + 1 < start; c++) {
        if (text[c] != '/' || text[c + 1] != '/') continue;
        bool inside = llvm::any_of(toks, [&](const Token &t) { return t.begin <= c && c < t.end; });
        if (!inside) return Place::none;
    }
    if (prev && (prev->kind == Tok::kw_const || prev->kind == Tok::kw_var || prev->kind == Tok::kw_fn) && prev->end <= start) return Place::none;
    u32 k = start;
    while (k > 0 && (text[k - 1] == ' ' || text[k - 1] == '\t')) k--;
    if (k > 0 && text[k - 1] == '@') return Place::attr;
    if (k > 0 && text[k - 1] == '#') return Place::builtin;
    if (k > 0 && text[k - 1] == '.' && !(k > 1 && text[k - 2] == '.')) return Place::member;
    return Place::names;
}

// 探针没碰到（这个或别的文件有语法错，程序没查；在没实例化的泛型里）时按语法树给：光标所在函数的参数、光标前声明的局部
//（解析器出错恢复以后还在的），这个文件顶层的声明和 import 绑的名字
static void syntactic_names(const SourceFile &f, u32 start, CompletionProbe &out) {
    Sources scratch;
    Diags d(scratch);
    const SourceFile &src = scratch.add(f.path, f.text);
    AstArena arena;
    std::vector<Token> toks = lex(src, d); // 语法树引用着记号：和它活一样长
    Module m = parse(src, toks, arena, d);
    auto add = [&](StringRef name, SymbolKind k) {
        if (!name.empty() && llvm::none_of(out.items, [&](const CompletionProbe::Item &i) { return i.label == name; })) out.items.push_back({name.str(), k, ""});
    };
    for (const Node *decl : m.decls) {
        auto *fd = dyn_cast<FnDecl>(decl);
        if (!fd || !fd->body || start < fd->span.begin || start > fd->span.end) continue;
        std::vector<const VarDecl *> locals;
        walk(fd->body, [&](const Node *n) {
            if (auto *v = dyn_cast<VarDecl>(n); v && v->span.end <= start) locals.push_back(v);
        });
        for (auto it = locals.rbegin(); it != locals.rend(); ++it) add((*it)->name, SymbolKind::local); // 近的先
        for (const Param &p : fd->params) add(p.name, SymbolKind::param);
    }
    for (const Node *decl : m.decls) {
        if (auto *fd = dyn_cast<FnDecl>(decl)) add(fd->name, SymbolKind::function);
        else if (auto *imp = dyn_cast<ImportDecl>(decl)) {
            if (!imp->items.empty())
                for (const ImportItem &i : imp->items) add(i.name, SymbolKind::module);
            else if (!imp->glob) add(imp->bound_name(), SymbolKind::module);
        } else if (auto *v = dyn_cast<VarDecl>(decl)) {
            auto *c = dyn_cast_or_null<ContainerTypeExpr>(v->value);
            SymbolKind k = c ? (c->ckind == ContainerKind::enum_ ? SymbolKind::enum_ : c->ckind == ContainerKind::union_ ? SymbolKind::union_ : SymbolKind::struct_)
                         : isa_and_nonnull<InterfaceExpr>(v->value) ? SymbolKind::interface
                         : v->is_const                               ? SymbolKind::constant
                                                                     : SymbolKind::variable;
            add(v->name, k);
        }
    }
}

json::Value completion(const Toolchain *tc, const SourceFile &f, u32 offset, const std::map<std::string, std::string> &overlay) {
    StringRef text = f.text;
    offset = std::min<u32>(offset, (u32)text.size());
    u32 start = offset, end = offset;
    while (start > 0 && ident_char(text[start - 1])) start--;
    while (end < text.size() && ident_char(text[end])) end++; // 光标在名字中间：整个名字换成探针
    StringRef prefix = text.slice(start, offset);
    json::Array items;
    std::set<std::string> seen;
    auto add = [&](StringRef label, int64_t kind, StringRef detail, std::string sort, std::string doc = "") {
        if (label.size() < prefix.size() || !label.take_front(prefix.size()).equals_insensitive(prefix) || !seen.insert(label.str()).second) return;
        // json::Value 从 StringRef 构造时不拷贝：探针里的字符串出了这个函数就没了
        json::Object o{{"label", label.str()}, {"kind", kind}, {"sortText", std::move(sort)}};
        if (!detail.empty()) o["detail"] = detail.str();
        if (!doc.empty()) o["documentation"] = json::Object{{"kind", "markdown"}, {"value", std::move(doc)}};
        items.push_back(std::move(o));
    };
    Place place = place_of(f, start);
    if (place == Place::attr) {
        for (StringRef a : attribute_names()) add(a, 10, "attribute", "1" + a.str());
    } else if (place == Place::builtin) {
        for (StringRef b : builtin_names()) add(b, 3, "builtin", "1" + b.str());
    } else if (place != Place::none) {
        // 半个名字换成探针再查；语句还没写完（后面紧跟着下一句）时补一个 ; 再试
        CompletionProbe probe;
        std::unique_ptr<Analysis> an; // 探针那次分析：取各项声明的文档
        for (const char *suffix : {"", ";"}) {
            probe = CompletionProbe{};
            probe.name = "basalt_completion_probe_";
            std::map<std::string, std::string> ov = overlay;
            ov[canonical_path(f.path)] = (text.take_front(start) + probe.name + suffix + text.drop_front(end)).str();
            an = analyze(tc, f.path, ov, &probe);
            if (probe.hit) break;
        }
        if (!probe.hit && place == Place::names) syntactic_names(f, start, probe);
        size_t i = 0;
        char order[16];
        for (const CompletionProbe::Item &it : probe.items) {
            if (probe.types_only && !is_type_kind(it.kind)) continue;
            snprintf(order, sizeof order, "0%05zu", i++); // 里层的先（探针记的先后）
            add(it.label, completion_kind(it.kind), it.detail, order, probe.hit && an && an->fe && it.decl.file ? doc_of(*an, it.decl, it.kind, it.label) : "");
        }
        if (place == Place::names && !probe.member) {
            if (!probe.types_only) {
                for (const char *w : kTokenWords)
                    if (w) add(w, 14, "", std::string("9") + w);
                for (const char *w : kContextWords) add(w, 14, "", std::string("9") + w);
            } else {
                for (const char *w : kTypeWords) add(w, 14, "", std::string("9") + w);
            }
            for (const char *w : kPrimitives) add(w, 25, "", std::string("8") + w);
        }
    }
    return json::Object{{"isIncomplete", false}, {"items", std::move(items)}};
}

// ---------------------------------------------------------------- 改名

// 声明 decl 在哪个模块、是不是 pub（按名字的位置在语法树里找 FnDecl / VarDecl）
static bool decl_is_pub(const ModuleUnit &u, Span decl) {
    bool pub = false;
    for (const Node *d : u.ast.decls)
        walk(d, [&](const Node *n) {
            if (auto *fd = dyn_cast<FnDecl>(n); fd && fd->name_span.begin == decl.begin) pub = fd->is_pub;
            else if (auto *vd = dyn_cast<VarDecl>(n); vd && vd->name_span.begin == decl.begin) pub = vd->is_pub;
        });
    return pub;
}

// 光标处的名字改得全时返回它的声明；改不全的写原因：字段、类型、枚举成员写在类型的位置和初始化里的用处还不在索引里；
// pub 的可能在这次没查到的文件里用着；std 和下载的包用户改不了
static std::optional<Span> renamable(const Analysis &a, const SourceFile &f, u32 offset, std::string *why) {
    std::optional<Span> decl = decl_at(a, f, offset);
    if (!decl || !a.fe) {
        *why = "no name here to rename";
        return std::nullopt;
    }
    const CodeIndex::Ref *ref = nullptr;
    for (const CodeIndex::Ref &r : a.index.refs)
        if (r.decl.file == decl->file && r.decl.begin == decl->begin) {
            ref = &r;
            break;
        }
    if (!ref) {
        *why = "no name here to rename";
        return std::nullopt;
    }
    const Frontend &fe = *a.fe;
    size_t unit = fe.units.size();
    for (size_t i = 0; i < fe.units.size(); i++)
        if (fe.units[i].ast.src && fe.units[i].ast.src->id == decl->file) unit = i;
    if (unit == fe.units.size()) {
        *why = "the declaration isn't in a basalt file of this program";
        return std::nullopt;
    }
    const Package &pkg = fe.packages[fe.unit_package[unit]];
    if (pkg.external) { // std 不是根包时也算 external；在 std 里写代码时能改名
        *why = "'" + fe.sources.get(decl->file).text.substr(decl->begin, decl->end - decl->begin) + "' is declared in " +
               ((int)fe.unit_package[unit] == fe.std_package ? "the standard library" : "a downloaded package");
        return std::nullopt;
    }
    switch (ref->kind) {
    case SymbolKind::local: case SymbolKind::param: return decl;
    case SymbolKind::function: case SymbolKind::method: case SymbolKind::constant: case SymbolKind::variable:
        if (!decl_is_pub(fe.units[unit], *decl)) return decl;
        *why = "renaming a pub declaration isn't supported yet (files that use it may not be part of this analysis)";
        return std::nullopt;
    default:
        *why = "renaming fields, types and enum members isn't supported yet";
        return std::nullopt;
    }
}

json::Value prepare_rename(const Analysis &a, const SourceFile &f, u32 offset, std::string *why) {
    std::optional<Span> decl = renamable(a, f, offset, why);
    if (!decl) return nullptr;
    Span at = *decl;
    if (const CodeIndex::Ref *r = ref_at(a, f, offset)) at = r->use; // 光标在用到的地方：选中那里的名字
    const SourceFile &df = a.fe->sources.get(at.file);
    return json::Object{{"range", range(df, at)}, {"placeholder", df.text.substr(at.begin, at.end - at.begin)}};
}

std::optional<std::vector<Span>> rename_spans(const Analysis &a, const SourceFile &f, u32 offset, StringRef new_name, std::string *why) {
    std::optional<Span> decl = renamable(a, f, offset, why);
    if (!decl) return std::nullopt;
    // 新名字要是一个普通的名字（切出来只有一个 identifier，不是关键字）
    Sources scratch;
    Diags d(scratch);
    std::vector<Token> toks = lex(scratch.add("name", new_name.str()), d);
    if (toks.size() != 2 || toks[0].kind != Tok::identifier || toks[0].begin != 0 || toks[0].end != new_name.size() || d.errors()) {
        *why = "'" + new_name.str() + "' isn't a name";
        return std::nullopt;
    }
    std::vector<Span> out{*decl};
    std::set<std::pair<u32, u32>> seen{{decl->file, decl->begin}};
    for (const CodeIndex::Ref &r : a.index.refs)
        if (r.decl.file == decl->file && r.decl.begin == decl->begin && seen.insert({r.use.file, r.use.begin}).second) out.push_back(r.use);
    return out;
}

json::Value rename(const Analysis &a, const SourceFile &f, u32 offset, StringRef new_name, std::string *why) {
    std::optional<std::vector<Span>> spans = rename_spans(a, f, offset, new_name, why);
    if (!spans) return nullptr;
    std::map<std::string, json::Array> edits; // URI → 这个文件里的改动
    for (Span s : *spans) {
        const SourceFile &sf = a.fe->sources.get(s.file);
        edits[path_to_uri(sf.path)].push_back(json::Object{{"range", range(sf, s)}, {"newText", new_name.str()}});
    }
    json::Object changes;
    for (auto &[uri, list] : edits) changes[uri] = std::move(list);
    return json::Object{{"changes", std::move(changes)}};
}

// ---------------------------------------------------------------- 行内提示

// 实参最后那个名字（x、self.x、&x、x.*）和参数名一样（忽略开头的 _ 和大小写）
static bool names_same(const Node *arg, StringRef param) {
    while (true) {
        if (auto *u = dyn_cast<Unary>(arg); u && u->op == Tok::amp) arg = u->operand;
        else if (auto *d = dyn_cast<Deref>(arg)) arg = d->base;
        else break;
    }
    StringRef name = isa<Ident>(arg) ? cast<Ident>(arg)->name : isa<Field>(arg) ? cast<Field>(arg)->name : StringRef();
    return !name.empty() && name.ltrim('_').equals_insensitive(param.ltrim('_'));
}

// 调用处的参数名（自己定的，照 rust-analyzer 默认的规矩藏掉一眼看得出的）：实参就是同名的名字、参数叫 _ / self、
// 只有一个参数并且函数名就是它或以 _它 结尾（set_width(w)）时不标。按语法树走：泛型、贴进来的 inline fn 里的调用也只标一次
static void param_hints(const Analysis &a, const SourceFile &f, u32 begin, u32 end, json::Array &out) {
    const ModuleUnit *unit = nullptr;
    for (const ModuleUnit &u : a.fe->units)
        if (u.ast.src && u.ast.src->id == f.id) unit = &u;
    if (!unit) return;
    std::unordered_map<u32, const CodeIndex::Ref *> refs; // 这个文件里名字的开头 → 引用（同一处记了几次取第一个）
    for (const CodeIndex::Ref &r : a.index.refs)
        if (r.use.file == f.id) refs.try_emplace(r.use.begin, &r);
    auto ref_of = [&](Span s) -> const CodeIndex::Ref * {
        auto it = refs.find(s.begin);
        return it == refs.end() ? nullptr : it->second;
    };
    auto names_type = [&](const Node *base) { // Type.f(x, …)、mod.f(…)：self 写在实参里
        if (auto *id = dyn_cast<Ident>(base); id && id->name == "Self") return true;
        Span s = isa<Ident>(base) ? base->span : isa<Field>(base) ? cast<Field>(base)->name_span : Span{};
        const CodeIndex::Ref *r = s.file ? ref_of(s) : nullptr;
        return r && (r->kind == SymbolKind::struct_ || r->kind == SymbolKind::enum_ || r->kind == SymbolKind::union_ || r->kind == SymbolKind::interface ||
                     r->kind == SymbolKind::type || r->kind == SymbolKind::module);
    };
    std::unordered_map<u64, const FnDecl *> fns; // 声明的位置（文件 << 32 | 开头）→ 函数（同一个函数调很多次只找一次）
    auto visit = [&](const Node *n) {
        auto *c = dyn_cast<Call>(n);
        if (!c || c->args.empty() || c->span.end < begin || c->span.begin > end) return;
        const Node *base = nullptr;
        Span name{};
        if (auto *id = dyn_cast<Ident>(c->callee)) name = id->span;
        else if (auto *fl = dyn_cast<Field>(c->callee)) name = fl->name_span, base = fl->base;
        const CodeIndex::Ref *r = name.file ? ref_of(name) : nullptr;
        if (!r || !r->decl.file || (r->kind != SymbolKind::function && r->kind != SymbolKind::method)) return;
        auto [it, fresh] = fns.try_emplace((u64)r->decl.file << 32 | r->decl.begin, nullptr);
        if (fresh) it->second = fn_named_at(a, r->decl);
        const FnDecl *fd = it->second;
        if (!fd) return;
        size_t skip = base && !fd->params.empty() && fd->params[0].name == "self" && !names_type(base) ? 1 : 0; // x.f(…)：self 已经给了
        bool one = fd->params.size() - skip == 1;
        for (size_t i = 0; i < c->args.size() && i + skip < fd->params.size(); i++) {
            StringRef p = fd->params[i + skip].name;
            const Node *arg = c->args[i];
            if (p.empty() || p == "_" || p == "self" || arg->span.begin < begin || arg->span.begin > end || names_same(arg, p)) continue;
            if (one && (fd->name == p || (fd->name.ends_with(p) && fd->name.drop_back(p.size()).ends_with("_")))) continue;
            out.push_back(json::Object{{"position", position(f, arg->span.begin)}, {"label", (p + ":").str()}, {"kind", 2}, {"paddingRight", true}});
        }
    };
    for (const Node *d : unit->ast.decls) walk(d, visit);
}

json::Value inlay_hints(const Analysis &a, const SourceFile &f, u32 begin, u32 end) {
    json::Array out;
    std::set<u32> seen; // 泛型实例、贴进来的代码里同一处会记几次（取第一个）
    for (const CodeIndex::Hint &h : a.index.hints)
        if (h.at.file == f.id && h.at.begin >= begin && h.at.begin <= end && seen.insert(h.at.begin).second)
            out.push_back(json::Object{{"position", position(f, h.at.begin)}, {"label", h.label}, {"kind", 1}});
    if (a.fe) param_hints(a, f, begin, end, out);
    return out;
}

// ---------------------------------------------------------------- 快速修复

json::Value code_actions(const Analysis &a, const SourceFile &f, u32 begin, u32 end) {
    json::Array out;
    if (!a.fe) return out;
    for (const Diag &d : a.fe->diags.all()) {
        if (d.span.file != f.id || d.span.end < begin || d.span.begin > end) continue;
        for (const Fix &fix : d.fixes) {
            std::map<std::string, json::Array> edits;
            for (const auto &[span, text] : fix.edits) {
                const SourceFile &sf = a.fe->sources.get(span.file);
                edits[path_to_uri(sf.path)].push_back(json::Object{{"range", range(sf, span)}, {"newText", text}});
            }
            json::Object changes;
            for (auto &[uri, list] : edits) changes[uri] = std::move(list);
            out.push_back(json::Object{{"title", fix.title}, {"kind", "quickfix"}, {"isPreferred", true},
                                       {"diagnostics", json::Array{diagnostic(f, a.fe->diags, d)}}, {"edit", json::Object{{"changes", std::move(changes)}}}});
        }
    }
    return out;
}

// ---------------------------------------------------------------- 优化备注

std::map<std::string, FileDiagnostics> remark_diagnostics(const Toolchain &tc, const std::string &path) {
    BuildOptions o;
    o.input = path;
    o.release = true;
    o.entry = Entry::tests; // 测试块里的也算，不要 main
    o.compile_only = true;
    llvm::SmallString<256> out;
    llvm::sys::path::system_temp_directory(true, out);
    llvm::sys::path::append(out, "basalt-lsp"); // 生成的 C 头文件之类写在这，不碰项目的 basalt-out
    o.out_dir = std::string(out);
    std::vector<Remark> remarks;
    o.on_remark = [&](const Remark &r) { remarks.push_back(r); };
    std::string exe, ignored;
    llvm::raw_string_ostream sink(ignored);
    std::map<std::string, FileDiagnostics> result;
    if (!build(tc, o, exe, sink)) return result;
    Sources texts;
    std::map<std::string, const SourceFile *> files;
    for (const Remark &r : remarks) {
        std::string key = canonical_path(r.file);
        const SourceFile *&f = files[key];
        if (!f) {
            std::string err;
            f = texts.load(r.file, &err);
            if (!f) continue;
        }
        if (r.line == 0 || r.line > f->line_starts.size()) continue;
        u32 off = f->line_starts[r.line - 1];
        for (u32 c = 1; c < r.col && off < f->text.size() && f->text[off] != '\n'; c++) // 列按码点数
            do off++;
            while (off < f->text.size() && ((u8)f->text[off] & 0xC0) == 0x80);
        FileDiagnostics &fd = result[key];
        fd.path = r.file;
        fd.items.push_back(json::Object{{"range", range(*f, Span{f->id, off, off})}, {"severity", 4}, {"source", "basalt optimizer"},
                                        {"code", r.pass}, {"message", r.message}});
    }
    return result;
}

// ---------------------------------------------------------------- 语义着色

// legend 的下标（标准的名字，主题都认）
enum TokenType { t_namespace, t_type, t_struct, t_enum, t_interface, t_parameter, t_variable, t_property, t_enum_member, t_function, t_method };
enum TokenMod { m_declaration = 1, m_readonly = 2 };

json::Value semantic_legend() {
    return json::Object{{"tokenTypes", json::Array{"namespace", "type", "struct", "enum", "interface", "parameter", "variable", "property", "enumMember", "function", "method"}},
                        {"tokenModifiers", json::Array{"declaration", "readonly"}}};
}

static TokenType token_type(SymbolKind k) {
    switch (k) {
    case SymbolKind::local: case SymbolKind::constant: case SymbolKind::variable: return t_variable;
    case SymbolKind::param: return t_parameter;
    case SymbolKind::function: return t_function;
    case SymbolKind::method: return t_method;
    case SymbolKind::field: return t_property;
    case SymbolKind::struct_: case SymbolKind::union_: return t_struct;
    case SymbolKind::enum_: return t_enum;
    case SymbolKind::interface: return t_interface;
    case SymbolKind::type: return t_type;
    case SymbolKind::enum_member: return t_enum_member;
    case SymbolKind::module: return t_namespace;
    }
    return t_variable;
}

json::Value semantic_tokens(const Analysis &a, const SourceFile &f) {
    struct Tk {
        u32 begin, end;
        TokenType type;
        unsigned mods;
    };
    std::map<u32, Tk> toks; // 按位置排、同一处只留一个（泛型实例、贴进来的代码里同一处会记几次）
    for (const CodeIndex::Ref &r : a.index.refs) {
        bool readonly = !r.is_mut && (r.kind == SymbolKind::local || r.kind == SymbolKind::param || r.kind == SymbolKind::constant);
        unsigned mods = readonly ? m_readonly : 0;
        if (r.use.file == f.id) toks.emplace(r.use.begin, Tk{r.use.begin, r.use.end, token_type(r.kind), mods});
        if (r.decl.file == f.id) toks.emplace(r.decl.begin, Tk{r.decl.begin, r.decl.end, token_type(r.kind), mods | m_declaration});
    }
    json::Array data;
    int64_t line = 0, col = 0;
    for (const auto &[_, t] : toks) {
        json::Value b = position(f, t.begin), e = position(f, t.end);
        int64_t l = *b.getAsObject()->getInteger("line"), c = *b.getAsObject()->getInteger("character");
        int64_t el = *e.getAsObject()->getInteger("line"), ec = *e.getAsObject()->getInteger("character");
        if (el != l || ec <= c) continue; // 跨行的不要（名字不会跨行）
        data.push_back(l - line);
        data.push_back(l == line ? c - col : c);
        data.push_back(ec - c);
        data.push_back((int64_t)t.type);
        data.push_back((int64_t)t.mods);
        line = l, col = c;
    }
    return json::Object{{"data", std::move(data)}};
}

// ---------------------------------------------------------------- 测试

TEST("LSP：优化备注带 .bsl 的位置（向量化了的循环、没向量化的浮点累加）") {
    Toolchain tc = find_toolchain(nullptr);
    CHECK(tc.ok());
    if (!tc.ok()) return;
    llvm::SmallString<256> dir;
    CHECK(!llvm::sys::fs::createUniqueDirectory("basalt-remarks", dir));
    llvm::SmallString<256> file(dir);
    llvm::sys::path::append(file, "vec.bsl");
    const char *src = "fn sum(xs: []const f32) f32 {\n    var s: f32 = 0;\n    for (xs) |x| s += x;\n    return s;\n}\n\n"
                      "pub fn scale(xs: []f32, k: f32) void {\n    for (xs) |*x| x.* *= k;\n}\n\n"
                      "test \"sum\" {\n    var buf: [64]f32 = undefined;\n    for (&buf) |*b| b.* = 1;\n    scale(&buf, 2);\n    try #expect(sum(&buf) == 128);\n}\n";
    CHECK(write_file_atomic(std::string(file), llvm::ArrayRef<char>(src, strlen(src))));
    std::map<std::string, FileDiagnostics> r = remark_diagnostics(tc, std::string(file));
    std::string all;
    llvm::raw_string_ostream os(all);
    for (auto &[_, fd] : r) os << json::Value(json::Array(fd.items));
    CHECK(all.find("vectorized loop") != std::string::npos);                          // scale 的循环
    CHECK(all.find("reorder floating-point operations") != std::string::npos);       // sum 的累加没 @float_mode(.fast) 不能换先后
    CHECK(all.find("\"severity\":4") != std::string::npos && all.find("\"line\":7") != std::string::npos); // 第 8 行的 for
    llvm::sys::fs::remove_directories(dir);
}

} // namespace bs::daemon

// LSP 的分析和查询：把编辑器里打开的文件当入口查一遍整个程序（检查时顺手记 CodeIndex），
// 诊断按文件分好；悬停、跳转、引用查索引；大纲看语法树；格式化交给 syntax/format.cpp
#include "lsp/lsp.h"

namespace bs::lsp {

using llvm::cast;
using llvm::dyn_cast;
using llvm::dyn_cast_or_null;
using llvm::isa;

const SourceFile *Analysis::file(StringRef path) const {
    if (!fe) return nullptr;
    std::string key = canonical_path(path);
    for (u32 id = 1; id <= fe->sources.count(); id++)
        if (canonical_path(fe->sources.get(id).path) == key) return &fe->sources.get(id);
    return nullptr;
}

std::unique_ptr<Analysis> analyze(const Toolchain *tc, const std::string &path, const std::map<std::string, std::string> &overlay) {
    auto a = std::make_unique<Analysis>();
    a->fe = std::make_unique<Frontend>();
    Frontend &fe = *a->fe;
    fe.tc = tc;
    fe.tests = true; // test / bench / fuzz 块也查
    fe.index = &a->index;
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
static const CodeIndex::Ref *ref_at(const Analysis &a, const SourceFile &f, u32 offset) {
    const CodeIndex::Ref *best = nullptr;
    for (const CodeIndex::Ref &r : a.index.refs)
        if (covers(r.use, f.id, offset) && (!best || r.use.end - r.use.begin < best->use.end - best->use.begin)) best = &r;
    return best;
}

std::optional<json::Value> hover(const Analysis &a, const SourceFile &f, u32 offset) {
    std::string text;
    Span at{};
    if (const CodeIndex::Ref *r = ref_at(a, f, offset)) {
        text = r->detail, at = r->use;
    } else { // 别的表达式：最里面的那个的类型
        const CodeIndex::ExprType *best = nullptr;
        for (const CodeIndex::ExprType &t : a.index.types)
            if (covers(t.span, f.id, offset) && (!best || t.span.end - t.span.begin < best->span.end - best->span.begin)) best = &t;
        if (!best) return std::nullopt;
        text = best->type, at = best->span;
    }
    return json::Object{{"contents", json::Object{{"kind", "markdown"}, {"value", "```basalt\n" + text + "\n```"}}}, {"range", range(f, at)}};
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
static std::optional<Span> decl_at(const Analysis &a, const SourceFile &f, u32 offset) {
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

} // namespace bs::lsp

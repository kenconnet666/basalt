// 给 LSP 的（CheckOptions::index / probe 不为空时才做，不开不花钱）：
// - 索引：表达式的类型；名字（局部变量、全局变量、函数、字段、类型）用到的地方 → 声明，带种类（语义着色）和悬停的说明
// - 补全的探针：光标处打了一半的名字换成探针名再查一遍，第一次碰到它时记下那里能写的名字
//  （单独的名字：作用域里的局部、泛型绑定、类型里的成员、模块的名字；x.探针：值的字段和方法；T.探针：变体、常量、方法；
//    模块.探针：它 pub 的声明；.探针：按期望的类型）
#include "sema/check/checker.h"

namespace bs::sema {

static SymbolKind kind_of_type(const Type *t) {
    switch (t->kind) {
    case TK::struct_: return SymbolKind::struct_;
    case TK::enum_: return SymbolKind::enum_;
    case TK::union_: return SymbolKind::union_;
    case TK::interface_: return SymbolKind::interface;
    default: return SymbolKind::type;
    }
}

// 方法的第一个参数是 self：值后面的点能调（不带 self 的是类型上的函数：Vec2.zero()）
static bool has_self(const hir::Function *f) { return f->decl && !f->decl->params.empty() && f->decl->params[0].name == "self"; }

// ---------------------------------------------------------------- 索引

void Checker::index_expr(const Node *n, const hir::Expr *e) {
    CodeIndex &ix = *W.opts.index;
    if (e->type && e->type->kind != TK::error) ix.types.push_back({n->span, type_name(e->type)});
    Span name{};
    const Node *callee = isa<Call>(n) ? cast<Call>(n)->callee : n;
    if (auto *id = dyn_cast<Ident>(callee)) name = id->span;
    else if (auto *f = dyn_cast<Field>(callee)) name = f->name_span;
    if (!name.file) return;
    auto fn_ref = [&](const hir::Function *f) {
        ix.refs.push_back({name, f->decl ? f->decl->name_span : f->span, "fn " + f->display + ": " + type_name(f->type),
                           f->owner ? SymbolKind::method : SymbolKind::function});
    };
    switch (e->kind) {
    case hir::EK::local: {
        const hir::Local *l = cast<hir::LocalRef>(e)->local;
        if (!l->hidden) ix.refs.push_back({name, l->span, l->name + ": " + type_name(l->type), l->is_param ? SymbolKind::param : SymbolKind::local, l->is_mut});
        break;
    }
    case hir::EK::global: {
        const hir::Global *g = cast<hir::GlobalRef>(e)->global;
        ix.refs.push_back({name, g->span, std::string(g->is_mut ? "var " : "const ") + g->name + ": " + type_name(g->type),
                           g->is_mut ? SymbolKind::variable : SymbolKind::constant, g->is_mut});
        break;
    }
    case hir::EK::call:
        if (const hir::Function *f = cast<hir::Call>(e)->callee; f && isa<Call>(n)) fn_ref(f);
        break;
    case hir::EK::fn_ref: fn_ref(cast<hir::FnRef>(e)->fn); break;
    case hir::EK::field: {
        auto *fr = cast<hir::FieldRef>(e);
        if (auto *st = dyn_cast<StructType>(fr->base->type); st && fr->index < st->fields.size() && isa<Field>(n)) {
            const StructField &fd = st->fields[fr->index];
            ix.refs.push_back({name, fd.span, "field " + fd.name + ": " + type_name(fd.type), SymbolKind::field});
        }
        break;
    }
    case hir::EK::type_value:
        if (auto *nt = dyn_cast<NamedType>(cast<hir::TypeValue>(e)->of)) ix.refs.push_back({name, nt->span, "type " + type_name(nt), kind_of_type(nt)});
        break;
    default: break;
    }
}

// ---------------------------------------------------------------- 补全的探针

bool Checker::probing(StringRef name) const { return W.opts.probe && !W.opts.probe->hit && name == W.opts.probe->name; }

void Checker::probe_add(StringRef label, SymbolKind kind, std::string detail, Span decl) {
    CompletionProbe &p = *W.opts.probe;
    // 探针自己、运算符方法（写不出 x.operator+）、编译器造的（名字里有 . 或 $）不列
    if (label.empty() || label == p.name || (label.starts_with("operator") && label.size() > 8) || label.contains('.') || label.contains('$')) return;
    for (const CompletionProbe::Item &it : p.items)
        if (it.label == label) return; // 里层的先加：同名的外层被遮住
    p.items.push_back({label.str(), kind, std::move(detail), decl});
}

// 模块里的一个名字（声明或者 import 绑的）
void Checker::probe_symbol(StringRef name, Symbol &s) {
    Symbol *t = s.kind == Symbol::Kind::alias ? lookup_symbol(name) : &s; // import .geo.{Vec2}：跟到真正的声明
    if (!t) return;
    switch (t->kind) {
    case Symbol::Kind::type: probe_add(name, t->type ? kind_of_type(t->type) : SymbolKind::type, t->type ? type_name(t->type) : "", t->span); break;
    case Symbol::Kind::ctor: probe_add(name, SymbolKind::type, (name + "(…)").str(), t->span); break;
    case Symbol::Kind::fn: probe_add(name, SymbolKind::function, t->fn && t->fn->type ? type_name(t->fn->type) : t->generic ? "generic" : "", t->span); break;
    case Symbol::Kind::global:
        probe_add(name, t->global && t->global->is_mut ? SymbolKind::variable : SymbolKind::constant, t->global ? type_name(t->global->type) : "", t->span);
        break;
    case Symbol::Kind::module: case Symbol::Kind::builtin_module: probe_add(name, SymbolKind::module, "module"); break;
    case Symbol::Kind::alias: break;
    }
}

// 单独的名字：作用域里的局部（里层的先）→ 泛型绑定 → 所在类型里的常量和类型别名 → 这个模块的声明和 import →
// 同文件夹别的文件 pub 的、index.bsl 的 auto import、import x.* 带进来的（同 lookup_symbol 的先后）
void Checker::probe_names(bool types_only) {
    CompletionProbe &p = *W.opts.probe;
    p.hit = true;
    p.types_only = types_only;
    for (size_t i = scopes_.size(); i-- > 0;)
        for (auto &kv : scopes_[i])
            if (!kv.second->hidden) probe_add(kv.getKey(), kv.second->is_param ? SymbolKind::param : SymbolKind::local, type_name(kv.second->type), kv.second->span);
    if (env_)
        for (auto &kv : *env_) probe_add(kv.getKey(), kv.second.value ? SymbolKind::constant : SymbolKind::type, kv.second.type ? type_name(kv.second.type) : "");
    for (NamedType *t = cur_struct_; t; t = outer_types_.lookup(t))
        if (auto it = W.members.find(t); it != W.members.end())
            for (auto &kv : it->second.syms) W.mods[it->second.unit == kNoUnit ? unit_ : it->second.unit]->probe_symbol(kv.getKey(), kv.second);
    for (auto &kv : syms_) probe_symbol(kv.getKey(), kv.second);
    for (unsigned s : W.units[unit_].siblings)
        for (auto &kv : W.mods[s]->syms_)
            if (kv.second.is_pub && !kv.second.is_import) W.mods[s]->probe_symbol(kv.getKey(), kv.second);
    for (auto &kv : auto_syms_) probe_symbol(kv.getKey(), kv.second);
    for (const Glob &g : globs_)
        for (auto &kv : W.mods[g.unit]->syms_)
            if (kv.second.is_pub) W.mods[g.unit]->probe_symbol(kv.getKey(), kv.second);
}

// 模块.探针：它 pub 的声明（pub import 转出的也在 syms_ 里）
void Checker::probe_module(const Symbol &m) {
    CompletionProbe &p = *W.opts.probe;
    p.hit = p.member = true;
    if (m.unit == kNoUnit) return;
    Checker &mc = *W.mods[m.unit];
    for (auto &kv : mc.syms_)
        if (kv.second.is_pub) mc.probe_symbol(kv.getKey(), kv.second);
}

// x.探针（on_type 为假：值的字段、变体、方法）、T.探针 / .探针（on_type：枚举的成员、没有载荷的变体、类型里的常量、所有方法）
void Checker::probe_type(Type *t, bool on_type) {
    CompletionProbe &p = *W.opts.probe;
    p.hit = p.member = true;
    if (!t || t->kind == TK::error) return;
    if (auto *ptr = dyn_cast<PointerType>(t); ptr && !ptr->many && !on_type) t = ptr->elem; // 经指针取字段：自动解引用
    auto methods = [&](NamedType *nt) {
        for (auto &kv : nt->methods)
            if (on_type || has_self(kv.second)) probe_add(kv.getKey(), SymbolKind::method, kv.second->type ? type_name(kv.second->type) : "", kv.second->decl ? kv.second->decl->name_span : kv.second->span);
    };
    if (auto *et = dyn_cast<EnumType>(t)) {
        if (on_type || et->flags) // @flags 的值上一位是一个 bool 字段
            for (const EnumMember &m : et->members) probe_add(m.name, on_type ? SymbolKind::enum_member : SymbolKind::field, on_type ? et->display : "bool", m.span);
        methods(et);
    } else if (auto *ut = dyn_cast<UnionType>(t)) {
        for (const UnionVariant &v : ut->variants)
            if (!on_type || v.payload->kind == TK::void_) probe_add(v.name, on_type ? SymbolKind::enum_member : SymbolKind::field, v.payload->kind == TK::void_ ? "" : type_name(v.payload), v.span);
        methods(ut);
    } else if (auto *st = dyn_cast<StructType>(t)) {
        if (!on_type)
            for (const StructField &f : st->fields) probe_add(f.name, SymbolKind::field, type_name(f.type), f.span);
        methods(st);
    } else if (auto *it = dyn_cast<InterfaceType>(t)) {
        for (const InterfaceMethod &m : it->methods) probe_add(m.name, SymbolKind::method, "");
    } else if (auto *sl = dyn_cast<SliceType>(t); sl && !on_type) {
        probe_add("len", SymbolKind::field, "usize");
        probe_add("ptr", SymbolKind::field, type_name(T.pointer(sl->elem, sl->is_const, true, sl->zero_end)));
    } else if (isa<ArrayType>(t) && !on_type) {
        probe_add("len", SymbolKind::field, "usize");
    }
    if (auto *nt = dyn_cast<NamedType>(t); nt && on_type)
        if (auto it = W.members.find(nt); it != W.members.end())
            for (auto &kv : it->second.syms) W.mods[it->second.unit == kNoUnit ? unit_ : it->second.unit]->probe_symbol(kv.getKey(), kv.second);
}

} // namespace bs::sema

// 语法树的通用遍历：一个节点的直接子节点（格式化给记号定角色、LSP 找光标处的节点和大纲都用它）
#include "syntax/ast.h"

namespace bs {

using llvm::cast;

namespace {

void attrs(llvm::ArrayRef<Attr> as, llvm::function_ref<void(const Node *)> f) {
    for (const Attr &a : as)
        for (const Node *x : a.args) f(x);
}

void params(llvm::ArrayRef<Param> ps, llvm::function_ref<void(const Node *)> f) {
    for (const Param &p : ps) {
        attrs(p.attrs, f);
        f(p.type);
        f(p.value);
    }
}

void fields(llvm::ArrayRef<FieldDecl> fs, llvm::function_ref<void(const Node *)> f) {
    for (const FieldDecl &d : fs) {
        attrs(d.attrs, f);
        f(d.type);
        f(d.value);
    }
}

} // namespace

void for_each_child(const Node *n, llvm::function_ref<void(const Node *)> visit) {
    if (!n) return;
    auto f = [&](const Node *c) {
        if (c) visit(c);
    };
    auto all = [&](llvm::ArrayRef<Node *> xs) {
        for (const Node *x : xs) f(x);
    };
    switch (n->kind) {
    case NK::ident: case NK::int_lit: case NK::float_lit: case NK::char_lit: case NK::string_lit: case NK::bool_lit: case NK::null_lit:
    case NK::undefined_lit: case NK::unreachable_lit: case NK::self_type: case NK::enum_lit: case NK::error_lit: case NK::take_expr:
    case NK::continue_expr: case NK::infer_type: case NK::error_set_type: case NK::import_decl: case NK::unsupported: case NK::error_node:
        break;
    case NK::istring:
        for (const IStringPart &p : cast<IString>(n)->parts) f(p.expr);
        break;
    case NK::anon_init:
        for (const InitItem &i : cast<AnonInit>(n)->items) f(i.value);
        break;
    case NK::typed_init: {
        auto *t = cast<TypedInit>(n);
        f(t->type);
        for (const InitItem &i : t->items) f(i.value);
        break;
    }
    case NK::field: f(cast<Field>(n)->base); break;
    case NK::index: {
        auto *x = cast<Index>(n);
        f(x->base), f(x->index), all(x->more);
        break;
    }
    case NK::slice: {
        auto *s = cast<SliceExpr>(n);
        f(s->base), f(s->lo), f(s->hi);
        break;
    }
    case NK::deref: f(cast<Deref>(n)->base); break;
    case NK::unwrap: f(cast<Unwrap>(n)->base); break;
    case NK::try_expr: f(cast<Try>(n)->value); break;
    case NK::catch_expr: f(cast<Catch>(n)->lhs), f(cast<Catch>(n)->rhs); break;
    case NK::call: {
        auto *c = cast<Call>(n);
        f(c->callee), all(c->args), f(c->trailing);
        break;
    }
    case NK::builtin_call: all(cast<BuiltinCall>(n)->args); break;
    case NK::binary: f(cast<Binary>(n)->lhs), f(cast<Binary>(n)->rhs); break;
    case NK::unary: f(cast<Unary>(n)->operand); break;
    case NK::as_expr: f(cast<AsExpr>(n)->value), f(cast<AsExpr>(n)->type); break;
    case NK::in_expr: f(cast<InExpr>(n)->value), f(cast<InExpr>(n)->set); break;
    case NK::distinct_type: f(cast<DistinctExpr>(n)->base); break;
    case NK::lambda: {
        auto *l = cast<Lambda>(n);
        for (const LambdaParam &p : l->params) f(p.type);
        f(l->body);
        break;
    }
    case NK::fn_type: all(cast<FnTypeExpr>(n)->params), f(cast<FnTypeExpr>(n)->ret); break;
    case NK::comptime_expr: f(cast<Comptime>(n)->value); break;
    case NK::query: {
        auto *q = cast<Query>(n);
        for (const QueryClause &c : q->clauses) {
            f(c.expr), f(c.key_l), f(c.key_r);
            for (const OrderKey &k : c.keys) f(k.expr);
        }
        f(q->select), f(q->group_key), f(q->alloc);
        break;
    }
    case NK::if_expr: {
        auto *i = cast<If>(n);
        f(i->cond), f(i->then), f(i->otherwise);
        break;
    }
    case NK::block: all(cast<Block>(n)->stmts); break;
    case NK::while_loop: {
        auto *w = cast<While>(n);
        attrs(w->attrs, f);
        f(w->cond), f(w->cont), f(w->body);
        break;
    }
    case NK::for_loop: {
        auto *l = cast<For>(n);
        attrs(l->attrs, f);
        all(l->operands), f(l->body);
        break;
    }
    case NK::range: f(cast<Range>(n)->lo), f(cast<Range>(n)->hi); break;
    case NK::switch_expr: {
        auto *s = cast<Switch>(n);
        f(s->operand);
        for (const Prong &p : s->prongs) all(p.items), f(p.guard), f(p.body);
        break;
    }
    case NK::switch_range: f(cast<SwitchRange>(n)->lo), f(cast<SwitchRange>(n)->hi); break;
    case NK::return_expr: f(cast<Return>(n)->value); break;
    case NK::yield_expr: f(cast<Yield>(n)->value); break;
    case NK::await_expr: f(cast<Await>(n)->value); break;
    case NK::break_expr: f(cast<Break>(n)->value); break;
    case NK::ptr_type: f(cast<PtrTypeExpr>(n)->elem); break;
    case NK::slice_type: f(cast<SliceTypeExpr>(n)->elem); break;
    case NK::array_type: f(cast<ArrayTypeExpr>(n)->len), f(cast<ArrayTypeExpr>(n)->elem); break;
    case NK::optional_type: f(cast<OptionalTypeExpr>(n)->elem); break;
    case NK::container_type: {
        auto *c = cast<ContainerTypeExpr>(n);
        f(c->tag);
        fields(c->fields, f);
        all(c->decls);
        break;
    }
    case NK::interface_type: {
        auto *i = cast<InterfaceExpr>(n);
        for (const FnDecl *m : i->methods) f(m);
        all(i->uses);
        fields(i->assoc, f);
        break;
    }
    case NK::error_union_type: f(cast<ErrorUnionTypeExpr>(n)->set), f(cast<ErrorUnionTypeExpr>(n)->payload); break;
    case NK::var_decl: {
        auto *v = cast<VarDecl>(n);
        attrs(v->attrs, f);
        params(v->params, f);
        all(v->scope_args);
        f(v->type), f(v->value);
        break;
    }
    case NK::fn_decl: {
        auto *d = cast<FnDecl>(n);
        attrs(d->attrs, f);
        params(d->params, f);
        for (const WhereItem &w : d->where) f(w.subject), f(w.iface);
        f(d->ret), f(d->body);
        break;
    }
    case NK::use_decl: f(cast<UseDecl>(n)->target); break;
    case NK::test_decl: {
        auto *t = cast<TestDecl>(n);
        if (t->table) f(t->table); // 表测试的体就是 table 的体
        else f(t->body);
        break;
    }
    case NK::defer_stmt: f(cast<Defer>(n)->body); break;
    case NK::assign: f(cast<Assign>(n)->lhs), f(cast<Assign>(n)->rhs); break;
    }
}

void walk(const Node *n, llvm::function_ref<void(const Node *)> visit) {
    if (!n) return;
    visit(n);
    for_each_child(n, [&](const Node *c) { walk(c, visit); });
}

} // namespace bs

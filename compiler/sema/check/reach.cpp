// 按需检查（用户 2026-12-11 定，build.md 第 1 节）：根包的函数照旧都查，依赖包（std 和别的包）里声明的只定签名、
// 体等用到了才查（Function::body_pending）。每查完一个要生成的体，走一遍它的 HIR：调的、取地址 / 当 Fn 的、接口的函数表、
// awaiter 的挂起点用到的函数 want（还没查的排进它模块的队列，check() 反复跑到没有新的）；读到的全局变量走它的初值。
// 和生成时引用函数的地方一一对应（emit_ir 的 declare）；生成跳过从没人用到的。
#include "sema/check/checker.h"

namespace bs::sema {

void Checker::want(hir::Function *fn) {
    if (!fn) return;
    if (reach_visit_) { // 只是在算运行时走得到的（report_escapes）
        (*reach_visit_)(fn);
        return;
    }
    if (fn->body_pending) {
        fn->body_pending = false;
        W.mods[fn->module]->queue_body(fn); // 查完以后 check_bodies 会走它
    } else if (fn->body) {
        reach(fn); // 已经查过的（lambda 在外层里就地查、编译期求值时查的）
    }
}

void Checker::reach(hir::Function *fn) {
    if (!fn->body || !W.reached.insert(fn).second) return;
    reach_stmt(fn->body);
}

// 所有全局变量的初值（生成时都写出来，初值里可能放着函数的地址）
void Checker::reach_globals() {
    for (size_t i = 0; i < P.globals.size(); i++) // 走的时候可能造出新的：按下标
        if (W.reached_globals.insert(P.globals[i]).second) reach_expr(P.globals[i]->init);
}

void Checker::reach_stmt(hir::Stmt *s) {
    if (!s) return;
    switch (s->kind) {
    case hir::SK::expr: reach_expr(cast<hir::ExprStmt>(s)->expr); break;
    case hir::SK::var: reach_expr(cast<hir::VarStmt>(s)->init); break;
    case hir::SK::assign: {
        auto *a = cast<hir::AssignStmt>(s);
        reach_expr(a->lhs);
        reach_expr(a->rhs);
        break;
    }
    case hir::SK::compound_assign: {
        auto *a = cast<hir::CompoundAssign>(s);
        reach_expr(a->lhs);
        reach_expr(a->rhs);
        break;
    }
    case hir::SK::block:
        for (hir::Stmt *x : cast<hir::Block>(s)->stmts) reach_stmt(x);
        break;
    case hir::SK::if_: {
        auto *i = cast<hir::IfStmt>(s);
        reach_expr(i->cond);
        reach_stmt(i->then);
        reach_stmt(i->otherwise);
        break;
    }
    case hir::SK::while_: {
        auto *w = cast<hir::WhileStmt>(s);
        reach_expr(w->cond);
        reach_stmt(w->cont);
        reach_stmt(w->body);
        reach_stmt(w->on_exit);
        break;
    }
    case hir::SK::break_: reach_expr(cast<hir::BreakStmt>(s)->code); break;
    case hir::SK::return_: reach_expr(cast<hir::ReturnStmt>(s)->value); break;
    case hir::SK::yield: reach_expr(cast<hir::YieldStmt>(s)->value); break;
    case hir::SK::defer: reach_stmt(cast<hir::DeferStmt>(s)->body); break;
    case hir::SK::switch_: {
        auto *w = cast<hir::SwitchStmt>(s);
        reach_expr(w->subject);
        for (hir::SwitchCase &c : w->cases) reach_stmt(c.body);
        reach_stmt(w->otherwise);
        break;
    }
    case hir::SK::same_len: {
        auto *l = cast<hir::SameLenStmt>(s);
        reach_expr(l->a);
        reach_expr(l->b);
        break;
    }
    case hir::SK::continue_: case hir::SK::unreachable: case hir::SK::err_trace: case hir::SK::take_state: break;
    }
}

void Checker::reach_expr(hir::Expr *e) {
    if (!e) return;
    switch (e->kind) {
    case hir::EK::call: {
        auto *c = cast<hir::Call>(e);
        want(c->callee);
        for (hir::Expr *a : c->args) reach_expr(a);
        break;
    }
    case hir::EK::make_closure: {
        auto *m = cast<hir::MakeClosure>(e);
        want(m->fn);
        reach_expr(m->ctx);
        break;
    }
    case hir::EK::fn_ref: want(cast<hir::FnRef>(e)->fn); break;
    case hir::EK::make_iface: {
        auto *m = cast<hir::MakeIface>(e);
        for (hir::Function *f : m->slots) want(f);
        reach_expr(m->ptr);
        break;
    }
    case hir::EK::await_: {
        auto *a = cast<hir::Await>(e);
        want(a->suspend);
        reach_expr(a->task);
        break;
    }
    case hir::EK::global: {
        hir::Global *g = cast<hir::GlobalRef>(e)->global;
        if (!reach_visit_ && W.reached_globals.insert(g).second) reach_expr(g->init); // 常量里可能放着函数的地址
        break;
    }
    case hir::EK::take: reach_expr(cast<hir::Take>(e)->ref); break;
    case hir::EK::expect: {
        auto *x = cast<hir::Expect>(e);
        reach_expr(x->ok);
        reach_expr(x->lhs);
        reach_expr(x->rhs);
        break;
    }
    case hir::EK::field: reach_expr(cast<hir::FieldRef>(e)->base); break;
    case hir::EK::index: {
        auto *i = cast<hir::IndexRef>(e);
        reach_expr(i->base);
        reach_expr(i->index);
        break;
    }
    case hir::EK::slice: {
        auto *s = cast<hir::SliceOf>(e);
        reach_expr(s->base);
        reach_expr(s->lo);
        reach_expr(s->hi);
        break;
    }
    case hir::EK::len: reach_expr(cast<hir::Len>(e)->base); break;
    case hir::EK::deref: reach_expr(cast<hir::Deref>(e)->ptr); break;
    case hir::EK::addr_of: reach_expr(cast<hir::AddrOf>(e)->place); break;
    case hir::EK::binary: {
        auto *b = cast<hir::Binary>(e);
        reach_expr(b->lhs);
        reach_expr(b->rhs);
        break;
    }
    case hir::EK::unary: reach_expr(cast<hir::Unary>(e)->operand); break;
    case hir::EK::compare: {
        auto *c = cast<hir::Compare>(e);
        reach_expr(c->lhs);
        reach_expr(c->rhs);
        break;
    }
    case hir::EK::logical: {
        auto *l = cast<hir::Logical>(e);
        reach_expr(l->lhs);
        reach_expr(l->rhs);
        break;
    }
    case hir::EK::cast: reach_expr(cast<hir::Cast>(e)->value); break;
    case hir::EK::struct_init:
        for (hir::Expr *f : cast<hir::StructInit>(e)->fields) reach_expr(f);
        break;
    case hir::EK::array_init:
        for (hir::Expr *x : cast<hir::ArrayInit>(e)->elems) reach_expr(x);
        break;
    case hir::EK::if_expr: {
        auto *i = cast<hir::IfExpr>(e);
        reach_expr(i->cond);
        reach_expr(i->then);
        reach_expr(i->otherwise);
        break;
    }
    case hir::EK::tag_of: reach_expr(cast<hir::TagOf>(e)->base); break;
    case hir::EK::payload: reach_expr(cast<hir::PayloadRef>(e)->base); break;
    case hir::EK::union_init: reach_expr(cast<hir::UnionInit>(e)->payload); break;
    case hir::EK::opt_wrap: reach_expr(cast<hir::OptWrap>(e)->value); break;
    case hir::EK::opt_has: reach_expr(cast<hir::OptHas>(e)->opt); break;
    case hir::EK::opt_value: reach_expr(cast<hir::OptValue>(e)->opt); break;
    case hir::EK::err_wrap_ok: reach_expr(cast<hir::ErrWrapOk>(e)->value); break;
    case hir::EK::err_wrap_err: reach_expr(cast<hir::ErrWrapErr>(e)->code); break;
    case hir::EK::err_is_err: reach_expr(cast<hir::ErrIsErr>(e)->eu); break;
    case hir::EK::err_code: reach_expr(cast<hir::ErrCode>(e)->eu); break;
    case hir::EK::err_value: reach_expr(cast<hir::ErrValue>(e)->eu); break;
    case hir::EK::stmt_expr: {
        auto *x = cast<hir::StmtExpr>(e);
        reach_stmt(x->body);
        reach_expr(x->value);
        break;
    }
    case hir::EK::error_name: reach_expr(cast<hir::ErrorName>(e)->code); break;
    case hir::EK::enum_name: reach_expr(cast<hir::EnumName>(e)->value); break;
    case hir::EK::intrinsic:
        for (hir::Expr *a : cast<hir::Intrinsic>(e)->args) reach_expr(a);
        break;
    case hir::EK::call_value: {
        auto *c = cast<hir::CallValue>(e);
        reach_expr(c->callee);
        for (hir::Expr *a : c->args) reach_expr(a);
        break;
    }
    case hir::EK::hash: {
        auto *h = cast<hir::Hash>(e);
        reach_expr(h->a);
        reach_expr(h->b);
        break;
    }
    case hir::EK::iface_call: {
        auto *c = cast<hir::IfaceCall>(e);
        reach_expr(c->iface);
        for (hir::Expr *a : c->args) reach_expr(a);
        break;
    }
    case hir::EK::const_slice: reach_expr(cast<hir::ConstSlice>(e)->array); break;
    case hir::EK::type_value: case hir::EK::make_type: case hir::EK::size_of: case hir::EK::local:
    case hir::EK::int_const: case hir::EK::float_const: case hir::EK::bool_const: case hir::EK::str_const: case hir::EK::undef:
    case hir::EK::opt_none: case hir::EK::error_const: case hir::EK::current_error: break;
    }
}

} // namespace bs::sema

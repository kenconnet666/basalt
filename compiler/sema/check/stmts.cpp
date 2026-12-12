// 函数体和语句：作用域和局部变量、赋值、解构、捕获、scope 变量和 take、io.print
#include "sema/check/checker.h"

namespace bs::sema {

hir::Local *Checker::find_local(StringRef name) {
    for (auto it = scopes_.rbegin(); it != scopes_.rend(); ++it) {
        auto f = it->find(name);
        if (f != it->end()) return f->second;
    }
    return nullptr;
}

// 编译期就知道走不到、没有查的代码（if (builtin.os == .windows) 的另一支）：只看写法，里面出现的名字对应的局部变量、
// 本模块的声明记成用过（不然只在那支里用的参数、import 会报 S103 / S102）
void Checker::mark_used_in(const Node *n) {
    if (!n) return;
    walk(n, [&](const Node *c) {
        auto *id = dyn_cast<Ident>(c);
        if (!id) return;
        if (hir::Local *l = find_local(id->name)) l->used = true;
        else if (Symbol *s = own_symbol(id->name)) s->used = true;
    });
}

void Checker::skipped(const Node *n) {
    if (!n) return;
    mark_used_in(n);
    shadow_check(n);
}

// LSP（索引、补全开着）：不查的那支也试着查一遍，只为它里面的名字的着色、跳转、悬停、补全。报的错、造的 lambda、
// 登记的局部变量都去掉，结果不要（同 lambda_body_type 的试查）；按运行时的分支查（里面改不了 comptime var，
// 不然会改掉真走的代码看到的值）。captures：inline for 一遍都不转时体里的捕获（绑成给定类型的局部变量）
void Checker::shadow_check(const Node *n, const std::vector<std::pair<const Capture *, Type *>> &captures) {
    if (!n || !(W.opts.index || W.opts.probe)) return;
    size_t diags = D.count(), fns = P.functions.size(), locals = fn_locals_.size(), owned = owned_locals_.size();
    DepthGuard rt(runtime_depth_);
    DepthGuard sh(W.shadow);
    scopes_.emplace_back();
    for (auto &[c, t] : captures)
        if (c && !c->destructure && c->name != "_") scopes_.back()[c->name] = declare_local(c->name, c->span, t, false);
    if (!loops_.empty() || captures.empty()) (void)branch(n);
    else {
        loops_.push_back({StringRef(), P.make<hir::WhileStmt>(n->span), false}); // 体里的 break / continue 有地方去
        (void)branch(n);
        loops_.pop_back();
    }
    scopes_.pop_back();
    D.truncate(diags);
    drop_trial_fns(fns);
    fn_locals_.resize(locals);
    owned_locals_.resize(owned);
}

void Checker::shadow_expr(const Node *n) {
    if (!n || !(W.opts.index || W.opts.probe)) return;
    size_t diags = D.count(), fns = P.functions.size(), locals = fn_locals_.size();
    DepthGuard rt(runtime_depth_);
    DepthGuard sh(W.shadow);
    (void)check(n, nullptr);
    D.truncate(diags);
    drop_trial_fns(fns);
    fn_locals_.resize(locals);
}

bool Checker::resource_type(Type *t) {
    auto *nt = dyn_cast_or_null<NamedType>(t);
    return nt && nt->methods.count("deinit");
}

// 值是不是从别处复制来的（还归那里管）：字段、元素、*p、联合的载荷、全局变量
const char *Checker::copied_from(const hir::Expr *e) {
    while (e) {
        switch (e->kind) {
        case hir::EK::cast: e = cast<hir::Cast>(e)->value; continue;
        case hir::EK::opt_value: e = cast<hir::OptValue>(e)->opt; continue;
        case hir::EK::field: return "the struct it's a field of";
        case hir::EK::index: return "the array or slice it's an element of";
        case hir::EK::deref: return "the place the pointer points to";
        case hir::EK::payload: return "the union it came out of";
        case hir::EK::global: return "the global variable";
        default: return nullptr; // 别的局部变量：var b = a; 多半是把 a 交给 b（Zig 也这样），不算复制
        }
    }
    return nullptr;
}

hir::Local *Checker::declare_local(StringRef name, Span span, Type *type, bool is_mut) {
    auto *l = P.make<hir::Local>();
    l->name = name.str();
    l->span = span;
    l->type = type;
    l->is_mut = is_mut;
    if (!frames_.empty()) local_frames_[l] = (unsigned)frames_.size(); // lambda 里声明的
    if (name == "_") return l;
    index_decl(span, name, SymbolKind::local, is_mut);
    check_name(name, span, "variable", false);
    fn_locals_.push_back(l);
    if (hir::Local *prev = find_local(name)) {
        D.error("S003", span, "'" + name + "' shadows another local; give it another name");
        D.note(prev->span, "the other one is here");
    } else if (Symbol *s = own_symbol(name); s && s->kind != Symbol::Kind::builtin_module) {
        D.error("S003", span, "'" + name + "' shadows a declaration of this module; give it another name");
    }
    scopes_.back()[name] = l;
    return l;
}

hir::Local *Checker::hidden_local(StringRef name, Type *type, Span span, bool is_mut) {
    auto *l = P.make<hir::Local>();
    l->name = name.str();
    l->type = type;
    l->span = span;
    l->is_mut = is_mut;
    l->hidden = true;
    return l;
}

void Checker::check_body(hir::Function *fn) {
    if (fn->body) return; // 编译期求值调到时已经查过了
    if (W.shadow_fns.count(fn)) { // 试查时排进来的（不走的那支里造的实例的方法）：也是试查
        size_t diags = D.count();
        ++W.shadow;
        W.shadow_fns.erase(fn);
        check_body(fn);
        --W.shadow;
        D.truncate(diags);
        return;
    }
    body_errors_ = D.errors();
    size_t first_diag = D.count();
    env_ = fn_env_.lookup(fn);
    self_type_ = fn_self_.lookup(fn);
    iface_ctx_ = fn_iface_.lookup(fn);
    // 同一个模板的别的实例不再报警告（第一个实例报过了）
    quiet_warnings_ = (env_ || self_type_) && !warned_templates_.insert(fn->decl).second;
    unsigned errs = D.errors();
    size_t mark = ct_error_mark_;
    ct_error_mark_ = SIZE_MAX;
    live_defers_ = 0; // 函数体最外层的 defer 不经 block()：每个函数从 0 起
    if (fn->version_of && fn == fn->version_of->versions.front()) version_mark_ = D.count(); // 多版本：几个版本是同一段体
    check_body_inner(fn);
    if (fn->version_of && fn == fn->version_of->versions.back()) D.dedupe(version_mark_);
    live_defers_ = 0;
    if (ct_error_mark_ != SIZE_MAX && fn->decl) D.drop_since(ct_error_mark_, fn->decl->span); // #compile_error 以后连带的错不报（同 Zig）
    ct_error_mark_ = mark;
    fn->has_errors = D.errors() > errs;
    quiet_warnings_ = false;
    env_ = nullptr;
    self_type_ = nullptr;
    iface_ctx_ = nullptr;
    if (auto it = instance_site_.find(fn); it != instance_site_.end() && D.count() > first_diag) {
        // 泛型类型的方法：先指到第一次调它的地方（用的人要看的），再指到类型写出来的地方
        if (auto c = W.first_call.find(fn); fn->owner && c != W.first_call.end()) D.note_since(first_diag, c->second, "in '" + fn->display + "', called here");
        D.note_since(first_diag, it->second, "in the instance '" + fn->display + "' made here");
    }
}

void Checker::check_body_inner(hir::Function *fn) {
    cur_fn_ = fn;
    cur_struct_ = fn->owner;
    scopes_.clear();
    scopes_.emplace_back();
    for (hir::Local *p : fn->params) {
        if (p->name == "_") continue;
        if (scopes_.back().count(p->name)) D.error("S003", p->span, "parameter '" + p->name + "' is declared twice");
        else if (Symbol *s = own_symbol(p->name); s && s->kind != Symbol::Kind::builtin_module)
            D.error("S003", p->span, "parameter '" + p->name + "' shadows a declaration of this module; give it another name");
        scopes_.back()[p->name] = p;
    }
    const FnDecl *f = fn->decl;
    Type *ret = fn->type->ret;
    if (f->is_async) async_fn(fn);
    auto *body = P.make<hir::Block>(f->body->span);
    if (f->is_arrow) {
        hir::Expr *v = expr(f->body, ret->kind == TK::void_ ? nullptr : ret);
        if (ret->kind == TK::void_) body->stmts.push_back(P.make<hir::ExprStmt>(f->body->span, v));
        else body->stmts.push_back(make_return(f->body->span, v));
    } else {
        push_stmts(body, cast<Block>(f->body)->stmts);
    }
    fn->body = body;
    finish_body(fn, f->body->span, f->name);
}

// test "名字" { … } / 表测试：体前面绑上 cases[第几组] 的捕获
void Checker::check_test(hir::Function *fn, const TestDecl *t, size_t index) {
    body_errors_ = D.errors();
    cur_fn_ = fn;
    cur_struct_ = nullptr;
    scopes_.clear();
    scopes_.emplace_back();
    auto *body = P.make<hir::Block>(t->body->span);
    if (t->fuzz && fn->params[0]->name != "_") scopes_.back()[fn->params[0]->name] = fn->params[0];
    if (t->table) P.tests[index].cases = table_case(fn, t->table, body);
    if (auto *b = dyn_cast<Block>(t->body)) {
        push_stmts(body, b->stmts);
    } else {
        push_stmt(body, t->body);
    }
    fn->body = body;
    finish_body(fn, t->body->span, fn->display);
}

// 表测试的头 for (cases) |c|：cases 是数组或者指向数组的指针（组数编译期就知道，build.md 第 3 节），
// 捕获同 for 的（|c|、|*c|、解构）；返回组数
u32 Checker::table_case(hir::Function *fn, const For *f, hir::Block *body) {
    auto fail = [&] {
        for (const Capture &c : f->captures) declare_failed(c);
        return 0u;
    };
    if (f->operands.size() != 1 || f->captures.size() != 1 || isa<Range>(f->operands[0])) {
        D.error("S002", f->span, "a table test takes one array of cases and one capture: 'test \"…\" for (cases) |c| { … }'");
        return fail();
    }
    hir::Expr *xs = check(f->operands[0], nullptr);
    Type *t = xs->type;
    if (auto *p = dyn_cast<PointerType>(t); p && !p->many && isa<ArrayType>(p->elem)) {
        xs = P.make<hir::Deref>(p->elem, xs->span, xs);
        t = p->elem;
    }
    auto *at = dyn_cast<ArrayType>(t);
    if (!at) {
        if (t->kind != TK::error)
            D.error("S002", f->operands[0]->span, "a table test needs an array of cases (its length is known when compiling), found " + type_name(xs->type));
        return fail();
    }
    if (!is_place(xs)) {
        hir::Local *tmp = hidden_local("__cases", at, xs->span, false);
        body->stmts.push_back(P.make<hir::VarStmt>(xs->span, tmp, xs));
        xs = P.make<hir::LocalRef>(xs->span, tmp);
    }
    const Capture &c = f->captures[0];
    hir::Expr *v = P.make<hir::IndexRef>(at->elem, c.span, xs, P.make<hir::LocalRef>(c.span, fn->params[0]), false); // 运行时只给 0..组数
    if (c.by_ref && !c.destructure) v = addr_of(v, c.span);
    bind_capture(c, v, body);
    return (u32)at->len;
}

// 协程的帧从 std.core.co 的 frame_alloc / frame_free 来（mem.Gpa 的线程堆）：第一次碰到协程时找到记进 P，
// 每个有协程的模块都标一下用到了（外部链接）
void Checker::need_frames(Span at) {
    if (!P.frame_alloc) {
        Symbol *a = std_decl("std.core.concurrent.co", "frame_alloc"), *f = std_decl("std.core.concurrent.co", "frame_free");
        if (!a || !f || a->kind != Symbol::Kind::fn || f->kind != Symbol::Kind::fn || !a->fn || !f->fn || !a->fn->type || !f->fn->type) {
            D.error("S004", at, "coroutines need std.core.co (import std.core.co)");
            return;
        }
        P.frame_alloc = a->fn;
        P.frame_free = f->fn;
        want(a->fn); // 生成时协程调它们（HIR 里没有这两个调用）
        want(f->fn);
    }
    use(P.frame_alloc);
    use(P.frame_free);
}

// async fn（syntax.md 第 19.1 节）：返回类型决定是哪种协程。第七批先做生成器：返回类型里有 pub const Yield = T（co.Gen(T)），
// 体里 yield 出 T、return; 结束。编译器只认这个约定（自己定的：不写死 std 的名字，以后自己的生成器类型也能用）；
// 返回类型的第一个字段放协程的句柄（*anyopaque）
void Checker::async_fn(hir::Function *fn) {
    const FnDecl *f = fn->decl;
    if (f->is_inline || f->is_extern || f->is_export || f->is_arrow) {
        D.error("S002", f->name_span, "an async fn has a block body and can't be inline, extern or export");
        if (f->is_extern || f->is_arrow) return; // 别的照生成器查体（报过错了，不会生成），不连着报
    }
    need_frames(f->name_span);
    auto *st = dyn_cast<StructType>(fn->type->ret);
    bool handle = st && !st->fields.empty() && isa<PointerType>(st->fields[0].type);
    if (Symbol *y = handle ? type_member(st, "Yield") : nullptr; y && y->kind == Symbol::Kind::type) {
        fn->yields = y->type; // 生成器
        return;
    }
    // 任务：pub const Output = T、pub const Promise = P（P 的字段 0 是 T、字段 1 是等它的协程 ?*anyopaque）；
    // 流：pub const Item = T、同样的 Promise（字段 0 放最近 yield 的值），体里既 yield 又 await、return; 结束
    Symbol *pr = handle ? type_member(st, "Promise") : nullptr;
    auto *ps = pr && pr->kind == Symbol::Kind::type ? dyn_cast<StructType>(pr->type) : nullptr;
    auto promise_of = [&](Symbol *v) { return v && v->kind == Symbol::Kind::type && ps && ps->fields.size() >= 2 && ps->fields[0].type == v->type; };
    if (Symbol *o = handle ? type_member(st, "Output") : nullptr; promise_of(o)) {
        fn->output = o->type;
        fn->promise = ps;
        return;
    }
    if (Symbol *it = handle ? type_member(st, "Item") : nullptr; promise_of(it)) {
        fn->yields = it->type;
        fn->output = T.void_t();
        fn->promise = ps;
        return;
    }
    if (fn->type->ret->kind != TK::error)
        D.error("S002", f->ret ? f->ret->span : f->name_span, "an async fn returns a generator 'co.Gen(T)', a task 'co.Task(T)' or a stream 'co.Stream(T)', found " + type_name(fn->type->ret));
}

// 流的约定（有 pub const Item = T 和 Promise）：是就给出 promise 和 T
StructType *Checker::stream_promise(Type *t, Type **item) {
    auto *st = dyn_cast<StructType>(t);
    if (!st || st->fields.empty() || !isa<PointerType>(st->fields[0].type)) return nullptr;
    Symbol *it = type_member(st, "Item"), *pr = type_member(st, "Promise");
    auto *ps = pr && pr->kind == Symbol::Kind::type ? dyn_cast<StructType>(pr->type) : nullptr;
    if (!it || it->kind != Symbol::Kind::type || !ps || ps->fields.size() < 2 || ps->fields[0].type != it->type) return nullptr;
    *item = it->type;
    return ps;
}

// for await (s) |x| body（只在任务 / 流里）：s 是流，展开成
//   { var __s = s; defer #coro_destroy(__s.handle);
//     while (true) { await 只恢复 __s; if (#coro_done(__s.handle)) break; const x = #coro_promise(__s.handle, P).value; body } }
// 流归这个循环（结束、break、return 时放掉它的帧）
hir::Stmt *Checker::await_for(const For *f, hir::Block *outer) {
    Span s = f->span;
    if (!cur_fn_ || !cur_fn_->promise) {
        D.error("S013", s, "'for await' is only inside an async fn that returns a task or a stream");
        return outer;
    }
    if (defer_depth_ || paste_target()) D.error("S013", s, "'for await' can't be inside a defer block or an inline fn's body");
    if (f->operands.size() != 1) {
        D.error("S010", s, "'for await' takes one stream");
        return outer;
    }
    hir::Expr *src = check(f->operands[0], nullptr);
    if (src->type->kind == TK::error) return outer;
    Type *item = nullptr;
    StructType *ps = stream_promise(src->type, &item);
    if (!ps) {
        D.error("S002", f->operands[0]->span, "'for await' takes a stream 'co.Stream(T)', found " + type_name(src->type));
        return outer;
    }
    if (auto *r = dyn_cast<hir::LocalRef>(src)) r->local->released = true; // 交给循环了
    auto *st = cast<StructType>(src->type);
    hir::Local *sl = hidden_local("__stream", st, s, true);
    outer->stmts.push_back(P.make<hir::VarStmt>(s, sl, src));
    auto ref = [&] { return P.make<hir::LocalRef>(s, sl); };
    auto handle = [&] { return P.make<hir::FieldRef>(st->fields[0].type, s, ref(), 0u); };
    auto intr = [&](Type *t, hir::Intr op) { return P.make<hir::Intrinsic>(t, s, op, std::vector<hir::Expr *>{handle()}); };
    outer->stmts.push_back(P.make<hir::DeferStmt>(s, P.make<hir::ExprStmt>(s, intr(T.void_t(), hir::Intr::coro_destroy))));
    auto *loop = P.make<hir::WhileStmt>(s);
    loop_attrs(loop, f->attrs);
    auto *body = P.make<hir::Block>(f->body->span);
    auto *resume = P.make<hir::Await>(T.void_t(), s, ref(), ps);
    resume->resume_only = true;
    body->stmts.push_back(P.make<hir::ExprStmt>(s, resume));
    body->stmts.push_back(P.make<hir::IfStmt>(s, intr(T.bool_t(), hir::Intr::coro_done), P.make<hir::BreakStmt>(s, loop), nullptr));
    scopes_.emplace_back();
    if (f->captures.size() > 1) D.error("S010", s, "a for await has one capture: '|x|'");
    if (!f->captures.empty()) {
        const Capture &c = f->captures[0];
        if (c.by_ref) D.error("S016", c.span, "a stream gives values; '|*x|' needs a slice or an array");
        hir::Expr *pp = intr(T.pointer(ps, false), hir::Intr::coro_promise);
        bind_capture(c, P.make<hir::FieldRef>(item, c.span, P.make<hir::Deref>(ps, c.span, pp), 0u), body);
    }
    loops_.push_back({f->label, loop, false});
    hir::Stmt *inner = branch(f->body);
    loops_.pop_back();
    body->stmts.push_back(inner);
    scopes_.pop_back();
    loop->body = body;
    outer->stmts.push_back(loop);
    return outer;
}

// await t（syntax.md 第 19.1 节）：只在任务里（不在 defer、comptime、lambda、inline fn 的体里）；t 是任务（有 Output / Promise 的约定），
// 值是它的结果；await 以后 t 的帧就放掉了（任务只有一个主人）
hir::Expr *Checker::await_expr(const Await *n) {
    if (!cur_fn_ || !cur_fn_->promise) {
        D.error("S013", n->span, "'await' is only inside an async fn that returns a task 'co.Task(T)' or a stream 'co.Stream(T)'");
        return error_expr(n->span);
    }
    if (defer_depth_) D.error("S013", n->span, "'await' can't be inside a defer block");
    if (ct_block_depth_) D.error("S013", n->span, "'await' can't be inside a 'comptime { … }' block");
    if (paste_target()) D.error("S013", n->span, "'await' can't be inside an inline fn's body (it would suspend the caller)");
    hir::Expr *t = check(n->value, nullptr);
    if (t->type->kind == TK::error) return error_expr(n->span);
    auto *st = dyn_cast<StructType>(t->type);
    bool handle = st && !st->fields.empty() && isa<PointerType>(st->fields[0].type);
    Symbol *o = handle ? type_member(st, "Output") : nullptr, *pr = handle ? type_member(st, "Promise") : nullptr;
    auto *ps = pr && pr->kind == Symbol::Kind::type ? dyn_cast<StructType>(pr->type) : nullptr;
    if (!o || o->kind != Symbol::Kind::type || !ps || ps->fields.size() < 2) {
        if (hir::Expr *a = await_awaiter(t, n)) return a;
        D.error("S002", n->value->span, "'await' waits for a task 'co.Task(T)' or a value with 'await_suspend' / 'await_resume' methods, found " + type_name(t->type));
        return error_expr(n->span);
    }
    if (auto *r = dyn_cast<hir::LocalRef>(t)) r->local->released = true; // 交给 await 了：帧在它里面放掉
    return P.make<hir::Await>(o->type, n->span, t, ps);
}

// await x，x 不是任务：x 的类型（或者它指着的）有 await_suspend(self: *Self, h: *anyopaque) bool 和 await_resume(self: *Self) R
// （同 C++20 的 awaiter，syntax.md 第 19.1 节）。展开成
//     { var __awaiter = x; <挂起点：存下恢复点，调 __awaiter.await_suspend(自己的句柄)，返回 true 才挂起> }，值是 __awaiter.await_resume()
// x 是指针（await &op）时变量里放指针，方法照常经它调。不是这样的类型给空（调用方报错）
hir::Expr *Checker::await_awaiter(hir::Expr *x, const Await *n) {
    auto *p = dyn_cast<PointerType>(x->type);
    auto *nt = dyn_cast<NamedType>(p && !p->many ? p->elem : x->type);
    if (!nt || !nt->methods.count("await_suspend") || !nt->methods.count("await_resume")) return nullptr;
    Span s = n->span;
    hir::Function *sus = method_of(nt, "await_suspend");
    auto self_ok = [&](hir::Function *f) {
        auto *sp = f->type && !f->type->params.empty() ? dyn_cast<PointerType>(f->type->params[0]) : nullptr;
        return sp && !sp->many && sp->elem == nt;
    };
    auto *hp = sus->type && sus->type->params.size() == 2 ? dyn_cast<PointerType>(sus->type->params[1]) : nullptr;
    if (!self_ok(sus) || !hp || hp->many || hp->elem != T.anyopaque() || sus->type->ret->kind != TK::bool_) {
        D.error("S002", n->value->span, "'await' on " + type_name(nt) + ": its 'await_suspend' must be 'fn (self: *Self, h: *anyopaque) bool'");
        return error_expr(s);
    }
    hir::Function *res = method_of(nt, "await_resume");
    if (!self_ok(res) || res->type->params.size() != 1) {
        D.error("S002", n->value->span, "'await' on " + type_name(nt) + ": its 'await_resume' must be 'fn (self: *Self) T'");
        return error_expr(s);
    }
    hir::Local *l = hidden_local("__awaiter", x->type, s, true);
    auto *body = P.make<hir::Block>(s);
    body->stmts.push_back(P.make<hir::VarStmt>(s, l, x));
    hir::Expr *self = P.make<hir::LocalRef>(s, l);
    if (!p) self = P.make<hir::AddrOf>(T.pointer(nt, false), s, self);
    auto *point = P.make<hir::Await>(T.void_t(), s, self, nullptr);
    point->suspend = use(sus);
    body->stmts.push_back(P.make<hir::ExprStmt>(s, point));
    hir::Expr *value = method_call(P.make<hir::LocalRef>(s, l), "await_resume", {}, s);
    if (!value) return error_expr(s);
    return P.make<hir::StmtExpr>(value->type, s, body, value);
}

// 函数体里 return / try / errdefer 看的类型：任务是它的结果（返回类型 co.Task(T) 里只放句柄），别的就是返回类型
Type *Checker::body_ret(const hir::Function *fn) { return fn->promise ? fn->output : fn->type->ret; }

// 函数体查完：!void 走到末尾补上没错的 return，别的走得到末尾时报错
void Checker::finish_body(hir::Function *fn, Span body_span, StringRef name) {
    hir::Block *body = fn->body;
    Type *ret = body_ret(fn);
    auto *reu = dyn_cast<ErrorUnionType>(ret);
    bool void_err = reu && reu->payload->kind == TK::void_;
    Span end = body_span;
    end.begin = end.end > 0 ? end.end - 1 : end.end;
    if (void_err && !terminates(body)) body->stmts.push_back(P.make<hir::ReturnStmt>(end, P.make<hir::ErrWrapOk>(reu, end, nullptr)));
    if (fn->yields) {
        // 生成器：走到末尾就是结束（生成时是最后一次挂起），不要 return
    } else if (ret->kind != TK::void_ && ret->kind != TK::error && !void_err && !terminates(body)) {
        if (ret->kind == TK::noreturn) D.error("S014", end, "a noreturn function must not reach its end");
        else D.error("S014", end, "'" + name + "' returns " + type_name(ret) + " but this path reaches the end without 'return'");
    }
    warn_locals(fn);
    release_defers_.clear();
    scopes_.clear();
    cur_fn_ = nullptr;
}

// 没用到的局部变量和参数（S103；_ 开头的、_ = x; 过的不算）、有 deinit 却没释放也没交出去的局部变量（S106）
void Checker::warn_locals(hir::Function *fn) {
    if (D.errors() > body_errors_) { // 有错的函数不报：出错的表达式里用到的变量没记上，报了是连着的假警告
        fn_locals_.clear();
        owned_locals_.clear();
        release_hints_.clear();
        return;
    }
    auto unused = [&](hir::Local *l, const char *what) {
        if (l->used || l->hidden || l->name.empty() || l->name[0] == '_' || l->type->kind == TK::error) return;
        Diag *d = warn("S103", l->span, std::string(what) + "'" + l->name + "' is never used (write '_ = " + l->name + ";', or name it '_" + l->name + "' if that's on purpose)");
        std::string text = source_text(l->span); // 名字在位置的开头（参数 x: T）或结尾（捕获 |*x|）
        u32 at = text.starts_with(l->name) ? l->span.begin : text.ends_with(l->name) ? l->span.end - (u32)l->name.size() : ~0u;
        if (d && at != ~0u) d->fixes.push_back({"rename it to '_" + l->name + "'", {{Span{l->span.file, at, at}, "_"}}});
    };
    for (hir::Local *p : fn->params) unused(p, "parameter ");
    for (hir::Local *l : fn_locals_) unused(l, "");
    warn_release_hints();
    for (hir::Local *l : owned_locals_) {
        if (!l->used || l->released) continue;
        warn("S106", l->span, "'" + l->name + "' has a 'deinit' but is never released: add 'defer " + l->name + ".deinit(…);' right after it, or hand it over");
    }
    fn_locals_.clear();
    owned_locals_.clear();
}

// 一串语句：走不到的（return / break / continue / unreachable 后面的）警告一次（S104），照样查
void Checker::push_stmts(hir::Block *b, llvm::ArrayRef<Node *> stmts) {
    bool dead = false;
    for (size_t i = 0; i < stmts.size(); i++) {
        Node *s = stmts[i];
        if (!dead && !b->stmts.empty() && diverges(b->stmts.back())) {
            warn("S104", s->span, "this code is never reached");
            dead = true;
        }
        push_stmt(b, s);
    }
    note_release_hints(stmts); // 块里声明的变量还在作用域里
}

// x.deinit(…)（不带尾随块）：给出那个调用
static const Call *deinit_call(const Node *n, StringRef name) {
    auto *call = dyn_cast_or_null<Call>(n);
    auto *f = call ? dyn_cast<Field>(call->callee) : nullptr;
    auto *base = f ? dyn_cast<Ident>(f->base) : nullptr;
    return base && base->name == name && f->name == "deinit" && !call->trailing ? call : nullptr;
}

// n 里有没有放 name 之前就提前离开的 return / try（会跳过后面手动的 deinit）：块里先放了的、后面的出口不算；不进 lambda 的体
static bool skips_release(const Node *n, StringRef name) {
    if (!n || isa<Lambda>(n)) return false;
    if (isa<Return>(n) || isa<Try>(n)) return true;
    if (auto *b = dyn_cast<Block>(n)) {
        for (const Node *s : b->stmts) {
            if (deinit_call(s, name)) return false;
            if (skips_release(s, name)) return true;
        }
        return false;
    }
    bool found = false;
    for_each_child(n, [&](const Node *c) { found = found || skips_release(c, name); });
    return found;
}

// 块里 var x = …; 后面同一层的释放（照 Zig：紧跟着声明写 defer x.deinit(…)；函数查完时 x 没整个交出去过才报）：
// 声明和释放（defer 或者手动的 x.deinit(…)）之间有会跳过它的 return / try 是 S110（漏放）；defer 只是隔着几句是 S111（弱警告）
void Checker::note_release_hints(llvm::ArrayRef<Node *> stmts) {
    for (size_t i = 0; i < stmts.size(); i++) {
        auto *v = dyn_cast<VarDecl>(stmts[i]);
        if (!v || v->pattern || v->is_comptime || v->name.empty() || v->name == "_") continue;
        hir::Local *l = find_local(v->name);
        if (!l || !resource_type(l->type)) continue;
        for (size_t j = i + 1; j < stmts.size(); j++) {
            const Call *c = nullptr;
            auto *d = dyn_cast<Defer>(stmts[j]);
            if (d && !d->on_error && !d->capture) c = deinit_call(d->body, v->name);
            else if (!d) c = deinit_call(stmts[j], v->name);
            if (!c) continue;
            llvm::ArrayRef<Node *> between = stmts.slice(i + 1, j - i - 1);
            bool early = llvm::any_of(between, [&](const Node *s) { return skips_release(s, v->name); });
            bool movable = d && llvm::none_of(between, [](const Node *s) { return isa<Defer>(s); });
            if (early || (d && j > i + 1)) release_hints_.push_back({l, v, stmts[j], c, early, movable});
            break;
        }
    }
}

void Checker::warn_release_hints() {
    for (const ReleaseHint &h : release_hints_) {
        if (h.local->copied) continue; // 整个交出去过：放不放由那边管，不好说
        std::string x = h.decl->name.str(), call = source_text(h.call->span);
        bool manual = !isa<Defer>(h.release);
        Diag *d = h.early_exit
                      ? warn("S110", h.decl->name_span, "a 'return' or 'try' between '" + x + "' and its " + (manual ? "'" + call + "'" : "'defer'") +
                                                            " skips the release (a leak): write 'defer " + call + ";' right after the declaration (syntax.md section 10.1)")
                      : weak_warn("S111", h.decl->name_span, "'" + x + "' is released by a 'defer' a few lines down: put it right after the declaration, where it can't be skipped");
        if (!d || !h.movable) continue;
        auto [at, indent] = next_line(h.decl->span);
        if (at == ~0u) continue;
        d->fixes.push_back({"move the 'defer' right after the declaration",
                            {{Span{h.decl->span.file, at, at}, indent + "defer " + call + ";\n"}, {whole_lines(h.release->span), ""}}});
    }
    release_hints_.clear();
}

void Checker::push_stmt(hir::Block *b, const Node *n) {
    if (auto *v = dyn_cast<VarDecl>(n); v && v->pattern) return destructure_var(b, v); // 拆出来的变量登记在这一层
    if (hir::Stmt *s = stmt(n)) b->stmts.push_back(s);
}

hir::Block *Checker::block(const Block *n) {
    auto *b = P.make<hir::Block>(n->span);
    scopes_.emplace_back();
    unsigned defers = live_defers_; // 块里的 defer 出了块就跑完了
    size_t rdefers = release_defers_.size();
    push_stmts(b, n->stmts);
    live_defers_ = defers;
    release_defers_.resize(rdefers);
    scopes_.pop_back();
    return b;
}

// if / while / for 的体：块，或者一条语句（放进自己的块里，局部变量的作用域只到它）
hir::Stmt *Checker::branch(const Node *n) {
    if (auto *b = dyn_cast<Block>(n); b && b->label.empty()) return block(b);
    scopes_.emplace_back();
    unsigned defers = live_defers_;
    size_t rdefers = release_defers_.size();
    hir::Stmt *s = stmt(n);
    live_defers_ = defers;
    release_defers_.resize(rdefers);
    scopes_.pop_back();
    return s ? s : P.make<hir::Block>(n->span);
}

// return #tail f(x)（syntax.md 第 11 节，llvm.md 第 1 节）：保证尾调用，生成 musttail。LLVM 要调用方和被调的原型一样、被调的不碰调用方的栈，
// 所以（自己定的）：直接调一个函数、参数和返回值的类型和这个函数的一样、都不是放在内存里传的（结构体、数组按地址传，地址指着调用方的栈）、
// 这时没有要跑的 defer / scope 的释放、不在 inline fn 贴进来的体里。对不上都是编译错误（S011）；实参里取局部变量的地址是错的（查不全，文档写着）。
// 经 *fn 也行（解释器的分派表）：*fn 照 C 的约定调，参数和返回值只能是 C 和 basalt 传法一样的标量（32 / 64 位的整数、浮点、指针、
// 底下是 32 / 64 位整数的枚举）——两边的原型才一样，普通函数当 *fn 时也不用转接（转接函数里那次调用不是尾调用）；bool、8 / 16 位的整数
// C 的约定要扩展，不行；Fn 不行（调它先传上下文，和调用方的参数对不上）
hir::Stmt *Checker::tail_return(const BuiltinCall *b, Span span) {
    if (b->args.size() != 1 || !isa<Call>(b->args[0])) {
        D.error("S010", b->span, "'#tail' takes a call: 'return #tail f(x);'");
        return P.make<hir::ReturnStmt>(span, error_expr(b->span));
    }
    FnType *me = cur_fn_->type;
    hir::Expr *e = check(b->args[0], me->ret);
    auto fail = [&](const std::string &why) {
        D.error("S011", b->span, "'#tail' " + why);
        return P.make<hir::ReturnStmt>(span, error_expr(b->span));
    };
    if (e->type->kind == TK::error) return P.make<hir::ReturnStmt>(span, e);
    auto *call = dyn_cast<hir::Call>(e);
    auto *cv = dyn_cast<hir::CallValue>(e);
    if (cv && cv->closure) return fail("can't go through an 'Fn' value: calling it passes its context first, so it never matches this function's parameters (use a '*fn', e.g. a dispatch table of '*fn')");
    if ((!call && !cv) || (call && call->callee->is_extern)) return fail("calls a basalt function directly or through a '*fn' (not a C function or an interface method)");
    FnType *it = call ? call->callee->type : cv->lowered;
    bool same = it->ret == me->ret && it->params.size() == me->params.size();
    for (size_t i = 0; same && i < me->params.size(); i++) same = it->params[i] == me->params[i];
    if (!same) return fail("needs the callee to take and return the same types as '" + cur_fn_->display + "' (" + type_name(me) + "), found " + type_name(it));
    // 放在内存里传的：结构体（packed struct 是整数）、数组、联合、里面不是标量的 ?T / E!T
    auto in_memory = [&](Type *t) {
        if (auto *st = dyn_cast<StructType>(t)) return st->backing == nullptr;
        if (isa<ArrayType>(t) || isa<UnionType>(t)) return true;
        if (auto *o = dyn_cast<OptionalType>(t)) return !o->is_pointer() && (isa<StructType>(o->elem) || isa<ArrayType>(o->elem) || isa<UnionType>(o->elem));
        if (auto *u = dyn_cast<ErrorUnionType>(t)) return isa<StructType>(u->payload) || isa<ArrayType>(u->payload) || isa<UnionType>(u->payload);
        return false;
    };
    for (Type *p : me->params)
        if (in_memory(p)) return fail("can't pass " + type_name(p) + ": it goes by address into the caller's frame; pass a pointer");
    if (in_memory(me->ret)) return fail("can't return " + type_name(me->ret) + ": it goes through the caller's memory");
    if (cv) { // 经 *fn：C 的约定，只认两边传法一样的标量
        auto plain = [&](Type *t) {
            if (t->kind == TK::void_ || t->is_float() || isa<PointerType>(t)) return true;
            if (auto *o = dyn_cast<OptionalType>(t)) return o->is_pointer();
            if (auto *en = dyn_cast<EnumType>(t)) t = en->tag;
            if (auto *in = dyn_cast<IntType>(t)) return in->bits == 32 || in->bits == 64;
            return false;
        };
        for (Type *p : me->params)
            if (!plain(p)) return fail("through a '*fn' can only pass scalars that C passes the same way (32- or 64-bit integers, floats, pointers, enums over those), found " + type_name(p));
        if (!plain(me->ret)) return fail("through a '*fn' can only return a scalar that C returns the same way, found " + type_name(me->ret));
    }
    if (live_defers_) return fail("can't run while a defer is pending (it runs after the call)");
    if (paste_target()) return fail("doesn't apply inside an inline fn's pasted body");
    if (cv) {
        cv->tail = true;
        return P.make<hir::ReturnStmt>(span, cv);
    }
    call->tail = true;
    return P.make<hir::ReturnStmt>(span, call);
}

hir::Stmt *Checker::stmt(const Node *n) {
    if (!masks_.empty()) { // #where 的块里：只收给向量的赋值、局部常量和套着的 #where
        auto *bc = dyn_cast<BuiltinCall>(n);
        bool ok = isa<Assign>(n) || isa<VarDecl>(n) || (bc && bc->name == "where");
        if (!ok) {
            D.error("S002", n->span, "inside '#where' go assignments to vectors, local constants and another '#where' (every lane runs; control flow would leave some lanes behind)");
            return nullptr;
        }
    }
    switch (n->kind) {
    case NK::var_decl: return local_var(cast<VarDecl>(n));
    case NK::defer_stmt: {
        auto *d = cast<Defer>(n);
        Type *fret = paste_target() ? paste_target()->ret : body_ret(cur_fn_); // inline fn 里的：看它自己的返回类型
        auto *eu = dyn_cast<ErrorUnionType>(fret);
        if (d->on_error && !eu && fret->kind != TK::error)
            D.error("S002", n->span, "'errdefer' only runs when the function returns an error ('!T'); use 'defer'");
        ++defer_depth_;
        DepthGuard rt(runtime_depth_); // errdefer 走不走运行时才知道
        hir::Stmt *body = nullptr;
        if (d->on_error && d->capture && eu)
            body = capture_body(d->body, *d->capture, P.make<hir::CurrentError>(eu->set, d->capture->span)); // errdefer |e|
        else
            body = branch(d->body);
        --defer_depth_;
        ++live_defers_; // 这个块后面的 return 要先跑它
        if (!d->on_error)
            if (auto *c = dyn_cast<Call>(d->body); c && !c->trailing)
                if (auto *f = dyn_cast<Field>(c->callee); f && f->name == "deinit")
                    if (auto *id = dyn_cast<Ident>(f->base))
                        if (hir::Local *l = find_local(id->name)) release_defers_.push_back({l, d});
        return P.make<hir::DeferStmt>(n->span, body, d->on_error);
    }
    case NK::assign: return assign(cast<Assign>(n));
    case NK::block: {
        auto *b = cast<Block>(n);
        if (b->label.empty()) return block(b);
        auto *w = P.make<hir::WhileStmt>(n->span);
        w->once = true;
        loops_.push_back({b->label, w, true});
        w->body = block(b);
        loops_.pop_back();
        return w;
    }
    case NK::if_expr: {
        auto *i = cast<If>(n);
        if (i->capture || i->else_capture) {
            // if (opt) |v| A else B、if (res) |v| A else |e| B
            auto *outer = P.make<hir::Block>(n->span);
            hir::Expr *payload = nullptr, *err = nullptr;
            DepthGuard rt(runtime_depth_);
            hir::Expr *has = cond_capture(i->cond, i->capture, i->else_capture, outer, payload, err);
            hir::Stmt *then = i->capture ? capture_body(i->then, *i->capture, payload) : branch(i->then);
            hir::Stmt *otherwise = !i->otherwise ? nullptr
                                   : i->else_capture ? capture_body(i->otherwise, *i->else_capture, err)
                                                     : branch(i->otherwise);
            outer->stmts.push_back(P.make<hir::IfStmt>(n->span, has ? has : P.make<hir::BoolConst>(T.bool_t(), n->span, false), then, otherwise));
            return outer;
        }
        hir::Expr *cond = expr(i->cond, T.bool_t());
        if (auto *k = dyn_cast<hir::BoolConst>(ct_known(cond))) {
            // 条件编译期就知道（f.type == i32、常量）：只查走得到的那支；包在 if (true) 里，后面的语句不算走不到（S104）
            const Node *taken = k->value ? i->then : i->otherwise;
            skipped(k->value ? i->otherwise : i->then); // 不查的那支（别的平台的代码）里用到的变量、import 不算没用过
            hir::Stmt *s = taken ? branch(taken) : nullptr;
            return P.make<hir::IfStmt>(n->span, P.make<hir::BoolConst>(T.bool_t(), n->span, true), s ? s : P.make<hir::Block>(n->span), nullptr);
        }
        DepthGuard rt(runtime_depth_); // 运行时才知道走哪支
        hir::Stmt *then = branch(i->then);
        hir::Stmt *otherwise = i->otherwise ? branch(i->otherwise) : nullptr;
        return P.make<hir::IfStmt>(n->span, cond, then, otherwise);
    }
    case NK::while_loop: return while_loop(cast<While>(n));
    case NK::for_loop: {
        auto *f = cast<For>(n);
        if (f->is_inline) return inline_for(f);
        if (f->operands.size() == 1)
            if (auto *q = dyn_cast<Query>(f->operands[0])) return query_for(f, q);
        return for_loop(f);
    }
    case NK::switch_expr: return switch_lower(cast<Switch>(n), nullptr);
    case NK::comptime_expr:
        if (auto *b = dyn_cast<Block>(cast<Comptime>(n)->value)) {
            if (ct_block_depth_ || in_type_fn()) return block(b); // 已经在编译期跑了
            return comptime_block(b, n->span);
        }
        return expr_stmt(check(n, nullptr), n->span); // comptime f(…);
    case NK::return_expr: {
        auto *r = cast<Return>(n);
        if (defer_depth_) D.error("S013", n->span, "'return' can't leave a defer block");
        if (ct_block_depth_) D.error("S013", n->span, "'return' can't leave a 'comptime { … }' block");
        if (PasteFrame *pf = paste_target()) return paste_return(*pf, r, n->span); // inline fn 里的 return：跳出贴进来的代码
        if (cur_fn_->yields) { // 生成器：return; 是结束（值都是 yield 出来的）
            if (r->value) D.error("S002", r->value->span, "a generator gives its values with 'yield'; 'return;' (no value) ends it");
            return P.make<hir::ReturnStmt>(n->span, nullptr);
        }
        Type *ret = body_ret(cur_fn_);
        if (!r->value) {
            if (auto *eu = dyn_cast<ErrorUnionType>(ret); eu && eu->payload->kind == TK::void_)
                return P.make<hir::ReturnStmt>(n->span, P.make<hir::ErrWrapOk>(eu, n->span, nullptr)); // !void 的 return;：没错
            if (ret->kind != TK::void_ && ret->kind != TK::error)
                D.error("S002", n->span, "'" + cur_fn_->display + "' returns " + type_name(ret) + "; 'return' needs a value");
            return P.make<hir::ReturnStmt>(n->span, nullptr);
        }
        if (ret->kind == TK::void_) {
            D.error("S002", r->value->span, "'" + cur_fn_->display + "' returns void; remove the value");
            return P.make<hir::ReturnStmt>(n->span, nullptr);
        }
        if (auto *b = dyn_cast<BuiltinCall>(r->value); b && b->name == "tail") return tail_return(b, n->span);
        if (auto *id = dyn_cast<Ident>(r->value); id && !defer_depth_)
            if (hir::Local *l = find_local(id->name))
                for (const ReleaseDefer &rd : release_defers_)
                    if (rd.local == l) { // defer x.deinit(); … return x;：调用方拿到的是放掉了的（Zig 的老毛病）
                        bool errs = isa<ErrorUnionType>(ret);
                        Diag &dg = D.error("S022", r->value->span, "'" + l->name + "' is released by the 'defer' above when this returns, so the caller gets a released value: " +
                                                                       (errs ? "use 'errdefer' (it releases only when returning an error)" : "drop the 'defer' (the caller releases it)"));
                        D.note(rd.defer->span, "released here");
                        if (errs) dg.fixes.push_back({"use 'errdefer'", {{Span{rd.defer->span.file, rd.defer->span.begin, rd.defer->span.begin + 5}, "errdefer"}}});
                        break;
                    }
        return make_return(n->span, expr(r->value, ret));
    }
    case NK::yield_expr: { // yield x：只在生成器里（不在 defer、comptime、inline fn 贴进来的体、lambda 里）
        auto *y = cast<Yield>(n);
        if (!cur_fn_ || !cur_fn_->yields) {
            D.error("S013", n->span, "'yield' is only inside an async fn that returns a generator 'co.Gen(T)' or a stream 'co.Stream(T)'");
            return nullptr;
        }
        if (defer_depth_) D.error("S013", n->span, "'yield' can't be inside a defer block");
        if (ct_block_depth_) D.error("S013", n->span, "'yield' can't be inside a 'comptime { … }' block");
        if (paste_target()) D.error("S013", n->span, "'yield' can't be inside an inline fn's body (it would suspend the caller)");
        return P.make<hir::YieldStmt>(n->span, expr(y->value, cur_fn_->yields));
    }
    case NK::break_expr: {
        auto *b = cast<Break>(n);
        LoopEntry *l = find_loop(b->label, n->span, true);
        if (!l) return nullptr;
        l->used_break = true;
        if (!b->value) {
            if (l->result) {
                D.error("S002", n->span, "this block gives a value: write 'break :" + l->label + " value'");
                if (l->infer) l->result->type = T.error(), l->infer = false; // 不连着报
            }
            return P.make<hir::BreakStmt>(n->span, l->loop);
        }
        if (!l->result) {
            D.error("S002", b->value->span, "'break' with a value leaves a labeled block used as a value ('const v = blk: { … break :blk x; };')");
            return P.make<hir::BreakStmt>(n->span, l->loop);
        }
        // break :blk x：值写进块的结果（类型还没定时由它定）
        hir::Expr *v = l->infer ? check(b->value, nullptr) : expr(b->value, l->result->type);
        if (l->infer && v->type->kind != TK::noreturn) {
            if (v->type->is_untyped()) {
                D.error("S006", b->value->span, "the block gives a literal; it needs a type to land on: 'const x: T = blk: { … }'");
                v = error_expr(b->value->span);
            }
            l->result->type = v->type;
            l->infer = false;
        }
        auto *out = P.make<hir::Block>(n->span);
        out->stmts.push_back(P.make<hir::AssignStmt>(n->span, P.make<hir::LocalRef>(n->span, l->result), v));
        out->stmts.push_back(P.make<hir::BreakStmt>(n->span, l->loop));
        return out;
    }
    case NK::continue_expr: {
        auto *c = cast<Continue>(n);
        LoopEntry *l = find_loop(c->label, n->span, false);
        if (l && l->dispatch) { // continue :sw 值：带标签的 switch 再分派一次
            if (!c->value) {
                D.error("S013", n->span, "'continue :" + c->label + "' takes the value to switch on next: 'continue :" + c->label + " .next'");
                return nullptr;
            }
            auto *b = P.make<hir::Block>(n->span);
            b->stmts.push_back(P.make<hir::AssignStmt>(n->span, P.make<hir::LocalRef>(n->span, l->dispatch), expr(c->value, l->dispatch->type)));
            b->stmts.push_back(P.make<hir::ContinueStmt>(n->span, l->loop));
            return b;
        }
        if (!l) return nullptr; // 报过了（不在循环里、没有这个标签）
        if (c->value) {
            D.error("S002", c->value->span, "only a labeled switch takes a value with 'continue' ('sw: switch (x) { … continue :sw y; }')");
            return nullptr;
        }
        if (l && l->iter) { // inline for：跳出这一遍
            l->used_cont = true;
            return P.make<hir::BreakStmt>(n->span, l->iter);
        }
        if (l && l->cont) return P.make<hir::ContinueStmt>(n->span, l->cont); // for (查询)：最里层的下一个
        return l ? P.make<hir::ContinueStmt>(n->span, l->loop) : nullptr;
    }
    case NK::unreachable_lit: return P.make<hir::UnreachableStmt>(n->span);
    case NK::call: {
        hir::Expr *e = check(n, nullptr);
        return expr_stmt(e, n->span);
    }
    case NK::unsupported: unsupported(n->span, cast<Unsupported>(n)->what); return nullptr;
    case NK::error_node: return nullptr;
    default: {
        hir::Expr *e = check(n, nullptr);
        return expr_stmt(e, n->span);
    }
    }
}

// return v：返回错误时先记一处追踪（error.x 从头记，转交别的错误接着记），并标上是不是出错的路（errdefer 要用）
hir::Stmt *Checker::make_return(Span span, hir::Expr *v) {
    check_escape(v, span, nullptr);
    if (auto *w = dyn_cast<hir::ErrWrapErr>(v)) {
        const hir::Expr *code = w->code;
        while (auto *c = dyn_cast<hir::Cast>(code)) code = c->value;
        auto *b = P.make<hir::Block>(span);
        b->stmts.push_back(P.make<hir::ErrTraceStmt>(span, isa<hir::ErrorConst>(code)));
        b->stmts.push_back(P.make<hir::ReturnStmt>(span, v, hir::ErrPath::err));
        return b;
    }
    hir::ErrPath path = isa<ErrorUnionType>(v->type) && !isa<hir::ErrWrapOk>(v) ? hir::ErrPath::unknown : hir::ErrPath::ok;
    return P.make<hir::ReturnStmt>(span, v, path);
}

hir::Stmt *Checker::expr_stmt(hir::Expr *e, Span span) {
    TK k = e->type->kind;
    if (k == TK::error_union)
        D.error("S002", span, "the error of this call is ignored: handle it with 'try' or 'catch', or discard it with '_ = …'");
    else if (k == TK::void_ || k == TK::noreturn || k == TK::error)
        ;
    else if (auto *c = dyn_cast<hir::Call>(e); c && resource_type(e->type)) {
        warn("S113", span, "'" + c->callee->display + "' returns a " + type_name(e->type) + ", which has a 'deinit'; ignoring it leaks it: keep it in a 'scope' variable, or release it");
    } else if (auto *c = dyn_cast<hir::Call>(e)) {
        if (Diag *d = warn("S101", span, "the return value of '" + c->callee->display + "' (" + type_name(e->type) + ") is not used; write '_ = …' to discard it"))
            d->fixes.push_back({"discard the value with '_ = '", {{Span{span.file, span.begin, span.begin}, "_ = "}}});
    } else
        D.error("S002", span, "the value (" + type_name(e->type) + ") is not used; write '_ = …' to discard it")
            .fixes.push_back({"discard the value with '_ = '", {{Span{span.file, span.begin, span.begin}, "_ = "}}});
    return P.make<hir::ExprStmt>(span, e);
}

hir::Stmt *Checker::local_var(const VarDecl *v) {
    if (v->is_comptime && !in_type_fn() && !ct_block_depth_) return comptime_local(v); // 类型函数、comptime { … } 里就是普通的变量（都在编译期跑）
    Type *t = v->type ? resolve_type(v->type) : nullptr;
    hir::Expr *init = nullptr;
    if (!v->value) {
        D.error("S019", v->name_span, "a local needs an initial value (write '= undefined' to leave it uninitialized)");
    } else if (isa<UndefinedLit>(v->value)) {
        if (!t) D.error("S006", v->value->span, "'undefined' needs a type: write 'var x: T = undefined;'");
    } else {
        init = expr(v->value, t);
        if (t) same_type_twice(v, t);
        if (!t) {
            t = init->type;
            if (t->is_untyped() && v->is_const) {
                // const n = 4;：没定类型的常量（syntax.md 第 3 节，用户 2026-12-11 定）：不生成变量，用到的地方直接是这个常量、按那里要的类型落地
                if (hir::Expr *c = untyped_constant(init, v->value->span)) {
                    hir::Local *l = declare_local(v->name, v->name_span, c->type, false);
                    ct_values_[l] = c;
                    return P.make<hir::Block>(v->span);
                }
            }
            if (t->is_untyped()) {
                D.error("S006", v->value->span, std::string(v->is_const ? "this constant isn't known when compiling, so it needs a type: 'const "
                                                                        : "this literal has no type to land on; write it: 'var ") +
                                                    v->name.str() + ": i32 = …'");
                t = T.error();
            }
        }
    }
    if (!t) t = T.error();
    if (t->kind == TK::void_ || t->kind == TK::noreturn) {
        D.error("S002", v->name_span, "a variable can't have type " + type_name(t));
        t = T.error();
    }
    if (comptime_only(t) && !in_type_fn()) { // 类型、#fields 的项：类型函数以外不能存进变量
        D.error("S019", v->name_span, "'" + v->name + "' would hold " + type_name(t) + ", which only exists at compile time: use it where it's written (e.g. 'inline for (#fields(T)) |f|')");
        t = T.error();
    }
    hir::Local *l = declare_local(v->name, v->name_span, t, !v->is_const);
    if (!v->type) type_hint(v->name_span, t);
    if (v->is_const && init && is_constant(init)) const_inits_[l] = init; // const plan = comptime …：编译期也能读
    for (const Attr &a : v->attrs) {
        if (a.name == "align") l->align = attr_align(a);
        else other_attr(a, "a local variable");
    }
    if (resource_type(t)) {
        if (const char *from = copied_from(init)) { // 复制了别处的资源：还归原来的地方管，这里放了就放了两次
            warn("S112", v->name_span, "'" + v->name + "' is a copy of a " + type_name(t) + " that still belongs to " + from +
                                           ": don't release it here (it would be released twice); look at it through a pointer ('&…'), or clone it to own a copy");
        } else {
            owned_locals_.push_back(l); // S106 要看它释放了没有
        }
    }
    l->points_to = escaping_local(init); // const p = &x; return p;（S031）
    return P.make<hir::VarStmt>(v->span, l, init);
}

std::optional<hir::BinOp> Checker::compound_op(Tok k) {
    switch (k) {
    case Tok::plus_eq: return hir::BinOp::add;
    case Tok::minus_eq: return hir::BinOp::sub;
    case Tok::star_eq: return hir::BinOp::mul;
    case Tok::slash_eq: return hir::BinOp::div;
    case Tok::percent_eq: return hir::BinOp::rem;
    case Tok::plus_percent_eq: return hir::BinOp::add_wrap;
    case Tok::minus_percent_eq: return hir::BinOp::sub_wrap;
    case Tok::star_percent_eq: return hir::BinOp::mul_wrap;
    case Tok::plus_pipe_eq: return hir::BinOp::add_sat;
    case Tok::minus_pipe_eq: return hir::BinOp::sub_sat;
    case Tok::star_pipe_eq: return hir::BinOp::mul_sat;
    case Tok::shl_pipe_eq: return hir::BinOp::shl_sat;
    case Tok::amp_eq: return hir::BinOp::band;
    case Tok::pipe_eq: return hir::BinOp::bor;
    case Tok::caret_eq: return hir::BinOp::bxor;
    case Tok::shl_eq: return hir::BinOp::shl;
    case Tok::shr_eq: return hir::BinOp::shr;
    default: return std::nullopt;
    }
}

hir::Stmt *Checker::assign(const Assign *a) {
    if (auto *pat = dyn_cast<AnonInit>(a->lhs); pat && a->op == Tok::eq) return destructure_assign(pat, a);
    { // 改 comptime var（整个、字段、元素）：在检查时就算，不生成
        const Node *root = a->lhs;
        for (;;) {
            if (auto *f = dyn_cast<Field>(root)) root = f->base;
            else if (auto *ix = dyn_cast<Index>(root)) root = ix->base;
            else break;
        }
        if (auto *id = dyn_cast<Ident>(root))
            if (hir::Local *l = find_local(id->name); l && ct_vars_.count(l) && ct_values_.count(l)) return comptime_assign(a, l);
    }
    if (auto *id = dyn_cast<Ident>(a->lhs); id && id->name == "_" && a->op == Tok::eq) {
        hir::Expr *e = check(a->rhs, nullptr);
        if (resource_type(e->type) && !copied_from(e))
            warn("S113", a->rhs->span, "this " + type_name(e->type) + " has a 'deinit', and '_ =' drops it without releasing it (a leak): release it, or keep it in a 'scope' variable");
        if (e->type->is_untyped()) e = P.make<hir::Undef>(T.void_t(), e->span); // 丢掉一个字面量：什么都不用算
        return P.make<hir::ExprStmt>(a->span, e);
    }
    hir::Expr *lhs = check(a->lhs, nullptr);
    if (auto *r = dyn_cast<hir::LocalRef>(lhs)) r->local->reassigned = true; // 整个重新赋值
    if (auto it = bit_fields_.find(lhs); it != bit_fields_.end()) return bit_assign(a, it->second); // f.level = 3、m.alt = true
    if (lhs->type->kind != TK::error) {
        if (!is_place(lhs)) {
            D.error("S009", a->lhs->span, "can't assign to this: only variables, fields and elements can be assigned");
        } else if (!is_mutable(lhs)) {
            D.error("S009", a->lhs->span, "can't assign through a constant (declare it with 'var', or use a *T pointer)");
        }
    }
    if (!masks_.empty() && lhs->type->kind != TK::error) { // #where 的块里：v = x、v += x 都只写掩码里的分量（v = #select(m, 新的, v)）
        auto *vt = dyn_cast<VectorType>(lhs->type);
        if (!vt || vt->is_matrix() || vt->len != masks_.back().vt->len) {
            D.error("S002", a->lhs->span, "inside '#where' an assignment goes to a vector of " + std::to_string(masks_.back().vt->len) + " lanes, found " + type_name(lhs->type));
            return nullptr;
        }
        if (!pure(lhs)) {
            D.error("S002", a->lhs->span, "inside '#where' assign to a variable or a field (the old value is read back for the lanes that stay)");
            return nullptr;
        }
        hir::Expr *v = nullptr;
        if (a->op == Tok::eq) {
            v = expr(a->rhs, vt);
        } else if (std::optional<hir::BinOp> op = compound_op(a->op)) {
            v = vector_binary(*op, lhs, check(a->rhs, vt), a->span, a->span);
        } else {
            D.error("S002", a->span, "'" + std::string(tok_text(a->op)) + "' isn't a compound assignment");
            return nullptr;
        }
        if (v->type->kind == TK::error) return nullptr;
        hir::Expr *mask = P.make<hir::LocalRef>(a->span, masks_.back().mask);
        return P.make<hir::AssignStmt>(a->span, lhs, P.make<hir::Intrinsic>(vt, a->span, hir::Intr::select, std::vector<hir::Expr *>{mask, v, lhs}));
    }
    if (a->op == Tok::eq) {
        hir::Expr *rhs = expr(a->rhs, lhs->type);
        check_escape(rhs, a->rhs->span, lhs); // 存进全局、经指针参数能到的地方（别的地方 escape_key 是空的，不管）
        if (auto *r = dyn_cast<hir::LocalRef>(lhs)) r->local->points_to = escaping_local(rhs); // 最后一次赋值指着谁
        return P.make<hir::AssignStmt>(a->span, lhs, rhs);
    }
    {
        std::string tok = tok_text(a->op);
        if (NamedType *nt = op_type(lhs->type, {"operator" + tok, "operator" + tok.substr(0, tok.size() - 1)})) return op_assign(a, lhs, nt);
    }
    std::optional<hir::BinOp> op = compound_op(a->op);
    if (!op) {
        D.error("S002", a->span, "'" + std::string(tok_text(a->op)) + "' isn't a compound assignment");
        return nullptr;
    }
    hir::Expr *rhs = nullptr;
    if (flags_enum(lhs->type)) { // x |= .ctrl：位标志只有 | & ^
        if (*op != hir::BinOp::bor && *op != hir::BinOp::band && *op != hir::BinOp::bxor) {
            D.error("S002", a->span, "'" + std::string(tok_text(a->op)) + "' doesn't apply to flags (use |= &= ^=)");
            return nullptr;
        }
        return P.make<hir::CompoundAssign>(a->span, *op, lhs, expr(a->rhs, lhs->type));
    }
    if (auto *vt = dyn_cast<VectorType>(lhs->type)) { // v += w、v *= 2.0：同 v = v + w（标量广播）；矩阵乘矩阵要写 m = m * n
        hir::Expr *bin = vector_binary(*op, lhs, check(a->rhs, vt), a->span, a->span);
        auto *b = dyn_cast<hir::Binary>(bin);
        if (!b) {
            if (bin->type->kind != TK::error) D.error("S002", a->span, "'*=' on a matrix only scales it; write 'm = m * n' for a matrix product");
            return nullptr;
        }
        return P.make<hir::CompoundAssign>(a->span, *op, lhs, b->rhs);
    }
    if (*op == hir::BinOp::shl || *op == hir::BinOp::shr || *op == hir::BinOp::shl_sat) rhs = shift_amount(check(a->rhs, nullptr), lhs->type, *op == hir::BinOp::shl_sat);
    else {
        rhs = expr(a->rhs, lhs->type);
        if (!arith_ok(*op, lhs->type, a->span)) return nullptr;
    }
    return P.make<hir::CompoundAssign>(a->span, *op, lhs, rhs);
}

// if (opt) |v| / while (opt) |v| 的条件：可选算一次存进隐藏变量（|*v| 时要原来的位置）；
// 返回"有值"，payload 是捕获拿到的东西；不对时报错、返回空
hir::Expr *Checker::capture_subject(hir::Expr *o, const Node *cond, const Capture &c, hir::Block *pre, hir::Expr *&payload) {
    payload = nullptr;
    auto *ot = dyn_cast<OptionalType>(o->type);
    if (!ot) {
        if (o->type->kind != TK::error) D.error("S002", cond->span, "a capture '|x|' needs an optional here, found " + type_name(o->type));
        return nullptr;
    }
    if (c.by_ref) {
        if (ot->is_pointer()) {
            Diag &d = D.error("S002", c.span, "the value of " + type_name(ot) + " is already a pointer: write '|x|'");
            if (Span star = text_before(c.span, "*"); star.file) d.fixes.push_back({"drop the '*'", {{star, ""}}});
            return nullptr;
        }
        // 能改的位置给 *T（改的就是它），别的给 *const T（只看不拷；不是位置的先存一份，用户 2026-12-11 定，同 switch 的 |*x|）
        if (!is_place(o)) {
            hir::Local *tmp = hidden_local("__optional", o->type, cond->span, false);
            pre->stmts.push_back(P.make<hir::VarStmt>(cond->span, tmp, o));
            o = P.make<hir::LocalRef>(cond->span, tmp);
        }
        payload = addr_of(P.make<hir::OptValue>(ot->elem, c.span, o, false), c.span);
        return P.make<hir::OptHas>(T.bool_t(), cond->span, o);
    }
    hir::Local *tmp = hidden_local("__opt", ot, cond->span, false);
    pre->stmts.push_back(P.make<hir::VarStmt>(cond->span, tmp, o));
    payload = P.make<hir::OptValue>(ot->elem, c.span, P.make<hir::LocalRef>(cond->span, tmp), false);
    return P.make<hir::OptHas>(T.bool_t(), cond->span, P.make<hir::LocalRef>(cond->span, tmp));
}

// if (x) |v| A else |e| B 的条件：x 是可选（|v| 是值），或者错误联合（|v| 是值、else |e| 是错误，要写 else |e|）；
// 返回"走 then"的条件，payload / err 是两个捕获拿到的东西
hir::Expr *Checker::cond_capture(const Node *cond, const Capture *c, const Capture *else_c, hir::Block *pre, hir::Expr *&payload, hir::Expr *&err) {
    payload = err = nullptr;
    hir::Expr *o = check(cond, nullptr);
    if (auto *eu = dyn_cast<ErrorUnionType>(o->type)) {
        if (!else_c) D.error("S002", cond->span, "an 'if' on an error union needs 'else |e|' (or handle it with 'catch')");
        hir::Local *tmp = hidden_local("__res", eu, cond->span, false);
        pre->stmts.push_back(P.make<hir::VarStmt>(cond->span, tmp, o));
        auto ref = [&] { return P.make<hir::LocalRef>(cond->span, tmp); };
        if (c && c->by_ref) {
            Diag &d = D.error("S002", c->span, "'|*x|' isn't supported on an error union; write '|x|'");
            if (Span star = text_before(c->span, "*"); star.file) d.fixes.push_back({"drop the '*'", {{star, ""}}});
        }
        else if (c && eu->payload->kind != TK::void_) payload = P.make<hir::ErrValue>(eu->payload, c->span, ref());
        else if (c && !c->destructure && c->name != "_") D.error("S002", c->span, type_name(eu) + " carries no value to capture");
        err = P.make<hir::ErrCode>(eu->set, cond->span, ref());
        return P.make<hir::Unary>(T.bool_t(), cond->span, hir::UnOp::not_, P.make<hir::ErrIsErr>(T.bool_t(), cond->span, ref()));
    }
    if (else_c && o->type->kind != TK::error) D.error("S002", else_c->span, "'else |e|' needs an error union, found " + type_name(o->type));
    if (!c) return o->type->kind == TK::bool_ ? o : nullptr;
    return capture_subject(o, cond, *c, pre, payload);
}

// 捕获登记成当前作用域的局部变量（出错时照样登记，类型是出过错的）
void Checker::bind_capture(const Capture &c, hir::Expr *payload, hir::Block *into, bool mut) {
    if (c.destructure) {
        destructure(c, payload, into, mut);
        return;
    }
    if (c.name == "_") return;
    bool ok = payload && payload->type->kind != TK::error;
    hir::Local *l = declare_local(c.name, c.span, ok ? payload->type : T.error(), mut);
    if (ok) {
        type_hint(c.span, payload->type);
        into->stmts.push_back(P.make<hir::VarStmt>(c.span, l, payload));
    }
}

// LSP 的行内提示（MCP 的 types 也用）：没写类型的变量、捕获推出来的类型，贴在名字后面
void Checker::type_hint(Span name, Type *t) {
    if (W.opts.index && t->kind != TK::error && name.file) W.opts.index->hints.push_back({Span{name.file, name.end, name.end}, ": " + type_name(t)});
}

// 模式里的名字都登记成出过错的（报过错以后，体里用到它们不接着报）
void Checker::declare_failed(const Capture &c) {
    if (!c.destructure) {
        if (c.name != "_" && !c.name.empty()) declare_local(c.name, c.span, T.error(), false);
        return;
    }
    for (const PatField &f : c.fields) {
        if (f.sub) declare_failed(*f.sub);
        else declare_local(f.name, f.span, T.error(), false);
    }
}

// .{ .x, .y = w, .z = .{ … } }：值先存进隐藏变量（只算一次），再按字段一个个绑；经指针的也能拆
// .{ a, b }（元组）：按位置一个个绑，个数要对上，_ 不要那一个；mut：var 的解构，拆出来的变量能改
void Checker::destructure(const Capture &c, hir::Expr *v, hir::Block *into, bool mut) {
    if (c.by_ref) D.error("S002", c.span, "'*' can't take a destructuring '.{ … }'; take '|*x|' and use 'x.field'");
    if (!v || v->type->kind == TK::error || c.by_ref) {
        declare_failed(c);
        return;
    }
    hir::Expr *base = v;
    Type *t = v->type;
    if (auto *p = dyn_cast<PointerType>(t); p && !p->many && isa<StructType>(p->elem)) {
        base = P.make<hir::Deref>(p->elem, v->span, v);
        t = p->elem;
    }
    auto *st = dyn_cast<StructType>(t);
    if (c.positional) {
        if (llvm::any_of(c.fields, [](const PatField &f) { return !f.name.empty(); })) {
            D.error("S002", c.span, "a pattern names every field ('.{ .x, .y }') or none ('.{ a, b }' for a tuple)");
            declare_failed(c);
            return;
        }
        if (!st || !st->is_tuple()) {
            D.error("S002", c.span, "'.{ a, b }' destructures a tuple, found " + type_name(t) + (st ? " (name the fields: '.{ .x, .y }')" : ""));
            declare_failed(c);
            return;
        }
        if (c.fields.size() != st->fields.size()) {
            D.error("S002", c.span, type_name(st) + " has " + std::to_string(st->fields.size()) + " elements, the pattern has " + std::to_string(c.fields.size()));
            declare_failed(c);
            return;
        }
    } else if (!st) {
        D.error("S002", c.span, "only a struct can be destructured, found " + type_name(t) + " ('.{ .field }' takes a struct's fields)");
        declare_failed(c);
        return;
    }
    if (!is_place(base)) {
        hir::Local *tmp = hidden_local("__pat", st, c.span, false);
        into->stmts.push_back(P.make<hir::VarStmt>(c.span, tmp, base));
        base = P.make<hir::LocalRef>(c.span, tmp);
    }
    for (size_t k = 0; k < c.fields.size(); k++) {
        const PatField &f = c.fields[k];
        int i = c.positional ? (int)k : st->field_index(f.name);
        if (i < 0) {
            D.error("S012", f.span, "'" + st->display + "' has no field '" + f.name + "'");
            if (f.sub) declare_failed(*f.sub);
            else declare_local(f.name, f.span, T.error(), mut);
            continue;
        }
        if (!c.positional) index_member(f.span, st, f.name, !f.sub);
        hir::Expr *fv = P.make<hir::FieldRef>(st->fields[(size_t)i].type, f.span, base, (unsigned)i);
        if (f.sub) {
            bind_capture(*f.sub, fv, into, mut);
        } else {
            hir::Local *l = declare_local(f.name, f.span, fv->type, mut);
            type_hint(f.span, fv->type);
            into->stmts.push_back(P.make<hir::VarStmt>(f.span, l, fv));
        }
    }
}

// const .{ .x, .y } = p; / var .{ a, b } = pair;：右边算一次（不是变量时先存起来），拆出来的变量登记在这一层（syntax.md 第 3 节）
void Checker::destructure_var(hir::Block *out, const VarDecl *v) {
    if (v->type) D.error("S002", v->type->span, "a destructuring declaration takes its types from the value; drop ': T'");
    for (const Attr &a : v->attrs) D.error("S025", a.span, "'@" + a.name + "' doesn't apply to a destructuring declaration");
    hir::Expr *rhs = v->value ? expr(v->value, nullptr) : nullptr;
    if (rhs && rhs->type->is_untyped()) {
        D.error("S006", v->value->span, "this literal has no type to destructure");
        rhs = nullptr;
    }
    destructure(*v->pattern, rhs, out, !v->is_const);
}

// .{ a, b } = .{ b, a }; / .{ .lo, .hi } = bounds(xs);：右边先整个算出来放进隐藏变量，再逐个赋给已有的变量（syntax.md 第 3 节）
hir::Stmt *Checker::destructure_assign(const AnonInit *pat, const Assign *a) {
    hir::Expr *rhs = check(a->rhs, nullptr);
    if (rhs->type->kind == TK::error) return nullptr;
    Type *t = rhs->type;
    if (auto *p = dyn_cast<PointerType>(t); p && !p->many && isa<StructType>(p->elem)) rhs = P.make<hir::Deref>(p->elem, rhs->span, rhs), t = p->elem;
    auto *st = dyn_cast<StructType>(t);
    bool positional = llvm::any_of(pat->items, [](const InitItem &it) { return it.name.empty() && !isa<EnumLit>(it.value); });
    if (!st || (positional && !st->is_tuple())) {
        D.error("S002", pat->span, std::string(positional ? "'.{ a, b } = …' destructures a tuple" : "'.{ .x, .y } = …' destructures a struct") + ", found " + type_name(t));
        return nullptr;
    }
    if (positional && pat->items.size() != st->fields.size()) {
        D.error("S002", pat->span, type_name(st) + " has " + std::to_string(st->fields.size()) + " elements, the pattern has " + std::to_string(pat->items.size()));
        return nullptr;
    }
    auto *blk = P.make<hir::Block>(a->span);
    hir::Local *tmp = hidden_local("__rhs", st, a->rhs->span, false);
    blk->stmts.push_back(P.make<hir::VarStmt>(a->rhs->span, tmp, rhs));
    for (size_t k = 0; k < pat->items.size(); k++) {
        const InitItem &it = pat->items[k];
        int i = (int)k;
        const Node *target = it.value;
        if (!positional) { // .lo（赋给同名的变量）、.lo = x
            StringRef name = it.name.empty() ? cast<EnumLit>(it.value)->name : it.name;
            i = st->field_index(name);
            if (i < 0) {
                D.error("S012", it.value->span, "'" + st->display + "' has no field '" + name + "'");
                continue;
            }
            if (it.name.empty()) {
                hir::Local *l = find_local(name);
                if (!l) {
                    D.error("S001", it.value->span, "unknown variable '" + name + "' to assign field '" + name + "' to");
                    continue;
                }
                l->used = true;
                if (!l->is_mut) D.error("S009", it.value->span, "can't assign to '" + name + "': declare it with 'var'");
                blk->stmts.push_back(P.make<hir::AssignStmt>(it.value->span, local_ref(l, it.value->span),
                                                             coerce(P.make<hir::FieldRef>(st->fields[(size_t)i].type, it.value->span, P.make<hir::LocalRef>(a->span, tmp), (unsigned)i), l->type)));
                continue;
            }
        }
        if (auto *id = dyn_cast<Ident>(target); id && id->name == "_") continue;
        hir::Expr *lhs = check(target, nullptr);
        if (lhs->type->kind == TK::error) continue;
        if (!is_place(lhs) || !is_mutable(lhs)) {
            D.error("S009", target->span, "can't assign to this: only variables declared with 'var', fields and elements");
            continue;
        }
        hir::Expr *fv = P.make<hir::FieldRef>(st->fields[(size_t)i].type, target->span, P.make<hir::LocalRef>(a->span, tmp), (unsigned)i);
        blk->stmts.push_back(P.make<hir::AssignStmt>(target->span, lhs, coerce(fv, lhs->type)));
    }
    return blk;
}

// 带捕获的体：捕获在体的作用域里。cont 是 while 的继续表达式：也看得见捕获（while (it) |c| : (it = c.next)，同 Zig），查好放进 cont_out
hir::Block *Checker::capture_body(const Node *body, const Capture &c, hir::Expr *payload, const Node *cont, hir::Stmt **cont_out) {
    auto *b = P.make<hir::Block>(body->span);
    scopes_.emplace_back();
    bind_capture(c, payload, b);
    if (cont) *cont_out = stmt(cont);
    if (auto *blk = dyn_cast<Block>(body); blk && blk->label.empty())
        push_stmts(b, blk->stmts); // 同普通的块：走不到的代码（S104）、紧跟 defer 的 scope 建议（S109）照查
    else
        push_stmt(b, body);
    scopes_.pop_back();
    return b;
}

} // namespace bs::sema

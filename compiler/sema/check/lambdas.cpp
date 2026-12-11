// 函数值（syntax.md 第 13 节）：Fn 和 lambda、函数的 thunk，inline fn 和尾随块
#include "sema/check/checker.h"

namespace bs::sema {

FnType *Checker::fn_sig(const FnTypeExpr *ft) {
    std::vector<Type *> ps;
    for (const Node *p : ft->params) ps.push_back(resolve_type(p));
    return T.function(ps, ft->ret ? resolve_type(ft->ret) : T.void_t());
}

// Fn 的函数真正的签名：前面多一个上下文（不透明的指针）
FnType *Checker::with_ctx(FnType *sig) {
    std::vector<Type *> ps{T.pointer(T.u8_t(), true)};
    ps.insert(ps.end(), sig->params.begin(), sig->params.end());
    return T.function(ps, sig->ret);
}

// 一个局部变量在当前这层里怎么拿：本层的就是它，外层的经上下文（捕获一律取地址，改了外面看得见）
hir::Expr *Checker::local_ref(hir::Local *l, Span s) { return place_in(l, (unsigned)frames_.size(), s); }

hir::Expr *Checker::place_in(hir::Local *l, unsigned frame, Span s) {
    unsigned home = local_frames_.lookup(l);
    if (home >= frame) return P.make<hir::LocalRef>(s, l);
    LambdaFrame &fr = frames_[frame - 1];
    if (!fr.ctx) {
        D.error("S002", s, "this lambda is passed as a '*fn' (a C function pointer, no context), so it can't use '" + l->name + "'");
        return error_expr(s);
    }
    size_t j = (size_t)(llvm::find(fr.captured, l) - fr.captured.begin());
    if (fr.by_value) { // 查询当值的生成器：第一次用到时加一个字段，字段就是拷过来的值
        if (j == fr.captured.size()) {
            fr.captured.push_back(l);
            fr.ctx_type->fields.push_back({l->name, l->type, nullptr, l->span, nullptr});
        }
        return P.make<hir::FieldRef>(l->type, s, P.make<hir::LocalRef>(s, fr.ctx), (unsigned)j);
    }
    if (fr.boxed) { // #fn_box：列出来的拷在上下文里（字段就是值，改不了），没列的用不了
        if (j == fr.captured.size()) {
            D.error("S002", s, "#fn_box keeps only the values it lists; add '" + l->name + "' to its list");
            return error_expr(s);
        }
        hir::Expr *ctx = P.make<hir::Deref>(fr.ctx_type, s, P.make<hir::LocalRef>(s, fr.ctx));
        return P.make<hir::FieldRef>(fr.ctx_type->fields[j].type, s, ctx, (unsigned)j);
    }
    if (j == fr.captured.size()) {
        fr.captured.push_back(l);
        fr.ctx_type->fields.push_back({l->name, T.pointer(l->type, !l->is_mut), nullptr, l->span, nullptr});
    }
    Type *pt = fr.ctx_type->fields[j].type;
    hir::Expr *ctx = P.make<hir::Deref>(fr.ctx_type, s, P.make<hir::LocalRef>(s, fr.ctx));
    return P.make<hir::Deref>(l->type, s, P.make<hir::FieldRef>(pt, s, ctx, (unsigned)j));
}

Checker::BodyState Checker::save_body() {
    BodyState s{cur_fn_, scopes_, std::move(loops_), defer_depth_, body_errors_, live_defers_, std::move(fn_locals_), std::move(owned_locals_), std::move(release_hints_), std::move(release_defers_)};
    loops_.clear();
    fn_locals_.clear();
    owned_locals_.clear();
    release_hints_.clear();
    release_defers_.clear();
    defer_depth_ = 0;
    live_defers_ = 0;
    return s;
}

void Checker::restore_body(BodyState &s) {
    cur_fn_ = s.fn;
    scopes_ = std::move(s.scopes);
    loops_ = std::move(s.loops);
    defer_depth_ = s.defer_depth;
    body_errors_ = s.body_errors;
    live_defers_ = s.live_defers;
    fn_locals_ = std::move(s.fn_locals);
    owned_locals_ = std::move(s.owned_locals);
    release_hints_ = std::move(s.release_hints);
    release_defers_ = std::move(s.release_defers);
}

// |x| …：一个单独的函数（名字是所在函数.l序号）+ 这一帧里的上下文；交给 *fn 的没有上下文、不能捕获。
// keep 不空是 #fn_box 的 lambda：只用列出来的外层变量，上下文的字段是它们的值；返回空，函数和上下文的类型放进 out_fn / out_ctx（上下文由调用方分配）
hir::Expr *Checker::lambda(const Lambda *n, Type *expected, const std::vector<hir::Local *> *keep, hir::Function **out_fn, StructType **out_ctx) {
    if (expected && expected->kind == TK::error) return error_expr(n->span);
    if (auto *o = dyn_cast_or_null<OptionalType>(expected)) expected = o->elem; // ?Fn(…)：按 Fn 查、调用方再包上
    auto *ct = dyn_cast_or_null<ClosureType>(expected);
    auto *pt = dyn_cast_or_null<PointerType>(expected);
    FnType *sig = ct ? ct->sig : (pt && isa<FnType>(pt->elem)) ? cast<FnType>(pt->elem) : nullptr;
    if (!cur_fn_) {
        D.error("S005", n->span, "a lambda goes inside a function");
        return error_expr(n->span);
    }
    if (!sig) {
        D.error("S006", n->span, "a lambda needs to know its function type here: give the variable a type ('Fn(…) R')");
        return error_expr(n->span);
    }
    if (n->params.size() != sig->params.size()) {
        D.error("S010", n->span, "this lambda takes " + std::to_string(n->params.size()) + " parameter" + (n->params.size() == 1 ? "" : "s") + ", but here it must take " +
                                     std::to_string(sig->params.size()));
        return error_expr(n->span);
    }
    bool c_ptr = !ct;
    auto *fn = P.make<hir::Function>();
    unsigned id = ++lambda_count_;
    fn->symbol = cur_fn_->symbol + ".l" + std::to_string(id);
    fn->display = cur_fn_->display + ".l" + std::to_string(id);
    fn->module = unit_;
    fn->span = n->span;
    StructType *ctx_type = nullptr;
    hir::Local *ctx = nullptr;
    std::vector<Type *> ps;
    if (!c_ptr) {
        ctx_type = T.new_struct();
        ctx_type->name = fn->symbol + ".ctx";
        ctx_type->display = fn->display + " context";
        ctx_type->span = n->span;
        ctx_type->state = NamedType::State::resolved;
        ctx = hidden_local("__ctx", T.pointer(ctx_type, true), n->span, false);
        ctx->is_param = true;
        fn->params.push_back(ctx);
        ps.push_back(ctx->type);
        if (keep)
            for (hir::Local *l : *keep) ctx_type->fields.push_back({l->name, l->type, nullptr, l->span, nullptr});
    }
    BodyState saved = save_body();
    DepthGuard rt(runtime_depth_); // lambda 跑几次运行时才知道
    frames_.push_back({scopes_.size(), fn, ctx, ctx_type, keep ? *keep : std::vector<hir::Local *>{}, keep != nullptr});
    scopes_.emplace_back();
    cur_fn_ = fn;
    body_errors_ = D.errors();
    auto *body = P.make<hir::Block>(n->span);
    for (size_t i = 0; i < n->params.size(); i++) {
        const LambdaParam &lp = n->params[i];
        Type *t = sig->params[i];
        if (lp.type) {
            Type *w = resolve_type(lp.type);
            if (w != t && w->kind != TK::error && t->kind != TK::error)
                D.error("S002", lp.type->span, "this parameter is " + type_name(t) + " here, not " + type_name(w));
        }
        const Capture &c = *lp.pattern;
        if (c.by_ref) D.error("S005", c.span, "a lambda parameter is a name or a pattern ('|*x|' is for captures of 'for', 'if' and 'switch')");
        auto *l = P.make<hir::Local>();
        l->name = c.destructure ? "__arg" + std::to_string(i) : c.name.str();
        l->type = t;
        l->span = c.span;
        l->is_param = true;
        l->param_index = (unsigned)ps.size();
        local_frames_[l] = (unsigned)frames_.size();
        if (!c.destructure && c.name != "_") scopes_.back()[c.name] = l;
        fn->params.push_back(l);
        ps.push_back(t);
        if (c.destructure) destructure(c, P.make<hir::LocalRef>(c.span, l), body); // |.{ .x, .y }|
    }
    fn->type = T.function(ps, sig->ret);
    if (auto *blk = dyn_cast<Block>(n->body)) {
        push_stmts(body, blk->stmts);
    } else if (sig->ret->kind == TK::void_) {
        push_stmt(body, n->body); // |x| io.print(…)：当语句
    } else {
        body->stmts.push_back(make_return(n->body->span, expr(n->body, sig->ret)));
    }
    fn->body = body;
    finish_body(fn, n->span, fn->display);
    LambdaFrame fr = std::move(frames_.back());
    frames_.pop_back();
    restore_body(saved);
    fn->captured = fr.captured;
    fn->captured_by_value = fr.boxed;
    P.functions.push_back(fn);
    if (keep) {
        if (out_fn) *out_fn = fn;
        if (out_ctx) *out_ctx = ctx_type;
        return nullptr;
    }
    if (c_ptr) {
        P.c_fn_plans.try_emplace(fn->type, nullptr); // *fn 按 C 的约定：取的是转接函数的地址
        return P.make<hir::FnRef>(expected, n->span, fn);
    }
    if (fr.captured.empty()) return P.make<hir::MakeClosure>(ct, n->span, fn, nullptr);
    // 上下文是这一帧里的一个隐藏变量，放抓到的变量的地址（外层也是 lambda 时从它的上下文拿）
    auto *pre = P.make<hir::Block>(n->span);
    std::vector<hir::Expr *> inits;
    for (size_t j = 0; j < fr.captured.size(); j++)
        inits.push_back(coerce(addr_of(place_in(fr.captured[j], (unsigned)frames_.size(), n->span), n->span), ctx_type->fields[j].type));
    hir::Local *cl = hidden_local("__ctx", ctx_type, n->span, false);
    pre->stmts.push_back(P.make<hir::VarStmt>(n->span, cl, P.make<hir::StructInit>(ctx_type, n->span, std::move(inits))));
    hir::Expr *addr = P.make<hir::AddrOf>(T.pointer(ctx_type, true), n->span, P.make<hir::LocalRef>(n->span, cl));
    return with_pre(pre, P.make<hir::MakeClosure>(ct, n->span, fn, addr));
}

// #fn_box(a, [x, y] |e| …)（syntax.md 第 13.3 节）：要活得比这一帧长的 lambda。列出来的值按值拷进 a 分配的上下文，
// 上下文前面 16 个字节的头记大小和对齐（#fn_free 只拿到 Fn 也知道还多少）；lambda 里只能用列出来的外层变量；
// 结果是 mem.Error!Fn(…)，要知道是哪种 Fn（变量的类型、try 前面的赋值）
hir::Expr *Checker::fn_box(const BuiltinCall *b, Type *expected) {
    Span s = b->span;
    if (b->args.size() != 2 || !b->has_keep || !isa<Lambda>(b->args[1])) {
        D.error("S010", s, "#fn_box takes an allocator and a lambda with the values it keeps: '#fn_box(a, [x, y] |e| …)'");
        return error_expr(s);
    }
    ClosureType *ct = dyn_cast_or_null<ClosureType>(expected);
    if (auto *eu = dyn_cast_or_null<ErrorUnionType>(expected)) ct = dyn_cast<ClosureType>(eu->payload);
    Symbol *as = std_decl("std.core.mem", "Allocator"), *es = std_decl("std.core.mem", "Error");
    auto *ai = as && as->kind == Symbol::Kind::type ? dyn_cast_or_null<InterfaceType>(as->type) : nullptr;
    auto *err = es && es->kind == Symbol::Kind::type ? dyn_cast_or_null<ErrorSetType>(es->type) : nullptr;
    hir::Expr *a = check(b->args[0], nullptr);
    if (a->type->kind == TK::error) return error_expr(s);
    if (!ai || !err || a->type != ai) {
        D.error("S002", b->args[0]->span, "#fn_box needs a mem.Allocator first, found " + type_name(a->type) + (ai ? "" : " (import std.core.mem)"));
        return error_expr(s);
    }
    if (!ct) {
        D.error("S006", s, "#fn_box needs to know its function type here: give the variable a type ('Fn(…) R')");
        return error_expr(s);
    }
    std::vector<hir::Local *> keep;
    std::vector<hir::Expr *> vals;
    for (size_t i = 0; i < b->keep.size(); i++) {
        hir::Local *l = find_local(b->keep[i]);
        if (!l) {
            D.error("S001", b->keep_spans[i], "unknown local '" + b->keep[i] + "' in the list of #fn_box (it keeps values of local variables)");
            return error_expr(s);
        }
        l->used = true;
        keep.push_back(l);
        vals.push_back(local_ref(l, b->keep_spans[i])); // 在这里算（lambda 里的 #fn_box 从外一层的上下文拿）
    }
    hir::Function *fn = nullptr;
    StructType *ctx_type = nullptr;
    lambda(cast<Lambda>(b->args[1]), ct, &keep, &fn, &ctx_type);
    if (!fn || !ctx_type) return error_expr(s);
    int alloc_slot = ai->method_index("alloc");
    if (alloc_slot < 0) return error_expr(s);
    FnType *alloc_sig = iface_sig(ai, ai->methods[(size_t)alloc_slot], T.u8_t());
    ErrorUnionType *eut = T.error_union(err, ct);
    u64 size = type_size(ctx_type), align = std::max<u64>(type_align(ctx_type), 16);
    Type *bytes = T.pointer(T.u8_t(), false, true), *word = T.pointer(T.usize(), false);
    auto num = [&](u64 v) { return P.make<hir::IntConst>(T.usize(), s, APInt(64, v)); };
    auto *pre = P.make<hir::Block>(s);
    hir::Expr *av = hoist(a, pre, "__alloc");
    hir::Local *p = hidden_local("__box", alloc_sig->ret, s, false);
    pre->stmts.push_back(P.make<hir::VarStmt>(s, p, P.make<hir::IfaceCall>(alloc_sig->ret, s, av, (unsigned)alloc_slot, alloc_sig, std::vector<hir::Expr *>{num(16 + size), num(align)})));
    hir::Local *r = hidden_local("__boxed", eut, s, true);
    pre->stmts.push_back(P.make<hir::VarStmt>(s, r, nullptr));
    auto pref = [&] { return P.make<hir::LocalRef>(s, p); };
    auto *none = P.make<hir::Block>(s); // 要不到：error.out_of_memory
    note_error("out_of_memory");
    none->stmts.push_back(P.make<hir::AssignStmt>(s, P.make<hir::LocalRef>(s, r), P.make<hir::ErrWrapErr>(eut, s, P.make<hir::ErrorConst>(err, s, "out_of_memory"))));
    auto *got = P.make<hir::Block>(s); // 头：大小、对齐；上下文在头后面，放拷的值
    hir::Expr *raw = P.make<hir::OptValue>(bytes, s, pref(), false);
    got->stmts.push_back(P.make<hir::AssignStmt>(s, P.make<hir::Deref>(T.usize(), s, P.make<hir::Cast>(word, s, hir::CastKind::ptr_cast, raw, false)), num(size)));
    hir::Expr *raw8 = P.make<hir::Binary>(bytes, s, hir::BinOp::add, P.make<hir::OptValue>(bytes, s, pref(), false), num(8));
    got->stmts.push_back(P.make<hir::AssignStmt>(s, P.make<hir::Deref>(T.usize(), s, P.make<hir::Cast>(word, s, hir::CastKind::ptr_cast, raw8, false)), num(align)));
    hir::Expr *ctx = P.make<hir::Cast>(T.pointer(ctx_type, false), s, hir::CastKind::ptr_cast, P.make<hir::Binary>(bytes, s, hir::BinOp::add, P.make<hir::OptValue>(bytes, s, pref(), false), num(16)), false);
    hir::Local *cl = hidden_local("__ctx", ctx->type, s, false);
    got->stmts.push_back(P.make<hir::VarStmt>(s, cl, ctx));
    got->stmts.push_back(P.make<hir::AssignStmt>(s, P.make<hir::Deref>(ctx_type, s, P.make<hir::LocalRef>(s, cl)), P.make<hir::StructInit>(ctx_type, s, std::move(vals))));
    hir::Expr *c = P.make<hir::Cast>(T.pointer(ctx_type, true), s, hir::CastKind::slice_to_const, P.make<hir::LocalRef>(s, cl), false);
    got->stmts.push_back(P.make<hir::AssignStmt>(s, P.make<hir::LocalRef>(s, r), P.make<hir::ErrWrapOk>(eut, s, P.make<hir::MakeClosure>(ct, s, fn, c))));
    pre->stmts.push_back(P.make<hir::IfStmt>(s, P.make<hir::OptHas>(T.bool_t(), s, pref()), got, none));
    hir::Expr *res = P.make<hir::StmtExpr>(eut, s, pre, P.make<hir::LocalRef>(s, r));
    return expected && isa<ErrorUnionType>(expected) ? coerce(res, expected) : res;
}

// #fn_free(a, f)：还回 #fn_box 分配的上下文（头里记着大小和对齐）
hir::Expr *Checker::fn_free(const BuiltinCall *b) {
    Span s = b->span;
    if (b->args.size() != 2) {
        D.error("S010", s, "#fn_free takes the allocator and the Fn from #fn_box: '#fn_free(a, f)'");
        return error_expr(s);
    }
    Symbol *as = std_decl("std.core.mem", "Allocator");
    auto *ai = as && as->kind == Symbol::Kind::type ? dyn_cast_or_null<InterfaceType>(as->type) : nullptr;
    hir::Expr *a = check(b->args[0], nullptr), *f = check(b->args[1], nullptr);
    if (a->type->kind == TK::error || f->type->kind == TK::error) return error_expr(s);
    if (!ai || a->type != ai) {
        D.error("S002", b->args[0]->span, "#fn_free needs the mem.Allocator the Fn was boxed with, found " + type_name(a->type));
        return error_expr(s);
    }
    if (!isa<ClosureType>(f->type)) {
        D.error("S002", b->args[1]->span, "#fn_free takes an Fn from #fn_box, found " + type_name(f->type));
        return error_expr(s);
    }
    int free_slot = ai->method_index("free");
    if (free_slot < 0) return error_expr(s);
    FnType *free_sig = iface_sig(ai, ai->methods[(size_t)free_slot], T.u8_t());
    Type *bytes = T.pointer(T.u8_t(), false, true), *word = T.pointer(T.usize(), false);
    auto num = [&](u64 v) { return P.make<hir::IntConst>(T.usize(), s, APInt(64, v)); };
    auto *pre = P.make<hir::Block>(s);
    hir::Expr *av = hoist(a, pre, "__alloc");
    hir::Local *raw = hidden_local("__box", bytes, s, false);
    hir::Expr *ctx = P.make<hir::Cast>(bytes, s, hir::CastKind::closure_ctx, f, false);
    pre->stmts.push_back(P.make<hir::VarStmt>(s, raw, P.make<hir::Binary>(bytes, s, hir::BinOp::sub, ctx, num(16))));
    auto rref = [&] { return P.make<hir::LocalRef>(s, raw); };
    hir::Expr *size = P.make<hir::Deref>(T.usize(), s, P.make<hir::Cast>(word, s, hir::CastKind::ptr_cast, rref(), false));
    hir::Expr *align = P.make<hir::Deref>(T.usize(), s, P.make<hir::Cast>(word, s, hir::CastKind::ptr_cast, P.make<hir::Binary>(bytes, s, hir::BinOp::add, rref(), num(8)), false));
    hir::Expr *total = P.make<hir::Binary>(T.usize(), s, hir::BinOp::add, size, num(16));
    pre->stmts.push_back(P.make<hir::ExprStmt>(s, P.make<hir::IfaceCall>(free_sig->ret, s, av, (unsigned)free_slot, free_sig, std::vector<hir::Expr *>{rref(), total, align})));
    return P.make<hir::StmtExpr>(T.void_t(), s, pre, P.make<hir::Undef>(T.void_t(), s));
}

// lambda 的体试着查一遍得到它的类型（推 Fn(T) $R 的 $R）：参数按推出来的类型绑上；查完把报的、造的函数、
// 登记的局部变量都去掉（之后按 Fn(T) R 再正式查一遍）；类型定不下来（出错、没类型的字面量）是空
Type *Checker::lambda_body_type(const Lambda *lam, const std::vector<Type *> &ps) {
    size_t diags = D.count(), fns = P.functions.size(), locals = fn_locals_.size();
    scopes_.emplace_back();
    for (size_t i = 0; i < ps.size(); i++) {
        const Capture &c = *lam->params[i].pattern;
        if (c.destructure || c.name == "_") continue;
        scopes_.back()[c.name] = hidden_local(c.name, ps[i], c.span, false);
    }
    hir::Expr *v = check(lam->body, nullptr);
    scopes_.pop_back();
    D.truncate(diags);
    drop_trial_fns(fns);
    fn_locals_.resize(locals);
    if (v->type->kind == TK::error || v->type->is_untyped()) return nullptr;
    return v->type;
}

// 只拿类型的试查（lambda_body_type、#TypeOf）里造的 lambda / 比较函数（名字以正在查的函数开头）去掉；
// 顺带造出来的泛型实例留着（实例的缓存记着它，后面用到时要生成）
void Checker::drop_trial_fns(size_t from) {
    if (!cur_fn_ || from >= P.functions.size()) return;
    std::string pre = cur_fn_->symbol + ".";
    auto it = std::remove_if(P.functions.begin() + (ptrdiff_t)from, P.functions.end(), [&](hir::Function *f) { return StringRef(f->symbol).starts_with(pre); });
    P.functions.erase(it, P.functions.end());
}

// 具名函数当值：交给 Fn 的用一个转接函数（多一个不用的上下文参数），交给 *fn 的就是它的地址
hir::Expr *Checker::fn_value(Symbol &s, const Ident *n, Type *expected) {
    resolve(s);
    if (!s.fn) return error_expr(n->span);
    return fn_value_of(s.fn, n->name, n->span, expected);
}

// 一个函数（具名的、别的模块的、类型上的方法）当值：交给 Fn 的用转接函数，交给 *fn 的是它的地址（按 C 的约定），
// 没有期望的类型时是 Fn(…) R
hir::Expr *Checker::fn_value_of(hir::Function *f, StringRef name, Span span, Type *expected) {
    if (!f || !f->type) return error_expr(span);
    if (auto *o = dyn_cast_or_null<OptionalType>(expected)) expected = o->elem; // ?*fn / ?Fn（C 的函数指针可能为空）：按里面的查、调用方再包上
    if (auto *ct = dyn_cast_or_null<ClosureType>(expected)) {
        if (ct->sig != f->type) {
            D.error("S002", span, "expected " + type_name(ct) + ", found '" + name + "' of type " + type_name(f->type));
            return error_expr(span);
        }
        use(f);
        return P.make<hir::MakeClosure>(ct, span, thunk_for(f), nullptr);
    }
    if (auto *pt = dyn_cast_or_null<PointerType>(expected); pt && isa<FnType>(pt->elem)) {
        if (pt->elem != f->type) {
            D.error("S002", span, "expected " + type_name(pt) + ", found '" + name + "' of type " + type_name(f->type));
            return error_expr(span);
        }
        use(f);
        P.c_fn_plans.try_emplace(cast<FnType>(pt->elem), nullptr);
        return P.make<hir::FnRef>(pt, span, f);
    }
    if (expected && expected->kind == TK::error) return error_expr(span);
    if (!expected || expected->kind == TK::anyval) { // 没有期望的类型（f: $F、const g = f;）：就是 Fn(…) R（自己定的，空的上下文、basalt 的约定，什么类型都能传）
        use(f);
        return P.make<hir::MakeClosure>(T.closure(f->type), span, thunk_for(f), nullptr);
    }
    D.error("S006", span, "'" + name + "' used as a value needs a function type: 'Fn(…) R' or '*fn (…) R'");
    return error_expr(span);
}

// 具名函数交给 Fn：在用到的模块里生成 f.fn(ctx, …) { return f(…); }
hir::Function *Checker::thunk_for(hir::Function *f) {
    if (auto it = thunks_.find(f); it != thunks_.end()) return it->second;
    auto *fn = P.make<hir::Function>();
    fn->symbol = f->symbol + ".fn";
    fn->display = f->display;
    fn->module = unit_;
    fn->span = f->span;
    std::vector<Type *> ps{T.pointer(T.u8_t(), true)};
    auto *ctx = hidden_local("__ctx", ps[0], f->span, false);
    ctx->is_param = true;
    fn->params.push_back(ctx);
    std::vector<hir::Expr *> args;
    for (size_t i = 0; i < f->type->params.size(); i++) {
        auto *l = hidden_local("a" + std::to_string(i), f->type->params[i], f->span, false);
        l->is_param = true;
        l->param_index = (unsigned)ps.size();
        fn->params.push_back(l);
        ps.push_back(l->type);
        args.push_back(P.make<hir::LocalRef>(f->span, l));
    }
    fn->type = T.function(ps, f->type->ret);
    hir::Expr *call = P.make<hir::Call>(f->type->ret, f->span, use(f), std::move(args));
    auto *body = P.make<hir::Block>(f->span);
    if (f->type->ret->kind == TK::void_) body->stmts.push_back(P.make<hir::ExprStmt>(f->span, call));
    else body->stmts.push_back(P.make<hir::ReturnStmt>(f->span, call));
    fn->body = body;
    P.functions.push_back(fn);
    thunks_[f] = fn;
    thunk_target_[fn] = f;
    return fn;
}

// 调一个值：Fn（上下文排在实参前面）或者 *fn（C 的函数指针）
hir::Expr *Checker::call_value(hir::Expr *c, const Call *n) {
    if (c->type->kind == TK::error) return error_expr(n->span);
    FnType *sig = nullptr;
    bool closure = false;
    if (auto *ct = dyn_cast<ClosureType>(c->type)) sig = ct->sig, closure = true;
    else if (auto *pt = dyn_cast<PointerType>(c->type); pt && isa<FnType>(pt->elem)) sig = cast<FnType>(pt->elem);
    if (!sig) {
        D.error("S011", n->callee->span, "this is " + type_name(c->type) + ", not a function, so it can't be called");
        return error_expr(n->span);
    }
    if (n->args.size() != sig->params.size()) {
        D.error("S010", n->span, "this " + type_name(c->type) + " takes " + std::to_string(sig->params.size()) + " argument" + (sig->params.size() == 1 ? "" : "s") +
                                     ", got " + std::to_string(n->args.size()));
        return error_expr(n->span);
    }
    std::vector<hir::Expr *> args;
    // 每次贴时定的参数（inline fn 的 Fn($X)）：inline fn 的体自己查一遍时实参照自己的类型（真正用时是贴进调用处的，这一遍不生成）
    for (size_t i = 0; i < n->args.size(); i++) args.push_back(expr(n->args[i], sig->params[i] == T.per_paste() ? nullptr : sig->params[i]));
    if (!closure) P.c_fn_plans.try_emplace(sig, nullptr); // 经 *fn 调：按 C 的约定
    return P.make<hir::CallValue>(sig->ret, n->span, c, closure ? with_ctx(sig) : sig, closure, std::move(args));
}

// 现在在哪个 inline fn 的体里（贴块时块是写在调用处的，往外找）；不在是空
Checker::PasteFrame *Checker::paste_target() {
    for (size_t i = pastes_.size(); i-- > 0;)
        if (!pastes_[i].in_block) return &pastes_[i];
    return nullptr;
}

// 要不要贴：有尾随块，或者有表达式 lambda 交给 Fn 参数（体是块的 lambda 照普通的交）
bool Checker::wants_paste(const hir::Function *fn, const Call *n, size_t self_n) {
    if (!fn->decl || !fn->decl->is_inline || !fn->type) return false;
    if (n->trailing) return true;
    for (Type *p : fn->type->params) // 收 fmt.Interp 的一定贴（插值字符串在这里展开）
        if (is_interp(p)) return true;
    for (size_t k = 0; k < n->args.size(); k++) {
        auto *l = dyn_cast<Lambda>(n->args[k]);
        if (l && !isa<Block>(l->body) && k + self_n < fn->type->params.size() && isa<ClosureType>(fn->type->params[k + self_n])) return true;
    }
    return false;
}

// inline fn 的调用贴进来（syntax.md 第 13.1 节）：在调用处把实参分好——交给 Fn 参数的尾随块和表达式 lambda 记下来，
// 等体里调到时贴；别的实参在这里算好。体在 inline fn 所在的模块里查（别的模块的交给它的 Checker，块再回到这里查）；
// self_args 是 x.f() 的 x，pre 是泛型调用里已经查过的实参
hir::Expr *Checker::paste_call(hir::Function *fn, const Call *n, std::vector<hir::Expr *> self_args, const std::vector<hir::Expr *> *pre) {
    const FnDecl *f = fn->decl;
    // 运行时的参数（和 fn->type->params 一一对应）和它们的实参：编译期的参数也写在实参里（simd.each(8, xs, ys)），
    // 按 f->params 的位置对上、跳过它们；self 的实参是空的，最后一个可能是尾随块
    std::vector<const Param *> rparams;
    std::vector<const Node *> rargs;
    size_t self_n = self_args.size();
    for (size_t k = 0; k < f->params.size(); k++) {
        if (compile_time_param(f->params[k])) continue;
        rparams.push_back(&f->params[k]);
        rargs.push_back(k < self_n ? nullptr : k - self_n < n->args.size() ? n->args[k - self_n] : n->trailing);
    }
    size_t total = self_n + n->args.size() + (n->trailing ? 1 : 0);
    if (n->trailing && (fn->type->params.empty() || !isa<ClosureType>(fn->type->params.back()))) {
        D.error("S010", n->trailing->span, "a trailing block goes to an 'inline fn' whose last parameter is 'Fn'; '" + fn->display + "' has none");
        return error_expr(n->span);
    }
    if (total != f->params.size()) {
        D.error("S010", n->span, "'" + fn->display + "' takes " + std::to_string(f->params.size() - self_n) + " arguments" +
                                     (n->trailing ? " (the trailing block is the last)" : "") + ", got " + std::to_string(total - self_n));
        return error_expr(n->span);
    }
    PasteArgs args;
    for (size_t i = 0; i < fn->type->params.size(); i++) {
        Type *pt = fn->type->params[i];
        const Node *arg = rargs[i];
        auto *lam = dyn_cast_or_null<Lambda>(arg);
        if (auto *ct = dyn_cast<ClosureType>(pt); ct && lam && (arg == n->trailing || !isa<Block>(lam->body))) {
            if (isa<Block>(lam->body) && ct->sig->ret->kind != TK::void_) { // 块里的 return 是外层的，块没有值
                D.error("S010", lam->span, "a trailing block gives no value, and '" + rparams[i]->name + "' needs " + type_name(ct->sig->ret) + "; pass a lambda '|…| value' in the parentheses");
                return error_expr(n->span);
            }
            args.bodies[rparams[i]->name] = {lam, ct->sig};
            continue;
        }
        if (arg && arg == n->trailing) { // self 的 arg 是空的，没有尾随块时也是空的
            D.error("S010", n->trailing->span, "a trailing block goes to an 'inline fn' whose last parameter is 'Fn'; '" + rparams[i]->name + "' is " + type_name(pt));
            return error_expr(n->span);
        }
        if (is_interp(pt) && arg) { // fmt.Interp：插值字符串留着等 #write 展开（洞到时候回到这里查），别的要是一个字符串
            if (auto *is = dyn_cast<IString>(arg)) {
                args.interps[rparams[i]->name] = {is, nullptr};
                continue;
            }
            if (auto *id = dyn_cast<Ident>(arg)) // 外层 inline fn 的 fmt.Interp 参数原样交下去：洞照旧在最初的调用处算
                if (PasteFrame *outer = paste_target())
                    if (auto it = outer->interps.find(id->name); it != outer->interps.end()) {
                        InterpArg fwd = it->second;
                        if (!fwd.home) fwd.home = outer, fwd.home_checker = this;
                        args.interps[rparams[i]->name] = fwd;
                        continue;
                    }
            hir::Expr *v = check(arg, nullptr);
            if (auto *p = dyn_cast<PointerType>(v->type); p && !p->many && isa<ArrayType>(p->elem)) v = coerce(v, T.slice(cast<ArrayType>(p->elem)->elem, true)); // &buf
            if (v->type->kind == TK::error) return error_expr(n->span);
            if (is_interp(v->type)) { // inline fn 自己的体按普通函数查的那一遍：它的 fmt.Interp 参数交下去，只查不展开
                args.interps[rparams[i]->name] = {};
                continue;
            }
            if (!is_string(v->type)) {
                D.error("S002", arg->span, "this takes a string or an interpolated string, found " + type_name(v->type));
                return error_expr(n->span);
            }
            args.interps[rparams[i]->name] = {nullptr, coerce(v, T.slice(T.u8_t(), true))};
            continue;
        }
        hir::Expr *given = pre && i < pre->size() ? (*pre)[i] : nullptr;
        args.binds.push_back({rparams[i], i < self_args.size() ? coerce(self_args[i], pt) : given ? coerce(given, pt) : expr(arg, pt)});
    }
    Checker &home = *W.mods[fn->module];
    return home.paste_in(fn, n, std::move(args), &home == this ? nullptr : this);
}

// 在 inline fn 所在的模块里贴它的体：参数存进局部变量（名字就是参数名，作用域只有它的体），它的 return / try 写结果、跳出；
// caller 不空时是别的模块的调用（这个 Checker 正在干的先存起来，查完换回去）
hir::Expr *Checker::paste_in(hir::Function *fn, const Call *n, PasteArgs args, Checker *caller) {
    const FnDecl *f = fn->decl;
    std::optional<Suspended> away;
    if (caller) {
        away = suspend();
        cur_fn_ = caller->cur_fn_;       // 贴进的是调用方的函数（return 的去处另有 PasteFrame）
        emit_unit_ = caller->emit_unit_; // 代码生成在调用方的模块里：用到这里的私有函数要外部链接
    }
    PasteFrame pf{nullptr, nullptr, fn->type->ret, fn->display, std::move(args.bodies), std::move(args.interps), {}, {}, env_, cur_struct_};
    pf.caller = caller;
    auto *blk = P.make<hir::Block>(n->span);
    blk->inlined = fn; // 调试信息记成内联到调用处（调用方的行表里只有它自己的文件，调试器看得到内联的帧）
    blk->call_site = n->span;
    std::vector<hir::Local *> param_locals;
    for (auto &[p, v] : args.binds) {
        auto *l = P.make<hir::Local>();
        l->name = p->name.str();
        l->type = v->type;
        l->span = p->span;
        if (!caller && !frames_.empty()) local_frames_[l] = (unsigned)frames_.size();
        blk->stmts.push_back(P.make<hir::VarStmt>(p->span, l, v));
        param_locals.push_back(l);
    }
    Type *ret = fn->type->ret;
    if (ret->kind != TK::void_ && ret->kind != TK::noreturn && ret->kind != TK::error) {
        pf.result = hidden_local("__inline", ret, n->span, true);
        blk->stmts.push_back(P.make<hir::VarStmt>(n->span, pf.result, nullptr));
    }
    auto *exit = P.make<hir::WhileStmt>(n->span);
    exit->once = true;
    pf.exit = exit;
    // 换成 inline fn 自己的作用域（只有参数）、没有循环、它的绑定；同一个模块的把调用处的存进 PasteFrame（贴块时换回去）
    if (!caller) {
        pf.caller_scopes = std::move(scopes_);
        pf.caller_loops = std::move(loops_);
    }
    scopes_.clear();
    loops_.clear();
    scopes_.emplace_back();
    for (hir::Local *l : param_locals) scopes_.back()[l->name] = l;
    env_ = fn_env_.lookup(fn);
    cur_struct_ = fn->owner;
    pastes_.push_back(std::move(pf));
    size_t first_diag = D.count();
    auto *ib = P.make<hir::Block>(f->body->span);
    if (f->is_arrow) {
        hir::Expr *v = expr(f->body, ret->kind == TK::void_ ? nullptr : ret);
        if (pastes_.back().result) ib->stmts.push_back(P.make<hir::AssignStmt>(f->body->span, P.make<hir::LocalRef>(f->body->span, pastes_.back().result), v));
        else ib->stmts.push_back(P.make<hir::ExprStmt>(f->body->span, v));
    } else {
        push_stmts(ib, cast<Block>(f->body)->stmts);
    }
    // !void 走到末尾：结果是没错
    if (auto *eu = dyn_cast<ErrorUnionType>(ret); eu && eu->payload->kind == TK::void_ && !terminates(ib))
        ib->stmts.push_back(P.make<hir::AssignStmt>(n->span, P.make<hir::LocalRef>(n->span, pastes_.back().result), P.make<hir::ErrWrapOk>(eu, n->span, nullptr)));
    exit->body = ib;
    // inline fn 自己的体里、贴到这里才出的错：报在调用处（它自己的体另外按普通函数查过）
    D.retarget(first_diag, f->span, n->span, "'" + fn->display + "' can't be pasted here: ");
    PasteFrame done = std::move(pastes_.back());
    pastes_.pop_back();
    if (caller) {
        resume(*away);
    } else {
        scopes_ = std::move(done.caller_scopes);
        loops_ = std::move(done.caller_loops);
        env_ = done.caller_env;
        cur_struct_ = done.caller_struct;
    }
    blk->stmts.push_back(exit);
    hir::Expr *value = done.result ? (hir::Expr *)P.make<hir::LocalRef>(n->span, done.result) : P.make<hir::Undef>(ret->kind == TK::error ? T.error() : ret, n->span);
    return P.make<hir::StmtExpr>(value->type, n->span, blk, value);
}

// inline fn 的体里调了贴进来的 Fn 参数：实参在这里（inline fn 的体里）算，块回到调用处查
hir::Expr *Checker::paste_body(PasteFrame &pf, const PastedBody &pb, const Call *n) {
    FnType *sig = pb.sig;
    if (n->args.size() != sig->params.size()) {
        D.error("S010", n->span, "this takes " + std::to_string(sig->params.size()) + " arguments, got " + std::to_string(n->args.size()));
        return error_expr(n->span);
    }
    if (pb.lambda->params.size() != sig->params.size()) {
        D.error("S010", pb.lambda->span, "this trailing block takes " + std::to_string(pb.lambda->params.size()) + " value" + (pb.lambda->params.size() == 1 ? "" : "s") +
                                             ", and the inline fn passes " + std::to_string(sig->params.size()));
        return error_expr(n->span);
    }
    std::vector<hir::Expr *> vals;
    for (size_t i = 0; i < n->args.size(); i++) { // 每次贴时定的参数（Fn($X)）：照实参自己的类型
        Type *want = sig->params[i] == T.per_paste() ? nullptr : sig->params[i];
        vals.push_back(expr(n->args[i], want));
        if (!want && vals.back()->type->is_untyped())
            D.error("S026", n->args[i]->span, "this block parameter takes the type of what's passed: give the literal a type, e.g. '3 as i32'");
    }
    return in_caller(pf, [&](Checker &c) { return c.paste_block(pb, vals, n->span); });
}

// 在调用处查一个贴进来的块（作用域、循环、绑定已经是调用处的）：参数绑上实参，体是语句或者给值的表达式
hir::Expr *Checker::paste_block(const PastedBody &pb, const std::vector<hir::Expr *> &vals, Span at) {
    const Lambda *lam = pb.lambda;
    FnType *sig = pb.sig;
    scopes_.emplace_back();
    auto *blk = P.make<hir::Block>(lam->span);
    blk->back_to_caller = true; // 调用方的代码：调试信息回到调用方的作用域
    for (size_t i = 0; i < lam->params.size(); i++) {
        const LambdaParam &lp = lam->params[i];
        if (lp.type) {
            Type *w = resolve_type(lp.type);
            Type *have = sig->params[i] == T.per_paste() ? vals[i]->type : sig->params[i];
            if (w != have && w->kind != TK::error) D.error("S002", lp.type->span, "this parameter is " + type_name(have) + " here, not " + type_name(w));
        }
        bind_capture(*lp.pattern, vals[i], blk);
    }
    hir::Expr *value = nullptr;
    if (auto *b = dyn_cast<Block>(lam->body)) {
        push_stmts(blk, b->stmts);
    } else if (sig->ret->kind == TK::void_) {
        push_stmt(blk, lam->body); // |x| io.print(…)：当语句
    } else {
        value = expr(lam->body, sig->ret);
    }
    scopes_.pop_back();
    if (!value) value = P.make<hir::Undef>(sig->ret, at);
    return P.make<hir::StmtExpr>(value->type, at, blk, value);
}

// inline fn 的体里的 return：写结果、跳出贴进来的代码（返回错误时 errdefer 要跑）
hir::Stmt *Checker::paste_return(PasteFrame &pf, const Return *r, Span span) {
    auto *b = P.make<hir::Block>(span);
    auto *br = P.make<hir::BreakStmt>(span, pf.exit);
    Type *ret = pf.ret;
    hir::Expr *v = nullptr;
    if (r->value) {
        if (ret->kind == TK::void_) D.error("S002", r->value->span, "'" + pf.name + "' returns void; remove the value");
        else v = expr(r->value, ret);
    } else if (auto *eu = dyn_cast<ErrorUnionType>(ret); eu && eu->payload->kind == TK::void_) {
        v = P.make<hir::ErrWrapOk>(eu, span, nullptr);
    } else if (ret->kind != TK::void_ && ret->kind != TK::error) {
        D.error("S002", span, "'" + pf.name + "' returns " + type_name(ret) + "; 'return' needs a value");
    }
    if (v && pf.result) {
        b->stmts.push_back(P.make<hir::AssignStmt>(span, P.make<hir::LocalRef>(span, pf.result), v));
        if (auto *eu = dyn_cast<ErrorUnionType>(ret); eu && !isa<hir::ErrWrapOk>(v)) {
            br->path = isa<hir::ErrWrapErr>(v) ? hir::ErrPath::err : hir::ErrPath::unknown;
            br->code = P.make<hir::ErrCode>(eu->set, span, P.make<hir::LocalRef>(span, pf.result));
        }
    }
    b->stmts.push_back(br);
    return b;
}

// 值指着这个函数里的哪个局部变量（或者按值传的参数）的存储：&x、&x.f、&arr[i]、局部数组的切片、含这些的结构体 / 数组 / 可选 / 联合、
// 借了局部的接口值、上下文在栈上的 lambda、初值是这些的局部变量；都不是给空（S031，safety.md 第 2 节：只认明显的）
const hir::Local *Checker::escaping_local(const hir::Expr *e) {
    if (!e) return nullptr;
    switch (e->kind) {
    case hir::EK::addr_of: return place_local(cast<hir::AddrOf>(e)->place);
    case hir::EK::slice: {
        auto *s = cast<hir::SliceOf>(e);
        return isa<ArrayType>(s->base->type) ? place_local(s->base) : escaping_local(s->base); // 数组的位置：它的存储；指针 / 切片：跟着它
    }
    case hir::EK::cast: return escaping_local(cast<hir::Cast>(e)->value); // *T → *const T、&arr → []T、→ *anyopaque
    case hir::EK::opt_wrap: return escaping_local(cast<hir::OptWrap>(e)->value);
    case hir::EK::make_iface: return escaping_local(cast<hir::MakeIface>(e)->ptr);
    case hir::EK::union_init: return escaping_local(cast<hir::UnionInit>(e)->payload);
    case hir::EK::stmt_expr: return escaping_local(cast<hir::StmtExpr>(e)->value);
    case hir::EK::struct_init:
        for (const hir::Expr *f : cast<hir::StructInit>(e)->fields)
            if (const hir::Local *l = escaping_local(f)) return l;
        return nullptr;
    case hir::EK::array_init:
        for (const hir::Expr *x : cast<hir::ArrayInit>(e)->elems)
            if (const hir::Local *l = escaping_local(x)) return l;
        return nullptr;
    case hir::EK::make_closure: return escaping_local(cast<hir::MakeClosure>(e)->ctx);
    case hir::EK::local: return cast<hir::LocalRef>(e)->local->points_to;
    default: return nullptr;
    }
}

// 位置的根是这个函数的局部变量（经字段、数组的元素；经指针、切片的就不是了）：给出那个变量
const hir::Local *Checker::place_local(const hir::Expr *p) {
    if (auto *r = dyn_cast<hir::LocalRef>(p)) return r->local;
    if (auto *f = dyn_cast<hir::FieldRef>(p)) return place_local(f->base);
    if (auto *i = dyn_cast<hir::IndexRef>(p)) return isa<ArrayType>(i->base->type) ? place_local(i->base) : nullptr;
    if (auto *pl = dyn_cast<hir::PayloadRef>(p)) return place_local(pl->base);
    return nullptr;
}

// 赋值的目标在不在这个函数外面、在哪：全局（g:）或者经指针 / 切片参数到的调用方的内存（p:），加上字段路径；都不是（局部的、经局部指针的）给空
std::string Checker::escape_key(const hir::Expr *t) {
    std::string path;
    while (true) {
        if (auto *f = dyn_cast<hir::FieldRef>(t)) {
            path = "." + std::to_string(f->index) + path;
            t = f->base;
        } else if (auto *i = dyn_cast<hir::IndexRef>(t)) {
            path = "[]" + path;
            t = i->base;
        } else if (auto *d = dyn_cast<hir::Deref>(t)) {
            path = "*" + path;
            t = d->ptr;
        } else if (auto *pl = dyn_cast<hir::PayloadRef>(t)) {
            path = "|" + std::to_string(pl->variant) + path;
            t = pl->base;
        } else {
            break;
        }
    }
    if (auto *g = dyn_cast<hir::GlobalRef>(t)) return "g:" + g->global->symbol + path;
    if (auto *r = dyn_cast<hir::LocalRef>(t); r && r->local->is_param && (path.starts_with("*") || path.starts_with("[]")) &&
                                              (isa<PointerType>(r->local->type) || isa<SliceType>(r->local->type)))
        return "p:" + std::to_string(r->local->param_index) + path;
    return "";
}

// 局部的地址交出这个函数（返回：target 为空；存进全局 / 调用方的内存）：先记下（report_escapes 只报运行时走得到的函数里的）；
// 给同一个地方赋了不是局部地址的值就撤掉
void Checker::check_escape(const hir::Expr *v, Span at, const hir::Expr *target) {
    if (!pastes_.empty() || ct_block_depth_ || in_type_fn() || W.shadow || W.escapes_reported || !cur_fn_) return; // 贴进来的照 inline fn 自己的定义查过
    std::string key;
    if (target) {
        key = escape_key(target);
        if (key.empty()) return;
    }
    const hir::Local *l = escaping_local(v);
    if (!l) {
        if (key.empty()) return;
        if (defer_depth_) W.escape_clears.insert({cur_fn_, key}); // defer 里清掉：出口时一定清了
        std::erase_if(W.escapes, [&](const World::Escape &e) { return e.fn == cur_fn_ && e.key == key; });
        return;
    }
    std::string what = l->hidden ? "this lambda uses variables of this function (its context is on the stack)"
                                 : "this points into '" + l->name + "', a " + (l->is_param ? "parameter" : "local variable") + " of this function";
    std::string why = target ? ", so it can't be stored outside this function's frame (it's gone when the function returns)"
                             : ", so it can't be returned (it's gone when the function returns)";
    std::string fix = l->hidden ? "; keep the values with '#fn_box'" : "";
    W.escapes.push_back({cur_fn_, key, at, l->hidden ? Span{} : l->span, what + why + fix, l->name});
}

// 查完所有函数体以后报记下的逃逸；编译期求值时跑过、运行时又走不到的（从 pub / export 的、main、测试走调用和函数值）不报——
// 编译期解析 DSL 的函数返回局部数组的切片在编译期是常量
void Checker::report_escapes() {
    W.escapes_reported = true;
    if (W.escapes.empty()) return;
    llvm::DenseSet<const hir::Function *> live;
    std::vector<hir::Function *> work;
    auto add = [&](hir::Function *f) {
        if (f && live.insert(f).second) work.push_back(f);
    };
    for (hir::Function *f : P.functions)
        if (f->is_export || (f->decl && (f->decl->is_pub || f->decl->name == "main"))) add(f);
    for (const hir::Test &t : P.tests) add(t.fn);
    std::function<void(hir::Function *)> visit = add;
    reach_visit_ = &visit;
    while (!work.empty()) {
        hir::Function *f = work.back();
        work.pop_back();
        if (f->body) reach_stmt(f->body);
    }
    reach_visit_ = nullptr;
    for (const World::Escape &e : W.escapes) {
        if ((e.fn->ct_called && !live.count(e.fn)) || W.escape_clears.count({e.fn, e.key})) continue; // 只在编译期跑的不报
        D.error("S031", e.at, e.message);
        if (e.decl.file) D.note(e.decl, "'" + e.name + "' is declared here");
    }
    W.escapes.clear();
}

bool Checker::in_frame(const hir::Expr *p) {
    if (isa<hir::LocalRef>(p)) return true;
    if (auto *f = dyn_cast<hir::FieldRef>(p)) return in_frame(f->base);
    if (auto *i = dyn_cast<hir::IndexRef>(p)) return elems_inline(i->base->type) && in_frame(i->base);
    return false;
}

} // namespace bs::sema

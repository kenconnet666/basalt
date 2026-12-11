// 查询写法（syntax.md 第 14 节）：整个查询展开成循环——from / join 是一层循环，where 是 if，let / select … into y 是局部变量；
// for (查询) |y| 的体放在最里层（break 跳出整个、continue 到最里层的下一个）；into list(a) 收进 List（出错时放掉收了的、交出错误）；
// orderby 先把当时的范围变量收成记录、用 std.core.sort.sort_by 排好（稳定）再接着查；group … by … into map(a) 收成 HashMap(K, List(V))
#include "sema/check/checker.h"

namespace bs::sema {

// std 里的一个模块（按前缀找它的 Checker）；没读进来是空
Checker *Checker::std_mod(StringRef prefix) {
    for (unsigned i = 0; i < W.units.size(); i++)
        if (W.units[i].prefix == prefix) return W.mods[i].get();
    return nullptr;
}

// std 的泛型类型的实例（List(T)、HashMap(K, V)）：在它所在的模块里造
NamedType *Checker::std_instance(StringRef module, StringRef name, std::vector<Type *> args, Span at) {
    Symbol *s = std_decl(module, name);
    Checker *home = std_mod(module);
    if (!s || !home || s->kind != Symbol::Kind::ctor) {
        D.error("S004", at, "this needs " + module + "." + name + " (import std.core.collections)");
        return nullptr;
    }
    std::vector<Binding> given;
    for (Type *t : args) {
        Binding b;
        b.type = t;
        given.push_back(b);
    }
    return dyn_cast_or_null<NamedType>(home->type_instance(cast<VarDecl>(s->decl), given, at));
}

// 查询当值（syntax.md 第 14.1 节）：没有 into、不在 for 里的查询是一个惰性的序列——展开的循环包成一个生成器
// （所在函数.q序号，select 的地方 yield），用到的外层变量按值拷进它的上下文（一个按值传的结构体参数，生成器把它拷进帧）：
// 它可能活得比这一帧久（能返回、能先存着）。结果是 co.Gen(T)，T 是 select 的值的类型
hir::Expr *Checker::query_gen(const Query *q) {
    Span s = q->span;
    if (q->group_key) {
        D.error("S002", q->select_span, "'group … by …' ends the query with 'into map(a)'");
        return error_expr(s);
    }
    if (!cur_fn_) {
        D.error("S005", s, "a query as a lazy sequence goes inside a function");
        return error_expr(s);
    }
    auto *fn = P.make<hir::Function>();
    unsigned id = ++lambda_count_;
    fn->symbol = cur_fn_->symbol + ".q" + std::to_string(id);
    fn->display = cur_fn_->display + ".q" + std::to_string(id);
    fn->module = unit_;
    fn->span = s;
    StructType *ctx_type = T.new_struct();
    ctx_type->name = fn->symbol + ".ctx";
    ctx_type->display = fn->display + " context";
    ctx_type->span = s;
    ctx_type->state = NamedType::State::resolved;
    hir::Local *ctx = hidden_local("__ctx", ctx_type, s, false);
    ctx->is_param = true;
    fn->params.push_back(ctx);
    BodyState saved = save_body();
    DepthGuard rt(runtime_depth_);
    LambdaFrame lf{scopes_.size(), fn, ctx, ctx_type, {}, false};
    lf.by_value = true;
    frames_.push_back(std::move(lf));
    scopes_.emplace_back();
    cur_fn_ = fn;
    body_errors_ = D.errors();
    auto *all = P.make<hir::WhileStmt>(s);
    all->once = true;
    auto *outer = P.make<hir::Block>(s);
    Type *yt = nullptr;
    QueryRun r{q, all, nullptr, {}, nullptr};
    auto tail = [&](hir::Block *body) {
        hir::Expr *v = query_select(q);
        if (v->type->kind == TK::error) return;
        if (!yt) yt = v->type;
        body->stmts.push_back(P.make<hir::YieldStmt>(q->select->span, coerce(v, yt)));
    };
    r.tail = tail;
    query_clauses(r, 0, q->clauses.size(), outer);
    all->body = outer;
    auto *body = P.make<hir::Block>(s);
    body->stmts.push_back(all);
    scopes_.pop_back();
    LambdaFrame fr = std::move(frames_.back());
    frames_.pop_back();
    restore_body(saved);
    NamedType *gen = yt ? std_instance("std.core.concurrent.co", "Gen", {yt}, s) : nullptr;
    if (!gen) return error_expr(s);
    need_frames(s);
    fn->yields = yt;
    fn->type = T.function({ctx_type}, gen);
    fn->body = body;
    P.functions.push_back(fn);
    std::vector<hir::Expr *> inits; // 外层这一帧里去拿（外层也是 lambda / 生成器时经它的上下文）
    for (hir::Local *l : fr.captured) inits.push_back(place_in(l, (unsigned)frames_.size(), s));
    return P.make<hir::Call>(gen, s, fn, std::vector<hir::Expr *>{P.make<hir::StructInit>(ctx_type, s, std::move(inits))});
}

// 调一个方法（self 按它要的取地址 / 解引用）；没有这个方法时报错返回空
hir::Expr *Checker::method_call(hir::Expr *recv, StringRef name, std::vector<hir::Expr *> args, Span at) {
    Type *t = recv->type;
    if (auto *p = dyn_cast<PointerType>(t); p && !p->many) t = p->elem;
    auto *nt = dyn_cast<NamedType>(t);
    hir::Function *fn = method_of(nt, name);
    if (!fn || !fn->type || fn->type->params.empty()) {
        D.error("S012", at, type_name(recv->type) + " has no method '" + name + "'");
        return nullptr;
    }
    bool no_self = false;
    hir::Expr *self = self_arg(recv, fn->type->params[0], nt, at, name, &no_self);
    if (!self) return nullptr;
    std::vector<hir::Expr *> all{self};
    for (size_t i = 0; i < args.size() && i + 1 < fn->type->params.size(); i++) all.push_back(coerce(args[i], fn->type->params[i + 1]));
    return P.make<hir::Call>(fn->type->ret, at, use(fn), std::move(all));
}

// 一个 from / join 的数据源：一层循环，c.name 绑上当前的元素（在新的作用域里），inner 往循环体里接着写
bool Checker::query_source(QueryRun &r, const QueryClause &c, hir::Block *out, llvm::function_ref<void(hir::Block *)> inner) {
    Span s = c.span;
    auto *loop = P.make<hir::WhileStmt>(s);
    auto *body = P.make<hir::Block>(s);
    auto ref = [&](hir::Local *l) { return P.make<hir::LocalRef>(s, l); };
    auto one = [&](Type *t) { return P.make<hir::IntConst>(t, s, APInt(cast<IntType>(t)->bits, 1)); };
    hir::Expr *elem = nullptr; // 循环体里当前的元素（还没绑名字）
    if (auto *rg = dyn_cast<Range>(c.expr)) { // lo..hi
        hir::Expr *lo = check(rg->lo, nullptr), *hi = check(rg->hi, nullptr);
        if (!unify(lo, hi, rg->span)) return false;
        Type *t = lo->type->is_untyped() ? (Type *)T.usize() : lo->type;
        lo = coerce(lo, t), hi = coerce(hi, t);
        if (!isa<IntType>(t)) {
            D.error("S002", rg->span, "a range needs integers, found " + type_name(t));
            return false;
        }
        hir::Local *i = hidden_local("__i", t, s, true), *end = hidden_local("__hi", t, s, false);
        out->stmts.push_back(P.make<hir::VarStmt>(s, i, lo));
        out->stmts.push_back(P.make<hir::VarStmt>(s, end, hi));
        loop->cond = P.make<hir::Compare>(T.bool_t(), s, rg->inclusive ? hir::CmpOp::le : hir::CmpOp::lt, ref(i), ref(end));
        loop->cont = P.make<hir::CompoundAssign>(s, hir::BinOp::add_wrap, ref(i), one(t));
        elem = ref(i);
    } else {
        hir::Expr *src = check(c.expr, nullptr);
        if (src->type->kind == TK::error) return false;
        Type *t = src->type;
        if (auto *p = dyn_cast<PointerType>(t); p && !p->many && isa<ArrayType>(p->elem)) src = P.make<hir::Deref>(p->elem, s, src), t = p->elem;
        auto *nt = dyn_cast<NamedType>(t);
        if (auto *st = dyn_cast_or_null<StructType>(nt); st && st->field_index("items") >= 0 && isa<SliceType>(st->fields[(size_t)st->field_index("items")].type)) {
            src = P.make<hir::FieldRef>(st->fields[(size_t)st->field_index("items")].type, s, src, (unsigned)st->field_index("items")); // List：它的 items
            t = src->type;
            nt = nullptr;
        }
        if (isa<SliceType>(t) || isa<ArrayType>(t)) {
            hir::Expr *seq = hoist(src, out, "__seq");
            hir::Local *i = hidden_local("__i", T.usize(), s, true), *n = hidden_local("__n", T.usize(), s, false);
            out->stmts.push_back(P.make<hir::VarStmt>(s, n, P.make<hir::Len>(T.usize(), s, seq)));
            out->stmts.push_back(P.make<hir::VarStmt>(s, i, P.make<hir::IntConst>(T.usize(), s, APInt(64, 0))));
            loop->cond = P.make<hir::Compare>(T.bool_t(), s, hir::CmpOp::lt, ref(i), ref(n));
            loop->cont = P.make<hir::CompoundAssign>(s, hir::BinOp::add_wrap, ref(i), one(T.usize()));
            Type *et = isa<SliceType>(t) ? cast<SliceType>(t)->elem : cast<ArrayType>(t)->elem;
            elem = P.make<hir::IndexRef>(et, s, seq, ref(i), false);
        } else if (nt && (nt->methods.count("next") || nt->methods.count("iter"))) {
            // 迭代器：next(self: *Self) ?T；容器先 iter() 拿迭代器
            hir::Expr *it_v = src;
            if (!nt->methods.count("next")) {
                if (!is_place(src)) src = hoist(src, out, "__src");
                it_v = method_call(src, "iter", {}, s);
                if (!it_v) return false;
            }
            hir::Local *it = hidden_local("__it", it_v->type, s, true);
            out->stmts.push_back(P.make<hir::VarStmt>(s, it, it_v));
            hir::Expr *nx = method_call(ref(it), "next", {}, s);
            if (!nx) return false;
            auto *ot = dyn_cast<OptionalType>(nx->type);
            if (!ot) {
                D.error("S002", c.expr->span, "a query's 'next()' returns ?T, found " + type_name(nx->type));
                return false;
            }
            hir::Local *o = hidden_local("__next", ot, s, false);
            body->stmts.push_back(P.make<hir::VarStmt>(s, o, nx));
            body->stmts.push_back(P.make<hir::IfStmt>(s, P.make<hir::Unary>(T.bool_t(), s, hir::UnOp::not_, P.make<hir::OptHas>(T.bool_t(), s, ref(o))), P.make<hir::BreakStmt>(s, loop), nullptr));
            elem = P.make<hir::OptValue>(ot->elem, s, ref(o), false);
        } else {
            D.error("S002", c.expr->span, "a query takes an array, a slice, a range, a List or something with 'next()' / 'iter()', found " + type_name(src->type));
            return false;
        }
    }
    scopes_.emplace_back();
    hir::Local *x = declare_local(c.name, c.name_span, elem->type, false);
    body->stmts.push_back(P.make<hir::VarStmt>(s, x, elem));
    size_t nvars = r.vars.size();
    r.vars.push_back(x);
    hir::WhileStmt *outer_inner = r.inner;
    r.inner = loop;
    inner(body);
    r.inner = outer_inner;
    r.vars.resize(nvars);
    scopes_.pop_back();
    loop->body = body;
    out->stmts.push_back(loop);
    return true;
}

// clauses[i..last) 展开进 out；都展开完时调 r.tail（最里层，select 之后）
void Checker::query_clauses(QueryRun &r, size_t i, size_t last, hir::Block *out) {
    if (i == last) {
        r.tail(out);
        return;
    }
    const QueryClause &c = r.q->clauses[i];
    switch (c.kind) {
    case QueryClause::Kind::from:
        query_source(r, c, out, [&](hir::Block *body) { query_clauses(r, i + 1, last, body); });
        return;
    case QueryClause::Kind::join:
        // join y in ys on kx equals ky：又一层循环，先比两边的键
        query_source(r, c, out, [&](hir::Block *body) {
            hir::Expr *kl = check(c.key_l, nullptr), *kr = check(c.key_r, nullptr);
            if (kl->type->kind == TK::error || kr->type->kind == TK::error) return;
            size_t before = D.count();
            if (!unify(kl, kr, c.span)) {
                D.truncate(before);
                D.error("S002", c.key_l->span.to(c.key_r->span), "the keys of 'join' don't match: operands don't match: " + type_name(kl->type) + " and " + type_name(kr->type));
                return;
            }
            hir::Expr *eq = value_eq(kl, kr, c.span);
            if (!eq) {
                D.error("S002", c.key_l->span, "the keys of 'join' can't be compared with == (" + type_name(kl->type) + ")");
                return;
            }
            auto *then = P.make<hir::Block>(c.span);
            query_clauses(r, i + 1, last, then);
            body->stmts.push_back(P.make<hir::IfStmt>(c.span, eq, then, nullptr));
        });
        return;
    case QueryClause::Kind::where: {
        hir::Expr *cond = expr(c.expr, T.bool_t());
        auto *then = P.make<hir::Block>(c.span);
        query_clauses(r, i + 1, last, then);
        out->stmts.push_back(P.make<hir::IfStmt>(c.span, cond, then, nullptr));
        return;
    }
    case QueryClause::Kind::let: case QueryClause::Kind::into: {
        hir::Expr *v = check(c.expr, nullptr);
        if (v->type->is_untyped()) {
            D.error("S006", c.expr->span, "give this value a type: '" + source_text(c.expr->span) + " as u32'");
            v = error_expr(c.expr->span);
        }
        scopes_.emplace_back();
        hir::Local *l = declare_local(c.name, c.name_span, v->type, false);
        out->stmts.push_back(P.make<hir::VarStmt>(c.span, l, v));
        size_t nvars = r.vars.size();
        r.vars.push_back(l);
        query_clauses(r, i + 1, last, out);
        r.vars.resize(nvars);
        scopes_.pop_back();
        return;
    }
    case QueryClause::Kind::orderby:
        D.error("S002", c.span, "'orderby' collects and sorts first: end the query with 'into list(a)'");
        return;
    }
}

// 选出来的值（最里层的作用域里查）：字面量要有类型
hir::Expr *Checker::query_select(const Query *q) {
    hir::Expr *v = check(q->select, nullptr);
    if (v->type->is_untyped()) {
        D.error("S006", q->select->span, "give the selected value a type: '" + source_text(q->select->span) + " as u32'");
        return error_expr(q->select->span);
    }
    return v;
}

// for (查询) |y| 体：查询展开成循环、体在最里层；break（带标签的同样）跳出整个，continue 到最里层的下一个
hir::Stmt *Checker::query_for(const For *f, const Query *q) {
    DepthGuard rt(runtime_depth_);
    if (q->into != Query::Into::none) {
        D.error("S002", q->into_span, "a loop takes the query itself: drop 'into …' (or store the list and loop over it)");
        return nullptr;
    }
    if (q->group_key) {
        D.error("S002", q->select_span, "'group … by …' ends the query with 'into map(a)'");
        return nullptr;
    }
    if (f->captures.size() > 1) {
        D.error("S010", f->span, "a query gives one value per round: 'for (query) |x|'");
        return nullptr;
    }
    auto *all = P.make<hir::WhileStmt>(f->span); // 包住整个查询：break 跳出它
    all->once = true;
    auto *outer = P.make<hir::Block>(f->span);
    QueryRun r{q, all, nullptr, {}, nullptr};
    auto tail = [&](hir::Block *body) {
        hir::Expr *v = query_select(q);
        scopes_.emplace_back();
        if (!f->captures.empty()) {
            const Capture &c = f->captures[0];
            if (!c.destructure && c.name != "_" && find_local(c.name)) // 范围变量在体里也看得见，不能同名
                D.error("S003", c.span, "'" + c.name + "' shadows a local of the query (its range variables are visible in the loop body)");
            else bind_capture(c, v, body);
        }
        loops_.push_back({f->label, all, false});
        loops_.back().cont = r.inner;
        hir::Stmt *b = branch(f->body);
        loops_.pop_back();
        scopes_.pop_back();
        if (b) body->stmts.push_back(b);
    };
    r.tail = tail;
    query_clauses(r, 0, q->clauses.size(), outer);
    all->body = outer;
    return all;
}

// 聚合（into count / sum / min / max / first / last / any / all / avg，syntax.md 第 14.1 节）：不分配，展开成循环里的累加；
// min / max / first / last / avg 的结果是 ?T（没有元素时是 null）；first / any / all 知道结果就跳出
hir::Expr *Checker::query_aggregate(const Query *q) {
    Span s = q->span;
    for (const QueryClause &c : q->clauses)
        if (c.kind == QueryClause::Kind::orderby) {
            D.error("S002", c.span, "'orderby' collects and sorts first: it goes with 'into list(a)'");
            return error_expr(s);
        }
    auto *pre = P.make<hir::Block>(s);
    auto *all = P.make<hir::WhileStmt>(s);
    all->once = true;
    auto *top = P.make<hir::Block>(s);
    auto ref = [&](hir::Local *l) { return P.make<hir::LocalRef>(s, l); };
    hir::Local *acc = nullptr, *cnt = nullptr; // 结果、个数（avg）
    Type *elem = nullptr;
    auto start = [&](Type *t, hir::Expr *init) { // 结果的变量：类型在最里层查出值才知道，放在最前面
        acc = hidden_local("__agg", t, s, true);
        pre->stmts.insert(pre->stmts.begin(), P.make<hir::VarStmt>(s, acc, init));
    };
    auto zero = [&](Type *t) -> hir::Expr * {
        if (t->is_float()) return P.make<hir::FloatConst>(t, s, 0.0);
        return P.make<hir::IntConst>(t, s, APInt(cast<IntType>(t)->bits, 0));
    };
    QueryRun r{q, all, nullptr, {}, nullptr};
    r.tail = [&](hir::Block *body) {
        hir::Expr *v = q->into == Query::Into::count ? nullptr : query_select(q);
        if (v && v->type->kind == TK::error) return;
        if (v && !elem) elem = v->type;
        switch (q->into) {
        case Query::Into::count:
            if (q->select) check(q->select, nullptr); // 照样查（有没有写错）
            if (!acc) start(T.usize(), zero(T.usize()));
            body->stmts.push_back(P.make<hir::CompoundAssign>(s, hir::BinOp::add, ref(acc), P.make<hir::IntConst>(T.usize(), s, APInt(64, 1))));
            return;
        case Query::Into::sum:
            if (!v->type->is_numeric()) {
                D.error("S002", q->select->span, "'into sum' adds numbers, found " + type_name(v->type));
                return;
            }
            if (!acc) start(v->type, zero(v->type));
            body->stmts.push_back(P.make<hir::CompoundAssign>(s, hir::BinOp::add, ref(acc), coerce(v, acc->type)));
            return;
        case Query::Into::avg: {
            if (!v->type->is_numeric()) {
                D.error("S002", q->select->span, "'into avg' averages numbers, found " + type_name(v->type));
                return;
            }
            Type *f64 = T.float_t(64);
            if (!acc) {
                start(f64, zero(f64));
                cnt = hidden_local("__count", T.usize(), s, true);
                pre->stmts.insert(pre->stmts.begin(), P.make<hir::VarStmt>(s, cnt, zero(T.usize())));
            }
            hir::Expr *x = isa<IntType>(v->type) ? P.make<hir::Cast>(f64, s, hir::CastKind::int_to_float, v, false) : coerce(v, f64);
            body->stmts.push_back(P.make<hir::CompoundAssign>(s, hir::BinOp::add, ref(acc), x));
            body->stmts.push_back(P.make<hir::CompoundAssign>(s, hir::BinOp::add, ref(cnt), P.make<hir::IntConst>(T.usize(), s, APInt(64, 1))));
            return;
        }
        case Query::Into::any: case Query::Into::all: {
            bool any = q->into == Query::Into::any;
            hir::Expr *b = coerce(v, T.bool_t());
            if (b->type->kind == TK::error) return;
            if (!acc) start(T.bool_t(), P.make<hir::BoolConst>(T.bool_t(), s, !any));
            auto *hit = P.make<hir::Block>(s); // any 碰到 true、all 碰到 false：结果定了，跳出
            hit->stmts.push_back(P.make<hir::AssignStmt>(s, ref(acc), P.make<hir::BoolConst>(T.bool_t(), s, any)));
            hit->stmts.push_back(P.make<hir::BreakStmt>(s, all));
            hir::Expr *cond = any ? b : P.make<hir::Unary>(T.bool_t(), s, hir::UnOp::not_, b);
            body->stmts.push_back(P.make<hir::IfStmt>(s, cond, hit, nullptr));
            return;
        }
        default: { // min / max / first / last：?T
            auto *ot = T.optional(v->type);
            if (!acc) start(ot, P.make<hir::OptNone>(ot, s));
            hir::Expr *x = hoist(v, body, "__val");
            auto set = [&] { return P.make<hir::AssignStmt>(s, ref(acc), P.make<hir::OptWrap>(ot, s, x)); };
            if (q->into == Query::Into::last) {
                body->stmts.push_back(set());
                return;
            }
            if (q->into == Query::Into::first) {
                auto *b = P.make<hir::Block>(s);
                b->stmts.push_back(set());
                b->stmts.push_back(P.make<hir::BreakStmt>(s, all));
                body->stmts.push_back(b);
                return;
            }
            hir::Expr *cur = P.make<hir::OptValue>(v->type, s, ref(acc), false);
            hir::Expr *better = q->into == Query::Into::min ? value_lt(x, cur, s) : value_lt(cur, x, s);
            if (!better) {
                D.error("S012", q->select->span, type_name(v->type) + " has no 'operator<' ('into min' / 'into max' compare with <)");
                return;
            }
            hir::Expr *empty = P.make<hir::Unary>(T.bool_t(), s, hir::UnOp::not_, P.make<hir::OptHas>(T.bool_t(), s, ref(acc)));
            body->stmts.push_back(P.make<hir::IfStmt>(s, P.make<hir::Logical>(T.bool_t(), s, false, empty, better), set(), nullptr));
            return;
        }
        }
    };
    query_clauses(r, 0, q->clauses.size(), top);
    all->body = top;
    pre->stmts.push_back(all);
    if (!acc) return error_expr(s);
    if (q->into == Query::Into::avg) { // 没有元素时是 null
        auto *ot = T.optional(acc->type);
        hir::Expr *none = P.make<hir::Compare>(T.bool_t(), s, hir::CmpOp::eq, ref(cnt), zero(T.usize()));
        hir::Expr *mean = P.make<hir::Binary>(acc->type, s, hir::BinOp::div, ref(acc), P.make<hir::Cast>(acc->type, s, hir::CastKind::int_to_float, ref(cnt), false));
        return P.make<hir::StmtExpr>(ot, s, pre, P.make<hir::IfExpr>(ot, s, none, P.make<hir::OptNone>(ot, s), P.make<hir::OptWrap>(ot, s, mean)));
    }
    return P.make<hir::StmtExpr>(acc->type, s, pre, ref(acc));
}

// 查询当值：into list(a) / set(a) / group … into map(a)，或者聚合（查询当惰性的序列是第七批，跟生成器）
hir::Expr *Checker::query_value(const Query *q) {
    DepthGuard rt(runtime_depth_);
    if (q->into >= Query::Into::count) {
        if (q->group_key) {
            D.error("S002", q->into_span, "'group … by …' collects 'into map(a)'");
            return error_expr(q->span);
        }
        return query_aggregate(q);
    }
    if (q->into == Query::Into::none) return query_gen(q);
    if (q->group_key && q->into != Query::Into::map) {
        D.error("S002", q->into_span, "'group … by …' collects 'into map(a)'");
        return error_expr(q->span);
    }
    if (!q->group_key && q->into == Query::Into::map) {
        D.error("S002", q->into_span, "'into map(a)' collects groups: write 'group e by key into map(a)'");
        return error_expr(q->span);
    }
    Span s = q->span;
    Symbol *as = std_decl("std.core.mem", "Allocator"), *es = std_decl("std.core.mem", "Error");
    auto *ai = as && as->kind == Symbol::Kind::type ? dyn_cast_or_null<InterfaceType>(as->type) : nullptr;
    auto *err = es && es->kind == Symbol::Kind::type ? dyn_cast_or_null<ErrorSetType>(es->type) : nullptr;
    hir::Expr *a = q->alloc ? check(q->alloc, nullptr) : error_expr(s);
    if (a->type->kind == TK::error) return error_expr(s);
    if (!ai || !err || a->type != ai) {
        D.error("S002", q->alloc->span, "'into list(a)' takes a mem.Allocator, found " + type_name(a->type));
        return error_expr(s);
    }
    ErrorUnionType *step_t = T.error_union(err, T.void_t());
    auto *pre = P.make<hir::Block>(s);
    hir::Expr *av = hoist(a, pre, "__alloc");
    hir::Local *res = hidden_local("__step", step_t, s, true); // 每次 push 的结果：出错就跳出整个
    pre->stmts.push_back(P.make<hir::VarStmt>(s, res, P.make<hir::ErrWrapOk>(step_t, s, nullptr)));
    auto *all = P.make<hir::WhileStmt>(s);
    all->once = true;
    auto *top = P.make<hir::Block>(s);
    auto ref = [&](hir::Local *l) { return P.make<hir::LocalRef>(s, l); };
    auto step = [&](hir::Block *into, hir::Expr *call) { // 算 call；出错时错误记进 res、跳出整个查询（Set.put 是 E!bool，只看错）
        if (!call || call->type->kind == TK::error) return;
        auto *ceu = dyn_cast<ErrorUnionType>(call->type);
        if (!ceu) return;
        hir::Local *t = hidden_local("__r", ceu, s, false);
        into->stmts.push_back(P.make<hir::VarStmt>(s, t, call));
        auto *bad = P.make<hir::Block>(s);
        bad->stmts.push_back(P.make<hir::AssignStmt>(s, ref(res), P.make<hir::ErrWrapErr>(step_t, s, coerce(P.make<hir::ErrCode>(ceu->set, s, ref(t)), step_t->set))));
        bad->stmts.push_back(P.make<hir::BreakStmt>(s, all));
        into->stmts.push_back(P.make<hir::IfStmt>(s, P.make<hir::ErrIsErr>(T.bool_t(), s, ref(t)), bad, nullptr));
    };
    hir::Local *coll = nullptr; // 收进去的 List(T) / HashMap(K, List(V))：类型在最里层查出值才知道，变量放在最前面
    NamedType *coll_t = nullptr, *group_list = nullptr;
    auto make_coll = [&](NamedType *t) {
        coll_t = t;
        coll = hidden_local("__collect", t, s, true);
        pre->stmts.insert(pre->stmts.begin(), P.make<hir::VarStmt>(s, coll, init(t, {}, s)));
    };
    QueryRun r{q, all, nullptr, {}, nullptr};
    // 最后一步：push 进 List，或者按键放进组里
    auto final_tail = [&](hir::Block *body) {
        if (q->group_key) {
            hir::Expr *k = check(q->group_key, nullptr), *v = query_select(q);
            if (k->type->is_untyped()) {
                D.error("S006", q->group_key->span, "give the key a type: '" + source_text(q->group_key->span) + " as u32'");
                return;
            }
            if (k->type->kind == TK::error || v->type->kind == TK::error) return;
            if (!coll) {
                group_list = std_instance("std.core.collections.list", "List", {v->type}, s);
                NamedType *map = group_list ? std_instance("std.core.collections.hash_map", "HashMap", {k->type, group_list}, s) : nullptr;
                if (!map) return;
                make_coll(map);
            }
            hir::Expr *kk = hoist(k, body, "__key");
            hir::Expr *found = method_call(ref(coll), "get_ptr", {kk}, s);
            if (!found) return;
            hir::Local *slot = hidden_local("__group", found->type, s, true);
            body->stmts.push_back(P.make<hir::VarStmt>(s, slot, found));
            auto *fresh = P.make<hir::Block>(s); // 没有这一组：放一个空的 List
            step(fresh, method_call(ref(coll), "put", {av, kk, init(group_list, {}, s)}, s));
            if (hir::Expr *again = method_call(ref(coll), "get_ptr", {kk}, s)) fresh->stmts.push_back(P.make<hir::AssignStmt>(s, ref(slot), again));
            body->stmts.push_back(P.make<hir::IfStmt>(s, P.make<hir::Unary>(T.bool_t(), s, hir::UnOp::not_, P.make<hir::OptHas>(T.bool_t(), s, ref(slot))), fresh, nullptr));
            auto *ot = cast<OptionalType>(found->type);
            step(body, method_call(P.make<hir::OptValue>(ot->elem, s, ref(slot), false), "push", {av, v}, s));
            return;
        }
        hir::Expr *v = query_select(q);
        if (v->type->kind == TK::error) return;
        bool set = q->into == Query::Into::set; // into set(a)：Set(T)，重复的只留一个
        if (!coll) {
            NamedType *lt = set ? std_instance("std.core.collections.hash_map", "Set", {v->type}, s) : std_instance("std.core.collections.list", "List", {v->type}, s);
            if (!lt) return;
            make_coll(lt);
        }
        step(body, method_call(ref(coll), set ? "put" : "push", {av, v}, s));
    };
    size_t order_at = q->clauses.size();
    for (size_t i = 0; i < q->clauses.size(); i++)
        if (q->clauses[i].kind == QueryClause::Kind::orderby) {
            if (order_at != q->clauses.size()) D.error("S002", q->clauses[i].span, "one 'orderby' per query (list all the keys in it)");
            else order_at = i;
        }
    hir::Local *recs = nullptr; // orderby 的临时记录
    if (order_at == q->clauses.size()) {
        r.tail = final_tail;
        query_clauses(r, 0, q->clauses.size(), top);
    } else {
        // orderby：前面的子句展开时把范围变量收成记录（push 进临时的 List），排好以后一个个记录接着查后面的
        const QueryClause &oc = q->clauses[order_at];
        NamedType *recs_t = nullptr;
        StructType *rec_t = nullptr;
        std::vector<std::string> names;
        std::vector<Span> spans;
        r.tail = [&](hir::Block *body) {
            std::vector<Type *> types;
            std::vector<hir::Expr *> vals;
            names.clear();
            spans.clear();
            for (hir::Local *l : r.vars) { // 收进记录就是用到了（只在 orderby 的键里用的也不报 S103）
                l->used = true;
                names.push_back(l->name), spans.push_back(l->span), types.push_back(l->type), vals.push_back(ref(l));
            }
            rec_t = T.anon_struct(names, types);
            recs_t = std_instance("std.core.collections.list", "List", {rec_t}, s);
            if (!recs_t) return;
            recs = hidden_local("__records", recs_t, s, true);
            pre->stmts.push_back(P.make<hir::VarStmt>(s, recs, init(recs_t, {}, s))); // 在整个查询前面（出错跳出也放得掉）
            step(body, method_call(ref(recs), "push", {av, P.make<hir::StructInit>(rec_t, s, std::move(vals))}, s));
        };
        query_clauses(r, 0, order_at, top);
        if (recs) {
            hir::Function *less = order_fn(oc, rec_t, names, spans);
            Symbol *ss = std_decl("std.core.collections.sort", "sort_by");
            Checker *home = std_mod("std.core.collections.sort");
            if (less && ss && home && ss->kind == Symbol::Kind::fn) {
                auto *items_t = cast<StructType>(recs_t);
                int ii = items_t->field_index("items");
                hir::Expr *items = P.make<hir::FieldRef>(items_t->fields[(size_t)ii].type, s, ref(recs), (unsigned)ii);
                hir::Expr *fp = P.make<hir::FnRef>(T.pointer(less->type, false), s, less);
                P.c_fn_plans.try_emplace(less->type, nullptr);
                std::vector<hir::Expr *> args{av, items, fp};
                std::vector<Binding> fixed(cast<FnDecl>(ss->decl)->params.size());
                if (hir::Function *inst = home->fn_instance(cast<FnDecl>(ss->decl), nullptr, fixed, args, s)) {
                    std::vector<hir::Expr *> call_args;
                    for (size_t k = 0; k < args.size() && k < inst->type->params.size(); k++) call_args.push_back(coerce(args[k], inst->type->params[k]));
                    step(top, P.make<hir::Call>(inst->type->ret, s, use(inst), std::move(call_args)));
                }
            } else if (!ss) {
                D.error("S004", oc.span, "'orderby' needs std.core.sort (import std.core.sort)");
            }
            // 一个个记录：范围变量重新绑成记录的字段，接着查后面的子句
            auto *loop = P.make<hir::WhileStmt>(s);
            auto *body = P.make<hir::Block>(s);
            auto *items_t = cast<StructType>(recs_t);
            int ii = items_t->field_index("items");
            hir::Expr *items = hoist(P.make<hir::FieldRef>(items_t->fields[(size_t)ii].type, s, ref(recs), (unsigned)ii), top, "__sorted");
            hir::Local *i = hidden_local("__i", T.usize(), s, true), *n = hidden_local("__n", T.usize(), s, false);
            top->stmts.push_back(P.make<hir::VarStmt>(s, n, P.make<hir::Len>(T.usize(), s, items)));
            top->stmts.push_back(P.make<hir::VarStmt>(s, i, P.make<hir::IntConst>(T.usize(), s, APInt(64, 0))));
            loop->cond = P.make<hir::Compare>(T.bool_t(), s, hir::CmpOp::lt, ref(i), ref(n));
            loop->cont = P.make<hir::CompoundAssign>(s, hir::BinOp::add_wrap, ref(i), P.make<hir::IntConst>(T.usize(), s, APInt(64, 1)));
            hir::Expr *rec = P.make<hir::IndexRef>(rec_t, s, items, ref(i), false);
            scopes_.emplace_back();
            r.vars.clear();
            for (size_t k = 0; k < names.size(); k++) {
                hir::Local *l = declare_local(names[k], spans[k], rec_t->fields[k].type, false);
                l->used = true; // 编译器重新绑的（用户写的那个已经查过）
                body->stmts.push_back(P.make<hir::VarStmt>(s, l, P.make<hir::FieldRef>(rec_t->fields[k].type, s, rec, (unsigned)k)));
                r.vars.push_back(l);
            }
            r.inner = loop;
            r.tail = final_tail;
            query_clauses(r, order_at + 1, q->clauses.size(), body);
            scopes_.pop_back();
            loop->body = body;
            top->stmts.push_back(loop);
        }
    }
    all->body = top;
    pre->stmts.push_back(all);
    if (recs) // 排序的临时记录：不管成不成都放掉（放在整个查询后面）
        if (hir::Expr *free = method_call(ref(recs), "deinit", {av}, s)) pre->stmts.push_back(P.make<hir::ExprStmt>(s, free));
    if (!coll) return error_expr(s); // 查出值的地方报过错了
    ErrorUnionType *out_t = T.error_union(err, coll_t);
    hir::Local *out = hidden_local("__query", out_t, s, true);
    pre->stmts.push_back(P.make<hir::VarStmt>(s, out, nullptr));
    // 出错：放掉收了的（组里的每个 List 和表），交出错误
    auto *fail = P.make<hir::Block>(s);
    if (q->group_key) {
        if (hir::Expr *it_v = method_call(ref(coll), "iter", {}, s)) {
            hir::Local *it = hidden_local("__it", it_v->type, s, true);
            fail->stmts.push_back(P.make<hir::VarStmt>(s, it, it_v));
            auto *loop = P.make<hir::WhileStmt>(s);
            auto *body = P.make<hir::Block>(s);
            if (hir::Expr *nx = method_call(ref(it), "next", {}, s)) {
                auto *ot = cast<OptionalType>(nx->type);
                hir::Local *e = hidden_local("__entry", ot, s, false);
                body->stmts.push_back(P.make<hir::VarStmt>(s, e, nx));
                body->stmts.push_back(P.make<hir::IfStmt>(s, P.make<hir::Unary>(T.bool_t(), s, hir::UnOp::not_, P.make<hir::OptHas>(T.bool_t(), s, ref(e))), P.make<hir::BreakStmt>(s, loop), nullptr));
                hir::Expr *ent = P.make<hir::OptValue>(ot->elem, s, ref(e), false);
                auto *et = dyn_cast<StructType>(cast<PointerType>(ot->elem)->elem);
                int vi = et ? et->field_index("value") : -1;
                if (vi >= 0) {
                    hir::Expr *val = P.make<hir::FieldRef>(et->fields[(size_t)vi].type, s, P.make<hir::Deref>(et, s, ent), (unsigned)vi);
                    if (hir::Expr *d = method_call(val, "deinit", {av}, s)) body->stmts.push_back(P.make<hir::ExprStmt>(s, d));
                }
            }
            loop->body = body;
            fail->stmts.push_back(loop);
        }
    }
    if (hir::Expr *d = method_call(ref(coll), "deinit", {av}, s)) fail->stmts.push_back(P.make<hir::ExprStmt>(s, d));
    fail->stmts.push_back(P.make<hir::AssignStmt>(s, ref(out), P.make<hir::ErrWrapErr>(out_t, s, P.make<hir::ErrCode>(err, s, ref(res)))));
    auto *ok = P.make<hir::Block>(s);
    ok->stmts.push_back(P.make<hir::AssignStmt>(s, ref(out), P.make<hir::ErrWrapOk>(out_t, s, ref(coll))));
    pre->stmts.push_back(P.make<hir::IfStmt>(s, P.make<hir::ErrIsErr>(T.bool_t(), s, ref(res)), fail, ok));
    return P.make<hir::StmtExpr>(out_t, s, pre, ref(out));
}

// orderby 的比较函数（编译器造的 外层.order序号）：less(x: *const 记录, y: *const 记录) bool；键按写的先后，
// x 的键 < y 的键就是 true、反过来就是 false、一样看下一个（descending 的反过来）；键里的范围变量是记录的字段
hir::Function *Checker::order_fn(const QueryClause &oc, StructType *rec_t, const std::vector<std::string> &names, const std::vector<Span> &spans) {
    Span s = oc.span;
    auto *fn = P.make<hir::Function>();
    unsigned id = ++lambda_count_;
    fn->symbol = cur_fn_->symbol + ".order" + std::to_string(id);
    fn->display = cur_fn_->display + ".order" + std::to_string(id);
    fn->module = unit_;
    fn->span = s;
    Type *rp = T.pointer(rec_t, true);
    for (int k = 0; k < 2; k++) {
        auto *l = P.make<hir::Local>();
        l->name = k ? "__y" : "__x";
        l->type = rp;
        l->span = s;
        l->is_param = true;
        l->used = true;
        l->param_index = (unsigned)k;
        fn->params.push_back(l);
    }
    fn->type = T.function({rp, rp}, T.bool_t());
    BodyState saved = save_body();
    auto frames = std::move(frames_);
    frames_.clear();
    cur_fn_ = fn;
    scopes_.emplace_back();
    auto *body = P.make<hir::Block>(s);
    Symbol *ms = std_decl("std.core.mem", "less");
    bool ok = true;
    for (const OrderKey &key : oc.keys) {
        hir::Expr *side[2] = {};
        for (int k = 0; k < 2; k++) { // 一边的键：范围变量绑成这条记录的字段
            scopes_.emplace_back();
            hir::Expr *rec = P.make<hir::Deref>(rec_t, s, P.make<hir::LocalRef>(s, fn->params[(size_t)k]));
            for (size_t f = 0; f < names.size(); f++) {
                hir::Local *l = declare_local(names[f], spans[f], rec_t->fields[f].type, false);
                l->used = true;
                body->stmts.push_back(P.make<hir::VarStmt>(s, l, P.make<hir::FieldRef>(rec_t->fields[f].type, s, rec, (unsigned)f)));
            }
            size_t before = D.count();
            hir::Expr *v = check(key.expr, nullptr);
            if (D.count() > before) ok = false; // 只报一次（两边是同一个写法）
            if (k == 1 && !ok) D.truncate(before);
            scopes_.pop_back();
            hir::Local *h = hidden_local(k ? "__ky" : "__kx", v->type, s, false);
            body->stmts.push_back(P.make<hir::VarStmt>(s, h, v));
            side[k] = P.make<hir::LocalRef>(s, h);
        }
        if (!ok || side[0]->type->kind == TK::error) break;
        auto lt = [&](hir::Expr *a, hir::Expr *b) -> hir::Expr * {
            if (is_string(a->type) && ms && ms->kind == Symbol::Kind::fn && ms->fn) return P.make<hir::Call>(T.bool_t(), s, use(ms->fn), std::vector<hir::Expr *>{a, b}); // 字符串按字节
            return value_lt(a, b, s);
        };
        hir::Expr *before_lt = lt(side[0], side[1]), *after_lt = lt(side[1], side[0]);
        if (!before_lt || !after_lt) {
            D.error("S012", key.expr->span, type_name(side[0]->type) + " has no 'operator<' (orderby compares keys with <: numbers, enums, bool, strings, or a type with 'operator<')");
            ok = false;
            break;
        }
        if (key.desc) std::swap(before_lt, after_lt);
        body->stmts.push_back(P.make<hir::IfStmt>(s, before_lt, P.make<hir::ReturnStmt>(s, P.make<hir::BoolConst>(T.bool_t(), s, true)), nullptr));
        body->stmts.push_back(P.make<hir::IfStmt>(s, after_lt, P.make<hir::ReturnStmt>(s, P.make<hir::BoolConst>(T.bool_t(), s, false)), nullptr));
    }
    body->stmts.push_back(P.make<hir::ReturnStmt>(s, P.make<hir::BoolConst>(T.bool_t(), s, false)));
    fn->body = body;
    frames_ = std::move(frames);
    restore_body(saved);
    P.functions.push_back(fn);
    return ok ? fn : nullptr;
}

} // namespace bs::sema

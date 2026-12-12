// 控制流：while / for、switch（syntax.md 第 7、11 节）、break / continue 的去处、走不走得到
#include "sema/check/checker.h"

namespace bs::sema {

LoopEntry *Checker::find_loop(StringRef label, Span span, bool is_break) {
    if (defer_depth_) {
        D.error("S013", span, std::string("'") + (is_break ? "break" : "continue") + "' can't leave a defer block");
        return nullptr;
    }
    for (auto it = loops_.rbegin(); it != loops_.rend(); ++it) {
        if (label.empty() && it->is_block) continue; // 不带标签的 break / continue 只认循环
        if (!label.empty() && it->label != label) continue;
        if (!is_break && it->is_block && !it->dispatch) {
            D.error("S013", span, "'continue' needs a loop; '" + label + "' is a block");
            return nullptr;
        }
        return &*it;
    }
    if (label.empty()) D.error("S013", span, std::string("'") + (is_break ? "break" : "continue") + "' outside a loop");
    else D.error("S013", span, "unknown label '" + label + "'");
    return nullptr;
}

// 循环的属性（syntax.md 第 4.1 节，同 clang 的 #pragma clang loop）：@unroll（整个展开）/ @unroll(n)（展开 n 次，1 是不展开）、
// @vectorize / @vectorize(false) / @vectorize(n)（向量宽度）/ @vectorize(.independent)（各轮互不依赖，同 OpenMP 的 simd）。
// 只是建议：LLVM 做不到时照旧（开了优化备注会说）。@float_mode(.fast / .strict) 写在循环上只管这个循环里的浮点运算
void Checker::loop_attrs(hir::WhileStmt *w, llvm::ArrayRef<Attr> attrs) {
    for (const Attr &a : attrs) {
        if (a.name == "float_mode") {
            auto *el = a.args.size() == 1 ? dyn_cast<EnumLit>(a.args[0]) : nullptr;
            if (el && (el->name == "fast" || el->name == "strict")) w->float_mode = el->name == "fast" ? 1 : 2;
            else D.error("S025", a.span, "'@float_mode' takes .fast or .strict");
            continue;
        }
        if (a.name == "unroll" || a.name == "vectorize") {
            bool unroll = a.name == "unroll";
            if (a.args.empty()) {
                (unroll ? w->unroll : w->vectorize) = unroll ? -1 : 1;
                continue;
            }
            if (auto *el = dyn_cast<EnumLit>(a.args[0]); el && !unroll && a.args.size() == 1) {
                if (el->name == "independent") {
                    w->vectorize = 1;
                    w->independent = true;
                } else if (el->name == "require") { // 一定要向量化：release 档没做成是错误 S032（带上 LLVM 说的原因）
                    w->vectorize = 1;
                    if (llvm::none_of(P.vectorize_required, [&](Span x) { return x.file == w->span.file && x.begin == w->span.begin; }))
                        P.vectorize_required.push_back(w->span);
                } else {
                    D.error("S025", a.span, "'@vectorize' takes nothing, true / false, a vector width, .independent or .require");
                }
                continue;
            }
            if (auto *bl = dyn_cast<BoolLit>(a.args[0]); bl && !unroll) {
                w->vectorize = bl->value ? 1 : 0;
                continue;
            }
            auto v = const_int(ct_known(check(a.args[0], T.int_t(32, false))));
            if (a.args.size() != 1 || !v || v->isZero() || v->getZExtValue() > 1024) {
                D.error("S025", a.span, unroll ? "'@unroll' takes nothing (unroll fully) or a count (1 means don't unroll)"
                                               : "'@vectorize' takes nothing, true / false, a vector width, .independent or .require");
                continue;
            }
            if (unroll) {
                w->unroll = (int)v->getZExtValue();
            } else {
                w->vectorize = 1;
                w->vector_width = (unsigned)v->getZExtValue();
            }
        } else {
            other_attr(a, "a loop");
        }
    }
}

hir::Stmt *Checker::while_loop(const While *w) {
    DepthGuard rt(runtime_depth_);
    auto *s = P.make<hir::WhileStmt>(w->span);
    loop_attrs(s, w->attrs);
    if (w->capture) {
        // while (opt) |v| body：每一轮先算一次 opt，没有值就停
        loops_.push_back({w->label, s, false});
        auto *body = P.make<hir::Block>(w->body->span);
        hir::Expr *payload = nullptr;
        if (hir::Expr *has = capture_subject(check(w->cond, nullptr), w->cond, *w->capture, body, payload))
            body->stmts.push_back(P.make<hir::IfStmt>(w->span, P.make<hir::Unary>(T.bool_t(), w->span, hir::UnOp::not_, has), P.make<hir::BreakStmt>(w->span, s), nullptr));
        body->stmts.push_back(capture_body(w->body, *w->capture, payload, w->cont, &s->cont));
        s->body = body;
        loops_.pop_back();
        return s;
    }
    s->cond = expr(w->cond, T.bool_t());
    if (auto *b = dyn_cast<hir::BoolConst>(s->cond); b && b->value) s->cond = nullptr; // while (true)：一直转
    loops_.push_back({w->label, s, false});
    if (w->cont) {
        scopes_.emplace_back();
        s->cont = stmt(w->cont);
        scopes_.pop_back();
    }
    s->body = branch(w->body);
    loops_.pop_back();
    return s;
}

// for (xs, 0..) |x, i| body 拆成：
//   { const __n = xs.len; var __i: usize = 0; while (__i < __n) : (__i +%= 1) { const x = xs[__i]; const i = 0 + __i; body } }
// 只有一个区间时下标就是区间的类型：for (lo..hi) |k| → { var __k = lo; const __hi = hi; while (__k < __hi) : (__k +%= 1) { const k = __k; body } }
hir::Stmt *Checker::for_loop(const For *f) {
    DepthGuard rt(runtime_depth_);
    auto *outer = P.make<hir::Block>(f->span);
    if (f->is_await) return await_for(f, outer); // for await (s) |x|：异步序列
    scopes_.emplace_back();
    if (f->captures.size() != f->operands.size() && !f->captures.empty())
        D.error("S010", f->span, "for has " + std::to_string(f->operands.size()) + " sequences but " + std::to_string(f->captures.size()) + " captures");
    struct Source {
        hir::Expr *seq = nullptr; // 切片 / 数组 / 指向数组的指针（已经存进隐藏变量的）
        hir::Expr *lo = nullptr;  // 区间的起点
        hir::Expr *hi = nullptr;  // 区间的终点（不封顶的为空）
        bool inclusive = false;
    };
    std::vector<Source> srcs;
    bool broken = false; // 有一个操作数是错的
    size_t open_ranges = 0;
    for (Node *op : f->operands)
        if (auto *r = dyn_cast<Range>(op); r && !r->hi && ++open_ranges == 2)
            D.error("S005", r->span, "a 'for' over several sequences counts with one '0..': the only range is one '0..'");
    for (Node *op : f->operands) {
        Source s;
        if (auto *r = dyn_cast<Range>(op)) {
            s.lo = check(r->lo, nullptr);
            s.hi = r->hi ? check(r->hi, nullptr) : nullptr;
            s.inclusive = r->inclusive;
            if (s.hi) {
                if (!unify(s.lo, s.hi, r->span)) s.lo = s.hi = P.make<hir::Undef>(T.error(), r->span);
            }
            Type *t = s.lo->type;
            if (t->kind == TK::untyped_int) {
                s.lo = coerce(s.lo, T.usize());
                if (s.hi) s.hi = coerce(s.hi, T.usize());
            } else if (!t->is_int() && t->kind != TK::error) {
                D.error("S002", r->span, "a range needs integers, found " + type_name(t));
            }
        } else if (auto *u = dyn_cast<Unsupported>(op)) {
            unsupported(u->span, u->what);
            scopes_.pop_back();
            return nullptr;
        } else {
            hir::Expr *e = check(op, nullptr);
            Type *t = e->type;
            if (f->operands.size() == 1) { // 迭代器、有 iter() 的容器、生成器
                Type *base = t;
                if (auto *p = dyn_cast<PointerType>(base); p && !p->many) base = p->elem;
                if (auto *nt = dyn_cast<NamedType>(base); nt && (nt->methods.count("next") || nt->methods.count("iter"))) {
                    hir::Stmt *st = iter_for(f, e, outer);
                    scopes_.pop_back();
                    return st;
                }
            }
            if (auto *p = dyn_cast<PointerType>(t); p && !p->many && isa<ArrayType>(p->elem)) {
                e = P.make<hir::Deref>(p->elem, e->span, e);
                t = p->elem;
            }
            if (!isa<SliceType>(t) && !isa<ArrayType>(t)) {
                if (t->kind != TK::error) D.error("S002", op->span, "for needs a slice, an array or a range, found " + type_name(t));
                broken = true; // 报过了（或者前面报过）：后面不再报连带的“没有长度”
                e = nullptr;
            } else if (!is_place(e)) {
                // 值（函数的结果）先存进隐藏变量，只算一次
                hir::Local *tmp = hidden_local("__seq", t, op->span, false);
                outer->stmts.push_back(P.make<hir::VarStmt>(op->span, tmp, e));
                e = P.make<hir::LocalRef>(op->span, tmp);
            }
            s.seq = e;
        }
        srcs.push_back(s);
    }
    auto *loop = P.make<hir::WhileStmt>(f->span);
    loop_attrs(loop, f->attrs);
    // 只有一个区间：下标就是区间的类型
    bool single_range = srcs.size() == 1 && !srcs[0].seq && srcs[0].hi;
    hir::Local *counter = nullptr;
    Type *ct = T.usize();
    if (single_range) {
        Source &s = srcs[0];
        // 区间写错了（两头的类型对不上、不是整数）已经报过：计数器照 usize 建，后面不会生成
        ct = isa<IntType>(s.lo->type) ? s.lo->type : T.usize();
        counter = hidden_local("__i", ct, f->span, true);
        outer->stmts.push_back(P.make<hir::VarStmt>(f->span, counter, s.lo));
        hir::Local *hi = hidden_local("__hi", ct, f->span, false);
        outer->stmts.push_back(P.make<hir::VarStmt>(f->span, hi, s.hi));
        auto ref = [&](hir::Local *l) { return P.make<hir::LocalRef>(f->span, l); };
        if (s.inclusive) {
            // lo..=hi：先看 lo <= hi，体走完再看是不是到了 hi（不会因为 hi 是最大值而回绕成死循环）
            auto *guard = P.make<hir::Block>(f->span);
            auto *at_end = P.make<hir::IfStmt>(f->span, P.make<hir::Compare>(T.bool_t(), f->span, hir::CmpOp::eq, ref(counter), ref(hi)),
                                               P.make<hir::BreakStmt>(f->span, loop), nullptr);
            auto *cont = P.make<hir::Block>(f->span);
            cont->stmts.push_back(at_end);
            cont->stmts.push_back(P.make<hir::CompoundAssign>(f->span, hir::BinOp::add_wrap, ref(counter), P.make<hir::IntConst>(ct, f->span, APInt(cast<IntType>(ct)->bits, 1))));
            loop->cont = cont;
            outer->stmts.push_back(P.make<hir::IfStmt>(f->span, P.make<hir::Compare>(T.bool_t(), f->span, hir::CmpOp::le, ref(counter), ref(hi)), guard, nullptr));
            guard->stmts.push_back(loop);
        } else {
            loop->cond = P.make<hir::Compare>(T.bool_t(), f->span, hir::CmpOp::lt, ref(counter), ref(hi));
            loop->cont = P.make<hir::CompoundAssign>(f->span, hir::BinOp::add_wrap, ref(counter), P.make<hir::IntConst>(ct, f->span, APInt(cast<IntType>(ct)->bits, 1)));
            outer->stmts.push_back(loop);
        }
    } else {
        // 长度：每个有长度的（切片、数组、封顶的区间），第一个当循环的长度，别的在循环前查和它一样长
        std::vector<hir::Expr *> lens;
        for (Source &s : srcs) {
            if (s.seq) {
                lens.push_back(P.make<hir::Len>(T.usize(), s.seq->span, s.seq));
            } else if (s.hi) {
                if (s.lo->type != T.usize() && s.lo->type->kind != TK::error) {
                    D.error("S002", s.lo->span, "a range beside other sequences counts in usize, found " + type_name(s.lo->type));
                    continue;
                }
                lens.push_back(P.make<hir::Binary>(T.usize(), s.hi->span, hir::BinOp::sub, s.hi, s.lo));
            }
        }
        hir::Expr *len = lens.empty() ? nullptr : lens[0];
        if (!len) {
            if (!broken) D.error("S002", f->span, "an unbounded range (lo..) needs a slice or array beside it for the length");
            scopes_.pop_back();
            return nullptr;
        }
        for (Source &s : srcs)
            if (!s.seq && s.lo) s.lo = coerce(s.lo, T.usize());
        counter = hidden_local("__i", T.usize(), f->span, true);
        hir::Local *n = hidden_local("__n", T.usize(), f->span, false);
        outer->stmts.push_back(P.make<hir::VarStmt>(f->span, n, len));
        for (size_t k = 1; k < lens.size(); k++)
            outer->stmts.push_back(P.make<hir::SameLenStmt>(f->span, P.make<hir::LocalRef>(f->span, n), lens[k]));
        outer->stmts.push_back(P.make<hir::VarStmt>(f->span, counter, P.make<hir::IntConst>(T.usize(), f->span, APInt(64, 0))));
        loop->cond = P.make<hir::Compare>(T.bool_t(), f->span, hir::CmpOp::lt, P.make<hir::LocalRef>(f->span, counter), P.make<hir::LocalRef>(f->span, n));
        loop->cont = P.make<hir::CompoundAssign>(f->span, hir::BinOp::add_wrap, P.make<hir::LocalRef>(f->span, counter), P.make<hir::IntConst>(T.usize(), f->span, APInt(64, 1)));
        outer->stmts.push_back(loop);
    }
    // 体：先绑上捕获
    auto *body = P.make<hir::Block>(f->body->span);
    scopes_.emplace_back();
    for (size_t k = 0; k < f->captures.size() && k < srcs.size(); k++) {
        const Capture &c = f->captures[k];
        Source &s = srcs[k];
        hir::Expr *v = nullptr;
        hir::Expr *idx = P.make<hir::LocalRef>(c.span, counter);
        if (s.seq) {
            Type *elem = isa<SliceType>(s.seq->type) ? cast<SliceType>(s.seq->type)->elem : cast<ArrayType>(s.seq->type)->elem;
            v = P.make<hir::IndexRef>(elem, c.span, s.seq, idx, false);
            if (c.by_ref && !c.destructure) v = addr_of(v, c.span);
        } else {
            if (c.by_ref) D.error("S016", c.span, "a range element has no address");
            v = single_range ? idx : P.make<hir::Binary>(T.usize(), c.span, hir::BinOp::add_wrap, s.lo, idx);
        }
        bind_capture(c, v, body); // |x|、|*x|、|.{ .a, .b }|
    }
    loops_.push_back({f->label, loop, false});
    hir::Stmt *inner = branch(f->body);
    loops_.pop_back();
    body->stmts.push_back(inner);
    scopes_.pop_back();
    loop->body = body;
    scopes_.pop_back();
    return outer;
}

// for (it) |x| body：迭代器（有 next(self: *Self) ?T 的）、有 iter() 给出迭代器的容器、生成器 co.Gen(T)，拆成
//   { var __it = it; while (true) { const __next = __it.next(); if (__next == null) break; const x = __next.?; body } }
// 临时的迭代器（count(10)、xs.iter()）归这个循环：有 deinit 的在循环结束时调（生成器的帧放掉）；
// 变量里的经它的地址走，不动它的主人。只有一个操作数；捕获按值（迭代器给的是值）
hir::Stmt *Checker::iter_for(const For *f, hir::Expr *src, hir::Block *outer) {
    Span s = f->span;
    Type *base = src->type;
    if (auto *p = dyn_cast<PointerType>(base); p && !p->many) base = p->elem;
    auto *nt = cast<NamedType>(base);
    hir::Expr *recv = nullptr; // 调 next 的接收者
    if (!nt->methods.count("next")) {
        if (!is_place(src) && !isa<PointerType>(src->type)) src = hoist(src, outer, "__src");
        src = method_call(src, "iter", {}, s);
        if (!src) return outer;
    }
    if (isa<PointerType>(src->type) || (is_place(src) && is_mutable(src))) {
        recv = isa<PointerType>(src->type) ? src : addr_of(src, s); // 变量里的：经地址
    } else {
        hir::Local *it = hidden_local("__it", src->type, s, true);
        outer->stmts.push_back(P.make<hir::VarStmt>(s, it, src));
        recv = P.make<hir::LocalRef>(s, it);
        if (auto *it_t = dyn_cast<NamedType>(src->type); it_t && it_t->methods.count("deinit")) // 归这个循环：结束时放掉
            if (hir::Expr *d = method_call(P.make<hir::LocalRef>(s, it), "deinit", {}, s)) outer->stmts.push_back(P.make<hir::DeferStmt>(s, P.make<hir::ExprStmt>(s, d)));
    }
    hir::Expr *nx = method_call(recv, "next", {}, s);
    if (!nx) return outer;
    auto *ot = dyn_cast<OptionalType>(nx->type);
    if (!ot) {
        D.error("S002", s, "'next' gives " + type_name(nx->type) + "; a for loop needs an iterator whose next() gives ?T");
        return outer;
    }
    auto *loop = P.make<hir::WhileStmt>(s);
    loop_attrs(loop, f->attrs);
    auto *body = P.make<hir::Block>(f->body->span);
    hir::Local *n = hidden_local("__next", ot, s, false);
    body->stmts.push_back(P.make<hir::VarStmt>(s, n, nx));
    hir::Expr *has = P.make<hir::OptHas>(T.bool_t(), s, P.make<hir::LocalRef>(s, n));
    body->stmts.push_back(P.make<hir::IfStmt>(s, P.make<hir::Unary>(T.bool_t(), s, hir::UnOp::not_, has), P.make<hir::BreakStmt>(s, loop), nullptr));
    scopes_.emplace_back();
    if (f->captures.size() > 1) D.error("S010", f->span, "a for over an iterator has one capture: '|x|'");
    if (!f->captures.empty()) {
        const Capture &c = f->captures[0];
        if (c.by_ref) D.error("S016", c.span, "an iterator gives values; '|*x|' needs a slice or an array");
        bind_capture(c, P.make<hir::OptValue>(ot->elem, c.span, P.make<hir::LocalRef>(s, n), false), body);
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

// 走不到后面的分支体（switch 当值时它不给值）
bool Checker::ends_flow(const Node *n) { return isa<Return>(n) || isa<Break>(n) || isa<Continue>(n) || isa<UnreachableLit>(n); }

// switch 当值：结果放进隐藏的局部变量（有期望的类型就是它，没有就按第一个给值的分支）
hir::Expr *Checker::switch_value(const Switch *sw, Type *expected) {
    DepthGuard rt(runtime_depth_);
    bool infer = !expected || expected->kind == TK::error;
    hir::Local *res = hidden_local("__switch", infer ? T.error() : expected, sw->span, true);
    auto *b = P.make<hir::Block>(sw->span);
    b->stmts.push_back(P.make<hir::VarStmt>(sw->span, res, nullptr));
    if (hir::Stmt *s = switch_lower(sw, res, infer)) b->stmts.push_back(s);
    return P.make<hir::StmtExpr>(res->type, sw->span, b, P.make<hir::LocalRef>(sw->span, res));
}

// 分支里的值：编译期常量，落到被 switch 的类型上（位宽和它一样）
std::optional<APInt> Checker::switch_const(const Node *n, Type *st, unsigned bits) {
    hir::Expr *e = expr(n, st);
    if (e->type->kind == TK::error) return std::nullopt;
    if (auto *b = dyn_cast<hir::BoolConst>(e)) return APInt(1, b->value);
    std::optional<APInt> c = const_int(e);
    if (!c) {
        D.error("S019", n->span, "a switch prong needs a compile-time constant");
        return std::nullopt;
    }
    return c->getBitWidth() == bits ? *c : c->sextOrTrunc(bits);
}

// 处理过的闭区间是不是盖住了这个类型的全部值
bool Checker::covers_all(std::vector<std::pair<APInt, APInt>> v, unsigned bits, bool sg) {
    auto lt = [&](const APInt &x, const APInt &y) { return sg ? x.slt(y) : x.ult(y); };
    std::sort(v.begin(), v.end(), [&](const auto &x, const auto &y) { return lt(x.first, y.first); });
    APInt need = sg ? APInt::getSignedMinValue(bits) : APInt(bits, 0);
    APInt top = sg ? APInt::getSignedMaxValue(bits) : APInt::getMaxValue(bits);
    for (auto &[a, b] : v) {
        if (lt(need, a)) return false; // 中间有空
        if (!lt(b, need)) {
            if (b == top) return true;
            need = b + 1;
        }
    }
    return false;
}

// 一个分支的捕获拿到的东西：变体的载荷（几个变体的要是同一个类型）；不对时报错、给出过错的值
hir::Expr *Checker::capture_payload(const Capture &c, UnionType *ut, bool usable, const std::vector<unsigned> &variants, hir::Expr *subj) {
    if (!ut) {
        if (usable) D.error("S002", c.span, "only a union's variant carries a value to capture");
        return error_expr(c.span);
    }
    if (variants.empty()) {
        D.error("S002", c.span, "the 'else' prong has no variant to capture");
        return error_expr(c.span);
    }
    Type *pt = ut->variants[variants[0]].payload;
    for (unsigned i : variants)
        if (ut->variants[i].payload != pt) {
            D.error("S002", c.span, "the variants of this prong carry different types; give each its own prong");
            return error_expr(c.span);
        }
    if (pt->kind == TK::void_) {
        D.error("S002", c.span, "'." + ut->variants[variants[0]].name + "' carries no value");
        return error_expr(c.span);
    }
    hir::Expr *v = P.make<hir::PayloadRef>(pt, c.span, subj, variants[0], false);
    return c.by_ref ? addr_of(v, c.span) : v;
}

// switch 当语句（result 为空），或者当值（每个给值的分支把值赋给 result；infer 时 result 的类型由第一个给值的分支定）
hir::Stmt *Checker::switch_lower(const Switch *sw, hir::Local *result, bool infer) {
    DepthGuard rt(runtime_depth_);
    auto *outer = P.make<hir::Block>(sw->span);
    scopes_.emplace_back();
    hir::Expr *subj = check(sw->operand, nullptr);
    if (subj->type->kind == TK::untyped_int) subj = coerce(subj, T.int_t(64, true));
    Type *st = subj->type;
    auto *ut = dyn_cast<UnionType>(st);
    auto *et = dyn_cast<EnumType>(st);
    auto *es = dyn_cast<ErrorSetType>(st);
    IntType *it = int_repr(st);
    bool is_bool = st->kind == TK::bool_;
    bool is_str = is_string(st);
    auto *tt = dyn_cast<StructType>(st); // switch (.{ a, b })：元组上逐个元素匹配
    if (tt && !tt->is_tuple()) tt = nullptr;
    bool usable = ut || it || is_bool || es || is_str || tt;
    if (flags_enum(st)) { // 值是成员的组合，不是一个成员
        D.error("S002", sw->operand->span, "can't switch on flags (" + type_name(st) + " is a set of members); test them with '." + cast<EnumType>(st)->members[0].name + "'");
        usable = false;
        st = T.error();
    } else if (!usable && st->kind != TK::error)
        D.error("S002", sw->operand->span, "can't switch on " + type_name(st) + " (switch takes integers, enums, unions, errors, strings, bool and tuples of them)");
    // |*x| 拿载荷的指针：被 switch 的是能改的位置时是 *T（改的就是它），不然是 *const T（只看不拷，用户 2026-12-11 定；addr_of 按位置定）
    bool guarded_any = false;
    for (const Prong &pr : sw->prongs) guarded_any = guarded_any || pr.guard;
    // 带标签的 switch（sw: switch (x) { … continue :sw y; … }，syntax.md 第 7 节，用户 2026-12-11 同意，同 Zig 0.14）：
    // 被 switch 的值放进隐藏的变量，整个包在一个循环里；continue :sw y 把 y 写进去再分派一次，分支走完跳出循环。
    // 状态机、解释器的分派这样写，每个 continue 一处跳转（LLVM 的跳转穿透把常量的 continue 直接接到那个分支）
    hir::WhileStmt *dispatch_loop = nullptr;
    if (!sw->label.empty()) {
        for (const Prong &pr : sw->prongs)
            for (const Capture &c : pr.captures)
                if (c.by_ref) D.error("S002", c.span, "a labeled switch dispatches on its own copy of the value: capture by value ('|x|')");
        hir::Local *cur = hidden_local("__dispatch", st, sw->operand->span, true);
        outer->stmts.push_back(P.make<hir::VarStmt>(sw->operand->span, cur, subj));
        subj = P.make<hir::LocalRef>(sw->operand->span, cur);
        dispatch_loop = P.make<hir::WhileStmt>(sw->span);
        loops_.push_back({sw->label, dispatch_loop, true});
        loops_.back().dispatch = cur;
    }
    // 只算一次：不是位置的先存进隐藏变量（联合的捕获要从它取载荷）
    if (usable && !is_place(subj)) {
        hir::Local *tmp = hidden_local("__subject", st, sw->operand->span, false);
        outer->stmts.push_back(P.make<hir::VarStmt>(sw->operand->span, tmp, subj));
        subj = P.make<hir::LocalRef>(sw->operand->span, tmp);
    }
    unsigned bits = ut ? ut->tag->tag->bits : it ? it->bits : es ? 16 : 1;
    bool sg = !ut && it && it->is_signed;
    Type *key_t = ut ? (Type *)ut->tag : st;
    auto key = [&] { return ut ? (hir::Expr *)P.make<hir::TagOf>(ut->tag, subj->span, subj) : subj; };
    // 有守卫、按字符串或者元组分支：按顺序展开成一串 if（每个分支的匹配条件 + 守卫），不然是 LLVM 的 switch
    bool chain = guarded_any || is_str || tt;
    bool tuple_all = false; // 元组：有没有全是 _ 、不带守卫的分支（算穷尽）
    auto *out = P.make<hir::SwitchStmt>(sw->span, key());
    auto *once = P.make<hir::WhileStmt>(sw->span); // 展开时：命中的分支跑完 break 出这个块
    once->once = true;
    auto *chain_body = P.make<hir::Block>(sw->span);
    hir::Block *else_block = nullptr;
    // 已经处理的值（带守卫的分支只查有没有被前面盖住，不算处理过）
    std::vector<std::pair<APInt, APInt>> seen;
    std::set<std::string> seen_names; // 错误名字、字符串
    auto lt = [&](const APInt &x, const APInt &y) { return sg ? x.slt(y) : x.ult(y); };
    auto mark = [&](const APInt &lo, const APInt &hi, Span span, const std::string &what, bool guarded) {
        for (auto &[a, b] : seen)
            if (!lt(hi, a) && !lt(b, lo)) {
                D.error("S003", span, what + " is already handled");
                return false;
            }
        if (!guarded) seen.push_back({lo, hi});
        return true;
    };
    auto mark_name = [&](const std::string &n, Span span, const std::string &what, bool guarded) {
        if (seen_names.count(n)) {
            D.error("S003", span, what + " is already handled");
            return false;
        }
        if (!guarded) seen_names.insert(n);
        return true;
    };
    auto eq = [&](hir::Expr *v, Span s) { return (hir::Expr *)P.make<hir::Compare>(T.bool_t(), s, hir::CmpOp::eq, key(), v); };
    auto any_of = [&](hir::Expr *a, hir::Expr *b) { return a ? (hir::Expr *)P.make<hir::Logical>(T.bool_t(), b->span, false, a, b) : b; };
    bool has_else = false, typed = !infer;
    // inline else / inline .a, .b（syntax.md 第 7 节，用户 2026-12-11 同意，同 Zig）：联合的每个变体展开成一个分支，体按那个变体的载荷各查一遍；
    // 同一个错每份都报的只留一条（同 inline for）
    std::vector<Prong> prongs;
    std::deque<std::vector<Node *>> expanded_items; // 展开的分支的 .名字（这次查完就不要了）
    std::vector<int> group;                         // 第几个 inline 的分支展开出来的（不是的为 -1）
    for (const Prong &pr : sw->prongs) {
        if (!pr.is_inline) {
            prongs.push_back(pr);
            group.push_back(-1);
            continue;
        }
        if (!ut) {
            if (usable) D.error("S002", pr.span, "'inline' prongs are for a tagged union's switch (each variant gets its own copy of the body)");
            Prong p = pr;
            p.is_inline = false;
            prongs.push_back(p);
            group.push_back(-1);
            continue;
        }
        std::vector<std::pair<StringRef, Span>> names; // 要展开的变体（名字在类型表 / 语法树里，一直在）
        if (pr.is_else) {
            std::set<std::string> named;
            for (const Prong &o : sw->prongs)
                if (!o.is_else)
                    for (Node *item : o.items)
                        if (auto *lit = dyn_cast<EnumLit>(item)) named.insert(lit->name.str());
            for (const UnionVariant &v : ut->variants)
                if (!named.count(v.name)) names.push_back({StringRef(v.name), pr.span});
        } else {
            for (Node *item : pr.items)
                if (auto *lit = dyn_cast<EnumLit>(item)) names.push_back({lit->name, item->span});
                else D.error("S002", item->span, "a union's prong names a variant: '.name'");
        }
        for (auto &[name, at] : names) {
            Prong p = pr;
            p.is_inline = p.is_else = false;
            expanded_items.push_back({P.make<EnumLit>(at, name)});
            p.items = expanded_items.back();
            prongs.push_back(p);
            group.push_back((int)(&pr - sw->prongs.data()));
        }
    }
    size_t group_mark = 0;
    for (size_t pi = 0; pi < prongs.size(); pi++) {
        const Prong &pr = prongs[pi];
        if (group[pi] >= 0 && (pi == 0 || group[pi - 1] != group[pi])) group_mark = D.count();
        bool guarded = pr.guard != nullptr;
        hir::SwitchCase cs;
        hir::Expr *match = nullptr; // 展开时这个分支的匹配条件
        std::vector<unsigned> variants;
        std::vector<int> tuple_variants; // 元组：每个位置匹配的联合变体（没有是 -1）
        if (pr.is_else) {
            if (has_else) D.error("S003", pr.span, "a switch has only one 'else' prong");
            if (guarded) D.error("S002", pr.guard->span, "the 'else' prong can't have a guard");
            has_else = true;
        }
        for (Node *item : pr.items) {
            if (!usable) break;
            if (tt) {
                std::vector<int> vs;
                hir::Expr *m = tuple_match(item, tt, subj, vs);
                if (!m) continue;
                if (pr.items.size() == 1) tuple_variants = std::move(vs);
                if (isa<hir::BoolConst>(m) && !guarded) tuple_all = true;
                match = any_of(match, m);
                continue;
            }
            if (es) {
                // error.name：按名字记，编号生成时查
                auto *lit = dyn_cast<ErrorLit>(item);
                if (!lit) {
                    D.error("S002", item->span, "a prong on an error names it: 'error.name'");
                    continue;
                }
                note_error(lit->name);
                if (!es->has(lit->name)) {
                    D.error("S002", item->span, "error." + lit->name + " is not in " + type_name(es));
                    continue;
                }
                if (!mark_name(lit->name.str(), item->span, "'error." + lit->name.str() + "'", guarded)) continue;
                cs.errors.push_back(lit->name.str());
                match = any_of(match, eq(P.make<hir::ErrorConst>(es, item->span, lit->name.str()), item->span));
                continue;
            }
            if (is_str) {
                hir::Expr *e = expr(item, st);
                auto *s = dyn_cast<hir::StrConst>(e);
                if (!s) {
                    if (e->type->kind != TK::error) D.error("S019", item->span, "a switch prong needs a compile-time constant (a string literal)");
                    continue;
                }
                if (mark_name(s->value, item->span, "\"" + s->value + "\"", guarded)) match = any_of(match, eq(e, item->span));
                continue;
            }
            if (auto *r = dyn_cast<SwitchRange>(item)) {
                if (!it || et) {
                    D.error("S002", item->span, "a range ('a...b') works on integers");
                    continue;
                }
                auto lo = switch_const(r->lo, st, bits), hi = switch_const(r->hi, st, bits);
                if (!lo || !hi) continue;
                if (lt(*hi, *lo)) {
                    D.error("S002", item->span, "the range is empty (its start is bigger than its end)");
                    continue;
                }
                if (!mark(*lo, *hi, item->span, "part of this range", guarded)) continue;
                cs.ranges.push_back({*lo, *hi});
                hir::Expr *ge = P.make<hir::Compare>(T.bool_t(), item->span, hir::CmpOp::ge, key(), P.make<hir::IntConst>(key_t, item->span, *lo));
                hir::Expr *le = P.make<hir::Compare>(T.bool_t(), item->span, hir::CmpOp::le, key(), P.make<hir::IntConst>(key_t, item->span, *hi));
                match = any_of(match, P.make<hir::Logical>(T.bool_t(), item->span, true, ge, le));
                continue;
            }
            APInt v;
            std::string what;
            if (ut) {
                auto *lit = dyn_cast<EnumLit>(item);
                if (!lit) {
                    D.error("S002", item->span, "a union's prong names a variant: '.name'");
                    continue;
                }
                int i = ut->variant_index(lit->name);
                if (i < 0) {
                    D.error("S012", item->span, "'" + ut->display + "' has no variant '" + lit->name + "'");
                    continue;
                }
                index_member(Span{lit->span.file, lit->span.end - (u32)lit->name.size(), lit->span.end}, ut, lit->name);
                variants.push_back((unsigned)i);
                v = ut->tag->members[(size_t)i].value;
                what = "'." + lit->name.str() + "'";
            } else {
                auto c = switch_const(item, st, bits);
                if (!c) continue;
                v = *c;
                if (auto *lit = dyn_cast<EnumLit>(item)) what = "'." + lit->name.str() + "'";
                else what = is_bool ? (v.isZero() ? "false" : "true") : llvm::toString(v, 10, sg);
            }
            if (!mark(v, v, item->span, what, guarded)) continue;
            cs.values.push_back(v);
            hir::Expr *k = is_bool ? (hir::Expr *)P.make<hir::BoolConst>(T.bool_t(), item->span, !v.isZero())
                                   : P.make<hir::IntConst>(key_t, item->span, v);
            match = any_of(match, eq(k, item->span));
        }
        // 分支：先绑捕获（守卫里能用），再判守卫，再是体
        auto *body = P.make<hir::Block>(pr.body ? pr.body->span : pr.span);
        scopes_.emplace_back();
        for (const Capture &c : pr.captures) {
            if (tt && pr.items.size() != 1) {
                D.error("S002", c.span, "a capture on a tuple's switch goes with a prong of one pattern");
                bind_capture(c, error_expr(c.span), body);
                continue;
            }
            bind_capture(c, tt ? tuple_capture(c, tt, subj, tuple_variants) : capture_payload(c, ut, usable, variants, subj), body);
        }
        hir::Expr *guard = pr.guard ? expr(pr.guard, T.bool_t()) : nullptr;
        auto *inner = guard ? P.make<hir::Block>(pr.body ? pr.body->span : pr.span) : body;
        if (pr.body && result && !ends_flow(pr.body)) {
            hir::Expr *v = typed ? expr(pr.body, result->type) : check(pr.body, nullptr);
            if (!typed && v->type->kind != TK::noreturn) {
                if (v->type->is_untyped()) {
                    D.error("S006", pr.body->span, "the switch gives a literal; it needs a type to land on: 'const x: T = switch …'");
                    v = error_expr(pr.body->span);
                }
                result->type = v->type;
                typed = true;
            }
            if (v->type->kind == TK::noreturn) inner->stmts.push_back(P.make<hir::ExprStmt>(pr.body->span, v));
            else inner->stmts.push_back(P.make<hir::AssignStmt>(pr.body->span, P.make<hir::LocalRef>(pr.body->span, result), v));
        } else if (pr.body) {
            push_stmt(inner, pr.body);
        }
        scopes_.pop_back();
        if (chain) {
            inner->stmts.push_back(P.make<hir::BreakStmt>(pr.span, once));
            if (guard) body->stmts.push_back(P.make<hir::IfStmt>(pr.guard->span, guard, inner, nullptr));
            if (pr.is_else) else_block = body; // else 放到最后
            else if (match) chain_body->stmts.push_back(P.make<hir::IfStmt>(pr.span, match, body, nullptr));
        } else if (pr.is_else) {
            out->otherwise = body;
        } else {
            cs.body = body;
            out->cases.push_back(std::move(cs));
        }
        if (group[pi] >= 0 && (pi + 1 == prongs.size() || group[pi + 1] != group[pi])) D.dedupe(group_mark);
    }
    if (result && !typed) result->type = T.noreturn_t(); // 每个分支都走不到后面
    // 穷尽（编译期查）：枚举、联合的每个成员；整数、bool 的每个值；错误集的每个错误；字符串要有 else
    if (usable && !has_else) {
        if (tt) {
            if (!tuple_all) D.error("S021", sw->span, "a switch on a tuple needs an 'else' prong (or one of all '_'): combinations aren't checked");
        } else if (is_str) {
            D.error("S021", sw->span, "a switch on strings needs an 'else' prong");
        } else if (es) {
            std::string missing;
            for (const std::string &nm : es->names)
                if (!seen_names.count(nm)) missing += (missing.empty() ? "" : ", ") + std::string("error.") + nm;
            if (es->any) D.error("S021", sw->span, "switch on any error needs an 'else' prong");
            else if (!missing.empty()) D.error("S021", sw->span, "switch doesn't handle " + missing + " (or add an 'else' prong)");
        } else if (ut || et) {
            const EnumType *e = ut ? ut->tag : et;
            std::string missing;
            for (const EnumMember &m : e->members) {
                bool hit = false;
                for (auto &[a, b] : seen) hit = hit || (!lt(m.value, a) && !lt(b, m.value));
                if (!hit) missing += (missing.empty() ? "" : ", ") + m.name;
            }
            if (!missing.empty()) D.error("S021", sw->span, "switch doesn't handle " + missing + " (or add an 'else' prong; guarded prongs don't count)");
        } else if (!covers_all(seen, bits, sg)) {
            D.error("S021", sw->span, "switch on " + type_name(st) + " needs an 'else' prong: not every value is handled");
        }
    }
    hir::Stmt *dispatch = out;
    if (chain) {
        // 没有 else 时前面的分支盖住了全部的值（检查过）：走到这里是 bug
        if (else_block) chain_body->stmts.push_back(else_block);
        else chain_body->stmts.push_back(P.make<hir::UnreachableStmt>(sw->span));
        once->body = chain_body;
        dispatch = once;
    }
    if (dispatch_loop) {
        auto *body = P.make<hir::Block>(sw->span);
        body->stmts.push_back(dispatch);
        body->stmts.push_back(P.make<hir::BreakStmt>(sw->span, dispatch_loop)); // 分支走完：出去
        dispatch_loop->body = body;
        dispatch = dispatch_loop;
        loops_.pop_back();
    }
    outer->stmts.push_back(dispatch);
    scopes_.pop_back();
    return outer;
}

// 元组上 switch 的一个分支 .{ p0, p1, … }（syntax.md 第 7 节）：每个位置是 _（不加条件）、联合的变体 / 枚举成员（.name）、
// 编译期的常量、整数的区间；条件 and 起来（全是 _ 时是 true）。variants[i] 是第 i 个位置匹配的变体（捕获拿它的载荷），不是的为 -1
hir::Expr *Checker::tuple_match(const Node *item, StructType *tt, hir::Expr *subj, std::vector<int> &variants) {
    auto *ai = dyn_cast<AnonInit>(item);
    if (!ai || ai->items.size() != tt->fields.size() || llvm::any_of(ai->items, [](const InitItem &x) { return !x.name.empty() || x.spread; })) {
        D.error("S002", item->span, "a prong on a tuple of " + std::to_string(tt->fields.size()) + " is '.{ p0, p1, … }', one pattern per element ('_' matches anything)");
        return nullptr;
    }
    variants.assign(tt->fields.size(), -1);
    hir::Expr *all = nullptr;
    for (size_t i = 0; i < ai->items.size(); i++) {
        Node *p = ai->items[i].value;
        if (auto *id = dyn_cast<Ident>(p); id && id->name == "_") continue;
        Type *et = tt->fields[i].type;
        hir::Expr *elem = P.make<hir::FieldRef>(et, p->span, subj, (unsigned)i);
        hir::Expr *cond = nullptr;
        if (auto *ut = dyn_cast<UnionType>(et)) {
            auto *lit = dyn_cast<EnumLit>(p);
            int k = lit ? ut->variant_index(lit->name) : -1;
            if (k < 0) {
                if (lit) D.error("S012", p->span, "'" + ut->display + "' has no variant '" + lit->name + "'");
                else D.error("S002", p->span, "a union's position names a variant: '.name' (or '_')");
                return nullptr;
            }
            variants[i] = k;
            index_member(Span{lit->span.file, lit->span.end - (u32)lit->name.size(), lit->span.end}, ut, lit->name);
            APInt tag = ut->tag->members[(size_t)k].value.sextOrTrunc(ut->tag->tag->bits);
            cond = P.make<hir::Compare>(T.bool_t(), p->span, hir::CmpOp::eq, P.make<hir::TagOf>(ut->tag, p->span, elem), P.make<hir::IntConst>(ut->tag, p->span, tag));
        } else if (auto *r = dyn_cast<SwitchRange>(p)) {
            hir::Expr *lo = ct_known(expr(r->lo, et)), *hi = ct_known(expr(r->hi, et));
            if (lo->type->kind == TK::error || hi->type->kind == TK::error) return nullptr;
            if (!int_repr(et) || !const_int(lo) || !const_int(hi)) {
                D.error("S002", p->span, "a range ('a...b') works on integers known at compile time");
                return nullptr;
            }
            hir::Expr *ge = P.make<hir::Compare>(T.bool_t(), p->span, hir::CmpOp::ge, elem, lo);
            hir::Expr *le = P.make<hir::Compare>(T.bool_t(), p->span, hir::CmpOp::le, P.make<hir::FieldRef>(et, p->span, subj, (unsigned)i), hi);
            cond = P.make<hir::Logical>(T.bool_t(), p->span, true, ge, le);
        } else {
            hir::Expr *v = ct_known(expr(p, et));
            if (v->type->kind == TK::error) return nullptr;
            if (!is_constant(v)) {
                D.error("S019", p->span, "a switch prong needs a compile-time constant (or '_')");
                return nullptr;
            }
            cond = P.make<hir::Compare>(T.bool_t(), p->span, hir::CmpOp::eq, elem, v);
        }
        all = all ? P.make<hir::Logical>(T.bool_t(), item->span, true, all, cond) : cond;
    }
    return all ? all : P.make<hir::BoolConst>(T.bool_t(), item->span, true);
}

// 元组上 switch 的捕获 |.{ x, _ }|：按位置拿，匹配了变体的位置是它的载荷（没有载荷的是那个元素），别的是那个元素
hir::Expr *Checker::tuple_capture(const Capture &c, StructType *tt, hir::Expr *subj, const std::vector<int> &variants) {
    if (c.by_ref) {
        D.error("S002", c.span, "'|*x|' doesn't work on a tuple's switch; capture by value");
        return error_expr(c.span);
    }
    std::vector<Type *> ts;
    std::vector<hir::Expr *> vs;
    for (size_t i = 0; i < tt->fields.size(); i++) {
        hir::Expr *elem = P.make<hir::FieldRef>(tt->fields[i].type, c.span, subj, (unsigned)i);
        if (int k = i < variants.size() ? variants[i] : -1; k >= 0) {
            Type *pt = cast<UnionType>(tt->fields[i].type)->variants[(size_t)k].payload;
            if (pt->kind != TK::void_) elem = P.make<hir::PayloadRef>(pt, c.span, elem, (unsigned)k, false);
        }
        ts.push_back(elem->type);
        vs.push_back(elem);
    }
    StructType *ct = T.tuple(ts);
    return P.make<hir::StructInit>(ct, c.span, std::move(vs));
}

// 走不到下一句：terminates 的那些，加上 break / continue（和两边 / 每个分支都这样的 if、switch）
bool Checker::diverges(const hir::Stmt *s) {
    switch (s->kind) {
    case hir::SK::break_: case hir::SK::continue_: return true;
    case hir::SK::block:
        for (auto *x : cast<hir::Block>(s)->stmts)
            if (diverges(x)) return true;
        return false;
    case hir::SK::if_: {
        auto *i = cast<hir::IfStmt>(s);
        return i->otherwise && diverges(i->then) && diverges(i->otherwise);
    }
    case hir::SK::switch_: {
        auto *w = cast<hir::SwitchStmt>(s);
        for (const hir::SwitchCase &c : w->cases)
            if (!diverges(c.body)) return false;
        return !w->otherwise || diverges(w->otherwise);
    }
    default: return terminates(s);
    }
}

// 函数一定走不到末尾：return、unreachable、调 noreturn、两边都走不到末尾的 if、一直转又不 break 的 while
bool Checker::terminates(const hir::Stmt *s) {
    switch (s->kind) {
    case hir::SK::return_: case hir::SK::unreachable: return true;
    case hir::SK::block:
        for (auto *x : cast<hir::Block>(s)->stmts)
            if (terminates(x)) return true;
        return false;
    case hir::SK::if_: {
        auto *i = cast<hir::IfStmt>(s);
        // 条件编译期就知道、只查了走得到的那支的 if（包成 if (true)）：那支走不到末尾就走不到（只管缺 return；S104 看 diverges，不把后面的语句算走不到）
        if (auto *b = dyn_cast<hir::BoolConst>(i->cond); b && b->value) return terminates(i->then);
        return i->otherwise && terminates(i->then) && terminates(i->otherwise);
    }
    case hir::SK::while_: {
        auto *w = cast<hir::WhileStmt>(s);
        if (w->once) return terminates(w->body) && !has_break(w->body, w);
        return !w->cond && !has_break(w->body, w);
    }
    case hir::SK::expr: return cast<hir::ExprStmt>(s)->expr->type->kind == TK::noreturn;
    case hir::SK::switch_: {
        // 没有 else 时穷尽过（检查过）：每个分支都走不到末尾就走不到
        auto *w = cast<hir::SwitchStmt>(s);
        for (const hir::SwitchCase &c : w->cases)
            if (!terminates(c.body)) return false;
        return !w->otherwise || terminates(w->otherwise);
    }
    default: return false;
    }
}

// 表达式里的 break（贴进来的尾随块、x orelse break / x catch break：break 在某一支的语句块里，那一支可能套在别的表达式里，
// i + (x orelse break)、f(y orelse break)）：每个子表达式都看
bool Checker::has_break_in(const hir::Expr *e, const hir::WhileStmt *target) {
    if (!e) return false;
    if (auto *x = dyn_cast<hir::StmtExpr>(e); x && has_break(x->body, target)) return true;
    bool found = false;
    hir::for_each_child(e, [&](const hir::Expr *c) { found = found || has_break_in(c, target); });
    return found;
}

bool Checker::has_break(const hir::Stmt *s, const hir::WhileStmt *target) {
    switch (s->kind) {
    case hir::SK::break_: return cast<hir::BreakStmt>(s)->target == target;
    case hir::SK::block:
        for (auto *x : cast<hir::Block>(s)->stmts)
            if (has_break(x, target)) return true;
        return false;
    case hir::SK::if_: {
        auto *i = cast<hir::IfStmt>(s);
        return has_break(i->then, target) || (i->otherwise && has_break(i->otherwise, target));
    }
    case hir::SK::while_: {
        auto *w = cast<hir::WhileStmt>(s);
        return has_break(w->body, target) || (w->cont && has_break(w->cont, target));
    }
    case hir::SK::switch_: {
        auto *w = cast<hir::SwitchStmt>(s);
        for (const hir::SwitchCase &c : w->cases)
            if (has_break(c.body, target)) return true;
        return w->otherwise && has_break(w->otherwise, target);
    }
    // 贴进来的代码（尾随块里的 break）在表达式里的语句块中
    case hir::SK::expr: return has_break_in(cast<hir::ExprStmt>(s)->expr, target);
    case hir::SK::var: return cast<hir::VarStmt>(s)->init && has_break_in(cast<hir::VarStmt>(s)->init, target);
    case hir::SK::assign: return has_break_in(cast<hir::AssignStmt>(s)->rhs, target);
    default: return false;
    }
}

} // namespace bs::sema

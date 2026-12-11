// scope 变量交出去的路径检查（syntax.md 第 10.1 节）。检查器查完一个有 scope 变量的函数以后，
// 在它的 HIR 上按执行的先后走一遍，记每条路上哪些 scope 变量已经交出去了（take x、return x）：
// - 交出去以后再用、再交一次：编译错误（S022）；
// - 在循环里交出去循环外面的变量、又转回循环开头（下一圈会再交一次）：编译错误；
// - 分支汇合时有的路交了、有的没交：没交的路在汇合前释放（deinit），汇合以后都算交出去了。
// 所以每个出口要不要释放在编译期就定了，不用运行时的标志位：生成时照 Take / TakeState 记每条路的状态，
// 这里保证汇合的几条路状态一样。try / catch 里"交给的函数出错、又回到手里"是检查器插的 TakeState(false)。
// 字段级 take（safety.md 第 1 节）：交出过字段的 scope 变量按“叶子”算——它的 deinit 拆成每个要放的字段各一个（照 @derive(.deinit)
// 生成的体里调字段 deinit 的那几句），每个叶子一个格子（hir::Local 的 slots）；交出整个变量 / 一层字段 = 交出它下面所有的叶子。
#include "sema/check.h"

#include <llvm/ADT/SmallPtrSet.h>

#include <functional>

namespace bs {
namespace {

using llvm::cast;
using Set = llvm::SmallPtrSet<hir::Local *, 4>;

bool same(const Set &a, const Set &b) {
    if (a.size() != b.size()) return false;
    for (hir::Local *x : a)
        if (!b.count(x)) return false;
    return true;
}

struct Handover {
    Handover(hir::Program &p, Diags &d) : P(p), D(d) {}
    hir::Program &P;
    Diags &D;
    Set taken;                                              // 走到这里时已经交出去的
    bool live = true;                                       // 走得到这里（return / break 以后的死代码不报错）
    std::vector<hir::Local *> declared;                     // 在作用域里的 scope 变量，按声明的先后
    llvm::DenseMap<hir::Local *, hir::DeferStmt *> cleanup; // scope 变量 → 它的 deinit
    llvm::DenseMap<hir::Local *, Span> taken_at;            // 交出去的地方（报错时指给用户）
    llvm::DenseMap<hir::Local *, Span> joined_at;           // 只在一部分路上交了、汇合前补了释放的地方
    Set reported;                                           // 一个变量只报一次

    // 汇合的一条路：走到汇合处时的状态；补释放的做法（接在路的末尾、插在 break 前、包住表达式）由调用的地方给
    struct Path {
        Set state;
        bool live;
        std::function<void(hir::Stmt *rel)> fix;
    };
    struct Loop {
        hir::WhileStmt *w;
        std::vector<Path> breaks;
        std::vector<Set> conts;
    };
    std::vector<Loop> loops;

    // ------------------------------------------------------------ 字段级 take 的叶子

    llvm::DenseMap<hir::Local *, std::vector<hir::Local *>> leaves_of; // 交出过字段的变量 / 字段 → 它下面的叶子（按字段声明的先后）

    // @derive(.deinit) 生成的体里放第 field 个字段的那一句（没有：这个字段不用放）
    static const hir::Call *field_release(const StructType *st, unsigned field) {
        auto it = st->methods.find("deinit");
        const hir::Function *fn = it == st->methods.end() ? nullptr : it->second;
        auto *b = fn && fn->body ? llvm::dyn_cast<hir::Block>(fn->body) : nullptr;
        if (!b) return nullptr;
        for (const hir::Stmt *s : b->stmts) {
            auto *es = llvm::dyn_cast<hir::ExprStmt>(s);
            auto *c = es ? llvm::dyn_cast<hir::Call>(es->expr) : nullptr;
            if (!c || c->args.empty()) continue;
            const hir::Expr *a = c->args[0];
            if (auto *ad = llvm::dyn_cast<hir::AddrOf>(a)) a = ad->place;
            if (auto *f = llvm::dyn_cast<hir::FieldRef>(a); f && f->index == field) return c;
        }
        return nullptr;
    }

    // x 下面的叶子：交出过里面字段的那层往里拆（要放的字段都补上格子），没交出过的就是叶子
    void collect_leaves(hir::Local *x, std::vector<hir::Local *> &out) {
        if (x->slots.empty()) {
            out.push_back(x);
            return;
        }
        auto *st = llvm::dyn_cast<StructType>(x->type);
        for (unsigned i = 0; st && i < st->fields.size(); i++) {
            if (!field_release(st, i)) continue;
            hir::Local *s = nullptr;
            for (hir::Local *c : x->slots)
                if (c->slot_field == i) s = c;
            if (!s) {
                s = P.make<hir::Local>();
                s->name = x->name + "." + st->fields[i].name;
                s->type = st->fields[i].type;
                s->span = x->span;
                s->hidden = true;
                s->is_scope = true;
                s->slot_parent = x;
                s->slot_field = i;
                x->slots.push_back(s);
            }
            collect_leaves(s, out);
        }
    }

    const std::vector<hir::Local *> &leaves(hir::Local *x) {
        auto it = leaves_of.find(x);
        if (it != leaves_of.end()) return it->second;
        std::vector<hir::Local *> out;
        if (!x->slots.empty()) collect_leaves(x, out);
        return leaves_of[x] = std::move(out);
    }

    // 交出过字段的 scope 变量的 deinit（d）拆成每个叶子一个 defer：放那个字段，实参照原来那句 deinit 的
    std::vector<hir::Stmt *> split_release(hir::DeferStmt *d) {
        std::vector<hir::Stmt *> out;
        auto *es = llvm::dyn_cast<hir::ExprStmt>(d->body);
        auto *whole = es ? llvm::dyn_cast<hir::Call>(es->expr) : nullptr;
        if (!whole) return {d};
        for (hir::Local *leaf : leaves(d->owner)) {
            std::vector<hir::Local *> chain; // 从变量往里到这个叶子
            for (hir::Local *s = leaf; s->slot_parent; s = s->slot_parent) chain.push_back(s);
            hir::Expr *ref = P.make<hir::LocalRef>(d->span, d->owner);
            const hir::Call *how = nullptr;
            for (auto it = chain.rbegin(); it != chain.rend(); ++it) {
                auto *st = llvm::cast<StructType>(ref->type);
                how = field_release(st, (*it)->slot_field);
                ref = P.make<hir::FieldRef>((*it)->type, d->span, ref, (*it)->slot_field);
            }
            if (!how) continue;
            std::vector<hir::Expr *> args{llvm::isa<hir::AddrOf>(how->args[0]) ? P.make<hir::AddrOf>(how->args[0]->type, d->span, ref) : ref};
            for (size_t k = 1; k < how->args.size() && k < whole->args.size(); k++) args.push_back(whole->args[k]);
            auto *call = P.make<hir::Call>(how->type, d->span, how->callee, std::move(args));
            auto *nd = P.make<hir::DeferStmt>(d->span, P.make<hir::ExprStmt>(d->span, call));
            nd->owner = leaf;
            out.push_back(nd);
        }
        return out;
    }

    // 交出去 / 拿回来的是这些格子：交出过字段的变量和中间那层换成它下面的叶子
    std::vector<hir::Local *> cells(hir::Local *x) {
        const std::vector<hir::Local *> &ls = leaves(x);
        if (!ls.empty()) return ls;
        return {x};
    }

    // ------------------------------------------------------------ 汇合

    // 释放 xs（已经按倒序排好）：deinit，然后记成交出去了
    hir::Stmt *releases(llvm::ArrayRef<hir::Local *> xs, Span at) {
        auto *b = P.make<hir::Block>(at);
        for (hir::Local *x : xs) {
            if (hir::DeferStmt *d = cleanup.lookup(x)) b->stmts.push_back(d->body);
            b->stmts.push_back(P.make<hir::TakeState>(at, x, true));
        }
        return b;
    }

    // 几条路汇合：走得到的路上交出去的取并集；没交的路补释放（后声明的先放，同块结束时的次序）
    void join(std::vector<Path> &paths, Span at) {
        Set all;
        bool any = false;
        for (Path &p : paths) {
            if (!p.live) continue;
            any = true;
            for (hir::Local *x : declared)
                if (p.state.count(x)) all.insert(x);
        }
        if (!any) {
            live = false;
            return;
        }
        for (Path &p : paths) {
            if (!p.live) continue;
            std::vector<hir::Local *> missing;
            for (auto it = declared.rbegin(); it != declared.rend(); ++it)
                if (all.count(*it) && !p.state.count(*it)) missing.push_back(*it);
            if (missing.empty()) continue;
            for (hir::Local *x : missing) joined_at.try_emplace(x, at);
            p.fix(releases(missing, at));
        }
        taken = std::move(all);
        live = true;
    }

    // 接在一段语句后面：包一层块（这段自己登记的 defer 先跑，再放外面的变量，同汇合处释放的次序）
    void append(hir::Stmt *&s, hir::Stmt *rel) {
        if (!s) {
            s = rel;
            return;
        }
        auto *b = P.make<hir::Block>(s->span);
        b->stmts = {s, rel};
        s = b;
    }

    // 接在一个表达式后面：值先存进隐藏变量
    void append(hir::Expr *&e, hir::Stmt *rel) {
        auto *b = P.make<hir::Block>(e->span);
        hir::Expr *v = nullptr;
        if (e->type->kind == TK::void_ || e->type->kind == TK::noreturn) {
            b->stmts.push_back(P.make<hir::ExprStmt>(e->span, e));
            v = P.make<hir::Undef>(e->type, e->span);
        } else {
            auto *tmp = P.make<hir::Local>();
            tmp->name = "__value";
            tmp->type = e->type;
            tmp->span = e->span;
            tmp->hidden = true;
            b->stmts.push_back(P.make<hir::VarStmt>(e->span, tmp, e));
            v = P.make<hir::LocalRef>(e->span, tmp);
        }
        b->stmts.push_back(rel);
        e = P.make<hir::StmtExpr>(e->type, e->span, b, v);
    }

    // ------------------------------------------------------------ 报错

    void use(hir::Local *x, Span span) {
        if (!x->slots.empty())
            for (hir::Local *l : leaves(x))
                if (taken.count(l)) {
                    use(l, span);
                    return;
                }
        if (!live || !taken.count(x) || !reported.insert(x).second) return;
        if (auto j = joined_at.find(x); j != joined_at.end()) {
            D.error("S022", span, "'" + x->name + "' is handed over on some paths before this point, so it can't be used here");
            D.note(j->second, "the paths join here; the ones that didn't hand it over release it");
        } else {
            D.error("S022", span, "'" + x->name + "' was handed over earlier on this path, so it can't be used here");
        }
        if (auto t = taken_at.find(x); t != taken_at.end()) D.note(t->second, "handed over here");
    }

    void take(hir::Take *t) {
        for (hir::Local *x : cells(t->local)) {
            if (live && taken.count(x)) {
                use(x, t->span);
                return;
            }
        }
        for (hir::Local *x : cells(t->local)) {
            taken.insert(x);
            taken_at[x] = t->span;
        }
    }

    // x.a.b：根是交出过字段的 scope 变量时按格子查（只用到没交出去的字段不算用到整个变量）；不是给 false（照常往下走）
    bool field_use(hir::FieldRef *f) {
        std::vector<unsigned> path;
        hir::Expr *e = f;
        while (auto *fr = llvm::dyn_cast<hir::FieldRef>(e)) {
            path.push_back(fr->index);
            e = fr->base;
        }
        auto *r = llvm::dyn_cast<hir::LocalRef>(e);
        if (!r || r->local->slots.empty()) return false;
        hir::Local *node = r->local;
        for (auto it = path.rbegin(); it != path.rend(); ++it) {
            hir::Local *next = nullptr;
            for (hir::Local *c : node->slots)
                if (c->slot_field == *it) next = c;
            if (!next) return true; // 没交出过的字段（或者不用放的）：随便用
            node = next;
            if (node->slots.empty()) break; // 叶子：再往里的也算用到它
        }
        use(node, f->span);
        return true;
    }

    // ------------------------------------------------------------ 语句

    // 一层作用域：里面声明的 scope 变量出了这一层就不管了（它们的 deinit 跑了或者交出去了）
    void scoped(hir::Stmt *&s) {
        size_t mark = declared.size();
        if (s) stmt(s);
        for (size_t i = mark; i < declared.size(); i++) taken.erase(declared[i]);
        declared.resize(mark);
    }

    void stmt(hir::Stmt *&s) {
        switch (s->kind) {
        case hir::SK::expr: {
            auto *e = cast<hir::ExprStmt>(s);
            expr(e->expr);
            break;
        }
        case hir::SK::var: {
            auto *v = cast<hir::VarStmt>(s);
            if (v->init) expr(v->init);
            if (v->local->is_scope) {
                for (hir::Local *x : cells(v->local)) { // 循环里每一圈是新的一个
                    taken.erase(x);
                    declared.push_back(x);
                }
                taken.erase(v->local);
            }
            break;
        }
        case hir::SK::assign: {
            auto *a = cast<hir::AssignStmt>(s);
            expr(a->rhs);
            expr(a->lhs);
            break;
        }
        case hir::SK::compound_assign: {
            auto *a = cast<hir::CompoundAssign>(s);
            expr(a->lhs);
            expr(a->rhs);
            break;
        }
        case hir::SK::yield: expr(cast<hir::YieldStmt>(s)->value); break; // 恢复以后接着往下；被销毁时跑 defer 的那条路和 return 一样
        case hir::SK::block: {
            size_t mark = declared.size();
            auto &stmts = cast<hir::Block>(s)->stmts;
            for (size_t k = 0; k < stmts.size(); k++) // 交出过字段的 scope 变量：它的 deinit 拆成每个叶子一个
                if (auto *d = llvm::dyn_cast<hir::DeferStmt>(stmts[k]); d && d->owner && !d->owner->slots.empty()) {
                    std::vector<hir::Stmt *> parts = split_release(d);
                    stmts.erase(stmts.begin() + (ptrdiff_t)k);
                    stmts.insert(stmts.begin() + (ptrdiff_t)k, parts.begin(), parts.end());
                    k += parts.size() - 1;
                }
            for (hir::Stmt *&x : stmts) stmt(x);
            for (size_t i = mark; i < declared.size(); i++) taken.erase(declared[i]);
            declared.resize(mark);
            break;
        }
        case hir::SK::if_: {
            auto *i = cast<hir::IfStmt>(s);
            expr(i->cond);
            Set s0 = taken;
            bool live0 = live;
            std::vector<Path> paths;
            scoped(i->then);
            paths.push_back({taken, live, [this, i](hir::Stmt *rel) { append(i->then, rel); }});
            taken = s0;
            live = live0;
            scoped(i->otherwise);
            paths.push_back({taken, live, [this, i](hir::Stmt *rel) { append(i->otherwise, rel); }});
            join(paths, i->span);
            break;
        }
        case hir::SK::while_: loop(cast<hir::WhileStmt>(s)); break;
        case hir::SK::switch_: {
            auto *w = cast<hir::SwitchStmt>(s);
            expr(w->subject);
            Set s0 = taken;
            bool live0 = live;
            std::vector<Path> paths;
            for (hir::SwitchCase &c : w->cases) {
                taken = s0;
                live = live0;
                scoped(c.body);
                paths.push_back({taken, live, [this, &c](hir::Stmt *rel) { append(c.body, rel); }});
            }
            if (w->otherwise) {
                taken = s0;
                live = live0;
                scoped(w->otherwise);
                paths.push_back({taken, live, [this, w](hir::Stmt *rel) { append(w->otherwise, rel); }});
            }
            join(paths, w->span);
            break;
        }
        case hir::SK::break_: {
            auto *b = cast<hir::BreakStmt>(s);
            for (auto it = loops.rbegin(); it != loops.rend(); ++it) {
                if (it->w != b->target) continue;
                hir::Stmt **slot = &s;
                it->breaks.push_back({taken, live, [this, slot](hir::Stmt *rel) {
                                          // 插在 break 前（break 要跑的里面几层的 defer 会在它后面跑，少见，不另做）
                                          auto *blk = P.make<hir::Block>((*slot)->span);
                                          blk->stmts = {rel, *slot};
                                          *slot = blk;
                                      }});
                break;
            }
            live = false;
            break;
        }
        case hir::SK::continue_: {
            auto *c = cast<hir::ContinueStmt>(s);
            for (auto it = loops.rbegin(); it != loops.rend(); ++it)
                if (it->w == c->target) {
                    if (live) it->conts.push_back(taken);
                    break;
                }
            live = false;
            break;
        }
        case hir::SK::return_: {
            auto *r = cast<hir::ReturnStmt>(s);
            if (r->value) expr(r->value);
            live = false;
            break;
        }
        case hir::SK::defer: {
            auto *d = cast<hir::DeferStmt>(s);
            if (d->owner) cleanup[d->owner] = d; // defer 的体在出口处跑，不在这里走
            break;
        }
        case hir::SK::unreachable: live = false; break;
        case hir::SK::same_len: {
            auto *l = cast<hir::SameLenStmt>(s);
            expr(l->a);
            expr(l->b);
            break;
        }
        case hir::SK::take_state: {
            auto *t = cast<hir::TakeState>(s);
            for (hir::Local *x : cells(t->local)) {
                if (t->taken) taken.insert(x);
                else taken.erase(x);
            }
            break;
        }
        case hir::SK::err_trace: break;
        }
    }

    void loop(hir::WhileStmt *w) {
        Set s0 = taken;
        bool live0 = live;
        if (w->cond) {
            expr(w->cond);
            if (!same(taken, s0)) {
                if (live) D.error("S022", w->cond->span, "a loop condition runs on every pass; handing over a variable here would hand it over again");
                taken = s0;
            }
        }
        size_t outer = declared.size();
        loops.push_back({w, {}, {}});
        scoped(w->body);
        Loop l = std::move(loops.back());
        loops.pop_back();
        // 转回开头的路（体走到末尾、continue）：循环外面的变量不能比进来时多交出去
        std::vector<Set> back = std::move(l.conts);
        if (live && !w->once) back.push_back(taken);
        for (const Set &b : back)
            for (size_t i = 0; i < outer; i++) {
                hir::Local *x = declared[i];
                if (!b.count(x) || s0.count(x) || !reported.insert(x).second) continue;
                D.error("S022", taken_at.lookup(x), "'" + x->name + "' is handed over inside the loop, so the next pass would hand it over again");
                D.note(x->span, "declare it inside the loop, or leave the loop (break / return) right after handing it over");
            }
        Set body_end = taken;
        bool body_live = live;
        if (w->cont) {
            taken = s0;
            live = true;
            scoped(w->cont);
        }
        // 出循环的路：条件不成立、break、只转一圈的块走到末尾
        std::vector<Path> paths;
        if (!w->once && w->cond) paths.push_back({s0, live0, [this, w](hir::Stmt *rel) { append(w->on_exit, rel); }});
        if (w->once) paths.push_back({body_end, body_live, [this, w](hir::Stmt *rel) { append(w->body, rel); }});
        for (Path &p : l.breaks) paths.push_back(std::move(p));
        taken = s0;
        join(paths, w->span);
    }

    // ------------------------------------------------------------ 表达式（按生成的先后走）

    void expr(hir::Expr *&e) {
        switch (e->kind) {
        case hir::EK::local: {
            hir::Local *x = cast<hir::LocalRef>(e)->local;
            if (x->is_scope) use(x, e->span);
            break;
        }
        case hir::EK::take: take(cast<hir::Take>(e)); break;
        case hir::EK::await_: expr(cast<hir::Await>(e)->task); break;
        case hir::EK::expect: expr(cast<hir::Expect>(e)->ok); break; // 两边是隐藏变量，在外面的 StmtExpr 里算过
        case hir::EK::field:
            if (!field_use(cast<hir::FieldRef>(e))) expr(cast<hir::FieldRef>(e)->base);
            break;
        case hir::EK::index: {
            auto *i = cast<hir::IndexRef>(e);
            expr(i->base);
            expr(i->index);
            break;
        }
        case hir::EK::slice: {
            auto *s = cast<hir::SliceOf>(e);
            expr(s->base);
            if (s->lo) expr(s->lo);
            if (s->hi) expr(s->hi);
            break;
        }
        case hir::EK::len: expr(cast<hir::Len>(e)->base); break;
        case hir::EK::deref: expr(cast<hir::Deref>(e)->ptr); break;
        case hir::EK::addr_of: expr(cast<hir::AddrOf>(e)->place); break;
        case hir::EK::call:
            for (hir::Expr *&a : cast<hir::Call>(e)->args) expr(a);
            if (e->type->kind == TK::noreturn) live = false;
            break;
        case hir::EK::binary: {
            auto *b = cast<hir::Binary>(e);
            expr(b->lhs);
            expr(b->rhs);
            break;
        }
        case hir::EK::unary: expr(cast<hir::Unary>(e)->operand); break;
        case hir::EK::compare: {
            auto *c = cast<hir::Compare>(e);
            expr(c->lhs);
            expr(c->rhs);
            break;
        }
        case hir::EK::logical: {
            auto *l = cast<hir::Logical>(e);
            expr(l->lhs);
            Set s0 = taken;
            bool live0 = live;
            expr(l->rhs);
            if (!same(taken, s0) && live0)
                D.error("S022", l->rhs->span, std::string("the right side of '") + (l->is_and ? "and" : "or") +
                                                  "' only runs sometimes; hand the variable over in an 'if' instead");
            taken = s0;
            live = live0;
            break;
        }
        case hir::EK::cast: expr(cast<hir::Cast>(e)->value); break;
        case hir::EK::struct_init:
            for (hir::Expr *&f : cast<hir::StructInit>(e)->fields) expr(f);
            break;
        case hir::EK::array_init:
            for (hir::Expr *&x : cast<hir::ArrayInit>(e)->elems) expr(x);
            break;
        case hir::EK::if_expr: {
            auto *i = cast<hir::IfExpr>(e);
            expr(i->cond);
            Set s0 = taken;
            bool live0 = live;
            std::vector<Path> paths;
            expr(i->then);
            paths.push_back({taken, live, [this, i](hir::Stmt *rel) { append(i->then, rel); }});
            taken = s0;
            live = live0;
            expr(i->otherwise);
            paths.push_back({taken, live, [this, i](hir::Stmt *rel) { append(i->otherwise, rel); }});
            join(paths, i->span);
            break;
        }
        case hir::EK::tag_of: expr(cast<hir::TagOf>(e)->base); break;
        case hir::EK::payload: expr(cast<hir::PayloadRef>(e)->base); break;
        case hir::EK::union_init:
            if (auto *u = cast<hir::UnionInit>(e); u->payload) expr(u->payload);
            break;
        case hir::EK::opt_wrap: expr(cast<hir::OptWrap>(e)->value); break;
        case hir::EK::opt_has: expr(cast<hir::OptHas>(e)->opt); break;
        case hir::EK::opt_value: expr(cast<hir::OptValue>(e)->opt); break;
        case hir::EK::err_wrap_ok:
            if (auto *w = cast<hir::ErrWrapOk>(e); w->value) expr(w->value);
            break;
        case hir::EK::err_wrap_err: expr(cast<hir::ErrWrapErr>(e)->code); break;
        case hir::EK::err_is_err: expr(cast<hir::ErrIsErr>(e)->eu); break;
        case hir::EK::err_code: expr(cast<hir::ErrCode>(e)->eu); break;
        case hir::EK::err_value: expr(cast<hir::ErrValue>(e)->eu); break;
        case hir::EK::stmt_expr: {
            auto *x = cast<hir::StmtExpr>(e);
            hir::Stmt *body = x->body;
            stmt(body); // 块本身不会被换掉，换的是它里面的
            expr(x->value);
            break;
        }
        case hir::EK::make_iface: expr(cast<hir::MakeIface>(e)->ptr); break;
        case hir::EK::make_closure:
            if (auto *m = cast<hir::MakeClosure>(e); m->ctx) expr(m->ctx);
            break;
        case hir::EK::fn_ref: break;
        case hir::EK::error_name: expr(cast<hir::ErrorName>(e)->code); break;
        case hir::EK::enum_name: expr(cast<hir::EnumName>(e)->value); break;
        case hir::EK::intrinsic:
            for (hir::Expr *a : cast<hir::Intrinsic>(e)->args) expr(a);
            break;
        case hir::EK::type_value: case hir::EK::make_type: case hir::EK::const_slice: break; // 只在编译期有、常量
        case hir::EK::call_value: {
            auto *c = cast<hir::CallValue>(e);
            expr(c->callee);
            for (hir::Expr *&a : c->args) expr(a);
            break;
        }
        case hir::EK::hash: {
            auto *h = cast<hir::Hash>(e);
            expr(h->a);
            if (h->b) expr(h->b);
            break;
        }
        case hir::EK::iface_call: {
            auto *c = cast<hir::IfaceCall>(e);
            expr(c->iface);
            for (hir::Expr *&a : c->args) expr(a);
            break;
        }
        case hir::EK::size_of:
        case hir::EK::int_const: case hir::EK::float_const: case hir::EK::bool_const: case hir::EK::str_const: case hir::EK::undef:
        case hir::EK::global: case hir::EK::opt_none: case hir::EK::error_const: case hir::EK::current_error: break;
        }
    }
};

} // namespace

void check_handover(hir::Program &prog, hir::Function &fn, Diags &diags) {
    Handover h{prog, diags};
    hir::Stmt *body = fn.body;
    h.stmt(body);
}

} // namespace bs

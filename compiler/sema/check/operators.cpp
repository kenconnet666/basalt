// 运算符：算术、比较、移位、as、in，和运算符重载（syntax.md 第 6 节）
#include "sema/check/checker.h"

namespace bs::sema {

std::optional<hir::BinOp> Checker::arith_op(Tok k) {
    switch (k) {
    case Tok::plus: return hir::BinOp::add;
    case Tok::minus: return hir::BinOp::sub;
    case Tok::star: return hir::BinOp::mul;
    case Tok::plus_pipe: return hir::BinOp::add_sat;
    case Tok::minus_pipe: return hir::BinOp::sub_sat;
    case Tok::star_pipe: return hir::BinOp::mul_sat;
    case Tok::slash: return hir::BinOp::div;
    case Tok::percent: return hir::BinOp::rem;
    case Tok::plus_percent: return hir::BinOp::add_wrap;
    case Tok::minus_percent: return hir::BinOp::sub_wrap;
    case Tok::star_percent: return hir::BinOp::mul_wrap;
    case Tok::amp: return hir::BinOp::band;
    case Tok::pipe: return hir::BinOp::bor;
    case Tok::caret: return hir::BinOp::bxor;
    default: return std::nullopt;
    }
}

std::optional<hir::CmpOp> Checker::cmp_op(Tok k) {
    switch (k) {
    case Tok::eq_eq: return hir::CmpOp::eq;
    case Tok::bang_eq: return hir::CmpOp::ne;
    case Tok::lt: return hir::CmpOp::lt;
    case Tok::lt_eq: return hir::CmpOp::le;
    case Tok::gt: return hir::CmpOp::gt;
    case Tok::gt_eq: return hir::CmpOp::ge;
    default: return std::nullopt;
    }
}

bool Checker::arith_ok(hir::BinOp op, Type *t, Span span) {
    if (t->kind == TK::error) return false;
    bool is_int = t->is_int() || t->kind == TK::untyped_int;
    bool is_float = t->is_float() || t->kind == TK::untyped_float;
    switch (op) {
    case hir::BinOp::add: case hir::BinOp::sub: case hir::BinOp::mul: case hir::BinOp::div:
        if (is_int || is_float) return true;
        break;
    case hir::BinOp::rem: case hir::BinOp::add_wrap: case hir::BinOp::sub_wrap: case hir::BinOp::mul_wrap: case hir::BinOp::band:
    case hir::BinOp::bor: case hir::BinOp::bxor: case hir::BinOp::shl: case hir::BinOp::shr: case hir::BinOp::add_sat:
    case hir::BinOp::sub_sat: case hir::BinOp::mul_sat: case hir::BinOp::shl_sat:
        if (is_int) return true;
        break;
    }
    static const char *const names[] = {"+", "-", "*", "/", "%", "+%", "-%", "*%", "&", "|", "^", "<<", ">>"};
    bool float_ok = op == hir::BinOp::add || op == hir::BinOp::sub || op == hir::BinOp::mul || op == hir::BinOp::div;
    D.error("S002", span, std::string("'") + names[(int)op] + "' needs " + (float_ok ? "numbers" : "integers") + ", found " + type_name(t));
    return false;
}

// 移位的位数：无符号整数（字面量落成 u32）；常量的不能超过位宽（饱和的 <<| 超过了就是饱和，不查）
hir::Expr *Checker::shift_amount(hir::Expr *e, Type *lhs, bool saturating) {
    Span s = e->span;
    if (e->type->kind == TK::untyped_int) e = coerce(e, T.int_t(32, false));
    auto *it = dyn_cast<IntType>(e->type);
    if (!it || it->is_signed) {
        if (e->type->kind != TK::error) D.error("S002", s, "the shift amount must be an unsigned integer, found " + type_name(e->type));
        return error_expr(s);
    }
    if (auto *lt = dyn_cast<IntType>(lhs); lt && !saturating)
        if (auto v = const_int(e); v && v->uge(lt->bits)) {
            D.error("S007", s, "shifting " + type_name(lhs) + " by " + llvm::toString(*v, 10, false) + " bits (must be less than " + std::to_string(lt->bits) + ")");
            return error_expr(s);
        }
    return e;
}

// 两个没落地的整数常量直接算（溢出 kConstBits 位报 S007）
hir::Expr *Checker::fold_untyped(hir::BinOp op, hir::IntConst *a, hir::IntConst *b, Span span) {
    const APInt &x = a->value, &y = b->value;
    bool ov = false;
    constexpr unsigned W = hir::kConstBits;
    APInt r(W, 0);
    switch (op) {
    case hir::BinOp::add: case hir::BinOp::add_wrap: case hir::BinOp::add_sat: r = x.sadd_ov(y, ov); break; // 没落地：没有类型可饱和，按 kConstBits 位算
    case hir::BinOp::sub: case hir::BinOp::sub_wrap: case hir::BinOp::sub_sat: r = x.ssub_ov(y, ov); break;
    case hir::BinOp::mul: case hir::BinOp::mul_wrap: case hir::BinOp::mul_sat: r = x.smul_ov(y, ov); break;
    case hir::BinOp::div:
    case hir::BinOp::rem:
        if (y.isZero()) {
            D.error("S007", span, "division by zero in a constant expression");
            return error_expr(span);
        }
        r = op == hir::BinOp::div ? x.sdiv_ov(y, ov) : x.srem(y);
        break;
    case hir::BinOp::band: r = x & y; break;
    case hir::BinOp::bor: r = x | y; break;
    case hir::BinOp::bxor: r = x ^ y; break;
    case hir::BinOp::shl: case hir::BinOp::shl_sat:
        if (y.uge(W - 1)) ov = true;
        else r = x.sshl_ov(y, ov);
        break;
    case hir::BinOp::shr: r = y.uge(W - 1) ? (x.isNegative() ? APInt::getAllOnes(W) : APInt(W, 0)) : x.ashr(y); break;
    }
    if (ov) {
        D.error("S007", span, "the constant expression overflows");
        return error_expr(span);
    }
    return P.make<hir::IntConst>(T.untyped_int(), span, r);
}

bool Checker::is_operator_name(StringRef name) {
    return name.size() > 8 && name.starts_with("operator") && !llvm::isAlnum(name[8]) && name[8] != '_';
}

// operator 后面的写法 → 它是哪种运算（复合赋值的以 _assign 结尾）；不能重载的返回空
StringRef Checker::op_word(StringRef op, size_t nparams) {
    static const std::pair<StringRef, StringRef> table[] = {
        {"+", "add"},   {"-", "sub"},   {"*", "mul"},    {"/", "div"},    {"%", "rem"},    {"==", "eq"},    {"!=", "ne"},
        {"<", "lt"},    {"<=", "le"},   {">", "gt"},     {">=", "ge"},   {"&", "band"},   {"|", "bor"},   {"^", "bxor"},
        {"~", "bnot"},  {"<<", "shl"},  {">>", "shr"},   {"[]", "index"}, {"[..]", "slice"}, {"+=", "add_assign"},
        {"-=", "sub_assign"}, {"*=", "mul_assign"}, {"/=", "div_assign"}, {"%=", "rem_assign"}, {"&=", "band_assign"},
        {"|=", "bor_assign"}, {"^=", "bxor_assign"}, {"<<=", "shl_assign"}, {">>=", "shr_assign"}};
    if (op == "-" && nparams == 1) return "neg";
    for (auto &[k, v] : table)
        if (k == op) return v;
    return {};
}

// 类型里的 operator 函数：查写法和参数个数、登记进 ops（同一个运算符按参数的类型能写几份，一样的参数写两次报 S003）
void Checker::add_operator(NamedType *t, const FnDecl *f) {
    StringRef op = f->name.drop_front(8);
    size_t np = f->params.size();
    StringRef word = op_word(op, np);
    if (word.empty()) {
        D.error("S005", f->name_span, "'" + f->name + "' can't be overloaded (only arithmetic, bitwise, comparison, '[]', '[..]' and compound assignment operators); write a method");
        return;
    }
    bool compound = word.ends_with("_assign");
    size_t want = op == "~" ? 1 : op == "[..]" ? 3 : 2;
    bool count_ok = op == "-" ? (np == 1 || np == 2) : op == "[]" ? np >= 2 : np == want;
    if (!count_ok) {
        D.error("S010", f->name_span, "'" + f->name + "' takes " + (op == "[]" ? std::string("self and at least one index") : op == "-" ? std::string("one or two parameters") : std::to_string(want) + " parameter" + (want == 1 ? "" : "s")));
        return;
    }
    hir::Function *fn = new_function(f, t);
    // 符号名就是写的名字（Vec3.operator+）：和同名的方法（Decimal.add 和 Decimal.operator+）分开，调试器里也认得出
    fn->symbol = t->name + "." + f->name.str();
    resolve_signature(fn);
    if (!fn->type) return;
    if (compound) {
        auto *p0 = dyn_cast<PointerType>(fn->type->params[0]);
        if (!p0 || p0->elem != t || p0->is_const || fn->type->ret->kind != TK::void_) {
            D.error("S002", f->name_span, "'" + f->name + "' changes the value in place: it takes '*" + t->display + "' first and returns void");
            return;
        }
    }
    auto &list = t->ops[f->name];
    for (hir::Function *g : list)
        if (g->type && g->type->params == fn->type->params) {
            D.error("S003", f->name_span, "'" + f->name + "' with these parameter types is declared twice in '" + t->display + "'");
            D.note(g->decl->name_span, "the other one is here");
            return;
        }
    list.push_back(fn);
}

// 同一个运算符写了几份时符号名带参数的类型：Vec3.mul(Vec3,f32)（只有一份的不带）
void Checker::name_overloads(NamedType *t) {
    for (auto &e : t->ops) {
        if (e.second.size() < 2) continue;
        for (hir::Function *fn : e.second) {
            std::string k;
            for (Type *p : fn->type->params) k += (k.empty() ? "" : ",") + type_key(p);
            fn->symbol += "(" + k + ")";
        }
    }
}

// 能不能落到 to 上（不报错：试着落一下，再把报的去掉）
bool Checker::converts(hir::Expr *e, Type *to) {
    if (e->type == to) return true;
    size_t n = D.count();
    hir::Expr *c = coerce(e, to);
    bool ok = D.count() == n && c->type->kind != TK::error;
    D.truncate(n);
    return ok;
}

// 方法、运算符的 self：要 T 给值（经指针的解一层），要 *T / *const T 自动取地址（要能取、要改时要能改）；
// 参数不是 self 的形式时 *no_self = true、返回空（调用处报）；取不了地址、不能改报错返回空
hir::Expr *Checker::self_arg(hir::Expr *base, Type *self_t, NamedType *st, Span at, StringRef what, bool *no_self) {
    *no_self = false;
    Type *bt = base->type;
    if (self_t == st) return isa<PointerType>(bt) ? P.make<hir::Deref>(st, base->span, base) : base;
    auto *sp = dyn_cast<PointerType>(self_t);
    if (!sp || sp->elem != st || sp->many) {
        *no_self = true;
        return nullptr;
    }
    if (auto *bp = dyn_cast<PointerType>(bt)) {
        if (bp->is_const && !sp->is_const) {
            D.error("S009", at, "'" + what + "' takes *" + st->display + " but this is a *const pointer");
            return nullptr;
        }
        return coerce(base, self_t);
    }
    if (!is_place(base)) {
        D.error("S016", at, "'" + what + "' takes a pointer to self; store the value in a variable first");
        return nullptr;
    }
    if (!sp->is_const && !is_mutable(base)) {
        D.error("S009", at, "'" + what + "' changes self (takes *" + st->display + "); declare the variable with 'var'");
        return nullptr;
    }
    if (unaligned_place(base)) {
        D.error("S016", at, "'" + what + "' takes a pointer to self, and a field of a '@layout(.packed)' struct may be unaligned; copy it into a variable first");
        return nullptr;
    }
    return coerce(addr_of(base, at), self_t);
}

// 运算符要找重载的类型：结构体、联合；枚举只在写了 names 里的运算符时（== 、< 这些枚举本来就有）
NamedType *Checker::op_type(Type *t, std::initializer_list<StringRef> names) {
    auto *nt = dyn_cast<NamedType>(t);
    if (!nt) return nullptr;
    if (isa<EnumType>(nt) && llvm::none_of(names, [&](StringRef s) { return nt->ops.count(s) > 0; })) return nullptr;
    return nt;
}

bool Checker::ptr_to(Type *p, Type *t) {
    auto *pp = dyn_cast<PointerType>(p);
    return pp && !pp->many && pp->elem == t;
}

// 在 t 的重载里按实参挑：先找每个实参的类型都一模一样的（参数是 *T、实参是 T 也算，自动取地址），再找都能不丢信息落过去的
hir::Function *Checker::pick_op(NamedType *t, StringRef name, llvm::ArrayRef<hir::Expr *> args) {
    auto it = t->ops.find(name);
    if (it == t->ops.end()) return nullptr;
    for (int pass = 0; pass < 2; pass++)
        for (hir::Function *f : it->second) {
            if (!f->type || f->type->params.size() != args.size()) continue;
            bool ok = true;
            for (size_t i = 0; ok && i < args.size(); i++) {
                Type *p = f->type->params[i];
                bool exact = p == args[i]->type || ptr_to(p, args[i]->type);
                ok = exact || (pass == 1 && converts(args[i], p));
            }
            if (ok) return f;
        }
    return nullptr;
}

// 只有一份 n 个参数的重载时它第 i 个参数的类型（.{ … }、.名字 这种要类型的实参按它查）
Type *Checker::only_param(NamedType *t, StringRef name, size_t n, size_t i) {
    auto it = t->ops.find(name);
    if (it == t->ops.end()) return nullptr;
    Type *r = nullptr;
    for (hir::Function *f : it->second) {
        if (!f->type || f->type->params.size() != n) continue;
        if (r) return nullptr;
        r = f->type->params[i];
    }
    return r;
}

bool Checker::needs_type(const Node *n) { return isa<AnonInit>(n) || isa<EnumLit>(n) || isa<NullLit>(n); }

hir::Expr *Checker::op_operand(const Node *n, NamedType *t, StringRef name, size_t nargs, size_t i) {
    Type *want = needs_type(n) ? only_param(t, name, nargs, i) : nullptr;
    return want ? expr(n, want) : check(n, nullptr);
}

hir::Expr *Checker::call_op(hir::Function *f, llvm::ArrayRef<hir::Expr *> args, Span span) {
    std::vector<hir::Expr *> xs;
    for (size_t i = 0; i < args.size(); i++) {
        Type *p = f->type->params[i];
        hir::Expr *x = nullptr;
        if (ptr_to(p, args[i]->type) || (ptr_to(p, f->owner) && isa<PointerType>(args[i]->type))) {
            bool no_self = false;
            x = self_arg(args[i], p, f->owner, args[i]->span, f->display, &no_self);
            if (!x) return error_expr(span);
        } else {
            x = coerce(args[i], p);
        }
        if (x->type->kind == TK::error) return error_expr(span);
        xs.push_back(x);
    }
    use(f);
    return P.make<hir::Call>(f->type->ret, span, f, std::move(xs));
}

// 没有这个重载时的报错：整个运算符都没写、写了但收不了这个类型
hir::Expr *Checker::no_op(NamedType *t, StringRef name, Span at, hir::Expr *other) {
    std::string head = t->display + " has no '" + name.str() + "'";
    if (t->ops.count(name) && other) D.error("S012", at, head + " taking " + type_name(other->type));
    else if (name == "operator==" || name == "operator!=") D.error("S012", at, head + "; add '@derive(.eq)' or write 'operator=='");
    else if (name == "operator<" || name == "operator>" || name == "operator<=" || name == "operator>=") D.error("S012", at, head + "; add '@derive(.order)' or write 'operator<'");
    else D.error("S012", at, head);
    return error_expr(at);
}

// a op b 的重载：先在左边的类型里找；左边是基本类型（或者左边的类型没有收这两个的）时到右边的类型里找（2 * v，不自动交换两边）。
// b 为空时按左边的重载查右边
hir::Expr *Checker::op_binary(StringRef name, hir::Expr *a, const Node *rhs, hir::Expr *b, Span span, Span op_span) {
    NamedType *lt = op_type(a->type, {name});
    if (!b) b = lt ? op_operand(rhs, lt, name, 2, 1) : check(rhs, nullptr);
    if (b->type->kind == TK::error) return error_expr(span);
    if (lt)
        if (hir::Function *f = pick_op(lt, name, {a, b})) return call_op(f, {a, b}, span);
    NamedType *rt = op_type(b->type, {name});
    if (rt)
        if (hir::Function *f = pick_op(rt, name, {a, b}); f && (f->type->params[1] == rt || ptr_to(f->type->params[1], rt))) return call_op(f, {a, b}, span);
    if (!lt && !rt) {
        D.error("S002", op_span, "can't use '" + name.drop_front(8) + "' on " + type_name(a->type) + " and " + type_name(b->type));
        return error_expr(span);
    }
    return no_op(lt ? lt : rt, name, op_span, lt ? b : a);
}

// 只写了返回 bool 的 == / < 时推出别的比较：!= 是 !(==)，> 是 < 两边换，<= 是 !(两边换的 <)，>= 是 !(<)。
// 两边换时先按从左到右存进临时变量（变量、常量本身不用存），求值顺序照旧
hir::Expr *Checker::op_compare(Tok k, hir::Expr *a, const Node *rhs, Span span, Span op_span) {
    std::string name = "operator" + std::string(tok_text(k));
    NamedType *lt = op_type(a->type, {name, "operator==", "operator<"});
    if (!lt || lt->ops.count(name)) return op_binary(name, a, rhs, nullptr, span, op_span);
    bool ne = k == Tok::bang_eq;
    StringRef base = ne ? "operator==" : k == Tok::eq_eq ? "" : "operator<";
    if (base.empty() || !lt->ops.count(base)) return no_op(lt, name, op_span, nullptr);
    hir::Expr *b = op_operand(rhs, lt, base, 2, 1);
    if (b->type->kind == TK::error) return error_expr(span);
    bool swap = k == Tok::gt || k == Tok::lt_eq, negate = ne || k == Tok::lt_eq || k == Tok::gt_eq;
    auto *pre = P.make<hir::Block>(span);
    if (swap) { // 两边都先算好
        auto hoist = [&](hir::Expr *&side) {
            if (isa<hir::LocalRef>(side) || isa<hir::GlobalRef>(side) || side->type->is_untyped() || isa<hir::IntConst>(side) || isa<hir::FloatConst>(side)) return;
            hir::Local *l = hidden_local("__op", side->type, side->span, false);
            pre->stmts.push_back(P.make<hir::VarStmt>(side->span, l, side));
            side = P.make<hir::LocalRef>(side->span, l);
        };
        hoist(a);
        hoist(b);
        std::swap(a, b);
    }
    hir::Function *f = pick_op(lt, base, {a, b});
    if (!f || f->type->ret->kind != TK::bool_) {
        if (f) D.error("S012", op_span, "'" + std::string(tok_text(k)) + "' is derived only from an '" + base.str() + "' that returns bool; write '" + name + "'");
        else D.error("S012", op_span, lt->display + " has no '" + name + "', and its '" + base.str() + "' doesn't take " + type_name(a->type) + " and " + type_name(b->type) + " to derive it");
        return error_expr(span);
    }
    hir::Expr *r = call_op(f, {a, b}, span);
    if (r->type->kind == TK::error) return r;
    if (negate) r = P.make<hir::Unary>(T.bool_t(), span, hir::UnOp::not_, r);
    return pre->stmts.empty() ? r : P.make<hir::StmtExpr>(r->type, span, pre, r);
}

// -a、~a
hir::Expr *Checker::op_unary(StringRef name, NamedType *t, hir::Expr *e, Span span) {
    if (hir::Function *f = pick_op(t, name, {e})) return call_op(f, {e}, span);
    D.error("S012", span, t->display + " has no '" + name.str() + "' with one parameter");
    return error_expr(span);
}

// a[i] / g[x, y]：operator[]，返回指针时解一层（能赋值、取地址）
hir::Expr *Checker::op_index(NamedType *t, hir::Expr *base, const Index *n) {
    std::vector<hir::Expr *> args{base};
    size_t nargs = 2 + n->more.size();
    args.push_back(op_operand(n->index, t, "operator[]", nargs, 1));
    for (size_t i = 0; i < n->more.size(); i++) args.push_back(op_operand(n->more[i], t, "operator[]", nargs, i + 2));
    for (hir::Expr *x : args)
        if (x->type->kind == TK::error) return error_expr(n->span);
    hir::Function *f = pick_op(t, "operator[]", args);
    if (!f) {
        if (t->ops.count("operator[]")) D.error("S012", n->span, t->display + " has no 'operator[]' taking these indices");
        else D.error("S002", n->span, "can't index " + t->display + " (only arrays, slices, [*]T and types with 'operator[]')");
        return error_expr(n->span);
    }
    hir::Expr *r = call_op(f, args, n->span);
    if (auto *p = dyn_cast<PointerType>(r->type); p && !p->many) return P.make<hir::Deref>(p->elem, n->span, r);
    return r;
}

// a[lo..hi] / a[lo..]：operator[..]，缺的上界是 a.len()
hir::Expr *Checker::op_slice(NamedType *t, hir::Expr *base, const SliceExpr *n) {
    hir::Function *lenf = method_of(t, "len");
    if (!n->hi && !lenf) {
        D.error("S012", n->span, "'" + source_text(n->base->span) + "[lo..]' needs '" + t->display + ".len()' for the upper bound");
        return error_expr(n->span);
    }
    auto *pre = P.make<hir::Block>(n->span);
    if (!n->hi && !isa<hir::LocalRef>(base) && !isa<hir::GlobalRef>(base)) {
        // a 要用两次（a.len() 和 operator[..]）：先存起来，位置存地址、值存值
        if (is_place(base)) {
            hir::Expr *addr = addr_of(base, base->span);
            hir::Local *l = hidden_local("__base", addr->type, base->span, false);
            pre->stmts.push_back(P.make<hir::VarStmt>(base->span, l, addr));
            base = P.make<hir::Deref>(t, base->span, P.make<hir::LocalRef>(base->span, l));
        } else {
            hir::Local *l = hidden_local("__base", base->type, base->span, true);
            pre->stmts.push_back(P.make<hir::VarStmt>(base->span, l, base));
            base = P.make<hir::LocalRef>(base->span, l);
        }
    }
    hir::Expr *lo = check(n->lo, nullptr);
    hir::Expr *hi = n->hi ? check(n->hi, nullptr) : nullptr;
    if (!hi) {
        // 上界用 a.len()：a 要算两次时先存起来（变量本身不用存）
        hir::Function *lf = lenf;
        bool no_self = false;
        if (!lf->type || lf->type->params.size() != 1) {
            D.error("S012", n->span, "'" + t->display + ".len' should take only self");
            return error_expr(n->span);
        }
        hir::Expr *self = self_arg(base, lf->type->params[0], t, n->base->span, lf->display, &no_self);
        if (!self) return error_expr(n->span);
        hi = P.make<hir::Call>(lf->type->ret, n->span, use(lf), std::vector<hir::Expr *>{self});
    }
    if (lo->type->kind == TK::error || hi->type->kind == TK::error) return error_expr(n->span);
    hir::Function *f = pick_op(t, "operator[..]", {base, lo, hi});
    if (!f) {
        if (t->ops.count("operator[..]")) D.error("S012", n->span, t->display + " has no 'operator[..]' taking these bounds");
        else D.error("S002", n->span, "can't slice " + t->display + " (only arrays, slices and types with 'operator[..]')");
        return error_expr(n->span);
    }
    hir::Expr *r = call_op(f, {base, lo, hi}, n->span);
    return pre->stmts.empty() || r->type->kind == TK::error ? r : P.make<hir::StmtExpr>(r->type, n->span, pre, r);
}

// a op= b：写了 operator+= 就用它（原地改）；没写就是 a = a + b，a 的位置只算一次
hir::Stmt *Checker::op_assign(const Assign *a, hir::Expr *lhs, NamedType *t) {
    std::string tok = tok_text(a->op);
    std::string in_place = "operator" + tok, bin = "operator" + tok.substr(0, tok.size() - 1);
    if (t->ops.count(in_place)) {
        hir::Expr *b = op_operand(a->rhs, t, in_place, 2, 1);
        if (b->type->kind == TK::error) return nullptr;
        hir::Function *f = pick_op(t, in_place, {lhs, b});
        if (!f) {
            no_op(t, in_place, a->span, b);
            return nullptr;
        }
        return P.make<hir::ExprStmt>(a->span, call_op(f, {lhs, b}, a->span));
    }
    auto *blk = P.make<hir::Block>(a->span);
    hir::Expr *place = lhs;
    if (!isa<hir::LocalRef>(lhs) && !isa<hir::GlobalRef>(lhs)) {
        hir::Expr *addr = addr_of(lhs, lhs->span);
        hir::Local *l = hidden_local("__lhs", addr->type, lhs->span, false);
        blk->stmts.push_back(P.make<hir::VarStmt>(lhs->span, l, addr));
        place = P.make<hir::Deref>(lhs->type, lhs->span, P.make<hir::LocalRef>(lhs->span, l));
    }
    hir::Expr *v = op_binary(bin, place, a->rhs, nullptr, a->span, a->span);
    if (v->type->kind == TK::error) return nullptr;
    hir::Stmt *s = P.make<hir::AssignStmt>(a->span, place, coerce(v, lhs->type));
    if (blk->stmts.empty()) return s;
    blk->stmts.push_back(s);
    return blk;
}

// x in lo..hi → lo <= x and x < hi（x 只算一次）；x in xs → xs.contains(x)
hir::Expr *Checker::in_expr(const InExpr *n) {
    if (auto *r = dyn_cast<Range>(n->set)) {
        if (!r->hi) {
            D.error("S002", r->span, "'in' needs both ends of the range: 'lo..hi'");
            return error_expr(n->span);
        }
        hir::Expr *x = check(n->value, nullptr);
        hir::Expr *lo = check(r->lo, x->type->is_untyped() ? nullptr : x->type);
        hir::Expr *hi = check(r->hi, x->type->is_untyped() ? nullptr : x->type);
        if (x->type->kind == TK::error || lo->type->kind == TK::error || hi->type->kind == TK::error) return error_expr(n->span);
        // 三个落到同一个类型上（x 可能在第二次才落地，所以 lo 再跟一次）
        if (!unify(x, lo, n->op_span) || !unify(x, hi, n->op_span) || !unify(x, lo, n->op_span)) return error_expr(n->span);
        if (!x->type->is_numeric()) {
            D.error("S002", n->op_span, "'in' with a range needs numbers, found " + type_name(x->type));
            return error_expr(n->span);
        }
        if (x->type->is_untyped()) { // 都是字面量：落到最宽的类型上（LLVM 会折掉）
            Type *to = x->type->kind == TK::untyped_int ? (Type *)T.int_t(64, true) : T.float_t(64);
            x = coerce(x, to), lo = coerce(lo, to), hi = coerce(hi, to);
        }
        auto *pre = P.make<hir::Block>(n->span);
        if (!isa<hir::LocalRef>(x) && !isa<hir::GlobalRef>(x) && !isa<hir::IntConst>(x) && !isa<hir::FloatConst>(x)) {
            hir::Local *l = hidden_local("__in", x->type, x->span, false);
            pre->stmts.push_back(P.make<hir::VarStmt>(x->span, l, x));
            x = P.make<hir::LocalRef>(x->span, l);
        }
        hir::Expr *ge = P.make<hir::Compare>(T.bool_t(), n->span, hir::CmpOp::le, lo, x);
        hir::Expr *lt = P.make<hir::Compare>(T.bool_t(), n->span, r->inclusive ? hir::CmpOp::le : hir::CmpOp::lt, x, hi);
        hir::Expr *both = P.make<hir::Logical>(T.bool_t(), n->span, true, ge, lt);
        return pre->stmts.empty() ? both : P.make<hir::StmtExpr>(T.bool_t(), n->span, pre, both);
    }
    hir::Expr *x = check(n->value, nullptr);
    hir::Expr *set = check(n->set, nullptr);
    if (x->type->kind == TK::error || set->type->kind == TK::error) return error_expr(n->span);
    Type *st = set->type;
    if (auto *p = dyn_cast<PointerType>(st); p && !p->many) st = p->elem;
    auto *nt = dyn_cast<NamedType>(st);
    hir::Function *fn = method_of(nt, "contains");
    if (!fn) {
        D.error("S012", n->op_span, "'in' calls 'contains', and " + type_name(set->type) + " has no method 'contains'");
        return error_expr(n->span);
    }
    if (!fn->type || fn->type->params.size() != 2) {
        D.error("S012", n->op_span, "'" + fn->display + "' should take self and the value for 'in'");
        return error_expr(n->span);
    }
    bool no_self = false;
    hir::Expr *self = self_arg(set, fn->type->params[0], nt, n->set->span, fn->display, &no_self);
    if (no_self) D.error("S012", n->op_span, "'" + fn->display + "' has no self parameter");
    if (!self) return error_expr(n->span);
    hir::Expr *arg = coerce(x, fn->type->params[1]);
    if (arg->type->kind == TK::error) return error_expr(n->span);
    // 求值顺序：x 先于 xs（写在前面的先算）
    auto *pre = P.make<hir::Block>(n->span);
    if (!isa<hir::LocalRef>(arg) && !isa<hir::GlobalRef>(arg) && !isa<hir::IntConst>(arg) && !isa<hir::FloatConst>(arg) && !isa<hir::StrConst>(arg)) {
        hir::Local *l = hidden_local("__in", arg->type, arg->span, false);
        pre->stmts.push_back(P.make<hir::VarStmt>(arg->span, l, arg));
        arg = P.make<hir::LocalRef>(arg->span, l);
    }
    hir::Expr *call = P.make<hir::Call>(fn->type->ret, n->span, use(fn), std::vector<hir::Expr *>{self, arg});
    return pre->stmts.empty() ? call : P.make<hir::StmtExpr>(call->type, n->span, pre, call);
}

// ?*T、?[*]T：值就是一个可空的指针（比较时比地址）
static OptionalType *ptr_optional(Type *t) {
    auto *o = dyn_cast<OptionalType>(t);
    return o && isa<PointerType>(o->elem) ? o : nullptr;
}

// a ++ b：编译期拼字符串、数组（syntax.md 第 8 节，用户 2026-12-11 同意，同 Zig）：两边都要编译期就知道，结果是常量；
// 运行时拼要分配，写 fmt.alloc_print / List（看得出在哪里分配）
hir::Expr *Checker::concat(const Binary *n) {
    hir::Expr *a = ct_known(check(n->lhs, nullptr));
    hir::Expr *b = ct_known(check(n->rhs, nullptr));
    if (a->type->kind == TK::error || b->type->kind == TK::error) return error_expr(n->span);
    if (auto *x = dyn_cast<hir::StrConst>(a), *y = dyn_cast<hir::StrConst>(b); x && y)
        return P.make<hir::StrConst>(x->type, n->span, x->value + y->value);
    auto *ax = dyn_cast<hir::ArrayInit>(a), *bx = dyn_cast<hir::ArrayInit>(b);
    if (ax && bx && is_constant(ax) && is_constant(bx)) {
        Type *ea = cast<ArrayType>(ax->type)->elem, *eb = cast<ArrayType>(bx->type)->elem;
        if (ea != eb) {
            D.error("S002", n->op_span, "'++' joins arrays of the same element type: " + type_name(ax->type) + " and " + type_name(bx->type));
            return error_expr(n->span);
        }
        std::vector<hir::Expr *> elems = ax->elems;
        elems.insert(elems.end(), bx->elems.begin(), bx->elems.end());
        return P.make<hir::ArrayInit>(T.array(ea, elems.size()), n->span, std::move(elems));
    }
    D.error("S002", n->op_span, "'++' joins strings and arrays known when compiling, found " + type_name(a->type) + " and " + type_name(b->type) +
                                    " (at run time it allocates: use fmt.alloc_print or a List)");
    return error_expr(n->span);
}

hir::Expr *Checker::binary(const Binary *n, Type *expected) {
    Tok k = n->op;
    if (k == Tok::kw_orelse) return orelse(n);
    if (k == Tok::plus_plus) return concat(n);
    if (k == Tok::kw_and || k == Tok::kw_or) {
        hir::Expr *a = expr(n->lhs, T.bool_t());
        // 左边编译期就知道、已经定了结果（false and / true or）：右边不查也不生成（同 Zig；和编译期就知道条件的 if 一样只查走得到的，
        // `#type_kind(T) == .slice and #elem(T) == u8` 在 T 不是切片时不查 #elem）
        if (auto *c = dyn_cast<hir::BoolConst>(ct_known(a)); c && c->value == (k == Tok::kw_or)) {
            mark_used_in(n->rhs); // 右边出现的变量算用过（同不走的那支 if；泛型的某个实例里只在这里用的参数不报 S103）
            shadow_expr(n->rhs); // LSP：右边试着查一遍只要索引（同不走的那支 if）
            return c;
        }
        hir::Expr *b = expr(n->rhs, T.bool_t());
        return P.make<hir::Logical>(T.bool_t(), n->span, k == Tok::kw_and, a, b);
    }
    if (auto c = cmp_op(k)) {
        bool eq_ne = *c == hir::CmpOp::eq || *c == hir::CmpOp::ne;
        if (eq_ne && (isa<NullLit>(n->lhs) || isa<NullLit>(n->rhs))) {
            // x == null 就是"没有值"：x != null 就是"有值"
            const Node *other = isa<NullLit>(n->lhs) ? n->rhs : n->lhs;
            hir::Expr *o = check(other, nullptr);
            if (!isa<OptionalType>(o->type)) {
                if (o->type->kind != TK::error) D.error("S002", n->op_span, "only an optional can be compared with 'null', found " + type_name(o->type));
                return P.make<hir::BoolConst>(T.bool_t(), n->span, false);
            }
            hir::Expr *has = P.make<hir::OptHas>(T.bool_t(), n->span, o);
            return P.make<hir::Compare>(T.bool_t(), n->span, *c, has, P.make<hir::BoolConst>(T.bool_t(), n->span, false));
        }
        // .名字 跟着另一边的类型：在左边时先查右边（算的先后照旧是先左后右）
        const Node *first = n->lhs, *second = n->rhs;
        bool swapped = isa<EnumLit>(first) && !isa<EnumLit>(second);
        if (swapped) std::swap(first, second);
        hir::Expr *a = check(first, nullptr);
        if (auto *ut = dyn_cast<UnionType>(a->type); ut && isa<EnumLit>(second) && eq_ne) {
            // s == .none：比标签
            StringRef name = cast<EnumLit>(second)->name;
            int i = ut->variant_index(name);
            if (i < 0) {
                D.error("S012", second->span, "'" + ut->display + "' has no variant '" + name + "'");
                return P.make<hir::BoolConst>(T.bool_t(), n->span, false);
            }
            index_member(Span{second->span.file, second->span.end - (u32)name.size(), second->span.end}, ut, name);
            hir::Expr *tag = P.make<hir::TagOf>(ut->tag, a->span, a);
            hir::Expr *v = P.make<hir::IntConst>(ut->tag, second->span, ut->tag->members[(size_t)i].value);
            return P.make<hir::Compare>(T.bool_t(), n->span, *c, tag, v);
        }
        // 元组、编译器造的结构体：逐个元素比；packed struct：整个整数比
        if (eq_ne && !swapped)
            if (auto *st = dyn_cast<StructType>(a->type); st && st->structural()) return struct_eq(k, a, second, n->span, n->op_span);
        if (eq_ne && !swapped)
            if (auto *st = packed_struct(a->type); st && !st->ops.count("operator==")) {
                hir::Expr *b = expr(second, st);
                if (b->type->kind == TK::error) return P.make<hir::BoolConst>(T.bool_t(), n->span, false);
                return P.make<hir::Compare>(T.bool_t(), n->span, *c, to_bits(a, bits_type(st)), to_bits(b, bits_type(st)));
            }
        // 重载的比较（写了的，或者从返回 bool 的 == / < 推出来的）
        std::string opname = "operator" + std::string(tok_text(k));
        StringRef derive_from = k == Tok::eq_eq || k == Tok::bang_eq ? "operator==" : "operator<";
        if (!swapped && op_type(a->type, {opname, derive_from})) return op_compare(k, a, second, n->span, n->op_span);
        hir::Expr *b = check(second, a->type->is_untyped() ? nullptr : a->type);
        if (!swapped && op_type(b->type, {opname})) return op_binary(opname, a, nullptr, b, n->span, n->op_span);
        if (swapped) std::swap(a, b);
        if (isa<VectorType>(a->type) || isa<VectorType>(b->type)) return vector_compare(*c, a, b, n->span, n->op_span); // 得到 bool 向量
        // ?*T 和 ?*T / *T 比地址：可选的指针就是可空的指针，没有值的是 null（同 Zig、C 里比两个指针）
        if (auto *o = ptr_optional(a->type) ? ptr_optional(a->type) : ptr_optional(b->type); eq_ne && o) {
            auto same = [&](Type *t) { return t == o || t == o->elem; };
            if (same(a->type) && same(b->type)) return P.make<hir::Compare>(T.bool_t(), n->span, *c, coerce(a, o), coerce(b, o));
        }
        if (!unify(a, b, n->op_span)) return P.make<hir::BoolConst>(T.bool_t(), n->span, false);
        Type *t = a->type;
        if (eq_ne && t->kind == TK::meta) { // f.type == i32：类型在编译期比
            auto *x = dyn_cast<hir::TypeValue>(a), *y = dyn_cast<hir::TypeValue>(b);
            if (x && y) return P.make<hir::BoolConst>(T.bool_t(), n->span, (x->of == y->of) == (*c == hir::CmpOp::eq));
            return P.make<hir::Compare>(T.bool_t(), n->span, *c, a, b); // 类型函数里 type 的变量：解释器比
        }
        bool ok = t->is_numeric() || (eq_ne && (t->kind == TK::bool_ || isa<PointerType>(t) || isa<EnumType>(t) || isa<ErrorSetType>(t) || is_string(t)));
        if (!ok) {
            D.error("S002", n->op_span, "can't compare " + type_name(t) + " with '" + tok_text(k) + "'");
            return P.make<hir::BoolConst>(T.bool_t(), n->span, false);
        }
        if (t->is_untyped()) {
            // 两个字面量比较：落成最宽的类型再比（生成的时候 LLVM 会折掉）
            Type *to = t->kind == TK::untyped_int ? (Type *)T.int_t(64, true) : T.float_t(64);
            a = coerce(a, to);
            b = coerce(b, to);
        }
        return P.make<hir::Compare>(T.bool_t(), n->span, *c, a, b);
    }
    if (k == Tok::shl || k == Tok::shr || k == Tok::shl_pipe) {
        hir::BinOp sop = k == Tok::shl ? hir::BinOp::shl : k == Tok::shl_pipe ? hir::BinOp::shl_sat : hir::BinOp::shr;
        std::string opname = "operator" + std::string(tok_text(k));
        hir::Expr *a = check(n->lhs, nullptr);
        if (op_type(a->type, {opname})) return op_binary(opname, a, n->rhs, nullptr, n->span, n->op_span);
        hir::Expr *b = check(n->rhs, nullptr);
        if (op_type(b->type, {opname})) return op_binary(opname, a, nullptr, b, n->span, n->op_span);
        if (isa<VectorType>(a->type) || isa<VectorType>(b->type)) return vector_binary(sop, a, b, n->span, n->op_span);
        if (a->type->kind == TK::untyped_int) {
            // 两边都是常量：按 128 位算（const m: u128 = 1 << 100）；位数不是常量时左边落到期望的类型上（const m: u32 = 1 << n）
            if (auto *bc = dyn_cast<hir::IntConst>(b); bc && b->type->kind == TK::untyped_int) return fold_untyped(sop, cast<hir::IntConst>(a), bc, n->span);
            if (!expected || !expected->is_int()) {
                D.error("S006", n->lhs->span, "the shifted literal needs a type: write '(1 as u32) << n'");
                return error_expr(n->span);
            }
            a = coerce(a, expected);
            if (a->type->kind == TK::error) return error_expr(n->span);
        }
        if (!arith_ok(sop, a->type, n->op_span)) return error_expr(n->span);
        b = shift_amount(b, a->type, sop == hir::BinOp::shl_sat);
        return P.make<hir::Binary>(a->type, n->span, sop, a, b);
    }
    std::optional<hir::BinOp> op = arith_op(k);
    if (!op) {
        unsupported(n->op_span, std::string("'") + tok_text(k) + "' isn't an operator that works here");
        return error_expr(n->span);
    }
    // 期望的类型往下传（浮点字面量、~、移位用）；整数常量照样按 128 位算完再落地。
    // 回绕要位宽：左边是字面量时先落到期望的整数类型上（const x: u8 = 250 +% 10 是 4）
    Type *hint = expected && (expected->is_int() || expected->is_float() || flags_enum(expected)) ? expected : nullptr;
    std::string opname = "operator" + std::string(tok_text(k));
    hir::Expr *a = check(n->lhs, hint);
    if (op_type(a->type, {opname})) return op_binary(opname, a, n->rhs, nullptr, n->span, n->op_span);
    if (auto *et = flags_enum(a->type)) { // 位标志：| & ^
        if (*op != hir::BinOp::bor && *op != hir::BinOp::band && *op != hir::BinOp::bxor) {
            D.error("S002", n->op_span, "'" + std::string(tok_text(k)) + "' doesn't apply to flags (use | & ^)");
            return error_expr(n->span);
        }
        hir::Expr *b = expr(n->rhs, et);
        if (b->type->kind == TK::error) return error_expr(n->span);
        return P.make<hir::Binary>(et, n->span, *op, a, b);
    }
    if (auto *pt = dyn_cast<PointerType>(a->type); pt && pt->many && (*op == hir::BinOp::add || *op == hir::BinOp::sub)) {
        // [*]T + n / [*]T - n：按元素挪（不查越界，同 C）
        hir::Expr *b = check(n->rhs, nullptr);
        if (b->type->is_untyped() || (isa<IntType>(b->type) && !cast<IntType>(b->type)->is_signed)) b = coerce(b, T.usize());
        else if (b->type->kind != TK::error) D.error("S002", n->rhs->span, "a [*]T moves by an unsigned integer (usize), found " + type_name(b->type));
        if (b->type->kind == TK::error) return error_expr(n->span);
        return P.make<hir::Binary>(pt, n->span, *op, a, b);
    }
    if (isa<VectorType>(a->type)) return vector_binary(*op, a, check(n->rhs, a->type), n->span, n->op_span); // 向量 / 矩阵：另一边是标量时广播
    bool wrap = *op == hir::BinOp::add_wrap || *op == hir::BinOp::sub_wrap || *op == hir::BinOp::mul_wrap;
    if (wrap && a->type->kind == TK::untyped_int && hint && hint->is_int()) a = coerce(a, hint);
    if (!a->type->is_untyped() && !arith_ok(*op, a->type, n->op_span)) return error_expr(n->span); // 先报左边不能算（不是右边落不到它上面）
    hir::Expr *b = check(n->rhs, a->type->is_untyped() ? hint : a->type);
    if (isa<VectorType>(b->type)) return vector_binary(*op, a, b, n->span, n->op_span); // 2.0 * v
    if (op_type(b->type, {opname})) return op_binary(opname, a, nullptr, b, n->span, n->op_span); // 2 * v
    if (!unify(a, b, n->op_span)) return error_expr(n->span);
    if (!arith_ok(*op, a->type, n->op_span)) return error_expr(n->span);
    if (a->type->kind == TK::untyped_int) return fold_untyped(*op, cast<hir::IntConst>(a), cast<hir::IntConst>(b), n->span);
    if (a->type->kind == TK::untyped_float) {
        double x = cast<hir::FloatConst>(a)->value, y = cast<hir::FloatConst>(b)->value, r = 0;
        switch (*op) {
        case hir::BinOp::add: r = x + y; break;
        case hir::BinOp::sub: r = x - y; break;
        case hir::BinOp::mul: r = x * y; break;
        case hir::BinOp::div: r = x / y; break;
        default: break;
        }
        return P.make<hir::FloatConst>(T.untyped_float(), n->span, r);
    }
    // 常量除以 0：编译期就报
    if ((*op == hir::BinOp::div || *op == hir::BinOp::rem) && a->type->is_int())
        if (auto v = const_int(b); v && v->isZero()) {
            D.error("S007", n->rhs->span, "division by zero");
            return error_expr(n->span);
        }
    return P.make<hir::Binary>(a->type, n->span, *op, a, b);
}

// &.{ … } 落到切片上（syntax.md 第 2.1 节）：元素都是常量、要的是 []const T 时做成常量数组再切（生成时是一个私有的常量全局）；
// 别的（有运行时的值、要可改的 []T）在函数的栈上放一个数组再切，同在这句前面写 `var t = [N]T{ … };` 再 `&t`
// （用户 2026-12-11 定；栈槽在整个函数里都在，存起来带出函数的由 S031 管）
hir::Expr *Checker::slice_literal(const AnonInit *ai, SliceType *st, Span at) {
    hir::Expr *arr = init(T.array(st->elem, ai->items.size()), ai->items, ai->span);
    if (arr->type->kind == TK::error) return arr;
    if (ai->items.empty()) return P.make<hir::ConstSlice>(st, at, arr);
    // 元素是常量算出来的（&.{ -n, n * 2 }）：先算了，也是常量（要调函数的不在编译时跑：编译时跑函数要写 comptime，看得出来）
    if (!is_constant(arr) && !calls_function(arr))
        if (hir::Expr *folded = fold(arr, ai->span); folded && is_constant(folded)) arr = folded;
    if (is_constant(arr) && st->is_const) return P.make<hir::ConstSlice>(st, at, arr);
    if (!cur_fn_) {
        D.error("S016", ai->span, calls_function(arr) ? "a global's '&.{ … }' needs constant elements: to run a function when compiling write 'comptime f(…)'"
                                                         : "a global's '&.{ … }' needs constant elements");
        return error_expr(at);
    }
    auto *pre = P.make<hir::Block>(at);
    hir::Local *elems = hidden_local("__elems", arr->type, ai->span, true);
    pre->stmts.push_back(P.make<hir::VarStmt>(ai->span, elems, arr));
    hir::Expr *ptr = P.make<hir::AddrOf>(T.pointer(arr->type, false), at, P.make<hir::LocalRef>(at, elems));
    return P.make<hir::StmtExpr>(st, at, pre, coerce(ptr, st));
}

hir::Expr *Checker::unary(const Unary *n, Type *expected) {
    switch (n->op) {
    case Tok::caret: // ^n 只在下标、切片的一头（bound）
        D.error("S002", n->span, "'^n' counts from the end: it only goes in an index or a slice bound ('xs[^1]', 'xs[1..^1]')");
        return error_expr(n->span);
    case Tok::amp: {
        if (auto *ai = dyn_cast<AnonInit>(n->operand)) {
            // &.{} / &.{ 1, 2 }：常量的切片；要的是 ?[]T、E![]T 时照里面的切片做（外面那层由调用方的 coerce 包上）
            Type *want = expected;
            if (auto *eu = dyn_cast_or_null<ErrorUnionType>(want)) want = eu->payload;
            if (auto *ot = dyn_cast_or_null<OptionalType>(want)) want = ot->elem;
            if (auto *st = dyn_cast_or_null<SliceType>(want)) return slice_literal(ai, st, n->span);
        }
        hir::Expr *place = check(n->operand, nullptr);
        if (place->type->kind == TK::error) return error_expr(n->span);
        if (auto it = bit_fields_.find(place); it != bit_fields_.end()) {
            D.error("S016", n->span, std::string("can't take the address of ") + (it->second.is_flag ? "a flag" : "a bit field of a packed struct") + ": it's a few bits of an integer");
            return error_expr(n->span);
        }
        if (unaligned_place(place)) {
            D.error("S016", n->span, "can't take the address of a field of a '@layout(.packed)' struct: it may be unaligned");
            return error_expr(n->span);
        }
        if (!is_place(place)) {
            D.error("S016", n->operand->span, "can't take the address of this value: only of variables, fields and elements");
            return error_expr(n->span);
        }
        return addr_of(place, n->span);
    }
    case Tok::bang: {
        hir::Expr *e = check(n->operand, llvm::isa_and_nonnull<VectorType>(expected) ? expected : T.bool_t());
        if (auto *vt = dyn_cast<VectorType>(e->type); vt && vt->elem->kind == TK::bool_) return P.make<hir::Unary>(vt, n->span, hir::UnOp::not_, e); // 掩码取反
        return P.make<hir::Unary>(T.bool_t(), n->span, hir::UnOp::not_, coerce(e, T.bool_t()));
    }
    case Tok::minus: case Tok::minus_percent: {
        hir::Expr *e = check(n->operand, expected && (expected->is_numeric() || isa<VectorType>(expected)) ? expected : nullptr);
        Type *t = e->type;
        if (t->kind == TK::error) return e;
        if (NamedType *nt = op_type(t, {"operator-"}); nt && n->op == Tok::minus) return op_unary("operator-", nt, e, n->span);
        if (auto *c = dyn_cast<hir::IntConst>(e); c && t->kind == TK::untyped_int) return P.make<hir::IntConst>(t, n->span, -c->value);
        if (auto *c = dyn_cast<hir::FloatConst>(e); c && t->kind == TK::untyped_float) return P.make<hir::FloatConst>(t, n->span, -c->value);
        bool wrap = n->op == Tok::minus_percent;
        if (auto *it = dyn_cast<IntType>(scalar_of(t))) { // 向量按分量取负
            if (!it->is_signed && !wrap) {
                D.error("S002", n->span, "can't negate an unsigned integer (" + type_name(t) + "); use '0 -% x' or convert with 'as'");
                return error_expr(n->span);
            }
            return P.make<hir::Unary>(t, n->span, wrap ? hir::UnOp::neg_wrap : hir::UnOp::neg, e);
        }
        if (scalar_of(t)->is_float() && !wrap) return P.make<hir::Unary>(t, n->span, hir::UnOp::neg, e);
        D.error("S002", n->span, "can't negate " + type_name(t));
        return error_expr(n->span);
    }
    case Tok::tilde: {
        hir::Expr *e = check(n->operand, expected && expected->is_int() ? expected : nullptr);
        if (e->type->kind == TK::untyped_int && expected && expected->is_int()) e = coerce(e, expected); // const m: u8 = ~0
        if (NamedType *nt = op_type(e->type, {"operator~"})) return op_unary("operator~", nt, e, n->span);
        if (auto *et = flags_enum(e->type)) { // ~a：只留定义了的位
            APInt all(et->tag->bits, 0);
            for (const EnumMember &m : et->members) all |= m.value;
            hir::Expr *inv = P.make<hir::Unary>(et, n->span, hir::UnOp::bnot, e);
            return P.make<hir::Binary>(et, n->span, hir::BinOp::band, inv, P.make<hir::IntConst>(et, n->span, all));
        }
        if (!scalar_of(e->type)->is_int()) {
            if (e->type->kind == TK::untyped_int) D.error("S006", n->span, "'~' on a literal needs a type: write '~(x as u8)'");
            else if (e->type->kind != TK::error) D.error("S002", n->span, "'~' needs an integer, found " + type_name(e->type));
            return error_expr(n->span);
        }
        return P.make<hir::Unary>(e->type, n->span, hir::UnOp::bnot, e);
    }
    default: unsupported(n->span, std::string("'") + tok_text(n->op) + "' isn't a prefix operator"); return error_expr(n->span);
    }
}

// 字面量那一类（按写法看）：数、字符、.{ … }、它们的负号 / 取反、分支全是它们的 if / switch
static bool literal_like(const Node *n) {
    switch (n->kind) {
    case NK::int_lit: case NK::float_lit: case NK::char_lit: case NK::anon_init: return true;
    case NK::unary: return literal_like(cast<Unary>(n)->operand);
    case NK::if_expr: {
        auto *i = cast<If>(n);
        return i->otherwise && literal_like(i->then) && literal_like(i->otherwise);
    }
    case NK::switch_expr:
        for (const Prong &p : cast<Switch>(n)->prongs)
            if (!p.body || !literal_like(p.body)) return false;
        return true;
    default: return false;
    }
}

hir::Expr *Checker::as_expr(const AsExpr *n) {
    Type *to = resolve_type(n->type);
    // 数和向量：目标类型当期望，字面量落在它上（1 as u64、.{ 1, 2 } as #Vector(2, f32)、(if (c) 1 else 0) as i64）；
    // 但 if / switch 的分支不全是字面量时不传：期望会变成对分支的要求（(if (e < 0) -e else e) as u64 的两边是 i32）
    bool numeric = to->is_numeric() || isa<VectorType>(to);
    bool branches = n->value->kind == NK::if_expr || n->value->kind == NK::switch_expr;
    hir::Expr *e = check(n->value, numeric && (!branches || literal_like(n->value)) ? to : nullptr);
    Type *from = e->type;
    if (to->kind == TK::error || from->kind == TK::error) return error_expr(n->span);
    if (from == to) return e;
    if (auto *it = dyn_cast<InterfaceType>(to)) return make_iface(e, it, n);
    if (auto *ps = packed_struct(from)) { // f as u8：整个当整数
        e = to_bits(e, T.int_t(ps->backing->bits, false));
        from = e->type;
        if (from == to) return e;
        if (!to->is_int()) {
            D.error("S002", n->span, "a packed struct converts to an integer, not " + type_name(to));
            return error_expr(n->span);
        }
    }
    if (auto *ps = packed_struct(to)) { // x as Flags
        if (!from->is_int() && from->kind != TK::untyped_int) {
            D.error("S002", n->span, "a packed struct converts from an integer, not " + type_name(from));
            return error_expr(n->span);
        }
        IntType *w = T.int_t(ps->backing->bits, false);
        hir::Expr *x = from == w ? e : from->kind == TK::untyped_int ? coerce(e, w) : P.make<hir::Cast>(w, n->span, hir::CastKind::int_resize, e, true);
        return P.make<hir::Cast>(to, n->span, hir::CastKind::reinterpret, x, false);
    }
    // 浮点常量转整数：编译期向 0 取整（同运行时的 fptosi），装不下报 S007
    if (from->kind == TK::untyped_float && to->is_int()) {
        double v = std::trunc(cast<hir::FloatConst>(e)->value);
        if (!(std::fabs(v) < 0x1p126)) {
            D.error("S007", n->span, "the constant doesn't fit in " + type_name(to));
            return error_expr(n->span);
        }
        bool exact = false;
        llvm::APSInt iv(hir::kConstBits, false);
        llvm::APFloat(v).convertToInteger(iv, llvm::APFloat::rmTowardZero, &exact);
        return coerce(P.make<hir::IntConst>(T.untyped_int(), n->span, iv), to);
    }
    // 整数 → 枚举：常量在编译期查是不是一个成员的值，别的 debug 档查
    if (auto *et = dyn_cast<EnumType>(to); et && (from->is_int() || from->kind == TK::untyped_int)) {
        if (auto v = const_int(e)) {
            unsigned bits = std::max(v->getBitWidth(), 128u) + 1;
            APInt w = widen(*v, from, bits);
            for (const EnumMember &m : et->members)
                if (widen(m.value, et, bits) == w) return P.make<hir::IntConst>(et, n->span, m.value);
            D.error("S007", n->value->span, llvm::toString(w, 10, true) + " is not a value of " + et->display);
            return error_expr(n->span);
        }
        return P.make<hir::Cast>(et, n->span, hir::CastKind::int_to_enum, e, true);
    }
    // 枚举 → 整数：就是它的标签
    if (auto *ef = dyn_cast<EnumType>(from); ef && to->is_int())
        return P.make<hir::Cast>(to, n->span, hir::CastKind::int_resize, e, !int_widens(ef->tag, cast<IntType>(to)));
    if (isa<VectorType>(from) || isa<VectorType>(to)) return vector_cast(e, to, n->span);
    if (from->is_untyped()) return coerce(e, to);
    auto *fi = dyn_cast<IntType>(from);
    auto *ti = dyn_cast<IntType>(to);
    if (fi && ti) return P.make<hir::Cast>(to, n->span, hir::CastKind::int_resize, e, !int_widens(fi, ti));
    if (fi && to->is_float()) return P.make<hir::Cast>(to, n->span, hir::CastKind::int_to_float, e, false);
    if (from->is_float() && ti) return P.make<hir::Cast>(to, n->span, hir::CastKind::float_to_int, e, false);
    if (from->is_float() && to->is_float()) return P.make<hir::Cast>(to, n->span, hir::CastKind::float_resize, e, false);
    if (from->kind == TK::bool_ && ti) return P.make<hir::Cast>(to, n->span, hir::CastKind::bool_to_int, e, false);
    if (auto *fp = dyn_cast<PointerType>(from))
        if (auto *tp = dyn_cast<PointerType>(to)) {
            if (fp->is_const && !tp->is_const) {
                D.error("S002", n->span, "'as' can't drop const from a pointer");
                return error_expr(n->span);
            }
            return P.make<hir::Cast>(to, n->span, hir::CastKind::ptr_cast, e, false);
        }
    // []T as [:0]T：调用方保证 ptr[len] 是 0（同 [*]T as [*:0]T；表示一样）
    if (auto *fs = dyn_cast<SliceType>(from))
        if (auto *ts = dyn_cast<SliceType>(to); ts && ts->elem == fs->elem && (ts->is_const || !fs->is_const))
            return P.make<hir::Cast>(to, n->span, hir::CastKind::slice_to_const, e, false);
    hir::Expr *c = coerce(e, to); // 隐式能转的（数组的指针 → 切片）也能写 as
    if (c->type == to) return c;
    return error_expr(n->span);
}

} // namespace bs::sema

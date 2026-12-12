// SIMD 的向量 #Vector(N, T) 和矩阵 #Matrix(R, C, T)（syntax.md 第 6.2、6.3 节）：类型、运算符（标量广播到每个分量、矩阵乘）、
// 比较（得到 bool 向量）、下标、as 转换和内建（#splat / #load / #store / #shuffle / #select / #reduce_* / #transpose / #identity）。
// 生成在 emit_ir：向量就是 LLVM 的 <N x T>；矩阵内存里是按列主序的数组、值是 <R*C x T>（同 clang 的 matrix_type）。
// 编译期不算（解释器碰到向量报 S028）
#include "sema/check/checker.h"

namespace bs::sema {

namespace {
// 分量最多 256 个（自己定的：再多编译慢、寄存器也装不下，SIMD 用不上；16×16 的矩阵正好）
constexpr u64 kMaxLanes = 256;
} // namespace

// #Vector(N, T) / #Matrix(R, C, T)：长度、行列是编译期的整数；分量是整数、浮点，向量还可以是 bool（比较得到的掩码）
Type *Checker::vector_type(const BuiltinCall *b) {
    bool matrix = b->name == "Matrix";
    size_t dims = matrix ? 2 : 1;
    if (b->args.size() != dims + 1) {
        D.error("S010", b->span, matrix ? "'#Matrix' takes rows, columns and the element type: '#Matrix(4, 4, f32)'"
                                        : "'#Vector' takes a length and the element type: '#Vector(8, f32)'");
        return T.error();
    }
    u64 n[2] = {1, 1};
    for (size_t i = 0; i < dims; i++) {
        if (W.opts.decls_only && !literal_only(b->args[i])) return T.error();
        auto v = const_int(ct_known(check(b->args[i], T.usize())));
        if (!v || v->isZero() || v->getActiveBits() > 16 || v->getZExtValue() > kMaxLanes) {
            const char *what = !matrix ? "length" : i == 0 ? "row count" : "column count";
            D.error("S007", b->args[i]->span, std::string("the ") + what + " of '#" + b->name.str() + "' is a constant from 1 to 256");
            return T.error();
        }
        n[i] = v->getZExtValue();
    }
    Type *elem = resolve_type(b->args[dims]);
    if (elem->kind == TK::error) return elem;
    if (!elem->is_int() && !elem->is_float() && (matrix || elem->kind != TK::bool_)) {
        D.error("S002", b->args[dims]->span, "'#" + b->name.str() + "' holds " + (matrix ? "integers or floats" : "integers, floats or bool") + ", found " + type_name(elem));
        return T.error();
    }
    if (n[0] * n[1] > kMaxLanes) {
        D.error("S007", b->span, "'#Matrix' holds at most 256 elements");
        return T.error();
    }
    return matrix ? T.vector(elem, (u32)(n[0] * n[1]), (u32)n[0]) : T.vector(elem, (u32)n[0]);
}

// 标量广播到每个分量：常量直接做成常量向量（全局变量的初值也能用），别的生成时是 insertelement + shufflevector
hir::Expr *Checker::splat(hir::Expr *x, VectorType *vt, Span s) {
    if (is_constant(x)) return P.make<hir::ArrayInit>(vt, s, std::vector<hir::Expr *>(vt->len, x));
    return P.make<hir::Intrinsic>(vt, s, hir::Intr::splat, std::vector<hir::Expr *>{x});
}

// 和向量一起算的另一边：同样的向量照旧，标量（含没写类型的字面量）落到分量的类型上再广播
hir::Expr *Checker::broadcast(hir::Expr *x, VectorType *vt) {
    if (x->type == vt || x->type->kind == TK::error) return x;
    if (isa<VectorType>(x->type)) {
        D.error("S002", x->span, "expected " + type_name(vt) + ", found " + type_name(x->type));
        return error_expr(x->span);
    }
    hir::Expr *c = coerce(x, vt->elem);
    if (c->type->kind == TK::error) return c;
    return splat(c, vt, x->span);
}

// 向量 / 矩阵的 + - * / % 回绕、饱和、位运算、移位：逐个分量算，另一边是标量时广播；
// 矩阵 × 矩阵、矩阵 × 向量、向量 × 矩阵是矩阵乘（别的组合逐个分量）
hir::Expr *Checker::vector_binary(hir::BinOp op, hir::Expr *a, hir::Expr *b, Span s, Span op_span) {
    if (a->type->kind == TK::error || b->type->kind == TK::error) return error_expr(s);
    auto *va = dyn_cast<VectorType>(a->type), *vb = dyn_cast<VectorType>(b->type);
    if (op == hir::BinOp::mul && va && vb && (va->is_matrix() || vb->is_matrix())) return mat_mul(a, b, s, op_span);
    if (op == hir::BinOp::shl || op == hir::BinOp::shr || op == hir::BinOp::shl_sat) {
        if (!va) {
            D.error("S002", op_span, "a scalar isn't shifted by a vector; broadcast it first: '#splat(" + type_name(vb) + ", x)'");
            return error_expr(s);
        }
        if (!arith_ok(op, va->elem, op_span)) return error_expr(s);
        // 位数：和左边的分量一样宽的无符号整数——标量（字面量编译期查不超过位宽）广播，或者同样长的无符号整数向量
        auto *et = cast<IntType>(va->elem);
        VectorType *at = T.vector(T.int_t(et->bits, false), va->len, va->rows);
        if (vb) {
            auto *bi = dyn_cast<IntType>(vb->elem);
            if (vb->len != va->len || !bi || bi->is_signed) {
                D.error("S002", b->span, "the shift amount of " + type_name(va) + " is an unsigned integer or a " + type_name(T.vector(at->elem, va->len)) + ", found " + type_name(vb));
                return error_expr(s);
            }
            if (vb != at) b = P.make<hir::Cast>(at, b->span, hir::CastKind::int_resize, b, false);
        } else {
            b = shift_amount(b, et, op == hir::BinOp::shl_sat);
            if (b->type->kind == TK::error) return error_expr(s);
            if (auto *c = dyn_cast<hir::IntConst>(b)) b = P.make<hir::IntConst>(at->elem, b->span, c->value.zextOrTrunc(et->bits));
            else if (b->type != at->elem) b = P.make<hir::Cast>(at->elem, b->span, hir::CastKind::int_resize, b, false);
            b = splat(b, at, b->span);
        }
        return P.make<hir::Binary>(va, s, op, a, b);
    }
    VectorType *vt = va ? va : vb;
    a = broadcast(a, vt);
    b = broadcast(b, vt);
    if (a->type->kind == TK::error || b->type->kind == TK::error) return error_expr(s);
    bool bits = op == hir::BinOp::band || op == hir::BinOp::bor || op == hir::BinOp::bxor;
    if (!(bits && vt->elem->kind == TK::bool_) && !arith_ok(op, vt->elem, op_span)) return error_expr(s);
    return P.make<hir::Binary>(vt, s, op, a, b);
}

// 矩阵乘：#Matrix(R, K) × #Matrix(K, C) → #Matrix(R, C)；矩阵 × #Vector(K)（当一列）→ #Vector(R)；#Vector(R)（当一行）× 矩阵 → #Vector(C)
hir::Expr *Checker::mat_mul(hir::Expr *a, hir::Expr *b, Span s, Span op_span) {
    auto *va = cast<VectorType>(a->type), *vb = cast<VectorType>(b->type);
    u32 ar = va->is_matrix() ? va->rows : 1, ak = va->is_matrix() ? va->cols() : va->len;
    u32 bk = vb->is_matrix() ? vb->rows : vb->len, bc = vb->is_matrix() ? vb->cols() : 1;
    if (va->elem != vb->elem || ak != bk) {
        std::string why = va->elem != vb->elem ? "the element types differ" : std::to_string(ak) + " columns against " + std::to_string(bk) + " rows";
        D.error("S002", op_span, "can't multiply " + type_name(va) + " by " + type_name(vb) + ": " + why);
        return error_expr(s);
    }
    Type *rt = va->is_matrix() && vb->is_matrix() ? T.vector(va->elem, ar * bc, ar) : T.vector(va->elem, va->is_matrix() ? ar : bc);
    return P.make<hir::Intrinsic>(rt, s, hir::Intr::mat_mul, std::vector<hir::Expr *>{a, b});
}

// 向量的比较：逐个分量比，得到同样长的 bool 向量（掩码：给 #select、#reduce_and / #reduce_or 用）；矩阵不比
hir::Expr *Checker::vector_compare(hir::CmpOp op, hir::Expr *a, hir::Expr *b, Span s, Span op_span) {
    if (a->type->kind == TK::error || b->type->kind == TK::error) return error_expr(s);
    auto *vt = dyn_cast<VectorType>(a->type);
    if (!vt) vt = cast<VectorType>(b->type);
    a = broadcast(a, vt);
    b = broadcast(b, vt);
    if (a->type->kind == TK::error || b->type->kind == TK::error) return error_expr(s);
    bool eq_ne = op == hir::CmpOp::eq || op == hir::CmpOp::ne;
    if (vt->is_matrix() || !(vt->elem->is_numeric() || (eq_ne && vt->elem->kind == TK::bool_))) {
        D.error("S002", op_span, "can't compare " + type_name(vt) + (vt->is_matrix() ? " (compare its elements, or convert it to a #Vector with 'as')" : ""));
        return error_expr(s);
    }
    return P.make<hir::Compare>(T.vector(T.bool_t(), vt->len), s, op, a, b);
}

// as：同样形状的向量之间逐个分量转（规则同标量的 as：整数变窄 debug 档查装不装得下、浮点转整数饱和）；
// [N]T 和 #Vector(N, T) 互转（按内存里的样子）；分量一样、个数一样的向量和矩阵互转（按列主序，表示一样）
hir::Expr *Checker::vector_cast(hir::Expr *e, Type *to, Span s) {
    Type *from = e->type;
    auto *vf = dyn_cast<VectorType>(from), *vt = dyn_cast<VectorType>(to);
    auto *af = dyn_cast<ArrayType>(from), *at = dyn_cast<ArrayType>(to);
    if ((vf && at && at->len == vf->len && at->elem == vf->elem) || (af && vt && af->len == vt->len && af->elem == vt->elem))
        return P.make<hir::Cast>(to, s, hir::CastKind::array_vector, e, false);
    if (vf && vt && vf->len == vt->len) {
        if (vf->elem == vt->elem) return P.make<hir::Cast>(to, s, hir::CastKind::reinterpret, e, false);
        if (vf->rows == vt->rows) {
            Type *fe = vf->elem, *te = vt->elem;
            auto *fi = dyn_cast<IntType>(fe), *ti = dyn_cast<IntType>(te);
            if (fi && ti) return P.make<hir::Cast>(to, s, hir::CastKind::int_resize, e, !int_widens(fi, ti));
            if (fi && te->is_float()) return P.make<hir::Cast>(to, s, hir::CastKind::int_to_float, e, false);
            if (fe->is_float() && ti) return P.make<hir::Cast>(to, s, hir::CastKind::float_to_int, e, false);
            if (fe->is_float() && te->is_float()) return P.make<hir::Cast>(to, s, hir::CastKind::float_resize, e, false);
            if (fe->kind == TK::bool_ && ti) return P.make<hir::Cast>(to, s, hir::CastKind::bool_to_int, e, false);
        }
    }
    std::string hint = vt && !vf && !af ? " (broadcast a scalar with '#splat(" + type_name(to) + ", x)')" : "";
    D.error("S002", s, "can't convert " + type_name(from) + " to " + type_name(to) + hint);
    return error_expr(s);
}

// v[i]：一个分量（取、改，底下是变量时能取地址）；矩阵 m[r, c]：第 r 行第 c 列，按列主序是第 c * R + r 个。
// 常量下标编译期查；运行时的 debug 档查（矩阵的行、列各查各的）
// v.x、v.xyz、v.wzyx（syntax.md 第 6.2 节，用户 2026-12-11 同意，同 HLSL / GLSL / Odin）：分量按 x y z w 编号；一个字母是那个分量
// （是位置，能赋值），几个字母是 shufflevector 出来的新向量（只读）。名字里有别的字母的不是分量：返回空，照旧报没有这个字段
hir::Expr *Checker::swizzle(hir::Expr *base, VectorType *vt, StringRef name, Span name_span, Span span) {
    if (name.empty() || name.size() > 4 || name.find_first_not_of("xyzw") != StringRef::npos) return nullptr;
    std::vector<hir::Expr *> idx;
    for (char c : name) {
        unsigned i = c == 'w' ? 3 : (unsigned)(c - 'x');
        if (i >= vt->len) {
            D.error("S012", name_span, "'" + std::string(1, c) + "' is lane " + std::to_string(i) + ", but " + type_name(vt) + " has " + std::to_string(vt->len) + " lanes");
            return error_expr(span);
        }
        idx.push_back(P.make<hir::IntConst>(T.int_t(32, false), name_span, APInt(32, i)));
    }
    if (idx.size() == 1) {
        u64 i = cast<hir::IntConst>(idx[0])->value.getZExtValue();
        return P.make<hir::IndexRef>(vt->elem, span, base, P.make<hir::IntConst>(T.usize(), name_span, APInt(64, i)), false);
    }
    size_t n = idx.size();
    std::vector<hir::Expr *> xs{base, P.make<hir::ArrayInit>(T.array(T.int_t(32, false), n), name_span, std::move(idx))};
    return P.make<hir::Intrinsic>(T.vector(vt->elem, (u32)n), span, hir::Intr::shuffle, std::move(xs));
}

// #where (m) { … } else { … }（syntax.md 第 6.2 节，用户 2026-12-11 定，同 Fortran 的 WHERE）：两个块都跑，块里给向量的赋值只写掩码
// 是 true（else 块里是 false）的分量，就是 v = #select(m, 新的, v)；套着的 #where 和外层的掩码与起来。块里只收给向量的赋值、
// 局部常量和套着的 #where（每个分量都在跑，控制流会把一部分分量甩下）
hir::Expr *Checker::where_mask(const BuiltinCall *b, Span s) {
    auto &args = b->args;
    if (args.size() < 2 || args.size() > 3 || !isa<Block>(args[1]) || (args.size() == 3 && !isa<Block>(args[2]))) {
        D.error("S002", s, "'#where' takes a mask and a block: '#where (x < 0) { y = -x; } else { y = x; }'");
        return error_expr(s);
    }
    hir::Expr *m = check(args[0], nullptr);
    if (m->type->kind == TK::error) return error_expr(s);
    auto *mt = dyn_cast<VectorType>(m->type);
    if (!mt || mt->is_matrix() || mt->elem->kind != TK::bool_) {
        D.error("S002", args[0]->span, "the mask of '#where' is a bool vector (a comparison of vectors), found " + type_name(m->type));
        return error_expr(s);
    }
    if (!masks_.empty() && masks_.back().vt->len != mt->len) {
        D.error("S002", args[0]->span, "a '#where' inside another works on the same lanes (" + std::to_string(masks_.back().vt->len) + "), found " + type_name(mt));
        return error_expr(s);
    }
    auto *pre = P.make<hir::Block>(s);
    auto local = [&](hir::Expr *e, const char *name) {
        hir::Local *l = hidden_local(name, mt, s, false);
        pre->stmts.push_back(P.make<hir::VarStmt>(s, l, e));
        return l;
    };
    auto ref = [&](hir::Local *l) { return (hir::Expr *)P.make<hir::LocalRef>(s, l); };
    auto with_outer = [&](hir::Expr *e) { return masks_.empty() ? e : P.make<hir::Binary>(mt, s, hir::BinOp::band, e, ref(masks_.back().mask)); };
    hir::Local *cond = local(m, "__where");
    for (size_t k = 1; k < args.size(); k++) {
        hir::Expr *mk = k == 1 ? ref(cond) : P.make<hir::Unary>(mt, s, hir::UnOp::not_, ref(cond));
        masks_.push_back({local(with_outer(mk), k == 1 ? "__where_then" : "__where_else"), mt});
        pre->stmts.push_back(block(cast<Block>(args[k])));
        masks_.pop_back();
    }
    return P.make<hir::StmtExpr>(T.void_t(), s, pre, P.make<hir::Undef>(T.void_t(), s));
}

hir::Expr *Checker::vector_index(hir::Expr *base, const Index *n) {
    auto *vt = cast<VectorType>(base->type);
    size_t want = vt->is_matrix() ? 2 : 1;
    if (1 + n->more.size() != want) {
        D.error("S002", n->span, vt->is_matrix() ? "a matrix takes a row and a column: 'm[r, c]'" : "a vector takes one index: 'v[i]'");
        return error_expr(n->span);
    }
    // 一个下标：常量查范围；运行时的包一层 bounds（debug 档查，值就是它自己）
    auto part = [&](const Node *node, u32 limit, const char *what) -> hir::Expr * {
        hir::Expr *i = usize_index(node);
        if (i->type->kind == TK::error) return i;
        if (auto v = const_int(i)) {
            if (v->uge(limit)) {
                D.error("S007", node->span, std::string(what) + " " + llvm::toString(*v, 10, false) + " is out of bounds for " + type_name(vt));
                return error_expr(node->span);
            }
            return i;
        }
        return P.make<hir::Intrinsic>(T.usize(), node->span, hir::Intr::bounds, std::vector<hir::Expr *>{i, P.make<hir::IntConst>(T.usize(), node->span, APInt(64, limit))});
    };
    if (!vt->is_matrix()) {
        hir::Expr *i = part(n->index, vt->len, "index");
        if (i->type->kind == TK::error) return error_expr(n->span);
        // 常量下标、四个分量以内：写成 v.x（S114，syntax.md 第 24 节的写法总表）
        if (auto v = const_int(i); v && v->ult(4) && vt->len <= 4) {
            std::string lane(1, "xyzw"[v->getZExtValue()]);
            if (Diag *d = style(n->span, "lane " + llvm::toString(*v, 10, false) + " of a vector is written 'v." + lane + "'"))
                d->fixes.push_back({"write '." + lane + "'", {{Span{n->span.file, n->base->span.end, n->span.end}, "." + lane}}});
        }
        return P.make<hir::IndexRef>(vt->elem, n->span, base, i, false);
    }
    hir::Expr *r = part(n->index, vt->rows, "row"), *c = part(n->more[0], vt->cols(), "column");
    if (r->type->kind == TK::error || c->type->kind == TK::error) return error_expr(n->span);
    hir::Expr *flat;
    auto rv = const_int(r), cv = const_int(c);
    if (rv && cv) {
        flat = P.make<hir::IntConst>(T.usize(), n->span, APInt(64, cv->getZExtValue() * vt->rows + rv->getZExtValue()));
    } else {
        hir::Expr *rows = P.make<hir::IntConst>(T.usize(), n->span, APInt(64, vt->rows));
        flat = P.make<hir::Binary>(T.usize(), n->span, hir::BinOp::add_wrap, P.make<hir::Binary>(T.usize(), n->span, hir::BinOp::mul_wrap, c, rows), r);
    }
    return P.make<hir::IndexRef>(vt->elem, n->span, base, flat, false);
}

// 向量的内建（syntax.md 第 6.2、6.3 节的表）；不是向量的内建返回空
hir::Expr *Checker::vector_builtin(const BuiltinCall *b) {
    StringRef name = b->name;
    llvm::ArrayRef<Node *> args = b->args;
    Span s = b->span;
    auto takes = [&](size_t lo, size_t hi) {
        if (args.size() >= lo && args.size() <= hi) return true;
        std::string n = lo == hi ? std::to_string(lo) : std::to_string(lo) + " or " + std::to_string(hi);
        D.error("S010", s, "'#" + name.str() + "' takes " + n + (hi == 1 ? " argument" : " arguments") + ", got " + std::to_string(args.size()));
        return false;
    };
    auto make = [&](Type *t, hir::Intr op, std::vector<hir::Expr *> xs) -> hir::Expr * { return P.make<hir::Intrinsic>(t, s, op, std::move(xs)); };
    // 类型实参：#Vector / #Matrix（matrix：-1 都行、0 只要向量、1 只要矩阵）
    auto vec_type = [&](const Node *n, int matrix) -> VectorType * {
        Type *t = resolve_type(n);
        auto *vt = dyn_cast<VectorType>(t);
        if (vt && (matrix < 0 || vt->is_matrix() == (matrix == 1))) return vt;
        if (t->kind != TK::error) D.error("S002", n->span, "'#" + name.str() + "' takes a " + (matrix == 1 ? "#Matrix" : matrix == 0 ? "#Vector" : "#Vector or #Matrix") + " type, found " + type_name(t));
        return nullptr;
    };
    auto vec_arg = [&](const Node *n, int matrix) -> hir::Expr * {
        hir::Expr *e = check(n, nullptr);
        if (e->type->kind == TK::error) return nullptr;
        auto *vt = dyn_cast<VectorType>(e->type);
        if (vt && (matrix < 0 || vt->is_matrix() == (matrix == 1))) return e;
        D.error("S002", n->span, "'#" + name.str() + "' takes a " + (matrix == 1 ? "#Matrix" : matrix == 0 ? "#Vector" : "#Vector or #Matrix") + ", found " + type_name(e->type));
        return nullptr;
    };
    if (name == "bitmask") { // #bitmask(m)：bool 向量（比较的结果）的每个分量一位，第 i 个分量是第 i 位（同 Zig 把 @Vector(N, bool) @bitCast 成 uN）
        if (!takes(1, 1)) return error_expr(s);
        hir::Expr *m = vec_arg(args[0], 0);
        if (!m) return error_expr(s);
        auto *mt = cast<VectorType>(m->type);
        if (mt->elem->kind != TK::bool_ || mt->is_matrix()) {
            D.error("S002", args[0]->span, "'#bitmask' takes a bool vector (a comparison of vectors), found " + type_name(mt));
            return error_expr(s);
        }
        return make(T.int_t(mt->len, false), hir::Intr::bitmask, {m});
    }
    if (name == "splat") { // #splat(V, x)：x 落到分量的类型上
        if (!takes(2, 2)) return error_expr(s);
        VectorType *vt = vec_type(args[0], -1);
        if (!vt) return error_expr(s);
        hir::Expr *x = expr(args[1], vt->elem);
        if (x->type->kind == TK::error) return error_expr(s);
        return splat(x, vt, s);
    }
    // 读写的内存：切片（[]T、*[N]T 也行，debug 档查长度够不够）或者 [*]T（不查）；_aligned 的按向量的对齐（debug 档查地址）
    auto memory = [&](const Node *n, Type *elem, bool write) -> hir::Expr * {
        hir::Expr *p = check(n, nullptr);
        if (p->type->kind == TK::error) return nullptr;
        if (auto *pt = dyn_cast<PointerType>(p->type); pt && pt->many && pt->elem == elem && (!write || !pt->is_const)) return p;
        hir::Expr *sl = coerce(p, T.slice(elem, !write));
        return sl->type->kind == TK::error ? nullptr : sl;
    };
    auto aligned = [&](bool a) { return P.make<hir::IntConst>(T.u8_t(), s, APInt(8, a ? 1 : 0)); };
    // 矩阵的 .{ .stride = n }：一列 R 个连着，列和列隔 n 个分量（n ≥ R；从行主序的、大缓冲里的子矩阵读写用）。编译期就知道的 n 现在查，不然 debug 档查
    auto stride = [&](const Node *opt, VectorType *vt, std::vector<hir::Expr *> &out) -> bool {
        const char *usage = "a matrix's '#load' / '#store' options are '.{ .stride = n }' (elements from one column to the next, at least the row count)";
        auto *ai = dyn_cast<AnonInit>(opt);
        if (!vt->is_matrix() || !ai || ai->items.size() != 1 || ai->items[0].name != "stride") {
            D.error("S010", opt->span, vt->is_matrix() ? usage : "only a #Matrix takes '#load' / '#store' options ('.{ .stride = n }')");
            return false;
        }
        hir::Expr *n = expr(ai->items[0].value, T.usize());
        if (n->type->kind == TK::error) return false;
        if (auto c = const_int(ct_known(n)); c && c->ult(vt->rows)) {
            D.error("S007", ai->items[0].value->span, "the stride " + llvm::toString(*c, 10, false) + " is shorter than a column (" + std::to_string(vt->rows) + " rows)");
            return false;
        }
        out.push_back(n);
        return true;
    };
    if (name == "load" || name == "load_aligned") { // #load(V, xs[i..])、#load(M, xs, .{ .stride = n })
        if (!takes(2, 3)) return error_expr(s);
        VectorType *vt = vec_type(args[0], -1);
        hir::Expr *src = vt ? memory(args[1], vt->elem, false) : nullptr;
        if (!src) return error_expr(s);
        std::vector<hir::Expr *> xs{src, aligned(name == "load_aligned")};
        if (args.size() == 3 && !stride(args[2], vt, xs)) return error_expr(s);
        return make(vt, hir::Intr::vec_load, std::move(xs));
    }
    if (name == "store" || name == "store_aligned") { // #store(ys[i..], v)、#store(ys, v, .{ .nontemporal = true })、#store(ys, m, .{ .stride = n })
        if (!takes(2, 3)) return error_expr(s);
        hir::Expr *v = vec_arg(args[1], -1);
        hir::Expr *dst = v ? memory(args[0], cast<VectorType>(v->type)->elem, true) : nullptr;
        if (!dst) return error_expr(s);
        auto *vt = cast<VectorType>(v->type);
        // 向量的选项 .{ .nontemporal = true }：非时序存储（!nontemporal，绕过缓存直接写内存：写了不马上读的大块，比如上传到 GPU 的缓冲）；
        // 标志放在 aligned 那个常量的第 1 位
        bool nontemporal = false;
        if (args.size() == 3 && !vt->is_matrix()) {
            auto *ai = dyn_cast<AnonInit>(args[2]);
            auto *b = ai && ai->items.size() == 1 && ai->items[0].name == "nontemporal" ? dyn_cast_or_null<BoolLit>(ai->items[0].value) : nullptr;
            if (!b) {
                D.error("S010", args[2]->span, "a vector's '#store' option is '.{ .nontemporal = true }' (a matrix takes '.{ .stride = n }')");
                return error_expr(s);
            }
            nontemporal = b->value;
        }
        hir::Expr *flags = aligned(name == "store_aligned");
        if (nontemporal) flags = P.make<hir::IntConst>(flags->type, flags->span, cast<hir::IntConst>(flags)->value | 2);
        std::vector<hir::Expr *> xs{dst, v, flags};
        if (args.size() == 3 && vt->is_matrix() && !stride(args[2], vt, xs)) return error_expr(s);
        return make(T.void_t(), hir::Intr::vec_store, std::move(xs));
    }
    // 带 mask 的读写、按下标散着读写（第七批）：mask 是 #Vector(N, bool)，是的分量才碰内存；读的时候不是的分量取补的值（不写是 0）。
    // 切片的 debug 档只查 mask 是的分量没越界（尾巴上不满一个向量的读写就是这么用的）；分量是 bool 的向量不收（内存里是字节）
    if (name == "masked_load" || name == "masked_store" || name == "gather" || name == "scatter") {
        bool load = name == "masked_load" || name == "gather", scattered = name == "gather" || name == "scatter";
        // 参数：masked_load(V, xs, mask[, 补]) / masked_store(ys, v, mask) / gather(V, xs, idx[, mask[, 补]]) / scatter(ys, idx, v[, mask])
        size_t lo = load ? 3 : 3, hi = name == "masked_load" ? 4 : name == "masked_store" ? 3 : name == "gather" ? 5 : 4;
        if (!takes(lo, hi)) return error_expr(s);
        VectorType *vt = nullptr;
        hir::Expr *val = nullptr;
        size_t mem_at = load ? 1 : 0;
        if (load) {
            vt = vec_type(args[0], 0);
        } else {
            val = vec_arg(args[scattered ? 2 : 1], 0);
            vt = val ? cast<VectorType>(val->type) : nullptr;
        }
        if (!vt) return error_expr(s);
        if (auto *it = dyn_cast<IntType>(vt->elem); vt->elem->kind == TK::bool_ || (it && it->bits % 8 != 0)) {
            D.error("S002", s, "'#" + name.str() + "' takes vectors of floats or whole-byte integers, found " + type_name(vt));
            return error_expr(s);
        }
        hir::Expr *mem = memory(args[mem_at], vt->elem, !load);
        if (!mem) return error_expr(s);
        hir::Expr *idx = nullptr;
        if (scattered) {
            idx = vec_arg(args[load ? 2 : 1], 0);
            if (!idx) return error_expr(s);
            auto *it = cast<VectorType>(idx->type);
            if (!it->elem->is_int() || it->len != vt->len) {
                D.error("S002", args[load ? 2 : 1]->span, "the indices of '#" + name.str() + "' are a #Vector(" + std::to_string(vt->len) + ", integer), found " + type_name(idx->type));
                return error_expr(s);
            }
        }
        size_t mask_at = name == "masked_load" ? 2 : name == "masked_store" ? 2 : name == "gather" ? 3 : 3;
        Type *mt = T.vector(T.bool_t(), vt->len);
        hir::Expr *mask = mask_at < args.size() ? expr(args[mask_at], mt) : splat(P.make<hir::BoolConst>(T.bool_t(), s, true), cast<VectorType>(mt), s);
        if (mask->type->kind == TK::error) return error_expr(s);
        if (!load) return scattered ? make(T.void_t(), hir::Intr::scatter, {mem, idx, val, mask}) : make(T.void_t(), hir::Intr::masked_store, {mem, val, mask});
        size_t fill_at = mask_at + 1;
        hir::Expr *fill = fill_at < args.size() ? expr(args[fill_at], vt) : zero_value(vt, s);
        if (fill->type->kind == TK::error) return error_expr(s);
        return scattered ? make(vt, hir::Intr::gather, {mem, idx, mask, fill}) : make(vt, hir::Intr::masked_load, {mem, mask, fill});
    }
    if (name == "shuffle") { // #shuffle(a, .{ 3, 2, 1, 0 }) / #shuffle(a, b, mask)：b 的分量接在 a 后面编号（同 LLVM 的 shufflevector）
        if (!takes(2, 3)) return error_expr(s);
        hir::Expr *a = vec_arg(args[0], 0);
        if (!a) return error_expr(s);
        auto *vt = cast<VectorType>(a->type);
        std::vector<hir::Expr *> xs{a};
        if (args.size() == 3) {
            hir::Expr *c = expr(args[1], vt);
            if (c->type->kind == TK::error) return error_expr(s);
            xs.push_back(c);
        }
        u64 limit = (u64)vt->len * (args.size() == 3 ? 2 : 1);
        const Node *mn = args.back();
        std::vector<hir::Expr *> idx;
        auto add = [&](hir::Expr *e, Span at) {
            auto v = const_int(ct_known(e));
            if (!v || v->uge(limit)) {
                D.error("S007", at, v ? "shuffle index " + llvm::toString(*v, 10, false) + " is out of range (0.." + std::to_string(limit - 1) + ")"
                                      : std::string("the indices of '#shuffle' are constants"));
                return false;
            }
            idx.push_back(P.make<hir::IntConst>(T.int_t(32, false), at, APInt(32, v->getZExtValue())));
            return true;
        };
        if (auto *ai = dyn_cast<AnonInit>(mn)) {
            for (const InitItem &it : ai->items)
                if (!add(check(it.value, T.int_t(32, false)), it.value->span)) return error_expr(s);
        } else {
            auto *arr = dyn_cast<hir::ArrayInit>(ct_known(check(mn, nullptr)));
            if (!arr) {
                D.error("S002", mn->span, "the mask of '#shuffle' is a constant list of indices: '.{ 3, 2, 1, 0 }'");
                return error_expr(s);
            }
            for (hir::Expr *e : arr->elems)
                if (!add(e, mn->span)) return error_expr(s);
        }
        if (idx.empty() || idx.size() > kMaxLanes) {
            D.error("S007", mn->span, "'#shuffle' picks 1 to 256 elements");
            return error_expr(s);
        }
        size_t n = idx.size();
        xs.push_back(P.make<hir::ArrayInit>(T.array(T.int_t(32, false), n), mn->span, std::move(idx)));
        return make(T.vector(vt->elem, (u32)n), hir::Intr::shuffle, std::move(xs));
    }
    if (name == "where") return where_mask(b, s);
    if (name == "select") { // #select(mask, a, b)：mask 为 true 的分量取 a 的，别的取 b 的（标量广播）
        if (!takes(3, 3)) return error_expr(s);
        hir::Expr *m = vec_arg(args[0], 0);
        if (!m) return error_expr(s);
        auto *mt = cast<VectorType>(m->type);
        if (mt->elem->kind != TK::bool_) {
            D.error("S002", args[0]->span, "the mask of '#select' is a bool vector (a comparison of vectors), found " + type_name(mt));
            return error_expr(s);
        }
        hir::Expr *x = check(args[1], nullptr), *y = check(args[2], nullptr);
        if (x->type->kind == TK::error || y->type->kind == TK::error) return error_expr(s);
        auto *vt = dyn_cast<VectorType>(x->type);
        if (!vt) vt = dyn_cast<VectorType>(y->type);
        if (!vt) { // 两边都是标量：照有类型的那边造向量
            Type *e = !x->type->is_untyped() ? x->type : !y->type->is_untyped() ? y->type : nullptr;
            if (!e) {
                D.error("S006", s, "give one of the literals a type before '#select': '" + source_text(args[1]->span) + " as f32'");
                return error_expr(s);
            }
            if (!e->is_int() && !e->is_float() && e->kind != TK::bool_) {
                D.error("S002", args[1]->span, "'#select' picks integers, floats or bool, found " + type_name(e));
                return error_expr(s);
            }
            vt = T.vector(e, mt->len);
        }
        if (vt->is_matrix() || vt->len != mt->len) {
            D.error("S002", s, "'#select' needs vectors as long as the mask (" + std::to_string(mt->len) + "), found " + type_name(vt));
            return error_expr(s);
        }
        x = broadcast(x, vt);
        y = broadcast(y, vt);
        if (x->type->kind == TK::error || y->type->kind == TK::error) return error_expr(s);
        return make(vt, hir::Intr::select, {m, x, y});
    }
    if (name.starts_with("reduce_")) { // 所有分量合成一个：add / mul / min / max（数），and / or / xor（整数、bool：全部、任一）
        static const std::pair<const char *, hir::Intr> ops[] = {{"reduce_add", hir::Intr::reduce_add}, {"reduce_mul", hir::Intr::reduce_mul},
                                                                 {"reduce_min", hir::Intr::reduce_min}, {"reduce_max", hir::Intr::reduce_max},
                                                                 {"reduce_and", hir::Intr::reduce_and}, {"reduce_or", hir::Intr::reduce_or},
                                                                 {"reduce_xor", hir::Intr::reduce_xor}};
        const auto *op = std::find_if(std::begin(ops), std::end(ops), [&](const auto &o) { return name == o.first; });
        if (op == std::end(ops)) return nullptr;
        if (!takes(1, 1)) return error_expr(s);
        hir::Expr *v = vec_arg(args[0], -1);
        if (!v) return error_expr(s);
        Type *e = cast<VectorType>(v->type)->elem;
        bool bits = op->second == hir::Intr::reduce_and || op->second == hir::Intr::reduce_or || op->second == hir::Intr::reduce_xor;
        if (bits ? !(e->is_int() || e->kind == TK::bool_) : !e->is_numeric()) {
            D.error("S002", args[0]->span, "'#" + name.str() + "' takes " + (bits ? "integer or bool" : "number") + " elements, found " + type_name(v->type));
            return error_expr(s);
        }
        return make(e, op->second, {v});
    }
    if (name == "transpose") { // #transpose(m)：R × C → C × R
        if (!takes(1, 1)) return error_expr(s);
        hir::Expr *m = vec_arg(args[0], 1);
        if (!m) return error_expr(s);
        auto *mt = cast<VectorType>(m->type);
        return make(T.vector(mt->elem, mt->len, mt->cols()), hir::Intr::transpose, {m});
    }
    if (name == "identity") { // #identity(M)：方阵的单位矩阵（常量）
        if (!takes(1, 1)) return error_expr(s);
        VectorType *mt = vec_type(args[0], 1);
        if (!mt) return error_expr(s);
        if (mt->rows != mt->cols()) {
            D.error("S002", args[0]->span, "'#identity' takes a square matrix, found " + type_name(mt));
            return error_expr(s);
        }
        std::vector<hir::Expr *> es;
        for (u32 c = 0; c < mt->cols(); c++)
            for (u32 r = 0; r < mt->rows; r++) {
                bool one = r == c;
                if (auto *it = dyn_cast<IntType>(mt->elem)) es.push_back(P.make<hir::IntConst>(it, s, APInt(it->bits, one ? 1 : 0)));
                else es.push_back(P.make<hir::FloatConst>(mt->elem, s, one ? 1.0 : 0.0));
            }
        return P.make<hir::ArrayInit>(mt, s, std::move(es));
    }
    return nullptr;
}

} // namespace bs::sema

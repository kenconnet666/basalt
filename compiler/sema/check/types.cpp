// 类型表达式、常量、隐式转换（coerce / unify）、能赋值能取地址的位置
#include "sema/check/checker.h"

namespace bs::sema {

// E!T 的类型（set 是空：!T，任何错误）：值的类型不能是 noreturn、错误联合、错误集
Type *Checker::error_union_type(const Node *set_node, const Node *payload) {
    ErrorSetType *set = T.any_error();
    if (set_node) {
        Type *s = resolve_type(set_node);
        if (auto *es = dyn_cast<ErrorSetType>(s)) set = es;
        else if (s->kind != TK::error) D.error("S002", set_node->span, "'E!T' needs an error set before '!', found " + type_name(s));
    }
    Type *p = resolve_type(payload);
    if (p->kind == TK::error) return p;
    if (p->kind == TK::noreturn || isa<ErrorUnionType>(p) || isa<ErrorSetType>(p)) {
        D.error("S002", payload->span, "'!" + type_name(p) + "' isn't a type: an error union carries a value (or void)");
        return T.error();
    }
    return T.error_union(set, p);
}

Type *Checker::resolve_type(const Node *n) {
    if (!n) return T.error();
    switch (n->kind) {
    case NK::ident: {
        StringRef name = cast<Ident>(n)->name;
        if (probing(name)) probe_names(true); // x: 探针
        if (find_local(name)) return value_type(n); // inline for 的捕获、类型函数里的 type 变量
        if (Binding *b = bound(name)) { // 泛型实例里的 T
            if (b->type) {
                index_binding(n->span, name, *b);
                return b->type;
            }
            D.error("S018", n->span, "'" + name + "' is a compile-time value, not a type");
            return T.error();
        }
        if (Type *b = T.builtin(name)) return b;
        if (Symbol *m = member_here(name); m && m->kind == Symbol::Kind::type) { // const Item = T;
            index_type(n->span, m);
            return m->type;
        }
        if (Symbol *s = lookup_symbol(name, n->span)) {
            if (s->kind == Symbol::Kind::global) resolve(*s); // 可能是类型的别名
            if (s->kind == Symbol::Kind::type) {
                resolve(*s);
                if (s->type) deprecated_use(deprecated_decl(s->type), name, n->span);
                index_type(n->span, s);
                return s->type ? s->type : T.error();
            }
            if (s->kind == Symbol::Kind::alias) return T.error(); // 指不到的 import（报过了）
            if (s->kind == Symbol::Kind::ctor) {
                D.error("S026", n->span, "'" + name + "' is generic: give its parameters, e.g. '" + name + "(…)'");
                return T.error();
            }
            D.error("S018", n->span, "'" + name + "' is not a type");
            return T.error();
        }
        D.error("S001", n->span, "unknown type '" + name + "'");
        return T.error();
    }
    case NK::infer_type: {
        if (Binding *b = bound(cast<InferTypeExpr>(n)->name); b && b->type) {
            StringRef name = cast<InferTypeExpr>(n)->name;
            index_binding(Span{n->span.file, n->span.end - (u32)name.size(), n->span.end}, name, *b); // $T 的 T
            return b->type;
        }
        D.error("S026", n->span, "'$" + cast<InferTypeExpr>(n)->name + "' only goes in a generic function's parameter types");
        return T.error();
    }
    case NK::call: { // List(u32)：类型构造器的实例
        auto *c = cast<Call>(n);
        if (Symbol *s = ctor_symbol(c->callee)) return instantiate_type(*s, c->args, n->span);
        if (Symbol *s = type_fn_symbol(c->callee)) // Partial(Style)：类型函数（只解析声明时不跑）
            return W.opts.decls_only ? T.error() : type_of_value(generic_call(*s, c, {}), n->span);
        D.error("S018", n->span, "a type was expected here");
        return T.error();
    }
    case NK::builtin_call: {
        auto *b = cast<BuiltinCall>(n);
        if (b->args.empty() && b->name == "StructField") return struct_field_type();
        if (b->args.empty() && b->name == "EnumField") return T.enum_field_t();
        if (b->name == "TypeOf") return type_of_expr(b); // var y: #TypeOf(x) = …
        if (b->name == "Vector" || b->name == "Matrix") return vector_type(b);
        return value_type(n);
    }
    case NK::self_type:
        if (self_type_) return self_type_; // 接口的签名、默认实现里：具体的类型
        if (cur_struct_) return cur_struct_;
        D.error("S018", n->span, "'Self' is only valid inside a struct");
        return T.error();
    case NK::ptr_type: {
        auto *p = cast<PtrTypeExpr>(n);
        if (auto *ft = dyn_cast<FnTypeExpr>(p->elem); ft && !ft->closure) return T.pointer(fn_sig(ft), false, false); // *fn (A) R：C 的函数指针
        return T.pointer(resolve_type(p->elem), p->is_const, p->many, p->zero_end);
    }
    case NK::fn_type: {
        auto *ft = cast<FnTypeExpr>(n);
        if (!ft->closure) {
            D.error("S018", n->span, "a function type is written '*fn (…) R' (a C function pointer) or 'Fn(…) R' (a function with its context)");
            return T.error();
        }
        if (StringRef(source_text(Span{n->span.file, n->span.begin, n->span.begin + 2})) == "Fn")
            index_builtin(Span{n->span.file, n->span.begin, n->span.begin + 2}, "Fn(…) R: a function with its context (a lambda, a method bound to a value, a named function)", SymbolKind::type);
        return T.closure(fn_sig(ft));
    }
    case NK::slice_type: {
        auto *s = cast<SliceTypeExpr>(n);
        return T.slice(resolve_type(s->elem), s->is_const, s->zero_end);
    }
    case NK::array_type: {
        auto *a = cast<ArrayTypeExpr>(n);
        Type *elem = resolve_type(a->elem);
        if (auto *id = dyn_cast<Ident>(a->len); id && id->name == "_") {
            D.error("S002", a->len->span, "'[_]T' takes its length from an array literal: write '[_]T{ … }', or give the length");
            return T.error();
        }
        if (W.opts.decls_only && !literal_only(a->len)) return T.error();
        hir::Expr *len = expr(a->len, T.usize());
        std::optional<APInt> v = const_int(len);
        if (!v && len->type->kind != TK::error && !calls_function(len))
            if (hir::Expr *folded = fold(len, a->len->span)) v = const_int(folded); // [m]u8：m 是常量算出来的
        if (!v) {
            D.error("S019", a->len->span, "an array length must be a compile-time constant");
            return T.error();
        }
        return T.array(elem, v->getZExtValue());
    }
    case NK::optional_type: {
        Type *e = resolve_type(cast<OptionalTypeExpr>(n)->elem);
        if (e->kind == TK::error) return e;
        if (e->kind == TK::void_ || e->kind == TK::noreturn) {
            D.error("S002", n->span, "'?" + type_name(e) + "' isn't a type: an optional needs a value type");
            return T.error();
        }
        return T.optional(e);
    }
    case NK::container_type:
        D.error("S005", n->span, "an anonymous struct type is only allowed as a function's return type (or a union variant's payload); declare it: 'const Name = struct { … };'");
        return T.error();
    case NK::distinct_type: D.error("S005", n->span, "'distinct' declares a type: write 'const Name = distinct T;'"); return T.error();
    case NK::error_set_type: {
        auto *es = cast<ErrorSetExpr>(n);
        std::string display = "error{";
        for (size_t i = 0; i < es->names.size(); i++) display += (i ? ", " : "") + es->names[i].str();
        return error_set(es, display + "}");
    }
    case NK::error_union_type: { // E!T；!T 是"任何错误"
        auto *u = cast<ErrorUnionTypeExpr>(n);
        return error_union_type(u->set, u->payload);
    }
    case NK::unary: // 表达式位置上的 !T（类型实参 co.Task(!u32)）：解析成了逻辑非，这里要的是类型
        if (auto *u = cast<Unary>(n); u->op == Tok::bang) return error_union_type(nullptr, u->operand);
        return value_type(n);
    case NK::unsupported: unsupported(n->span, cast<Unsupported>(n)->what); return T.error();
    case NK::error_node: return T.error();
    case NK::field: {
        // geo.Vec2：别的模块 pub 的类型；Pool(u8).Item：类型里的类型别名
        auto *f = cast<Field>(n);
        if (is_builtin_module(f->base)) { // builtin.Src
            index_builtin(f->base->span, "module builtin", SymbolKind::module);
            if (Type *t = builtin_type(f->name)) {
                index_builtin(f->name_span, "type builtin." + f->name.str(), SymbolKind::type);
                return t;
            }
            D.error("S018", n->span, "builtin has no type '" + f->name + "' (it has Src, Os, Mode)");
            return T.error();
        }
        if (Symbol *m = module_named(f->base)) {
            if (probing(f->name)) probe_module(*m), W.opts.probe->types_only = true; // x: geo.探针
            Symbol *s = module_member(*m, f->base, f->name, f->name_span);
            if (!s) return T.error();
            if (s->kind == Symbol::Kind::type && s->type) {
                index_type(f->name_span, s);
                return s->type;
            }
            if (s->kind == Symbol::Kind::ctor) {
                D.error("S026", n->span, "'" + f->name + "' is generic: give its parameters, e.g. '" + f->name + "(…)'");
                return T.error();
            }
            D.error("S018", n->span, "'" + f->name + "' is not a type");
            return T.error();
        }
        if (Type *bt = as_type_name(f->base)) {
            auto *nt = dyn_cast<NamedType>(bt);
            if (Symbol *m = nt ? type_member(nt, f->name) : nullptr; m && m->kind == Symbol::Kind::type) {
                index_type(f->name_span, m);
                return m->type;
            }
            if (bt->kind != TK::error) D.error("S018", n->span, "'" + type_name(bt) + "' has no type named '" + f->name + "'");
            return T.error();
        }
        return value_type(n); // f.type：编译期的类型值
    }
    default: D.error("S018", n->span, "a type was expected here"); return T.error();
    }
}

bool Checker::is_constant(const hir::Expr *e) {
    switch (e->kind) {
    case hir::EK::int_const: case hir::EK::float_const: case hir::EK::bool_const: case hir::EK::str_const: case hir::EK::undef: case hir::EK::type_value: return true;
    case hir::EK::struct_init:
        for (auto *f : cast<hir::StructInit>(e)->fields)
            if (!is_constant(f)) return false;
        return true;
    case hir::EK::array_init:
        for (auto *f : cast<hir::ArrayInit>(e)->elems)
            if (!is_constant(f)) return false;
        return true;
    case hir::EK::union_init: {
        auto *u = cast<hir::UnionInit>(e);
        return !u->payload || is_constant(u->payload);
    }
    case hir::EK::opt_none: case hir::EK::error_const: return true;
    case hir::EK::fn_ref: return true; // 函数的地址链接时就定了（全局的 *fn 分派表）
    case hir::EK::const_slice: return is_constant(cast<hir::ConstSlice>(e)->array);
    case hir::EK::opt_wrap: return is_constant(cast<hir::OptWrap>(e)->value);
    case hir::EK::cast: {
        auto *c = cast<hir::Cast>(e);
        if (c->cast == hir::CastKind::int_resize) return c->value->kind == hir::EK::int_const;
        // "…" 当 [*:0]const u8 / [:0]const u8：字面量的地址链接时就定了（同 C 的 static const char *p = "…";）
        if (c->cast == hir::CastKind::slice_ptr || c->cast == hir::CastKind::slice_to_const) return c->value->kind == hir::EK::str_const;
        return false;
    }
    default: return false;
    }
}

std::optional<APInt> Checker::const_int(const hir::Expr *e) {
    if (auto *c = dyn_cast<hir::IntConst>(e)) return c->value;
    if (auto *g = dyn_cast<hir::GlobalRef>(e))
        if (!g->global->is_mut && g->global->init) return const_int(g->global->init);
    if (auto *c = dyn_cast<hir::Cast>(e))
        if (c->cast == hir::CastKind::int_resize) {
            if (auto v = const_int(c->value)) {
                auto *it = cast<IntType>(c->type);
                return it->is_signed ? v->sextOrTrunc(it->bits) : v->zextOrTrunc(it->bits);
            }
        }
    return std::nullopt;
}

// 没落地的整数常量是 kConstBits 位有符号的（比最宽的类型 u128 / i128 宽）：类型的范围也扩到这么宽再比
APInt Checker::min_of(const IntType *t) {
    return t->is_signed ? APInt::getSignedMinValue(t->bits).sext(hir::kConstBits) : APInt(hir::kConstBits, 0);
}

APInt Checker::max_of(const IntType *t) {
    return t->is_signed ? APInt::getSignedMaxValue(t->bits).sext(hir::kConstBits) : APInt::getMaxValue(t->bits).zext(hir::kConstBits);
}

bool Checker::fits(const APInt &c, const IntType *t) {
    APInt v = c.getBitWidth() < hir::kConstBits ? c.sext(hir::kConstBits) : c;
    return v.sge(min_of(t)) && v.sle(max_of(t));
}

// 不丢信息的整数加宽（syntax.md 第 2.2 节）：同符号变宽；无符号到更宽的有符号
bool Checker::int_widens(const IntType *from, const IntType *to) {
    if (from->is_signed == to->is_signed) return to->bits >= from->bits;
    return !from->is_signed && to->is_signed && to->bits > from->bits;
}

// 整数到浮点不丢精度：数值的位数放得进尾数（f32 24 位、f64 53 位）
bool Checker::int_fits_float(const IntType *from, const FloatType *to) {
    unsigned magnitude = from->is_signed ? from->bits - 1u : from->bits;
    return magnitude <= (to->bits == 32 ? 24u : 53u);
}

// 指针 / 切片之间不用写 as 的转换（表示一样）：元素一样，只能加 const、只能去掉结束符（[*:0]T → [*]T、[:0]T → []T；反过来要自己保证，写 as）
static bool ptr_ok(const PointerType *from, const PointerType *to) {
    return from->elem == to->elem && from->many == to->many && (to->is_const || !from->is_const) && (from->zero_end || !to->zero_end);
}

static bool slice_ok(const SliceType *from, const SliceType *to) {
    return from->elem == to->elem && (to->is_const || !from->is_const) && (from->zero_end || !to->zero_end);
}

// 只差 const（[]u8 → []const u8、*T → *const T）、表示一样：包在 ?、E! 里面也能直接转
static bool const_only(Type *from, Type *to) {
    if (auto *sa = dyn_cast<SliceType>(from))
        if (auto *sb = dyn_cast<SliceType>(to)) return slice_ok(sa, sb);
    if (auto *pa = dyn_cast<PointerType>(from))
        if (auto *pb = dyn_cast<PointerType>(to)) return ptr_ok(pa, pb);
    return false;
}

hir::Expr *Checker::coerce(hir::Expr *e, Type *to) {
    if (!to || e->type == to || to->kind == TK::error || e->type->kind == TK::error) return e;
    if (to->kind == TK::anyval) return e; // #StructField 的 .default：什么值都行（造类型时落到字段的类型上）
    Type *from = e->type;
    if (from->kind == TK::noreturn) return e;
    if ((from->distinct || to->distinct) && !from->is_untyped()) { // distinct 类型不和别的混（字面量能落上去）
        D.error("S002", e->span, "expected " + type_name(to) + ", found " + type_name(from) + ": a distinct type doesn't mix with others (convert with 'as')");
        return P.make<hir::Undef>(T.error(), e->span);
    }
    if (auto *ts = dyn_cast<ErrorSetType>(to); ts && isa<ErrorSetType>(from)) {
        // 错误集 → 装得下它的错误集
        auto *fs = cast<ErrorSetType>(from);
        if (fs->subset_of(ts)) return P.make<hir::Cast>(to, e->span, hir::CastKind::error_set, e, false);
        std::string missing;
        unsigned n = 0;
        for (const std::string &nm : fs->names)
            if (!ts->has(nm)) missing += (n++ ? ", " : "") + std::string("error.") + nm;
        if (fs->any) missing = "any error", n = 1;
        D.error("S002", e->span, missing + (n == 1 ? " is" : " are") + " not in " + type_name(to));
        return P.make<hir::Undef>(T.error(), e->span);
    }
    if (auto *tu = dyn_cast<ErrorUnionType>(to)) {
        if (auto *fu = dyn_cast<ErrorUnionType>(from)) {
            // E1!T → E2!T：值一样、错误装得下；值只差一个 const 的（E![]u8 → E![]const u8、E!*T → E!*const T）表示一样，也行
            if (fu->payload == tu->payload || const_only(fu->payload, tu->payload)) {
                hir::Expr *c = coerce(P.make<hir::Undef>(fu->set, e->span), tu->set); // 只为了照错误集的说法报
                if (c->type->kind == TK::error) return c;
                return P.make<hir::Cast>(to, e->span, hir::CastKind::error_set, e, false);
            }
            D.error("S002", e->span, "expected " + type_name(to) + ", found " + type_name(from));
            return P.make<hir::Undef>(T.error(), e->span);
        }
        if (isa<ErrorSetType>(from)) { // return error.x
            hir::Expr *c = coerce(e, tu->set);
            if (c->type->kind == TK::error) return c;
            return P.make<hir::ErrWrapErr>(to, e->span, c);
        }
        hir::Expr *inner = coerce(e, tu->payload); // T → E!T
        if (inner->type->kind == TK::error) return inner;
        return P.make<hir::ErrWrapOk>(to, e->span, inner);
    }
    if (auto *ot = dyn_cast<OptionalType>(to)) {
        if (auto *fo = dyn_cast<OptionalType>(from)) {
            // ?*T → ?*const T、?[]u8 → ?[]const u8（表示一样）
            if (const_only(fo->elem, ot->elem)) return P.make<hir::Cast>(to, e->span, hir::CastKind::slice_to_const, e, false);
            D.error("S002", e->span, "expected " + type_name(to) + ", found " + type_name(from));
            return P.make<hir::Undef>(T.error(), e->span);
        }
        hir::Expr *inner = coerce(e, ot->elem); // T → ?T：先落到 T 上再包
        if (inner->type->kind == TK::error) return inner;
        return P.make<hir::OptWrap>(to, e->span, inner);
    }
    // "…" 给 [*]const u8 / [*:0]const u8 / [:0]const u8：字面量本来就以 0 结尾（syntax.md 第 17.2 节）
    if (auto *tp = dyn_cast<PointerType>(to); tp && tp->many && tp->is_const && tp->elem == T.u8_t() && isa<hir::StrConst>(e))
        return P.make<hir::Cast>(to, e->span, hir::CastKind::slice_ptr, e, false);
    if (auto *ts = dyn_cast<SliceType>(to); ts && ts->zero_end && ts->is_const && ts->elem == T.u8_t() && isa<hir::StrConst>(e))
        return P.make<hir::Cast>(to, e->span, hir::CastKind::slice_to_const, e, false);
    if (from->kind == TK::untyped_int) {
        APInt v = cast<hir::IntConst>(e)->value;
        if (auto *it = dyn_cast<IntType>(to)) {
            if (!fits(v, it)) {
                D.error("S007", e->span, "the constant " + llvm::toString(v, 10, true) + " doesn't fit in " + type_name(to));
                return P.make<hir::IntConst>(T.error(), e->span, v);
            }
            return P.make<hir::IntConst>(to, e->span, v.sextOrTrunc(it->bits));
        }
        if (auto *ft = dyn_cast<FloatType>(to)) return P.make<hir::FloatConst>(ft, e->span, (double)v.getSExtValue());
    }
    if (from->kind == TK::untyped_float) {
        if (auto *ft = dyn_cast<FloatType>(to)) return P.make<hir::FloatConst>(ft, e->span, cast<hir::FloatConst>(e)->value);
    }
    if (auto *fi = dyn_cast<IntType>(from)) {
        if (auto *ti = dyn_cast<IntType>(to); ti && int_widens(fi, ti))
            return P.make<hir::Cast>(to, e->span, hir::CastKind::int_resize, e, false);
        if (auto *tf = dyn_cast<FloatType>(to); tf && int_fits_float(fi, tf))
            return P.make<hir::Cast>(to, e->span, hir::CastKind::int_to_float, e, false);
    }
    if (auto *ff = dyn_cast<FloatType>(from))
        if (auto *tf = dyn_cast<FloatType>(to); tf && tf->bits > ff->bits)
            return P.make<hir::Cast>(to, e->span, hir::CastKind::float_resize, e, false);
    if (auto *fp = dyn_cast<PointerType>(from)) {
        // *[N]T → [*]T / [*]const T：指向数组的指针当成指向一串的（交给 C 的缓冲区）
        if (auto *tp = dyn_cast<PointerType>(to); tp && tp->many && !fp->many)
            if (auto *arr = dyn_cast<ArrayType>(fp->elem); arr && arr->elem == tp->elem && (tp->is_const || !fp->is_const))
                return P.make<hir::Cast>(to, e->span, hir::CastKind::ptr_cast, e, false);
        // *T → *const T、[*:0]T → [*]T（表示一样）
        if (auto *tp = dyn_cast<PointerType>(to); tp && ptr_ok(fp, tp)) return P.make<hir::Cast>(to, e->span, hir::CastKind::slice_to_const, e, false);
        // 任何单个的指针 → *anyopaque（同 C 的 void *；只能加 const，回去要写 as）
        if (auto *tp = dyn_cast<PointerType>(to); tp && !tp->many && !fp->many && tp->elem == T.anyopaque() && (tp->is_const || !fp->is_const) && !isa<FnType>(fp->elem))
            return P.make<hir::Cast>(to, e->span, hir::CastKind::ptr_cast, e, false);
        // *[N]T → []T / []const T
        if (auto *ts = dyn_cast<SliceType>(to); ts && !fp->many)
            if (auto *arr = dyn_cast<ArrayType>(fp->elem); arr && arr->elem == ts->elem && (ts->is_const || !fp->is_const))
                return P.make<hir::Cast>(to, e->span, hir::CastKind::array_ptr_to_slice, e, false);
    }
    if (auto *fs = dyn_cast<SliceType>(from)) // []T → []const T、[:0]T → []T
        if (auto *ts = dyn_cast<SliceType>(to); ts && slice_ok(fs, ts)) return P.make<hir::Cast>(to, e->span, hir::CastKind::slice_to_const, e, false);
    std::string hint;
    if (from->is_int() && to->is_int()) hint = " (narrowing or changing the sign needs 'as')";
    else if (from->is_numeric() && to->is_numeric()) hint = " (convert with 'as')";
    D.error("S002", e->span, "expected " + type_name(to) + ", found " + type_name(from) + hint);
    return P.make<hir::Undef>(T.error(), e->span);
}

// 二元运算两边落到同一个类型上（字面量跟着另一边；同符号的窄的加宽）
bool Checker::unify(hir::Expr *&a, hir::Expr *&b, Span op_span) {
    Type *ta = a->type, *tb = b->type;
    if (ta->kind == TK::error || tb->kind == TK::error) return false;
    if (ta == tb) return true;
    if (ta->kind == TK::noreturn || tb->kind == TK::noreturn) return true; // 走不到后面的一边不给值：类型是另一边的（unified_type）
    if ((ta->distinct || tb->distinct) && !ta->is_untyped() && !tb->is_untyped()) {
        D.error("S002", op_span, "this mixes " + type_name(ta) + " and " + type_name(tb) + " (a distinct type doesn't mix with others; convert one with 'as')");
        return false;
    }
    if (auto *sa = dyn_cast<ErrorSetType>(ta), *sb = dyn_cast<ErrorSetType>(tb); sa && sb) {
        // e == error.x：小的落到大的上（不在里面的由 coerce 报）
        if (sa->subset_of(sb) && !sb->subset_of(sa)) a = coerce(a, tb);
        else b = coerce(b, ta);
        return a->type->kind != TK::error && b->type->kind != TK::error;
    }
    if (ta->is_untyped() && tb->is_untyped()) {
        if (ta->kind == TK::untyped_int) a = P.make<hir::FloatConst>(T.untyped_float(), a->span, (double)cast<hir::IntConst>(a)->value.getSExtValue());
        else b = P.make<hir::FloatConst>(T.untyped_float(), b->span, (double)cast<hir::IntConst>(b)->value.getSExtValue());
        return true;
    }
    if (ta->is_untyped()) {
        a = coerce(a, tb);
        return a->type->kind != TK::error;
    }
    if (tb->is_untyped()) {
        b = coerce(b, ta);
        return b->type->kind != TK::error;
    }
    if (auto *sa = dyn_cast<SliceType>(ta), *sb = dyn_cast<SliceType>(tb); sa && sb && sa->elem == sb->elem) {
        // []u8 和 []const u8：落到 const 的上
        if (sa->is_const) b = coerce(b, ta);
        else a = coerce(a, tb);
        return true;
    }
    if (auto *pa = dyn_cast<PointerType>(ta), *pb = dyn_cast<PointerType>(tb);
        pa && pb && pa->elem == pb->elem && pa->many == pb->many && pa->is_const != pb->is_const) {
        // *T 和 *const T（[*]u8 和 [*]const u8……）：同切片，落到 const 的上（[*:0] 的那边转得过去就转）
        if (pa->is_const) b = coerce(b, ta);
        else a = coerce(a, tb);
        return a->type->kind != TK::error && b->type->kind != TK::error;
    }
    // 切片和指向数组的指针（word == &buf）：指针转成切片（同传参）
    auto array_ptr_of = [](Type *p, SliceType *s) {
        auto *pt = dyn_cast<PointerType>(p);
        auto *at = pt && !pt->many ? dyn_cast<ArrayType>(pt->elem) : nullptr;
        return at && at->elem == s->elem;
    };
    if (auto *sa = dyn_cast<SliceType>(ta); sa && array_ptr_of(tb, sa)) {
        b = coerce(b, ta);
        return b->type->kind != TK::error;
    }
    if (auto *sb = dyn_cast<SliceType>(tb); sb && array_ptr_of(ta, sb)) {
        a = coerce(a, tb);
        return a->type->kind != TK::error;
    }
    auto *ia = dyn_cast<IntType>(ta), *ib = dyn_cast<IntType>(tb);
    if (ia && ib) {
        if (ia->is_signed != ib->is_signed) {
            D.error("S008", op_span, "signed and unsigned integers don't mix (" + type_name(ta) + " and " + type_name(tb) + "); convert one side with 'as'");
            return false;
        }
        if (ia->bits >= ib->bits) b = coerce(b, ta);
        else a = coerce(a, tb);
        return true;
    }
    auto *fa = dyn_cast<FloatType>(ta), *fb = dyn_cast<FloatType>(tb);
    if (fa && fb) {
        if (fa->bits >= fb->bits) b = coerce(b, ta);
        else a = coerce(a, tb);
        return true;
    }
    D.error("S002", op_span, "the two sides have different types: " + type_name(ta) + " and " + type_name(tb));
    return false;
}

// 两边 unify 过以后的类型：一边走不到后面（noreturn）时是另一边的
Type *Checker::unified_type(const hir::Expr *a, const hir::Expr *b) { return a->type->kind == TK::noreturn ? b->type : a->type; }

bool Checker::is_place(const hir::Expr *e) {
    switch (e->kind) {
    case hir::EK::local: case hir::EK::global: case hir::EK::deref: return true;
    case hir::EK::field: return is_place(cast<hir::FieldRef>(e)->base);
    case hir::EK::payload: return is_place(cast<hir::PayloadRef>(e)->base);
    case hir::EK::opt_value: {
        auto *ov = cast<hir::OptValue>(e);
        return !cast<OptionalType>(ov->opt->type)->is_pointer() && is_place(ov->opt);
    }
    case hir::EK::index: {
        auto *i = cast<hir::IndexRef>(e);
        return !elems_inline(i->base->type) || is_place(i->base);
    }
    default: return false;
    }
}

bool Checker::is_mutable(const hir::Expr *e) {
    switch (e->kind) {
    case hir::EK::local: return cast<hir::LocalRef>(e)->local->is_mut;
    case hir::EK::global: return cast<hir::GlobalRef>(e)->global->is_mut;
    case hir::EK::deref: return !cast<PointerType>(cast<hir::Deref>(e)->ptr->type)->is_const;
    case hir::EK::field: return is_mutable(cast<hir::FieldRef>(e)->base);
    case hir::EK::payload: return is_mutable(cast<hir::PayloadRef>(e)->base);
    case hir::EK::opt_value: return is_mutable(cast<hir::OptValue>(e)->opt);
    case hir::EK::index: {
        auto *i = cast<hir::IndexRef>(e);
        if (auto *s = dyn_cast<SliceType>(i->base->type)) return !s->is_const;
        if (auto *p = dyn_cast<PointerType>(i->base->type)) return !p->is_const;
        return is_mutable(i->base);
    }
    default: return false;
    }
}

hir::Expr *Checker::addr_of(hir::Expr *place, Span span) {
    return P.make<hir::AddrOf>(T.pointer(place->type, !is_mutable(place)), span, place);
}

} // namespace bs::sema

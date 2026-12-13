// 属性和按字段生成（syntax.md 第 4.1、5.2、5.3、12.2 节）：@derive、@delegate、@flags、packed struct、@layout，元组和编译器造的结构体
#include "sema/check/checker.h"

namespace bs::sema {

// 能用几次、不用先存的：变量、常量、它们的字段
bool Checker::pure(const hir::Expr *e) {
    if (isa<hir::LocalRef>(e) || isa<hir::GlobalRef>(e) || isa<hir::IntConst>(e) || isa<hir::FloatConst>(e) || isa<hir::BoolConst>(e) || isa<hir::StrConst>(e)) return true;
    if (auto *f = dyn_cast<hir::FieldRef>(e)) return pure(f->base);
    return false;
}

// 要用两次的值：不是 pure 的先存进隐藏变量（只算一次，按写的先后）
hir::Expr *Checker::hoist(hir::Expr *e, hir::Block *pre, const char *name) {
    if (pure(e) || e->type->kind == TK::error) return e;
    hir::Local *l = hidden_local(name, e->type, e->span, false);
    pre->stmts.push_back(P.make<hir::VarStmt>(e->span, l, e));
    return P.make<hir::LocalRef>(e->span, l);
}

hir::Expr *Checker::with_pre(hir::Block *pre, hir::Expr *e) {
    return pre->stmts.empty() || e->type->kind == TK::error ? e : P.make<hir::StmtExpr>(e->type, e->span, pre, e);
}

// 没有期望的类型时的 .{ … }：都按位置是元组，都带名字（和空的 .{}）是编译器造的结构体；元素要自己有类型
hir::Expr *Checker::anon_literal(const AnonInit *a) {
    llvm::SmallVector<InitItem, 8> items = shorthand(a->items); // .{ .n, .id }：没有期望的类型时，单独的 .名字 不会是枚举字面量（它没有类型）
    bool named = items.empty() || !items[0].name.empty();
    std::vector<Type *> types;
    std::vector<std::string> names;
    std::vector<hir::Expr *> vals;
    bool bad = false;
    for (const InitItem &it : items) {
        if (it.spread) {
            D.error("S006", it.name_span, "'..x' needs the literal's type: write 'T{ ..x, … }' or give the variable a type");
            bad = true;
            continue;
        }
        if (it.name.empty() == named) {
            D.error("S002", it.value->span, "a struct literal names every field (or none: a tuple)");
            bad = true;
            continue;
        }
        same_name_field(it);
        if (named && llvm::is_contained(names, it.name.str())) {
            D.error("S003", it.name_span, "field '" + it.name + "' is given twice");
            bad = true;
            continue;
        }
        hir::Expr *v = expr(it.value, nullptr);
        if (v->type->kind == TK::error) {
            bad = true;
            continue;
        }
        if (v->type->is_untyped() || v->type->kind == TK::void_ || v->type->kind == TK::noreturn) {
            std::string fix = v->type->is_untyped() ? ": write '" + source_text(it.value->span) + (v->type->kind == TK::untyped_float ? " as f64'" : " as i32'") : "";
            D.error("S006", it.value->span, std::string(named ? "give the field a type" : "give the tuple element a type") + fix);
            bad = true;
            continue;
        }
        types.push_back(v->type);
        names.push_back(it.name.str());
        vals.push_back(v);
    }
    if (bad) return error_expr(a->span);
    StructType *st = named ? T.anon_struct(names, types) : T.tuple(types);
    return P.make<hir::StructInit>(st, a->span, std::move(vals));
}

// 元组、编译器造的结构体的 == / !=：逐个元素比（规则同 @derive(.eq)），右边按左边的类型查
hir::Expr *Checker::struct_eq(Tok k, hir::Expr *a, const Node *rhs, Span span, Span op_span) {
    auto *st = cast<StructType>(a->type);
    hir::Expr *b = expr(rhs, st);
    if (b->type->kind == TK::error) return error_expr(span);
    auto *pre = P.make<hir::Block>(span);
    a = hoist(a, pre);
    b = hoist(b, pre);
    hir::Expr *r = fields_eq(st, a, b, span, [&](size_t i) {
        std::string which = st->is_tuple() ? "element " + std::to_string(i) : "field '" + st->fields[i].name + "'";
        D.error("S002", op_span, which + " (" + type_name(st->fields[i].type) + ") has no ==");
    });
    if (!r) return error_expr(span);
    if (k == Tok::bang_eq) r = P.make<hir::Unary>(T.bool_t(), span, hir::UnOp::not_, r);
    return with_pre(pre, r);
}

// 一对值的 ==：数、bool、枚举、指针、错误照 C，字符串比内容，元组逐个元素，结构体 / 联合用它的 operator==；不支持返回空
hir::Expr *Checker::value_eq(hir::Expr *x, hir::Expr *y, Span span) {
    Type *t = x->type;
    if (t->kind == TK::error) return P.make<hir::BoolConst>(T.bool_t(), span, false);
    bool own_eq = isa<NamedType>(t) && cast<NamedType>(t)->ops.count("operator==");
    if (t->is_numeric() || t->kind == TK::bool_ || (isa<EnumType>(t) && !own_eq) || isa<PointerType>(t) || isa<ErrorSetType>(t) || is_string(t))
        return P.make<hir::Compare>(T.bool_t(), span, hir::CmpOp::eq, x, y);
    if (auto *st = dyn_cast<StructType>(t); st && st->structural()) return fields_eq(st, x, y, span, [](size_t) {});
    if (auto *at = dyn_cast<ArrayType>(t); at && at->len <= 64) { // 数组逐个元素（@derive(.eq) 的字段 [3]Vec2 这样的；不大，展开写）
        hir::Expr *all = nullptr;
        for (u64 i = 0; i < at->len; i++) {
            auto idx = [&] { return P.make<hir::IntConst>(T.usize(), span, APInt(64, i)); };
            hir::Expr *e = value_eq(P.make<hir::IndexRef>(at->elem, span, x, idx(), false), P.make<hir::IndexRef>(at->elem, span, y, idx(), false), span);
            if (!e) return nullptr;
            all = all ? P.make<hir::Logical>(T.bool_t(), span, true, all, e) : e;
        }
        return all ? all : P.make<hir::BoolConst>(T.bool_t(), span, true);
    }
    if (auto *nt = dyn_cast<NamedType>(t))
        if (hir::Function *f = pick_op(nt, "operator==", {x, y}); f && f->type->ret->kind == TK::bool_) return call_op(f, {x, y}, span);
    return nullptr;
}

// 逐个字段比 ==：a、b 是 pure 的；字段不支持时 bad(第几个) 报错、返回空
hir::Expr *Checker::fields_eq(StructType *st, hir::Expr *a, hir::Expr *b, Span span, llvm::function_ref<void(size_t)> bad) {
    hir::Expr *all = nullptr;
    bool ok = true;
    for (size_t i = 0; i < st->fields.size(); i++) {
        Type *ft = st->fields[i].type;
        hir::Expr *e = value_eq(P.make<hir::FieldRef>(ft, span, a, (unsigned)i), P.make<hir::FieldRef>(ft, span, b, (unsigned)i), span);
        if (!e) {
            bad(i);
            ok = false;
            continue;
        }
        all = all ? P.make<hir::Logical>(T.bool_t(), span, true, all, e) : e;
    }
    if (!ok) return nullptr;
    return all ? all : P.make<hir::BoolConst>(T.bool_t(), span, true);
}

// 一对值的 <：数、bool、枚举按整数，结构体用它的 operator<；不支持返回空（字符串不收）
hir::Expr *Checker::value_lt(hir::Expr *x, hir::Expr *y, Span span) {
    Type *t = x->type;
    bool own_lt = isa<NamedType>(t) && cast<NamedType>(t)->ops.count("operator<");
    if (t->is_numeric() || t->kind == TK::bool_ || (isa<EnumType>(t) && !own_lt)) return P.make<hir::Compare>(T.bool_t(), span, hir::CmpOp::lt, x, y);
    if (auto *nt = dyn_cast<NamedType>(t))
        if (hir::Function *f = pick_op(nt, "operator<", {x, y}); f && f->type->ret->kind == TK::bool_) return call_op(f, {x, y}, span);
    return nullptr;
}

// @derive(.order)：按字段的先后，a.f < b.f 就是 true、b.f < a.f 就是 false、一样就看下一个（只用字段的 <）
hir::Expr *Checker::fields_lt(StructType *st, hir::Expr *a, hir::Expr *b, Span span, llvm::function_ref<void(size_t)> bad) {
    hir::Expr *r = P.make<hir::BoolConst>(T.bool_t(), span, false);
    bool ok = true;
    for (size_t i = st->fields.size(); i-- > 0;) {
        Type *ft = st->fields[i].type;
        hir::Expr *x = P.make<hir::FieldRef>(ft, span, a, (unsigned)i), *y = P.make<hir::FieldRef>(ft, span, b, (unsigned)i);
        hir::Expr *lt = value_lt(x, y, span), *gt = lt ? value_lt(y, x, span) : nullptr;
        if (!lt || !gt) {
            bad(i);
            ok = false;
            continue;
        }
        auto *yes = P.make<hir::BoolConst>(T.bool_t(), span, true), *no = P.make<hir::BoolConst>(T.bool_t(), span, false);
        r = P.make<hir::IfExpr>(T.bool_t(), span, lt, yes, P.make<hir::IfExpr>(T.bool_t(), span, gt, no, r));
    }
    return ok ? r : nullptr;
}

// #hash 的值（u64）：整数、bool、枚举、指针、错误、浮点、字符串照运行时的 bs_hash_*，元组逐个元素混，
// 结构体 / 联合调它的 hash 方法；要用几次的值存进 pre；不支持返回空
hir::Expr *Checker::hash_of(hir::Expr *x, Span span, hir::Block *pre) {
    Type *t = x->type;
    Type *u64 = T.int_t(64, false);
    auto mk = [&](hir::HashKind k, hir::Expr *a, hir::Expr *b = nullptr) -> hir::Expr * { return P.make<hir::Hash>(u64, span, k, a, b); };
    if (t->is_int() || t->kind == TK::bool_ || isa<EnumType>(t) || isa<PointerType>(t) || isa<ErrorSetType>(t)) return mk(hir::HashKind::u64, x);
    if (t->is_float()) return mk(hir::HashKind::f64, x);
    if (is_string(t)) return mk(hir::HashKind::bytes, x);
    if (auto *st = dyn_cast<StructType>(t); st && st->structural()) return fields_hash(st, hoist(x, pre), span, pre, [](size_t) {});
    if (auto *nt = dyn_cast<NamedType>(t)) {
        hir::Function *hf = method_of(nt, "hash");
        if (!hf || !hf->type || hf->type->params.size() != 1 || hf->type->ret != u64) return nullptr;
        bool no_self = false;
        hir::Expr *self = self_arg(x, hf->type->params[0], nt, span, hf->display, &no_self);
        if (!self) return nullptr;
        return P.make<hir::Call>(u64, span, use(hf), std::vector<hir::Expr *>{self});
    }
    return nullptr;
}

// 逐个字段混哈希：h = #hash(f0)，h = mix(h, #hash(f1))……；x 是 pure 的
hir::Expr *Checker::fields_hash(StructType *st, hir::Expr *x, Span span, hir::Block *pre, llvm::function_ref<void(size_t)> bad) {
    Type *u64 = T.int_t(64, false);
    hir::Expr *h = nullptr;
    bool ok = true;
    for (size_t i = 0; i < st->fields.size(); i++) {
        hir::Expr *fh = hash_of(P.make<hir::FieldRef>(st->fields[i].type, span, x, (unsigned)i), span, pre);
        if (!fh) {
            bad(i);
            ok = false;
            continue;
        }
        h = h ? P.make<hir::Hash>(u64, span, hir::HashKind::mix, h, fh) : fh;
    }
    if (!ok) return nullptr;
    return h ? h : P.make<hir::Hash>(u64, span, hir::HashKind::u64, P.make<hir::IntConst>(u64, span, APInt(64, 0)), nullptr);
}

bool Checker::known_attr(StringRef n) { return llvm::is_contained(attribute_names(), n); }

// 各处自己认的属性以外的：@allow 哪里都能写（只管警告，管的范围 collect_allows 按写法算好了），这里只查实参；
// 剩下的是用错了地方的、不认识的：S025
void Checker::other_attr(const Attr &a, const char *site) {
    if (a.name == "allow") return allow_attr(a);
    if (known_attr(a.name)) D.error("S025", a.span, "'@" + a.name + "' doesn't apply to " + site);
    else D.error("S025", a.span, "unknown attribute '@" + a.name + "'");
}

// @allow(.unused, .naming)：实参是警告的种类（同 package.jsonc 的 "warnings"）
void Checker::allow_attr(const Attr &a) {
    bool ok = !a.args.empty();
    for (const Node *x : a.args) {
        auto *el = dyn_cast<EnumLit>(x);
        ok &= el && llvm::is_contained(kWarningKinds, el->name);
    }
    if (ok) return;
    std::string kinds;
    for (const char *s : kWarningKinds) kinds += (kinds.empty() ? "." : ", .") + std::string(s);
    D.error("S025", a.span, "'@allow' takes kinds of warning: '@allow(.unused, .naming)' (" + kinds + ")");
}

// 一个字符串实参：@section(".x")
std::optional<std::string> Checker::attr_string(const Attr &a) {
    if (a.args.size() == 1)
        if (auto *s = dyn_cast<StringLit>(a.args[0])) return s->value.str();
    D.error("S025", a.span, "'@" + a.name + "' takes one string: '@" + a.name + "(\"…\")'");
    return std::nullopt;
}

// @align(64)：2 的幂，不对时报错给 0
unsigned Checker::attr_align(const Attr &a) {
    if (a.args.size() == 1 && isa<IntLit>(a.args[0]))
        if (auto v = const_int(check(a.args[0], nullptr)); v && v->ule(1u << 16) && v->isPowerOf2()) return (unsigned)v->getZExtValue();
    D.error("S025", a.span, "'@align' takes a power of two from 1 to 65536: '@align(64)'");
    return 0;
}

// @deprecated / @deprecated("改用 xxx")：说明存进 World（用的地方可能在别的模块）
const std::string *Checker::deprecation(const Attr &a) {
    std::string why;
    if (!a.args.empty()) {
        if (auto s = attr_string(a)) why = *s;
    }
    W.deprecations.push_back(std::make_unique<std::string>(why));
    return W.deprecations.back().get();
}

// 用到了 @deprecated 的声明：警告 S105
void Checker::deprecated_use(const std::string *why, StringRef name, Span at) {
    if (why) warn("S105", at, "'" + name + "' is deprecated" + (why->empty() ? std::string() : ": " + *why));
}

const std::string *Checker::deprecated_decl(const void *decl) const {
    auto it = W.deprecated.find(decl);
    return it == W.deprecated.end() ? nullptr : it->second;
}

// 枚举成员的属性：只有 @deprecated
const std::string *Checker::member_attrs(llvm::ArrayRef<Attr> attrs, const char *site) {
    const std::string *dep = nullptr;
    for (const Attr &a : attrs) {
        if (a.name == "deprecated") dep = deprecation(a);
        else other_attr(a, site);
    }
    return dep;
}

void Checker::fn_attrs(hir::Function *fn, const FnDecl *f) {
    for (const Attr &a : f->attrs) {
        StringRef n = a.name;
        auto *el = a.args.size() == 1 ? dyn_cast<EnumLit>(a.args[0]) : nullptr;
        if (n == "inline") {
            if (el && el->name == "always") fn->inline_ = hir::Function::Inline::always;
            else if (el && el->name == "never") fn->inline_ = hir::Function::Inline::never;
            else D.error("S025", a.span, "'@inline' takes .always or .never");
        } else if (n == "releases") {
            if (!a.args.empty()) D.error("S025", a.span, "'@releases' takes no arguments");
            if (!fn->owner) D.error("S025", a.span, "'@releases' goes on a method (calling it releases the receiver)");
            fn->releases = true;
        } else if (n == "cold" || n == "hot") {
            if (!a.args.empty()) D.error("S025", a.span, "'@" + n + "' takes no arguments");
            (n == "cold" ? fn->cold : fn->hot) = true;
        } else if (n == "link_name") { // extern fn 链接用的名字（读 C 头文件时 strip_prefix 去掉了 basalt 这边名字的前缀）
            if (auto s = attr_string(a)) {
                if (!fn->is_extern) D.error("S025", a.span, "'@link_name' names a C function: it goes on an 'extern fn'");
                fn->symbol = *s;
            }
        } else if (n == "export") { // 给 C 调：外部名字就是它（同 export fn）
            if (auto s = attr_string(a)) {
                fn->is_export = true;
                fn->symbol = *s;
                fn->used_outside = true;
            }
        } else if (n == "section") {
            if (auto s = attr_string(a)) fn->section = *s;
        } else if (n == "target" && a.args.size() == 1 && isa<AnonInit>(a.args[0])) { // @target(.{ "avx512f", "avx2,fma" })：多版本
            for (const InitItem &item : cast<AnonInit>(a.args[0])->items) {
                const hir::StrConst *sc = item.name.empty() ? ct_string(item.value, "a version's CPU features") : nullptr;
                if (!item.name.empty()) D.error("S025", item.name_span, "'@target(.{ … })' lists the versions' CPU features as strings: .{ \"avx512f\", \"avx2,fma\" }");
                if (!sc) continue;
                std::vector<std::string> checks;
                llvm::SmallVector<StringRef, 4> feats;
                StringRef(sc->value).split(feats, ',', -1, false);
                for (StringRef x : feats) {
                    x = x.trim();
                    if (!cpu_feature_known(x)) D.error("S002", item.value->span, "'" + x.str() + "' isn't a CPU feature the version's check (#cpu_supports) knows (sse4.2, avx2, fma, bmi2, avx512f …)");
                    else checks.push_back(x.str());
                }
                if (!checks.empty()) fn->version_checks.push_back(std::move(checks));
            }
            if (cast<AnonInit>(a.args[0])->items.empty()) D.error("S025", a.span, "'@target(.{ … })' needs at least one version");
        } else if (n == "target") { // @target("avx512f,bmi2") → "+avx512f,+bmi2"
            if (auto s = attr_string(a)) {
                llvm::SmallVector<StringRef, 4> feats;
                StringRef(*s).split(feats, ',', -1, false);
                for (StringRef x : feats) fn->target_features += (fn->target_features.empty() ? "+" : ",+") + x.trim().str();
            }
        } else if (n == "float_mode") {
            if (el && el->name == "fast") fn->fast_math = true;
            else if (el && el->name == "strict") fn->fast_math = false;
            else if (!el && a.args.size() == 1 && isa<AnonInit>(a.args[0])) unsupported(a.span, "'@float_mode' takes .fast or .strict, not a set of flags");
            else D.error("S025", a.span, "'@float_mode' takes .fast or .strict");
        } else if (n == "deprecated") {
            W.deprecated[f] = deprecation(a);
        } else {
            other_attr(a, "a function");
        }
    }
}

void Checker::global_attrs(hir::Global *g, const VarDecl *v) {
    for (const Attr &a : v->attrs) {
        if (a.name == "align") {
            g->align = attr_align(a);
        } else if (a.name == "section") {
            if (auto s = attr_string(a)) g->section = *s;
        } else if (a.name == "link_name") { // extern var 链接用的名字
            if (auto s = attr_string(a)) {
                if (!v->is_extern) D.error("S025", a.span, "'@link_name' names a C variable: it goes on an 'extern var'");
                g->symbol = *s;
            }
        } else if (a.name == "export") {
            if (auto s = attr_string(a)) {
                g->is_export = true;
                g->symbol = *s;
                g->used_outside = true;
            }
        } else if (a.name == "deprecated") {
            W.deprecated[v] = deprecation(a);
        } else {
            other_attr(a, "a global variable");
        }
    }
}

bool Checker::has_type_attr(const NamedType *t, StringRef name) const {
    auto it = type_attrs_.find(t);
    return it != type_attrs_.end() && llvm::any_of(it->second.attrs, [&](const Attr &a) { return a.name == name; });
}

// 类型声明上的属性（类型解析完、方法都登记了以后）：@derive、@layout、@deprecated（@flags 在排成员时就用了）
void Checker::apply_type_attrs(NamedType *t) {
    auto it = type_attrs_.find(t);
    if (it == type_attrs_.end()) return;
    for (const Attr &a : it->second.attrs) {
        if (a.name == "derive") derive(t, a, it->second.at);
        else if (a.name == "flags") {
            if (!isa<EnumType>(t)) D.error("S025", it->second.at, "'@flags' applies to enums");
        } else if (a.name == "layout") layout_attr(t, a, it->second.at);
        else if (a.name == "deprecated") W.deprecated[t] = deprecation(a);
        else if (a.name == "align") { // 结构体的在 resolve_fields 里就读了
            if (!isa<StructType>(t)) D.error("S025", a.span, "'@align' on a type applies to structs");
        }
        else other_attr(a, "a type");
    }
}

// @derive(.eq, .hash, .order, .deinit)：按字段生成普通的方法，手写了的用手写的（syntax.md 第 5.2 节）
void Checker::derive(NamedType *t, const Attr &a, Span decl_span) {
    auto *st = dyn_cast<StructType>(t);
    if (!st) {
        D.error("S025", decl_span, "'@derive' applies to structs");
        return;
    }
    auto field_bad = [&](const char *what, size_t i) {
        const StructField &f = st->fields[i];
        D.error("S002", f.span, std::string("@derive(.") + what + ") can't handle field '" + f.name + "' (" + type_name(f.type) + ")");
    };
    for (Node *arg : a.args) {
        auto *el = dyn_cast<EnumLit>(arg);
        StringRef what = el ? el->name : StringRef();
        if (what == "eq") {
            if (st->ops.count("operator==")) continue; // 手写了的用手写的
            hir::Function *fn = synth_fn(st, "operator==", {{"a", st}, {"b", st}}, T.bool_t());
            hir::Expr *r = fields_eq(st, param_ref(fn, 0), param_ref(fn, 1), st->span, [&](size_t i) { field_bad("eq", i); });
            set_body(fn, nullptr, r);
            st->ops["operator=="].push_back(fn);
        } else if (what == "order") {
            if (st->ops.count("operator<")) continue;
            hir::Function *fn = synth_fn(st, "operator<", {{"a", st}, {"b", st}}, T.bool_t());
            hir::Expr *r = fields_lt(st, param_ref(fn, 0), param_ref(fn, 1), st->span, [&](size_t i) { field_bad("order", i); });
            set_body(fn, nullptr, r);
            st->ops["operator<"].push_back(fn);
        } else if (what == "hash") {
            if (st->methods.count("hash")) continue;
            hir::Function *fn = synth_fn(st, "hash", {{"self", st}}, T.int_t(64, false));
            auto *pre = P.make<hir::Block>(st->span);
            hir::Expr *h = fields_hash(st, param_ref(fn, 0), st->span, pre, [&](size_t i) { field_bad("hash", i); });
            set_body(fn, pre, h);
            st->methods["hash"] = fn;
        } else if (what == "deinit") {
            derive_deinit(st);
        } else if (what == "format") {
            derive_format(st, decl_span);
        } else {
            D.error("S025", arg->span, "'@derive' takes .eq, .hash, .order, .format, .deinit");
        }
    }
}

// @derive(.deinit)：按声明的倒序调那些按值放着、自己有 deinit 的字段（指针、切片不归它管）；
// 字段的 deinit 要别的参数（分配器）时，生成的 deinit 也收同样的参数传下去
void Checker::derive_deinit(StructType *st) {
    if (st->methods.count("deinit")) return;
    std::vector<std::pair<size_t, hir::Function *>> owned;
    for (size_t i = st->fields.size(); i-- > 0;) {
        auto *nt = dyn_cast<NamedType>(st->fields[i].type);
        if (!nt) continue;
        hir::Function *df = method_of(nt, "deinit");
        if (df && df->type && !df->type->params.empty()) owned.push_back({i, df});
    }
    std::vector<std::pair<const char *, Type *>> params{{"self", T.pointer(st, false)}};
    std::vector<std::string> names; // 参数名照第一个字段的 deinit
    const FnType *first = owned.empty() ? nullptr : owned[0].second->type;
    if (first) {
        for (size_t k = 1; k < first->params.size(); k++) names.push_back(owned[0].second->params[k]->name);
        for (size_t k = 1; k < first->params.size(); k++) params.push_back({names[k - 1].c_str(), first->params[k]});
    }
    for (auto &[i, fd] : owned)
        if (!std::equal(fd->type->params.begin() + 1, fd->type->params.end(), first->params.begin() + 1, first->params.end()))
            D.error("S002", st->fields[i].span, "@derive(.deinit): the 'deinit' of field '" + st->fields[i].name + "' takes other arguments than the one of '" + st->fields[owned[0].first].name + "'");
    hir::Function *fn = synth_fn(st, "deinit", params, T.void_t());
    auto *body = P.make<hir::Block>(st->span);
    hir::Expr *self = P.make<hir::Deref>(st, st->span, param_ref(fn, 0));
    for (auto &[i, fd] : owned) {
        hir::Expr *field = P.make<hir::FieldRef>(st->fields[i].type, st->span, self, (unsigned)i);
        std::vector<hir::Expr *> args{isa<PointerType>(fd->type->params[0]) ? addr_of(field, st->span) : field};
        for (size_t k = 1; k < fn->params.size() && k < fd->type->params.size(); k++) args.push_back(param_ref(fn, k));
        body->stmts.push_back(P.make<hir::ExprStmt>(st->span, P.make<hir::Call>(fd->type->ret, st->span, use(fd), std::move(args))));
    }
    fn->body = body;
    st->methods["deinit"] = fn;
}

// 字段上写 @delegate(接口) / @delegate(.{ .名字, … })：生成转发到这个字段的方法（普通的方法，内联）；
// 自己写了同名方法的不生成；两个字段转发同一个名字、自己又没写是 S003
void Checker::apply_delegates(StructType *st) {
    auto it = delegates_.find(st);
    if (it == delegates_.end()) return;
    struct Plan {
        std::string name;
        size_t field;
        hir::Function *target;
        const Attr *attr;
    };
    std::vector<Plan> plans;
    std::set<std::string> conflicted;
    for (auto &[fi, a] : it->second) {
        if (fi >= st->fields.size()) continue;
        Type *ft = st->fields[fi].type;
        if (auto *p = dyn_cast<PointerType>(ft); p && !p->many) ft = p->elem;
        auto *nt = dyn_cast<NamedType>(ft);
        if (!nt) {
            if (ft->kind != TK::error) D.error("S025", a->span, "'@delegate' delegates to a field whose type is a struct, union or enum, found " + type_name(st->fields[fi].type));
            continue;
        }
        std::vector<std::pair<std::string, hir::Function *>> names;
        if (a->args.size() == 1 && isa<AnonInit>(a->args[0])) { // .{ .set_tint }：只转发点名的
            for (const InitItem &item : cast<AnonInit>(a->args[0])->items) {
                auto *el = item.name.empty() ? dyn_cast<EnumLit>(item.value) : nullptr;
                if (!el) {
                    D.error("S025", item.value->span, "'@delegate(.{ … })' lists method names: '.{ .name, … }'");
                    continue;
                }
                hir::Function *m = method_of(nt, el->name);
                if (!m) D.error("S012", el->span, "'" + nt->display + "' has no method '" + el->name + "' to delegate");
                else names.push_back({el->name.str(), m});
            }
        } else if (InterfaceType *iface = a->args.size() == 1 ? dyn_cast<InterfaceType>(alias_type(a->args[0]) ? alias_type(a->args[0]) : T.error()) : nullptr) {
            // 接口：它的方法都转发（字段的类型覆盖了默认实现就转到它的，没覆盖就是默认的）
            for (size_t k = 0; k < iface->methods.size(); k++) {
                const InterfaceMethod &im = iface->methods[k];
                if (hir::Function *m = method_of(nt, im.name)) names.push_back({im.name, m});
                else if (im.decl->body) names.push_back({im.name, W.mods[im.owner_unit]->iface_default(iface, k, nt)});
                else D.error("S012", a->span, "'" + nt->display + "' has no method '" + im.name + "' that '" + iface->display + "' needs");
            }
        } else {
            D.error("S025", a->span, "'@delegate' takes an interface or '.{ .name, … }'");
            continue;
        }
        for (auto &[name, target] : names) {
            if (st->methods.count(name) || conflicted.count(name)) continue; // 自己写了：不生成
            auto other = llvm::find_if(plans, [&](const Plan &p) { return p.name == name; });
            if (other != plans.end()) {
                D.error("S003", a->span, "'" + st->fields[other->field].name + "' and '" + st->fields[fi].name + "' both delegate '" + name +
                                             "'; remove one, or write '" + name + "' in '" + st->display + "' to choose");
                D.note(other->attr->span, "the other '@delegate' is here");
                conflicted.insert(name);
                continue;
            }
            plans.push_back({name, fi, target, a});
        }
    }
    for (const Plan &p : plans)
        if (!conflicted.count(p.name)) forward_fn(st, p.field, p.name, p.target);
}

// 转发方法：self 的形式跟着字段的方法（T / *T / *const T），参数、返回类型照抄；体就是 self.field.name(…)
void Checker::forward_fn(StructType *st, size_t fi, const std::string &name, hir::Function *target) {
    FnType *tt = target->type;
    Type *ft = st->fields[fi].type;
    auto *fp = dyn_cast<PointerType>(ft);
    NamedType *nt = cast<NamedType>(fp ? fp->elem : ft);
    Type *self0 = tt && !tt->params.empty() ? tt->params[0] : nullptr;
    auto *sp = dyn_cast_or_null<PointerType>(self0);
    if (!self0 || (self0 != nt && !(sp && sp->elem == nt && !sp->many))) {
        D.error("S012", st->fields[fi].span, "'" + nt->display + "." + name + "' has no self parameter; only methods are delegated");
        return;
    }
    Type *gself = sp ? (Type *)T.pointer(st, sp->is_const) : st;
    std::vector<std::string> names{"self"};
    for (size_t k = 1; k < tt->params.size(); k++) names.push_back(k < target->params.size() ? target->params[k]->name : "arg" + std::to_string(k));
    std::vector<std::pair<const char *, Type *>> params{{"self", gself}};
    for (size_t k = 1; k < tt->params.size(); k++) params.push_back({names[k].c_str(), tt->params[k]});
    hir::Function *fn = synth_fn(st, name, params, tt->ret);
    fn->inline_ = hir::Function::Inline::always;
    Span s = st->fields[fi].span;
    hir::Expr *self = param_ref(fn, 0);
    hir::Expr *base = sp ? (hir::Expr *)P.make<hir::Deref>(st, s, self) : self;
    hir::Expr *field = P.make<hir::FieldRef>(ft, s, base, (unsigned)fi);
    hir::Expr *arg0 = nullptr;
    if (!sp) arg0 = fp ? (hir::Expr *)P.make<hir::Deref>(nt, s, field) : field;       // 方法收值
    else if (fp) arg0 = coerce(field, self0);                                        // 字段本来就是指针
    else arg0 = coerce(addr_of(field, s), self0);                                    // 取字段的地址
    std::vector<hir::Expr *> args{arg0};
    for (size_t k = 1; k < fn->params.size(); k++) args.push_back(param_ref(fn, k));
    hir::Expr *call = P.make<hir::Call>(tt->ret, s, use(target), std::move(args));
    auto *body = P.make<hir::Block>(s);
    if (tt->ret->kind == TK::void_) body->stmts.push_back(P.make<hir::ExprStmt>(s, call));
    else body->stmts.push_back(P.make<hir::ReturnStmt>(s, call));
    fn->body = body;
    st->methods[name] = fn;
}

// 编译器生成的方法（@derive、@delegate）：没有语法树，体直接用 HIR 搭（不进查体的队列）
hir::Function *Checker::synth_fn(NamedType *t, StringRef name, llvm::ArrayRef<std::pair<const char *, Type *>> params, Type *ret) {
    auto *fn = P.make<hir::Function>();
    fn->owner = t;
    fn->span = t->span;
    fn->display = t->display + "." + name.str();
    fn->symbol = t->name + "." + name.str();
    fn->module = unit_;
    std::vector<Type *> ps;
    for (auto &[n, pt] : params) {
        auto *l = P.make<hir::Local>();
        l->name = n;
        l->type = pt;
        l->span = t->span;
        l->is_param = true;
        l->used = true;
        l->param_index = (unsigned)ps.size();
        fn->params.push_back(l);
        ps.push_back(pt);
    }
    fn->type = T.function(ps, ret);
    P.functions.push_back(fn);
    return fn;
}

hir::Expr *Checker::param_ref(hir::Function *fn, size_t i) { return P.make<hir::LocalRef>(fn->span, fn->params[i]); }

// 体是先跑 pre、再 return value（value 为空：生成的时候报过错了，放一个出错的值，反正不会生成）
void Checker::set_body(hir::Function *fn, hir::Block *pre, hir::Expr *value) {
    auto *b = pre ? pre : P.make<hir::Block>(fn->span);
    b->stmts.push_back(P.make<hir::ReturnStmt>(fn->span, value ? value : error_expr(fn->span)));
    fn->body = b;
}

// 字段 / 一位的读写在这里就展开成整数的移位、掩码；生成时 packed struct 就是它底下的整数
EnumType *Checker::flags_enum(Type *t) {
    auto *e = dyn_cast<EnumType>(t);
    return e && e->flags ? e : nullptr;
}

StructType *Checker::packed_struct(Type *t) {
    auto *s = dyn_cast<StructType>(t);
    return s && s->backing ? s : nullptr;
}

// 按位运算用的无符号整数：packed struct 的底下整数、@flags 的标签
IntType *Checker::bits_type(Type *t) {
    if (auto *s = packed_struct(t)) return T.int_t(s->backing->bits, false);
    if (auto *e = flags_enum(t)) return e->tag;
    return nullptr;
}

hir::Expr *Checker::uconst(IntType *w, const APInt &v, Span s) { return P.make<hir::IntConst>(w, s, v.zextOrTrunc(w->bits)); }

hir::Expr *Checker::uconst(IntType *w, u64 v, Span s) { return P.make<hir::IntConst>(w, s, APInt(w->bits, v)); }

hir::Expr *Checker::bin(IntType *w, hir::BinOp op, hir::Expr *a, hir::Expr *b, Span s) { return P.make<hir::Binary>(w, s, op, a, b); }

// 一个值的位，放大 / 截到 w：packed struct → 它的整数、bool → 0 / 1、枚举和有符号的整数按无符号的位
hir::Expr *Checker::to_bits(hir::Expr *v, IntType *w) {
    Span s = v->span;
    Type *t = v->type;
    if (t->kind == TK::bool_) return P.make<hir::Cast>(w, s, hir::CastKind::bool_to_int, v, false);
    unsigned bits = packed_bits(t);
    IntType *u = T.int_t(bits, false);
    if (packed_struct(t)) v = P.make<hir::Cast>(u, s, hir::CastKind::reinterpret, v, false);
    else if (t != u) v = P.make<hir::Cast>(u, s, hir::CastKind::int_resize, v, false); // 同宽：只是换个看法
    if (u != w) v = P.make<hir::Cast>(w, s, hir::CastKind::int_resize, v, false);     // 无符号：零扩展或截断
    return v;
}

// 从 w 位的整数里取出第 off 位起的 n 位，变成 ft
hir::Expr *Checker::from_bits(hir::Expr *x, Type *ft, unsigned off, Span s) {
    auto *w = cast<IntType>(x->type);
    unsigned n = packed_bits(ft);
    if (off) x = bin(w, hir::BinOp::shr, x, uconst(w, off, s), s);
    if (n < w->bits) x = bin(w, hir::BinOp::band, x, uconst(w, APInt::getLowBitsSet(w->bits, n), s), s);
    if (ft->kind == TK::bool_) return P.make<hir::Compare>(T.bool_t(), s, hir::CmpOp::ne, x, uconst(w, 0, s));
    IntType *u = T.int_t(n, false);
    if (u != w) x = P.make<hir::Cast>(u, s, hir::CastKind::int_resize, x, false);
    if (packed_struct(ft)) return P.make<hir::Cast>(ft, s, hir::CastKind::reinterpret, x, false);
    if (isa<EnumType>(ft)) return P.make<hir::Cast>(ft, s, hir::CastKind::int_to_enum, x, false);
    return ft == u ? x : P.make<hir::Cast>(ft, s, hir::CastKind::int_resize, x, false);
}

// w 位的整数变回 packed struct / @flags 枚举
hir::Expr *Checker::bits_back(hir::Expr *x, Type *t, Span s) {
    return P.make<hir::Cast>(t, s, packed_struct(t) ? hir::CastKind::reinterpret : hir::CastKind::int_to_enum, x, false);
}

hir::Expr *Checker::bit_read(hir::Expr *base, Type *ft, unsigned off, bool is_flag, Span s) {
    hir::Expr *r = from_bits(to_bits(base, bits_type(base->type)), ft, off, s);
    bit_fields_[r] = {base, ft, off, is_flag};
    return r;
}

// 给一个字段 / 一位赋值：旧的位清掉、新的放进去，整个写回去（位置不简单时先取地址存起来）
hir::Stmt *Checker::bit_assign(const Assign *a, const BitField &bf) {
    hir::Expr *base = bf.base;
    std::string what = bf.is_flag ? "a flag" : "a field of a packed struct";
    if (!is_place(base)) {
        D.error("S016", a->lhs->span, "can't assign to " + what + " of a temporary value; store it in a variable first");
        return nullptr;
    }
    if (!is_mutable(base)) {
        D.error("S009", a->lhs->span, "can't assign to a constant (declare it with 'var', or reach it through a *T pointer)");
        return nullptr;
    }
    if (a->op != Tok::eq && bf.is_flag) {
        D.error("S002", a->span, "a flag is a bool: set it with '='");
        return nullptr;
    }
    auto *blk = P.make<hir::Block>(a->span);
    hir::Expr *place = base;
    if (!pure(base)) {
        hir::Expr *addr = addr_of(base, base->span);
        hir::Local *l = hidden_local("__bits", addr->type, base->span, false);
        blk->stmts.push_back(P.make<hir::VarStmt>(base->span, l, addr));
        place = P.make<hir::Deref>(base->type, base->span, P.make<hir::LocalRef>(base->span, l));
    }
    IntType *w = bits_type(base->type);
    Span s = a->span;
    hir::Expr *v = nullptr;
    if (a->op == Tok::eq) {
        v = expr(a->rhs, bf.type);
    } else { // f.level += 1：读出来算完再写
        std::optional<hir::BinOp> op = compound_op(a->op);
        hir::Expr *old = from_bits(to_bits(place, w), bf.type, bf.off, s);
        hir::Expr *rhs = expr(a->rhs, bf.type);
        if (!op || !arith_ok(*op, bf.type, s)) return nullptr;
        v = P.make<hir::Binary>(bf.type, s, *op, old, rhs);
    }
    if (v->type->kind == TK::error) return nullptr;
    unsigned n = packed_bits(bf.type);
    APInt mask = APInt::getBitsSet(w->bits, bf.off, bf.off + n);
    hir::Expr *cleared = bin(w, hir::BinOp::band, to_bits(place, w), uconst(w, ~mask, s), s);
    hir::Expr *set = to_bits(v, w);
    if (bf.off) set = bin(w, hir::BinOp::shl, set, uconst(w, bf.off, s), s);
    hir::Expr *joined = bin(w, hir::BinOp::bor, cleared, set, s);
    blk->stmts.push_back(P.make<hir::AssignStmt>(s, place, bits_back(joined, base->type, s)));
    return blk->stmts.size() == 1 ? blk->stmts[0] : blk;
}

// packed struct 的字面量：字段按位或起来；都是常量时直接算成一个常量（全局变量的初值要它）
hir::Expr *Checker::packed_value(StructType *st, const std::vector<hir::Expr *> &fields, Span s) {
    IntType *w = bits_type(st);
    APInt folded(w->bits, 0);
    bool all_const = true;
    hir::Expr *acc = nullptr;
    for (size_t i = 0; i < fields.size(); i++) {
        hir::Expr *f = fields[i];
        if (f->type->kind == TK::error) return error_expr(s);
        unsigned off = st->bit_offset[i], n = packed_bits(st->fields[i].type);
        std::optional<APInt> c;
        if (auto *b = dyn_cast<hir::BoolConst>(f)) c = APInt(64, b->value);
        else c = const_int(f);
        if (c) folded |= (c->zextOrTrunc(w->bits) & APInt::getLowBitsSet(w->bits, n)) << off;
        else all_const = false;
        hir::Expr *x = to_bits(f, w);
        if (off) x = bin(w, hir::BinOp::shl, x, uconst(w, off, s), s);
        acc = acc ? bin(w, hir::BinOp::bor, acc, x, s) : x;
    }
    if (all_const) return P.make<hir::IntConst>(st, s, folded);
    return bits_back(acc ? acc : uconst(w, 0, s), st, s);
}

// .{ .shift, .alt }：列出来的成员的位或起来；.{} 是全不选
hir::Expr *Checker::flags_value(EnumType *et, llvm::ArrayRef<InitItem> items, Span s) {
    APInt v(et->tag->bits, 0);
    for (const InitItem &it : items) {
        auto *el = it.name.empty() && !it.spread ? dyn_cast<EnumLit>(it.value) : nullptr;
        if (!el) {
            D.error("S002", it.value->span, "a flags literal lists members: '.{ ." + (et->members.empty() ? std::string("a") : et->members[0].name) + ", … }'");
            return error_expr(s);
        }
        int i = et->member_index(el->name);
        if (i < 0) {
            D.error("S012", el->span, "'" + et->display + "' has no member '" + el->name + "'");
            return error_expr(s);
        }
        index_member(Span{el->span.file, el->span.end - (u32)el->name.size(), el->span.end}, et, el->name);
        v |= et->members[(size_t)i].value;
    }
    return P.make<hir::IntConst>(et, s, v);
}

// @layout(.packed)：按字节紧排（LLVM 的 packed 结构体）；字段只收标量、数组和别的紧排的结构体
//（生成时字段的读写按 1 字节对齐；字段不能取地址，地址可能没对齐）。
// @layout(.std430) / @layout(.std140) / @layout(.scalar)：按 GPU 缓冲的规则排（gpu_layout；和着色器里的结构体一样，用户 2026-12-11 点名要修
// “Vec3 加 f32 我们这边 32 字节、着色器那边 16 字节”）
void Checker::layout_attr(NamedType *t, const Attr &a, Span at) {
    auto *el = a.args.size() == 1 ? dyn_cast<EnumLit>(a.args[0]) : nullptr;
    if (!el || (el->name != "packed" && el->name != "std430" && el->name != "std140" && el->name != "scalar")) {
        D.error("S025", a.span, "'@layout' takes .packed (bytes without padding), .std430, .std140 or .scalar (laid out like a GPU buffer)");
        return;
    }
    auto *st = dyn_cast<StructType>(t);
    if (!st || st->decl->packed) {
        D.error("S025", at, st ? "a 'packed struct(…)' is laid out by bits already; '@layout' doesn't apply to it" : "'@layout' applies to structs");
        return;
    }
    if (el->name != "packed") return gpu_layout_attr(st, el->name == "std430" ? 1 : el->name == "std140" ? 2 : 3, at);
    bool ok = true;
    if (st->align || llvm::any_of(st->fields, [](const StructField &f) { return f.align != 0; })) {
        D.error("S025", at, "'@layout(.packed)' packs bytes without padding; '@align' doesn't apply to it or its fields");
        ok = false;
    }
    for (const StructField &f : st->fields)
        if (!byte_packable(f.type)) {
            D.error("S002", f.span, "a '@layout(.packed)' struct's field is a number, bool, enum, pointer, array or another packed struct; '" + f.name + "' is " + type_name(f.type));
            ok = false;
        }
    st->byte_packed = ok;
}

// @layout(.std430 / .std140 / .scalar)：每个字段在我们这边内存里的样子要和 GPU 上的一样（不一样的报错、说改成什么），才能整块拷给 GPU
void Checker::gpu_layout_attr(StructType *st, u8 rule, Span at) {
    const char *name = rule == 1 ? "std430" : rule == 2 ? "std140" : "scalar";
    if (st->align || llvm::any_of(st->fields, [](const StructField &f) { return f.align != 0; })) {
        D.error("S025", at, std::string("'@layout(.") + name + ")' places every field by the GPU's rules; '@align' doesn't apply to it or its fields");
        return;
    }
    bool ok = true;
    // 不对的说明（空是对的）：t 在 GPU 上的样子要和我们这边一样
    std::function<std::string(const Type *)> why = [&](const Type *t) -> std::string {
        if (t->kind == TK::bool_) return "a GPU's bool is 4 bytes: use u32";
        if (t->is_int() || t->is_float() || isa<EnumType>(t)) return "";
        if (auto *v = dyn_cast<VectorType>(t)) {
            if (!v->is_matrix()) return v->len <= 4 && v->elem->kind != TK::bool_ ? "" : "a GPU vector has 2 to 4 number lanes";
            GpuSlot g = gpu_slot(t, rule);
            if (g.size != type_size(t))
                return "the GPU pads each column of " + type_name(t) + " (" + std::to_string(g.size) + " bytes there, " + std::to_string(type_size(t)) +
                       " here): use 4 rows (#Matrix(4, …))";
            return "";
        }
        if (auto *a = dyn_cast<ArrayType>(t)) {
            std::string inner = why(a->elem);
            if (!inner.empty()) return inner;
            u64 stride = gpu_slot(t, rule).size / std::max<u64>(1, a->len);
            if (stride != type_size(a->elem))
                return "the GPU puts the elements of " + type_name(t) + " every " + std::to_string(stride) + " bytes (" + std::to_string(type_size(a->elem)) +
                       " here)" + (rule == 2 ? ": std140 pads array elements to 16 bytes, use an array of #Vector(4, …)" : "");
            return "";
        }
        if (auto *s = dyn_cast<StructType>(t)) return s->gpu == rule ? "" : "a struct inside needs '@layout(." + std::string(name) + ")' too";
        return type_name(t) + " can't go into a GPU buffer (numbers, vectors, matrices, arrays and structs of them)";
    };
    for (const StructField &f : st->fields)
        if (std::string w = why(f.type); !w.empty()) {
            D.error("S002", f.span, "'" + f.name + "' in a '@layout(." + name + ")' struct: " + w);
            ok = false;
        }
    if (ok) st->gpu = rule;
}

bool Checker::byte_packable(const Type *t) {
    if (t->is_int() || t->is_float() || t->kind == TK::bool_ || isa<EnumType>(t) || isa<PointerType>(t)) return true;
    if (auto *a = dyn_cast<ArrayType>(t)) return byte_packable(a->elem);
    if (auto *s = dyn_cast<StructType>(t)) return s->byte_packed || s->backing;
    return false;
}

// 地址可能没对齐的位置：@layout(.packed) 结构体的字段（和它里面的元素）
bool Checker::unaligned_place(const hir::Expr *e) {
    if (auto *f = dyn_cast<hir::FieldRef>(e)) {
        auto *st = dyn_cast<StructType>(f->base->type);
        return (st && st->byte_packed) || unaligned_place(f->base);
    }
    if (auto *i = dyn_cast<hir::IndexRef>(e); i && elems_inline(i->base->type)) return unaligned_place(i->base);
    return false;
}

} // namespace bs::sema

llvm::ArrayRef<bs::StringRef> bs::attribute_names() {
    static const StringRef all[] = {"allow", "inline", "cold", "hot", "export", "section", "deprecated", "align", "layout", "releases",
                                    "target", "float_mode", "unroll", "vectorize", "derive", "delegate", "flags", "slow", "serial", "tag"};
    return all;
}

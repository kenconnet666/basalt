// 表达式：名字、字段、下标和切片、调用、try / catch / orelse、?. 链（第 9 节）、if 当值、字面量初始化
#include "sema/check/checker.h"

namespace bs::sema {

// 查表达式并落到 expected 上（expected 为空：不落，字面量保持没落地）
hir::Expr *Checker::expr(const Node *n, Type *expected) {
    hir::Expr *e = check(n, expected);
    if (auto *r = dyn_cast<hir::LocalRef>(e)) {
        r->local->released = true; // 整个当值交出去了（赋给别的、当实参、返回、放进结构体）：S106 不管它了
        r->local->copied = true;
    }
    return coerce(e, expected);
}

hir::Expr *Checker::error_expr(Span s) { return P.make<hir::Undef>(T.error(), s); }

hir::Expr *Checker::check(const Node *n, Type *expected) {
    hir::Expr *e = check_node(n, expected);
    if (W.opts.index && e) index_expr(n, e);
    // LSP：出错的调用常是被调的或者一个实参不对就返回了、后面的没查（占位的实例、试查里最常见）：被调的名字记进索引、
    // 实参试查一遍。套着出错的调用每层都再查一遍，限三层，免得指数地多
    if ((W.opts.index || W.opts.probe) && e && e->type->kind == TK::error && fallback_depth_ < 3)
        if (auto *c = dyn_cast<Call>(n)) {
            ++fallback_depth_;
            index_callee(c->callee);
            for (const Node *a : c->args) shadow_expr(a);
            --fallback_depth_;
        }
    return e;
}

hir::Expr *Checker::check_node(const Node *n, Type *expected) {
    switch (n->kind) {
    case NK::int_lit: return int_lit(cast<IntLit>(n), expected);
    case NK::float_lit: {
        std::string text = cast<FloatLit>(n)->text.str();
        llvm::erase(text, '_');
        llvm::APFloat f(llvm::APFloat::IEEEdouble());
        auto r = f.convertFromString(text, llvm::APFloat::rmNearestTiesToEven);
        if (!r) {
            llvm::consumeError(r.takeError());
            D.error("L003", n->span, "malformed float literal");
            return error_expr(n->span);
        }
        Type *t = expected && expected->is_float() ? expected : T.untyped_float();
        return P.make<hir::FloatConst>(t, n->span, f.convertToDouble());
    }
    case NK::char_lit: return P.make<hir::IntConst>(T.untyped_int(), n->span, APInt(hir::kConstBits, cast<CharLit>(n)->codepoint));
    case NK::string_lit: return P.make<hir::StrConst>(T.slice(T.u8_t(), true), n->span, cast<StringLit>(n)->value.str());
    case NK::istring: // 洞都是编译期就知道的：就是一个字符串常量（有运行时的洞的不当值：不偷偷分配，syntax.md 第 15 节）
        if (const hir::StrConst *s = ct_istring(cast<IString>(n), "an interpolated string used as a value (to build one at run time, write 'fmt.alloc_print(a, $\"…\")' or 'fmt.buf_print(&buf, $\"…\")')"))
            return const_cast<hir::StrConst *>(s);
        return error_expr(n->span);
    case NK::bool_lit: return P.make<hir::BoolConst>(T.bool_t(), n->span, cast<BoolLit>(n)->value);
    case NK::null_lit:
        if (auto *ot = dyn_cast_or_null<OptionalType>(expected)) return P.make<hir::OptNone>(ot, n->span);
        if (expected && expected->kind == TK::anyval) return P.make<hir::OptNone>(T.optional(T.anyval_t()), n->span); // #StructField 的 .default：落到 .type 上时再定
        if (auto *eu = dyn_cast_or_null<ErrorUnionType>(expected)) // E!?T：没错、是 null
            if (auto *ot = dyn_cast<OptionalType>(eu->payload)) return P.make<hir::ErrWrapOk>(eu, n->span, P.make<hir::OptNone>(ot, n->span));
        if (expected && expected->kind == TK::error) return error_expr(n->span);
        if (expected) D.error("S002", n->span, "'null' needs an optional type ('?T'), but " + type_name(expected) + " is expected");
        else D.error("S006", n->span, "'null' needs a type to land on: give the variable an optional type ('?T')");
        return error_expr(n->span);
    case NK::undefined_lit:
        // 有期望的类型就行（变量的初值另在 local_var 里认）：字段的值、字段的默认值、实参，不写（同 Zig）
        if (expected && expected->kind != TK::error && !expected->is_untyped()) return P.make<hir::Undef>(expected, n->span);
        D.error("S002", n->span, "'undefined' needs a type to land on: a variable's initial value, a field, or an argument");
        return error_expr(n->span);
    case NK::ident: return ident(cast<Ident>(n), expected);
    case NK::lambda: return lambda(cast<Lambda>(n), expected);
    case NK::comptime_expr: { // comptime e：检查时就算，结果是常量
        auto *c = cast<Comptime>(n);
        hir::Expr *e = check(c->value, expected);
        if (e->type->kind == TK::error) return e;
        if (e->type->is_untyped() || is_constant(e)) return e;
        hir::Expr *r = comptime_eval(P, T, D, hooks(), e, n->span);
        return r ? r : error_expr(n->span);
    }
    case NK::field: case NK::index: case NK::slice: case NK::deref: case NK::unwrap: case NK::unwrap_error: case NK::call:
        if (const Field *link = pending_opt_link(n)) return opt_chain(n, link);
        break;
    default: break;
    }
    switch (n->kind) {
    case NK::field: return field(cast<Field>(n), expected);
    case NK::index: return index(cast<Index>(n));
    case NK::slice: return slice(cast<SliceExpr>(n));
    case NK::unwrap: {
        hir::Expr *o = check(cast<Unwrap>(n)->base, nullptr);
        auto *ot = dyn_cast<OptionalType>(o->type);
        if (!ot) {
            if (o->type->kind != TK::error) D.error("S002", n->span, "'.?' needs an optional, found " + type_name(o->type));
            return error_expr(n->span);
        }
        return P.make<hir::OptValue>(ot->elem, n->span, o, true);
    }
    case NK::unwrap_error: return unwrap_error(cast<UnwrapError>(n));
    case NK::deref: {
        hir::Expr *p = check(cast<Deref>(n)->base, nullptr);
        auto *pt = dyn_cast<PointerType>(p->type);
        if (!pt || pt->many) {
            if (p->type->kind != TK::error) D.error("S002", n->span, "'.*' needs a single-item pointer, found " + type_name(p->type));
            return error_expr(n->span);
        }
        return P.make<hir::Deref>(pt->elem, n->span, p);
    }
    case NK::call: return call(cast<Call>(n), expected);
    case NK::builtin_call: return builtin(cast<BuiltinCall>(n), expected);
    case NK::query: return query_value(cast<Query>(n));
    case NK::binary: return binary(cast<Binary>(n), expected);
    case NK::unary: return unary(cast<Unary>(n), expected);
    case NK::as_expr: return as_expr(cast<AsExpr>(n));
    case NK::in_expr: return in_expr(cast<InExpr>(n));
    case NK::if_expr: return if_expr(cast<If>(n), expected);
    case NK::anon_init: {
        auto *a = cast<AnonInit>(n);
        if (expected && expected->kind == TK::error) return error_expr(n->span);
        if (!expected || expected->is_untyped()) return anon_literal(a); // 元组 / 编译器造的结构体
        return init(expected, a->items, n->span);
    }
    case NK::typed_init: {
        auto *t = cast<TypedInit>(n);
        Type *ty = nullptr;
        if (auto *a = dyn_cast<ArrayTypeExpr>(t->type); a && isa<Ident>(a->len) && cast<Ident>(a->len)->name == "_") {
            Type *elem = resolve_type(a->elem); // [_]T{ … }：长度是元素的个数
            ty = elem->kind == TK::error ? elem : T.array(elem, t->items.size());
        } else {
            ty = resolve_type(t->type);
        }
        if (ty->kind == TK::error) return error_expr(n->span);
        return init(ty, t->items, n->span);
    }
    case NK::enum_lit: return enum_lit(cast<EnumLit>(n), expected);
    case NK::error_lit: {
        auto *e = cast<ErrorLit>(n);
        note_error(e->name);
        check_error_name(e->name, n->span);
        index_builtin(Span{n->span.file, n->span.end - (u32)e->name.size(), n->span.end}, "error." + e->name.str(), SymbolKind::enum_member,
                      W.error_decls.lookup(e->name));
        return P.make<hir::ErrorConst>(T.error_literal(e->name), n->span, e->name.str());
    }
    case NK::try_expr: return try_expr(cast<Try>(n), expected);
    case NK::catch_expr: return catch_expr(cast<Catch>(n), expected);
    case NK::switch_expr: return switch_value(cast<Switch>(n), expected);
    case NK::unsupported: unsupported(n->span, cast<Unsupported>(n)->what); return error_expr(n->span);
    case NK::error_node: return error_expr(n->span);
    case NK::block: {
        // blk: { …; break :blk x; }：结果放进隐藏的局部变量
        auto *b = cast<Block>(n);
        if (b->label.empty()) {
            // 不带标签、走不到末尾的块（x catch { log(); return; }、x orelse { found = i; break; }）：值是 noreturn（同 Zig）
            hir::Block *body = block(b);
            if (diverges(body)) return P.make<hir::StmtExpr>(T.noreturn_t(), n->span, body, P.make<hir::Undef>(T.noreturn_t(), n->span));
            D.error("S002", n->span, "a block used as a value needs a label: 'blk: { …; break :blk x; }' (or must leave with return / break / continue)");
            return error_expr(n->span);
        }
        bool infer = !expected || expected->kind == TK::error;
        hir::Local *res = hidden_local("__block", infer ? T.error() : expected, n->span, true);
        auto *w = P.make<hir::WhileStmt>(n->span);
        w->once = true;
        loops_.push_back({b->label, w, true, res, infer});
        w->body = block(b);
        bool unset = loops_.back().infer;
        loops_.pop_back();
        if (unset) res->type = T.noreturn_t(); // 没有 break 给值：走不到后面
        auto *pre = P.make<hir::Block>(n->span);
        pre->stmts.push_back(P.make<hir::VarStmt>(n->span, res, nullptr));
        pre->stmts.push_back(w);
        return P.make<hir::StmtExpr>(res->type, n->span, pre, P.make<hir::LocalRef>(n->span, res));
    }
    case NK::while_loop: case NK::for_loop:
        unsupported(n->span, "a loop isn't a value in basalt: break out of a labeled block with it ('blk: { while (…) { … break :blk x; } break :blk y; }')");
        return error_expr(n->span);
    case NK::return_expr: case NK::break_expr: case NK::continue_expr: case NK::unreachable_lit: {
        // 当表达式用（x orelse return 0、if (c) x else continue）：跑这条语句，值是 noreturn
        auto *b = P.make<hir::Block>(n->span);
        if (hir::Stmt *s = stmt(n)) b->stmts.push_back(s);
        return P.make<hir::StmtExpr>(T.noreturn_t(), n->span, b, P.make<hir::Undef>(T.noreturn_t(), n->span));
    }
    case NK::await_expr: return await_expr(cast<Await>(n));
    case NK::yield_expr: { // 当表达式用：跑这条语句（恢复以后接着往下），值是 void
        auto *b = P.make<hir::Block>(n->span);
        if (hir::Stmt *s = stmt(n)) b->stmts.push_back(s);
        return P.make<hir::StmtExpr>(T.void_t(), n->span, b, P.make<hir::Undef>(T.void_t(), n->span));
    }
    case NK::self_type: case NK::ptr_type: case NK::slice_type: case NK::array_type: case NK::optional_type:
    case NK::error_set_type: case NK::error_union_type: case NK::fn_type:
        return type_value(resolve_type(n), n->span); // ?f.type、[]T：类型当值（只在编译期有）
    case NK::container_type:
        D.error("S002", n->span, "a type can't be used as a value here");
        return error_expr(n->span);
    default: D.error("S002", n->span, "this can't be used as a value"); return error_expr(n->span);
    }
}

hir::Expr *Checker::int_lit(const IntLit *n, Type *expected) {
    StringRef text = n->text;
    unsigned radix = 10;
    if (text.starts_with("0x")) radix = 16, text = text.drop_front(2);
    else if (text.starts_with("0o")) radix = 8, text = text.drop_front(2);
    else if (text.starts_with("0b")) radix = 2, text = text.drop_front(2);
    std::string digits = text.str();
    llvm::erase(digits, '_');
    APInt v;
    if (StringRef(digits).getAsInteger(radix, v) || v.getActiveBits() >= hir::kConstBits) {
        D.error("S007", n->span, "the integer literal is too large (more than " + std::to_string(hir::kConstBits - 1) + " bits)");
        return error_expr(n->span);
    }
    // 不在这里落到期望的类型上：常量表达式整个按 kConstBits 位算完再落地（const c: i8 = 100 + 100 编译期就报），落地在调用方的 coerce
    return P.make<hir::IntConst>(T.untyped_int(), n->span, v.zextOrTrunc(hir::kConstBits));
}

// 没定类型的常量（4、2.5、它们算出来的）：算成一个常量节点，位置换成用到的地方（落地时装不下报在那里）；算不出是 nullptr
hir::Expr *Checker::untyped_constant(hir::Expr *e, Span at) {
    if (!is_constant(e))
        if (hir::Expr *f = fold(e, at)) e = f;
    if (auto *i = dyn_cast<hir::IntConst>(e)) return P.make<hir::IntConst>(e->type, at, i->value);
    if (auto *f = dyn_cast<hir::FloatConst>(e)) return P.make<hir::FloatConst>(e->type, at, f->value);
    return nullptr;
}

// 读一个全局变量；没定类型的模块常量（const page = 4096;）不生成变量，读到的地方直接是它的值
hir::Expr *Checker::global_ref(hir::Global *g, Span at) {
    if (g->type && g->type->is_untyped() && g->init) return untyped_constant(g->init, at);
    return P.make<hir::GlobalRef>(at, use(g));
}

hir::Expr *Checker::ident(const Ident *n, Type *expected) {
    if (probing(n->name)) probe_names(false);
    if (hir::Local *l = find_local(n->name)) {
        l->used = true;
        if (hir::Expr *v = ct_values_.lookup(l)) return v->type->is_untyped() ? untyped_constant(v, n->span) : v; // inline for 的捕获、comptime const、没定类型的 const
        return local_ref(l, n->span); // lambda 里用外层的：经上下文
    }
    if (PasteFrame *pf = paste_target(); pf && pf->bodies.count(n->name)) {
        D.error("S002", n->span, "'" + n->name + "' is the pasted block: it can only be called here (not stored or passed on)");
        return error_expr(n->span);
    }
    if (n->name == "_") {
        D.error("S001", n->span, "'_' discards a value: it can only be assigned to ('_ = f();')");
        return error_expr(n->span);
    }
    if (Binding *b = bound(n->name)) { // 泛型实例里的编译期参数
        index_binding(n->span, n->name, *b);
        if (b->value) return b->value;
        return type_value(b->type, n->span); // T：类型当值（f.type == T、类型函数里 return T）
    }
    if (Symbol *m = member_here(n->name)) { // 方法里直接写类型里的常量、变量
        if (m->kind == Symbol::Kind::type) return type_value(m->type, n->span);
        return m->global ? global_ref(m->global, n->span) : error_expr(n->span);
    }
    if (Symbol *s = lookup_symbol(n->name, n->span)) {
        if (s->kind == Symbol::Kind::global) resolve(*s); // 可能是类型的别名
        switch (s->kind) {
        case Symbol::Kind::global:
            if (!s->global) return error_expr(n->span);
            deprecated_use(deprecated_decl(s->decl), n->name, n->span);
            return global_ref(s->global, n->span); // 同文件夹别的文件的：外部链接
        case Symbol::Kind::ctor:
            D.error("S026", n->span, "'" + n->name + "' is generic: give its parameters, e.g. '" + n->name + "(…)'");
            return error_expr(n->span);
        case Symbol::Kind::fn:
            if (s->generic) {
                D.error("S026", n->span, "'" + n->name + "' is generic and can't be used as a value; call it");
                return error_expr(n->span);
            }
            return fn_value(*s, n, expected);
        case Symbol::Kind::type:
            resolve(*s);
            return type_value(s->type, n->span);
        case Symbol::Kind::builtin_module: case Symbol::Kind::module:
            D.error("S002", n->span, "'" + n->name + "' is a module, not a value");
            return error_expr(n->span);
        case Symbol::Kind::alias: return error_expr(n->span); // lookup_symbol 已经跟着走了；到这里是报过的
        }
    }
    if (Type *t = T.builtin(n->name)) return type_value(t, n->span);
    D.error("S001", n->span, "unknown name '" + n->name + "'");
    return error_expr(n->span);
}

// 名字或者成员路径指的是不是一个类型（Vec2.add(…) 里的 Vec2、Pool(u8).init() 里的 Pool(u8)、实例里的 T）
Type *Checker::as_type_name(const Node *n) {
    if (auto *id = dyn_cast<Ident>(n)) {
        if (find_local(id->name)) return nullptr;
        if (Binding *b = bound(id->name)) {
            if (b->type) index_binding(id->span, id->name, *b);
            return b->type;
        }
        if (Symbol *m = member_here(id->name)) {
            if (m->kind != Symbol::Kind::type) return nullptr;
            index_type(id->span, m);
            return m->type;
        }
        Symbol *s = lookup_symbol(id->name, id->span);
        if (s && s->kind == Symbol::Kind::global) resolve(*s);
        if (s && s->kind == Symbol::Kind::type) {
            resolve(*s);
            index_type(id->span, s);
            return s->type;
        }
        if (!s) return T.builtin(id->name);
    }
    if (auto *f = dyn_cast<Field>(n)) {
        Symbol *s = nullptr;
        if (Symbol *m = module_named(f->base)) {
            s = module_member(*m, f->base, f->name, f->name_span, true);
        } else if (Type *bt = as_type_name(f->base)) {
            auto *nt = dyn_cast<NamedType>(bt);
            s = nt ? type_member(nt, f->name) : nullptr;
        }
        if (s && s->kind == Symbol::Kind::type) {
            index_type(f->name_span, s);
            return s->type;
        }
    }
    if (auto *c = dyn_cast<Call>(n)) {
        if (Symbol *s = ctor_symbol(c->callee)) return instantiate_type(*s, c->args, n->span);
        if (Symbol *s = type_fn_symbol(c->callee)) { // const User = schema.Infer(s);
            if (W.opts.decls_only) return T.error(); // 只解析声明：类型函数要编译期跑，不跑
            return type_of_value(generic_call(*s, c, {}), n->span); // 名字在 generic_call 里记进索引
        }
    }
    if (isa<SelfType>(n)) return cur_struct_;
    return nullptr;
}

// List / geo.List：类型构造器（不是返回空，不报错）
Symbol *Checker::ctor_symbol(const Node *n) {
    Symbol *s = nullptr;
    Span name{};
    if (auto *id = dyn_cast<Ident>(n)) {
        if (find_local(id->name) || bound(id->name)) return nullptr;
        s = lookup_symbol(id->name, id->span), name = id->span;
    } else if (auto *f = dyn_cast<Field>(n)) {
        if (Symbol *m = module_named(f->base)) s = module_member(*m, f->base, f->name, f->name_span, true), name = f->name_span;
    }
    if (!s || s->kind != Symbol::Kind::ctor) return nullptr;
    index_type(name, s);
    return s;
}

hir::Expr *Checker::field(const Field *n, Type *expected) {
    if (n->name.empty()) return error_expr(n->span); // . 后面不是名字：语法分析报过了（x.await），不再连带报
    bool probe = probing(n->name);
    if (is_builtin_module(n->base)) { // builtin.os
        index_builtin(n->base->span, "module builtin", SymbolKind::module);
        hir::Expr *v = builtin_member(n->name, n->span, n->name_span);
        if (v->type->kind != TK::error && !isa<hir::TypeValue>(v)) index_builtin(n->name_span, "const builtin." + n->name.str() + ": " + type_name(v->type), SymbolKind::constant);
        return v;
    }
    if (Symbol *m = module_named(n->base)) {
        if (probe) probe_module(*m);
        // geo.counter：别的模块 pub 的全局变量
        Symbol *s = module_member(*m, n->base, n->name, n->name_span);
        if (!s) return error_expr(n->span);
        switch (s->kind) {
        case Symbol::Kind::global:
            if (!s->global) return error_expr(n->span);
            deprecated_use(deprecated_decl(s->decl), n->name, n->span);
            return global_ref(s->global, n->span);
        case Symbol::Kind::fn: // geo.dot 当值
            if (s->generic) {
                D.error("S026", n->span, "'" + n->name + "' is generic; it can't be used as a value (call it, or wrap the call in a lambda)");
                return error_expr(n->span);
            }
            resolve(*s);
            return s->fn ? fn_value_of(s->fn, n->name, n->span, expected) : error_expr(n->span);
        case Symbol::Kind::module: case Symbol::Kind::builtin_module:
            D.error("S002", n->span, "'" + n->name + "' is a module, not a value");
            return error_expr(n->span);
        case Symbol::Kind::type: resolve(*s); return type_value(s->type, n->span); // geo.Vec2：类型当值（只在编译期有）
        default: D.error("S002", n->span, "'" + n->name + "' is a type, not a value"); return error_expr(n->span);
        }
    }
    if (Type *t = as_type_name(n->base)) {
        if (probe) probe_type(t, true);
        // Color.green、Shape.none：类型上取成员；Pool(u8).made：类型里的常量、变量
        if (auto *nt = dyn_cast<NamedType>(t))
            if (Symbol *m = type_member(nt, n->name)) {
                if (m->kind == Symbol::Kind::type) return type_value(m->type, n->span); // S.Out：类型里的类型别名当值
                return m->global ? global_ref(m->global, n->span) : error_expr(n->span);
            }
        if (auto *et = dyn_cast<EnumType>(t); et && et->member_index(n->name) >= 0) return enum_member(et, n->name, n->span);
        if (auto *ut = dyn_cast<UnionType>(t); ut && ut->variant_index(n->name) >= 0) return union_void(ut, n->name, n->span);
        if (auto *nt = dyn_cast<NamedType>(t); nt && nt->methods.count(n->name)) // Box(u64).run、Vec2.add 当值（self 是第一个参数）
            return fn_value_of(method_of(nt, n->name), n->name, n->span, expected);
        D.error("S012", n->name_span, "'" + type_name(t) + "' has no member '" + n->name + "'");
        return error_expr(n->span);
    }
    hir::Expr *base = field_base(n);
    if (probe) probe_type(base->type, false);
    return member_of(base, n->name, n->span, n->name_span);
}

// v.name（字段、变体的载荷、位、len）；#field(v, "name") 也走这里。常量的结构体、数组直接折成字段、长度（#fields 的项只在编译期有）
hir::Expr *Checker::member_of(hir::Expr *base, StringRef name, Span span, Span name_span) {
    Type *t = base->type;
    if (t->kind == TK::error) return error_expr(span);
    if (isa<OptionalType>(t)) {
        D.error("S002", name_span, "this is " + type_name(t) + ": write '?." + name + "' (null when it's empty) or '.?." + name + "'");
        return error_expr(span);
    }
    if (auto *p = dyn_cast<PointerType>(t); p && !p->many && (isa<StructType>(p->elem) || isa<UnionType>(p->elem) || isa<ArrayType>(p->elem) || flags_enum(p->elem))) {
        base = P.make<hir::Deref>(p->elem, base->span, base); // 经指针取字段：自动解引用
        t = p->elem;
    }
    if (auto *et = flags_enum(t)) { // m.ctrl：读一位
        int i = et->member_index(name);
        if (i < 0) {
            D.error("S012", name_span, "'" + et->display + "' has no field '" + name + "' (its flags: " + flag_names(et) + ")");
            return error_expr(span);
        }
        index_member(name_span, et, name);
        return bit_read(base, T.bool_t(), et->members[(size_t)i].value.countr_zero(), true, span);
    }
    if (auto *st = packed_struct(t)) { // f.level：取出那几位
        int i = st->field_index(name);
        if (i >= 0) {
            deprecated_use(st->fields[(size_t)i].deprecated, name, name_span);
            index_member(name_span, st, name);
            return bit_read(base, st->fields[(size_t)i].type, st->bit_offset[(size_t)i], false, span);
        }
    }
    if (auto *ut = dyn_cast<UnionType>(t)) {
        // s.circle：读载荷，debug 档先查标签
        int i = ut->variant_index(name);
        if (i >= 0) {
            index_member(name_span, ut, name);
            Type *pt = ut->variants[(size_t)i].payload;
            if (pt->kind == TK::void_) {
                D.error("S002", name_span, "'." + name + "' carries no value");
                return error_expr(span);
            }
            return P.make<hir::PayloadRef>(pt, span, base, (unsigned)i, true);
        }
        if (ut->methods.count(name)) {
            D.error("S012", name_span, "'" + name + "' is a method; call it: '" + name + "(…)'");
            return error_expr(span);
        }
        D.error("S012", name_span, "'" + ut->display + "' has no variant '" + name + "'");
        return error_expr(span);
    }
    if (auto *st = dyn_cast<StructType>(t)) {
        int i = st->field_index(name);
        if (i >= 0 && !st->backing) {
            deprecated_use(st->fields[(size_t)i].deprecated, name, name_span);
            index_member(name_span, st, name); // 折成常量的（f.name）不经 index_expr 的 FieldRef
            if (auto *si = dyn_cast<hir::StructInit>(base); si && is_constant(si) && (size_t)i < si->fields.size()) return si->fields[(size_t)i]; // f.name：编译期就知道
            return P.make<hir::FieldRef>(st->fields[(size_t)i].type, span, base, (unsigned)i);
        }
        if (st->methods.count(name)) {
            D.error("S012", name_span, "'" + name + "' is a method; call it: '" + name + "(…)'");
            return error_expr(span);
        }
        D.error("S012", name_span, "'" + st->display + "' has no field '" + name + "'");
        return error_expr(span);
    }
    if (isa<SliceType>(t) || isa<ArrayType>(t)) {
        if (name == "len" || name == "ptr") index_builtin(name_span, name == "len" ? "len: usize" : "ptr: [*]" + type_name(cast<SliceType>(t)->elem), SymbolKind::field);
        if (name == "len") {
            // 数组的长度、字符串常量的长度编译期就知道（[#fields(T).len]#StructField）；底下要算的（调用）照旧算
            bool no_effect = is_constant(base) || isa<hir::LocalRef>(base) || isa<hir::GlobalRef>(base);
            if (auto *at = dyn_cast<ArrayType>(t); at && no_effect) return P.make<hir::IntConst>(T.usize(), span, APInt(64, at->len));
            if (auto *s = dyn_cast<hir::StrConst>(base)) return P.make<hir::IntConst>(T.usize(), span, APInt(64, s->value.size()));
            return P.make<hir::Len>(T.usize(), span, base);
        }
        if (auto *st = dyn_cast<SliceType>(t); st && name == "ptr") // s.ptr：[*]T（[*]const T）；[:0]T 的是 [*:0]T
            return P.make<hir::Cast>(T.pointer(st->elem, st->is_const, true, st->zero_end), span, hir::CastKind::slice_ptr, base, false);
        D.error("S012", name_span, type_name(t) + " has no field '" + name + "' (slices have 'len' and 'ptr', arrays have 'len')");
        return error_expr(span);
    }
    if (auto *vt = dyn_cast<VectorType>(t); vt && !vt->is_matrix())
        if (hir::Expr *sw = swizzle(base, vt, name, name_span, span)) return sw;
    D.error("S012", name_span, type_name(t) + " has no field '" + name + "'");
    return error_expr(span);
}

// .red：按期望的类型找（枚举的成员、联合里没有载荷的变体）；都不是时是声明字面量：那个类型的常量（syntax.md 第 5.4 节）
hir::Expr *Checker::enum_lit(const EnumLit *n, Type *expected) {
    if (probing(n->name)) probe_type(decl_target(expected), true); // .探针：期望的类型的成员、变体、常量
    if (auto *ot = dyn_cast_or_null<OptionalType>(expected); ot && !isa<OptionalType>(ot->elem)) // ?E 上的 .red：落到 E 再包成可选（同 Zig）
        return coerce(enum_lit(n, ot->elem), expected);
    if (auto *eu = dyn_cast_or_null<ErrorUnionType>(expected)) // E!T 上的 .red（if / switch 的分支交给 return 的）：落到 T 再包
        return coerce(enum_lit(n, eu->payload), expected);
    if (auto *et = dyn_cast_or_null<EnumType>(expected)) {
        if (et->member_index(n->name) < 0 && type_member(et, n->name)) return decl_const(et, n);
        return enum_member(et, n->name, n->span);
    }
    if (auto *ut = dyn_cast_or_null<UnionType>(expected)) {
        if (ut->variant_index(n->name) < 0 && type_member(ut, n->name)) return decl_const(ut, n);
        return union_void(ut, n->name, n->span);
    }
    if (NamedType *nt = decl_target(expected); nt && isa<StructType>(nt)) return coerce(decl_const(nt, n), expected);
    if (expected && expected->kind == TK::error) return error_expr(n->span);
    if (!expected) D.error("S006", n->span, "'." + n->name + "' needs a type to land on: write 'Type." + n->name + "' or give the variable a type");
    else D.error("S002", n->span, "'." + n->name + "' is an enum member, but " + type_name(expected) + " is expected");
    return error_expr(n->span);
}

// 声明字面量找的类型：期望的类型（?T / E!T 看 T）
NamedType *Checker::decl_target(Type *expected) {
    if (!expected) return nullptr;
    if (auto *o = dyn_cast<OptionalType>(expected)) expected = o->elem;
    if (auto *u = dyn_cast<ErrorUnionType>(expected)) expected = u->payload;
    return dyn_cast<NamedType>(expected);
}

// 返回（或者就是）这个类型：T、?T、E!T
bool Checker::yields(Type *r, NamedType *nt) {
    if (r == nt) return true;
    if (auto *o = dyn_cast<OptionalType>(r)) return o->elem == nt;
    if (auto *u = dyn_cast<ErrorUnionType>(r)) return u->payload == nt;
    return false;
}

// .compact：类型里这个类型的常量
hir::Expr *Checker::decl_const(NamedType *nt, const EnumLit *n) {
    Symbol *m = type_member(nt, n->name);
    if (m && m->kind == Symbol::Kind::global && m->global && m->global->type == nt && (m->is_pub || m->owner == unit_))
        return global_ref(m->global, n->span);
    D.error("S012", n->span, "'" + nt->display + "' has no pub constant '" + n->name + "' of type " + nt->display);
    return error_expr(n->span);
}

// .make(…)：类型里返回这个类型的函数
hir::Function *Checker::decl_fn(const EnumLit *el, Type *expected) {
    NamedType *nt = decl_target(expected);
    if (!nt) {
        if (!expected) D.error("S006", el->span, "'." + el->name + "(…)' needs a type to land on: write 'Type." + el->name + "(…)' or give the variable a type");
        else if (expected->kind != TK::error) D.error("S002", el->span, "'." + el->name + "(…)' calls a function of the expected type, and " + type_name(expected) + " has none");
        return nullptr;
    }
    hir::Function *f = method_of(nt, el->name);
    if (!f || !f->type || !yields(f->type->ret, nt) || (f->module != unit_ && f->decl && !f->decl->is_pub)) {
        D.error("S012", el->span, "'" + nt->display + "' has no pub function '" + el->name + "' returning " + nt->display);
        return nullptr;
    }
    return f;
}

std::string Checker::flag_names(const EnumType *et) {
    std::string s;
    for (const EnumMember &m : et->members) s += (s.empty() ? "." : ", .") + m.name;
    return s;
}

hir::Expr *Checker::enum_member(EnumType *et, StringRef name, Span span) {
    int i = et->member_index(name);
    if (i < 0) {
        D.error("S012", span, "'" + et->display + "' has no member '" + name + "'");
        return error_expr(span);
    }
    index_member(Span{span.file, span.end - (u32)name.size(), span.end}, et, name); // .red、Color.red：名字在末尾
    deprecated_use(et->members[(size_t)i].deprecated, name, span);
    return P.make<hir::IntConst>(et, span, et->members[(size_t)i].value);
}

hir::Expr *Checker::union_void(UnionType *ut, StringRef name, Span span) {
    int i = ut->variant_index(name);
    if (i < 0) {
        D.error("S012", span, "'" + ut->display + "' has no variant '" + name + "'");
        return error_expr(span);
    }
    index_member(Span{span.file, span.end - (u32)name.size(), span.end}, ut, name);
    Type *pt = ut->variants[(size_t)i].payload;
    if (pt->kind != TK::void_) {
        D.error("S002", span, "'." + name + "' carries " + type_name(pt) + ": write '" + ut->display + "{ ." + name + " = … }'");
        return error_expr(span);
    }
    return P.make<hir::UnionInit>(ut, span, (unsigned)i, nullptr);
}

hir::Expr *Checker::usize_index(const Node *n) {
    hir::Expr *e = check(n, T.usize());
    if (auto *it = dyn_cast<IntType>(e->type); it && it->is_signed) {
        D.error("S008", n->span, "an index is unsigned (usize); convert " + type_name(e->type) + " with 'as'");
        return error_expr(n->span);
    }
    return coerce(e, T.usize());
}

// 下标、切片的一头；^n 是从末尾数的（syntax.md 第 8 节，用户 2026-12-11 定，同 C#）：长度 - n。
// 要长度的 base 不是纯的（调了函数）先存进 pre 里的隐藏变量（只算一次）
hir::Expr *Checker::bound(const Node *n, hir::Expr *&base, hir::Block *pre) {
    auto *u = dyn_cast<Unary>(n);
    if (!u || u->op != Tok::caret) return usize_index(n);
    hir::Expr *k = usize_index(u->operand);
    Type *t = base->type;
    if (t->kind == TK::error || k->type->kind == TK::error) return error_expr(n->span);
    hir::Expr *len = nullptr;
    if (auto *a = dyn_cast<ArrayType>(t)) {
        len = P.make<hir::IntConst>(T.usize(), n->span, APInt(64, a->len));
    } else if (isa<SliceType>(t)) {
        base = hoist(base, pre, "__base");
        len = P.make<hir::Len>(T.usize(), n->span, base);
    } else {
        D.error("S002", n->span, "'^n' counts from the end, so it needs a length: it works on arrays and slices, not " + type_name(t));
        return error_expr(n->span);
    }
    if (auto lv = const_int(len), kv = const_int(k); lv && kv) { // 都是常量：编译期就算（数组的越界编译期报）
        if (kv->ugt(*lv)) {
            D.error("S007", n->span, "'^" + llvm::toString(*kv, 10, false) + "' is before the start of " + type_name(t));
            return error_expr(n->span);
        }
        return P.make<hir::IntConst>(T.usize(), n->span, *lv - *kv);
    }
    return P.make<hir::Binary>(T.usize(), n->span, hir::BinOp::sub, len, k);
}

hir::Expr *Checker::index(const Index *n) {
    hir::Expr *base = check(n->base, nullptr);
    Type *t = base->type;
    if (auto *p = dyn_cast<PointerType>(t); p && !p->many && (elems_inline(p->elem) || isa<NamedType>(p->elem))) {
        base = P.make<hir::Deref>(p->elem, base->span, base);
        t = p->elem;
    }
    if (auto *nt = dyn_cast<NamedType>(t)) return op_index(nt, base, n); // operator[]
    if (isa<VectorType>(t)) return vector_index(base, n);               // v[i]、m[r, c]
    if (!n->more.empty() && t->kind != TK::error) {
        D.error("S002", n->more[0]->span, "only types with 'operator[]' take several indices");
        return error_expr(n->span);
    }
    auto *pre = P.make<hir::Block>(n->span);
    hir::Expr *idx = bound(n->index, base, pre);
    if (t->kind == TK::error) return error_expr(n->span);
    Type *elem = nullptr;
    bool checked = true;
    if (auto *a = dyn_cast<ArrayType>(t)) elem = a->elem;
    else if (auto *s = dyn_cast<SliceType>(t)) elem = s->elem;
    else if (auto *p = dyn_cast<PointerType>(t); p && p->many) elem = p->elem, checked = false;
    if (!elem) {
        D.error("S002", n->span, "can't index " + type_name(t) + " (only arrays, slices and [*]T)");
        return error_expr(n->span);
    }
    // 常量下标越界：编译期就报
    if (auto *a = dyn_cast<ArrayType>(t))
        if (auto v = const_int(idx); v && v->uge(a->len)) {
            D.error("S007", n->index->span, "index " + llvm::toString(*v, 10, false) + " is out of bounds for " + type_name(t));
            return error_expr(n->span);
        }
    return with_pre(pre, P.make<hir::IndexRef>(elem, n->span, base, idx, checked));
}

hir::Expr *Checker::slice(const SliceExpr *n) {
    hir::Expr *base = check(n->base, nullptr);
    Type *t = base->type;
    if (auto *p = dyn_cast<PointerType>(t); p && !p->many && isa<NamedType>(p->elem)) base = P.make<hir::Deref>(p->elem, base->span, base), t = p->elem;
    if (auto *nt = dyn_cast<NamedType>(t)) return op_slice(nt, base, n); // operator[..]
    if (auto *p = dyn_cast<PointerType>(t); p && !p->many && isa<ArrayType>(p->elem)) {
        base = P.make<hir::Deref>(p->elem, base->span, base);
        t = p->elem;
    }
    auto *pre = P.make<hir::Block>(n->span);
    hir::Expr *lo = bound(n->lo, base, pre);
    hir::Expr *hi = n->hi ? bound(n->hi, base, pre) : nullptr;
    if (t->kind == TK::error) return error_expr(n->span);
    Type *result = nullptr;
    if (auto *a = dyn_cast<ArrayType>(t)) {
        if (!is_place(base)) {
            D.error("S016", n->base->span, "can't slice an array value; store it in a variable first");
            return error_expr(n->span);
        }
        result = T.slice(a->elem, !is_mutable(base));
    } else if (auto *s = dyn_cast<SliceType>(t)) {
        result = s;
    } else if (auto *p = dyn_cast<PointerType>(t); p && p->many) { // p[lo..hi]：[*]T 不知道长度，要写 hi
        if (!hi) {
            D.error("S002", n->span, "slicing a [*]T needs the end: 'p[lo..hi]' (its length isn't known)");
            return error_expr(n->span);
        }
        result = T.slice(p->elem, p->is_const);
    } else {
        D.error("S002", n->span, "can't slice " + type_name(t) + " (only arrays, slices and [*]T)");
        return error_expr(n->span);
    }
    return with_pre(pre, P.make<hir::SliceOf>(result, n->span, base, lo, hi));
}

// seq.items(xs).filter(…).map(…).collect(a) 这样只有 filter / map、收尾是查询的 into 也有的（collect、count、sum……）链：
// 写成查询（S114，syntax.md 第 24 节：遍历以查询写法为主，seq 留给查询写不了的 zip、take_while、enumerate……）。只看写法，不给改法
// （lambda 的参数名要换成查询的变量名，留给人改）
void Checker::seq_chain_style(const Call *n, const Field *f) {
    static const std::pair<StringRef, StringRef> ends[] = {{"collect", "into list(a)"}, {"count", "into count"}, {"sum", "into sum"}, {"min", "into min"},
                                                           {"max", "into max"}, {"first", "into first"}, {"last", "into last"}, {"any", "into any"},
                                                           {"all", "into all"}, {"find", "into first"}};
    StringRef into;
    for (auto &[name, q] : ends)
        if (f->name == name) into = q;
    if (into.empty()) return;
    const Node *at = f->base;
    while (auto *c = dyn_cast<Call>(at)) { // 往里走过 .filter(…) / .map(…)，到 seq.items(…) 这样的头
        auto *cf = dyn_cast<Field>(c->callee);
        if (!cf) return;
        if (cf->name == "filter" || cf->name == "map") {
            at = cf->base;
            continue;
        }
        if (cf->name != "items" && cf->name != "range" && cf->name != "of") return;
        Symbol *m = module_named(cf->base);
        if (!m || m->unit == kNoUnit || W.units[m->unit].prefix != "std.core.collections.seq") return;
        style(n->span, "this chain is a query: 'from x in xs where … select … " + into.str() + "' (seq is for what a query can't say: zip, take_while, enumerate …)");
        return;
    }
}

// str.trim(s)、slice.contains(xs, x)：内建类型的方法的模块里、第一个参数是切片的函数写成方法（S114，syntax.md 第 24 节的写法总表）：
// s.trim()、xs.contains(x)；改法把第一个实参挪到前面（不是后缀写法的加括号），别的实参照原样
void Checker::method_form_style(const Symbol &s, const Call *n) {
    if (s.owner == kNoUnit || n->args.empty() || n->trailing) return;
    StringRef mod = W.units[s.owner].prefix;
    if (mod != "std.core.text.str" && mod != "std.core.collections.slice") return;
    auto *fd = dyn_cast_or_null<FnDecl>(s.decl);
    if (!fd || fd->params.empty() || !isa<SliceTypeExpr>(fd->params[0].type)) return;
    const Node *recv = n->args[0];
    NK k = recv->kind;
    bool postfix = k == NK::ident || k == NK::field || k == NK::call || k == NK::index || k == NK::slice || k == NK::unwrap || k == NK::deref ||
                   k == NK::string_lit;
    std::string r = source_text(recv->span);
    if (!postfix) r = "(" + r + ")";
    std::string call = source_text(n->span);
    std::string rest;
    if (n->args.size() > 1 && StringRef(call).ends_with(")")) rest = source_text(Span{n->span.file, n->args[1]->span.begin, n->span.end - 1});
    std::string text = r + "." + fd->name.str() + "(" + rest + ")";
    if (Diag *d = style(n->span, "'" + fd->name.str() + "' is a method of its first argument: write '" + text + "'"))
        d->fixes.push_back({"write as a method", {{n->span, text}}});
}

// 内建类型的方法的接收者：切片原样；指向数组的指针、能取地址的数组变成整个数组的切片；别的不是（nullptr）
hir::Expr *Checker::builtin_receiver(hir::Expr *base, Span at) {
    Type *t = base->type;
    if (isa<SliceType>(t)) return base;
    if (auto *p = dyn_cast<PointerType>(t); p && !p->many)
        if (auto *a = dyn_cast<ArrayType>(p->elem)) return coerce(base, T.slice(a->elem, p->is_const));
    if (auto *a = dyn_cast<ArrayType>(t); a && is_place(base)) {
        hir::Expr *ptr = addr_of(base, at);
        return coerce(ptr, T.slice(a->elem, cast<PointerType>(ptr->type)->is_const));
    }
    return nullptr;
}

// 内建类型的方法（syntax.md 第 8 节，用户 2026-12-11 定：s.trim()、xs.contains(x)；方法只来自 std 固定的模块，用户不能加）：
// 字节的切片先找 std.core.str（按字符串的意思：contains 找一段）、再找 std.core.slice，别的切片找 std.core.slice；要是 pub 的函数
Symbol *Checker::builtin_method(const Type *recv, StringRef name) {
    auto *sl = dyn_cast<SliceType>(recv);
    if (!sl) return nullptr;
    auto *it = dyn_cast<IntType>(sl->elem);
    bool bytes = it && it->bits == 8 && !it->is_signed;
    for (StringRef mod : {StringRef("std.core.text.str"), StringRef("std.core.collections.slice")}) {
        if (!bytes && mod == "std.core.text.str") continue;
        Symbol *s = std_decl(mod, name);
        if (s && s->kind == Symbol::Kind::fn && s->is_pub) return s;
    }
    return nullptr;
}

hir::Expr *Checker::call(const Call *n, Type *expected) {
    // List(u8){}：类型构造器后面的空 {} 是空的字面量（语法上和空的尾随块一样）
    if (auto *tl = dyn_cast_or_null<Lambda>(n->trailing); tl && tl->params.empty() && isa<Block>(tl->body) && cast<Block>(tl->body)->stmts.empty())
        if (Symbol *cs = ctor_symbol(n->callee)) {
            Type *t = instantiate_type(*cs, n->args, n->callee->span.to(n->span));
            return t->kind == TK::error ? error_expr(n->span) : init(t, {}, n->span);
        }
    // 写在值的位置上的 Int(T)、schema.Object(F, T)：类型构造器造出的类型当值（类型函数里 return Int(T)、.type = List(u8)）
    if (!n->trailing)
        if (Symbol *cs = ctor_symbol(n->callee)) {
            Type *t = instantiate_type(*cs, n->args, n->callee->span.to(n->span));
            return t->kind == TK::error ? error_expr(n->span) : type_value(t, n->span);
        }
    if (auto *id = dyn_cast<Ident>(n->callee))
        if (PasteFrame *pf = paste_target())
            if (auto it = pf->bodies.find(id->name); it != pf->bodies.end()) return paste_body(*pf, it->second, n); // body(x)：贴上尾随块
    hir::Function *fn = nullptr;
    std::vector<hir::Expr *> args;
    size_t skip = 0; // n->args 里前面已经查过、放进 args 的个数
    const Node *callee = n->callee;
    if (auto *el = dyn_cast<EnumLit>(callee)) { // .make(…)：声明字面量，期望的类型里的函数（syntax.md 第 5.4 节）
        fn = decl_fn(el, expected);
        if (!fn) return error_expr(n->span);
        goto have_fn;
    }
    if (auto *id = dyn_cast<Ident>(callee); id && !find_local(id->name)) {
        // 类型里不带 self 的函数先找（类型自己的名字，里层盖住外层，同类型里的常量 member_here）：
        // Math(T) 里的 dot 调的是这个实例的，不是模块里同名的别名；套在类型里的类型一层层往外找。
        // 带 self 的方法照旧排在模块后面（方法里直接写 close(fd) 是模块里的 C 函数，不是同名的方法 self.close(f)）
        for (NamedType *t = cur_struct_; t; t = outer_types_.lookup(t)) {
            if (hir::Function *mf = method_of(t, id->name); mf && !has_self(mf)) {
                fn = mf;
                goto have_fn;
            }
            if (const FnDecl *gf = generic_method(t, id->name); gf && !has_self(gf)) return generic_method_call(t, gf, n, nullptr, id->span);
        }
        Symbol *s = lookup_symbol(id->name, id->span);
        if (s && s->kind == Symbol::Kind::fn && s->generic) return generic_call(*s, n, {});
        if (s && s->kind == Symbol::Kind::fn) {
            resolve(*s);
            fn = s->fn;
        } else if (s && s->kind == Symbol::Kind::type) {
            D.error("S011", callee->span, "'" + id->name + "' is a type; initialize it with '" + id->name + "{ … }'");
            return error_expr(n->span);
        } else if (s && s->kind == Symbol::Kind::global) {
            return call_value(check(callee, nullptr), n); // 全局的 *fn / Fn（分派表这类）：调它的值
        } else if (!s) {
            // 类型里带 self 的方法：在它的方法里直接写名字（同 Self.f(self, …)，参数全写）
            for (NamedType *t = cur_struct_; t; t = outer_types_.lookup(t))
                if ((fn = method_of(t, id->name))) goto have_fn;
            if (const FnDecl *gf = generic_method(cur_struct_, id->name)) return generic_method_call(cur_struct_, gf, n, nullptr, id->span);
            D.error("S001", callee->span, "unknown function '" + id->name + "'");
            return error_expr(n->span);
        }
    } else if (auto *f = dyn_cast<Field>(callee)) {
        if (Symbol *m = module_named(f->base)) {
            // geo.dot(…)：别的模块 pub 的函数
            Symbol *s = module_member(*m, f->base, f->name, f->name_span);
            if (!s) return error_expr(n->span);
            if (s->kind == Symbol::Kind::type) {
                D.error("S011", callee->span, "'" + f->name + "' is a type; initialize it with '" + source_text(f->base->span) + "." + f->name + "{ … }'");
                return error_expr(n->span);
            }
            if (s->kind != Symbol::Kind::fn) {
                D.error("S011", callee->span, "this is not a function, so it can't be called");
                return error_expr(n->span);
            }
            method_form_style(*s, n);
            if (s->generic) return generic_call(*s, n, {});
            fn = s->fn;
        } else if (Type *t = as_type_name(f->base)) {
            if (auto *iv = dyn_cast<InterfaceType>(t)) {
                fn = iface_static_call(iv, f, n, args);
                if (!fn) return error_expr(n->span);
                skip = 1;
                goto have_fn;
            }
            // Type.function(…)：类型上的函数，参数全写
            auto *st = dyn_cast<NamedType>(t);
            fn = method_of(st, f->name);
            if (st && !fn)
                if (const FnDecl *gf = generic_method(st, f->name)) return generic_method_call(st, gf, n, nullptr, f->base->span);
            if (!fn) {
                D.error("S012", f->name_span, "'" + type_name(t) + "' has no function '" + f->name + "'");
                return error_expr(n->span);
            }
        } else {
            seq_chain_style(n, f);
            // x.method(…)：第一个参数是 self，要指针时自动取地址
            hir::Expr *base = field_base(f);
            Type *bt = base->type;
            if (bt->kind == TK::error) return error_expr(n->span);
            // 接口值：经函数表调
            if (auto *iv = dyn_cast<InterfaceType>(bt)) return iface_method_call(iv, base, f, n);
            if (auto *p = dyn_cast<PointerType>(bt); p && !p->many)
                if (auto *iv = dyn_cast<InterfaceType>(p->elem)) return iface_method_call(iv, P.make<hir::Deref>(iv, base->span, base), f, n);
            NamedType *st = dyn_cast<NamedType>(bt);
            Type *recv_t = bt;
            if (auto *p = dyn_cast<PointerType>(bt); p && !p->many) st = dyn_cast<NamedType>(p->elem), recv_t = p->elem;
            if ((fn = method_of(st, f->name))) {
            } else if (const FnDecl *gf = generic_method(st, f->name)) return generic_method_call(st, gf, n, base, f->base->span);
            else fn = default_for(recv_t, f->name); // 接口的默认实现（在默认实现里、或者 where 约束了这个类型）
            if (!fn && !st) // 内建的类型（切片、数组、字符串）：std 给它挂的方法，接收者当第一个实参
                if (hir::Expr *recv = builtin_receiver(base, f->base->span))
                    if (Symbol *s = builtin_method(recv->type, f->name)) {
                        if (s->generic) return generic_call(*s, n, {recv});
                        fn = s->fn;
                        if (!fn || !fn->type || fn->type->params.empty()) return error_expr(n->span);
                        args.push_back(coerce(recv, fn->type->params[0]));
                        goto have_fn;
                    }
            if (!fn) {
                if (auto *sst = dyn_cast_or_null<StructType>(st); sst && has_member(sst, f->name)) { // self.on_tick(n)：字段里的 Fn / *fn
                    int i = sst->field_index(f->name);
                    hir::Expr *b = isa<PointerType>(bt) ? (hir::Expr *)P.make<hir::Deref>(sst, base->span, base) : base;
                    return call_value(P.make<hir::FieldRef>(sst->fields[(size_t)i].type, f->span, b, (unsigned)i), n);
                }
                // 切片上的方法来自 std（std.core.str、std.core.slice）：程序一个 std.core 的模块都没 import 时它们不在
                bool no_std = isa<SliceType>(bt) && !std_decl("std.core.collections.slice", "contains");
                D.error("S012", f->name_span, type_name(bt) + " has no method '" + f->name + "'" + (no_std ? " (methods on slices and strings come from std: import std.core.str)" : ""));
                return error_expr(n->span);
            }
            if (f->name == "deinit" || fn->releases) // x.deinit()（常在 defer 里）、@releases 的方法（t.join()）：S106 不管它了
                if (auto *r = dyn_cast<hir::LocalRef>(base)) r->local->released = true;
            if (fn->type->params.empty()) {
                D.error("S012", f->name_span, "'" + st->display + "." + f->name + "' has no self parameter; call it as '" + st->display + "." + f->name + "(…)'");
                return error_expr(n->span);
            }
            bool no_self = false;
            hir::Expr *self = self_arg(base, fn->type->params[0], st, f->base->span, f->name, &no_self);
            if (no_self) D.error("S012", f->name_span, "'" + st->display + "." + f->name + "' has no self parameter; call it as '" + st->display + "." + f->name + "(…)'");
            if (!self) return error_expr(n->span);
            args.push_back(self);
        }
    } else {
        return call_value(check(callee, nullptr), n); // f(x)：Fn / *fn 的值
    }
have_fn:
    if (!fn || !fn->type) return error_expr(n->span);
    if (fn->decl) deprecated_use(deprecated_decl(fn->decl), fn->decl->name, callee->span);
    if (skip == 0 && wants_paste(fn, n, args.size())) return paste_call(fn, n, args); // inline fn + 尾随块 / 表达式 lambda：贴进来
    if (n->trailing) {
        D.error("S010", n->trailing->span, "a trailing block goes to an 'inline fn' whose last parameter is 'Fn'; '" + fn->display + "' isn't one");
        return error_expr(n->span);
    }
    if (fn->owner && fn->module != unit_ && fn->decl && !fn->decl->is_pub) {
        D.error("S017", callee->span, "'" + fn->display + "' is not pub");
        D.note(fn->decl->name_span, "declared here");
        return error_expr(n->span);
    }
    use(fn);
    if (fn->owner && !fn->body && !W.shadow) W.first_call.try_emplace(fn, n->span); // 方法体里报错时附注指到这里
    const std::vector<Type *> &params = fn->type->params;
    size_t want = params.size() - args.size();
    size_t self_n = args.size();
    size_t given = n->args.size() - skip;
    // 少给的尾巴上的参数用默认值（在函数所在的模块里算，syntax.md 第 4 节）
    size_t need = want;
    while (need > 0 && fn->decl && need + self_n - 1 < fn->decl->params.size() && fn->decl->params[need + self_n - 1].value) need--;
    if ((given > want && !fn->variadic) || given < need) {
        std::string range = need == want ? std::to_string(want + skip) : std::to_string(need + skip) + " to " + std::to_string(want + skip);
        D.error("S010", n->span, "'" + fn->display + "' takes " + range + (fn->variadic ? " or more" : "") + " argument" + (want + skip == 1 ? "" : "s") + ", got " + std::to_string(n->args.size()));
        return error_expr(n->span);
    }
    for (size_t k = skip; k < n->args.size(); k++) {
        if (args.size() >= params.size()) { // extern fn 的 ... 部分
            args.push_back(c_vararg(n->args[k]));
            continue;
        }
        args.push_back(expr(n->args[k], params[args.size()]));
    }
    while (args.size() < params.size()) args.push_back(call_default(fn, args.size(), params[args.size()], n->span));
    return P.make<hir::Call>(fn->type->ret, n->span, fn, std::move(args));
}

// 调用处补上没写的参数（syntax.md 第 4 节）：默认值在函数所在的模块里查；默认值是 #src() 的（at: builtin.Src = #src()）
// 给调用处的位置和调用方的函数（同 C# 的 CallerLineNumber、Swift 的 #line，用户 2026-12-11 定）
hir::Expr *Checker::call_default(hir::Function *fn, size_t index, Type *type, Span call) {
    auto *b = fn->decl && index < fn->decl->params.size() ? dyn_cast_or_null<BuiltinCall>(fn->decl->params[index].value) : nullptr;
    if (b && b->name == "src" && b->args.empty()) return src_value(call);
    return W.mods[fn->module]->default_arg(fn, index, type);
}

// builtin.Src{ .file, .line, .func }：s 这个位置和正在查的函数
hir::Expr *Checker::src_value(Span s) {
    const SourceFile &f = D.sources().get(s.file);
    auto str = [&](std::string v) { return P.make<hir::StrConst>(T.slice(T.u8_t(), true), s, std::move(v)); };
    return P.make<hir::StructInit>(T.src_t(), s, std::vector<hir::Expr *>{str(f.path), P.make<hir::IntConst>(T.int_t(32, false), s, APInt(32, f.line_of(s.begin))), str(cur_fn_ ? cur_fn_->display : "")});
}

// 交给 C 的 ... 的实参：照 C 的默认提升（不到 32 位的整数和 bool 变 i32 / u32、f32 变 f64、没写类型的整数是 i32、浮点是 f64）；
// 只收数和指针（结构体、切片这些经 ... 传不对，syntax.md 第 17.2 节）
hir::Expr *Checker::c_vararg(const Node *n) {
    hir::Expr *e = check(n, nullptr);
    Type *t = e->type;
    if (t->kind == TK::error) return e;
    if (t->kind == TK::untyped_int) return coerce(e, T.int_t(32, true));
    if (t->kind == TK::untyped_float) return coerce(e, T.float_t(64));
    if (t->kind == TK::bool_) return P.make<hir::Cast>(T.int_t(32, true), e->span, hir::CastKind::bool_to_int, e, false);
    if (auto *ft = dyn_cast<FloatType>(t)) return ft->bits >= 64 ? e : P.make<hir::Cast>(T.float_t(64), e->span, hir::CastKind::float_resize, e, false);
    if (IntType *it = int_repr(t)) {
        if (it->bits < 32) return P.make<hir::Cast>(T.int_t(32, it->is_signed), e->span, hir::CastKind::int_resize, e, false);
        if (it->bits == 32 || it->bits == 64) return e;
    }
    if (isa<PointerType>(t) || (isa<OptionalType>(t) && cast<OptionalType>(t)->is_pointer())) return e;
    if (is_string(t)) { // "…" 给 %s：字面量本来就以 0 结尾，传它的指针
        if (isa<hir::StrConst>(e)) return P.make<hir::Cast>(T.pointer(T.u8_t(), true, true), e->span, hir::CastKind::slice_ptr, e, false);
        D.error("S002", n->span, "a slice can't go through '...'; pass a 0-terminated pointer (a string literal, or 'mem.dupe_z(a, s)')");
        return error_expr(n->span);
    }
    D.error("S002", n->span, "only numbers and pointers go through a C function's '...', found " + type_name(t));
    return error_expr(n->span);
}

// try e：e 是错误时记一处追踪、原样往上交（函数要返回错误联合，错误集要装得下），不是时是它的值
hir::Expr *Checker::try_expr(const Try *n, Type *expected) {
    hir::Expr *a = check(n->value, is_fn_box(n->value) ? expected : nullptr); // try #fn_box(…)：它要知道是哪种 Fn
    auto *eu = dyn_cast<ErrorUnionType>(a->type);
    if (!eu) {
        if (a->type->kind != TK::error) D.error("S002", n->span, "'try' needs an error union, found " + type_name(a->type));
        return error_expr(n->span);
    }
    PasteFrame *pf = paste_target(); // inline fn 里的 try：出错时写结果、跳出贴进来的代码（跑它的 errdefer）
    Type *ret_t = pf ? pf->ret : body_ret(cur_fn_);
    auto *fu = dyn_cast<ErrorUnionType>(ret_t);
    if (!fu && ret_t->kind != TK::error)
        D.error("S020", n->span, std::string("'try' passes the error on: the ") + (pf ? "inline " : "") + "function must return an error union ('!T')");
    if (defer_depth_) D.error("S013", n->span, "'try' can't leave a defer block");
    hir::Local *tmp = hidden_local("__res", eu, n->value->span, false);
    auto ref = [&] { return P.make<hir::LocalRef>(n->value->span, tmp); };
    auto *pre = P.make<hir::Block>(n->span);
    pre->stmts.push_back(P.make<hir::VarStmt>(n->value->span, tmp, a));
    if (fu) {
        hir::Expr *code = coerce(P.make<hir::ErrCode>(eu->set, n->span, ref()), fu->set);
        auto *up = P.make<hir::Block>(n->span);
        up->stmts.push_back(P.make<hir::ErrTraceStmt>(n->span, false));
        if (pf && pf->result) {
            up->stmts.push_back(P.make<hir::AssignStmt>(n->span, P.make<hir::LocalRef>(n->span, pf->result), P.make<hir::ErrWrapErr>(fu, n->span, code)));
            auto *br = P.make<hir::BreakStmt>(n->span, pf->exit);
            br->path = hir::ErrPath::err;
            br->code = P.make<hir::ErrCode>(fu->set, n->span, P.make<hir::LocalRef>(n->span, pf->result));
            up->stmts.push_back(br);
        } else {
            up->stmts.push_back(P.make<hir::ReturnStmt>(n->span, P.make<hir::ErrWrapErr>(fu, n->span, code), hir::ErrPath::err));
        }
        pre->stmts.push_back(P.make<hir::IfStmt>(n->span, P.make<hir::ErrIsErr>(T.bool_t(), n->span, ref()), up, nullptr));
    }
    hir::Expr *v = eu->payload->kind == TK::void_ ? (hir::Expr *)P.make<hir::Undef>(T.void_t(), n->span) : P.make<hir::ErrValue>(eu->payload, n->span, ref());
    return P.make<hir::StmtExpr>(eu->payload, n->span, pre, v);
}

// e catch b / e catch |err| b：e 是错误时是 b（err 是那个错误），不是时是 e 的值；E!void 的是一句语句（f() catch {}）
// x.!：取 E!T 的值，出错就停（syntax.md 第 10 节，用户 2026-12-11 定，同 Swift 的 try!、Kotlin 的 !!）：所有档都查，
// 打出错误名、错误返回追踪和调用栈。和 catch unreachable 不同：那是“不会出错”，release 档不查
hir::Expr *Checker::unwrap_error(const UnwrapError *n) {
    hir::Expr *a = check(n->base, nullptr);
    auto *eu = dyn_cast<ErrorUnionType>(a->type);
    if (!eu) {
        if (a->type->kind != TK::error) D.error("S002", n->span, "'.!' needs an error union, found " + type_name(a->type));
        return error_expr(n->span);
    }
    hir::Local *tmp = hidden_local("__res", eu, n->base->span, false);
    auto ref = [&] { return P.make<hir::LocalRef>(n->base->span, tmp); };
    auto *pre = P.make<hir::Block>(n->span);
    pre->stmts.push_back(P.make<hir::VarStmt>(n->base->span, tmp, a));
    hir::Expr *name = P.make<hir::ErrorName>(T.slice(T.u8_t(), true), n->span, P.make<hir::ErrCode>(eu->set, n->span, ref()));
    hir::Expr *stop = P.make<hir::Intrinsic>(T.noreturn_t(), n->span, hir::Intr::panic_error, std::vector<hir::Expr *>{name});
    pre->stmts.push_back(P.make<hir::IfStmt>(n->span, P.make<hir::ErrIsErr>(T.bool_t(), n->span, ref()), P.make<hir::ExprStmt>(n->span, stop), nullptr));
    if (eu->payload->kind == TK::void_) return P.make<hir::StmtExpr>(T.void_t(), n->span, pre, P.make<hir::Undef>(T.void_t(), n->span));
    return P.make<hir::StmtExpr>(eu->payload, n->span, pre, P.make<hir::ErrValue>(eu->payload, n->span, ref()));
}

hir::Expr *Checker::catch_expr(const Catch *n, Type *expected) {
    DepthGuard rt(runtime_depth_);
    // x catch oom()（自己写的 noreturn、不带参数）：写成 x.!（S114，syntax.md 第 24 节）；x 是后缀能接的写法时带改法
    if (auto *c = dyn_cast<Call>(n->rhs); c && !n->capture && c->args.empty() && !c->trailing)
        if (auto *id = dyn_cast<Ident>(c->callee); id && !find_local(id->name))
            if (Symbol *s = lookup_symbol(id->name, id->span); s && s->kind == Symbol::Kind::fn && !s->generic) {
                resolve(*s);
                if (s->fn && s->fn->type && s->fn->type->ret->kind == TK::noreturn) {
                    NK k = n->lhs->kind;
                    bool postfix = k == NK::call || k == NK::ident || k == NK::field || k == NK::index || k == NK::unwrap || k == NK::deref;
                    if (Diag *d = style(n->op_span.to(n->rhs->span), "stop on an error with 'x.!': it also prints where the error came from"); d && postfix)
                        d->fixes.push_back({"write '.!'", {{Span{n->span.file, n->lhs->span.end, n->span.end}, ".!"}}});
                }
            }
    hir::Expr *a = check(n->lhs, is_fn_box(n->lhs) ? expected : nullptr);
    auto *eu = dyn_cast<ErrorUnionType>(a->type);
    if (!eu) {
        if (a->type->kind != TK::error) D.error("S002", n->op_span, "'catch' needs an error union on the left, found " + type_name(a->type));
        return error_expr(n->span);
    }
    hir::Local *tmp = hidden_local("__res", eu, n->lhs->span, false);
    auto ref = [&] { return P.make<hir::LocalRef>(n->lhs->span, tmp); };
    auto *pre = P.make<hir::Block>(n->span);
    pre->stmts.push_back(P.make<hir::VarStmt>(n->lhs->span, tmp, a));
    hir::Expr *is_err = P.make<hir::ErrIsErr>(T.bool_t(), n->span, ref());
    auto code = [&] { return P.make<hir::ErrCode>(eu->set, n->span, ref()); };
    if (eu->payload->kind == TK::void_) {
        hir::Stmt *eb = n->capture ? capture_body(n->rhs, *n->capture, code()) : branch(n->rhs);
        pre->stmts.push_back(P.make<hir::IfStmt>(n->span, is_err, eb, nullptr));
        return P.make<hir::StmtExpr>(T.void_t(), n->span, pre, P.make<hir::Undef>(T.void_t(), n->span));
    }
    scopes_.emplace_back();
    auto *eb = P.make<hir::Block>(n->rhs->span);
    if (n->capture) bind_capture(*n->capture, code(), eb);
    // x catch null、要的是 ?T 的地方：结果是 ?T（同 Zig：出错时 null，没出错时包成可选）；值本来就是可选的（E!?T）时 null 直接落上去
    auto *want_opt = dyn_cast_or_null<OptionalType>(expected);
    bool to_opt = !isa<OptionalType>(eu->payload) && (isa<NullLit>(n->rhs) || (want_opt && want_opt->elem == eu->payload));
    hir::Expr *bv = check(n->rhs, to_opt ? T.optional(eu->payload) : eu->payload);
    Type *res_t = to_opt ? T.optional(eu->payload) : peer_slice(eu->payload, bv);
    hir::Expr *b = coerce(bv, res_t);
    scopes_.pop_back();
    if (!eb->stmts.empty()) b = P.make<hir::StmtExpr>(b->type, n->rhs->span, eb, b);
    hir::Expr *res = P.make<hir::IfExpr>(res_t, n->span, is_err, b, coerce(P.make<hir::ErrValue>(eu->payload, n->span, ref()), res_t));
    return P.make<hir::StmtExpr>(res_t, n->span, pre, res);
}

// x orelse y / x catch y 的结果类型：一般是 x 的值的类型；x 是 []T、y 是 []const T（比如字符串字面量）时是 []const T（同 Zig 的合成类型）
Type *Checker::peer_slice(Type *payload, const hir::Expr *rhs) {
    auto *ps = dyn_cast<SliceType>(payload);
    auto *rs = dyn_cast<SliceType>(rhs->type);
    if (ps && rs && !ps->is_const && rs->is_const && rs->elem == ps->elem) return T.slice(ps->elem, true, ps->zero_end && rs->zero_end);
    return payload;
}

// a orelse b：a 没有值时是 b（b 可以是 return / continue 这类走不到后面的，也可以是同样的 ?T）；a 只算一次
hir::Expr *Checker::orelse(const Binary *n) {
    DepthGuard rt(runtime_depth_);
    hir::Expr *a = check(n->lhs, nullptr);
    auto *ot = dyn_cast<OptionalType>(a->type);
    if (!ot) {
        if (a->type->kind != TK::error) D.error("S002", n->op_span, "'orelse' needs an optional on the left, found " + type_name(a->type));
        return error_expr(n->span);
    }
    hir::Local *tmp = hidden_local("__opt", ot, n->lhs->span, false);
    auto *pre = P.make<hir::Block>(n->span);
    pre->stmts.push_back(P.make<hir::VarStmt>(n->lhs->span, tmp, a));
    auto ref = [&] { return P.make<hir::LocalRef>(n->lhs->span, tmp); };
    hir::Expr *b = check(n->rhs, ot->elem);
    hir::Expr *has = P.make<hir::OptHas>(T.bool_t(), n->span, ref());
    hir::Expr *res = nullptr;
    if (b->type == ot) {
        res = P.make<hir::IfExpr>(ot, n->span, has, ref(), b);
    } else {
        Type *res_t = peer_slice(ot->elem, b);
        b = coerce(b, res_t);
        res = P.make<hir::IfExpr>(res_t, n->span, has, coerce(P.make<hir::OptValue>(ot->elem, n->span, ref(), false), res_t), b);
    }
    return P.make<hir::StmtExpr>(res->type, n->span, pre, res);
}

// n 的成员链里最里面（最左边）那一环还没处理的 ?.
const Field *Checker::pending_opt_link(const Node *n) const {
    const Field *found = nullptr;
    for (;;) {
        if (auto *f = dyn_cast<Field>(n)) {
            if (f->opt && !chain_base_.count(f)) found = f;
            n = f->base;
        } else if (auto *c = dyn_cast<Call>(n)) n = c->callee;
        else if (auto *i = dyn_cast<Index>(n)) n = i->base;
        else if (auto *s = dyn_cast<SliceExpr>(n)) n = s->base;
        else if (auto *u = dyn_cast<Unwrap>(n)) n = u->base;
        else if (auto *d = dyn_cast<Deref>(n)) n = d->base;
        else return found;
    }
}

// a?.b.c：a 先算、存进隐藏变量，有值时链接着在它的值上走，没有值时整条是 null；
// 链的末尾本来就是可选的不再包一层，是 void 的（w?.flush()）整条是一句语句
hir::Expr *Checker::opt_chain(const Node *n, const Field *link) {
    hir::Expr *o = check(link->base, nullptr);
    auto *ot = dyn_cast<OptionalType>(o->type);
    if (!ot) {
        if (o->type->kind != TK::error) {
            Diag &d = D.error("S002", link->name_span, "'?.' needs an optional on the left, found " + type_name(o->type) + " (write '.')");
            if (Span q = text_before(link->name_span, "?."); q.file) d.fixes.push_back({"write '.'", {{q, "."}}});
        }
        chain_base_[link] = error_expr(link->base->span); // 报过了：链接着查、不连着报
        hir::Expr *r = check(n, nullptr);
        chain_base_.erase(link);
        return r;
    }
    hir::Local *tmp = hidden_local("__opt", ot, link->base->span, false);
    auto ref = [&] { return P.make<hir::LocalRef>(link->base->span, tmp); };
    chain_base_[link] = P.make<hir::OptValue>(ot->elem, link->base->span, ref(), false);
    hir::Expr *r = check(n, nullptr);
    chain_base_.erase(link);
    auto *pre = P.make<hir::Block>(n->span);
    pre->stmts.push_back(P.make<hir::VarStmt>(link->base->span, tmp, o));
    hir::Expr *has = P.make<hir::OptHas>(T.bool_t(), n->span, ref());
    if (r->type->kind == TK::void_ || r->type->kind == TK::noreturn || r->type->kind == TK::error) {
        pre->stmts.push_back(P.make<hir::IfStmt>(n->span, has, P.make<hir::ExprStmt>(n->span, r), nullptr));
        return P.make<hir::StmtExpr>(r->type->kind == TK::error ? r->type : T.void_t(), n->span, pre, P.make<hir::Undef>(T.void_t(), n->span));
    }
    if (r->type->is_untyped()) r = coerce(r, r->type->kind == TK::untyped_int ? (Type *)T.int_t(64, true) : T.float_t(64));
    auto *rt = isa<OptionalType>(r->type) ? cast<OptionalType>(r->type) : T.optional(r->type);
    hir::Expr *some = r->type == rt ? r : P.make<hir::OptWrap>(rt, n->span, r);
    hir::Expr *res = P.make<hir::IfExpr>(rt, n->span, has, some, P.make<hir::OptNone>(rt, n->span));
    return P.make<hir::StmtExpr>(rt, n->span, pre, res);
}

// f.name 的左边：?. 链里已经取出来的值，或者照常查
hir::Expr *Checker::field_base(const Field *f) {
    auto it = chain_base_.find(f);
    return it != chain_base_.end() ? it->second : check(f->base, nullptr);
}

hir::Expr *Checker::if_expr(const If *n, Type *expected) {
    DepthGuard rt(runtime_depth_);
    if (!n->otherwise) {
        D.error("S002", n->span, "'if' used as a value needs an 'else'");
        return error_expr(n->span);
    }
    auto *pre = P.make<hir::Block>(n->span);
    hir::Expr *cond = nullptr, *payload = nullptr, *err = nullptr;
    if (n->capture || n->else_capture) {
        cond = cond_capture(n->cond, n->capture, n->else_capture, pre, payload, err);
        if (!cond) cond = P.make<hir::BoolConst>(T.bool_t(), n->span, false);
    } else {
        cond = expr(n->cond, T.bool_t());
        if (auto *k = dyn_cast<hir::BoolConst>(ct_known(cond))) {
            // 条件编译期就知道（builtin.os == .windows、常量）：同 if 语句，只查走得到的那支（另一支多半是别的平台的代码，
            // 生成它会引用这个平台没有的符号）；里面用到的变量算用过
            skipped(k->value ? n->otherwise : n->then);
            hir::Expr *v = check(k->value ? n->then : n->otherwise, expected);
            return expected ? coerce(v, expected) : v;
        }
    }
    // 一支是 null、没有期望的类型（const r = if (c) p else null;）：另一支的类型包成可选（syntax.md 第 9 节，用户 2026-12-11 定，同 Zig）。
    // null 在 then 那支时先查 else 那支，拿它的类型
    auto optional_of = [&](Type *t) -> Type * {
        if (t->kind == TK::error || t->kind == TK::noreturn || t->is_untyped() || isa<OptionalType>(t)) return t;
        return T.optional(t);
    };
    bool then_null = !expected && isa<NullLit>(n->then) && !isa<NullLit>(n->otherwise);
    // then 的捕获只在 then 里，else 的只在 else 里
    auto *tb = P.make<hir::Block>(n->then->span);
    auto *ebk = P.make<hir::Block>(n->otherwise->span);
    auto check_then = [&](Type *want) {
        scopes_.emplace_back();
        if (n->capture) bind_capture(*n->capture, payload, tb);
        hir::Expr *v = check(n->then, want);
        scopes_.pop_back();
        return v;
    };
    auto check_else = [&](Type *want) {
        scopes_.emplace_back();
        if (n->else_capture) bind_capture(*n->else_capture, err, ebk);
        hir::Expr *v = check(n->otherwise, want);
        scopes_.pop_back();
        return v;
    };
    hir::Expr *a = nullptr, *b = nullptr;
    if (then_null) {
        b = check_else(nullptr);
        if (b->type->kind != TK::error && !b->type->is_untyped() && b->type->kind != TK::noreturn) expected = optional_of(b->type);
        a = check_then(expected);
    } else {
        a = check_then(expected);
        bool a_open = a->type->is_untyped() || a->type->kind == TK::noreturn;
        if (!expected && !a_open && isa<NullLit>(n->otherwise)) expected = optional_of(a->type);
        b = check_else(expected ? expected : (a_open ? nullptr : a->type));
    }
    if (expected) {
        a = coerce(a, expected);
        b = coerce(b, expected);
    } else if (!unify(a, b, n->span)) {
        return error_expr(n->span);
    }
    Type *t = unified_type(a, b);
    if (t->is_untyped()) {
        D.error("S006", n->span, "both branches are literals; the 'if' needs a type to land on");
        return error_expr(n->span);
    }
    if (!tb->stmts.empty()) a = P.make<hir::StmtExpr>(a->type, n->then->span, tb, a);
    if (!ebk->stmts.empty()) b = P.make<hir::StmtExpr>(b->type, n->otherwise->span, ebk, b);
    hir::Expr *res = P.make<hir::IfExpr>(t, n->span, cond, a, b);
    return pre->stmts.empty() ? res : P.make<hir::StmtExpr>(t, n->span, pre, res);
}

// 同名的字段简写（syntax.md 第 5 节，用户 2026-12-11 定）：结构体字面量里按位置写的 .名字 就是 .名字 = 名字。
// 语法层分不出 .{ .x, .y } 是简写还是枚举字面量的元组，所以在这里按要的类型换：结构体（和没有期望类型、编译器造的结构体）换，元组、数组照旧
llvm::SmallVector<InitItem, 8> Checker::shorthand(llvm::ArrayRef<InitItem> items) {
    llvm::SmallVector<InitItem, 8> out(items.begin(), items.end());
    for (InitItem &it : out) {
        auto *e = it.name.empty() && !it.spread ? dyn_cast_or_null<EnumLit>(it.value) : nullptr;
        if (!e) continue;
        Span name{e->span.file, e->span.end - (u32)e->name.size(), e->span.end};
        it.name = e->name;
        it.name_span = name;
        it.value = P.make<Ident>(name, e->name);
    }
    return out;
}

hir::Expr *Checker::init(Type *t, llvm::ArrayRef<InitItem> items, Span span) {
    if (auto *ut = dyn_cast<UnionType>(t)) {
        // Shape{ .circle = 2 }：一个变体和它的载荷
        if (items.size() != 1 || items[0].name.empty()) {
            D.error("S002", span, "a union is initialized with one variant: '" + ut->display + "{ .name = … }'");
            return error_expr(span);
        }
        const InitItem &it = items[0];
        int i = ut->variant_index(it.name);
        if (i < 0) {
            D.error("S012", it.name_span, "'" + ut->display + "' has no variant '" + it.name + "'");
            return error_expr(span);
        }
        index_member(it.name_span, ut, it.name);
        Type *pt = ut->variants[(size_t)i].payload;
        if (pt->kind == TK::void_) {
            Diag &d = D.error("S002", it.name_span, "'." + it.name + "' carries no value; write '." + it.name + "'");
            std::string text = source_text(span);
            if (size_t brace = text.find('{'); brace != std::string::npos) {
                StringRef head = StringRef(text).take_front(brace).trim();
                std::string with = (head.empty() || head == "." ? std::string() : head.str()) + "." + it.name.str();
                d.fixes.push_back({"write '" + with + "'", {{span, with}}});
            }
            return error_expr(span);
        }
        return P.make<hir::UnionInit>(ut, span, (unsigned)i, expr(it.value, pt));
    }
    // 期望 ?T / E!T：按 T 查再包上（return .{ .x = 1 }; 在返回 ?Point 的函数里）
    if (auto *ot = dyn_cast<OptionalType>(t); ot && !ot->is_pointer()) return coerce(init(ot->elem, items, span), t);
    if (auto *eu = dyn_cast<ErrorUnionType>(t)) return coerce(init(eu->payload, items, span), t);
    if (auto *et = flags_enum(t)) return flags_value(et, items, span);
    if (auto *st = dyn_cast<StructType>(t); st && st->is_tuple()) {
        // 元组：按位置，个数要对上，元素按它的类型查
        for (const InitItem &it : items)
            if (!it.name.empty() || it.spread) {
                D.error("S002", it.name_span, "a tuple is initialized by position: '.{ a, b }'");
                return error_expr(span);
            }
        if (items.size() != st->fields.size()) {
            D.error("S002", span, type_name(st) + " has " + std::to_string(st->fields.size()) + " elements, the literal has " + std::to_string(items.size()));
            return error_expr(span);
        }
        std::vector<hir::Expr *> elems;
        for (size_t i = 0; i < items.size(); i++) elems.push_back(expr(items[i].value, st->fields[i].type));
        return P.make<hir::StructInit>(st, span, std::move(elems));
    }
    if (auto *st = dyn_cast<StructType>(t)) {
        resolve_named(st);
        llvm::SmallVector<InitItem, 8> expanded = shorthand(items);
        items = expanded;
        std::vector<hir::Expr *> fields(st->fields.size(), nullptr);
        auto *pre = P.make<hir::Block>(span);
        hir::Expr *base = nullptr;                    // ..x：没写的字段照它的（它先算，存进隐藏变量）
        const hir::StructInit *const_base = nullptr; // x 是常量结构体：直接拿它的字段（全局变量的初值要合成一个常量）
        bool had_spread = false;
        for (size_t k = 0; k < items.size(); k++) {
            const InitItem &it = items[k];
            if (it.spread) {
                had_spread = true;
                if (k != 0) D.error("S002", it.name_span, "'..x' goes first in the literal");
                hir::Expr *b = check(it.value, nullptr);
                if (b->type->kind == TK::error) continue;
                if (b->type != st) {
                    D.error("S002", it.value->span, "'..x' must be the same type as the literal (" + type_name(st) + "), found " + type_name(b->type));
                    continue;
                }
                if (auto *g = dyn_cast<hir::GlobalRef>(b); g && !g->global->is_mut && g->global->init && is_constant(g->global->init))
                    const_base = dyn_cast<hir::StructInit>(g->global->init);
                else if (auto *si = dyn_cast<hir::StructInit>(b); si && is_constant(si))
                    const_base = si;
                if (!base && !const_base) base = hoist(b, pre, "__base");
                continue;
            }
            if (it.name.empty()) {
                D.error("S002", it.value->span, "'" + st->display + "' is initialized by field name: '.{ .x = … }'");
                return error_expr(span);
            }
            int i = st->field_index(it.name);
            if (i < 0) {
                D.error("S012", it.name_span, "'" + st->display + "' has no field '" + it.name + "'");
                continue;
            }
            same_name_field(it);
            // 简写的 .x（shorthand 换出来的：值是位置一样的名字）：改名时拆成 .x = 新名 / .新名 = x
            bool sh = isa<Ident>(it.value) && it.value->span.file == it.name_span.file && it.value->span.begin == it.name_span.begin;
            index_member(it.name_span, st, it.name, sh);
            if (fields[(size_t)i]) {
                D.error("S003", it.name_span, "field '" + it.name + "' is initialized twice");
                continue;
            }
            Type *ft = st->fields[(size_t)i].type;
            if (st == T.struct_field_t() && i == 2) // #StructField 的 .default：.type 检查时就知道的话按它查
                if (auto *tv = dyn_cast_or_null<hir::TypeValue>(fields[1])) ft = tv->of;
            fields[(size_t)i] = expr(it.value, ft);
        }
        for (size_t i = 0; i < fields.size(); i++) {
            if (fields[i]) continue;
            if (const_base && i < const_base->fields.size()) fields[i] = const_base->fields[i];
            else if (base && st->backing) fields[i] = from_bits(to_bits(base, bits_type(st)), st->fields[i].type, st->bit_offset[i], span);
            else if (base) fields[i] = P.make<hir::FieldRef>(st->fields[i].type, span, base, (unsigned)i);
            else if (st->fields[i].default_value) fields[i] = st->fields[i].default_value;
            else {
                if (!had_spread) D.error("S002", span, "missing field '" + st->fields[i].name + "' of '" + st->display + "'");
                fields[i] = error_expr(span);
            }
        }
        if (st->backing) return with_pre(pre, packed_value(st, fields, span)); // packed struct：一个整数
        return with_pre(pre, P.make<hir::StructInit>(st, span, std::move(fields)));
    }
    if (elems_inline(t)) { // 数组、向量；矩阵按列主序写（一列一列，和内存里的样子一样）
        auto *vt = dyn_cast<VectorType>(t);
        Type *elem = vt ? vt->elem : cast<ArrayType>(t)->elem;
        u64 len = vt ? vt->len : cast<ArrayType>(t)->len;
        std::vector<hir::Expr *> elems;
        for (const InitItem &it : items) {
            if (!it.name.empty()) {
                D.error("S002", it.name_span, std::string(vt ? "a vector" : "an array") + " is initialized by position: '.{ 1, 2, 3 }'");
                return error_expr(span);
            }
            elems.push_back(expr(it.value, elem));
        }
        if (elems.size() != len) {
            D.error("S002", span, type_name(t) + " needs " + std::to_string(len) + " elements, got " + std::to_string(elems.size()));
            return error_expr(span);
        }
        return P.make<hir::ArrayInit>(t, span, std::move(elems));
    }
    D.error("S002", span, "'.{ … }' can't initialize " + type_name(t));
    return error_expr(span);
}

} // namespace bs::sema

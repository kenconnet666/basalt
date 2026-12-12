// 声明的解析：类型的字段 / 枚举成员 / 联合变体、类型里的声明、函数的签名、全局变量
#include "sema/check/checker.h"

namespace bs::sema {

// error { a, b }：每个名字登记进全程序的错误表
ErrorSetType *Checker::error_set(const ErrorSetExpr *es, std::string display) {
    std::vector<std::string> names;
    for (size_t i = 0; i < es->names.size(); i++) {
        StringRef nm = es->names[i];
        if (nm.empty()) continue;
        if (std::find(names.begin(), names.end(), nm.str()) != names.end()) {
            D.error("S003", es->spans[i], "'" + nm + "' is listed twice in the error set");
            continue;
        }
        names.push_back(nm.str());
        note_error(nm);
        check_error_name(nm, es->spans[i]);
        if (W.opts.index) {
            index_decl(es->spans[i], nm, SymbolKind::enum_member);
            W.error_decls.try_emplace(nm, name_in(es->spans[i], nm));
        }
    }
    return T.new_error_set(std::move(names), std::move(display));
}

NamedType *Checker::new_named(const ContainerTypeExpr *decl, StringRef name, Span name_span) {
    NamedType *t = nullptr;
    switch (decl->ckind) {
    case ContainerKind::struct_: t = T.new_struct(); break;
    case ContainerKind::enum_: t = T.new_enum(); break;
    case ContainerKind::union_: t = T.new_union(); break;
    }
    t->decl = decl;
    t->display = name.str();
    t->name = prefix_ + "." + name.str();
    t->span = decl->span;
    t->name_span = name_span;
    if (auto *st = dyn_cast<StructType>(t)) P.structs.push_back(st);
    return t;
}

// 先定字段 / 成员 / 变体，再定方法的签名（方法里可能用到这个类型自己）
void Checker::resolve_named(NamedType *t) {
    if (t->state != NamedType::State::unresolved) return;
    t->state = NamedType::State::resolving;
    NamedType *outer = cur_struct_;
    Env *outer_env = env_;
    cur_struct_ = t;
    env_ = type_env_.lookup(t); // 泛型类型的实例：它的绑定；别的是空
    // 类型里的 const / var / 套的类型先登记（只登记，用到才解析）：字段、变体的类型里能直接写后面声明的里层类型（root: ?*Node）；
    // 枚举的先定成员（登记时要查重名）
    if (auto *st = dyn_cast<StructType>(t)) {
        register_member_vars(t);
        resolve_fields(st);
    } else if (auto *et = dyn_cast<EnumType>(t)) {
        resolve_members(et);
        register_member_vars(t);
    } else {
        register_member_vars(t);
        resolve_variants(cast<UnionType>(t));
    }
    resolve_decls(t);
    cur_struct_ = outer;
    env_ = outer_env;
    t->state = NamedType::State::resolved;
    if (W.opts.decls_only) return; // 属性（@derive、@delegate、@layout……）是自举的后一步
    if (auto *st = dyn_cast<StructType>(t)) apply_delegates(st); // 自己写了的方法都登记了：它们不生成
    apply_type_attrs(t); // @derive 要字段的类型都定了、手写的方法都登记了
}

bool Checker::has_member(const NamedType *t, StringRef n) {
    if (auto *st = dyn_cast<StructType>(t)) return st->field_index(n) >= 0;
    if (auto *et = dyn_cast<EnumType>(t)) return et->member_index(n) >= 0;
    return cast<UnionType>(t)->variant_index(n) >= 0;
}

// pub const capacity: usize = 4; pub var made: u32 = 0; pub const Item = T; pub const Guard = struct { … };：先登记，用到时解析
void Checker::register_member_vars(NamedType *t) {
    for (Node *d : t->decl->decls) {
        auto *v = dyn_cast<VarDecl>(d);
        if (!v) continue;
        TypeMembers &m = W.members[t];
        m.unit = unit_;
        if (auto *et = dyn_cast<EnumType>(t); et && et->member_index(v->name) >= 0) { // .red 就含糊了
            D.error("S003", et->members[(size_t)et->member_index(v->name)].span,
                    "'" + v->name + "' is both a member and a declaration of '" + t->display + "' ('." + v->name + "' would be ambiguous)");
            continue;
        }
        if (m.syms.count(v->name)) {
            D.error("S003", v->name_span, "'" + v->name + "' is declared twice in '" + t->display + "'");
            continue;
        }
        Symbol s{};
        s.kind = Symbol::Kind::global;
        s.decl = v;
        s.is_pub = v->is_pub;
        s.owner = unit_;
        s.span = v->name_span;
        m.syms[v->name] = s;
    }
}

// 类型里登记过叫 name 的 const / var / 套的类型（不解析）
bool Checker::type_member_declared(NamedType *t, StringRef name) {
    auto it = W.members.find(t);
    return it != W.members.end() && it->second.syms.count(name);
}

void Checker::resolve_decls(NamedType *t) {
    for (Node *d : t->decl->decls) {
        if (auto *f = dyn_cast<FnDecl>(d); f && is_operator_name(f->name)) {
            add_operator(t, f);
        } else if (auto *f = dyn_cast<FnDecl>(d)) {
            if (t->methods.count(f->name) || has_member(t, f->name) || generic_method(t, f->name) || type_member_declared(t, f->name)) {
                D.error("S003", f->name_span, "'" + f->name + "' is declared twice in '" + t->display + "'");
                continue;
            }
            // 泛型的方法：签名里的类型要等实参（先解析的话 Object(Merged(F, G), T) 这样的会一直造新的实例），调用时造
            if (llvm::any_of(f->params, [&](const Param &p) { return compile_time_param(p) || has_infer(p.type); })) {
                TypeMembers &m = W.members[t];
                m.unit = unit_;
                m.generic_fns[f->name] = f;
                index_decl(f->name_span, f->name, SymbolKind::method);
                continue;
            }
            // 泛型类型实例的方法用到才定签名、查体（同 C++ 类模板的成员函数）：签名里会造新的实例
            // （Seq(I).filter 返回 Seq(Filter(I))），一造实例就定全部签名的话会一直造下去；用不到的也不白查、白生成
            bool lazy = env_ != nullptr;
            hir::Function *fn = new_function(f, t, !lazy);
            t->methods[f->name] = fn;
            if (lazy) fn->sig_pending = true;
            else resolve_signature(fn);
        } else if (isa<VarDecl>(d)) {
            // register_member_vars 登记过了
        } else if (isa<UseDecl>(d)) {
            D.error("S027", d->span, "'use' goes inside an interface (it brings in another interface's methods)");
        } else if (auto *u = dyn_cast<Unsupported>(d)) {
            unsupported(u->span, u->what);
        } else {
            unsupported(d->span, std::string("this can't be declared inside a ") + t->decl->kind_name() +
                                     " (a type holds fields, 'const' / 'var' / 'fn' declarations and nested types)");
        }
    }
    name_overloads(t);
}

// 类型里的常量、变量、类型别名：在类型所在模块的 Checker 里、带着实例的绑定解析；没有是空
Symbol *Checker::type_member(NamedType *t, StringRef name) {
    auto it = W.members.find(t);
    if (it == W.members.end()) return nullptr;
    auto s = it->second.syms.find(name);
    if (s == it->second.syms.end()) return nullptr;
    W.mods[it->second.unit]->resolve_member(t, s->second);
    return &s->second;
}

void Checker::resolve_member(NamedType *t, Symbol &s) {
    if (s.state == Symbol::State::done) return;
    if (s.state == Symbol::State::resolving) {
        D.error("S015", s.decl->span, "this declaration depends on itself");
        return;
    }
    s.state = Symbol::State::resolving;
    NamedType *outer = cur_struct_;
    Env *outer_env = env_;
    cur_struct_ = t;
    env_ = type_env_.lookup(t);
    auto *v = cast<VarDecl>(s.decl);
    if (auto *ce = dyn_cast_or_null<ContainerTypeExpr>(v->value); ce && v->is_const && !v->type) {
        // pub const Guard = struct { … };：类型里套的类型（Mutex.Guard）。泛型实例里的带着实例的绑定（能用 T），名字跟着实例
        NamedType *nt = new_named(ce, t->display + "." + v->name.str(), v->name_span);
        nt->name = t->name + "." + v->name.str();
        if (env_) type_env_[nt] = env_;
        outer_types_[nt] = t; // 它的方法里直接写的名字也查外面的类型（self: *Guard）
        s.kind = Symbol::Kind::type;
        s.type = nt;
        s.state = Symbol::State::done; // 它的方法里又写到它自己（Guard{ … }）：先登记好
        resolve_named(nt);
    } else if (Type *at = v->is_const && !v->type ? alias_type(v->value) : nullptr) {
        s.kind = Symbol::Kind::type;
        s.type = at;
        index_alias_decl(v, at);
    } else {
        resolve_global(s, t);
    }
    cur_struct_ = outer;
    env_ = outer_env;
    s.state = Symbol::State::done;
}

// 一个表达式写的是不是类型（类型别名 const Item = T; 的右边）：是就给出类型，不是给空（不报错）
Type *Checker::alias_type(const Node *n) {
    if (!n) return nullptr;
    switch (n->kind) {
    case NK::ptr_type: case NK::slice_type: case NK::array_type: case NK::optional_type: case NK::error_union_type: case NK::self_type:
        return resolve_type(n);
    case NK::ident: {
        StringRef name = cast<Ident>(n)->name;
        if (Binding *b = bound(name)) {
            if (b->type) index_binding(n->span, name, *b);
            return b->type;
        }
        if (Type *t = T.builtin(name)) return t;
        if (find_local(name)) return nullptr;
        if (Symbol *m = member_here(name)) {
            if (m->kind != Symbol::Kind::type) return nullptr;
            index_type(n->span, m);
            return m->type;
        }
        Symbol *s = lookup_symbol(name, n->span);
        if (s && s->kind == Symbol::Kind::global) resolve(*s);
        return s && s->kind == Symbol::Kind::type ? resolve_type(n) : nullptr;
    }
    case NK::field: case NK::call: return as_type_name(n);
    case NK::builtin_call: { // const F8 = #Vector(8, f32); / const M4 = #Matrix(4, 4, f32);
        StringRef b = cast<BuiltinCall>(n)->name;
        return b == "Vector" || b == "Matrix" ? resolve_type(n) : nullptr;
    }
    case NK::if_expr: { // const Slot = if (builtin.profile) On else Off;：条件编译期就知道，只看选中的那支（同 Zig：另一支可以是别的平台才有的类型）
        auto *i = cast<If>(n);
        if (!i->otherwise || i->capture || i->else_capture || W.opts.decls_only) return nullptr; // 只解析声明：条件不算
        hir::Expr *c = fold(check(i->cond, T.bool_t()), i->cond->span);
        auto *b = dyn_cast_or_null<hir::BoolConst>(c);
        if (!b) return nullptr;
        return alias_type(b->value ? i->then : i->otherwise);
    }
    default: return nullptr;
    }
}

// 只解析声明（decls_only）时只算字面量、泛型实例绑的值和它们的一元 / 二元运算：常量的名字要全局变量的初值（那时还没查），
// 别的给 <error> 不报（自举的对照里 basalt 那边记成还没移植、整个模块不比）
bool Checker::literal_only(const Node *n) {
    switch (n->kind) {
    case NK::int_lit: case NK::char_lit: case NK::bool_lit: case NK::string_lit: return true;
    case NK::unary: return literal_only(cast<Unary>(n)->operand);
    case NK::binary: return literal_only(cast<Binary>(n)->lhs) && literal_only(cast<Binary>(n)->rhs);
    case NK::ident: {
        Binding *b = bound(cast<Ident>(n)->name);
        return b && b->value;
    }
    default: return false;
    }
}

// 枚举成员的值先按 128 位存（标签最宽 128 位）：没落地的常量按有符号截到 128 位，有类型的按它的符号扩到 128 位
APInt Checker::to128(const APInt &v, const Type *t) { return widen(v, t, 128); }

// 按 t 的符号扩（或截）到 bits 位：没落地的常量是有符号的
APInt Checker::widen(const APInt &v, const Type *t, unsigned bits) {
    if (IntType *it = int_repr(t); it && !it->is_signed) return v.zextOrTrunc(bits);
    return v.sextOrTrunc(bits);
}

// enum(u8) { red, green = 5, blue }：写了值的按写的（编译期常量），没写的是上一个加一；不写标签类型时按值的范围选最小的
void Checker::resolve_members(EnumType *et) {
    const ContainerTypeExpr *d = et->decl;
    et->flags = has_type_attr(et, "flags"); // @flags：每个成员是一位（syntax.md 第 7.1 节）
    IntType *tag = nullptr;
    if (d->tag) {
        Type *t = resolve_type(d->tag);
        tag = dyn_cast<IntType>(t);
        if (!tag && t->kind != TK::error) D.error("S002", d->tag->span, "an enum's tag type must be an integer, found " + type_name(t));
        if (tag && tag->bits > 128) { // 成员的值按 128 位存
            D.error("S007", d->tag->span, "an enum's tag is at most 128 bits, found " + type_name(tag));
            tag = nullptr;
        }
        if (tag && et->flags && tag->is_signed) {
            D.error("S018", d->tag->span, "a '@flags' enum's tag must be unsigned, found " + type_name(tag));
            tag = nullptr;
        }
    }
    APInt next(128, 0);
    for (const FieldDecl &f : d->fields) {
        check_name(f.name, f.span, "enum member", false);
        if (f.type) D.error("S002", f.type->span, "an enum member has no type (a union's variants carry values)");
        const std::string *dep = member_attrs(f.attrs, "an enum member");
        APInt v = next;
        if (et->flags) { // 第几个成员就是第几位，不能写值
            if (f.value) D.error("S002", f.value->span, "a '@flags' member has no value: its position is its bit");
            v = APInt(128, 1).shl((unsigned)std::min<size_t>(et->members.size(), 127));
        } else if (f.value && !W.opts.decls_only) {
            hir::Expr *e = check(f.value, nullptr);
            if (auto c = const_int(e)) v = to128(*c, e->type);
            else if (e->type->kind != TK::error) D.error("S019", f.value->span, "an enum member's value must be a compile-time integer");
        }
        if (et->member_index(f.name) >= 0) {
            D.error("S003", f.span, "'" + f.name + "' is declared twice in '" + et->display + "'");
            continue;
        }
        for (const EnumMember &m : et->members)
            if (m.value == v) {
                D.error("S003", f.span, "'" + f.name + "' has the same value (" + llvm::toString(v, 10, true) + ") as '" + m.name + "'");
                break;
            }
        et->members.push_back({f.name.str(), v, f.span, dep});
        index_decl(f.span, f.name, SymbolKind::enum_member);
        next = v + 1;
    }
    if (et->flags) { // 成员最多是标签的位数；不写标签时按个数选
        size_t n = et->members.size();
        if (tag && n > tag->bits) {
            D.error("S007", d->tag->span, "'" + et->display + "' has " + std::to_string(n) + " flags, more than the " + std::to_string(tag->bits) + " bits of " + type_name(tag));
            tag = nullptr;
        }
        if (!tag) {
            if (n > 64) D.error("S007", d->span, "'" + et->display + "' has " + std::to_string(n) + " flags, more than 64");
            tag = T.int_t(n <= 8 ? 8 : n <= 16 ? 16 : n <= 32 ? 32 : 64, false);
        }
        for (EnumMember &m : et->members) m.value = m.value.trunc(tag->bits);
        et->tag = tag;
        return;
    }
    if (!tag) {
        APInt lo(128, 0), hi(128, 0);
        for (const EnumMember &m : et->members) {
            if (m.value.slt(lo)) lo = m.value;
            if (m.value.sgt(hi)) hi = m.value;
        }
        bool sg = lo.isNegative();
        for (u16 bits : {8, 16, 32, 64}) {
            tag = T.int_t(bits, sg);
            if (fits(lo, tag) && fits(hi, tag)) break;
        }
    }
    et->tag = tag ? tag : T.u8_t();
    for (EnumMember &m : et->members) {
        if (tag && !fits(m.value, tag))
            D.error("S007", m.span, "'" + m.name + "' = " + llvm::toString(m.value, 10, true) + " doesn't fit in " + type_name(tag));
        m.value = m.value.trunc(et->tag->bits);
    }
}

// union(enum) { circle: f32, none }：变体的载荷类型（没有的是 void）；标签是编译器造的枚举，或者 union(E) 给的枚举（变体和成员一一对应）
void Checker::resolve_variants(UnionType *ut) {
    const ContainerTypeExpr *d = ut->decl;
    EnumType *tag = nullptr;
    if (d->tag) {
        Type *t = resolve_type(d->tag);
        tag = dyn_cast<EnumType>(t);
        if (!tag && t->kind != TK::error) D.error("S002", d->tag->span, "a union's tag must be an enum ('union(enum)' makes one), found " + type_name(t));
    } else if (!d->tag_enum) {
        unsupported(d->span, "basalt's unions carry their tag: write 'union(enum) { … }' (or 'union(Tag)' with your own enum); C's untagged unions come in through C headers");
    }
    std::vector<UnionVariant> vars;
    for (const FieldDecl &f : d->fields) {
        check_name(f.name, f.span, "union variant", false);
        bool dup = false;
        for (const UnionVariant &v : vars) dup = dup || v.name == f.name;
        if (dup) {
            D.error("S003", f.span, "'" + f.name + "' is declared twice in '" + ut->display + "'");
            continue;
        }
        if (f.value) D.error("S002", f.value->span, "a union variant has no value; write its payload type: '" + f.name + ": T'");
        for (const Attr &a : f.attrs) other_attr(a, "a union variant");
        Type *pt = T.void_t();
        if (auto *ce = dyn_cast_or_null<ContainerTypeExpr>(f.type)) { // rect: struct { w: f32, h: f32 }：变体的载荷能就地写类型
            NamedType *pn = new_named(ce, ut->display + "." + f.name.str(), f.span);
            resolve_named(pn);
            pt = pn;
        } else if (f.type) {
            pt = resolve_type(f.type);
        }
        if (contains_by_value(pt, ut)) {
            D.error("S015", f.span, "'" + ut->display + "' contains itself by value through variant '" + f.name + "'; use a pointer");
            pt = T.error();
        }
        vars.push_back({f.name.str(), pt, f.span});
        index_decl(f.span, f.name, SymbolKind::enum_member);
    }
    if (tag) {
        // 按枚举成员的顺序排；对不上的报
        std::vector<UnionVariant> ordered;
        for (const EnumMember &m : tag->members) {
            auto it = std::find_if(vars.begin(), vars.end(), [&](const UnionVariant &v) { return v.name == m.name; });
            if (it == vars.end()) {
                D.error("S021", d->span, "union(" + tag->display + ") doesn't have a variant for '" + m.name + "'");
                ordered.push_back({m.name, T.void_t(), m.span});
            } else {
                ordered.push_back(*it);
            }
        }
        for (const UnionVariant &v : vars)
            if (tag->member_index(v.name) < 0) D.error("S012", v.span, "'" + tag->display + "' has no member '" + v.name + "'");
        vars = std::move(ordered);
    } else {
        // 编译器造的标签枚举：成员就是变体，值从 0 起
        tag = T.new_enum();
        tag->display = ut->display + ".Tag";
        tag->name = ut->name + ".Tag";
        tag->span = ut->span;
        tag->state = NamedType::State::resolved;
        size_t n = vars.size();
        tag->tag = T.int_t(n <= 0x100 ? 8 : n <= 0x10000 ? 16 : 32, false);
        for (size_t i = 0; i < n; i++) tag->members.push_back({vars[i].name, APInt(tag->tag->bits, i), vars[i].span});
    }
    ut->tag = tag;
    ut->variants = std::move(vars);
}

void Checker::resolve_fields(StructType *st) {
    // 类型上的 @align(n)：布局算大小时就要，在这里读（别的类型属性在 apply_type_attrs 里）
    if (auto it = type_attrs_.find(st); it != type_attrs_.end())
        for (const Attr &a : it->second.attrs)
            if (a.name == "align") st->align = attr_align(a);
    for (const FieldDecl &f : st->decl->fields) {
        if (st->field_index(f.name) >= 0) {
            D.error("S003", f.span, "field '" + f.name + "' is declared twice");
            continue;
        }
        check_name(f.name, f.span, "field", false);
        StructField sf;
        sf.name = f.name.str();
        sf.span = f.span;
        sf.type = resolve_type(f.type);
        if (contains_by_value(sf.type, st)) {
            D.error("S015", f.span, "'" + st->display + "' contains itself by value through field '" + f.name + "'; use a pointer");
            sf.type = T.error();
        }
        for (const Attr &a : f.attrs) {
            if (a.name == "deprecated") sf.deprecated = deprecation(a);
            else if (a.name == "bits") D.error("S025", a.span, "'@bits' was removed: lay bits out with a 'packed struct(u8) { kind: u3, … }'");
            else if (a.name == "align") sf.align = attr_align(a); // 生成时在它前面放一个零长、按 n 对齐的元素
            else if (a.name == "delegate") delegates_[st].push_back({st->fields.size(), &a}); // 方法都登记了再生成
            else other_attr(a, "a field");
        }
        st->fields.push_back(sf);
        index_decl(f.span, f.name, SymbolKind::field);
    }
    if (st->decl->packed && (st->align || llvm::any_of(st->fields, [](const StructField &f) { return f.align != 0; })))
        D.error("S025", st->span, "a 'packed struct(…)' is laid out by bits; '@align' doesn't apply to it or its fields");
    if (st->decl->packed) packed_layout(st);
    if (W.opts.decls_only) return;
    // 默认值：类型都定了再查（默认值里可能用到别的结构体）
    for (size_t i = 0; i < st->decl->fields.size() && i < st->fields.size(); i++) {
        const FieldDecl &f = st->decl->fields[i];
        if (!f.value) continue;
        hir::Expr *e = ct_known(expr(f.value, st->fields[i].type)); // 写常量的名字（state: u32 = unlocked）也行：折成它的值
        if (!is_constant(e)) {
            // 同全局变量的初值：编译时跑函数要写出来（comptime f(…)），看代码就知道哪里在编译时跑
            D.error("S019", f.value->span, calls_function(e) ? "a field's default value is computed when compiling: to run a function then, write 'comptime f(…)'"
                                                             : "a field's default value must be a compile-time constant");
            continue;
        }
        st->fields[i].default_value = e;
    }
}

// packed struct(u8)：字段从低位往高位排、一位不差，位数加起来等于底下整数的位数（syntax.md 第 5 节）
void Checker::packed_layout(StructType *st) {
    Type *bt = resolve_type(st->decl->tag);
    auto *it = dyn_cast<IntType>(bt);
    if (!it) {
        if (bt->kind != TK::error) D.error("S002", st->decl->tag->span, "a packed struct's backing type is an integer: 'packed struct(u8)', found " + type_name(bt));
        return;
    }
    unsigned off = 0;
    bool ok = true;
    for (StructField &f : st->fields) {
        unsigned n = packed_bits(f.type);
        if (!n) {
            if (f.type->kind != TK::error) D.error("S002", f.span, "a packed struct's field is an integer, bool, enum or another packed struct; '" + f.name + "' is " + type_name(f.type));
            ok = false;
            continue;
        }
        st->bit_offset.push_back((u16)off);
        off += n;
    }
    if (ok && off != it->bits) {
        D.error("S002", st->decl->tag->span, "the fields of '" + st->display + "' take " + std::to_string(off) + " bits, but its backing " + type_name(it) + " has " + std::to_string(it->bits));
        ok = false;
    }
    if (ok) st->backing = it;
}

unsigned Checker::packed_bits(const Type *t) {
    if (auto *i = dyn_cast<IntType>(t)) return i->bits;
    if (t->kind == TK::bool_) return 1;
    if (auto *e = dyn_cast<EnumType>(t)) return e->tag ? e->tag->bits : 0;
    if (auto *s = dyn_cast<StructType>(t); s && s->backing) return s->backing->bits;
    return 0;
}

bool Checker::contains_by_value(Type *t, NamedType *self) {
    if (t == self) return true;
    if (auto *a = dyn_cast<ArrayType>(t)) return contains_by_value(a->elem, self);
    if (auto *s = dyn_cast<StructType>(t)) {
        if (s->state == NamedType::State::resolving) return false; // 外层正在排的那个：在它自己那里查
        for (auto &f : s->fields)
            if (contains_by_value(f.type, self)) return true;
    }
    if (auto *u = dyn_cast<UnionType>(t)) {
        if (u->state == NamedType::State::resolving) return false;
        for (auto &v : u->variants)
            if (contains_by_value(v.payload, self)) return true;
    }
    return false;
}

hir::Function *Checker::new_function(const FnDecl *f, NamedType *owner, bool listed) {
    auto *fn = P.make<hir::Function>();
    fn->decl = f;
    fn->owner = owner;
    fn->span = f->span;
    fn->is_extern = f->is_extern;
    fn->is_export = f->is_export;
    fn->variadic = f->is_variadic;
    fn->display = owner ? owner->display + "." + f->name.str() : f->name.str();
    fn->symbol = (f->is_extern || f->is_export) ? f->name.str() : symbol_name(f->name, owner);
    fn->module = unit_;
    if (env_) fn_env_[fn] = env_; // 泛型类型实例的方法：查体时要它的绑定
    if (owner)
        if (auto it = type_site_.find(owner); it != type_site_.end()) instance_site_[fn] = it->second;
    if (!f->is_extern && !f->is_export && !is_operator_name(f->name)) // 类型函数（返回 type）和类型一样用 PascalCase
        check_name(f->name, f->name_span, is_type_kw(f->ret) ? "type function" : owner ? "method" : "function", is_type_kw(f->ret));
    if (listed) P.functions.push_back(fn);
    index_decl(f->name_span, f->name, owner ? SymbolKind::method : SymbolKind::function);
    return fn;
}

// 类型上的函数（没有是空）；泛型类型实例的还没定签名的这时定（在它所在的模块里、带着实例的绑定），之后查体、生成。
// 取方法都经这里；只问有没有的直接 methods.count
hir::Function *Checker::method_of(const NamedType *t, StringRef name) {
    if (!t) return nullptr;
    auto it = t->methods.find(name);
    if (it == t->methods.end()) return nullptr;
    hir::Function *fn = it->second;
    if (fn->sig_pending) {
        fn->sig_pending = false;
        Checker &owner = *W.mods[fn->module];
        owner.resolve_signature(fn);
        P.functions.push_back(fn);
    }
    return fn;
}

void Checker::resolve_signature(hir::Function *fn) {
    const FnDecl *f = fn->decl;
    NamedType *outer = cur_struct_;
    Env *outer_env = env_;
    cur_struct_ = fn->owner;
    env_ = fn_env_.lookup(fn);
    Type *outer_self = self_type_;
    self_type_ = fn_self_.lookup(fn); // 接口默认实现的实例：Self 是具体的类型
    std::vector<Type *> params;
    bool seen_default = false;
    for (const Param &p : f->params) {
        for (const Attr &a : p.attrs) D.error("S025", a.span, "attributes don't go on parameters");
        if (compile_time_param(p)) continue; // 编译期的参数在实例的绑定里，不传
        if (isa<ContainerTypeExpr>(p.type)) D.error("S005", p.type->span, "an anonymous struct type is only allowed as a function's return type; declare it: 'const Name = struct { … };'");
        Type *t = isa<ContainerTypeExpr>(p.type) ? T.error() : resolve_type(p.type);
        if (p.value && W.opts.decls_only) {
            seen_default = true;
        } else if (p.value) {
            seen_default = true;
            // 默认值在调用处补上，要是编译期常量（syntax.md 第 4 节）；它自己报过错的不再报
            size_t before = D.count();
            hir::Expr *dv = expr(p.value, t);
            if (D.count() == before && dv->type->kind != TK::error && !is_constant(dv))
                D.error("S024", p.value->span, "a default value must be a compile-time constant (it's filled in at each call)");
        } else if (seen_default) {
            D.error("S024", p.span, "parameters with default values must come last; '" + p.name + "' comes after one");
        }
        if (!f->is_extern && !fn_env_.count(fn)) check_name(p.name, p.span, "parameter", false);
        if (is_interp(t)) { // 插值字符串在调用处展开：只有贴进去的 inline fn 收得了，它自己不生成
            if (!f->is_inline) D.error("S002", p.span, "a parameter of type fmt.Interp needs an 'inline fn' (the string is expanded where it's called)");
            fn->comptime_only = true;
        }
        // 尾随块的参数每次贴时定的（Fn($X)，绑的是占位的类型）：只能贴进调用处，它自己不生成
        if (auto *ct = dyn_cast<ClosureType>(t); ct && llvm::is_contained(ct->sig->params, T.per_paste())) fn->comptime_only = true;
        auto *l = P.make<hir::Local>();
        l->name = p.name.str();
        l->type = t;
        l->span = p.span;
        l->is_param = true;
        index_decl(p.span, p.name, SymbolKind::param);
        l->param_index = (unsigned)params.size();
        fn->params.push_back(l);
        params.push_back(t);
    }
    Type *ret = T.error();
    if (auto *ce = dyn_cast_or_null<ContainerTypeExpr>(f->ret)) { // fn bounds() struct { lo: f32, hi: f32 }：多个返回值（syntax.md 第 4 节）
        NamedType *rt = new_named(ce, fn->display + ".Result", Span{});
        resolve_named(rt);
        ret = rt;
    } else if (f->ret) {
        ret = resolve_type(f->ret);
    }
    fn->type = T.function(params, ret);
    cur_struct_ = outer;
    env_ = outer_env;
    self_type_ = outer_self;
    if (!W.opts.decls_only) fn_attrs(fn, f); // 属性是自举的后一步
    if (f->is_inline) fn->inline_ = hir::Function::Inline::always; // 不带尾随块调就是内联的普通函数（带的在调用处贴）
    // extern / export 的按 C 的调用约定传：检查完由 cinterop/abi.cpp 让 clang 算（C 里没有的类型在那里报 S030）
    if (f->is_extern) {
        if (f->body && !isa<Unsupported>(f->body)) D.error("S002", f->body->span, "an extern function has no body");
    } else if (!f->body) {
        D.error("P001", f->name_span, "the function '" + f->name + "' needs a body");
    } else if (!fn->version_checks.empty()) {
        make_versions(fn);
    } else if (W.units[unit_].lazy && !f->is_export && !fn_env_.count(fn) && !fn_self_.count(fn)) {
        fn->body_pending = true; // 依赖包里声明的：用到了才查体（泛型的实例、接口默认实现的展开本来就是用到才造）
    } else {
        queue_body(fn);
    }
}

// @target(.{ "avx512f", "avx2" })：每组特性一个版本、再加一个默认的（这个模块的目标），各自查体——#lanes 按各自的宽度、
// LLVM 按各自的特性选指令；fn 本身成了分派（没有体，codegen 的 dispatch 生成）。同一段体查几遍报的一样的错只留一个（check_body）
void Checker::make_versions(hir::Function *fn) {
    const FnDecl *f = fn->decl;
    if (f->is_inline || fn->is_export || fn->comptime_only || fn_env_.count(fn) || fn_self_.count(fn)) {
        D.error("S025", f->name_span, "'@target(.{ … })' makes versions of a plain function (not inline, exported, generic or a method of a generic type)");
        fn->version_checks.clear();
        queue_body(fn);
        return;
    }
    auto add = [&](std::string features, std::string tag) {
        auto *v = P.make<hir::Function>();
        *v = *fn;
        v->params.clear();
        for (hir::Local *p : fn->params) v->params.push_back(P.make<hir::Local>(*p));
        v->version_checks.clear();
        v->target_features = std::move(features);
        v->symbol = fn->symbol + "." + tag;
        v->version_of = fn;
        P.functions.push_back(v);
        queue_body(v);
        fn->versions.push_back(v);
    };
    for (const std::vector<std::string> &checks : fn->version_checks) {
        std::string features, tag;
        for (const std::string &x : checks) {
            features += (features.empty() ? "+" : ",+") + x;
            tag += (tag.empty() ? "" : "_") + x;
        }
        if (!fn->target_features.empty()) features += "," + fn->target_features;
        add(features, tag);
    }
    add(fn->target_features, "default");
}

void Checker::queue_body(hir::Function *fn) {
    if (W.opts.decls_only) return; // 只解析声明：不查体
    if (W.shadow) W.shadow_fns.insert(fn);
    bodies_.push_back(fn);
}

// 全局变量；owner 不为空时是类型里的（符号名是 类型.名字，泛型类型每个实例一份）
void Checker::resolve_global(Symbol &s, NamedType *owner) {
    auto *v = cast<VarDecl>(s.decl);
    auto *g = P.make<hir::Global>();
    g->name = v->name.str();
    g->symbol = v->is_extern ? v->name.str() : symbol_name(v->name, owner);
    g->is_mut = !v->is_const;
    g->is_threadlocal = v->is_threadlocal;
    g->span = v->name_span;
    g->module = unit_;
    s.global = g;
    index_decl(v->name_span, v->name, g->is_mut ? SymbolKind::variable : SymbolKind::constant, g->is_mut);
    if (!W.opts.decls_only) global_attrs(g, v); // 属性是自举的后一步
    Type *t = v->type ? resolve_type(v->type) : nullptr;
    if (v->is_extern) { // extern var x: T;：C 里定义的，只声明
        g->is_extern = true;
        if (!t) D.error("S006", v->name_span, "an extern variable needs a type: 'extern var " + v->name + ": T;'");
        if (v->value) D.error("S002", v->value->span, "an extern variable is defined in C; it has no value here");
        g->type = t ? t : T.error();
        P.globals.push_back(g);
        return;
    }
    if (!v->value) {
        D.error("S019", v->name_span, "a global needs an initial value (write '= undefined' to leave it zeroed)");
        g->type = t ? t : T.error();
        P.globals.push_back(g);
        return;
    }
    if (isa<UndefinedLit>(v->value)) {
        if (!t) D.error("S006", v->value->span, "'undefined' needs a type: write 'var x: T = undefined;'");
        g->type = t ? t : T.error();
        P.globals.push_back(g);
        return;
    }
    if (W.opts.decls_only) { // 只解析声明：初值不查，没写类型的不知道类型
        g->type = t;
        P.globals.push_back(g);
        return;
    }
    hir::Expr *e = expr(v->value, t);
    if (t) same_type_twice(v, t);
    if (!t) {
        t = e->type;
        if (t->is_untyped() && v->is_const) {
            // const page = 4096;：没定类型的常量（syntax.md 第 3 节，用户 2026-12-11 定）：不生成全局变量，读到的地方直接是它的值（global_ref）
            if (hir::Expr *c = untyped_constant(e, v->value->span)) {
                g->type = c->type;
                g->init = c;
                return;
            }
        }
        if (t->is_untyped()) {
            D.error("S006", v->value->span, std::string(v->is_const ? "this constant isn't known when compiling, so it needs a type: 'const "
                                                                    : "this literal has no type to land on; write it: 'var ") +
                                                v->name + ": i32 = …'");
            t = T.error();
        }
    }
    if (!is_constant(e) && e->type->kind != TK::error) {
        // 别的常量算出来的（const m = n * 2）编译期直接算；要调函数的得写 comptime（显式，看代码就知道哪里在编译时跑）
        if (calls_function(e)) D.error("S019", v->value->span, "a global's initial value is computed when compiling: to run a function then, write 'comptime f(…)'");
        else if (hir::Expr *folded = fold(e, v->value->span)) e = folded;
        else D.error("S019", v->value->span, "a global's initial value must be a compile-time constant");
    }
    g->type = t;
    g->init = e;
    P.globals.push_back(g);
}

} // namespace bs::sema

// 泛型和接口：实例化、按实参推断、where 约束，接口的满足、接口值和函数表、默认实现（syntax.md 第 12 节）
#include "sema/check/checker.h"

#include <llvm/ADT/StringSet.h>

namespace bs::sema {

// interface { … }：方法表（use 带进来的在前），默认实现留着语法树、用到时按具体的类型展开
InterfaceType *Checker::new_interface(const InterfaceExpr *ie, StringRef name) {
    InterfaceType *it = T.new_interface();
    it->display = name.str();
    it->name = prefix_ + "." + name.str();
    it->span = ie->span;
    auto add = [&](InterfaceMethod m, Span at) {
        if (it->method_index(m.name) >= 0) D.error("S003", at, "'" + m.name + "' is declared twice in '" + it->display + "'");
        else it->methods.push_back(std::move(m));
    };
    for (Node *u : ie->uses) {
        Type *ut = resolve_type(u);
        auto *ui = dyn_cast<InterfaceType>(ut);
        if (!ui) {
            if (ut->kind != TK::error) D.error("S027", u->span, "'use' takes an interface, found " + type_name(ut));
            continue;
        }
        for (const InterfaceMethod &m : ui->methods) add(m, u->span);
        for (const std::string &a : ui->assoc) it->assoc.push_back(a);
    }
    for (FnDecl *f : ie->methods) {
        add({f->name.str(), f, unit_}, f->name_span);
        // LSP：方法名和参数的声明（签名用到时才按具体的 Self 定，参数不当局部变量声明）
        index_decl(f->name_span, f->name, SymbolKind::method);
        for (const Param &p : f->params) index_decl(p.span, p.name, compile_time_param(p) && is_type_kw(p.type) ? SymbolKind::type_param : SymbolKind::param);
    }
    for (const FieldDecl &a : ie->assoc) it->assoc.push_back(a.name.str());
    own_ifaces_.push_back(it);
    return it;
}

// 接口方法的签名，Self 换成 t、关联类型换成 t 里同名的（在声明它的模块里查名字）
FnType *Checker::iface_sig(InterfaceType *it, const InterfaceMethod &m, Type *t) { return W.mods[m.owner_unit]->sig_with_self(it, m.decl, t); }

FnType *Checker::sig_with_self(InterfaceType *it, const FnDecl *f, Type *t) {
    Type *outer_self = self_type_;
    InterfaceType *outer_iface = iface_ctx_;
    NamedType *outer_struct = cur_struct_;
    Env *outer_env = env_;
    self_type_ = t, iface_ctx_ = it, cur_struct_ = nullptr, env_ = nullptr;
    std::vector<Type *> ps;
    for (const Param &p : f->params) ps.push_back(resolve_type(p.type));
    Type *ret = f->ret ? resolve_type(f->ret) : T.void_t();
    self_type_ = outer_self, iface_ctx_ = outer_iface, cur_struct_ = outer_struct, env_ = outer_env;
    return T.function(ps, ret);
}

// 直接写的名字是不是类型里的常量 / 变量 / 类型别名：方法里查所属的类型；
// 接口的签名、默认实现里的关联类型和常量查满足它的那个类型
Symbol *Checker::member_here(StringRef name) {
    for (NamedType *t = cur_struct_; t; t = outer_types_.lookup(t)) // 套在类型里的类型：一层层往外查
        if (Symbol *m = type_member(t, name)) return m;
    if (iface_ctx_ && llvm::is_contained(iface_ctx_->assoc, name))
        if (auto *nt = dyn_cast_or_null<NamedType>(self_type_)) return type_member(nt, name);
    return nullptr;
}

// 两个签名对不对得上：接口写 *Self 时，收 *const T 的方法也算（不改自己的方法哪里都能调）
bool Checker::same_sig(const FnType *have, const FnType *want) {
    if (have->params.size() != want->params.size() || have->ret != want->ret) return false;
    for (size_t i = 0; i < have->params.size(); i++) {
        if (have->params[i] == want->params[i]) continue;
        auto *hp = dyn_cast<PointerType>(have->params[i]), *wp = dyn_cast<PointerType>(want->params[i]);
        if (i == 0 && hp && wp && hp->elem == wp->elem && hp->is_const && !wp->is_const) continue;
        return false;
    }
    return true;
}

// t 满不满足 it（按结构，不写 impl）：方法名、self 的形式、参数和返回类型都对上；有默认实现的可以没有；
// 基本类型的数满足只有运算符的接口。不满足时 why 是说明
bool Checker::satisfies(Type *t, InterfaceType *it, std::string &why) {
    auto *nt = dyn_cast<NamedType>(t);
    for (const std::string &a : it->assoc) // 先查关联的：方法的签名里要用
        if (!nt || !type_member(nt, a)) {
            why = type_name(t) + " doesn't satisfy " + it->display + ": it has no 'pub const " + a + "'";
            return false;
        }
    for (const InterfaceMethod &m : it->methods) {
        hir::Function *f = nullptr;
        FnType *want = iface_sig(it, m, t);
        if (nt && is_operator_name(m.name)) { // 运算符：在重载里找签名对得上的
            if (auto x = nt->ops.find(m.name); x != nt->ops.end()) {
                f = x->second.front();
                for (hir::Function *g : x->second)
                    if (g->type && same_sig(g->type, want)) f = g;
            }
        } else if (nt) {
            f = method_of(nt, m.name);
        }
        if (!f) {
            if (m.decl->body) continue;
            if (StringRef(m.name).starts_with("operator") && t->is_numeric()) continue;
        } else if (f->type && same_sig(f->type, want)) {
            continue;
        } else if (m.decl->body) {
            why = f->display + " doesn't match the default in " + it->display + ": it should be " + type_name(want);
            return false;
        }
        why = type_name(t) + " doesn't satisfy " + it->display + ": it has no method '" + m.name + "' of type " + type_name(want);
        return false;
    }
    return true;
}

bool Checker::mentions_self(const Node *n) {
    if (!n) return false;
    switch (n->kind) {
    case NK::self_type: return true;
    case NK::ptr_type: return mentions_self(cast<PtrTypeExpr>(n)->elem);
    case NK::slice_type: return mentions_self(cast<SliceTypeExpr>(n)->elem);
    case NK::array_type: return mentions_self(cast<ArrayTypeExpr>(n)->elem);
    case NK::optional_type: return mentions_self(cast<OptionalTypeExpr>(n)->elem);
    case NK::error_union_type: return mentions_self(cast<ErrorUnionTypeExpr>(n)->payload);
    case NK::call: return llvm::any_of(cast<Call>(n)->args, [](const Node *a) { return mentions_self(a); });
    default: return false;
    }
}

// 能不能当运行时的接口值：方法只能收 *Self / *const Self，别处不能有 Self，不能是泛型的，不带关联类型；不能时返回说明
std::string Checker::runtime_problem(const InterfaceType *it) {
    std::string head = it->display + " can't be a runtime interface value: ";
    if (!it->assoc.empty()) return head + "it has associated types or constants";
    for (const InterfaceMethod &m : it->methods) {
        const FnDecl *f = m.decl;
        auto *p0 = f->params.empty() ? nullptr : dyn_cast<PtrTypeExpr>(f->params[0].type);
        bool other = mentions_self(f->ret);
        for (size_t i = 1; i < f->params.size(); i++) other = other || mentions_self(f->params[i].type);
        if (!p0 || !isa<SelfType>(p0->elem)) return head + "its method '" + m.name + "' doesn't take self as '*Self' or '*const Self'";
        if (other) return head + "its method '" + m.name + "' uses Self outside self";
        if (is_generic_fn(f)) return head + "its method '" + m.name + "' is generic";
    }
    return {};
}

// &x as Shape：从指针造接口值；函数表里类型有自己的方法就放自己的，没有放默认实现按它展开的那份
hir::Expr *Checker::make_iface(hir::Expr *e, InterfaceType *it, const AsExpr *n) {
    return make_iface_at(e, it, n->span, source_text(n->value->span), n->value->span);
}

// 造接口值（shown 是报错里那个指针的写法，value 是它在源码里的位置：给了而且是能取地址的值时报错带改法）；
// 收 fmt.Interp 的方法只会贴在调用处、不经函数表调，它的槽是空的
hir::Expr *Checker::make_iface_at(hir::Expr *e, InterfaceType *it, Span at, StringRef shown, Span value) {
    auto *pt = dyn_cast<PointerType>(e->type);
    if (!pt || pt->many || isa<InterfaceType>(pt->elem)) {
        Diag &d = D.error("S027", at, "an interface value is made from a pointer: write '&" + shown + " as " + it->display + "'");
        if (!pt && value.file && is_place(e)) d.fixes.push_back({"take its address: '&" + shown.str() + "'", {{Span{value.file, value.begin, value.begin}, "&"}}});
        return error_expr(at);
    }
    if (std::string p = runtime_problem(it); !p.empty()) {
        D.error("S027", at, p);
        return error_expr(at);
    }
    Type *t = pt->elem;
    std::string why;
    if (!satisfies(t, it, why)) {
        D.error("S027", at, why);
        return error_expr(at);
    }
    auto *nt = dyn_cast<NamedType>(t);
    std::vector<hir::Function *> slots;
    for (size_t i = 0; i < it->methods.size(); i++) {
        const InterfaceMethod &m = it->methods[i];
        if (pt->is_const && !cast<PtrTypeExpr>(m.decl->params[0].type)->is_const) {
            D.error("S027", at, "a pointer to const can't become " + it->display + ": its method '" + m.name + "' changes self");
            return error_expr(at);
        }
        if (takes_interp(m.decl)) { // w.print($"…")：贴在调用处，不进函数表
            slots.push_back(nullptr);
            continue;
        }
        hir::Function *f = method_of(nt, m.name);
        if (!f) f = W.mods[m.owner_unit]->iface_default(it, i, t);
        f->used_outside = true; // 函数表可能放在别的模块里
        if (it->name == "std.core.mem.Allocator") {
            if (m.name == "alloc") f->alloc_kind = hir::Function::AllocKind::alloc;
            else if (m.name == "free") f->alloc_kind = hir::Function::AllocKind::free;
        }
        slots.push_back(f);
    }
    return P.make<hir::MakeIface>(it, at, e, it->name + ".for(" + type_key(t) + ")", std::move(slots));
}

// 接口的默认实现按具体的类型展开的一份（Self 换成 t，里面对 self 的调用都是直接调用，和经函数表调结果一样）
hir::Function *Checker::iface_default(InterfaceType *it, size_t index, Type *t) {
    const InterfaceMethod &m = it->methods[index];
    auto key = std::make_tuple(static_cast<const Node *>(m.decl), it, t);
    if (auto x = defaults_.find(key); x != defaults_.end()) return x->second;
    Type *outer_self = self_type_;
    InterfaceType *outer_iface = iface_ctx_;
    self_type_ = t, iface_ctx_ = it;
    hir::Function *fn = new_function(m.decl, nullptr);
    fn->symbol = it->name + "." + m.name + "(" + type_key(t) + ")";
    fn->display = it->display + "." + m.name + "(" + type_name(t) + ")";
    fn_self_[fn] = t;
    fn_iface_[fn] = it;
    defaults_[key] = fn;
    resolve_signature(fn);
    self_type_ = outer_self, iface_ctx_ = outer_iface;
    return fn;
}

// t 没有的方法：在接口的默认实现里（Self 是 t）、或者泛型里 where 约束了 t 的接口有默认实现时用它
hir::Function *Checker::default_for(Type *t, StringRef name) {
    auto try_iface = [&](InterfaceType *it) -> hir::Function * {
        int i = it->method_index(name);
        if (i < 0 || !it->methods[(size_t)i].decl->body) return nullptr;
        return W.mods[it->methods[(size_t)i].owner_unit]->iface_default(it, (size_t)i, t);
    };
    if (iface_ctx_ && self_type_ == t)
        if (hir::Function *f = try_iface(iface_ctx_)) return f;
    if (env_)
        for (auto &e : *env_)
            if (e.second.type == t)
                for (InterfaceType *it : e.second.ifaces)
                    if (hir::Function *f = try_iface(it)) return f;
    return nullptr;
}

// Shape.describe(&x, …)：对具体的类型调接口的方法（类型自己有就调自己的，没有调默认实现）；
// Shape.describe_default(self, …)：总是调默认实现（在覆盖里调被覆盖的）。第一个实参查完放进 args
hir::Function *Checker::iface_static_call(InterfaceType *it, const Field *f, const Call *n, std::vector<hir::Expr *> &args) {
    StringRef name = f->name;
    bool only_default = name.consume_back("_default");
    int i = it->method_index(name);
    if (i < 0) {
        D.error("S012", f->name_span, "'" + it->display + "' has no method '" + name.str() + "'");
        return nullptr;
    }
    const InterfaceMethod &m = it->methods[(size_t)i];
    index_iface_method(f->name_span, it, m);
    if (only_default && !m.decl->body) {
        D.error("S012", f->name_span, "'" + it->display + "." + m.name + "' has no default implementation");
        return nullptr;
    }
    if (n->args.empty()) {
        D.error("S010", n->span, "'" + it->display + "." + f->name + "' takes self as its first argument");
        return nullptr;
    }
    hir::Expr *self = expr(n->args[0], nullptr);
    if (self->type->kind == TK::error) return nullptr;
    Type *recv = self->type;
    if (auto *p = dyn_cast<PointerType>(recv); p && !p->many) recv = p->elem;
    std::string why;
    if (!satisfies(recv, it, why)) {
        D.error("S027", n->args[0]->span, why);
        return nullptr;
    }
    hir::Function *fn = nullptr;
    if (auto *nt = dyn_cast<NamedType>(recv); nt && !only_default) fn = method_of(nt, m.name);
    if (!fn) fn = W.mods[m.owner_unit]->iface_default(it, (size_t)i, recv);
    if (!fn->type || fn->type->params.empty()) return nullptr;
    args.push_back(coerce(self, fn->type->params[0]));
    return fn;
}

// s.name()：经函数表调（运行时的接口里 Self 只在 self 上，签名里的 Self 拿 u8 占位，self 按指针传）
hir::Expr *Checker::iface_method_call(InterfaceType *it, hir::Expr *v, const Field *f, const Call *n) {
    int i = it->method_index(f->name);
    if (i < 0) {
        D.error("S012", f->name_span, "'" + it->display + "' has no method '" + f->name + "'");
        return error_expr(n->span);
    }
    index_iface_method(f->name_span, it, it->methods[(size_t)i]);
    if (const InterfaceMethod &m = it->methods[(size_t)i]; m.decl->is_inline && m.decl->body) {
        // inline 的默认实现（w.print($"…")）：不经函数表，按 Self = 接口本身展开、贴在这里（self 是这个接口值的地址）
        hir::Function *inst = W.mods[m.owner_unit]->iface_default(it, (size_t)i, it);
        if (!inst->type || inst->type->params.empty()) return error_expr(n->span);
        auto *pre = P.make<hir::Block>(n->span);
        hir::Expr *place = is_place(v) ? v : nullptr;
        if (!place) {
            hir::Local *tmp = hidden_local("__iface", it, v->span, false);
            pre->stmts.push_back(P.make<hir::VarStmt>(v->span, tmp, v));
            place = P.make<hir::LocalRef>(v->span, tmp);
        }
        hir::Expr *self = coerce(addr_of(place, v->span), inst->type->params[0]);
        return with_pre(pre, paste_call(inst, n, {self}));
    }
    FnType *sig = iface_sig(it, it->methods[(size_t)i], T.u8_t());
    if (n->args.size() + 1 != sig->params.size()) {
        D.error("S010", n->span, "'" + it->display + "." + f->name + "' takes " + std::to_string(sig->params.size() - 1) + " arguments, got " + std::to_string(n->args.size()));
        return error_expr(n->span);
    }
    std::vector<hir::Expr *> args;
    for (size_t k = 0; k < n->args.size(); k++) args.push_back(expr(n->args[k], sig->params[k + 1]));
    return P.make<hir::IfaceCall>(sig->ret, n->span, v, (unsigned)i, sig, std::move(args));
}

// 正在查的泛型实例里绑的名字（T、n）
Binding *Checker::bound(StringRef name) {
    if (!env_) return nullptr;
    auto it = env_->find(name);
    return it == env_->end() ? nullptr : &it->second;
}

bool Checker::is_type_kw(const Node *n) { return n && isa<Ident>(n) && cast<Ident>(n)->name == "type"; }

bool Checker::has_infer(const Node *n) {
    if (!n) return false;
    switch (n->kind) {
    case NK::infer_type: return true;
    case NK::ptr_type: return has_infer(cast<PtrTypeExpr>(n)->elem);
    case NK::slice_type: return has_infer(cast<SliceTypeExpr>(n)->elem);
    case NK::array_type: return has_infer(cast<ArrayTypeExpr>(n)->elem);
    case NK::optional_type: return has_infer(cast<OptionalTypeExpr>(n)->elem);
    case NK::error_union_type: return has_infer(cast<ErrorUnionTypeExpr>(n)->payload);
    case NK::call: return llvm::any_of(cast<Call>(n)->args, [](const Node *a) { return has_infer(a); });
    case NK::fn_type: { // Fn(T) $R
        auto *ft = cast<FnTypeExpr>(n);
        return has_infer(ft->ret) || llvm::any_of(ft->params, [](const Node *p) { return has_infer(p); });
    }
    default: return false;
    }
}

// 泛型函数：有 $T、comptime 参数或者类型参数（T: type）
bool Checker::is_generic_fn(const FnDecl *f) {
    return is_type_kw(f->ret) || llvm::any_of(f->params, [](const Param &p) { return p.is_comptime || is_type_kw(p.type) || has_infer(p.type); });
}

bool Checker::compile_time_param(const Param &p) { return p.is_comptime || is_type_kw(p.type); }

// 实例的名字：符号里用 type_key（不会撞），显示用 basalt 的写法
std::string Checker::binding_text(const Binding &b, bool key) {
    if (b.type) return key ? type_key(b.type) : type_name(b.type);
    if (auto *c = llvm::dyn_cast_or_null<hir::StrConst>(b.value)) // 显示时太长的字符串截短
        return "\"" + (key || c->value.size() <= 24 ? c->value : c->value.substr(0, 21) + "…") + "\"";
    return b.value ? const_text(b.value, key) : "?";
}

std::string Checker::args_text(const std::vector<Binding> &args, bool key) {
    std::string s = "(";
    for (size_t i = 0; i < args.size(); i++) s += (i ? ", " : "") + binding_text(args[i], key);
    return s + ")";
}

// 编译期的实参：整数、bool、字符串，或者由它们组成的结构体 / 数组 / 可选（schema.object(.{ … })，syntax.md 第 16.3 节）。
// 要调函数的在这里就在编译期算（参数写了 comptime，看签名就知道，自己定的）；算不了报 S019
hir::Expr *Checker::comptime_value(hir::Expr *e, Span at) {
    if (e->type->kind == TK::error) return nullptr;
    if (auto v = const_int(e)) return P.make<hir::IntConst>(e->type, e->span, *v);
    if (isa<hir::BoolConst>(e) || isa<hir::StrConst>(e)) return e;
    if (!e->type->is_untyped()) {
        hir::Expr *k = ct_known(e);
        if (!is_constant(k)) k = fold(e, at);
        if (k && is_constant(k) && !isa<hir::Undef>(k)) return k;
    }
    D.error("S019", at, "a comptime argument must be a compile-time integer, bool, string, or a struct / array built from them");
    return nullptr;
}

// 编译期常量的文字形式：key 时是完整、唯一的（实例的键），显示时太长的截短
std::string Checker::const_text(const hir::Expr *e, bool key) {
    std::string s;
    if (auto *c = dyn_cast<hir::IntConst>(e)) s = llvm::toString(c->value, 10, int_repr(c->type) ? int_repr(c->type)->is_signed : true);
    else if (auto *c = dyn_cast<hir::BoolConst>(e)) s = c->value ? "true" : "false";
    else if (auto *c = dyn_cast<hir::FloatConst>(e)) {
        char buf[32];
        snprintf(buf, sizeof buf, "%.17g", c->value);
        s = buf;
    }
    else if (auto *c = dyn_cast<hir::StrConst>(e)) s = "\"" + llvm::StringRef(c->value).str() + "\"";
    else if (auto *c = dyn_cast<hir::TypeValue>(e)) s = key ? type_key(c->of) : type_name(c->of);
    else if (isa<hir::OptNone>(e)) s = "null";
    else if (auto *c = dyn_cast<hir::OptWrap>(e)) s = const_text(c->value, key);
    else if (auto *c = dyn_cast<hir::UnionInit>(e)) s = "." + std::to_string(c->variant) + (c->payload ? "(" + const_text(c->payload, key) + ")" : "");
    else if (isa<hir::Undef>(e)) s = "undefined";
    else if (auto *c = dyn_cast<hir::StructInit>(e)) {
        s = (key ? type_key(e->type) : std::string()) + ".{";
        for (size_t i = 0; i < c->fields.size(); i++) s += (i ? ", " : "") + const_text(c->fields[i], key);
        s += "}";
    } else if (auto *c = dyn_cast<hir::ArrayInit>(e)) {
        s = "[";
        for (size_t i = 0; i < c->elems.size(); i++) s += (i ? ", " : "") + const_text(c->elems[i], key);
        s += "]";
    } else {
        s = "?";
    }
    if (!key && s.size() > 24) s = s.substr(0, 21) + "…";
    return s;
}

// List(u32)、geo.Pair(i32, u8)：类型构造器的实参在调用方这里算，实例在模板所在的模块里造
Type *Checker::instantiate_type(Symbol &s, llvm::ArrayRef<Node *> args, Span at) {
    auto *v = cast<VarDecl>(s.decl);
    if (args.size() > v->params.size()) {
        D.error("S010", at, "'" + v->name + "' takes " + std::to_string(v->params.size()) + " parameters, got " + std::to_string(args.size()));
        return T.error();
    }
    std::vector<Binding> given;
    for (size_t i = 0; i < args.size(); i++) {
        Binding b;
        if (is_type_kw(v->params[i].type)) {
            b.type = resolve_type(args[i]);
            if (b.type->kind == TK::error) return T.error();
        } else if (W.opts.decls_only && !literal_only(args[i])) {
            return T.error();
        } else if (!(b.value = comptime_value(check(args[i], nullptr), args[i]->span))) {
            return T.error();
        }
        given.push_back(b);
    }
    return W.mods[s.owner]->type_instance(v, given, at);
}

// 实例的实参写出来最长多少（超了是泛型拿越来越大的实参实例化自己，S028）：正常的实参远到不了
static constexpr size_t kMaxInstanceKey = 16384;

// 按实参造（或者找到已经造过的）类型的实例：少了的参数用默认值（能用前面的参数）
Type *Checker::type_instance(const VarDecl *v, std::vector<Binding> given, Span at) {
    auto *decl = dyn_cast_or_null<ContainerTypeExpr>(v->value);
    if (!decl) {
        D.error("S005", v->name_span, "a type constructor makes a struct, a union or an enum: 'const List(T: type) = struct { … };' (type functions come with comptime)");
        return T.error();
    }
    Env env;
    Env *outer = env_;
    env_ = &env;
    for (size_t i = 0; i < v->params.size(); i++) {
        const Param &p = v->params[i];
        Binding b = i < given.size() ? given[i] : Binding{};
        if (i >= given.size()) {
            if (!p.value) {
                env_ = outer;
                D.error("S010", at, "'" + v->name + "' takes " + std::to_string(v->params.size()) + " parameters, got " + std::to_string(given.size()));
                return T.error();
            }
            if (is_type_kw(p.type)) {
                b.type = resolve_type(p.value);
            } else if (W.opts.decls_only && !literal_only(p.value)) {
                env_ = outer;
                return T.error();
            } else {
                b.value = comptime_value(check(p.value, nullptr), p.value->span);
            }
            given.push_back(b);
        }
        if (b.value && !is_type_kw(p.type)) b.value = coerce(b.value, resolve_type(p.type));
        index_param_decl(p, b);
        env[p.name] = b;
    }
    env_ = outer;
    // 实参里带着报过错的类型（<error>）不造实例：错报过了，造出来里面的错一层层放大（同 fn_instance）
    for (const Binding &b : given)
        if (b.type && has_error(b.type)) return T.error();
    auto key = std::make_pair(static_cast<const Node *>(v), args_text(given, true));
    if (key.second.size() > kMaxInstanceKey) {
        D.error("S028", at, "the arguments of '" + v->name + "' keep growing (" + std::to_string(key.second.size()) + " characters): a generic that instantiates itself without end?");
        return T.error();
    }
    if (auto it = type_instances_.find(key); it != type_instances_.end()) return it->second;
    NamedType *t = new_named(decl, v->name.str() + args_text(given, false), v->name_span);
    t->name = prefix_ + "." + v->name.str() + args_text(given, true);
    envs_.push_back(std::move(env));
    type_env_[t] = &envs_.back();
    type_site_[t] = at;
    type_instances_[key] = t;
    if (!v->attrs.empty()) type_attrs_[t] = {v->attrs, v->name_span};
    resolve_named(t);
    return t;
}

// 推断：参数的类型模式（$T、*T、[]T、?T、[N]T、List($T)）对上实参的类型，绑还没绑的推断变量
void Checker::infer(const Node *pat, Type *t, Env &env, const std::set<std::string> &vars) {
    if (!pat || !t || t->kind == TK::error || t->is_untyped()) return;
    auto bind = [&](StringRef name) {
        if (vars.count(name.str()) && !env.count(name)) env[name].type = t;
    };
    switch (pat->kind) {
    case NK::infer_type: {
        StringRef name = cast<InferTypeExpr>(pat)->name;
        bind(name);
        if (auto it = env.find(name); it != env.end() && !it->second.decl.file) it->second.decl = Span{pat->span.file, pat->span.end - (u32)name.size(), pat->span.end};
        break;
    }
    case NK::ident: bind(cast<Ident>(pat)->name); break;
    case NK::ptr_type:
        if (auto *p = dyn_cast<PointerType>(t)) infer(cast<PtrTypeExpr>(pat)->elem, p->elem, env, vars);
        else if (isa<ClosureType>(t) && isa<FnTypeExpr>(cast<PtrTypeExpr>(pat)->elem)) infer(cast<PtrTypeExpr>(pat)->elem, t, env, vars); // *fn (…) 对上具名函数（先当 Fn 查的）
        break;
    case NK::slice_type:
        if (auto *s = dyn_cast<SliceType>(t)) infer(cast<SliceTypeExpr>(pat)->elem, s->elem, env, vars);
        else if (auto *p = dyn_cast<PointerType>(t); p && isa<ArrayType>(p->elem)) infer(cast<SliceTypeExpr>(pat)->elem, cast<ArrayType>(p->elem)->elem, env, vars);
        else if (auto *a = dyn_cast<ArrayType>(t)) infer(cast<SliceTypeExpr>(pat)->elem, a->elem, env, vars);
        break;
    case NK::array_type:
        if (auto *a = dyn_cast<ArrayType>(t)) infer(cast<ArrayTypeExpr>(pat)->elem, a->elem, env, vars);
        break;
    case NK::optional_type:
        infer(cast<OptionalTypeExpr>(pat)->elem, isa<OptionalType>(t) ? cast<OptionalType>(t)->elem : t, env, vars);
        break;
    case NK::fn_type: // Fn(A) $R 对上 Fn(i32) u8：参数、结果按位置
        if (auto *ct = dyn_cast<ClosureType>(t)) {
            auto *ft = cast<FnTypeExpr>(pat);
            for (size_t i = 0; i < ft->params.size() && i < ct->sig->params.size(); i++) infer(ft->params[i], ct->sig->params[i], env, vars);
            if (ft->ret) infer(ft->ret, ct->sig->ret, env, vars);
        }
        break;
    case NK::call: { // List($T)：实参是同一个构造器的实例，按位置对它的绑定
        auto *c = cast<Call>(pat);
        auto *nt = dyn_cast<NamedType>(t);
        Env *te = nt ? lookup_type_env(nt) : nullptr;
        auto *ctor = te ? instance_ctor(nt) : nullptr;
        if (!ctor) break;
        for (size_t i = 0; i < c->args.size() && i < ctor->params.size(); i++)
            if (auto it = te->find(ctor->params[i].name); it != te->end() && it->second.type) infer(c->args[i], it->second.type, env, vars);
        break;
    }
    default: break;
    }
}

// $name 第一次写在哪（名字那一段，不带 $）：推断变量的绑定指过去
static Span infer_decl(const Node *n, StringRef name) {
    if (!n) return {};
    if (auto *i = dyn_cast<InferTypeExpr>(n)) return i->name == name ? Span{n->span.file, n->span.end - (u32)name.size(), n->span.end} : Span{};
    auto first = [&](llvm::ArrayRef<Node *> ns) {
        for (const Node *x : ns)
            if (Span s = infer_decl(x, name); s.file) return s;
        return Span{};
    };
    if (auto *p = dyn_cast<PtrTypeExpr>(n)) return infer_decl(p->elem, name);
    if (auto *s = dyn_cast<SliceTypeExpr>(n)) return infer_decl(s->elem, name);
    if (auto *a = dyn_cast<ArrayTypeExpr>(n)) return infer_decl(a->elem, name);
    if (auto *o = dyn_cast<OptionalTypeExpr>(n)) return infer_decl(o->elem, name);
    if (auto *e = dyn_cast<ErrorUnionTypeExpr>(n)) return infer_decl(e->payload, name);
    if (auto *c = dyn_cast<Call>(n)) return first(c->args);
    if (auto *ft = dyn_cast<FnTypeExpr>(n)) {
        if (Span s = first(ft->params); s.file) return s;
        return infer_decl(ft->ret, name);
    }
    return {};
}

void Checker::infer_vars(const Node *n, std::vector<std::string> &out) {
    if (!n) return;
    if (auto *i = dyn_cast<InferTypeExpr>(n)) {
        if (llvm::find(out, i->name.str()) == out.end()) out.push_back(i->name.str());
        return;
    }
    if (auto *p = dyn_cast<PtrTypeExpr>(n)) return infer_vars(p->elem, out);
    if (auto *s = dyn_cast<SliceTypeExpr>(n)) return infer_vars(s->elem, out);
    if (auto *a = dyn_cast<ArrayTypeExpr>(n)) return infer_vars(a->elem, out);
    if (auto *o = dyn_cast<OptionalTypeExpr>(n)) return infer_vars(o->elem, out);
    if (auto *e = dyn_cast<ErrorUnionTypeExpr>(n)) return infer_vars(e->payload, out);
    if (auto *c = dyn_cast<Call>(n))
        for (const Node *a : c->args) infer_vars(a, out);
    if (auto *ft = dyn_cast<FnTypeExpr>(n)) {
        for (const Node *p : ft->params) infer_vars(p, out);
        infer_vars(ft->ret, out);
    }
}

Env *Checker::lookup_type_env(const NamedType *t) const {
    for (auto &m : W.mods)
        if (Env *e = m->type_env_.lookup(t)) return e;
    return nullptr;
}

const VarDecl *Checker::instance_ctor(const NamedType *t) const {
    for (auto &m : W.mods)
        for (auto &[k, inst] : m->type_instances_)
            if (inst == t) return cast<VarDecl>(k.first);
    return nullptr;
}

hir::Expr *Checker::generic_call(Symbol &s, const Call *n, std::vector<hir::Expr *> self_args) {
    return generic_call(cast<FnDecl>(s.decl), s.owner, nullptr, n, std::move(self_args));
}

// 类型里的泛型方法（resolve_decls 记下的）
const FnDecl *Checker::generic_method(const NamedType *t, StringRef name) {
    if (!t) return nullptr;
    auto mt = W.members.find(t);
    if (mt == W.members.end()) return nullptr;
    auto it = mt->second.generic_fns.find(name);
    return it == mt->second.generic_fns.end() ? nullptr : it->second;
}

// 在类型 owner 里（它的绑定、Self）解析一个类型表达式；在 owner 所在的模块的 Checker 上调
Type *Checker::type_in(NamedType *owner, const Node *n) {
    Env *outer = env_;
    NamedType *outer_struct = cur_struct_;
    env_ = type_env_.lookup(owner);
    cur_struct_ = owner;
    Type *t = resolve_type(n);
    env_ = outer;
    cur_struct_ = outer_struct;
    return t;
}

// 泛型的方法（syntax.md 第 12 节）：x.f(…) 的 x 是 self（自动取地址同普通方法），Type.f(…) 没有；
// 实例在类型所在的模块里、带着类型的绑定造（签名里能用实参推出来的类型，如 Object(Merged(F, G), T)）
hir::Expr *Checker::generic_method_call(NamedType *st, const FnDecl *f, const Call *n, hir::Expr *base, Span recv_span) {
    unsigned unit = W.members[st].unit;
    if (unit != unit_ && !f->is_pub) {
        D.error("S017", n->callee->span, "'" + st->display + "." + f->name + "' is not pub");
        D.note(f->name_span, "declared here");
        return error_expr(n->span);
    }
    std::vector<hir::Expr *> self_args;
    if (base) {
        bool no_self = f->params.empty() || compile_time_param(f->params[0]) || has_infer(f->params[0].type);
        hir::Expr *self = nullptr;
        if (!no_self) self = self_arg(base, W.mods[unit]->type_in(st, f->params[0].type), st, recv_span, f->name, &no_self);
        if (no_self) {
            D.error("S012", n->callee->span, "'" + st->display + "." + f->name + "' has no self parameter; call it as '" + st->display + "." + f->name + "(…)'");
            return error_expr(n->span);
        }
        if (!self) return error_expr(n->span);
        self_args.push_back(self);
    }
    return generic_call(f, unit, st, n, std::move(self_args));
}

// 泛型函数的调用：实参在这里查（字面量不落地、.{ … } 等实例的参数类型定了再查），推断和实例在模板所在的模块里；
// owner 是泛型方法所在的类型（普通的泛型函数是空），self_args 是 x.f() 的 x
hir::Expr *Checker::generic_call(const FnDecl *f, unsigned unit, NamedType *owner, const Call *n, std::vector<hir::Expr *> self_args) {
    size_t first = self_args.size();
    if (n->args.size() + first > f->params.size()) {
        D.error("S010", n->span, "'" + f->name + "' takes " + std::to_string(f->params.size() - first) + " arguments, got " + std::to_string(n->args.size()));
        return error_expr(n->span);
    }
    std::vector<hir::Expr *> checked(f->params.size(), nullptr);
    std::vector<bool> recheck(f->params.size(), false); // 只拿来推断、实例定了再照参数的类型重新查的实参
    std::vector<Binding> fixed(f->params.size());
    for (size_t i = 0; i < first; i++) checked[i] = self_args[i];
    for (size_t k = 0; k < n->args.size(); k++) {
        size_t i = k + first;
        const Param &p = f->params[i];
        const Node *a = n->args[k];
        if (is_type_kw(p.type)) {
            fixed[i].type = resolve_type(a);
        } else if (p.is_comptime) {
            // 参数的类型不靠推断（comptime order: Order）：照它查实参，.relaxed 这样的字面量要它；
            // 类型里用到别的编译期参数（[n]u8）解析不了时不给（报的错去掉）
            Type *want = nullptr;
            if (!has_infer(p.type)) {
                size_t before = D.count();
                want = W.mods[unit]->type_in(owner, p.type);
                if (D.count() != before || want->kind == TK::error) {
                    D.truncate(before);
                    want = nullptr;
                }
            }
            if (!(fixed[i].value = comptime_value(check(a, want), a->span))) return error_expr(n->span);
        } else {
            // 参数的类型不靠推断（d: time.Duration）：照它查实参，.from_ms(30)、.{ … }、null 这样的要它落地；
            // 类型里用到别的编译期参数解析不了时不给（报的错去掉），照下面推断的做法
            Type *want = nullptr;
            if (!has_infer(p.type) && !isa<Lambda>(a)) {
                size_t before = D.count();
                want = W.mods[unit]->type_in(owner, p.type);
                if (D.count() != before || want->kind == TK::error) {
                    D.truncate(before);
                    want = nullptr;
                }
            }
            if (want) {
                checked[i] = check(a, want);
            } else if ((!isa<AnonInit>(a) || isa<InferTypeExpr>(p.type)) && !isa<EnumLit>(a) && !isa<NullLit>(a) && !isa<Lambda>(a)) {
                checked[i] = check(a, nullptr); // 参数就是 $T 时 .{ … } 自己定类型（元组、编译器造的结构体）
                // 具名函数交给函数类型的参数（less: *fn (*const T, *const T) bool）：没有期望的类型时它是 Fn，只拿来推断，
                // 实例定了再照参数的类型重新查（*fn 的就是它的地址）
                if (isa<hir::MakeClosure>(checked[i]) && (isa<Ident>(a) || isa<Field>(a)) && !isa<InferTypeExpr>(p.type)) recheck[i] = true;
            }
        }
    }
    // lambda 实参：参数类型推出来以后在这里试着查它的体，推 Fn(T) $R 的 $R
    auto lambda_ret = [&](size_t i, const std::vector<Type *> &ps) -> Type * {
        if (i < first || i - first >= n->args.size()) return nullptr;
        auto *lam = dyn_cast<Lambda>(n->args[i - first]);
        if (!lam || isa<Block>(lam->body) || lam->params.size() != ps.size()) return nullptr;
        return lambda_body_type(lam, ps);
    };
    hir::Function *inst = W.mods[unit]->fn_instance(f, owner, fixed, checked, n->span, lambda_ret);
    if (!inst) return error_expr(n->span);
    if (inst->type && inst->type->ret->kind == TK::meta) { // 类型函数：检查时就跑完
        index_type_fn(n->callee, f);
        return type_fn_result(inst, n->span);
    }
    if (wants_paste(inst, n, first)) { // 泛型的 inline fn：带着推出来的绑定贴进来（查过的实参不再查）
        std::vector<hir::Expr *> pre;
        for (size_t i = 0; i < f->params.size(); i++)
            if (!compile_time_param(f->params[i])) pre.push_back(i < first || recheck[i] ? nullptr : checked[i]);
        return paste_call(inst, n, self_args, &pre);
    }
    if (n->trailing) {
        D.error("S010", n->trailing->span, "a trailing block goes to an 'inline fn' whose last parameter is 'Fn'; '" + inst->display + "' isn't one");
        return error_expr(n->span);
    }
    use(inst);
    std::vector<hir::Expr *> args;
    size_t rt = 0; // 实例里第几个运行时参数（编译期的不传）
    for (size_t i = 0; i < f->params.size(); i++) {
        if (compile_time_param(f->params[i])) continue;
        Type *pt = inst->type->params[rt++];
        if (checked[i] && !recheck[i]) args.push_back(coerce(checked[i], pt));
        else if (i - first < n->args.size()) args.push_back(expr(n->args[i - first], pt));
        else if (f->params[i].value) args.push_back(call_default(inst, i, pt, n->span));
        else {
            D.error("S010", n->span, "'" + f->name + "' needs an argument for '" + f->params[i].name + "'");
            return error_expr(n->span);
        }
    }
    return P.make<hir::Call>(inst->type->ret, n->span, inst, std::move(args));
}

// 按绑定造（或者找到已经造过的）泛型函数的实例；owner 是泛型类型的实例时是它的方法
hir::Function *Checker::fn_instance(const FnDecl *f, NamedType *owner, const std::vector<Binding> &fixed, const std::vector<hir::Expr *> &args, Span at,
                                    llvm::function_ref<Type *(size_t, const std::vector<Type *> &)> lambda_ret, const Env *seed) {
    Env env;
    if (owner)
        if (Env *te = type_env_.lookup(owner)) env = *te;
    if (seed)
        for (const auto &kv : *seed) env[kv.first()] = kv.second;
    std::vector<std::string> vars;
    for (const Param &p : f->params) infer_vars(p.type, vars);
    std::set<std::string> var_set(vars.begin(), vars.end());
    Env *outer = env_;
    NamedType *outer_struct = cur_struct_;
    cur_struct_ = owner;
    env_ = &env;
    for (size_t i = 0; i < f->params.size(); i++) {
        const Param &p = f->params[i];
        if (fixed[i].type) env[p.name].type = fixed[i].type;
        else if (fixed[i].value) {
            if (has_infer(p.type)) infer(p.type, fixed[i].value->type, env, var_set); // comptime s: $S：S 是实参的类型
            env[p.name].value = coerce(fixed[i].value, resolve_type(p.type));
        }
        if (compile_time_param(p)) index_param_decl(p, env[p.name]);
    }
    for (size_t i = 0; i < f->params.size(); i++) // 按位置推；第一个实参推不出时后面写 T 的实参也能推
        if (i < args.size() && args[i]) infer(f->params[i].type, args[i]->type, env, var_set);
    // Fn(T) $R 的 $R：别的推出来以后，lambda 实参的体在调用处试着查一遍得到它的类型（lambda_ret）
    if (lambda_ret)
        for (size_t i = 0; i < f->params.size(); i++) {
            auto *ft = dyn_cast_or_null<FnTypeExpr>(f->params[i].type);
            if (!ft || !ft->closure || !ft->ret) continue;
            std::vector<std::string> rv;
            infer_vars(ft->ret, rv);
            if (llvm::all_of(rv, [&](const std::string &v) { return env.count(v) > 0; })) continue;
            Env *outer_env = env_;
            env_ = &env;
            std::vector<Type *> ps;
            size_t before = D.count();
            for (const Node *p : ft->params) ps.push_back(resolve_type(p));
            bool ok = D.count() == before && llvm::none_of(ps, [](Type *t) { return t->kind == TK::error; });
            D.truncate(before);
            env_ = outer_env;
            if (!ok) continue;
            if (Type *rt = lambda_ret(i, ps)) infer(ft->ret, rt, env, var_set);
        }
    // where T: Shape：在调用处查满足没有；记在绑定上（T 没有的方法用接口的默认实现）
    bool unbound = llvm::any_of(vars, [&](const std::string &v) { return !env.count(v); });
    for (const WhereItem &w : f->where) {
        if (unbound) break;
        Type *st = resolve_type(w.subject);
        Type *iface = resolve_type(w.iface);
        auto *it = dyn_cast<InterfaceType>(iface);
        if (!it) {
            if (iface->kind != TK::error) D.error("S027", w.iface->span, "'where' needs an interface, found " + type_name(iface));
            continue;
        }
        std::string why;
        if (st->kind != TK::error && !satisfies(st, it, why)) {
            env_ = outer;
            cur_struct_ = outer_struct;
            D.error("S027", at, why);
            return nullptr;
        }
        if (auto *id = dyn_cast<Ident>(w.subject)) env[id->name].ifaces.push_back(it);
    }
    env_ = outer;
    cur_struct_ = outer_struct;
    for (const std::string &v : vars) // 推断变量的绑定指到 $T（占位的实例先放进来的、只从 T 推出来的没记）
        if (auto it = env.find(v); it != env.end() && !it->second.decl.file)
            for (const Param &p : f->params)
                if (Span s = infer_decl(p.type, v); s.file) {
                    it->second.decl = s;
                    break;
                }
    // inline fn 的尾随块参数里的 $X（Fn($X) void，只出现在块的参数里）：每次贴的时候按实参定（simd.each 按向量、按标量各贴一遍），
    // 这里先绑占位的类型。不是 inline fn 的 Fn 参数是真的闭包，类型得定下来，照旧报推不出
    if (f->is_inline) {
        std::vector<std::string> in_blocks, elsewhere;
        for (const Param &p : f->params) {
            if (auto *ft = dyn_cast_or_null<FnTypeExpr>(p.type); ft && ft->closure) {
                for (const Node *q : ft->params) infer_vars(q, in_blocks);
                if (ft->ret) infer_vars(ft->ret, elsewhere);
            } else {
                infer_vars(p.type, elsewhere);
            }
        }
        if (f->ret) infer_vars(f->ret, elsewhere);
        for (const std::string &v : in_blocks)
            if (!env.count(v) && !llvm::is_contained(elsewhere, v)) env[v].type = T.per_paste();
    }
    std::vector<Binding> key_args;
    for (const std::string &v : vars) {
        if (!env.count(v)) {
            const Param *who = nullptr;
            for (const Param &p : f->params)
                if (!who && has_infer(p.type)) who = &p;
            for (const Param &p : f->params) {
                std::vector<std::string> mine;
                infer_vars(p.type, mine);
                if (llvm::is_contained(mine, v)) {
                    who = &p;
                    break;
                }
            }
            D.error("S026", at, "can't infer the type of '" + (who ? who->name.str() : v) + "': give the literal a type, e.g. '3 as i32'");
            return nullptr;
        }
        key_args.push_back(env[v]);
    }
    for (size_t i = 0; i < f->params.size(); i++)
        if (compile_time_param(f->params[i])) key_args.push_back(env[f->params[i].name]);
    // 实参里带着报过错的类型（<error>）不造实例：错已经报过了；造的话体里的错又推出更大的带错的类型，一层层放大停不下来
    // （LSP 试查不走的那支时碰到过：Fn(Io, Allocator, Fn(Io, …) <error>, …) 几十层、类型名几百 MB）
    for (const Binding &b : key_args)
        if (b.type && has_error(b.type)) return nullptr;
    auto key = std::make_tuple(static_cast<const Node *>(f), owner, args_text(key_args, true));
    // 兜底：实参一直变大（泛型自己用更大的实参实例化自己，没有尽头）时停下来报错，不卡死
    if (std::get<2>(key).size() > kMaxInstanceKey) {
        D.error("S028", at, "the arguments of '" + f->name + "' keep growing (" + std::to_string(std::get<2>(key).size()) + " characters): a generic that instantiates itself without end?");
        return nullptr;
    }
    if (auto it = fn_instances_.find(key); it != fn_instances_.end()) return it->second;
    envs_.push_back(std::move(env));
    Env *e = &envs_.back();
    Env *saved = env_;
    env_ = e;
    hir::Function *fn = new_function(f, owner);
    env_ = saved;
    if (!key_args.empty()) {
        // 符号名里字符串实参换成序号（s1、s2，按检查的先后；名字短、产物稳定，syntax.md 第 16.1 节）
        std::string sym = "(";
        for (size_t i = 0; i < key_args.size(); i++) {
            sym += i ? ", " : "";
            hir::Expr *v = key_args[i].value;
            if (v && isa<hir::StrConst>(v)) sym += "s" + std::to_string(++string_args_[f]);
            else if (v && (isa<hir::StructInit>(v) || isa<hir::ArrayInit>(v) || isa<hir::UnionInit>(v) || isa<hir::OptWrap>(v)))
                sym += "v" + std::to_string(++string_args_[f]); // 结构体这些值也编序号（同字符串）
            else sym += binding_text(key_args[i], true);
        }
        fn->symbol += sym + ")";
        fn->display += args_text(key_args, false);
    }
    fn_env_[fn] = e;
    instance_site_[fn] = at;
    fn_instances_[key] = fn;
    size_t first_diag = D.count();
    resolve_signature(fn);
    if (D.count() > first_diag) D.note_since(first_diag, at, "in the instance '" + fn->display + "' made here"); // 签名里的错（类型函数里的 #compile_error）也指到调用处
    return fn;
}

// ---------------------------------------------------------------- 占位的实例（只给 LSP）
// 泛型的体按实例查：根包里没人用到的泛型（类型构造器、泛型函数、泛型方法）一个实例也没有，体从来没查过，
// LSP 拿不到它里面的着色、跳转、悬停、补全。索引或补全开着时，check() 查完以后给它们各造一个占位的实例：
// 类型参数和推断变量是没有字段的结构体（显示成参数名 K、V），编译期的整数给 1、布尔给 false，别的编译期值给不出就不绑。
// 泛型类型实例的方法用到才定签名、查体（resolve_decls），有实例的泛型类型里没人调的方法也一样没查过：
// 这样的也造一个占位的类型实例，把方法（连同套着的类型的）都定下来。
// 照 rust-analyzer 拿占位类型查泛型体的做法；不同的是占位的类型什么都不能做（basalt 的泛型不写约束），
// 用到 K 的方法、运算的地方必然报错，所以这些实例里报的错 check() 都丢掉，只要索引（自己定的）。

Type *Checker::placeholder_type(StringRef name) {
    StructType *t = T.new_struct();
    t->name = prefix_ + ".<" + name.str() + "#" + std::to_string(++placeholders_) + ">";
    t->display = name.str();
    t->state = NamedType::State::resolved;
    return t;
}

// 一个编译期参数的占位绑定；给不出的值是空的（显示成 ?，体里用到它的地方报错，丢掉）
Binding Checker::placeholder_binding(const Param &p, NamedType *owner) {
    Binding b;
    if (is_type_kw(p.type)) {
        b.type = placeholder_type(p.name);
    } else if (p.is_comptime && !has_infer(p.type)) {
        Type *t = type_in(owner, p.type);
        if (auto *it = dyn_cast<IntType>(t)) b.value = P.make<hir::IntConst>(t, p.span, llvm::APInt(it->bits, 1));
        else if (t->kind == TK::bool_) b.value = P.make<hir::BoolConst>(t, p.span, false);
        else if (auto *et = dyn_cast<EnumType>(t); et && !et->members.empty())
            b.value = enum_member(et, et->members[0].name, Span{}); // 不带位置：不在参数名上记一个指到这个成员的引用
        else if (is_string(t)) b.value = P.make<hir::StrConst>(T.slice(T.u8_t(), true), p.span, "");
    }
    return b;
}

void Checker::placeholder_fn(const FnDecl *f, NamedType *owner) {
    std::vector<Binding> fixed(f->params.size());
    Env seed;
    for (size_t i = 0; i < f->params.size(); i++) {
        const Param &p = f->params[i];
        if (compile_time_param(p)) fixed[i] = placeholder_binding(p, owner);
        std::vector<std::string> vars;
        infer_vars(p.type, vars);
        for (const std::string &v : vars)
            if (!seed.count(v)) seed[v].type = placeholder_type(v);
    }
    fn_instance(f, owner, fixed, {}, f->name_span, nullptr, &seed);
}

// 占位的类型实例：方法都定下签名（之后查体），套着的类型（它的方法）也一样
void Checker::force_members(NamedType *t, llvm::DenseSet<const NamedType *> &seen) {
    if (!seen.insert(t).second) return;
    for (const auto &kv : t->methods) method_of(t, kv.first());
    auto it = W.members.find(t);
    if (it == W.members.end()) return;
    std::vector<std::string> names;
    for (const auto &kv : it->second.syms) names.push_back(kv.first().str());
    for (const std::string &n : names)
        if (Symbol *s = type_member(t, n); s && s->kind == Symbol::Kind::type)
            if (auto *nt = dyn_cast_or_null<NamedType>(s->type); nt && outer_types_.lookup(nt) == t) force_members(nt, seen);
}

bool Checker::instantiate_unused() {
    if (W.units[unit_].lazy) return false; // 依赖包里的不管（只看打开的这个包）
    std::set<const Node *> made; // 已经有实例的泛型
    for (const auto &kv : type_instances_) made.insert(kv.first.first);
    for (const auto &kv : fn_instances_) made.insert(std::get<0>(kv.first));
    bool any = false;
    for (const Node *n : mod_.decls) {
        if (placeholder_done_.count(n)) continue;
        // 模板的名字（没人用的也着色、能悬停）：类型构造器、泛型函数
        if (auto *v = dyn_cast<VarDecl>(n); v && !v->params.empty())
            if (auto *ce = dyn_cast_or_null<ContainerTypeExpr>(v->value))
                index_decl(v->name_span, v->name, ce->ckind == ContainerKind::enum_ ? SymbolKind::enum_ : SymbolKind::struct_);
        if (auto *f = dyn_cast<FnDecl>(n); f && is_generic_fn(f)) index_decl(f->name_span, f->name, SymbolKind::function);
        if (auto *v = dyn_cast<VarDecl>(n); v && !v->params.empty() && !v->is_test && llvm::isa_and_nonnull<ContainerTypeExpr>(v->value)) {
            // 有实例、方法也都在哪个实例上定过的不用造
            llvm::StringSet<> resolved, all;
            for (const auto &[key, t] : type_instances_) {
                if (key.first != v) continue;
                for (const auto &kv : t->methods) {
                    all.insert(kv.first());
                    if (!kv.second->sig_pending) resolved.insert(kv.first());
                }
            }
            if (made.count(v) && resolved.size() == all.size()) continue;
            placeholder_done_.insert(v);
            std::vector<Binding> given;
            for (const Param &p : v->params) {
                Binding b = placeholder_binding(p, nullptr);
                if (!b.type && !b.value && p.value) break; // 给不出的有默认值：它和后面的都用默认值
                given.push_back(b);
            }
            if (auto *t = dyn_cast<NamedType>(type_instance(v, given, v->name_span))) {
                placeholder_owners_.insert(t);
                llvm::DenseSet<const NamedType *> seen;
                force_members(t, seen);
            }
            any = true;
        } else if (auto *f = dyn_cast<FnDecl>(n); f && !made.count(f) && !f->is_test && f->body && is_generic_fn(f)) {
            placeholder_done_.insert(f);
            placeholder_fn(f, nullptr); // 类型函数（返回 type 的）也造：只查体记索引，不跑它
            any = true;
        }
    }
    // 泛型的方法：一个方法挂一个实例（优先挂在占位的类型实例上，显示的类型是 K、V 而不是哪个具体的实例）
    std::map<const FnDecl *, NamedType *> owner_of;
    for (auto &[t, m] : W.members) {
        if (m.unit != unit_) continue;
        for (const auto &g : m.generic_fns) {
            const FnDecl *f = g.second;
            if (made.count(f) || !f->body) continue;
            NamedType *&o = owner_of[f];
            if (!o || (!placeholder_owners_.count(o) && placeholder_owners_.count(t))) o = const_cast<NamedType *>(t);
        }
    }
    for (auto &[f, owner] : owner_of) {
        if (!placeholder_done_.insert(f).second) continue;
        placeholder_fn(f, owner);
        any = true;
    }
    // 接口的默认实现：哪个类型都没用到的按 Self = 接口本身展开一份（同 inline 的默认实现经接口值调时的做法）
    std::set<const Node *> expanded;
    for (const auto &kv : defaults_) expanded.insert(std::get<0>(kv.first));
    for (InterfaceType *it : own_ifaces_)
        for (size_t i = 0; i < it->methods.size(); i++) {
            const InterfaceMethod &m = it->methods[i];
            if (m.owner_unit != unit_ || !m.decl->body || expanded.count(m.decl) || !placeholder_done_.insert(m.decl).second) continue;
            iface_default(it, i, it);
            any = true;
        }
    return any;
}

// 参数的默认值：在函数所在的模块里、带着实例的绑定查（syntax.md 第 4 节：调用处补上）
hir::Expr *Checker::default_arg(hir::Function *fn, size_t index, Type *type) {
    Env *outer = env_;
    NamedType *outer_struct = cur_struct_;
    env_ = fn_env_.lookup(fn);
    cur_struct_ = fn->owner;
    hir::Expr *e = expr(fn->decl->params[index].value, type);
    env_ = outer;
    cur_struct_ = outer_struct;
    return e;
}

} // namespace bs::sema

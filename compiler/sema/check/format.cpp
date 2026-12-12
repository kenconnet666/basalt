// 插值字符串（syntax.md 第 15 节）：参数写 fmt.Interp 的 inline fn 收 $"…"（或者一个字符串），#write(w, s) 在贴进来时
// 展开成一串写入；洞的格式 [[填充]对齐][+][0][宽度][.精度][x X b o] 在检查时拆好，洞按类型调 std.core.fmt 的 write_*
#include "sema/check/checker.h"

namespace bs::sema {

// std.core.fmt.Interp：插值字符串的类型（std/core/fmt 里是个空的结构体，编译器认它）
bool Checker::is_interp(const Type *t) {
    auto *nt = dyn_cast_or_null<NamedType>(t);
    return nt && nt->name == "std.core.fmt.Interp";
}

// 参数里有 fmt.Interp（按写法看：接口的方法还没按具体的类型展开；写成 fmt.Interp 或者 import 进来的 Interp）
bool Checker::takes_interp(const FnDecl *f) {
    for (const Param &p : f->params) {
        if (auto *fl = dyn_cast_or_null<Field>(p.type); fl && fl->name == "Interp") return true;
        if (auto *id = dyn_cast_or_null<Ident>(p.type); id && id->name == "Interp") return true;
    }
    return false;
}

// std 里编译器要用的声明（std.core.fmt 的 write_* 和 Spec、std.core.io 的 Writer）：按模块的前缀找到它的 Checker 里解析；没读进来是空
Symbol *Checker::std_decl(StringRef module, StringRef name) {
    for (unsigned i = 0; i < W.units.size(); i++)
        if (W.units[i].prefix == module) {
            Symbol *s = W.mods[i]->own_symbol(name);
            if (s) W.mods[i]->resolve(*s);
            return s;
        }
    return nullptr;
}

// 洞的格式：[[填充]对齐][+][0][宽度][.精度][x X b o]（自己定的，同 Rust / Python 的写法）
bool Checker::parse_spec(StringRef s, Span at, FmtSpec &out) {
    size_t i = 0;
    auto is_align = [](char c) { return c == '<' || c == '>' || c == '^'; };
    // 第一个字符（UTF-8 的一个码点）后面跟着对齐的话它是填充
    size_t cl = s.empty() ? 0 : (u8)s[0] < 0x80 ? 1 : (u8)s[0] < 0xe0 ? 2 : (u8)s[0] < 0xf0 ? 3 : 4;
    if (cl && cl < s.size() && is_align(s[cl])) {
        u32 c = cl == 1 ? (u8)s[0] : (u8)s[0] & (0xff >> (cl + 1));
        for (size_t k = 1; k < cl; k++) c = c << 6 | ((u8)s[k] & 0x3f);
        out.fill = c;
        out.align = s[cl];
        i = cl + 1;
    } else if (!s.empty() && is_align(s[0])) {
        out.align = s[0];
        i = 1;
    }
    if (i < s.size() && s[i] == '+') out.plus = true, i++;
    if (i < s.size() && s[i] == '0') out.zero = true, i++;
    while (i < s.size() && llvm::isDigit(s[i]) && out.width < 100000) out.width = out.width * 10 + (s[i++] - '0');
    bool bad = false;
    if (i < s.size() && s[i] == '.') {
        out.precision = 0;
        size_t from = ++i;
        while (i < s.size() && llvm::isDigit(s[i]) && out.precision < 100000) out.precision = out.precision * 10 + (s[i++] - '0');
        bad = i == from; // '.' 后面要有数字
    }
    if (i < s.size() && (s[i] == 'x' || s[i] == 'X' || s[i] == 'b' || s[i] == 'o')) out.radix = s[i++];
    if (bad || i != s.size()) {
        D.error("S002", at, "bad format '" + s.str() + "': write [[fill]align][+][0][width][.precision][x X b o], e.g. '{n:>8}', '{n:08}', '{n:x}', '{avg:.2}'");
        return false;
    }
    if (out.fill >= 0x80) {
        D.error("S002", at, "the fill of a format is one ASCII character");
        return false;
    }
    return true;
}

// 格式落成 std.core.fmt.Spec 的值（常量）
hir::Expr *Checker::spec_value(const FmtSpec &ps, Span at) {
    Symbol *ss = std_decl("std.core.fmt", "Spec");
    auto *st = ss && ss->kind == Symbol::Kind::type ? dyn_cast_or_null<StructType>(ss->type) : nullptr;
    if (!st) {
        D.error("S004", at, "formatting needs std.core.fmt.Spec (import std.core.fmt)");
        return error_expr(at);
    }
    auto num = [&](Type *t, u64 v) -> hir::Expr * { return P.make<hir::IntConst>(t, at, APInt(cast<IntType>(t)->bits, v)); };
    auto flag = [&](bool b) -> hir::Expr * { return P.make<hir::BoolConst>(T.bool_t(), at, b); };
    std::vector<hir::Expr *> fields;
    for (const StructField &f : st->fields) {
        hir::Expr *v = nullptr;
        if (f.name == "width") v = num(f.type, (u64)ps.width);
        else if (f.name == "precision") v = num(f.type, ps.precision < 0 ? 0 : (u64)ps.precision);
        else if (f.name == "has_precision") v = flag(ps.precision >= 0);
        else if (f.name == "fill") v = num(f.type, ps.fill);
        else if (f.name == "align") v = num(f.type, (u8)ps.align);
        else if (f.name == "base") v = num(f.type, ps.radix == 'x' || ps.radix == 'X' ? 16 : ps.radix == 'b' ? 2 : ps.radix == 'o' ? 8 : 0);
        else if (f.name == "upper") v = flag(ps.radix == 'X');
        else if (f.name == "plus") v = flag(ps.plus);
        else if (f.name == "zero") v = flag(ps.zero);
        else v = f.default_value ? f.default_value : P.make<hir::Undef>(f.type, at);
        fields.push_back(v);
    }
    return P.make<hir::StructInit>(st, at, std::move(fields));
}

// 一个洞的写入：按类型调 std.core.fmt 的 write_*（枚举、错误写名字），写了 format(self, w: io.Writer, spec: fmt.Spec) 的调它
hir::Expr *Checker::format_hole(hir::Expr *v, const FmtSpec &ps, Span at, llvm::function_ref<hir::Expr *()> writer) {
    Type *t = v->type;
    if (t->kind == TK::error) return error_expr(at);
    bool hex = ps.radix == 'x' || ps.radix == 'X';
    if (auto *at_ = dyn_cast<ArrayType>(t); at_ && at_->elem == T.u8_t() && hex) { // {digest:x}：字节数组按字节写十六进制
        if (!is_place(v)) {
            D.error("S016", at, "'x' writes the bytes of an array in place; store the " + type_name(t) + " in a variable first");
            return error_expr(at);
        }
        v = coerce(addr_of(v, at), T.slice(T.u8_t(), true));
        t = v->type;
    } else if (auto *p = dyn_cast<PointerType>(t); p && !p->many && isa<ArrayType>(p->elem) && cast<ArrayType>(p->elem)->elem == T.u8_t()) {
        v = coerce(v, T.slice(T.u8_t(), true));
        t = v->type;
    }
    if (ps.radix && !isa<IntType>(t) && t->kind != TK::untyped_int && !(hex && is_string(t))) {
        D.error("S002", at, std::string(hex ? "'x' formats integers and bytes ([]const u8, [N]u8)" : "'b', 'o' format integers") + ", this is " + type_name(t));
        return error_expr(at);
    }
    if (ps.precision >= 0 && !t->is_float() && t->kind != TK::untyped_float && !is_string(t)) {
        D.error("S002", at, "a precision ('.N') is for floats and strings, this is " + type_name(t));
        return error_expr(at);
    }
    if (t->kind == TK::untyped_int) v = coerce(v, fits(cast<hir::IntConst>(v)->value, T.int_t(64, true)) ? T.int_t(64, true) : T.int_t(64, false));
    else if (t->kind == TK::untyped_float) v = coerce(v, T.float_t(64));
    if (t->kind == TK::meta) { // {f.type}、{#TypeOf(x)}：写类型名（编译期就知道，是一个字符串常量）
        auto *tv = dyn_cast<hir::TypeValue>(ct_known(v));
        if (!tv) {
            D.error("S019", at, "a type in a string must be known at compile time");
            return error_expr(at);
        }
        v = P.make<hir::StrConst>(T.slice(T.u8_t(), true), at, type_name(tv->of));
    }
    if (isa<ErrorSetType>(v->type)) v = P.make<hir::ErrorName>(T.slice(T.u8_t(), true), at, v);
    else if (auto *et = dyn_cast<EnumType>(v->type); et && !et->flags) v = P.make<hir::EnumName>(T.slice(T.u8_t(), true), at, v);
    t = v->type;
    const char *name = nullptr;
    Type *arg_t = t;
    if (auto *it = dyn_cast<IntType>(t); it && it->bits <= 64) name = it->is_signed ? "write_int" : "write_uint", arg_t = T.int_t(64, it->is_signed);
    else if (it && it->bits <= 128) name = it->is_signed ? "write_int128" : "write_uint128", arg_t = T.int_t(128, it->is_signed);
    else if (it) name = it->is_signed ? "write_int_wide" : "write_uint_wide"; // 泛型：按值自己的类型展开
    else if (auto *ft = dyn_cast<FloatType>(t)) name = ft->bits == 32 ? "write_f32" : "write_f64";
    else if (t->kind == TK::bool_) name = "write_bool";
    else if (is_string(t)) name = "write_str", arg_t = T.slice(T.u8_t(), true);
    hir::Expr *spec = spec_value(ps, at);
    if (spec->type->kind == TK::error) return spec;
    if (name) {
        Symbol *fs = std_decl("std.core.fmt", name);
        if (fs && fs->kind == Symbol::Kind::fn && fs->generic) { // write_int_wide(w, v: $T, spec)：在 std 的模块里按 v 的类型造实例
            std::vector<hir::Expr *> args{writer(), v, spec};
            auto *f = cast<FnDecl>(fs->decl);
            hir::Function *inst = W.mods[fs->owner]->fn_instance(f, nullptr, std::vector<Binding>(f->params.size()), args, at);
            if (!inst || !inst->type) return error_expr(at);
            for (size_t i = 0; i < args.size(); i++) args[i] = coerce(args[i], inst->type->params[i]);
            return P.make<hir::Call>(inst->type->ret, at, use(inst), std::move(args));
        }
        if (!fs || fs->kind != Symbol::Kind::fn || !fs->fn || !fs->fn->type) {
            D.error("S004", at, std::string("formatting needs std.core.fmt.") + name + " (import std.core.fmt)");
            return error_expr(at);
        }
        hir::Expr *arg = isa<IntType>(t) && t != arg_t ? P.make<hir::Cast>(arg_t, at, hir::CastKind::int_resize, v, false) : coerce(v, arg_t);
        return P.make<hir::Call>(fs->fn->type->ret, at, use(fs->fn), std::vector<hir::Expr *>{writer(), arg, spec});
    }
    // 写了 format 的类型：p.format(w, spec)
    auto *nt = dyn_cast<NamedType>(t);
    hir::Function *fn = method_of(nt, "format");
    if (!fn) {
        D.error("S002", at, "can't format " + type_name(t) + " in a string (give it 'pub fn format(self: " + type_name(t) + ", w: io.Writer, spec: fmt.Spec) io.Error!void')");
        return error_expr(at);
    }
    if (!fn->type || fn->type->params.size() != 3) {
        D.error("S002", at, "'" + fn->display + "' should be 'fn format(self, w: io.Writer, spec: fmt.Spec) io.Error!void'");
        return error_expr(at);
    }
    bool no_self = false;
    hir::Expr *self = self_arg(v, fn->type->params[0], nt, at, "format", &no_self);
    if (!self) return error_expr(at);
    return P.make<hir::Call>(fn->type->ret, at, use(fn), std::vector<hir::Expr *>{self, coerce(writer(), fn->type->params[1]), coerce(spec, fn->type->params[2])});
}

// 写到哪（#write、@derive(.format)）：接口值、指向有 write 方法的值的指针（值是位置时取地址）；写不了时报在 w_span 上
bool Checker::resolve_writer(hir::Expr *w, Span w_span, WriteChain &c) {
    InterfaceType *iface = dyn_cast<InterfaceType>(w->type);
    NamedType *wt = nullptr;
    if (auto *p = dyn_cast<PointerType>(w->type); p && !p->many) {
        if ((iface = dyn_cast<InterfaceType>(p->elem))) w = P.make<hir::Deref>(iface, w->span, w);
        else wt = dyn_cast<NamedType>(p->elem);
    } else if (auto *nt = dyn_cast<NamedType>(w->type); nt && !iface && is_place(w)) {
        wt = nt;
        w = addr_of(w, w->span);
    }
    if (iface) {
        c.slot = iface->method_index("write");
        if (c.slot >= 0) c.sig = iface_sig(iface, iface->methods[(size_t)c.slot], T.u8_t());
    } else if (wt) {
        if (hir::Function *m = method_of(wt, "write"); m && m->type) c.wfn = m, c.sig = m->type;
    }
    c.eu = c.sig ? dyn_cast<ErrorUnionType>(c.sig->ret) : nullptr;
    if (!c.sig || !c.eu || c.eu->payload->kind != TK::void_) {
        D.error("S002", w_span, "#write writes into an interface value or a pointer (to something with 'fn write(self, bytes: []const u8) E!void'), found " + type_name(w->type));
        return false;
    }
    c.w = w;
    c.iface = iface;
    c.w_span = w_span;
    return true;
}

// 开始一串写入：w 存进隐藏变量（只算一次），结果放进 E!void 的隐藏变量，体在只转一圈的循环里（出错就跳出）
void Checker::open_chain(WriteChain &c, Span at) {
    c.at = at;
    c.pre = P.make<hir::Block>(at);
    c.w = hoist(c.w, c.pre, "__w");
    c.result = hidden_local("__write", c.eu, at, true);
    c.pre->stmts.push_back(P.make<hir::VarStmt>(at, c.result, P.make<hir::ErrWrapOk>(c.eu, at, nullptr)));
    c.loop = P.make<hir::WhileStmt>(at);
    c.loop->once = true;
    c.body = P.make<hir::Block>(at);
}

// 一步：结果写进隐藏变量，是错误就跳出
void Checker::chain_step(WriteChain &c, hir::Expr *call) {
    if (call->type->kind == TK::error) return;
    Span s = c.at;
    c.body->stmts.push_back(P.make<hir::AssignStmt>(s, P.make<hir::LocalRef>(s, c.result), coerce(call, c.eu)));
    c.body->stmts.push_back(P.make<hir::IfStmt>(s, P.make<hir::ErrIsErr>(T.bool_t(), s, P.make<hir::LocalRef>(s, c.result)), P.make<hir::BreakStmt>(s, c.loop), nullptr));
}

// 字面的一段：w.write("…")
void Checker::chain_text(WriteChain &c, StringRef text, Span s) {
    if (text.empty()) return;
    hir::Expr *bytes = P.make<hir::StrConst>(T.slice(T.u8_t(), true), s, text.str());
    if (c.iface) chain_step(c, P.make<hir::IfaceCall>(c.sig->ret, s, c.w, (unsigned)c.slot, c.sig, std::vector<hir::Expr *>{bytes}));
    else chain_step(c, P.make<hir::Call>(c.sig->ret, s, use(c.wfn), std::vector<hir::Expr *>{coerce(c.w, c.sig->params[0]), bytes}));
}

// 一个算好的字符串：w.write(bytes)
void Checker::chain_bytes(WriteChain &c, hir::Expr *bytes) {
    if (c.iface) chain_step(c, P.make<hir::IfaceCall>(c.sig->ret, c.at, c.w, (unsigned)c.slot, c.sig, std::vector<hir::Expr *>{bytes}));
    else chain_step(c, P.make<hir::Call>(c.sig->ret, c.at, use(c.wfn), std::vector<hir::Expr *>{coerce(c.w, c.sig->params[0]), bytes}));
}

// 洞的写入要 io.Writer 的接口值：w 本来是就用它，不是时从指针造一个（只造一次）
hir::Expr *Checker::chain_writer(WriteChain &c) {
    if (c.writer) return c.writer;
    Symbol *ws = std_decl("std.core.io", "Writer");
    auto *wi = ws && ws->kind == Symbol::Kind::type ? dyn_cast_or_null<InterfaceType>(ws->type) : nullptr;
    if (!wi) {
        D.error("S004", c.at, "formatting holes needs std.core.io.Writer (import std.core.io)");
        return c.writer = error_expr(c.at);
    }
    if (c.iface == wi) return c.writer = c.w;
    if (c.iface) {
        D.error("S002", c.w_span, "the holes are written through io.Writer, and this is " + type_name(c.iface));
        return c.writer = error_expr(c.at);
    }
    return c.writer = hoist(make_iface_at(c.w, wi, c.at, source_text(c.w_span)), c.pre, "__writer");
}

// 洞：值先存进隐藏变量（按写的先后算；format 要能取地址），按类型写
void Checker::chain_hole(WriteChain &c, hir::Expr *v, const FmtSpec &ps, Span at) {
    if (v->type->kind == TK::error) return;
    if (!v->type->is_untyped() && !is_place(v) && !comptime_only(v->type)) { // 类型这些只在编译期有的不存（format_hole 写成字符串常量）
        hir::Local *h = hidden_local("__hole", v->type, at, false);
        c.body->stmts.push_back(P.make<hir::VarStmt>(at, h, v));
        v = P.make<hir::LocalRef>(at, h);
    }
    chain_step(c, format_hole(v, ps, at, [&] { return chain_writer(c); }));
}

hir::Expr *Checker::close_chain(WriteChain &c) {
    c.loop->body = c.body;
    c.pre->stmts.push_back(c.loop);
    return P.make<hir::StmtExpr>(c.eu, c.at, c.pre, P.make<hir::LocalRef>(c.at, c.result));
}

// #write(w, s)：s 是这个 inline fn 的 fmt.Interp 参数，w 是接口值 io.Writer、或者指向有 write 方法的值的指针（值是位置时取地址）。
// 展开成一串写入：字面的一段 w.write("…")；洞在写它之前才在调用处算（try、orelse 跟着它），按类型写；前面的写出错了后面的不写、
// 洞也不算。结果是 write 返回的错误联合（E!void）
hir::Expr *Checker::write_interp(const BuiltinCall *b) {
    Span s = b->span;
    if (b->args.size() != 2) {
        D.error("S010", s, "#write takes the writer and this inline fn's fmt.Interp parameter: '#write(w, s)'");
        return error_expr(s);
    }
    hir::Expr *w = check(b->args[0], nullptr);
    if (w->type->kind == TK::error) return error_expr(s);
    WriteChain c;
    if (!resolve_writer(w, b->args[0]->span, c)) return error_expr(s);
    auto *id = dyn_cast<Ident>(b->args[1]);
    PasteFrame *pf = paste_target();
    auto ia = id && pf ? pf->interps.find(id->name) : llvm::StringMap<InterpArg>::iterator();
    if (!id || !pf || ia == pf->interps.end()) {
        // 不在贴入里（inline fn 自己的体按普通函数查）：只查 w，不展开
        hir::Expr *sv = check(b->args[1], nullptr);
        if (!is_interp(sv->type) && sv->type->kind != TK::error)
            D.error("S002", b->args[1]->span, "#write's second argument is this inline fn's fmt.Interp parameter");
        return P.make<hir::Undef>(c.eu, s);
    }
    InterpArg arg = ia->second;
    if (!arg.istr && !arg.value) return P.make<hir::Undef>(c.eu, s); // 外层自己的体只查的那一遍转交来的：没有可展开的
    open_chain(c, s);
    if (arg.value) {
        chain_bytes(c, arg.value);
    } else {
        for (const IStringPart &part : arg.istr->parts) {
            if (!part.expr) {
                chain_text(c, part.text, part.span);
                continue;
            }
            FmtSpec ps;
            if (!part.spec.empty() && !parse_spec(part.spec, part.span, ps)) continue;
            // 洞在交进插值字符串的那一层的调用处算（转交过的是最初那一层）
            PasteFrame &hf = arg.home ? *arg.home : *pf;
            Checker &hk = arg.home ? *arg.home_checker : *this;
            chain_hole(c, hk.in_caller(hf, [&](Checker &k) { return k.check(part.expr, nullptr); }), ps, part.span);
        }
    }
    return close_chain(c);
}

// @derive(.format)：生成 format(self, w: io.Writer, spec: fmt.Spec) io.Error!void，写成 Name{ .x = 1, .s = "a", .c = .red }
// （字符串加引号、枚举写 .成员、字段里的结构体用它自己的 format）
void Checker::derive_format(StructType *st, Span decl_span) {
    if (st->methods.count("format")) return; // 手写了的用手写的
    Symbol *ws = std_decl("std.core.io", "Writer"), *ss = std_decl("std.core.fmt", "Spec"), *es = std_decl("std.core.io", "Error");
    auto *wi = ws && ws->kind == Symbol::Kind::type ? dyn_cast_or_null<InterfaceType>(ws->type) : nullptr;
    Type *spec = ss && ss->kind == Symbol::Kind::type ? ss->type : nullptr;
    auto *err = es && es->kind == Symbol::Kind::type ? dyn_cast_or_null<ErrorSetType>(es->type) : nullptr;
    if (!wi || !spec || !err) {
        D.error("S004", decl_span, "@derive(.format) needs std.core.fmt: import std.core.io (or std.core.fmt)");
        return;
    }
    hir::Function *fn = synth_fn(st, "format", {{"self", st}, {"w", wi}, {"spec", spec}}, T.error_union(err, T.void_t()));
    st->methods["format"] = fn; // 先登记：字段里有自己类型的指针时也找得到
    WriteChain c;
    if (!resolve_writer(param_ref(fn, 1), st->span, c)) return;
    open_chain(c, st->span);
    chain_text(c, st->display + (st->fields.empty() ? "{}" : "{ "), st->span);
    for (size_t i = 0; i < st->fields.size(); i++) {
        const StructField &f = st->fields[i];
        chain_text(c, (i ? ", ." : ".") + f.name + " = ", st->span);
        hir::Expr *v = P.make<hir::FieldRef>(f.type, st->span, param_ref(fn, 0), (unsigned)i);
        bool quoted = is_string(f.type), member = isa<EnumType>(f.type) && !cast<EnumType>(f.type)->flags;
        if (quoted) chain_text(c, "\"", st->span);
        if (member) chain_text(c, ".", st->span);
        size_t before = D.count();
        chain_hole(c, v, FmtSpec{}, st->span);
        if (D.count() > before) { // 字段写不了：报在字段上
            D.truncate(before);
            D.error("S002", f.span, "@derive(.format) can't handle field '" + f.name + "' (" + type_name(f.type) + "): give it a 'format' method");
        }
        if (quoted) chain_text(c, "\"", st->span);
    }
    if (!st->fields.empty()) chain_text(c, " }", st->span);
    set_body(fn, nullptr, close_chain(c));
}

} // namespace bs::sema

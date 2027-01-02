//*
接口值（syntax.md 第 12.1 节）和插值字符串的展开（第 15 节）。
*//

import ..load;
import std.core.mem;
import std.core.fmt;
import std.core.text.{ascii, decode};
import std.core.collections.{List, RawList};
import std.io;
import basalt.syntax.ast;
import .hir;
import .types;
import .code_index;
import .spelling;
import .phrasebook;

// ---------------------------------------------------------------- 接口（syntax.md 第 12.1 节）：编译期当约束，运行时当胖指针

// 接口方法的签名，Self 换成 t、关联类型换成 t 里同名的（在声明它的模块里查名字；绑了的照绑的）
pub fn iface_sig(w: *World, it: *types.InterfaceInfo, m: types.InterfaceMethod, t: *Type) *Type {
    const x = Ctx{ .c = &w.mods[m.owner_unit], .self_t = t, .iface = it, .env = it.env };
    const tt = w.types;
    var ps = List(*Type).init(w.a);
    defer ps.deinit();
    for p in m.decl.params { ps.push(resolve_type(x, p.ty)); }
    const ret = if (m.decl.ret) |r| resolve_type(x, r) else tt.void_t;
    return tt.function(ps.items, ret);
}

// 运行时接口仅允许 self 使用 Self。签名在检查期驻留，生成器只读。
pub fn iface_slot_sig(w: *World, it: *types.InterfaceInfo, index: usize) *Type {
    const method = it.methods.items[index];
    if (method.slot_sig) |sig| return sig;
    const sig = iface_sig(w, it, method, w.types.u8_t());
    it.methods.items[index].slot_sig = sig;
    return sig;
}

// 两个签名对不对得上：接口写 *Self 时，收 *const T 的方法也算
fn same_sig(have: *Type, want: *Type) bool {
    const h = have.data.function;
    const wn = want.data.function;
    if (h.params.len != wn.params.len or h.ret != wn.ret) return false;
    for hp, wp, i in h.params, wn.params, [0..) {
        if (hp == wp) continue;
        if (i == 0
                and hp.data == .pointer
                and wp.data == .pointer
                and hp.data.pointer.elem == wp.data.pointer.elem
                and hp.data.pointer.is_const
                and !wp.data.pointer.is_const)
            continue;
        return false;
    }
    return true;
}

// t 满不满足 it（按结构，不写 impl）：方法名、self 的形式、参数和返回类型都对上；有默认实现的可以没有；
// 基本类型的数满足只有运算符的接口。不满足时给说明
pub fn satisfies(b: *Body, t: *Type, it: *types.InterfaceInfo) ?[]const u8 {
    const w = b.x.c.w;
    const nd = t.named();
    for a in it.assoc.items { // 先查关联的：方法的签名里要用
        const m = (if (nd != null) type_member(w, t, a) else null)
            ?? return fmt.alloc_print(b.al(), $"{tname(b, t)} doesn't satisfy {it.display}: it has no 'pub const {a}'");
        const want = (if (it.env) |e| e.get(a) else null) ?? continue; // 绑了的：要正好是它
        const have = if (m.kind == .type) m.ty else null;
        if (want != .ty or have != want.ty) {
            const shown = if (have) |h| tname(b, h) else "not a type";
            return fmt.alloc_print(b.al(), $"{tname(b, t)} doesn't satisfy {it.display}: its {a} is {shown}");
        }
    }
    if (nd != null) named_ready(w, t); // @derive 合成的运算符
    for m in it.methods.items {
        if (stays_out(m.decl)) continue; // 不进函数表的：类型自己有个同名的，各是各的
        const want = iface_sig(w, it, m, t);
        var f: ?*hir.Function = null;
        if (nd != null and is_operator_name(m.name)) { // 运算符：在重载里找签名对得上的
            if (nd.ops.get_ptr(m.name)) |fs| {
                if (fs.items.len != 0) f = fs.items[0];
                for g in fs.items {
                    if (g.ty != null and same_sig(g.ty, want)) f = g;
                }
            }
        } else if (nd != null) {
            f = method_of(w, t, m.name);
        }
        if (f == null) {
            if (m.decl.body != null) continue;
            if (m.name.starts_with("operator") and t.is_numeric()) continue;
        } else if (f.ty != null and same_sig(f.ty, want)) {
            continue;
        } else if (m.decl.body != null) {
            return fmt.alloc_print(
                b.al(), $"{f.display} doesn't match the default in {it.display}: it should be {tname(b, want)}"
            );
        }
        if (f != null and f.ty != null) return apart(b, t, it, f, want);
        return fmt.alloc_print(
            b.al(), $"{tname(b, t)} doesn't satisfy {it.display}: it has no method '{m.name}' of type {tname(b, want)}"
        );
    }
    return null;
}

// 方法有，签名和接口要的不一样：差在哪。最常见的是 self 按值收——接口是经指针调的
fn apart(b: *Body, t: *Type, it: *const types.InterfaceInfo, f: *const hir.Function, want: *Type) []const u8 {
    const lead = fmt.alloc_print(b.al(), $"{tname(b, t)} doesn't satisfy {it.display}: its '{f.decl.name}'");
    if (copies_self(f, t, want)) return fmt.alloc_print(
        b.al(),
        $"{lead} takes a copy of self, and an interface calls it through a pointer: write 'self: {tname(b, want.data.function.params[0])}'"
    );
    return fmt.alloc_print(b.al(), $"{lead} is {tname(b, f.ty.!)}, the interface has {tname(b, want)}");
}

// 只差在 self：这里按值收，接口要指针
fn copies_self(f: *const hir.Function, t: *const Type, want: *const Type) bool {
    const have = f.ty.!.data.function;
    const w = want.data.function;
    return have.params.len == w.params.len
        and have.params.len != 0
        and have.params[0] == t
        and w.params[0].data == .pointer
        and w.params[0].data.pointer.elem == t;
}

/// 刚报的“不满足接口”：差的是 self 按值收的，几个方法一起改成收指针
pub fn receiver_fix(b: *Body, t: *Type, it: *types.InterfaceInfo) void {
    const w = b.x.c.w;
    if (t.named() == null) return;
    for a in it.assoc.items { if (type_member(w, t, a) == null) return; } // 签名里要用的关联类型还没有
    var edits = RawList(Edit){};
    for m in it.methods.items {
        const f = method_of(w, t, m.name) ?? continue;
        const want = iface_sig(w, it, m, t);
        if (f.ty == null or !copies_self(f, t, want) or w.prog.units.items[f.unit].prefix.starts_with("std.")) continue;
        const at = f.decl.params[0].ty.!.span.begin;
        edits.push(b.al(), .{
            .span = .{ .unit = f.unit, .begin = at, .end = at },
            .text = if (want.data.function.params[0].data.pointer.is_const) "*const " else "*"
        });
    }
    if (edits.items.len != 0) w.fix("take self through a pointer", edits.items);
}

fn mentions_self(n0: ?*ast.Node) bool {
    const n = n0 ?? return false;
    return switch (n.data) {
        .self_type => true,
        .ptr_type => |p| mentions_self(p.elem),
        .slice_type => |s| mentions_self(s.elem),
        .array_type => |a| mentions_self(a.elem),
        .optional_type, .error_union_type => |e| mentions_self(e),
        .call => |c| {
            for a in c.args {
                if (mentions_self(a)) return true;
            }
            return false;
        },
        else => false,
    };
}

// 能不能当运行时的接口值：方法只能收 *Self / *const Self，别处不能有 Self，不能是泛型的，不带关联类型；不能时给说明
fn runtime_problem(b: *Body, it: *types.InterfaceInfo) ?[]const u8 {
    for a in it.assoc.items {
        const bound = if (it.env) |e| e.contains(a) else false;
        if (!bound)
            return fmt.alloc_print(
                b.al(),
                $"{it.display} can't be a runtime interface value: bind its associated '{a}' first, e.g. '{it.display}(.{{ .{a} = u32 }})'"
            );
    }
    for m in it.methods.items {
        const f = m.decl;
        const p0 = if (f.params.len != 0) f.params[0].ty else null;
        const self_ptr = p0 != null and p0.data == .ptr_type and p0.data.ptr_type.elem.data == .self_type;
        var other = mentions_self(f.ret);
        for p in f.params[1..] { other = other or mentions_self(p.ty); }
        if (!self_ptr)
            return fmt.alloc_print(
                b.al(),
                $"{it.display} can't be a runtime interface value: its method '{m.name}' doesn't take self as '*Self' or '*const Self'"
            );
        if (other)
            return fmt.alloc_print(
                b.al(), $"{it.display} can't be a runtime interface value: its method '{m.name}' uses Self outside self"
            );
        if (is_generic_fn(f) and f.body == null)
            return fmt.alloc_print(
                b.al(),
                $"{it.display} can't be a runtime interface value: its method '{m.name}' is generic, and a value's methods are called through a table (one with a body here isn't in the table and can be)"
            );
    }
    return null;
}

// 接口 it 的方法 m 的签名里：Self 是 t
pub fn self_ctx(b: *Body, it: *types.InterfaceInfo, m: types.InterfaceMethod, t: *Type) Ctx {
    return .{ .c = &b.x.c.w.mods[m.owner_unit], .self_t = t, .iface = it, .env = it.env };
}

// 接口的默认实现按具体的类型展开的一份（Self 换成 t；每个模块一份）
pub fn iface_default(b: *Body, it: *types.InterfaceInfo, slot: usize, t: *Type) *hir.Function {
    const m = it.methods.items[slot];
    const home = &b.x.c.w.mods[m.owner_unit];
    const ip: u64 = #int_from_ptr(m.decl);
    const tp: u64 = #int_from_ptr(t);
    const key = fmt.alloc_print(b.al(), $"{ip}/{tp}");
    if (home.defaults.get(key)) |f| return f;
    const x = Ctx{ .c = home, .self_t = t, .iface = it };
    const func = new_function(x, m.decl, null, true);
    is_default(b.al(), func, it, t);
    home.defaults.put(b.al(), key, func);
    resolve_signature(home.w, func);
    return func;
}

/// func 是接口 it 的默认实现，Self 是 t：叫什么、体在哪个接口里查
pub fn is_default(a: mem.Allocator, func: *hir.Function, it: *types.InterfaceInfo, t: *Type) void {
    func.symbol = fmt.alloc_print(a, $"{it.name}.{func.decl.name}({types.type_key(a, t)})");
    func.display = fmt.alloc_print(a, $"{it.display}.{func.decl.name}({types.type_name(a, t)})");
    func.self_t = t;
    func.iface = it;
}

// t 没有的方法：在接口的默认实现里（Self 是 t）、或者泛型里 where 约束了 t 的接口有默认实现时用它
pub fn default_for(b: *Body, t: *Type, name: []const u8) ?*hir.Function {
    if (b.x.self_t) |st| {
        if (st == t and b.x.iface != null) {
            if (default_in(b, b.x.iface, t, name)) |f| return f;
        }
    }
    for bd in b.x.bounds {
        if (bd.ty != t) continue;
        if (default_in(b, bd.iface, t, name)) |f| return f;
    }
    return null;
}

// func 是类型自己的方法时，管着这里的接口（where 约束、正在查的默认实现是谁的、Shape.f(&x) 写的那个）里同名的那条声明
pub fn ifaces_method(b: *Body, func: *hir.Function) ?*const types.InterfaceMethod {
    const t = func.owner ?? return null;
    if (b.through) |it| { if (it.method_index(func.decl.name)) |i| return &it.methods.items[i]; }
    if (b.x.self_t == t) if (b.x.iface) |it| { if (it.method_index(func.decl.name)) |i| return &it.methods.items[i]; }
    for bd in b.x.bounds {
        if (bd.ty != t) continue;
        if (bd.iface.method_index(func.decl.name)) |i| return &bd.iface.methods.items[i];
    }
    return null;
}

// 接口的方法 m 第 i 个参数（self 是第 0 个）的默认值，在调用处补（同 calls.call_default）；报过错是 null
pub fn method_default(b: *Body, m: *const types.InterfaceMethod, i: usize, t: *Type, at: ast.Span) ?*hir.Expr {
    const dv = m.decl.params[i].value ?? return null;
    return if (is_src_call(dv)) src_value(b, at) else param_default(Ctx{ .c = &b.x.c.w.mods[m.owner_unit] }, t, dv);
}

fn default_in(b: *Body, it: *types.InterfaceInfo, t: *Type, name: []const u8) ?*hir.Function {
    const i = it.method_index(name) ?? return null;
    const d = it.methods.items[i].decl;
    if (d.body == null or is_generic_fn(d)) return null; // 泛型的：generic_default
    return iface_default(b, it, i, t);
}

// Shape.describe(&x, …)：对具体的类型调接口的方法（类型自己有就调自己的，没有调默认实现）；
// Shape.describe_default(self, …)：总是调默认实现（在覆盖里调被覆盖的）
pub fn iface_static_call(b: *Body, n: *ast.Node, it: *types.InterfaceInfo, f: ast.FieldExpr, c: ast.Call) *hir.Expr {
    const only_default = f.name.ends_with("_default");
    const name = if (only_default) f.name[0 .. f.name.len - "_default".len] else f.name;
    const i = it.method_index(name);
    if (i == null) {
        const like = spelling.of_interface(it, name);
        const one = like.len == 0 and c.args.len == 1; // io.Reader.of(&x)
        const what = if (one) b.x.c.span_text(b.at(c.args[0].span)) else "";
        const how = if (one) fmt.alloc_print(
            b.al(), $": an interface value is made with 'as', '{what} as {b.x.c.span_text(b.at(f.base.span))}'"
        ) else "";
        spelling.rep_like(b, "S012", f.name_span, $"{it.display} has no method '{name}'{how}", f.name, like);
        if (how.len != 0)
            b.x.c.guess(
                "make it with 'as'", b.at(n.span),
                fmt.alloc_print(b.al(), $"{what} as {b.x.c.span_text(b.at(f.base.span))}")
            );
        return error_expr(b, n.span);
    }
    const m = it.methods.items[i];
    code_index.index_iface_method(b.x.c, b.at(f.name_span), it, m);
    if (only_default and m.decl.body == null) {
        rep(b, "S012", f.name_span, $"'{it.display}.{m.name}' has no default implementation");
        return error_expr(b, n.span);
    }
    if (c.args.len == 0) {
        rep(b, "S010", n.span, $"'{it.display}.{f.name}' takes self as its first argument");
        return error_expr(b, n.span);
    }
    const self = expr(b, c.args[0], null);
    if (is_err(self.ty)) return error_expr(b, n.span);
    var recv = self.ty;
    if (recv.data == .pointer and !recv.data.pointer.many) recv = recv.data.pointer.elem;
    if (satisfies(b, recv, it)) |why| {
        rep(b, "S027", c.args[0].span, $"{why}");
        receiver_fix(b, recv, it);
        return error_expr(b, n.span);
    }
    const own: ?*hir.Function = if (recv.named() != null and !only_default) method_of(b.x.c.w, recv, m.name) else null;
    if (own == null and is_generic_fn(m.decl)) {
        const self_t = resolve_type(self_ctx(b, it, m, recv), m.decl.params[0].ty);
        var given = c;
        given.args = c.args[1..];
        return generic_call(b, n, m.decl, m.owner_unit, null, given, coerce(b, self, self_t), .{ .it, .t = recv });
    }
    const func = own ?? iface_default(b, it, i, recv);
    const sig = func.ty ?? return error_expr(b, n.span);
    if (sig.data.function.params.len == 0) return error_expr(b, n.span);
    var rest = c;
    rest.args = c.args[1..];
    const was = b.through;
    b.through = it;
    defer b.through = was;
    return call_direct(b, n, func, coerce(b, self, sig.data.function.params[0]), rest);
}

// &x as Shape：从指针造接口值；函数表里类型有自己的方法就放自己的，没有放默认实现按它展开的那份
pub fn make_iface(b: *Body, e: *hir.Expr, it_t: *Type, span: ast.Span, shown: []const u8) *hir.Expr {
    const it = it_t.data.interface_;
    if (e.ty.data != .pointer or e.ty.data.pointer.many or e.ty.data.pointer.elem.data == .interface_) {
        rep(b, "S027", span, $"an interface value is made from a pointer: write '&{shown} as {it.display}'");
        if (e.ty.data != .pointer and is_place(e))
            b.x.c.fix(
                fmt.alloc_print(b.al(), $"take its address: '&{shown}'"),
                .{ .unit = e.span.unit, .begin = e.span.begin, .end = e.span.begin },
                "&"
            );
        return error_expr(b, span);
    }
    if (runtime_problem(b, it)) |p| {
        rep(b, "S027", span, $"{p}");
        return error_expr(b, span);
    }
    const pt = e.ty.data.pointer;
    const t = pt.elem;
    if (satisfies(b, t, it)) |why| {
        rep(b, "S027", span, $"{why}");
        receiver_fix(b, t, it);
        return error_expr(b, span);
    }
    var slots = List(?*hir.Function).init(b.al());
    for m, i in it.methods.items, [0..) {
        const self_const = m.decl.params[0].ty.!.data.ptr_type.is_const;
        if (pt.is_const and !self_const) {
            rep(b, "S027", span, $"a pointer to const can't become {it.display}: its method '{m.name}' changes self");
            return error_expr(b, span);
        }
        if (stays_out(m.decl)) {
            slots.push(null);
            continue;
        }
        _ = iface_slot_sig(b.x.c.w, it, i);
        const f = (if (t.named() != null) method_of(b.x.c.w, t, m.name) else null) ?? iface_default(b, it, i, t);
        note_first_call(b, f, span); // 转成接口就是用了它：里面报的错要能一层层指回这里
        if (it.name == "std.core.mem.Allocator" and m.name == "alloc") f.allocator_alloc = true;
        slots.push(f);
    }
    code_index.index_impl_use(b.x.c, b.at(span), t, it_t);
    const mi = mem.create(b.al(), hir.MakeIface);
    mi.* = .{
        .ptr = e,
        .table = fmt.alloc_print(b.al(), $"{it.name}.for({types.type_key(b.al(), t)})"),
        .slots = slots.to_owned_slice()
    };
    return mk(b, it_t, span, .{ .make_iface = mi });
}

// 不进函数表的默认实现：收插值字符串的（贴进调用处）、泛型的（照这次的类型造实例，self 是接口值自己）
fn stays_out(decl: *ast.FnDecl) bool {
    return decl.body != null and (takes_interp(decl) or is_generic_fn(decl));
}

pub const GenericDefault = struct { through: ByIface, m: *const types.InterfaceMethod };

// t 没有的方法，接口的默认实现里有个泛型的：经哪个接口（同 default_for）
pub fn generic_default(b: *Body, t: *Type, name: []const u8) ?GenericDefault {
    if (b.x.self_t == t) if (b.x.iface) |it| if (generic_in(it, t, name)) |x| return x;
    for bd in b.x.bounds { if (bd.ty == t) if (generic_in(bd.iface, t, name)) |x| return x; }
    return null;
}

fn generic_in(it: *types.InterfaceInfo, t: *Type, name: []const u8) ?GenericDefault {
    const m = &it.methods.items[it.method_index(name) ?? return null];
    if (m.decl.body == null or !is_generic_fn(m.decl)) return null;
    return .{ .through = .{ .it, .t }, .m };
}

// s.name()：经函数表调（运行时的接口里 Self 只在 self 上，签名里的 Self 拿 u8 占位，self 按指针传）
fn takes_interp(decl: *ast.FnDecl) bool {
    for p in decl.params {
        const node = p.ty ?? continue;
        if (node.data == .field and node.data.field.name == "Interp") return true;
    }
    return false;
}

pub fn iface_method_call(b: *Body, n: *ast.Node, it_t: *Type, v: *hir.Expr, f: ast.FieldExpr, c: ast.Call) *hir.Expr {
    const args = c.args;
    const it = it_t.data.interface_;
    const i = it.method_index(f.name);
    if (i == null) {
        if (it.display == "Allocator" and f.name in .{
            "print", "printf", "sprintf", "format", "alloc_print", "text"
        }) {
            const own = b.x.c.span_text(b.at(f.base.span));
            rep(
                b, "S012", f.name_span,
                $"an Allocator only gives memory: text made in it is 'fmt.alloc_print({own}, $\"…{{x}}…\")' (import std.core.fmt)"
            );
            if (args.len != 0 and args[0].data == .istring) b.x.c.guess(
                fmt.alloc_print(b.al(), $"write 'fmt.alloc_print({own}, …)'"),
                b.at(.{ .begin = f.base.span.begin, .end = args[0].span.begin }),
                fmt.alloc_print(b.al(), $"fmt.alloc_print({own}, ")
            );
            return error_expr(b, n.span);
        }
        if (spelling.function_not_method(b.x.c, b.at(f.name_span), it_t, f.name)) |x| {
            rep(
                b, "S012", f.name_span,
                $"{it.display} has no method '{f.name}': {spelling.not_method(b.x.c, n, &f, &x)}"
            );
            spelling.offer_function(b.x.c, n, &f, &x, args.len);
        } else if (phrasebook.said_instead(it.attrs, f.name)) |how| {
            rep(b, "S012", f.name_span, $"{it.display} has no method '{f.name}': here it's written '{how}'");
        } else if (phrasebook.written_on_std(it.display, f.name)) |how| {
            rep(b, "S012", f.name_span, $"{it.display} has no method '{f.name}': {how}");
        } else if (on_argument(b, n, it_t, &f, args)) { // fs.set_len(file, n)：是 File 的方法
        } else spelling.rep_like(
            b, "S012", f.name_span, $"{it.display} has no method '{f.name}'", f.name, spelling.of_interface(it, f.name)
        );
        return error_expr(b, n.span);
    }
    const m = it.methods.items[i];
    code_index.index_iface_method(b.x.c, b.at(f.name_span), it, m);
    if (m.decl.body != null and takes_interp(m.decl)) { // 插值方法不占用函数表槽，在调用处展开
        const inst = iface_default(b, it, i, it_t);
        const isig = inst.ty ?? return error_expr(b, n.span);
        if (isig.data.function.params.len == 0) return error_expr(b, n.span);
        const pre = new_block(b, n.span);
        var place = v;
        if (!is_place(v)) {
            const tmp = hidden_local(b, "__iface", it_t, n.span);
            pre.stmts.push(b.al(), var_stmt(b, n.span, tmp, v));
            place = local_ref(b, tmp, n.span);
        }
        const self = coerce(b, addr_of(b, place, n.span), isig.data.function.params[0]);
        return with_pre(b, pre, paste_call(b, n, inst, self, c, &.{}), n.span);
    }
    if (m.decl.body != null and is_generic_fn(m.decl)) { // 泛型的默认实现：Self 就是这个接口，self 指着接口值
        // 接口值就两个指针，抄一份再取地址：放在 const 里的也能调收 *Self 的（改的是它指着的东西，不是它）
        const pre = new_block(b, n.span);
        const tmp = hidden_local(b, "__iface", it_t, n.span);
        tmp.is_mut = true;
        pre.stmts.push(b.al(), var_stmt(b, n.span, tmp, v));
        const self_t = resolve_type(self_ctx(b, it, m, it_t), m.decl.params[0].ty);
        const self = coerce(b, addr_of(b, local_ref(b, tmp, n.span), n.span), self_t);
        return with_pre(b, pre, generic_call(b, n, m.decl, m.owner_unit, null, c, self, .{ .it, .t = it_t }), n.span);
    }
    const sig = iface_slot_sig(b.x.c.w, it, i);
    const ps = sig.data.function.params;
    var least = ps.len; // 末尾写了默认值的能不给
    while (least > 1 and least <= m.decl.params.len and m.decl.params[least - 1].value != null) least -= 1;
    if (args.len + 1 > ps.len or args.len + 1 < least) {
        const other = spelling.module_function(
            b.x.c, b.at(f.name_span), m.owner_unit, f.name, first_given(b, f.base, args)
        );
        rep(
            b, "S010", n.span,
            $"'{it.display}.{f.name}' takes {how_many(b, m.decl.params, 1)}, got {args.len}{if (other) |x| x.how else phrasebook.written_on_std(it.display, f.name) ?? param_names(b, m.decl.params, m.owner_unit, 1, args, n)}"
        );
        if (other) |*x| spelling.offer_function(b.x.c, n, &f, x, args.len);
        return error_expr(b, n.span);
    }
    // a.alloc(T, n)：接口的方法不收类型，要的是模块里带类型的那个（mem.alloc(a, T, n)）
    if (args.len != 0 and (as_type_name(b.x, args[0]) != null or looks_like_type(b.x.c, args[0]))) {
        if (spelling.module_function(
            b.x.c, b.at(f.name_span), m.owner_unit, f.name, first_given(b, f.base, args)
        )) |other| {
            rep(b, "S010", n.span, $"'{it.display}.{f.name}' doesn't take a type{other.how}");
            spelling.offer_function(b.x.c, n, &f, &other, args.len);
            return error_expr(b, n.span);
        }
    }
    var out = List(*hir.Expr).init(b.al());
    for a, k in args, [0..) { out.push(expr(b, a, ps[k + 1])); }
    for k in [args.len + 1 .. ps.len) { // 没给的照默认值，在调用处补（同 calls.call_default）
        out.push(method_default(b, &it.methods.items[i], k, ps[k], n.span) ?? return error_expr(b, n.span));
    }
    const ic = mem.create(b.al(), hir.IfaceCall);
    ic.* = .{ .iface = v, .slot = i as u32, .sig, .args = out.to_owned_slice() };
    return mk(b, sig.data.function.ret, n.span, .{ .iface_call = ic });
}

// ---------------------------------------------------------------- 插值字符串（syntax.md 第 15 节）：#write 展开成一串写入

// fn 的 fmt.Interp 参数拿到的：插值字符串（等 #write 展开，洞回到调用处算），或者一个算好的字符串
pub const InterpArg = struct {
    name: []const u8,
    parts: ?[]ast.IStringPart = null,
    value: ?*hir.Expr = null,
    at: ?*Body = null, // 洞在哪一段里算：外层 fn 转交下来的是最初写插值字符串的调用处（空的是这一层的调用处）
};

pub fn find_interp(pf: *Paste, name: []const u8) ?*InterpArg {
    for *ia in pf.interps.items {
        if (ia.name == name) return ia;
    }
    return null;
}

// std 里的一个声明（格式化要 std.core.fmt 的 write_* 和 Spec、std.core.io 的 Writer）
pub fn std_decl(w: *World, module: []const u8, name: []const u8) ?*Symbol {
    const m = std_module(w, module) ?? return null;
    const s = hide_symbol(m, name) ?? return null;
    resolve(m, s);
    return s;
}

const no_std: u32 = 0xffff_ffff; // World.std_mods 里：没有这个模块

// 程序里读进来的 std 模块；没 import 到的是 null
pub fn std_module(w: *World, module: []const u8) ?*Checker {
    if (w.std_mods_at != w.mods.len) {
        w.std_mods.clear();
        w.std_mods_at = w.mods.len;
    }
    // 问过的记着：每个参数的类型都要问一次“是不是 fmt.Interp”
    if (w.std_mods.get(module)) |i| return if (i == no_std) null else &w.mods[i];
    // 先找名字一模一样的模块，再找 std 整理文件夹以后挪了位置的（load.std_named：同一个 std 包、最后一段一样）
    var found: u32 = no_std;
    for pass in [0..2) {
        for i in [0..w.mods.len) {
            const prefix = w.prog.units.items[i].prefix;
            if (if (pass == 0) prefix == module else load.std_named(prefix, module)) {
                found = i as u32;
                break;
            }
        }
        if (found != no_std) break;
    }
    w.std_mods.put(w.a, mem.dupe(w.a, u8, module), found);
    return if (found == no_std) null else &w.mods[found];
}

// std 的模块 module 里叫 name 的泛型函数：前面的编译期参数是 ct（类型、编译期的整数），后面的实参是 args——按类型展开、调它
// （十进制、定点的运算符换成调 std 的函数用：sema/decimals.bsl、fixed_point.bsl）
pub fn call_std(
    b: *Body, module: []const u8, name: []const u8, ct: []const hir.Value, args: []const *hir.Expr, at: Span
) *hir.Expr {
    const w = b.x.c.w;
    const s = std_decl(w, module, name);
    if (s == null) {
        b.x.c.err("S004", at, fmt.alloc_print(b.al(), $"this needs {module}.{name} (the standard library)"));
        return mk_at(b, b.tt().error_t, at, .undef);
    }
    const f = s.decl.!.data.fn_decl;
    const np = f.params.len;
    const al = b.al();
    const fixed = mem.alloc(al, ?hir.Value, np);
    const checked = mem.alloc(al, ?*hir.Expr, np);
    const lams = mem.alloc(al, ?*ast.Node, np);
    for k in [0..np) {
        fixed[k] = if (k < ct.len) ct[k] else null;
        checked[k] = if (k >= ct.len and k - ct.len < args.len) args[k - ct.len] else null;
        lams[k] = null;
    }
    const span = ast.Span{ .begin = at.begin, .end = at.end };
    const inst = fn_instance(b, &w.mods[s.owner], f, null, fixed, checked, lams, span)
        ?? return mk_at(b, b.tt().error_t, at, .undef);
    const sig = (inst.ty ?? return mk_at(b, b.tt().error_t, at, .undef)).data.function;
    var xs = List(*hir.Expr).init(al);
    for x, k in args, [0..) { // 实例的参数里编译期的不占位置（同 generic_call）
        if (k < sig.params.len) xs.push(coerce(b, x, sig.params[k]));
    }
    return mk_at(b, sig.ret, at, .{ .call = .{ .callee = inst, .args = xs.to_owned_slice() } });
}

// 洞的格式：[[填充]对齐][+][0][宽度][,][.精度][x X b o e E c]
const FmtSpec = struct {
    fill: u32 = ' ',
    align: u8 = 0,
    plus: bool = false,
    zero: bool = false,
    comma: bool = false, // 三位一组隔开
    width: u32 = 0,
    precision: i32 = -1,
    radix: u8 = 0, // x X b o、e E（浮点的科学计数法），或者 c：一个字节、一个码点写成字
    debug: bool = false, // ?：照字面量的样子写（std.core.fmt.debug）
    wide: ?*hir.Expr = null, // 运行时才知道的宽度、精度
    digits: ?*hir.Expr = null,
    pattern: ?*const ast.IStringPart = null, // 不是上面这些写法：交给类型自己的 format_as（{d:yyyy-MM-dd}）
};

// 直接写在洞里的向量，写了格式的一串数（{xs:.2}）：里面一个数的类型。没写格式的数组、切片不算：打整串要写 ':?'
fn numbers_in(t: *Type, ps: *const FmtSpec) ?*Type {
    if (ps.debug or ps.radix == 'c') return null;
    if (t.data is .vector v) return if (v.rows == 0) v.elem else null;
    const elem = if (t.data is .array x) x.elem else if (t.data is .slice s) s.elem else return null;
    const plain = ps.width == 0 and ps.wide == null and ps.precision < 0 and ps.radix == 0 and !ps.plus and !ps.zero
        and !ps.comma;
    return if (!plain and !types.is_string(t) and (elem.is_int() or elem.is_float())) elem else null;
}

// 格式里算出来的宽度、精度：u32
fn spec_count(b: *Body, n: *ast.Node, what: []const u8) ?*hir.Expr {
    const v = check(b, n, b.tt().usize_t());
    if (is_err(v.ty)) return null;
    if (v.ty.data == .untyped_int or v.ty.is_int() and !v.ty.data.int.is_signed) return convert_count(b, v);
    if (v.ty.is_int()) {
        rep(b, "S002", n.span, $"a {what} can't be negative, and {tname(b, v.ty)} can: 'n as u32'");
        fix(b, "add 'as u32'", .{ .begin = n.span.end, .end = n.span.end }, " as u32");
        return null;
    }
    rep(b, "S002", n.span, $"a {what} is a whole number, found {tname(b, v.ty)}");
    return null;
}

fn convert_count(b: *Body, v: *hir.Expr) *hir.Expr {
    const u32_t = b.tt().int_t(32, false, false);
    if (v.data == .int) return mk_at(b, u32_t, v.span, .{ .int = #min(#max(v.data.int, 0), 100000) });
    return mk_at(b, u32_t, v.span, .{ .cast = .{ .kind = .int_resize, .value = v } });
}

pub fn parse_spec(b: *Body, part: *const ast.IStringPart) ?FmtSpec {
    const s = part.spec;
    var out = FmtSpec{};
    if (s == "?") return .{ .debug = true };
    var i: usize = 0;
    const cl: usize = if (s.len == 0) 0 else if (s[0] < 0x80) 1 else if (s[0] < 0xe0) 2 else if (s[0] < 0xf0) 3 else 4;
    if (cl != 0 and cl < s.len and (s[cl] == '<' or s[cl] == '>' or s[cl] == '^')) {
        out.fill = decode(s[0..cl]).cp;
        out.align = s[cl];
        i = cl + 1;
    } else if (s.len != 0 and (s[0] == '<' or s[0] == '>' or s[0] == '^')) {
        out.align = s[0];
        i = 1;
    }
    if (i < s.len and s[i] == '+') {
        out.plus = true;
        i += 1;
    }
    if (i < s.len and s[i] == '0') {
        out.zero = true;
        i += 1;
    }
    if (part.wide != null and s[i..].starts_with("{}")) {
        out.wide = spec_count(b, part.wide, "width") ?? return null;
        i += 2;
    }
    while (i < s.len and s[i] >= '0' and s[i] <= '9' and out.width < 100000) : (i += 1)
        out.width = out.width * 10 + (s[i] - '0');
    if (i < s.len and s[i] == ',') {
        out.comma = true;
        i += 1;
    }
    var bad = false;
    if (i < s.len and s[i] == '.') {
        out.precision = 0;
        i += 1;
        const from = i;
        if (part.digits != null and s[i..].starts_with("{}")) {
            out.digits = spec_count(b, part.digits, "precision") ?? return null;
            i += 2;
        }
        while (i < s.len and s[i] >= '0' and s[i] <= '9' and out.precision < 100000) : (i += 1)
            out.precision = out.precision * 10 + ((s[i] - '0') as i32);
        bad = i == from or (s[from] == '0' and i - from > 1); // {x:0.00} 是别处的“两位小数”，不是零位
    }
    if (i < s.len and s[i] in .{ 'x', 'X', 'b', 'o', 'e', 'E', 'c' }) {
        out.radix = s[i];
        i += 1;
    }
    if (bad or i != s.len) return .{ .pattern = part };
    return out;
}

// 冒号后面写的不是格式、值的类型也没有自己的写法：说该怎么写
pub fn bad_spec(b: *Body, part: *const ast.IStringPart) void {
    const s = part.spec;
    const at = part.span;
    if (s.index_of("#")) |hash| if (hash + 2 == s.len and s[^1] in .{ 'x', 'X', 'b', 'o' }) { // {n:#x}（Rust、Python）
        const start = if (s[^1] == 'b') "0b" else if (s[^1] == 'o') "0o" else "0x";
        rep(b, "S002", at, $"the '{start}' in front is written in the text: '{start}{{n:{s[s.len - 1 ..]}}}'");
        const whole = b.x.c.span_text(b.at(at)); // 式子:格式，外面是花括号
        if (whole.ends_with(s) and at.begin != 0) {
            const expr_text = whole[0 .. whole.len - s.len];
            b.x.c.fix(
                fmt.alloc_print(b.al(), $"write '{start}' in the text"),
                b.at(.{ .begin = at.begin - 1, .end = at.end }),
                fmt.alloc_print(b.al(), $"{start}{{{expr_text}{s[0..hash]}{s[hash + 1 ..]}")
            );
        }
        return;
    };
    if (s.len > 1 and s[0] == '-' and s[1] in ['0'..'9']) { // C 的 %-20s
        const right = fmt.alloc_print(b.al(), $"<{s[1..]}");
        rep(b, "S002", at, $"left-aligned is '<' here: ':{right}'");
        const whole = b.at(at);
        if (b.x.c.span_text(whole).ends_with(s))
            b.x.c.fix(
                fmt.alloc_print(b.al(), $"write ':{right}'"),
                .{ .unit = whole.unit, .begin = whole.end - s.len as u32, .end = whole.end }, right
            );
        return;
    }
    const rewrite = |right: []const u8| => {
        const whole = b.at(at);
        if (b.x.c.span_text(whole).ends_with(s))
            b.x.c.fix(
                fmt.alloc_print(b.al(), $"write ':{right}'"),
                .{ .unit = whole.unit, .begin = whole.end - s.len as u32, .end = whole.end }, right
            );
    };
    // {avg:.3f}、{avg:%.3f}、{n:5d}、{s:>8s}：C、Python 的类型字母，这里照值自己的类型来
    if (s.len > 1 and s[^1] in .{ 'f', 'd', 'i', 's', 'u', 'l', 'g' } and s[^2] in ['0'..'9']) {
        const right = (s.strip_prefix("%") ?? s)[0..^1];
        rep(b, "S002", at, $"there's no letter for the type here, the value's own type decides: ':{right}'");
        return rewrite(right);
    }
    if (picture_spec(b, s)) |right| { // {x:0.00}、{x:#,##0.00}、{x:F2}、{x:N2}（C#、Java、Excel）
        rep(b, "S002", at, $"digits after the point are written '.2' here, a comma between thousands ',': ':{right}'");
        return rewrite(right);
    }
    if (s in .{ "bytes", "size", "human", "filesize", "KB", "KiB", "MB", "MiB" }) { // {n:bytes}
        const whole = b.x.c.span_text(b.at(at)); // 式子:格式
        const value = if (whole.ends_with(s)) whole[0 .. whole.len - s.len].trim_end(": ") else "n";
        rep(
            b, "S002", at,
            $"a number of bytes as KiB, MiB is a value of its own: '{{fmt.bytes({value})}}' (import std.core.fmt)"
        );
        if (whole.ends_with(s)) b.x.c.fix(
            fmt.alloc_print(b.al(), $"write 'fmt.bytes({value})'"), b.at(at),
            fmt.alloc_print(b.al(), $"fmt.bytes({value})")
        );
        return;
    }
    if (s[^1] == 'B') { // {n:>10B}、{n:.1B}：别处是“多少字节”
        const rest = if (s.len > 1) fmt.alloc_print(b.al(), $":{s[0..^1]}") else "";
        rep(
            b, "S002", at,
            $"a number of bytes as KiB, MiB is a value of its own: '{{fmt.bytes(n){rest}}}' (import std.core.fmt)"
        );
        return;
    }
    if (s[^1] == '%' and !s[0..^1].contains("%")) { // {x:.1%}（Python）
        const rest = if (s.len > 1) fmt.alloc_print(b.al(), $":{s[0..^1]}") else "";
        rep(b, "S002", at, $"a percentage is worked out in the hole and '%' is text after it: '{{100 * x{rest}}}%'");
        return;
    }
    if (date_pattern(b, s)) |own| { // {now:%Y-%m-%d}：strftime 的
        rep(
            b, "S002", at,
            $"'{s}' is strftime's, and this isn't a DateTime or a Date (those take ':{own}')"
        );
        return;
    }
    for word in [_][]const u8{ "yy", "MM", "dd", "HH", "hh", "mm" } {
        if (!s.contains(word)) continue;
        rep(
            b, "S002", at,
            $"'{s}' is a date's pattern, and this isn't a DateTime or a Date"
        );
        return;
    }
    rep(
        b, "S002", at,
        $"bad format '{s}': write [[fill]align][+][0][width][,][.precision][x X b o e E c], e.g. '{{n:>8}}', '{{n:08}}', '{{n:x}}', '{{avg:.2}}', '{{ch:c}}' (a character); '{{v:?}}' shows any value the way it is written"
    );
}

// 0.00、#,##0.0、F2、N0 换成这里的写法；不是这种的是 null
fn picture_spec(b: *Body, s: []const u8) ?[]const u8 {
    if (s.len > 1 and s[0] in .{ 'F', 'f', 'N', 'n' } and s[1..].all(ascii.is_digit)) {
        return fmt.alloc_print(b.al(), $"{if (s[0] in .{ 'N', 'n' }) "," else ""}.{s[1..]}");
    }
    if (!s.all(|c| => c in "#0,.") or !s.contains("0") and !s.contains("#")) return null;
    const digits = s.after(".").len;
    return fmt.alloc_print(b.al(), $"{if (s.contains(",")) "," else ""}.{digits}");
}

// strftime 的格式（%Y%m%d-%H%M%S）换成 to_text 的（yyyyMMdd-HHmmss）；有不认识的、不是这种的是 null
pub fn date_pattern(b: *Body, s: []const u8) ?[]const u8 {
    if (!s.contains("%")) return null;
    var out = List(u8).init(b.al());
    var i: usize = 0;
    var quoted = false;
    while (i < s.len) : (i += 1) {
        const letter = s[i] != '%' and ascii.is_alpha(s[i]); // 照原样写的字母放在单引号里
        if (letter != quoted) out.push('\'');
        quoted = letter;
        if (s[i] != '%') { out.push(s[i]); continue; }
        i += 1;
        if (i == s.len) return null;
        out.append_slice(switch (s[i]) {
            'Y' => "yyyy", 'y' => "yy", 'm' => "MM", 'd' => "dd", 'H' => "HH", 'M' => "mm", 'S' => "ss", 'I' => "hh",
            'p' => "a",
            'B' => "MMMM",
            'b' => "MMM",
            'A' => "EEEE",
            'a' => "EEE",
            'F' => "yyyy-MM-dd",
            'T' => "HH:mm:ss",
            'R' => "HH:mm", '%' => "%",
            else => return null
        });
    }
    if (quoted) out.push('\'');
    return out.to_owned_slice();
}

// 格式落成 std.core.fmt.Spec 的值（常量）
fn spec_value(b: *Body, ps: FmtSpec, at: ast.Span) *hir.Expr {
    const s = std_decl(b.x.c.w, "std.core.fmt", "Spec");
    if (s == null) {
        rep(b, "S004", at, $"formatting needs std.core.fmt.Spec (import std.core.fmt)");
        return error_expr(b, at);
    }
    const t = s.ty ?? return error_expr(b, at);
    if (t.data != .struct_) return error_expr(b, at);
    var fields = List(*hir.Expr).init(b.al());
    for f, i in t.data.struct_.fields.items, [0..) {
        const given = if (f.name == "width") ps.wide else if (f.name == "precision") ps.digits else null;
        if (given) |x| { fields.push(x); continue; }
        const v: hir.ExprData = if (f.name == "width") .{ .int = ps.width as i512 }
            else if (f.name == "precision") .{ .int = if (ps.precision < 0) 0 else ps.precision as i512 }
            else if (f.name == "has_precision") .{ .bool_ = ps.precision >= 0 }
            else if (f.name == "fill") .{ .int = ps.fill as i512 }
            else if (f.name == "align") .{ .int = ps.align as i512 }
            else if (f.name == "base") .{ .int = if (ps.radix == 'x' or ps.radix == 'X') 16
                else if (ps.radix == 'b') 2
                else if (ps.radix == 'o') 8
                else 0 }
            else if (f.name == "upper") .{ .bool_ = ps.radix in .{ 'X', 'E' } }
            else if (f.name == "exponent") .{ .bool_ = ps.radix in .{ 'e', 'E' } }
            else if (f.name == "plus") .{ .bool_ = ps.plus }
            else if (f.name == "zero") .{ .bool_ = ps.zero }
            else if (f.name == "comma") .{ .bool_ = ps.comma }
            else .undef;
        const preset = if (v == .undef) default_of(b.x.c.w, t.data.struct_, i) else null;
        if (preset != null) {
            fields.push(preset);
        } else {
            fields.push(mk(b, f.ty, at, v));
        }
    }
    return mk(b, t, at, .{ .struct_init = fields.to_owned_slice() });
}

// 一串写入（#write）：写到哪、结果、只转一圈的循环（出错就跳出）
pub const WriteChain = struct {
    w: *hir.Expr,
    iface: ?*Type = null, // 写到接口值
    slot: u32 = 0,
    wfn: ?*hir.Function = null, // 写到有 write 方法的值（经指针）
    sig: *Type,
    eu: *Type, // write 返回的 !void
    w_span: ast.Span,
    at: ast.Span,
    pre: *hir.Block,
    body: *hir.Block,
    result: *hir.Local,
    loop: *hir.While,
    writer: ?*hir.Expr = null, // 洞要的 io.Writer 接口值（只造一次）
};

// 写到哪：接口值、指向有 write 方法的值的指针（值是位置时取地址）；写不了时报在 w_span 上
pub fn open_chain(b: *Body, w0: *hir.Expr, w_span: ast.Span, at: ast.Span) ?WriteChain {
    var w = w0;
    var iface: ?*Type = null;
    var wt: ?*Type = null;
    if (w.ty.data == .interface_) {
        iface = w.ty;
    } else if (w.ty.data == .pointer and !w.ty.data.pointer.many) {
        const e = w.ty.data.pointer.elem;
        if (e.data == .interface_) {
            iface = e;
            w = mk_at(b, e, w.span, .{ .deref = w });
        } else if (e.named() != null) {
            wt = e;
        }
    } else if (w.ty.named() != null and is_place(w)) {
        wt = w.ty;
        w = addr_of(b, w, w_span);
    }
    var sig: ?*Type = null;
    var slot: u32 = 0;
    var wfn: ?*hir.Function = null;
    if (iface) |it_t| {
        const it = it_t.data.interface_;
        if (it.method_index("write")) |i| {
            slot = i as u32;
            sig = iface_slot_sig(b.x.c.w, it, i);
        }
    } else if (wt) |t| {
        if (method_of(b.x.c.w, t, "write")) |m| {
            wfn = m;
            sig = m.ty;
        }
    }
    const ok = sig != null
        and sig.data.function.ret.data == .error_union
        and sig.data.function.ret.data.error_union.payload.data == .void_;
    if (!ok) {
        rep(
            b, "S002", w_span,
            $"#write writes into an interface value or a pointer (to something with 'fn write(self, bytes: []const u8) !void'), found {tname(b, w0.ty)}"
        );
        return null;
    }
    const eu = sig.!.data.function.ret;
    const pre = new_block(b, at);
    if (!is_place(w)) {
        const tmp = hidden_local(b, "__w", w.ty, at);
        pre.stmts.push(b.al(), var_stmt(b, at, tmp, w));
        w = local_ref(b, tmp, at);
    }
    const result = hidden_local(b, "__write", eu, at);
    result.is_mut = true;
    pre.stmts.push(b.al(), var_stmt(b, at, result, mk(b, eu, at, .{ .err_wrap_ok = null })));
    const loop = new_while(b);
    loop.once = true;
    return .{
        .w,
        .iface,
        .slot,
        .wfn,
        .sig = sig.!,
        .eu,
        .w_span,
        .at,
        .pre,
        .body = new_block(b, at),
        .result,
        .loop
    };
}

// 一步：结果写进隐藏变量，是错误就跳出
pub fn chain_step(b: *Body, c: *WriteChain, call_e: *hir.Expr) void {
    if (is_err(call_e.ty)) return;
    const s = c.at;
    c.body.stmts.push(
        b.al(),
        st(b, s, .{ .assign = .{ .lhs = local_ref(b, c.result, s), .rhs = coerce(b, call_e, c.eu) } })
    );
    const is_e = mk(b, b.tt().bool_t, s, .{ .err_is_err = local_ref(b, c.result, s) });
    c.body.stmts.push(
        b.al(),
        st(b, s, .{ .if_ = .{
            .cond = is_e,
            .then = st(b, s, .{ .break_ = .{ .target = c.loop } }),
            .otherwise = null
        } })
    );
}

// 写一段字节：w.write(bytes)
pub fn chain_bytes(b: *Body, c: *WriteChain, bytes: *hir.Expr) void {
    const ret = c.sig.data.function.ret;
    if (c.iface) |_| {
        var args = List(*hir.Expr).init(b.al());
        args.push(bytes);
        const ic = mem.create(b.al(), hir.IfaceCall);
        ic.* = .{ .iface = c.w, .slot = c.slot, .sig = c.sig, .args = args.to_owned_slice() };
        chain_step(b, c, mk(b, ret, c.at, .{ .iface_call = ic }));
        return;
    }
    var args = List(*hir.Expr).init(b.al());
    args.push(coerce(b, c.w, c.sig.data.function.params[0]));
    args.push(bytes);
    chain_step(b, c, mk(b, ret, c.at, .{ .call = .{ .callee = c.wfn.!, .args = args.to_owned_slice() } }));
}

// 洞的写入要 io.Writer 的接口值：w 本来是就用它，不是时从指针造一个（只造一次）
pub fn chain_writer(b: *Body, c: *WriteChain) *hir.Expr {
    if (c.writer) |x| return x;
    const ws = std_decl(b.x.c.w, "std.core.io", "Writer");
    const wi = if (ws != null and ws.kind == .type) ws.ty else null;
    if (wi == null or wi.data != .interface_) {
        rep(b, "S004", c.at, $"formatting holes needs std.core.io.Writer (import std.io)");
        c.writer = error_expr(b, c.at);
        return c.writer;
    }
    if (c.iface) |it| {
        if (it == wi) {
            c.writer = c.w;
            return c.w;
        }
        rep(b, "S002", c.w_span, $"the holes are written through io.Writer, and this is {tname(b, it)}");
        c.writer = error_expr(b, c.at);
        return c.writer;
    }
    const v = make_iface(b, c.w, wi, c.at, n_text(b, c.w_span));
    const tmp = hidden_local(b, "__writer", v.ty, c.at);
    c.pre.stmts.push(b.al(), var_stmt(b, c.at, tmp, v));
    c.writer = local_ref(b, tmp, c.at);
    return c.writer;
}

// 一个洞：值先存进隐藏变量（按写的先后算），按类型调 std.core.fmt 的 write_*（枚举、错误写名字），写了 format 的调它
// 写入串里的一步是 std 的泛型函数：按实参的类型造实例
fn generic_step(b: *Body, hb: *Body, c: *WriteChain, fs: *Symbol, xs: []const *hir.Expr, at: ast.Span) void {
    const f = fs.decl.!.data.fn_decl;
    const np = f.params.len;
    const fixed = mem.alloc(b.al(), ?hir.Value, np);
    const checked = mem.alloc(b.al(), ?*hir.Expr, np);
    const lams = mem.alloc(b.al(), ?*ast.Node, np);
    for k in [0..np) {
        fixed[k] = null;
        checked[k] = if (k < xs.len) xs[k] else null;
        lams[k] = null;
    }
    const inst = fn_instance(hb, &b.x.c.w.mods[fs.owner], f, null, fixed, checked, lams, at) ?? return;
    const isig = inst.ty ?? return;
    var args = List(*hir.Expr).init(b.al());
    for x, k in xs, [0..) {
        if (k < isig.data.function.params.len) args.push(coerce(b, x, isig.data.function.params[k]));
    }
    chain_step(
        b, c, mk(hb, isig.data.function.ret, at, .{ .call = .{ .callee = inst, .args = args.to_owned_slice() } })
    );
}

// 类型自己认的格式：fn format_as(self, w: io.Writer, comptime pattern: []const u8) !void；没有是 null
pub fn own_format(b: *Body, t: *Type) ?*ast.FnDecl {
    const nd = t.named() ?? return null;
    named_ready(b.x.c.w, t);
    const f = nd.generic_fns.get("format_as") ?? return null;
    return if (f.params.len == 3 and f.params[2].is_comptime) f else null;
}

// {d:yyyy-MM-dd}：类型自己认的写法，v.format_as(w, "yyyy-MM-dd")；写法是编译期的参数，写错了在这里就报
fn pattern_hole(b: *Body, hb: *Body, c: *WriteChain, v0: *hir.Expr, part: *const ast.IStringPart) void {
    const w = b.x.c.w;
    const at = part.span;
    var v = v0;
    if (v.ty.data == .pointer and !v.ty.data.pointer.many) v = mk(hb, v.ty.data.pointer.elem, at, .{ .deref = v });
    const t = v.ty;
    const f = own_format(hb, t) ?? return bad_spec(hb, part);
    if (date_pattern(hb, part.spec)) |own| { // {now:%Y-%m-%d}
        rep(hb, "S002", at, $"'{part.spec}' is strftime's: here it's ':{own}'");
        const whole = hb.at(at);
        if (hb.x.c.span_text(whole).ends_with(part.spec))
            hb.x.c.fix(
                fmt.alloc_print(hb.al(), $"write ':{own}'"),
                .{ .unit = whole.unit, .begin = whole.end - part.spec.len as u32, .end = whole.end }, own
            );
        return;
    }
    const h = hidden_local(hb, "__hole", t, at);
    c.body.stmts.push(b.al(), var_stmt(hb, at, h, v));
    const text = mk(hb, b.tt().slice(b.tt().u8_t(), true), at, .{ .str = part.spec });
    var fixed = [_]?hir.Value{ null, null, comptime_arg(hb, text, at) };
    var checked = [_]?*hir.Expr{ local_ref(hb, h, at), chain_writer(b, c), null };
    var lams = [_]?*ast.Node{ null, null, null };
    const inst = fn_instance(hb, &w.mods[t.named().!.unit], f, t, &fixed, &checked, &lams, at) ?? return;
    const sig = inst.ty ?? return;
    const ps = sig.data.function.params;
    if (ps.len != 2) return;
    const self = if (ps[0].data == .pointer) addr_of(hb, checked[0].!, at) else checked[0].!;
    const args = mem.dupe(b.al(), *hir.Expr, &.{ coerce(hb, self, ps[0]), coerce(b, checked[1].!, ps[1]) });
    chain_step(b, c, mk(hb, sig.data.function.ret, at, .{ .call = .{ .callee = inst, .args } }));
}

// {v:?}：std.core.fmt.debug.write_debug(w, &v)
fn debug_hole(b: *Body, hb: *Body, c: *WriteChain, v0: *hir.Expr, at: ast.Span) void {
    const fs = std_decl(b.x.c.w, "std.core.fmt.debug", "write_debug") ?? {
        rep(hb, "S004", at, $"formatting needs std.core.fmt.debug (import std.core.fmt)");
        return;
    };
    var v = v0;
    if (!is_place(v)) {
        const h = hidden_local(hb, "__hole", v.ty, at);
        c.body.stmts.push(b.al(), var_stmt(hb, at, h, v));
        v = local_ref(hb, h, at);
    }
    generic_step(b, hb, c, fs, &.{ chain_writer(b, c), addr_of(hb, v, at) }, at);
}

// hb 是洞所在的那一段（插值字符串写在调用处：报错、洞的节点的位置都按它的模块），b 是贴进来的体
// 类型 t 的洞能不能用这个格式；不能的报了、给 false
fn spec_fits(b: *Body, t: *Type, ps: FmtSpec, at: ast.Span) bool {
    const hex = ps.radix == 'x' or ps.radix == 'X';
    if (ps.comma) {
        const number = t.is_int()
            or t.data == .untyped_int
            or t.is_float()
            or t.data == .untyped_float
            or t.is_decimal()
            or t.is_fixed();
        const why = if (ps.radix != 0) "it doesn't go with 'x', 'b', 'o', 'e' or 'c'"
            else if (!number) fmt.alloc_print(b.al(), $"this is {tname(b, t)}")
            else "";
        if (why.len != 0) {
            rep(b, "S002", at, $"',' puts the digits of a decimal number in threes (1,234,567), {why}");
            return false;
        }
    }
    if (ps.radix == 'c') {
        if (t.data == .untyped_int or (t.is_int() and !t.data.int.is_signed and t.data.int.bits <= 32)) return true;
        rep(b, "S002", at, $"'c' writes a byte (u8) or a code point (u21, u32) as a character, this is {tname(b, t)}");
        return false;
    }
    if (ps.radix in .{ 'e', 'E' }) { // 1.235e-5
        if (t.is_float() or t.data == .untyped_float) return true;
        const more = if (t.is_int() or t.data == .untyped_int or t.is_decimal()) ": make it a float, 'x as f64'"
            else "";
        rep(b, "S002", at, $"'e' writes a float as 1.235e-5, this is {tname(b, t)}{more}");
        return false;
    }
    if (ps.radix != 0 and !t.is_int() and t.data != .untyped_int and !(hex and types.is_string(t))) {
        const what = if (hex) "'x' formats integers and bytes ([]const u8, [N]u8)" else "'b', 'o' format integers";
        rep(b, "S002", at, $"{what}, this is {tname(b, t)}");
        return false;
    }
    if (ps.precision >= 0
            and !t.is_float()
            and !t.is_decimal()
            and !t.is_fixed()
            and t.data != .untyped_float
            and !types.is_string(t)) {
        const empty = if (t.data == .optional) ": it may be null, take the value out first ('x ?? 0')"
            else if (t.is_int()) ", a whole number: leave the '.N' out, or make it a float ('x as f64')" else "";
        rep(b, "S002", at, $"a precision ('.N') is for floats and strings, this is {tname(b, t)}{empty}");
        return false;
    }
    return true;
}

/// 洞里直接写着单个的字（{'x'}、{if (on) 'x' else ' '}）、又没说要哪种进制：它是数，打出来是 120。报错，改法是写成文字
pub fn char_in_hole(b: *Body, hole: *ast.Node, spec: []const u8) bool {
    if (spec.len != 0 and spec[^1] in .{ 'x', 'X', 'b', 'o', 'c', '?' }) return false;
    const new = char_text(b, hole) ?? return false;
    rep(
        b, "S002", hole.span,
        $"a character is a number here, so this prints the number: for text write it with double quotes, {new} (a character in a variable: '{{ch:c}}')"
    );
    b.x.c.fix("write it as text, with double quotes", b.at(hole.span), new);
    return true;
}

/// 编译期就知道的洞照格式写成字，接在 out 后面（同运行时的 std.core.fmt）。不是编译期知道的给 false；格式不合适的报了、也给 true
/// 枚举 t 里值是 v 的成员叫什么；不是枚举、没有的是 null
pub fn named_member(t: *const Type, v: i512) ?[]const u8 {
    if (t.data != .enum_) return null;
    for m in t.data.enum_.members.items { if (m.value as i512 == v) return m.name; }
    return null;
}

// r.ip（[16]u8）打不出来，可 r 自己写了 format：提一句整个就能打
fn whole_of(b: *Body, v: *hir.Expr) []const u8 {
    const f = switch (v.data) {
        .field => |f| f,
        .cast => |c| if (c.value.data is .field f) f else return "",
        else => return ""
    };
    const t = if (f.base.ty.data is .pointer p) p.elem else f.base.ty;
    if (t.named() == null or method_of(b.x.c.w, t, "format") == null) return "";
    const base = if (f.base.data is .deref d) d else f.base;
    return fmt.alloc_print(
        b.al(), $"all of '{b.x.c.span_text(base.span)}' prints itself, '{{{b.x.c.span_text(base.span)}}}'; "
    );
}

pub fn hole_text(b: *Body, e: *hir.Expr, ps: FmtSpec, at: ast.Span, out: *List(u8)) bool {
    if (ps.pattern != null) return false;
    if (e.data not in .{ .str, .int, .bool_, .type_value, .error_const } or ps.wide != null or ps.digits != null)
        return false;
    if (e.data not in .{ .type_value, .error_const } and !spec_fits(b, e.ty, ps, at)) return true;
    const spec = fmt.Spec{
        .width = ps.width, .precision = if (ps.precision < 0) 0 else ps.precision as u32,
        .has_precision = ps.precision >= 0, .fill = ps.fill, .align = ps.align,
        .base = if (ps.radix == 'x' or ps.radix == 'X') 16
            else if (ps.radix == 'b') 2
            else if (ps.radix == 'o') 8
            else 0,
        .upper = ps.radix in .{ 'X', 'E' },
        .exponent = ps.radix in .{ 'e', 'E' },
        .plus = ps.plus,
        .zero = ps.zero,
        .comma = ps.comma
    };
    var buf: RawList(u8) = .{};
    defer buf.deinit(b.al());
    var lw = io.ListWriter{ .list = &buf, .a = b.al() };
    const w = lw.writer();
    const member = if (e.data == .int) named_member(e.ty, e.data.int) else null; // 枚举写成员的名字，同运行时
    if (member != null and ps.radix == 0) {
        fmt.write_str(w, member, spec) catch {};
    } else switch (e.data) {
        .str => |x| fmt.write_str(w, x, spec) catch {},
        .bool_ => |x| fmt.write_bool(w, x, spec) catch {},
        .error_const => |x| fmt.write_str(w, fmt.alloc_print(b.al(), $"error.{x}"), spec) catch {},
        .type_value => |t| fmt.write_str(w, tname(b, t), spec) catch {},
        .int => |x| {
            if (ps.radix != 'c') fmt.write_int_wide(w, x, spec) catch {}
            else if (e.ty.data == .untyped_int or e.ty.data.int.bits > 8)
                fmt.write_char(w, if (x < 0 or x > 0x10FFFF) 0xFFFD else x as u32, spec) catch {}
            else fmt.write_byte(w, x as u8, spec) catch {};
        },
        else => {},
    }
    out.append_slice(buf.items);
    return true;
}

pub fn chain_hole(b: *Body, hb: *Body, c: *WriteChain, v0: *hir.Expr, ps: FmtSpec, at: ast.Span) void {
    var v = v0;
    if (is_err(v.ty)) return;
    if (ps.pattern) |part| return pattern_hole(b, hb, c, v, part);
    const tt = b.tt();
    if (!v.ty.is_untyped() and !is_place(v) and !types.comptime_only(v.ty)) {
        const h = hidden_local(hb, "__hole", v.ty, at);
        c.body.stmts.push(b.al(), var_stmt(hb, at, h, v));
        v = local_ref(hb, h, at);
    }
    var t = v.ty;
    const hex = ps.radix == 'x' or ps.radix == 'X';
    const bytes_t = tt.slice(tt.u8_t(), true);
    if (t.data == .array and t.data.array.elem == tt.u8_t() and hex) { // {digest:x}：字节数组按字节写十六进制
        if (!is_place(v)) {
            rep(
                hb, "S016", at,
                $"'x' writes the bytes of an array in place; store the {tname(b, t)} in a variable first"
            );
            return;
        }
        v = coerce(hb, addr_of(hb, v, at), bytes_t);
        t = v.ty;
    } else if (t.data == .pointer
            and !t.data.pointer.many
            and t.data.pointer.elem.data == .array
            and t.data.pointer.elem.data.array.elem == tt.u8_t()) {
        v = coerce(hb, v, bytes_t);
        t = v.ty;
    }
    // {e.l}，e.l 是 *Expr、Expr 写了 format：和 e.l.format(w) 一样穿过指针（2026-12-26；树形的东西的 format 里都是这么写）
    if (t.data == .pointer and !t.data.pointer.many and t.data.pointer.elem.named() != null) {
        const of = t.data.pointer.elem;
        named_ready(b.x.c.w, of);
        if (method_of(b.x.c.w, of, "format") != null) {
            v = mk(hb, of, at, .{ .deref = v });
            t = of;
        }
    }
    // 写了 format 的类型自己解释格式（math.IntBig 的 {n:x}、{r:.10}）：这里不查进制和精度
    var custom = false;
    if (t.named() != null) {
        named_ready(b.x.c.w, t);
        custom = method_of(b.x.c.w, t, "format") != null;
    }
    const each = if (custom) null else numbers_in(t, &ps); // {v}、{v:.2}：向量、一串数，格式管里面每一个
    if (!custom and !spec_fits(hb, each ?? t, ps, at)) return;
    if (t.data == .untyped_int and ps.radix == 'c') v = coerce(b, v, tt.int_t(32, false, false));
    if (v.ty.data == .untyped_int)
        v = coerce(
            b, v,
            if (fits(v.data.int, tt.int_t(64, true, false))) tt.int_t(64, true, false) else tt.int_t(64, false, false)
        );
    if (t.data == .untyped_float) v = coerce(b, v, tt.f64_t());
    if (t.data == .meta) { // {f.type}、{#TypeOf(x)}：写类型名（编译期就知道，是一个字符串常量）
        const k = ct_known(v);
        if (k.data != .type_value) {
            rep(hb, "S019", at, $"a type in a string must be known at compile time");
            return;
        }
        v = mk(hb, bytes_t, at, .{ .str = tname(b, k.data.type_value) });
    }
    if (ps.debug and t.data != .meta) return debug_hole(b, hb, c, v, at);
    if (v.ty.data == .error_set) v = mk_at(b, tt.slice(tt.u8_t(), true), v.span, .{ .error_name = v });
    if (v.ty.data == .enum_ and !v.ty.data.enum_.flags)
        v = mk_at(b, tt.slice(tt.u8_t(), true), v.span, .{ .enum_name = v });
    t = v.ty;
    var name: []const u8 = "";
    var module: []const u8 = "std.core.fmt";
    var arg_t = t;
    if (t.is_int() and ps.radix == 'c') {
        name = if (t.data.int.bits <= 8) "write_byte" else "write_char";
        arg_t = tt.int_t(if (t.data.int.bits <= 8) 8 else 32, false, false);
    } else if (t.is_int() and t.data.int.bits <= 64) {
        name = if (t.data.int.is_signed) "write_int" else "write_uint";
        arg_t = tt.int_t(64, t.data.int.is_signed, false);
    } else if (t.is_int() and t.data.int.bits <= 128) {
        name = if (t.data.int.is_signed) "write_int128" else "write_uint128";
        arg_t = tt.int_t(128, t.data.int.is_signed, false);
    } else if (t.is_int()) {
        name = if (t.data.int.is_signed) "write_int_wide" else "write_uint_wide"; // 泛型：按值自己的类型展开
    } else if (t.is_float()) {
        name = switch (t.data.float) { // f16 / bf16 / f80 / f128：泛型的 write_float（按值的类型展开）
            .f32 => "write_f32",
            .f64 => "write_f64",
            else => "write_float",
        };
    } else if (t.is_decimal()) { // d64 …：std.core.decimal.write（泛型，按值的类型展开）
        name = "write";
        module = "std.core.math.decimal";
    } else if (t.data == .bool_) {
        name = "write_bool";
    } else if (types.is_string(t)) {
        name = "write_str";
        arg_t = tt.slice(tt.u8_t(), true);
    }
    if (each != null) {
        name = "write_numbers";
        module = "std.core.fmt.debug";
    }
    const spec = spec_value(hb, ps, at);
    if (is_err(spec.ty)) return;
    if (t.is_fixed()) { // #Fixed：std.core.math.fixed.write(F, w, raw, spec)
        const fa = fixed_write_args(hb, v);
        chain_step(
            b,
            c,
            call_std(hb, "std.core.math.fixed", "write", &.{fa.frac}, &.{ chain_writer(b, c), fa.raw, spec }, hb.at(at))
        );
        return;
    }
    if (name.len != 0) {
        const fs = std_decl(b.x.c.w, module, name);
        if (fs != null and fs.kind == .fn_ and fs.generic) { // write_int_wide(w, v: $T, spec)：在 std 的模块里按 v 的类型造实例
            return generic_step(b, hb, c, fs, &.{ chain_writer(b, c), v, spec }, at);
        }
        const func = if (fs != null and fs.kind == .fn_) fs.func else null;
        if (func == null or func.ty == null) {
            rep(hb, "S004", at, $"formatting needs std.core.fmt.{name} (import std.core.fmt)");
            return;
        }
        const arg = if (t.is_int() and t != arg_t) mk(hb, arg_t, at, .{ .cast = .{ .kind = .int_resize, .value = v } })
            else coerce(b, v, arg_t);
        var args = List(*hir.Expr).init(b.al());
        args.push(chain_writer(b, c));
        args.push(arg);
        args.push(spec);
        chain_step(
            b,
            c,
            mk(hb, func.ty.data.function.ret, at, .{ .call = .{ .callee = func, .args = args.to_owned_slice() } })
        );
        return;
    }
    // 写了 format 的类型：p.format(w, spec)
    if (t.named() != null) named_ready(b.x.c.w, t); // 它的 @derive(.format) 先生成
    const fmt_fn = if (t.named() != null) method_of(b.x.c.w, t, "format") else null;
    const f = fmt_fn;
    if (f == null and t.data == .array and types.is_string(b.tt().slice(t.data.array.elem, true))) { // [4]u8
        rep(
            hb, "S002", at,
            $"can't format {tname(b, t)} in a string: {whole_of(b, v)}as text it's a slice of it, 'x[0..]'; ':?' shows the numbers"
        );
        b.x.c.guess("write '[0..]'", b.at(.{ .begin = at.end, .end = at.end }), "[0..]");
        return;
    }
    // 写了 format，可是写到哪是类型参数（w: $W，从别的语言的 anytype 来的）：插值里要一个定了的签名
    if (f == null)
        if (t.named()) |nd| if (nd.generic_fns.get("format")) |gf| if (gf.params.len >= 2) if (gf.params[1].ty) |w| {
            if (w.data == .infer_type) {
                rep(
                    hb, "S002", at,
                    $"can't format {tname(b, t)} in a string: its 'format' takes any type of writer; it's '{gf.params[1].name}: io.Writer' (import std.io)"
                );
                hb.x.c.fix(
                    "take an 'io.Writer'",
                    .{ .unit = nd.unit, .begin = w.span.begin, .end = w.span.end },
                    "io.Writer"
                );
                return;
            }
        };
    if (f == null and t.data == .optional) {
        rep(
            hb, "S002", at,
            $"can't format {tname(b, t)} in a string: it may be null, so say what to show then ('{{x ?? …}}'), or write ':?' ('null' or the value)"
        );
        const src = hb.x.c.src().text;
        if ((at.end as usize) < src.len and at.end > at.begin and src[at.end] == '}')
            hb.x.c.guess("write ':?' ('null' or the value)", hb.at(.{ .begin = at.end, .end = at.end }), ":?");
        return;
    }
    if (f == null and t.data == .error_union) { // $"{grade(85)}"，grade 给的是 !T
        rep(
            hb, "S002", at,
            $"can't format {tname(b, t)} in a string: it may be an error, so put 'try' in front (hands the error on), or say what to show then ('{{x catch …}}')"
        );
        const ret = if (hb.func) |own| (if (own.ty) |x| x.data.function.ret else null) else null;
        const put = hb.at(.{ .begin = at.begin, .end = at.begin });
        if (ret != null and ret.data == .error_union) hb.x.c.fix("write 'try' in front", put, "try ")
        else {
            const src = hb.x.c.src().text;
            if ((at.end as usize) < src.len and at.end > at.begin and src[at.end] == '}')
                hb.x.c.guess("write ':?' (the value or the error)", hb.at(.{ .begin = at.end, .end = at.end }), ":?");
        }
        return;
    }
    if (f == null
            and t.data == .pointer
            and t.data.pointer.many
            and t.data.pointer.elem == b.tt().int_t(8, false, false)) { // C 的字符串
        rep(
            hb, "S002", at,
            $"can't format {tname(b, t)} in a string: it's C's text, which has no length; 'c.span(p)' finds the end (import std.core.c)"
        );
        return;
    }
    if (f == null and t.data == .pointer and !t.data.pointer.many) { // 指着数的：打它指着的
        rep(
            hb, "S002", at,
            $"can't format {tname(b, t)} in a string: it's a pointer, what it points at is '{{p.*}}' (or write ':?')"
        );
        hb.x.c.guess("write '.*'", hb.at(.{ .begin = at.end, .end = at.end }), ".*");
        return;
    }
    if (f == null) {
        // 一串：没处给它写 format
        const of = if (t.data is .slice s) s.elem else if (t.data is .array x) x.elem else null;
        if (of) |elem| rep(
            hb, "S002", at,
            $"can't format {tname(b, t)} in a string: ':?' shows it as a list, '[…]'{if (types.is_string(elem)) "; one text of them all is 'xs.join(a, \", \")'" else ""}"
        ) else if (if (t.named()) |nd| nd.generic_fns.get("format") != null else false) rep( // comptime spec: fmt.Spec
            hb, "S002", at,
            $"can't format {tname(b, t)} in a string: its 'format' has a parameter known when compiling, and the format is handed over as a plain value: 'pub fn format(self: {tname(b, t)}, w: io.Writer, spec: fmt.Spec) !void'"
        ) else rep(
            hb, "S002", at,
            $"can't format {tname(b, t)} in a string (give it 'pub fn format(self: {tname(b, t)}, w: io.Writer) !void', or write ':?' to see what is in it)"
        );
        // 猜的改法：洞里还没写格式（值后面紧跟着 }）时写上 :?
        const src = hb.x.c.src().text; // 洞写在 hb 那个文件里（b 可能是贴进来的函数的）
        if ((at.end as usize) < src.len and at.end > at.begin and src[at.end] == '}')
            hb.x.c.guess("write ':?' (show what is in it)", hb.at(.{ .begin = at.end, .end = at.end }), ":?");
        return;
    }
    const fsig = f.ty ?? return;
    const takes_spec = fsig.data.function.params.len == 3; // 不管宽度、精度的不用收 spec
    if (!takes_spec and fsig.data.function.params.len != 2) {
        rep(
            hb, "S002", at,
            $"'{f.display}' should be 'fn format(self, w: io.Writer) !void', with 'spec: fmt.Spec' after 'w' when it uses the width or the precision"
        );
        return;
    }
    const to = fsig.data.function.params[1];
    if (to.data == .pointer and to.data.pointer.elem == chain_writer(b, c).ty) { // w: *io.Writer：指针和方法表已经在里面了
        const written = if (f.decl.params.len > 1) f.decl.params[1].ty else null;
        const at_w = if (written) |x| x.span else f.decl.name_span;
        b.x.c.w.add(.error_, "S002", .{ .unit = f.unit, .begin = at_w.begin, .end = at_w.end },
            $"'format' takes the writer as it is, 'w: io.Writer': a Writer is already a pointer and a method table");
        return;
    }
    if (!takes_spec) { // 它不看格式：宽度、对齐由库补，别的它做不到（以前悄悄不理）
        if (ps.precision >= 0 or ps.digits != null or ps.radix != 0 or ps.plus or ps.zero or ps.comma) {
            rep(
                hb, "S002", at,
                $"{tname(b, t)} writes itself, and its 'format' doesn't take the spec: only a width, a fill and an alignment work, '{{x:<8}}'; for the rest its third parameter is 'spec: fmt.Spec'"
            );
            return;
        }
        if (ps.width != 0 or ps.wide != null) {
            const fs = std_decl(b.x.c.w, "std.core.fmt", "write_padded");
            if (fs != null) return generic_step(b, hb, c, fs, &.{ chain_writer(b, c), v, spec }, at);
        }
    }
    const self_arg = self_value(hb, v, fsig.data.function.params[0], t, at, "format") ?? return;
    var args = List(*hir.Expr).init(b.al());
    args.push(self_arg);
    args.push(coerce(b, chain_writer(b, c), fsig.data.function.params[1]));
    if (takes_spec) args.push(coerce(b, spec, fsig.data.function.params[2]));
    chain_step(b, c, mk(hb, fsig.data.function.ret, at, .{ .call = .{ .callee = f, .args = args.to_owned_slice() } }));
}

// #write(w, s)：s 是这个 fn 的 fmt.Interp 参数；展开成一串写入，洞在写它之前才在调用处算
pub fn write_interp(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const bc = site.bc;
    if (bc.args.len != 2) {
        rep(b, "S010", n.span, $"#write takes the writer and this function's fmt.Interp parameter: '#write(w, s)'");
        return error_expr(b, n.span);
    }
    const w = check(b, bc.args[0], null);
    if (is_err(w.ty)) return error_expr(b, n.span);
    var c = open_chain(b, w, bc.args[0].span, n.span) ?? return error_expr(b, n.span);
    const id = if (bc.args[1].data == .ident) bc.args[1].data.ident else "";
    const pf = b.paste;
    const ia = if (pf != null and id.len != 0) find_interp(pf, id) else null;
    if (ia == null) {
        // 不在贴入里（fn 自己的体按普通函数查）：只查 w，不展开
        const sv = check(b, bc.args[1], null);
        if (!is_interp(sv.ty) and !is_err(sv.ty))
            rep(b, "S002", bc.args[1].span, $"#write's second argument is this function's fmt.Interp parameter");
        return mk(b, c.eu, n.span, .undef);
    }
    const arg = ia;
    if (arg.value) |v| {
        chain_bytes(b, &c, v);
    } else if (arg.parts) |parts| {
        write_parts(b, arg.at ?? pf.!.caller, &c, parts); // 洞在写插值字符串的那一处算（每次展开算一次）
    } else {
        return mk(b, c.eu, n.span, .undef);
    }
    return close_chain(b, &c, n.span);
}

// 一段段写：文字照写，洞算出来再写
fn write_parts(b: *Body, home: *Body, c: *WriteChain, parts: []const ast.IStringPart) void {
    for *part in parts {
        const hole = part.expr ?? {
            if (part.text.len != 0)
                chain_bytes(b, c, mk(b, b.tt().slice(b.tt().u8_t(), true), part.span, .{ .str = part.text }));
            continue;
        };
        if (char_in_hole(home, hole, part.spec)) continue;
        if (text_inside(hole)) {
            if (part.spec.len == 0) write_text(b, home, c, hole)
            else rep(
                home, "S019", hole.span,
                $"the format ':{part.spec}' has nothing to apply to: a branch here is an interpolated string; put the format on the holes inside it"
            );
            continue;
        }
        const ps = if (part.spec.len != 0) (parse_spec(home, part) ?? continue) else FmtSpec{};
        write_value(b, home, c, hole, ps, part.span);
    }
}

fn write_value(b: *Body, home: *Body, c: *WriteChain, hole: *ast.Node, ps: FmtSpec, at: ast.Span) void {
    if (given_text(home, hole)) |ia| { // $"{m}!"、m ++ $"!"，m 是外面那个 fn 的 fmt.Interp 参数：它的几段就地摊开，洞还在最初的调用处算
        if (ia.parts) |parts| write_parts(b, ia.at ?? home.paste.!.caller, c, parts)
        else if (ia.value) |v| chain_hole(b, home, c, v, .{}, at);
        return;
    }
    const outer = home.in_hole;
    home.in_hole = true;
    const v = check(home, hole, null);
    home.in_hole = outer;
    if (is_interp(v.ty)) return; // fn 自己的体按普通函数查的那一遍：只查不展开
    if (v.ty == b.tt().int_t(21, false, false) and ps.radix == 0 and home.x.env == null) { // u21 就是一个字，同 {'x'}
        const text = home.x.c.span_text(home.at(hole.span));
        rep(
            home, "S002", hole.span,
            $"a character is a number here, so this prints the number: '{{{text}:c}}' prints the character, '{{{text}:X}}' its code point, '{{{text} as u32}}' the number"
        );
        if (ps.width == 0)
            home.x.c.fix("print the character", home.at(hole.span), fmt.alloc_print(home.al(), $"{text}:c"));
        return;
    }
    chain_hole(b, home, c, v, ps, at);
}

// 洞里就是外面那个 fn 的 fmt.Interp 参数
fn given_text(home: *Body, hole: *const ast.Node) ?*InterpArg {
    if (home.paste == null or hole.data != .ident) return null;
    return find_interp(home.paste, hole.data.ident);
}

// 洞里（和 fmt.Interp 的实参）直接写着插值字符串：$"…"，或者 if / switch 的哪一支、?? 的右边是它（2026-12-28 自己定的）。
// 走到哪支就写哪支，不用先拼成一段文字
pub fn text_inside(n: *const ast.Node) bool {
    switch (n.data) {
        .istring => return true,
        .if_expr => |i| return i.otherwise != null and (text_inside(i.then) or text_inside(i.otherwise)),
        .switch_expr => |s| {
            for p in s.prongs { if (p.body) |x| if (text_inside(x)) return true; }
            return false;
        },
        .binary => |x| return switch (x.op) {
            .question2 => text_inside(x.rhs),
            .plus_plus => text_inside(x.lhs) or text_inside(x.rhs), // $"…" ++ $"…"：一行写不下，拆开写
            else => false
        },
        else => return false,
    }
}

// 正在写的分支往哪写：条件、捕获、收窄照语句的 if / switch 查，两支换成 branch_mark 的调用，语句查到它时回到这里（text_branch）
pub const TextSink = struct { b: *Body, c: *WriteChain };
pub const branch_mark = "text branch"; // 源码里写不出来的内建名

fn write_text(b: *Body, home: *Body, c: *WriteChain, n: *ast.Node) void {
    const al = b.al();
    const mark = |x: *ast.Node| => {
        const call = mem.create(al, ast.Node);
        call.* = .{
            .span = x.span,
            .data = .{ .builtin_call = .{ .name = branch_mark, .args = mem.dupe(al, *ast.Node, &.{x}) } }
        };
        return call;
    };
    var whole = ast.Node{ .span = n.span, .data = n.data };
    switch (n.data) {
        .istring => |parts| return write_parts(b, home, c, parts),
        .if_expr => |i| {
            whole.data.if_expr.then = mark(i.then);
            // 只有一支的 $"…{if (x) $"…"}"（正打到一半，或者忘了 else）：照值查，那边说少了 else
            whole.data.if_expr.otherwise = mark(i.otherwise ?? return write_value(b, home, c, n, .{}, n.span));
        },
        .switch_expr => |s| {
            const prongs = mem.dupe(al, ast.Prong, s.prongs);
            for *p in prongs { if (p.body) |x| if (x.data != .block) p.body = mark(x); }
            whole.data.switch_expr.prongs = prongs;
        },
        .binary => |x| { // name ?? $"#{id}"：有就写它
            if (x.op == .plus_plus) { // 一段接一段
                for part in [_]*ast.Node{ x.lhs, x.rhs } {
                    if (char_in_hole(home, part, "")) continue;
                    if (text_inside(part)) write_text(b, home, c, part)
                    else write_value(b, home, c, part, .{}, part.span);
                }
                return;
            }
            var none = n.span;
            none.end = none.begin;
            const cap = mem.create(al, ast.Capture);
            cap.* = .{ .name = "__text", .span = none };
            const used = mem.create(al, ast.Node);
            used.* = .{ .span = none, .data = .{ .ident = "__text" } };
            whole.data = .{ .if_expr = .{
                .cond = x.lhs, .then = mark(used), .otherwise = mark(x.rhs), .capture = cap, .else_capture = null
            } };
        },
        else => return write_value(b, home, c, n, .{}, n.span),
    }
    const node = mem.create(al, ast.Node);
    node.* = whole;
    const outer = home.text_sink;
    home.text_sink = TextSink{ .b, .c };
    defer home.text_sink = outer;
    if (stmt(home, node)) |s| c.body.stmts.push(al, s);
}

// 查到一支了：它要写的都放进自己的块
pub fn text_branch(home: *Body, x: *ast.Node) *hir.Stmt {
    const to = home.text_sink.!;
    const outer = to.c.body;
    const blk = new_block(home, x.span);
    to.c.body = blk;
    write_text(to.b, home, to.c, x);
    to.c.body = outer;
    return st(home, x.span, .{ .block = blk });
}

// #parts(s) / #hole(s, i) 的 s：这个 fn 的 fmt.Interp 参数。不在贴入里（fn 自己的体按普通函数查的那一遍）是 null
fn interp_param(b: *Body, arg: *ast.Node, what: []const u8) ?*InterpArg {
    const id = if (arg.data == .ident) arg.data.ident else "";
    if (b.paste != null and id.len != 0) {
        if (find_interp(b.paste, id)) |ia| return ia;
    }
    const sv = check(b, arg, null);
    if (!is_interp(sv.ty) and !is_err(sv.ty))
        rep(b, "S002", arg.span, $"{what} takes this function's fmt.Interp parameter");
    return null;
}

// 插值字符串的第几段：空的字面段不算（同 #write 的展开）；算好的字符串是一段——常量是文字、运行时的是一个洞
const InterpPart = struct {
    text: []const u8 = "",
    hole: ?*ast.Node = null,
    spec: []const u8 = "",
    value: ?*hir.Expr = null, // 算好的字符串当洞
};

fn interp_parts(b: *Body, ia: *InterpArg) RawList(InterpPart) {
    var out: RawList(InterpPart) = .{};
    if (ia.parts) |parts| {
        for p in parts {
            if (p.expr != null or p.text.len != 0)
                out.push(b.al(), .{ .text = p.text, .hole = p.expr, .spec = p.spec });
        }
    } else if (ia.value) |v| {
        const cv = ct_value(b, v);
        if (cv.data == .str) {
            if (cv.data.str.len != 0) out.push(b.al(), .{ .text = cv.data.str });
        } else {
            out.push(b.al(), .{ .value = v });
        }
    }
    return out;
}

// #parts(s)：编译期的段（#Part 的数组，反射循环 走它）——富文本插值（syntax.md 第 15 节）：$"按 {Kbd("Ctrl K")} 搜索" 交给
// 收 fmt.Interp 的 fn，库按段排成行内元素（文字一段、组件一段），洞的值用 #hole(s, i) 取。不加语法（用户 2026-12-12 定）
pub fn parts_interp(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const bc = site.bc;
    const tt = b.tt();
    const pt = tt.part_t();
    if (bc.args.len != 1) {
        rep(b, "S010", n.span, $"#parts takes this function's fmt.Interp parameter: '#parts(s)'");
        return error_expr(b, n.span);
    }
    var items = List(*hir.Expr).init(b.al());
    if (interp_param(b, bc.args[0], "#parts")) |ia| {
        const home = ia.at ?? b.paste.!.caller;
        var parts = interp_parts(b, ia);
        for p in parts.items {
            const xs = mem.alloc(b.al(), *hir.Expr, 3);
            const text = if (p.hole) |h| home.x.c.span_text(home.at(h.span)) else if (p.value != null) "" else p.text;
            xs[0] = mk(b, tt.slice(tt.u8_t(), true), n.span, .{ .str = text });
            xs[1] = mk(b, tt.bool_t, n.span, .{ .bool_ = p.hole != null or p.value != null });
            xs[2] = mk(b, tt.slice(tt.u8_t(), true), n.span, .{ .str = p.spec });
            items.push(mk(b, pt, n.span, .{ .struct_init = xs }));
        }
        parts.deinit(b.al());
    }
    return mk(b, tt.array(pt, items.items.len), n.span, .{ .array_init = items.to_owned_slice() });
}

// #hole(s, i)：第 i 段（#parts(s) 的下标，编译期就知道）那个洞的值，在写插值字符串的那一处算——每写一次算一次（同 #write 每展开一次），
// 要用几次先存进 const。不在贴入里时是一个没有值的占位（类型是 anyval，只查不生成）
pub fn hole_interp(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const bc = site.bc;
    if (bc.args.len != 2) {
        rep(b, "S010", n.span, $"#hole takes this function's fmt.Interp parameter and a part's index: '#hole(s, i)'");
        return error_expr(b, n.span);
    }
    const ia = interp_param(b, bc.args[0], "#hole");
    if (ia == null) {
        _ = expr(b, bc.args[1], b.tt().usize_t());
        return mk(b, b.tt().anyval_t, n.span, .undef);
    }
    const iv = ct_value(b, expr(b, bc.args[1], b.tt().usize_t()));
    if (is_err(iv.ty)) return error_expr(b, n.span);
    const i0 = const_int(iv);
    if (i0 == null) {
        rep(b, "S019", bc.args[1].span, $"the part's index must be known at compile time (a reflection loop index)");
        return error_expr(b, n.span);
    }
    const i = i0 as usize;
    var parts = interp_parts(b, ia);
    defer parts.deinit(b.al());
    if (i >= parts.items.len) {
        rep(b, "S010", bc.args[1].span, $"the interpolated string has {parts.items.len} parts; there is no part {i}");
        return error_expr(b, n.span);
    }
    const p = parts.items[i];
    if (p.value) |v| return v;
    const hole = p.hole;
    if (hole == null) {
        rep(b, "S002", bc.args[1].span, $"part {i} is text, not a hole: read it from #parts(s)[{i}].text");
        return error_expr(b, n.span);
    }
    return check(ia.at ?? b.paste.!.caller, hole, null);
}

// 收尾：一串写入包成只转一圈的循环，值是 write 的结果
pub fn close_chain(b: *Body, c: *WriteChain, span: ast.Span) *hir.Expr {
    c.loop.body = st(b, span, .{ .block = c.body });
    c.pre.stmts.push(b.al(), st(b, span, .{ .while_ = c.loop }));
    return stmt_expr(b, c.eu, span, c.pre, local_ref(b, c.result, span));
}

// 写一段字面的文字
pub fn chain_text(b: *Body, c: *WriteChain, text: []const u8, span: ast.Span) void {
    chain_bytes(b, c, mk(b, b.tt().slice(b.tt().u8_t(), true), span, .{ .str = text }));
}

// a.free(xs) → a, xs：换成模块里那个函数时括号里写什么
fn first_given(b: *Body, base: *ast.Node, args: []const *ast.Node) []const u8 {
    var out = b.x.c.span_text(b.at(base.span));
    for a in args { out = fmt.alloc_print(b.al(), $"{out}, {b.x.c.span_text(b.at(a.span))}"); }
    return out;
}

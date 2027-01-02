//*
按属性生成的方法（syntax.md 第 5.2、12.2 节）：
@derive(.eq, .order, .hash, .deinit, .format)，字段上的 @delegate(接口 / .{ .名字, … })；手写了的用手写的。
生成的函数没有语法树（给一个只有名字和参数名的 FnDecl），体直接用 HIR 搭，不进查体的队列。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import .hir;
import .types;

const ParamSpec = struct { name: []const u8, ty: *Type };

// ---------------------------------------------------------------- @delegate

// 一个要转发的方法：转发到第几个字段的哪个方法、是哪个 @delegate 要的
const Forward = struct { name: []const u8, field: usize, target: *hir.Function, attr: *const ast.Attr };
const Target = struct { name: []const u8, func: *hir.Function };

// 字段上写 @delegate(接口) / @delegate(.{ .名字, … })：生成转发到这个字段的方法（普通的方法，内联）；
// 自己写了同名方法的不生成；两个字段转发同一个名字、自己又没写是 S003。类型解析完、方法都登记了以后调
pub fn delegates(x: Ctx, t: *Type) void {
    if (t.data != .struct_) return;
    const nd = t.named().!;
    const decl = nd.decl ?? return;
    if (decl.data != .container_type) return;
    const info = t.data.struct_;
    const w = x.c.w;
    var b = Body{ .x };
    var plans = List(Forward).init(b.al());
    var conflicted = List([]const u8).init(b.al());
    for fd in decl.data.container_type.fields {
        for *a in fd.attrs {
            if (a.name != "delegate") continue;
            const fi = info.field_index(fd.name) ?? continue;
            var ft = info.fields.items[fi].ty;
            if (ft.data == .pointer and !ft.data.pointer.many) ft = ft.data.pointer.elem;
            const fnd = ft.named();
            if (fnd == null) {
                if (!is_err(ft))
                    rep(
                        &b, "S025", a.span,
                        $"'@delegate' delegates to a field whose type is a struct, union or enum, found {tname(&b, info.fields.items[fi].ty)}"
                    );
                continue;
            }
            named_ready(w, ft);
            var names: RawList(Target) = .{};
            const it_t: ?*Type = if (a.args.len == 1 and a.args[0].data != .anon_init) as_type_name(x, a.args[0])
                else null;
            if (a.args.len == 1 and a.args[0].data == .anon_init) { // .{ .set_tint }：只转发点名的
                for item in a.args[0].data.anon_init {
                    const v = item.value;
                    if (item.name.len != 0 or v.data != .enum_lit) {
                        rep(&b, "S025", v.span, $"'@delegate(.{{ … }})' lists method names: '.{{ .name, … }}'");
                        continue;
                    }
                    const mname = v.data.enum_lit;
                    if (method_of(w, ft, mname)) |m| {
                        names.push(b.al(), .{ .name = mname, .func = m });
                    } else {
                        rep(&b, "S012", v.span, $"{fnd.display} has no method \'{mname}' to delegate");
                    }
                }
            } else if (it_t != null and it_t.data == .interface_) { // 接口：它的方法都转发（字段的类型覆盖了默认实现就转到它的，没覆盖就是默认的）
                const it = it_t.data.interface_;
                for im, k in it.methods.items, [0..) {
                    if (method_of(w, ft, im.name)) |m| {
                        names.push(b.al(), .{ .name = im.name, .func = m });
                    } else if (im.decl.body != null) {
                        names.push(b.al(), .{ .name = im.name, .func = iface_default(&b, it, k, ft) });
                    } else {
                        rep(&b, "S012", a.span, $"{fnd.display} has no method \'{im.name}' that '{it.display}' needs");
                    }
                }
            } else {
                rep(&b, "S025", a.span, $"'@delegate' takes an interface or '.{{ .name, … }}'");
                names.deinit(b.al());
                continue;
            }
            for nm in names.items {
                if (nd.methods.contains(nm.name) or conflicted.items.contains(nm.name)) continue; // 自己写了：不生成
                var other: ?Forward = null;
                for p in plans.items {
                    if (p.name == nm.name) other = p;
                }
                if (other) |o| {
                    const first = w.diags.items.len;
                    rep(
                        &b, "S003", a.span,
                        $"'{info.fields.items[o.field].name}' and '{info.fields.items[fi].name}' both delegate '{nm.name}'; remove one, or write '{nm.name}' in '{nd.display}' to choose"
                    );
                    w.note_since(first, b.at(o.attr.span), "the other '@delegate' is here");
                    conflicted.push(nm.name);
                    continue;
                }
                plans.push(.{ .name = nm.name, .field = fi, .target = nm.func, .attr = a });
            }
            names.deinit(b.al());
        }
    }
    for p in plans.items {
        if (!conflicted.items.contains(p.name)) forward_fn(&b, t, p.field, p.name, p.target);
    }
    conflicted.deinit();
    plans.deinit();
}

// 转发方法：self 的形式跟着字段的方法（T / *T / *const T），参数、返回类型照抄；体就是 self.field.name(…)
fn forward_fn(b: *Body, t: *Type, fi: usize, name: []const u8, target: *hir.Function) void {
    const fld = t.data.struct_.fields.items[fi];
    const ft = fld.ty;
    const fp = ft.data == .pointer and !ft.data.pointer.many;
    const nt = if (fp) ft.data.pointer.elem else ft;
    const sig = (target.ty ?? return).data.function;
    const self0: ?*Type = if (sig.params.len != 0) sig.params[0] else null;
    const sp = self0 != null and self0.data == .pointer and !self0.data.pointer.many and self0.data.pointer.elem == nt;
    if (self0 == null or (self0 != nt and !sp)) {
        rep(b, "S012", fld.span, $"'{tname(b, nt)}.{name}' has no self parameter; only methods are delegated");
        return;
    }
    const tt = b.tt();
    var params = List(ParamSpec).init(b.al());
    params.push(.{ .name = "self", .ty = if (sp) tt.pointer(t, self0.data.pointer.is_const, false, false) else t });
    for k in [1..sig.params.len) {
        const pname = if (k < target.params.len) target.params[k].name else fmt.alloc_print(b.al(), $"arg{k}");
        params.push(.{ .name = pname, .ty = sig.params[k] });
    }
    const f = synth_fn(b, t, name, params.items, sig.ret);
    f.inline_always = true;
    const s = fld.span;
    const self = local_ref(b, f.params[0], s);
    const base = if (sp) mk(b, t, s, .{ .deref = self }) else self;
    const field = mk(b, ft, s, .{ .field = .{ .base, .index = fi as u32 } });
    var arg0 = field; // 方法收值
    if (!sp) {
        if (fp) arg0 = mk(b, nt, s, .{ .deref = field });
    } else if (fp) {
        arg0 = coerce(b, field, self0); // 字段本来就是指针
    } else {
        arg0 = coerce(b, addr_of(b, field, s), self0); // 取字段的地址
    }
    var args = List(*hir.Expr).init(b.al());
    args.push(arg0);
    for l in f.params[1..] { args.push(local_ref(b, l, s)); }
    const call = mk(b, sig.ret, s, .{ .call = .{ .callee = target, .args = args.to_owned_slice() } });
    const blk = new_block(b, s);
    blk.stmts.push(
        b.al(),
        st(b, s, if (sig.ret.data == .void_) .{ .expr = call } else .{ .return_ = .{ .value = call } })
    );
    f.body = blk;
    t.named().!.methods.put(b.al(), name, .{ .decl = f.decl, .func = f });
    params.deinit();
}

// ---------------------------------------------------------------- @derive

// 类型解析完、方法都登记了以后：照 @derive(…) 的每一项生成
pub fn derive(x: Ctx, t: *Type, a: ast.Attr) void {
    const nd = t.named().!;
    var b = Body{ .x };
    const tagged = t.data == .union_ and t.data.union_.tag != null;
    const named = t.data == .enum_; // 枚举本来就有 ==、#hash，印出来是名字：只收 .order（2027-01-01 自己定的：要写明了才有先后）
    if (t.data != .struct_ and !tagged and !named) {
        rep(&b, "S025", nd.span, $"'@derive' applies to structs, tagged unions and enums");
        return;
    }
    const tt = b.tt();
    for arg in a.args {
        const what: []const u8 = if (arg.data == .enum_lit) arg.data.enum_lit else "";
        if (named and what in .{ "eq", "hash", "format", "deinit" }) {
            rep(
                &b, "S025", arg.span,
                $"an enum has '==', #hash and its name in text without '@derive': it takes only .order, for '<'"
            );
        } else if (tagged and what in .{ "format", "deinit" }) {
            rep(&b, "S025", arg.span, $"'@derive' on a tagged union takes .eq, .hash and .order");
        } else if (what == "eq") {
            if (nd.ops.contains("operator==")) continue; // 手写了的用手写的
            const f = synth_fn(
                &b,
                t,
                "operator==",
                &.{ .{ .name = "a", .ty = t }, .{ .name = "b", .ty = t } },
                tt.bool_t
            );
            var bad: ?usize = null;
            const one = param_ref(&b, f, 0);
            const other = param_ref(&b, f, 1);
            const r = if (tagged) variants_eq(&b, t, one, other, nd.span, &bad)
                else fields_eq(&b, t, one, other, nd.span, &bad);
            if (bad) |i| {
                if (nd.env != null) {
                    withdraw(&b, f);
                    continue;
                }
                field_bad(&b, t, "eq", i);
            }
            set_body(&b, f, null, r);
            add_op(&b, t, "operator==", f);
        } else if (what == "order") {
            if (nd.ops.contains("operator<")) continue;
            const f = synth_fn(
                &b,
                t,
                "operator<",
                &.{ .{ .name = "a", .ty = t }, .{ .name = "b", .ty = t } },
                tt.bool_t
            );
            var bad: ?usize = null;
            const p = param_ref(&b, f, 0);
            const q = param_ref(&b, f, 1);
            const r = if (named) value_lt(&b, p, q, nd.span)
                else if (tagged) variants_lt(&b, t, p, q, nd.span, &bad)
                else fields_lt(&b, t, p, q, nd.span, &bad);
            if (bad) |i| {
                if (nd.env != null) {
                    withdraw(&b, f);
                    continue;
                }
                field_bad(&b, t, "order", i);
            }
            set_body(&b, f, null, r);
            add_op(&b, t, "operator<", f);
        } else if (what == "hash") {
            if (nd.methods.contains("hash")) continue;
            const f = synth_fn(&b, t, "hash", &.{.{ .name = "self", .ty = t }}, tt.int_t(64, false, false));
            const pre = new_block(&b, nd.span);
            var bad: ?usize = null;
            const self = param_ref(&b, f, 0);
            const h = if (tagged) variants_hash(&b, t, self, nd.span, &bad)
                else fields_hash(&b, t, self, nd.span, pre, &bad);
            if (bad) |i| {
                if (nd.env != null) {
                    withdraw(&b, f);
                    continue;
                }
                field_bad(&b, t, "hash", i);
            }
            set_body(&b, f, pre, h);
            nd.methods.put(b.al(), "hash", .{ .decl = f.decl, .func = f });
        } else if (what == "deinit") {
            derive_deinit(&b, t);
        } else if (what == "format") {
            derive_format(&b, t);
        } else {
            rep(&b, "S025", arg.span, $"'@derive' takes .eq, .hash, .order, .format, .deinit");
        }
    }
}

// 泛型的实例里有一格装的类型没有这一样：这个实例就没有，别的照有（同 Rust 的 #[derive]；2027-01-01 自己定的——原来
// 整个类型编不过：EnumArray(Side, List(u32)) 只因为 List 比不了就造不出来）。用到的地方才报，那里说是哪一格
fn withdraw(b: *Body, f: *hir.Function) void {
    const fs = &b.x.c.w.functions;
    var i = fs.items.len;
    while (i > 0) : (i -= 1) {
        if (fs.items[i - 1] == f) {
            _ = fs.remove(i - 1);
            return;
        }
    }
}

/// 写了 @derive(.what) 却没有：是哪一格比不了、散列不了（泛型的实例），", its field 'items' ([3]List(u32)) has none"；别的是空的
pub fn withheld(b: *Body, t: *Type, what: []const u8) []const u8 {
    const nd = t.named() ?? return "";
    if (nd.env == null) return "";
    for a in nd.attrs {
        if (a.name != "derive") continue;
        for arg in a.args {
            if (arg.data is .enum_lit said and said == what) {
                const i = first_bad(b, t, what) ?? return "";
                const name = if (t.data is .union_ u) u.variants.items[i].name else t.data.struct_.fields.items[i].name;
                const ty = if (t.data is .union_ u) u.variants.items[i].payload else t.data.struct_.fields.items[i].ty;
                return fmt.alloc_print(
                    b.al(),
                    $"it is derived only when every part has it, and '{name}' is {tname(b, ty)}{lacking(b, ty, what)}"
                );
            }
        }
    }
    return "";
}

fn first_bad(b: *Body, t: *Type, what: []const u8) ?usize {
    const span = t.named().!.span;
    const x = mk(b, t, span, .undef);
    var bad: ?usize = null;
    if (what == "eq") {
        _ = if (t.data == .union_) variants_eq(b, t, x, x, span, &bad) else fields_eq(b, t, x, x, span, &bad);
    } else if (what == "order") {
        _ = if (t.data == .union_) variants_lt(b, t, x, x, span, &bad) else fields_lt(b, t, x, x, span, &bad);
    } else {
        _ = if (t.data == .union_) variants_hash(b, t, x, span, &bad)
            else fields_hash(b, t, x, span, new_block(b, span), &bad);
    }
    return bad;
}

fn field_bad(b: *Body, t: *Type, what: []const u8, i: usize) void {
    if (t.data is .union_ u) {
        const v = &u.variants.items[i];
        return rep(
            b, "S002", v.span,
            $"@derive(.{what}) can't handle variant '{v.name}' ({tname(b, v.payload)}){lacking(b, v.payload, what)}"
        );
    }
    const f = t.data.struct_.fields.items[i];
    rep(
        b, "S002", f.span, $"@derive(.{what}) can't handle field '{f.name}' ({tname(b, f.ty)}){lacking(b, f.ty, what)}"
    );
}

// 为什么处理不了：里面那个有名字的类型自己没有这一样
fn lacking(b: *Body, t0: *Type, what: []const u8) []const u8 {
    var t = t0;
    if ((t.data == .slice or t.data == .array and t.data.array.len > 16)
            and std_decl(b.x.c.w, "std.core.collections.slice", "eql") == null)
        return ": going through it takes the loop in std.core.collections; import that";
    while (true) {
        t = switch (t.data) { .optional => |x| x, .array => |x| x.elem, .slice => |x| x.elem, else => break };
    }
    const nd = t.named() ?? return "";
    if (nd.unit == b.x.c.unit or b.x.c.w.prog.units.items[nd.unit].package == b.x.c.src().package)
        return fmt.alloc_print(b.al(), $": put '@derive(.{what})' on {tname(b, t)} too");
    return fmt.alloc_print(b.al(), $": {tname(b, t)} doesn't have it");
}

// 联合 x 现在是不是第 i 支
fn on_variant(b: *Body, t: *Type, x: *hir.Expr, i: usize, span: ast.Span) *hir.Expr {
    const u = t.data.union_;
    const tag = u.tag.!;
    var value = i as i512;
    if (tag.data is .enum_ e) { for m in e.members.items { if (m.name == u.variants.items[i].name) value = m.value; } }
    return mk(b, b.tt().bool_t, span, .{ .compare = .{
        .op = .eq, .lhs = mk(b, tag, span, .{ .tag_of = x }), .rhs = mk(b, tag, span, .{ .int = value })
    } });
}

// @derive(.eq)、没名字的 A | B 的 ==：标签一样，而且是哪一支、哪一支的内容就一样（没有内容的只看标签）
pub fn variants_eq(b: *Body, t: *Type, x: *hir.Expr, y: *hir.Expr, span: ast.Span, bad: *?usize) ?*hir.Expr {
    const u = t.data.union_;
    const bool_t = b.tt().bool_t;
    const tag = u.tag.!;
    var all = mk(b, bool_t, span, .{ .compare = .{
        .op = .eq, .lhs = mk(b, tag, span, .{ .tag_of = x }), .rhs = mk(b, tag, span, .{ .tag_of = y })
    } });
    for v, i in u.variants.items, [0..) {
        if (v.payload.data == .void_) continue;
        const px = mk(b, v.payload, span, .{ .payload = .{ .base = x, .variant = i as u32, .checked = false } });
        const py = mk(b, v.payload, span, .{ .payload = .{ .base = y, .variant = i as u32, .checked = false } });
        const same = value_eq(b, px, py, span) ?? {
            if (bad.* == null) bad.* = i;
            continue;
        };
        const other = mk(b, bool_t, span, .{ .unary = .{ .op = .not, .operand = on_variant(b, t, x, i, span) } });
        all = mk(b, bool_t, span, .{ .logical = .{
            .is_and = true, .lhs = all,
            .rhs = mk(b, bool_t, span, .{ .logical = .{ .is_and = false, .lhs = other, .rhs = same } })
        } });
    }
    return if (bad.* != null) null else all;
}

// @derive(.order)：不是同一支的照声明的先后（标签的数），同一支的比里面的（2027-01-01 自己定的，同 Rust）
fn variants_lt(b: *Body, t: *Type, x: *hir.Expr, y: *hir.Expr, span: ast.Span, bad: *?usize) ?*hir.Expr {
    const u = t.data.union_;
    const bool_t = b.tt().bool_t;
    const tx = mk(b, u.tag.!, span, .{ .tag_of = x });
    const ty = mk(b, u.tag.!, span, .{ .tag_of = y });
    var inside = mk(b, bool_t, span, .{ .bool_ = false });
    for v, i in u.variants.items, [0..) {
        if (v.payload.data == .void_) continue;
        const px = mk(b, v.payload, span, .{ .payload = .{ .base = x, .variant = i as u32, .checked = false } });
        const py = mk(b, v.payload, span, .{ .payload = .{ .base = y, .variant = i as u32, .checked = false } });
        const less = value_lt(b, px, py, span) ?? {
            if (bad.* == null) bad.* = i;
            continue;
        };
        inside = mk(b, bool_t, span, .{ .if_expr = .{
            .cond = on_variant(b, t, x, i, span), .then = less, .otherwise = inside
        } });
    }
    if (bad.* != null) return null;
    return mk(b, bool_t, span, .{ .if_expr = .{
        .cond = mk(b, bool_t, span, .{ .compare = .{ .op = .eq, .lhs = tx, .rhs = ty } }), .then = inside,
        .otherwise = mk(b, bool_t, span, .{ .compare = .{ .op = .lt, .lhs = tx, .rhs = ty } })
    } });
}

// @derive(.hash)、没名字的 A | B 的 #hash：标签和这一支的内容混在一起
pub fn variants_hash(b: *Body, t: *Type, x: *hir.Expr, span: ast.Span, bad: *?usize) ?*hir.Expr {
    const u = t.data.union_;
    const u64_t = b.tt().int_t(64, false, false);
    var h = mk(b, u64_t, span, .{ .hash = .{ .kind = .u64_, .a = mk(b, u.tag.!, span, .{ .tag_of = x }) } });
    const tag = h;
    for v, i in u.variants.items, [0..) {
        if (v.payload.data == .void_) continue;
        const inner = new_block(b, span);
        const p = mk(b, v.payload, span, .{ .payload = .{ .base = x, .variant = i as u32, .checked = false } });
        const own = hash_of(b, p, span, inner) ?? {
            if (bad.* == null) bad.* = i;
            continue;
        };
        const mixed = mk(b, u64_t, span, .{ .hash = .{ .kind = .mix, .a = tag, .b = own } });
        h = mk(b, u64_t, span, .{ .if_expr = .{
            .cond = on_variant(b, t, x, i, span), .then = with_pre(b, inner, mixed, span), .otherwise = h
        } });
    }
    return if (bad.* != null) null else h;
}

fn add_op(b: *Body, t: *Type, name: []const u8, f: *hir.Function) void {
    const ops = &t.named().!.ops;
    if (ops.get_ptr(name)) |l| {
        l.push(b.al(), f);
        return;
    }
    var l: RawList(*hir.Function) = .{};
    l.push(b.al(), f);
    ops.put(b.al(), name, l);
}

// 编译器生成的方法：参数是局部变量（都算用过），签名定好、登记成要生成的
fn synth_fn(b: *Body, t: *Type, name: []const u8, params: []const ParamSpec, ret: *Type) *hir.Function {
    const nd = t.named().!;
    const a = b.al();
    const w = b.x.c.w;
    const decl = mem.create(a, ast.FnDecl);
    const ps = mem.alloc(a, ast.Param, params.len);
    for p, i in params, [0..) { ps[i] = .{ .name = p.name, .span = nd.span }; }
    decl.* = .{ .name, .name_span = nd.name_span, .params = ps, .is_pub = true };
    const locals = mem.alloc(a, *hir.Local, params.len);
    const tys = mem.alloc(a, *Type, params.len);
    for p, i in params, [0..) {
        const l = mem.create(a, hir.Local);
        l.* = .{
            .name = p.name,
            .ty = p.ty,
            .span = b.at(nd.span),
            .is_param = true,
            .used = true,
            .param_index = i as u32
        };
        locals[i] = l;
        tys[i] = p.ty;
    }
    const f = mem.create(a, hir.Function);
    f.* = .{
        .decl,
        .owner = t,
        .display = fmt.alloc_print(a, $"{nd.display}.{name}"),
        .symbol = fmt.alloc_print(a, $"{nd.name}.{name}"),
        .unit = nd.unit,
        .ty = w.types.function(tys, ret),
        .params = locals,
        .made = true
    };
    w.functions.push(w.a, f);
    return f;
}

fn param_ref(b: *Body, f: *hir.Function, i: usize) *hir.Expr {
    return local_ref(b, f.params[i], f.owner.!.named().!.span);
}

// 体是先跑 pre、再 return value（value 为空：报过错了，放一个出错的值，反正不会生成）
fn set_body(b: *Body, f: *hir.Function, pre: ?*hir.Block, value: ?*hir.Expr) void {
    const span = f.owner.!.named().!.span;
    const blk = pre ?? new_block(b, span);
    blk.stmts.push(b.al(), st(b, span, .{ .return_ = .{ .value = value ?? error_expr(b, span) } }));
    f.body = blk;
}

// @derive(.deinit)：按声明的倒序调那些按值放着、自己有 deinit 的字段（指针、切片不归它管）；
// 字段的 deinit 要别的参数（分配器）时，生成的 deinit 也收同样的参数传下去
fn derive_deinit(b: *Body, t: *Type) void {
    const nd = t.named().!;
    if (nd.methods.contains("deinit")) return;
    const tt = b.tt();
    const si = t.data.struct_;
    var owned = List(usize).init(b.al());
    var dfs = List(*hir.Function).init(b.al());
    var i = si.fields.items.len;
    while (i > 0) {
        i -= 1;
        const ft = si.fields.items[i].ty;
        if (ft.named() == null) continue;
        const df = method_of(b.x.c.w, ft, "deinit") ?? continue;
        const sig = df.ty ?? continue;
        if (sig.data.function.params.len == 0) continue;
        owned.push(i);
        dfs.push(df);
    }
    var params = List(ParamSpec).init(b.al());
    params.push(.{ .name = "self", .ty = tt.pointer(t, false, false, false) });
    if (dfs.items.len > 0) { // 参数名照第一个字段的 deinit
        const first = dfs.items[0];
        const fps = first.ty.!.data.function.params;
        for k in [1..fps.len) { params.push(.{ .name = first.params[k].name, .ty = fps[k] }); }
        for df, k in dfs.items, [0..) {
            const ps = df.ty.!.data.function.params;
            var same = ps.len == fps.len;
            if (same) {
                for m in [1..ps.len) { same = same and ps[m] == fps[m]; }
            }
            if (!same) {
                const fd = si.fields.items[owned.items[k]];
                rep(
                    b, "S002", fd.span,
                    $"@derive(.deinit): the 'deinit' of field '{fd.name}' takes other arguments than the one of '{si.fields.items[owned.items[0]].name}'"
                );
            }
        }
    }
    const f = synth_fn(b, t, "deinit", params.items, tt.void_t);
    const span = nd.span;
    const body = new_block(b, span);
    const self = mk(b, t, span, .{ .deref = param_ref(b, f, 0) });
    for fi, k in owned.items, [0..) {
        const df = dfs.items[k];
        const sig = df.ty.!.data.function;
        const field = mk(b, si.fields.items[fi].ty, span, .{ .field = .{ .base = self, .index = fi as u32 } });
        var args = List(*hir.Expr).init(b.al());
        args.push(if (sig.params[0].data == .pointer) addr_of(b, field, span) else field);
        var m: usize = 1;
        while (m < f.params.len and m < sig.params.len) : (m += 1) args.push(param_ref(b, f, m));
        body.stmts.push(
            b.al(),
            st(b, span, .{ .expr = mk(b, sig.ret, span, .{ .call = .{
                .callee = df,
                .args = args.to_owned_slice()
            } }) })
        );
    }
    f.body = body;
    nd.methods.put(b.al(), "deinit", .{ .decl = f.decl, .func = f });
    params.deinit();
    dfs.deinit();
    owned.deinit();
}

// @derive(.format)：生成 format(self, w: io.Writer, spec: fmt.Spec) !void，写成 Name{ .x = 1, .s = "a", .c = .red }
// （字符串加引号、枚举写 .成员、字段里的结构体用它自己的 format）
fn derive_format(b: *Body, t: *Type) void {
    const nd = t.named().!;
    if (nd.methods.contains("format")) return; // 手写了的用手写的
    const w = b.x.c.w;
    const ws = std_decl(w, "std.core.io", "Writer");
    const wi = if (ws != null and ws.kind == .type) ws.ty else null;
    if (wi == null or wi.data != .interface_) {
        rep(b, "S004", nd.span, $"@derive(.format) needs std.core.fmt: import std.io (or std.core.fmt)");
        return;
    }
    const tt = b.tt();
    const f = synth_fn(
        b,
        t,
        "format",
        &.{ .{ .name = "self", .ty = t }, .{ .name = "w", .ty = wi } }, // 不看格式，所以不收 spec：给了宽度由库补空
        tt.error_union(tt.void_t)
    );
    nd.methods.put(b.al(), "format", .{ .decl = f.decl, .func = f }); // 先登记：字段里有自己类型的指针时也找得到
    const span = nd.span;
    var c = open_chain(b, param_ref(b, f, 1), span, span) ?? return;
    const si = t.data.struct_;
    chain_text(b, &c, fmt.alloc_print(b.al(), $"{nd.display}{if (si.fields.items.len == 0) "{}" else "{ "}"), span);
    for fd, i in si.fields.items, [0..) {
        chain_text(b, &c, fmt.alloc_print(b.al(), $"{if (i != 0) ", ." else "."}{fd.name} = "), span);
        const v = mk(b, fd.ty, span, .{ .field = .{ .base = param_ref(b, f, 0), .index = i as u32 } });
        const quoted = types.is_string(fd.ty);
        const member = fd.ty.data == .enum_ and !fd.ty.data.enum_.flags;
        if (quoted) chain_text(b, &c, "\"", span);
        if (member) chain_text(b, &c, ".", span);
        const m = w.mark();
        chain_hole(b, b, &c, v, .{}, span);
        if (w.diags.items.len > m.diags) { // 字段写不了：报在字段上
            w.rewind(m);
            rep(
                b, "S002", fd.span,
                $"@derive(.format) can't handle field '{fd.name}' ({tname(b, fd.ty)}): give it a 'format' method"
            );
        }
        if (quoted) chain_text(b, &c, "\"", span);
    }
    if (si.fields.items.len != 0) chain_text(b, &c, " }", span);
    set_body(b, f, null, close_chain(b, &c, span));
}

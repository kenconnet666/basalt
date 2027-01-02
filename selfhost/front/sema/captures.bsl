//*
捕获和拆开：|x|、|*x|、|.{ .a, b }| 绑成局部变量，解构的声明和赋值，if / while 判过以后里面知道不空的那几个。
*//

import std.core.fmt;
import std.core.collections.{RawList};
import basalt.syntax.ast;
import .hir;
import .types;
import .spelling;
import .code_index;
import .regions;

// if (opt) |v| / while (opt) |v| 的条件：可选算一次存进隐藏变量（|*v| 时要原来的位置）；返回“有值”，payload 是捕获拿到的东西
// x is T name：x 是 ?T 时同 |name| 捕获（T 要是它的载荷类型）；是联合时先把 x 存下、比标签，name 是那一支的载荷
pub fn is_binding(b: *Body, cond: *ast.Node, c: *ast.Capture, pre: *hir.Block, payload: *?*hir.Expr) ?*hir.Expr {
    const bin = cond.data.binary;
    const value = before_narrowing(check_optional(b, bin.lhs));
    if (value.ty.data == .optional and bin.rhs.data == .enum_lit and tagged_union(value.ty.data.optional)) {
        // ?U：v is .名字 x，没有值的不是
        const ty = value.ty.data.optional;
        var at: u32 = 0;
        const which = tagged_variant(b, ty, bin.rhs, &at) ?? return null;
        const u = ty.data.union_;
        if (u.variants.items[at].payload.data == .void_) {
            rep(b, "S002", c.span, $"'.{bin.rhs.data.enum_lit}' carries no value to bind");
            return null;
        }
        const whole = capture_from(b, value, c, pre, bin.lhs.span);
        const inner = mk(b, ty, bin.lhs.span, .{ .opt_value = .{ .opt = whole, .checked = false } });
        payload.* = held(b, u, at, inner, c);
        const tag = mk(b, u.tag.!, bin.lhs.span, .{ .tag_of = inner });
        return mk(b, b.tt().bool_t, cond.span, .{ .logical = .{
            .is_and = true,
            .lhs = has_value(b, whole, cond.span),
            .rhs = mk(b, b.tt().bool_t, cond.span, .{ .compare = .{ .op = .eq, .lhs = tag, .rhs = which } })
        } });
    }
    if (value.ty.data == .optional) {
        const want = resolve_type(b.ctx(), bin.rhs);
        if (want != value.ty.data.optional and !is_err(want))
            rep(
                b, "S002", bin.rhs.span,
                $"this is {tname(b, value.ty)}: 'is' can only ask for {tname(b, value.ty.data.optional)}"
            );
        return capture_subject(b, value, bin.lhs, c, pre, payload);
    }
    if (value.ty.data == .union_
            and !value.ty.data.union_.choice
            and value.ty.data.union_.tag != null
            and bin.rhs.data == .enum_lit) {
        // union(enum)：v is .名字 x，x 是那个变体带的值
        var at: u32 = 0;
        const which = tagged_variant(b, value.ty, bin.rhs, &at) ?? return null;
        const u = value.ty.data.union_;
        if (u.variants.items[at].payload.data == .void_) {
            rep(b, "S002", c.span, $"'.{bin.rhs.data.enum_lit}' carries no value to bind");
            return null;
        }
        const whole = capture_from(b, value, c, pre, bin.lhs.span);
        payload.* = held(b, u, at, whole, c);
        const tag = mk(b, u.tag.!, bin.lhs.span, .{ .tag_of = whole });
        return mk(b, b.tt().bool_t, cond.span, .{ .compare = .{ .op = .eq, .lhs = tag, .rhs = which } });
    }
    if (value.ty.data != .union_ or !value.ty.data.union_.choice) {
        if (!is_err(value.ty) and !behind_pointer(b, bin.lhs, value.ty))
            rep(b, "S002", cond.span, $"'is' needs a union or an optional, found {tname(b, value.ty)}");
        return null;
    }
    const u = value.ty.data.union_;
    const i = choice_index(b, u, bin.rhs) ?? return null;
    const whole = capture_from(b, value, c, pre, bin.lhs.span);
    payload.* = held(b, u, i as u32, whole, c);
    const tag_t = u.tag.!;
    const tag = mk(b, tag_t, bin.lhs.span, .{ .tag_of = whole });
    const which = mk(b, tag_t, bin.rhs.span, .{ .int = i as i512 });
    return mk(b, b.tt().bool_t, cond.span, .{ .compare = .{ .op = .eq, .lhs = tag, .rhs = which } });
}

// 捕获从哪里拿：|x| 先拷一份，|*x| 就在原来的位置上（算出来的放进临时变量，指着它的指针只读）
fn capture_from(b: *Body, value: *hir.Expr, c: *const ast.Capture, pre: *hir.Block, span: ast.Span) *hir.Expr {
    if (c.by_ref) return steady(b, value, pre, "__is");
    const tmp = hidden_local(b, "__is", value.ty, span);
    pre.stmts.push(b.al(), var_stmt(b, span, tmp, value));
    return local_ref(b, tmp, span);
}

// 联合 whole 的第 at 支带着的：|x| 是值，|*x| 是它的地址
fn held(b: *Body, u: *types.UnionInfo, at: u32, whole: *hir.Expr, c: *const ast.Capture) *hir.Expr {
    const v = mk(b, u.variants.items[at].payload, c.span, .{ .payload = .{
        .base = whole,
        .variant = at,
        .checked = false
    } });
    return if (c.by_ref) addr_of(b, v, c.span) else v;
}

// x == .name
fn variant_test(cond: *const ast.Node) ?ast.Binary {
    const t = if (cond.data is .binary x) x else return null;
    return if (t.op == .eq_eq and t.rhs.data == .enum_lit) t else null;
}

// f.default，f 是 #fields(T) 的一项：给 f 的写法；不是这种是 null
fn field_default_of(b: *Body, cond: *const ast.Node) ?[]const u8 {
    const n = if (cond.data is .comptime_expr x) x else cond;
    const f = if (n.data is .field x) x else return null;
    if (f.name != "default" or f.base.data is not .ident) return null;
    const l = b.find_local(f.base.data.ident) ?? return null;
    return if (types.comptime_only(l.ty)) b.x.c.span_text(b.at(f.base.span)) else null;
}

pub fn capture_subject(
    b: *Body, o0: *hir.Expr, cond: *ast.Node, c: *ast.Capture, pre: *hir.Block, payload: *?*hir.Expr
) ?*hir.Expr {
    payload.* = null;
    var o = o0;
    const tt = b.tt();
    if (o.ty.data != .optional) {
        if (is_err(o.ty)) {
        } else if (variant_test(cond)) |test| { // if (s == .finished) |bytes|（Zig、Rust 的样子）
            const lhs = b.x.c.span_text(b.at(test.lhs.span));
            const name = if (c.name.len != 0) c.name else "x";
            const new = fmt.alloc_print(b.al(), $"{lhs} is .{test.rhs.data.enum_lit} {name}");
            rep(b, "S002", cond.span, $"what a variant holds is taken with 'is': 'if ({new}) …'");
        } else if (field_default_of(b, cond)) |base| { // if (f.default) |d|：没写默认值的 .default 不是 null
            rep(
                b, "S002", cond.span,
                $"'{base}.default' is the value itself, not an optional: ask first, 'if (comptime #has_default(T, {base}.name)) … {base}.default …'"
            );
        } else if (cond.data is .binary x and x.op == .kw_and) { // if (a is .x v and f(v)) |w|：and 给的是 bool
            const shown = if (c.name.len != 0) c.name else "x";
            rep(
                b, "S002", cond.span,
                $"'|{shown}|' takes the value of the whole condition, and an 'and' gives a bool: put one 'if' in the other, 'if ({n_text(b, x.lhs.span)}) if ({n_text(b, x.rhs.span)}) |{shown}| …'"
            );
        } else rep(b, "S002", cond.span, $"a capture '|x|' needs an optional here, found {tname(b, o.ty)}");
        return null;
    }
    const elem = o.ty.data.optional;
    if (c.by_ref) {
        if (elem.data == .pointer) {
            rep(b, "S002", c.span, $"the value of {tname(b, o.ty)} is already a pointer: write '|x|'");
            if (b.x.c.text_before(b.at(c.span), "*")) |star| b.x.c.fix("drop the '*'", star, "");
            return null;
        }
        o = steady(b, o, pre, "__optional");
        const v = mk(b, elem, c.span, .{ .opt_value = .{ .opt = o, .checked = false } });
        payload.* = addr_of(b, v, c.span);
        return mk(b, tt.bool_t, cond.span, .{ .opt_has = o });
    }
    const tmp = hidden_local(b, "__opt", o.ty, cond.span);
    tmp.given = o;
    tmp.once = true;
    pre.stmts.push(b.al(), var_stmt(b, cond.span, tmp, o));
    payload.* = mk(b, elem, c.span, .{ .opt_value = .{ .opt = local_ref(b, tmp, cond.span), .checked = false } });
    return mk(b, tt.bool_t, cond.span, .{ .opt_has = local_ref(b, tmp, cond.span) });
}

// 正在查的是泛型的一个实例（或者它里面的 lambda）：类型是用的人给的，写它的人不知道会不会是 void
pub fn in_instance(b: *const Body) bool {
    var p: ?*const Body = b;
    while (p) |x| {
        if (x.func) |f| {
            if (f.site.end > f.site.begin) return true;
            var t = f.owner;
            while (t) |of| { // 泛型类型的方法，套在里面的类型也算
                const nd = of.named() ?? break;
                if (nd.env != null) return true;
                t = nd.outer;
            }
        }
        p = x.parent;
    }
    return false;
}

// if (x) |v| A else |e| B 的条件：x 是可选（|v| 是值），或者错误联合（|v| 是值、else |e| 是错误）；返回“走 then”的条件
pub fn cond_capture(
    b: *Body, cond: *ast.Node, c: ?*ast.Capture, else_c: ?*ast.Capture, pre: *hir.Block, payload: *?*hir.Expr,
    err: *?*hir.Expr
) ?*hir.Expr {
    payload.* = null;
    err.* = null;
    const tt = b.tt();
    if (c != null and cond.data == .binary and cond.data.binary.op == .kw_is)
        return is_binding(b, cond, c, pre, payload);
    const o = check_optional(b, cond);
    if (o.ty.data is .error_union eu) {
        if (else_c == null)
            rep(b, "S002", cond.span, $"an 'if' on an error union needs 'else |e|' (or handle it with 'catch')");
        // |*x| 指着原来的那份（放在变量里的）；算出来的先放进临时的，指针只读（同可选的 |*v|）
        var r: *hir.Expr = undefined;
        if (c != null and c.by_ref) {
            r = steady(b, o, pre, "__res");
        } else {
            const tmp = hidden_local(b, "__res", o.ty, cond.span);
            tmp.given = o;
            tmp.once = true;
            pre.stmts.push(b.al(), var_stmt(b, cond.span, tmp, o));
            r = local_ref(b, tmp, cond.span);
        }
        if (c != null) {
            if (eu.payload.data == .void_) {
                // 泛型里 T 正好是 void（重试一件不给值的事）：v 就是个 void，照样能存、能返回
                if (in_instance(b) and !c.destructure and !c.by_ref) payload.* = mk(b, tt.void_t, c.span, .undef)
                else if (!c.destructure and c.name != "_")
                    rep(b, "S002", c.span, $"{tname(b, o.ty)} carries no value to capture");
            } else if (c.by_ref and eu.payload.data == .pointer) {
                rep(b, "S002", c.span, $"the value of {tname(b, o.ty)} is already a pointer: write '|x|'");
                if (b.x.c.text_before(b.at(c.span), "*")) |star| b.x.c.fix("drop the '*'", star, "");
            } else {
                const v = mk(b, eu.payload, c.span, .{ .err_value = r });
                payload.* = if (c.by_ref) addr_of(b, v, c.span) else v;
            }
        }
        err.* = mk(b, tt.any_error(), cond.span, .{ .err_code = r });
        const is_e = mk(b, tt.bool_t, cond.span, .{ .err_is_err = r });
        return mk(b, tt.bool_t, cond.span, .{ .unary = .{ .op = .not, .operand = is_e } });
    }
    if (else_c != null) {
        if (!is_err(o.ty)) rep(b, "S002", else_c.span, $"'else |e|' needs an error union, found {tname(b, o.ty)}");
    }
    const cap = c ?? return if (o.ty.data == .bool_) o else null;
    return capture_subject(b, o, cond, cap, pre, payload);
}

// 捕获登记成当前作用域的局部变量（出错时照样登记，类型是出过错的）；拆开的是解构那一步
pub fn bind_capture(b: *Body, c: *ast.Capture, payload: ?*hir.Expr, into: *hir.Block) void {
    bind_pattern(b, c, payload, into, false);
}

// mut：var 的解构，拆出来的变量能改
fn bind_pattern(b: *Body, c: *ast.Capture, payload: ?*hir.Expr, into: *hir.Block, mut: bool) void {
    if (c.destructure) {
        destructure(b, c, payload, into, mut);
        return;
    }
    if (c.name == "_") return;
    const ok = payload != null and !is_err(payload.ty);
    const l = declare_local(b, c.name, c.span, if (ok) payload.ty else b.tt().error_t, mut);
    l.used = c.quiet;
    if (ok) {
        l.element_of = element_holder(payload);
        l.points_to = escaping_local(payload); // for *x in 局部的数组、if (v) |*p|
        if (handed_over(payload)) |e| { // while (q.pop()) |x|：拿到的归这里放，同 const x = q.pop() ?? return;
            b.owned.push(b.al(), l);
            regions.note_init(b, l, e);
        }
        into.stmts.push(b.al(), var_stmt(b, c.span, l, payload));
    }
}

// 捕获到的是一个调用刚给的、要放的东西：给出那个调用（连着它的 try）。迭代器、查找给的多半还归那边管，不算
fn handed_over(payload: *hir.Expr) ?*hir.Expr {
    if (!resource_type(payload.ty)) return null;
    const kept = switch (payload.data) { .opt_value => |o| o.opt, .err_value => |r| r, else => return null };
    const whole = (if (kept.data is .local l) l.given else null) ?? return null;
    const made = call_behind(whole) ?? return null;
    for w in [_][]const u8{ "next", "get", "peek", "find", "first", "last", "front", "back", "at", "current", "look" } {
        if (made.data.call.callee.decl.name.starts_with(w)) return null;
    }
    return whole;
}

// 模式里的名字都登记成出过错的（报过错以后，体里用到它们不接着报）
pub fn declare_failed(b: *Body, c: *ast.Capture) void {
    const et = b.tt().error_t;
    if (!c.destructure) {
        if (c.name != "_" and c.name.len != 0) _ = declare_local(b, c.name, c.span, et, false);
        return;
    }
    for f in c.fields {
        if (f.sub) |sub| declare_failed(b, sub) else _ = declare_local(b, f.name, f.span, et, false);
    }
}

// 按位置拆的有几个：元组、长度写在类型里的数组；别的是 null
fn positions(t: *Type) ?usize {
    return switch (t.data) {
        .array => |x| x.len as usize,
        .struct_ => |x| if (x.shape == .tuple) x.fields.items.len else null,
        else => null,
    };
}

// base（结构体、元组、数组）的第 i 个
fn part_of(b: *Body, base: *hir.Expr, i: usize, span: ast.Span) *hir.Expr {
    if (base.ty.data == .array) {
        const at = mk(b, b.tt().usize_t(), span, .{ .int = i as i512 });
        return mk(b, base.ty.data.array.elem, span, .{ .index = .{ .base, .index = at, .checked = false } });
    }
    return mk(b, base.ty.data.struct_.fields.items[i].ty, span, .{ .field = .{ .base, .index = i as u32 } });
}

// 指着结构体、数组的：拆它指的那个
fn pointed(b: *Body, v: *hir.Expr) *hir.Expr {
    if (v.ty.data != .pointer or v.ty.data.pointer.many) return v;
    const to = v.ty.data.pointer.elem;
    return if (to.data == .struct_ or to.data == .array) mk_at(b, to, v.span, .{ .deref = v }) else v;
}

// 结构体要按字段名拆：照它真的字段写一遍（s.split_once(…) 拆成 .{ .head = key, .tail = value }）
fn field_pattern(b: *Body, t: *Type, c: *const ast.Capture) []const u8 {
    const a = b.al();
    var text: []const u8 = "";
    const fs = t.data.struct_.fields.items;
    for f, i in c.fields, [0..) {
        if (i >= fs.len) break;
        const bound = if (f.sub) |s| s.name else f.name;
        const as_it_is = bound.len == 0 or bound == "_" or bound == fs[i].name;
        const one = if (as_it_is) fs[i].name else fmt.alloc_print(a, $"{fs[i].name} = {bound}");
        text = fmt.alloc_print(a, $"{text}{if (i == 0) "" else ", "}.{one}");
    }
    return fmt.alloc_print(a, $".{{ {text} }}");
}

// .{ .x, .y = w, .z = .{ … } }：值先存进隐藏变量（只算一次），再按字段一个个绑；经指针的也能拆
// .{ a, b }（元组、数组）：按位置一个个绑，个数要对上，_ 不要那一个；mut：var 的解构，拆出来的变量能改
pub fn destructure(b: *Body, c: *ast.Capture, v: ?*hir.Expr, into: *hir.Block, mut: bool) void {
    if (c.by_ref) rep(b, "S002", c.span, $"'*' can't take a destructuring '.{{ … }}'; take '|*x|' and use 'x.field'");
    if (v == null or is_err(v.ty) or c.by_ref) {
        declare_failed(b, c);
        return;
    }
    var base = pointed(b, v);
    const t = base.ty;
    const is_struct = t.data == .struct_;
    if (c.positional) {
        var named = false;
        for f in c.fields { named = named or f.name.len != 0; }
        if (named) {
            rep(
                b, "S002", c.span, $"a pattern names every field ('.{{ .x, .y }}') or none ('.{{ a, b }}' for a tuple)"
            );
            declare_failed(b, c);
            return;
        }
        const n = positions(t) ?? {
            const own = if (is_struct) field_pattern(b, t, c) else "";
            const hint = if (is_struct) fmt.alloc_print(b.al(), $": name the fields, '{own}'") else "";
            rep(b, "S002", c.span, $"'.{{ a, b }}' destructures a tuple or an array, found {tname(b, t)}{hint}");
            const src = n_text(b, c.span);
            if (is_struct
                    and src.starts_with(".{")
                    and src.ends_with("}")
                    and c.fields.len == t.data.struct_.fields.items.len)
                fix(b, "name the fields", c.span, own);
            declare_failed(b, c);
            return;
        };
        if (c.fields.len != n) {
            rep(b, "S002", c.span, $"{tname(b, t)} has {n} elements, the pattern has {c.fields.len}");
            declare_failed(b, c);
            return;
        }
    } else if (!is_struct) {
        rep(
            b, "S002", c.span,
            $"only a struct can be destructured, found {tname(b, t)} ('.{{ .field }}' takes a struct's fields)"
        );
        declare_failed(b, c);
        return;
    }
    base = steady(b, base, into, "__pat"); // 每个字段各用一次
    for f, k in c.fields, [0..) {
        var i = k;
        if (!c.positional) {
            const found_i = t.data.struct_.field_index(f.name);
            if (found_i == null) {
                spelling.no_field(b, f.span, $"{tname(b, t)} has no field \'{f.name}'", t, f.name);
                if (f.sub) |sub| declare_failed(b, sub) else _ = declare_local(b, f.name, f.span, b.tt().error_t, mut);
                continue;
            }
            i = found_i;
        }
        // .value = *s、.{ *a, b }：指着那个字段、元素的指针，同捕获的 |*x|（存进临时变量的只能看）
        const part = part_of(b, base, i, f.span);
        const by_ref = f.sub != null and f.sub.by_ref and !f.sub.destructure;
        const fv = if (by_ref and !is_err(part.ty)) addr_of(b, part, f.span) else part;
        if (!c.positional) member_use(b, f.span, t, f.name, f.sub == null); // .x：字段，也是绑的同名变量
        if (f.sub) |sub| {
            bind_pattern(b, sub, fv, into, mut);
        } else {
            const l = declare_local(b, f.name, f.span, fv.ty, mut);
            code_index.index_hint(b.x.c, b.at(f.span), fv.ty);
            into.stmts.push(b.al(), var_stmt(b, f.span, l, fv));
        }
    }
}

// const .{ .x, .y } = p; / var .{ a, b } = pair;：右边算一次（不是变量时先存起来），拆出来的变量登记在这一层（syntax.md 第 3 节）
pub fn destructure_var(b: *Body, n: *ast.Node, v: *ast.VarDecl) ?*hir.Stmt {
    if (v.ty) |tn| rep(b, "S002", tn.span, $"a destructuring declaration takes its types from the value; drop ': T'");
    for a in v.attrs { rep(b, "S025", a.span, $"'@{a.name}' doesn't apply to a destructuring declaration"); }
    var rhs: ?*hir.Expr = if (v.value) |x| expr(b, x, null) else null;
    if (rhs != null and rhs.ty.is_untyped()) {
        rep(b, "S006", v.value.!.span, $"this literal has no type to destructure");
        rhs = null;
    }
    const out = new_block(b, n.span);
    out.flat = true;
    destructure(b, v.pattern.!, rhs, out, !v.is_const);
    return st(b, n.span, .{ .block = out });
}

// .{ x, y } = .{ … } 的右边该是什么：左边几个的类型排成的元组；有 _、类型没认出来的不管（右边自己定）
fn wanted_tuple(b: *Body, pat: []const ast.InitItem, rhs: *ast.Node, spots: []const ?*hir.Expr) ?*Type {
    if (rhs.data != .anon_init or rhs.data.anon_init.len != pat.len) return null;
    var wants: RawList(*Type) = .{};
    defer wants.deinit(b.al());
    for it, spot, given in pat, spots, rhs.data.anon_init {
        const s = spot ?? return null;
        if (is_err(s.ty) or it.name.len != 0 or given.name.len != 0 or given.spread) return null;
        wants.push(b.al(), s.ty);
    }
    return b.tt().tuple(wants.items);
}

// .{ a, b } = .{ b, a }; / .{ .lo, .hi } = bounds(xs);：右边先整个算出来放进隐藏变量，再逐个赋给已有的变量（syntax.md 第 3 节）
pub fn destructure_assign(b: *Body, n: *ast.Node, a: ast.Assign) ?*hir.Stmt {
    const pat = a.lhs.data.anon_init;
    // 左边的先查：右边是 .{ … } 时照它们的类型查（.{ p, n } = .{ null, 3 }）
    var spots: RawList(?*hir.Expr) = .{};
    defer spots.deinit(b.al());
    for it in pat {
        const skip = it.value.data == .enum_lit or (it.value.data == .ident and it.value.data.ident == "_");
        spots.push(b.al(), if (skip) null else check_target(b, it.value, true));
    }
    var rhs = check(b, a.rhs, wanted_tuple(b, pat, a.rhs, spots.items));
    b.forget_assigned(n);
    if (is_err(rhs.ty)) return null;
    rhs = pointed(b, rhs);
    const t = rhs.ty;
    var positional = false;
    for it in pat { positional = positional or (it.name.len == 0 and it.value.data != .enum_lit); }
    const count = if (positional) positions(t) else null;
    if (if (positional) count == null else t.data != .struct_) {
        const what = if (positional) "'.{ a, b } = …' destructures a tuple or an array"
            else "'.{ .x, .y } = …' destructures a struct";
        rep(b, "S002", a.lhs.span, $"{what}, found {tname(b, t)}");
        return null;
    }
    if (count) |k| if (pat.len != k) {
        rep(b, "S002", a.lhs.span, $"{tname(b, t)} has {k} elements, the pattern has {pat.len}");
        return null;
    };
    const blk = new_block(b, n.span);
    const tmp = hidden_local(b, "__rhs", t, a.rhs.span);
    blk.stmts.push(b.al(), var_stmt(b, a.rhs.span, tmp, rhs));
    for it, k in pat, [0..) {
        const target = it.value;
        var i = k;
        if (!positional) { // .lo（赋给同名的变量）、.lo = x
            const name = if (it.name.len == 0) target.data.enum_lit else it.name;
            const found_i2 = t.data.struct_.field_index(name);
            if (found_i2 == null) {
                spelling.no_field(b, target.span, $"{tname(b, t)} has no field \'{name}'", t, name);
                continue;
            }
            i = found_i2;
            if (it.name.len == 0) {
                const l = b.find_local(name);
                if (l == null) {
                    rep(b, "S001", target.span, $"unknown variable '{name}' to assign field '{name}' to");
                    continue;
                }
                l.written = true;
                if (!l.is_mut) rep(b, "S009", target.span, $"can't assign to '{name}': declare it with 'var'");
                const fv = part_of(b, local_ref(b, tmp, a.rhs.span), i, target.span);
                blk.stmts.push(
                    b.al(),
                    st(b, target.span, .{ .assign = .{
                        .lhs = local_ref(b, l, target.span),
                        .rhs = coerce(b, fv, l.ty)
                    } })
                );
                continue;
            }
        }
        const lhs = spots.items[k] ?? continue;
        if (is_err(lhs.ty)) continue;
        if (!is_place(lhs) or !is_mutable(lhs)) {
            rep(
                b, "S009", target.span, $"can't assign to this: only variables declared with 'var', fields and elements"
            );
            continue;
        }
        const fv = part_of(b, local_ref(b, tmp, a.rhs.span), i, target.span);
        blk.stmts.push(b.al(), st(b, target.span, .{ .assign = .{ .lhs, .rhs = coerce(b, fv, lhs.ty) } }));
    }
    return st(b, n.span, .{ .block = blk });
}

pub fn capture_body(b: *Body, body: *ast.Node, c: *ast.Capture, payload: ?*hir.Expr) *hir.Block {
    const blk = new_block(b, body.span);
    open_capture(b);
    bind_capture(b, c, payload, blk);
    if (body.data == .block) {
        push_stmts(b, blk, body.data.block.stmts);
    } else if (stmt(b, body)) |s| {
        blk.stmts.push(b.al(), s);
    }
    close_capture(b, blk);
    return blk;
}

// if (comptime x) |v| A else B：x 有没有编译期就知道（反射找到的那个字段）；#attr(f, X) 本来就是，不用写 comptime
pub const KnownOptional = struct { value: ?*hir.Expr, elem: *Type }; // value：有的话是它（常量）

pub fn known_optional(b: *Body, i: ast.If) ?KnownOptional {
    const cap = i.capture ?? return null;
    const fixed = i.cond.data == .comptime_expr or i.cond.data is .builtin_call x and x.name == "attr";
    if (i.else_capture != null or cap.by_ref or !fixed) return null;
    const w = b.x.c.w;
    const mark = w.mark();
    const a = check(b, i.cond, null);
    if (a.ty.data is .optional elem) {
        const at = b.at(i.cond.span);
        const has = if (is_constant(a)) ct_eval(b, mk(b, b.tt().bool_t, i.cond.span, .{ .opt_has = a }), at, true)
            else null;
        if (has) |k| if (k.data is .bool_ yes) {
            if (!yes) return .{ .value = null, .elem };
            const v = mk(b, elem, i.cond.span, .{ .opt_value = .{ .opt = a, .checked = false } });
            if (ct_eval(b, v, at, true)) |x| return .{ .value = x, .elem };
        };
    }
    w.rewind(mark);
    return null;
}

/// 捕获一个编译期的值：名字也是编译期就知道的（#field(v, r.name)）
pub fn bind_known(b: *Body, c: *ast.Capture, v: *hir.Expr, into: *hir.Block) void {
    bind_capture(b, c, v, into);
    if (c.destructure or c.name == "_") return;
    if (b.find_local(c.name)) |l| b.const_inits.put(b.al(), l, v);
}

// 只查走得到的那支，包在 if (true) 里（同条件编译期就知道的 if）
fn if_known(b: *Body, n: *ast.Node, i: ast.If, k: KnownOptional) *hir.Stmt {
    var taken: ?*hir.Stmt = null;
    if (k.value) |v| {
        if (i.otherwise) |o| skip_node(b, o);
        const blk = new_block(b, i.then.span);
        open_capture(b);
        bind_known(b, i.capture.!, v, blk);
        if (i.then.data is .block x) push_stmts(b, blk, x.stmts)
        else if (stmt(b, i.then)) |s| blk.stmts.push(b.al(), s);
        close_capture(b, blk);
        taken = st(b, i.then.span, .{ .block = blk });
    } else {
        var caps = [_]ast.Capture{i.capture.!.*};
        const cap_types = [_]?*Type{k.elem};
        mark_used_in(b, i.then); // 不走的那支：里面的名字照样算用过、能着色
        shadow(b, i.then, true, caps[0..], cap_types[0..]);
        if (i.otherwise) |o| taken = branch(b, o);
    }
    return st(b, n.span, .{ .if_ = .{
        .cond = mk(b, b.tt().bool_t, n.span, .{ .bool_ = true }),
        .then = taken ?? st(b, n.span, .{ .block = new_block(b, n.span) }),
        .otherwise = null
    } });
}

// if (x) |v| A else |e| B（语句）
pub fn if_capture(b: *Body, n: *ast.Node, i: ast.If) *hir.Stmt {
    if (known_optional(b, i)) |k| return if_known(b, n, i, k);
    b.runtime_depth += 1;
    defer b.runtime_depth -= 1;
    const tt = b.tt();
    const outer = new_block(b, n.span);
    var payload: ?*hir.Expr = null;
    var err: ?*hir.Expr = null;
    const has = cond_capture(b, i.cond, i.capture, i.else_capture, outer, &payload, &err);
    const then_hint = branch_hint(b, i.then);
    const else_hint = branch_hint(b, i.otherwise);
    const saved = b.facts.items.len;
    const then = if (i.capture) |cap| st(b, i.then.span, .{ .block = capture_body(b, i.then, cap, payload) })
        else branch(b, i.then);
    const yes = b.known_after(saved);
    var otherwise: ?*hir.Stmt = null;
    if (i.otherwise) |o| {
        otherwise = if (i.else_capture) |ec| handled(
            b, i.cond, o.span, st(b, o.span, .{ .block = capture_body(b, o, ec, err) })
        ) else branch(b, o);
    }
    b.join_if(saved, then, yes, otherwise);
    const cond = if (has != null) hinted(b, has, then_hint, else_hint, i.cond.span)
        else mk(b, tt.bool_t, n.span, .{ .bool_ = false });
    outer.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond, .then, .otherwise } }));
    return st(b, n.span, .{ .block = outer });
}

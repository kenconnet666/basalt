//*
按字段生成的方法（syntax.md 第 5.2 节，同 C++ 的 check/attrs.cpp 的 derive 和 format.cpp 的 derive_format）：
@derive(.eq, .order, .hash, .deinit, .format)，手写了的用手写的。生成的函数没有语法树（给一个只有名字和参数名的 FnDecl），
体直接用 HIR 搭，不进查体的队列。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import ..syntax.ast;
import .hir;
import .types;

const ParamSpec = struct { name: []const u8, ty: *Type };

// 类型解析完、方法都登记了以后：照 @derive(…) 的每一项生成
pub fn derive(x: Ctx, t: *Type, a: ast.Attr) void {
    const nd = t.named().?;
    var b = Body{ .x };
    if (t.data != .struct_) {
        rep(&b, "S025", nd.span, $"'@derive' applies to structs");
        return;
    }
    const tt = b.tt();
    for (a.args) |arg| {
        const what: []const u8 = if (arg.data == .enum_lit) arg.data.enum_lit else "";
        if (what == "eq") {
            if (nd.ops.contains("operator==")) continue; // 手写了的用手写的
            const f = synth_fn(&b, t, "operator==", &.{ .{ .name = "a", .ty = t }, .{ .name = "b", .ty = t } }, tt.bool_t);
            var bad: ?usize = null;
            const r = fields_eq(&b, t, param_ref(&b, f, 0), param_ref(&b, f, 1), nd.span, &bad);
            if (bad) |i| field_bad(&b, t, "eq", i);
            set_body(&b, f, null, r);
            add_op(&b, t, "operator==", f);
        } else if (what == "order") {
            if (nd.ops.contains("operator<")) continue;
            const f = synth_fn(&b, t, "operator<", &.{ .{ .name = "a", .ty = t }, .{ .name = "b", .ty = t } }, tt.bool_t);
            var bad: ?usize = null;
            const r = fields_lt(&b, t, param_ref(&b, f, 0), param_ref(&b, f, 1), nd.span, &bad);
            if (bad) |i| field_bad(&b, t, "order", i);
            set_body(&b, f, null, r);
            add_op(&b, t, "operator<", f);
        } else if (what == "hash") {
            if (nd.methods.contains("hash")) continue;
            const f = synth_fn(&b, t, "hash", &.{.{ .name = "self", .ty = t }}, tt.int_t(64, false, false));
            const pre = new_block(&b, nd.span);
            var bad: ?usize = null;
            const h = fields_hash(&b, t, param_ref(&b, f, 0), nd.span, pre, &bad);
            if (bad) |i| field_bad(&b, t, "hash", i);
            set_body(&b, f, pre, h);
            nd.methods.put(b.al(), "hash", f).!;
        } else if (what == "deinit") {
            derive_deinit(&b, t);
        } else if (what == "format") {
            derive_format(&b, t);
        } else {
            rep(&b, "S025", arg.span, $"'@derive' takes .eq, .hash, .order, .format, .deinit");
        }
    }
}

fn field_bad(b: *Body, t: *Type, what: []const u8, i: usize) void {
    const f = t.data.struct_.fields.items[i];
    rep(b, "S002", f.span, $"@derive(.{what}) can't handle field '{f.name}' ({tname(b, f.ty)})");
}

fn add_op(b: *Body, t: *Type, name: []const u8, f: *hir.Function) void {
    const ops = &t.named().?.ops;
    if (ops.get_ptr(name)) |l| {
        l.push(b.al(), f).!;
        return;
    }
    var l: List(*hir.Function) = .{};
    l.push(b.al(), f).!;
    ops.put(b.al(), name, l).!;
}

// 编译器生成的方法：参数是局部变量（都算用过），签名定好、登记成要生成的
fn synth_fn(b: *Body, t: *Type, name: []const u8, params: []const ParamSpec, ret: *Type) *hir.Function {
    const nd = t.named().?;
    const a = b.al();
    const w = b.x.c.w;
    const decl = mem.create(a, ast.FnDecl).!;
    const ps = mem.alloc(a, ast.Param, params.len).!;
    for (params, 0..) |p, i| ps[i] = .{ .name = p.name, .span = nd.span };
    decl.* = .{ .name, .name_span = nd.name_span, .params = ps, .is_pub = true };
    const locals = mem.alloc(a, *hir.Local, params.len).!;
    const tys = mem.alloc(a, *Type, params.len).!;
    for (params, 0..) |p, i| {
        const l = mem.create(a, hir.Local).!;
        l.* = .{ .name = p.name, .ty = p.ty, .span = b.at(nd.span), .is_param = true, .used = true, .param_index = i as u32 };
        locals[i] = l;
        tys[i] = p.ty;
    }
    const f = mem.create(a, hir.Function).!;
    f.* = .{
        .decl,
        .owner = t,
        .display = fmt.alloc_print(a, $"{nd.display}.{name}").!,
        .symbol = fmt.alloc_print(a, $"{nd.name}.{name}").!,
        .unit = nd.unit,
        .ty = w.types.function(tys, ret),
        .params = locals,
    };
    w.functions.push(w.a, f).!;
    return f;
}

fn param_ref(b: *Body, f: *hir.Function, i: usize) *hir.Expr {
    return local_ref(b, f.params[i], f.owner.?.named().?.span);
}

// 体是先跑 pre、再 return value（value 为空：报过错了，放一个出错的值，反正不会生成）
fn set_body(b: *Body, f: *hir.Function, pre: ?*hir.Block, value: ?*hir.Expr) void {
    const span = f.owner.?.named().?.span;
    const blk = pre orelse new_block(b, span);
    blk.stmts.push(b.al(), st(b, span, .{ .return_ = .{ .value = value orelse error_expr(b, span) } })).!;
    f.body = blk;
}

// @derive(.deinit)：按声明的倒序调那些按值放着、自己有 deinit 的字段（指针、切片不归它管）；
// 字段的 deinit 要别的参数（分配器）时，生成的 deinit 也收同样的参数传下去
fn derive_deinit(b: *Body, t: *Type) void {
    const nd = t.named().?;
    if (nd.methods.contains("deinit")) return;
    const tt = b.tt();
    const si = t.data.struct_;
    var owned: List(usize) = .{};
    defer owned.deinit(b.al());
    var dfs: List(*hir.Function) = .{};
    defer dfs.deinit(b.al());
    var i = si.fields.items.len;
    while (i > 0) {
        i -= 1;
        const ft = si.fields.items[i].ty;
        if (ft.named() == null) continue;
        const df = method_of(b.x.c.w, ft, "deinit") orelse continue;
        const sig = df.ty orelse continue;
        if (sig.data.function.params.len == 0) continue;
        owned.push(b.al(), i).!;
        dfs.push(b.al(), df).!;
    }
    var params: List(ParamSpec) = .{};
    defer params.deinit(b.al());
    params.push(b.al(), .{ .name = "self", .ty = tt.pointer(t, false, false, false) }).!;
    if (dfs.items.len > 0) { // 参数名照第一个字段的 deinit
        const first = dfs.items[0];
        const fps = first.ty.?.data.function.params;
        for (1..fps.len) |k| params.push(b.al(), .{ .name = first.params[k].name, .ty = fps[k] }).!;
        for (dfs.items, 0..) |df, k| {
            const ps = df.ty.?.data.function.params;
            var same = ps.len == fps.len;
            if (same) {
                for (1..ps.len) |m| same = same and ps[m] == fps[m];
            }
            if (!same) {
                const fd = si.fields.items[owned.items[k]];
                rep(b, "S002", fd.span, $"@derive(.deinit): the 'deinit' of field '{fd.name}' takes other arguments than the one of '{si.fields.items[owned.items[0]].name}'");
            }
        }
    }
    const f = synth_fn(b, t, "deinit", params.items, tt.void_t);
    const span = nd.span;
    const body = new_block(b, span);
    const self = mk(b, t, span, .{ .deref = param_ref(b, f, 0) });
    for (owned.items, 0..) |fi, k| {
        const df = dfs.items[k];
        const sig = df.ty.?.data.function;
        const field = mk(b, si.fields.items[fi].ty, span, .{ .field = .{ .base = self, .index = fi as u32 } });
        var args: List(*hir.Expr) = .{};
        args.push(b.al(), if (sig.params[0].data == .pointer) addr_of(b, field, span) else field).!;
        var m: usize = 1;
        while (m < f.params.len and m < sig.params.len) : (m += 1) args.push(b.al(), param_ref(b, f, m)).!;
        body.stmts.push(b.al(), st(b, span, .{ .expr = mk(b, sig.ret, span, .{ .call = .{ .callee = df, .args = args.to_owned_slice(b.al()).! } }) })).!;
    }
    f.body = body;
    nd.methods.put(b.al(), "deinit", f).!;
}

// @derive(.format)：生成 format(self, w: io.Writer, spec: fmt.Spec) io.Error!void，写成 Name{ .x = 1, .s = "a", .c = .red }
// （字符串加引号、枚举写 .成员、字段里的结构体用它自己的 format）
fn derive_format(b: *Body, t: *Type) void {
    const nd = t.named().?;
    if (nd.methods.contains("format")) return; // 手写了的用手写的
    const w = b.x.c.w;
    const ws = std_decl(w, "std.core.io", "Writer");
    const ss = std_decl(w, "std.core.fmt", "Spec");
    const es = std_decl(w, "std.core.io", "Error");
    const wi = if (ws != null and ws.?.kind == .type) ws.?.ty else null;
    const spec = if (ss != null and ss.?.kind == .type) ss.?.ty else null;
    const err = if (es != null and es.?.kind == .type) es.?.ty else null;
    if (wi == null or spec == null or err == null or wi.?.data != .interface_ or err.?.data != .error_set) {
        rep(b, "S004", nd.span, $"@derive(.format) needs std.core.fmt: import std.core.io (or std.core.fmt)");
        return;
    }
    const tt = b.tt();
    const f = synth_fn(b, t, "format", &.{ .{ .name = "self", .ty = t }, .{ .name = "w", .ty = wi.? }, .{ .name = "spec", .ty = spec.? } }, tt.error_union(err.?, tt.void_t));
    nd.methods.put(b.al(), "format", f).!; // 先登记：字段里有自己类型的指针时也找得到
    const span = nd.span;
    var c = open_chain(b, param_ref(b, f, 1), span, span) orelse return;
    const si = t.data.struct_;
    chain_text(b, &c, fmt.alloc_print(b.al(), $"{nd.display}{if (si.fields.items.len == 0) "{}" else "{ "}").!, span);
    for (si.fields.items, 0..) |fd, i| {
        chain_text(b, &c, fmt.alloc_print(b.al(), $"{if (i != 0) ", ." else "."}{fd.name} = ").!, span);
        const v = mk(b, fd.ty, span, .{ .field = .{ .base = param_ref(b, f, 0), .index = i as u32 } });
        const quoted = types.is_string(fd.ty);
        const member = fd.ty.data == .enum_ and !fd.ty.data.enum_.flags;
        if (quoted) chain_text(b, &c, "\"", span);
        if (member) chain_text(b, &c, ".", span);
        const m = w.mark();
        chain_hole(b, b, &c, v, .{}, span);
        if (w.diags.items.len > m.diags) { // 字段写不了：报在字段上
            w.rewind(m);
            rep(b, "S002", fd.span, $"@derive(.format) can't handle field '{fd.name}' ({tname(b, fd.ty)}): give it a 'format' method");
        }
        if (quoted) chain_text(b, &c, "\"", span);
    }
    if (si.fields.items.len != 0) chain_text(b, &c, " }", span);
    set_body(b, f, null, close_chain(b, &c, span));
}

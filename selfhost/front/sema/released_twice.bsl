//*
一样东西放两回（S128）：

    var lib = try Library.open(name);
    errdefer lib.deinit();
    …
    var d = Device{ .lib, … };     // 交给 d 了
    errdefer d.deinit();           // d 的 deinit 里也放 lib：后面一出错，两条都做
    try d.pick();

不出错的路上什么事都没有，出错的路平时没人走；放两回的是内存就是堆损坏，是动态库就把别人正用着的卸了（2026-12-30 std.gpu 就是这样写的，
CI 上偶尔整个进程崩掉，查了两天）。只看同一个块里的、按写法认，而且 d 的 deinit 里真的写着放那个字段才说。
改法是拿到手就交给 d（别的字段先空着），只留 d 的那一条。
*//
import std.core.fmt;
import std.core.collections.{RawList};
import basalt.syntax.ast;

// 一条 defer / errdefer 里放的那几样（name.deinit(…)、mem.free(a, name)、mem.destroy(a, name)）里有没有 name
fn defers(s: *ast.Node, name: []const u8) ?ast.Defer {
    const d = if (s.data is .defer_stmt x) x else return null;
    if (d.body.data is .block blk) {
        for x in blk.stmts { if (is_named(released(x), name)) return d; }
        return null;
    }
    return if (is_named(released(d.body), name)) d else null;
}

fn is_named(n: ?*ast.Node, name: []const u8) bool {
    const x = n ?? return false;
    return x.data is .ident own and own == name;
}

// 这个调用放的是谁；不是放东西的是 null
fn released(n: *ast.Node) ?*ast.Node {
    const c = if (n.data is .call x) x else return null;
    const f = if (c.callee.data is .field x) x else return null;
    if (f.name == "deinit") return f.base;
    if (!(f.name in .{ "free", "destroy" }) or c.args.len != 2) return null;
    return c.args[1];
}

const Given = struct { owner: []const u8, field: []const u8 };

// var d = Device{ .lib, … }、var d: Device = .{ .handle = lib }、self.* = .{ .lib }：name 交给了谁的哪个字段
fn given(s: *ast.Node, name: []const u8) ?Given {
    var owner: []const u8 = "";
    var value: *ast.Node = s;
    switch (s.data) {
        .var_decl => |v| { owner = v.name; value = v.value ?? return null; },
        .assign => |x| {
            const to = if (x.lhs.data is .deref p) p else return null;
            owner = if (to.data is .ident own) own else return null;
            value = x.rhs;
        },
        else => return null,
    }
    const items = switch (value.data) { .typed_init => |x| x.items, .anon_init => |x| x, else => return null };
    for x in items {
        const short = x.name.len == 0 and !x.spread;
        const same = if (short) x.value.data is .enum_lit own and own == name else is_named(x.value, name);
        if (same) return .{ .owner, .field = if (short) name else x.name };
    }
    return null;
}

// 类型 t 的 deinit 里写着放 self.field
fn frees(b: *Body, t0: *Type, field: []const u8) bool {
    const t = if (t0.data is .pointer p) p.elem else t0;
    const nd = t.named() ?? return false;
    const m = nd.methods.get("deinit") ?? return false;
    return frees_in(b, m.decl.body ?? return false, field);
}

fn frees_in(b: *Body, n: *ast.Node, field: []const u8) bool {
    if (released(n)) |x| if (x.data is .field f) if (f.name == field and is_named(f.base, "self")) return true;
    return any_child(b, n, |k| => frees_in(b, k, field));
}

// n 里有没有会带着错误离开函数的地方：try、return error.x；lambda 里的不算
fn can_leave(b: *Body, n: *ast.Node) bool {
    switch (n.data) {
        .lambda => return false,
        .try_expr => return true,
        .return_expr => |v| if (v) |x| if (x.data is .field f) if (is_named(f.base, "error")) return true,
        else => {},
    }
    return any_child(b, n, |k| => can_leave(b, k));
}

fn any_child(b: *Body, n: *ast.Node, f: Fn(*ast.Node) bool) bool {
    var kids: RawList(*ast.Node) = .{};
    defer kids.deinit(b.al());
    ast.children(b.al(), n, &kids);
    for k in kids.items { if (f(k)) return true; }
    return false;
}

/// 一个块的语句都查完了（里面声明的变量还在作用域里）
pub fn note_released_twice(b: *Body, stmts: []*ast.Node) void {
    for s, i in stmts, [0..) {
        if (s.data != .defer_stmt) continue;
        for t, j in stmts[i + 1 ..], [i + 1 ..) {
            if (t.data != .var_decl and t.data != .assign) continue;
            // 哪个名字：这条语句的几个字段里，正好是 s 放的那个
            const g = handed(t, s) ?? continue;
            const l = b.find_local(g.1.owner) ?? continue;
            for u, k in stmts[j + 1 ..], [j + 1 ..) {
                const second = defers(u, g.1.owner) ?? continue;
                if (!frees(b, l.ty, g.1.field)) break;
                var leaves = !second.on_error and !s.data.defer_stmt.on_error;
                for x in stmts[k + 1 ..] { leaves = leaves or can_leave(b, x); }
                if (leaves) warn(b, s, u, g.0, &g.1);
                break;
            }
        }
    }
}

// 语句 t 把 s（defer / errdefer）放的那个交给了谁：名字、交到哪
fn handed(t: *ast.Node, s: *ast.Node) ?.{ []const u8, Given } {
    const body = s.data.defer_stmt.body;
    const calls: []const *ast.Node = if (body.data is .block x) x.stmts else &.{body};
    for c in calls {
        const x = released(c) ?? continue;
        const name = if (x.data is .ident own) own else continue;
        if (given(t, name)) |g| return .{ name, g };
    }
    return null;
}

fn warn(b: *Body, first: *ast.Node, second: *ast.Node, name: []const u8, g: *const Given) void {
    const when: []const u8 = if (second.data.defer_stmt.on_error or first.data.defer_stmt.on_error) "on an error"
        else "at the end";
    b.x.c.warn(
        "S128", b.at(second.span),
        fmt.alloc_print(
            b.al(),
            $"'{name}' is released twice {when}: '{g.owner}' holds it now and its 'deinit' releases '{g.field}', and the one above does too; put it in '{g.owner}' as soon as you have it, and keep only this one"
        )
    );
    b.x.c.note(b.at(first.span), "the other one that releases it");
}

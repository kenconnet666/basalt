//*
放掉了的又返回出去（safety.md 第 2.1 节；2027-01-02 自己定的）：

    const t = s.dupe(a);
    defer mem.free(a, t);
    return t.trim();              // 调用的人拿到的时候 t 已经放掉了（S031）

    var xs = List(u8).init(a);
    defer xs.deinit();
    return xs.items;              // 同上；该写 return xs.to_owned_slice();，defer 留给出错的路

    var arena = mem.Arena.init(a);
    defer arena.deinit();
    return try json.parse(Config, arena.allocator(), text);   // 整个区都放掉了（S130）

defer 记下它放谁（note：mem.free / mem.destroy 一个变量、变量的 deinit，直接写着的才算，套在 if 里的不算），return 的时候看值是不是从那里来的
（returned；来路由 lent.bsl 的 Trace 认，经函数转一手的一样认）。区的那种是警告：认的是“拿那个区的分配器要来的”（stale.bsl），
只拿它当临时用、给的其实指着别处的分不出来。
*//
import std.core.fmt;
import basalt.syntax.ast;
import .hir;
import .types;
import .body.{Body, rep, fix, warn};
import .dangling.{std_mem};
import .lent;
import .reach.{carries_address, place_local};
import .stale;

/// 写了一条 defer：它放的是谁
pub fn note(b: *Body, action: *const hir.Stmt, at: ast.Span) void {
    switch (action.data) {
        .block => |blk| for s in blk.stmts.items { note(b, s, at); },
        .expr => |e| if (e.data is .call c) called(b, c, at),
        else => {},
    }
}

fn called(b: *Body, c: hir.Call, at: ast.Span) void {
    const name = c.callee.decl.name;
    if (c.args.len == 0) return;
    if (c.callee.owner != null) {
        if (name != "deinit" and name != "reset") return;
        const x = bare(c.args[0]);
        const place = if (x.data is .addr_of p) p else return;
        const l = if (place.data is .local own) own else return;
        const area = std_mem(b, c.callee) and types.made_by(l.ty, &.{"Arena"});
        if (name == "deinit" or area) b.leaving.push(b.al(), .{ .l, .at = b.at(at), .area, .owner = true });
        return;
    }
    if (!(name in .{ "free", "destroy" }) or !std_mem(b, c.callee)) return;
    if (bare(c.args[^1]).data is .local l) b.leaving.push(b.al(), .{ .l, .at = b.at(at) });
}

fn bare(e: *hir.Expr) *hir.Expr {
    var x = e;
    while (x.data is .cast c) x = c.value;
    return x;
}

/// return v：里面有没有 defer 马上要放掉的
pub fn returned(b: *Body, v: *hir.Expr, at: ast.Span) void {
    if (b.leaving.items.len == 0 or !carries_address(v.ty)) return;
    const area = stale.from_area(b, v);
    for *x in b.leaving.items {
        if (!x.area or area != x.l.name) continue;
        warn(
            b, "S130", at,
            $"this was allocated from '{area}', and the 'defer' releases all of it before the caller sees it: allocate what goes back from the caller's allocator, or hand the area back with it"
        );
        return b.x.c.note(x.at, fmt.alloc_print(b.al(), $"'{area}' is released here"));
    }
    var t = lent.Trace{ .b, .a = b.x.c.w.a, .leaking = true, .leaving = b.leaving.items };
    t.walk(v, &.{});
    for alt in t.alts.items {
        for o in alt {
            const x = (if (o.storage) null else gone(b, o.root)) ?? continue;
            if (o.via.len != 0) {
                b.x.c.w.leaks.push(b.x.c.w.a, .{
                    .func = b.func.!,
                    .key = "",
                    .origin = o,
                    .at = b.at(at),
                    .copies = true,
                    .freed = x.at
                });
                return;
            }
            return tell(b, v, x, at);
        }
    }
}

fn gone(b: *Body, l: *const hir.Local) ?*const hir.Leaving {
    for *x in b.leaving.items { if (x.l == l and !x.area) return x; }
    return null;
}

fn tell(b: *Body, v: *hir.Expr, x: *const hir.Leaving, at: ast.Span) void {
    const name = x.l.name;
    const whole = if (x.owner) inner(v).data is .local else false; // return xs：整个交出去
    const taken = fmt.alloc_print(
        b.al(), $"{name}.to_owned_slice({if (types.made_by(x.l.ty, &.{"RawList("})) "a" else ""})"
    ); // RawList 的分配器要自己给
    const how = if (!x.owner) "the caller gets it without the 'defer' (and frees it), or a copy of it"
        else if (whole) fmt.alloc_print(
            b.al(), $"write 'errdefer {name}.deinit(…)' instead, for the ways out that fail"
        )
        else fmt.alloc_print(
            b.al(), $"'return {taken};' hands over what's in it, and the 'defer' stays for the ways out that fail"
        );
    rep(
        b, "S031", at,
        $"the 'defer' {if (x.owner) "releases" else "frees"} '{name}' before the caller sees this, so it can't be returned: {how}"
    );
    const given = inner(v);
    if (x.owner and !whole and given.data == .field and !taken.ends_with("(a)"))
        fix(
            b,
            fmt.alloc_print(b.al(), $"write '{taken}'"),
            .{ .begin = given.span.begin, .end = given.span.end },
            taken
        );
    b.x.c.note(x.at, fmt.alloc_print(b.al(), $"'{name}' is released here"));
}

// 包在 !T、?T 里的是什么
fn inner(e: *hir.Expr) *hir.Expr {
    var x = e;
    while (true) x = switch (x.data) {
        .opt_wrap => |y| y, .err_wrap_ok => |y| y ?? break, .cast => |c| c.value, else => break
    };
    return x;
}

/// 一列的元素那一段（xs.items）：deinit 放掉的就是它。别的字段指着哪不知道
pub fn owned_items(b: *Body, f: hir.Field) ?*const hir.Local {
    const l = place_local(f.base) ?? return null;
    if (l.replaced or !types.made_by(l.ty, &.{ "List(", "RawList(" })) return null;
    _ = b;
    return if (l.ty.data.struct_.fields.items[f.index].name == "items") l else null;
}

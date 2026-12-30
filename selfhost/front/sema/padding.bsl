//*
带填充的结构体当字节看（S127）：mem.as_bytes(&header) 拿去算校验和、写文件、比较时，为了对齐空出来的那几个字节也在里面——从来没人写过，
每次跑都可能不一样。调试版常常碰巧是 0，发布版才显出来（2026-12-29 写一个键值存储时踩的：重新打开，好记录全被当成坏的丢了）。
只说看得准的：给出去是只读的——as_bytes 收的是 *const T、[]const T，或者结果交给要 []const u8 的地方；读进来的
（f.read_exact(mem.as_bytes(&h))）不说。按 GPU 的规则排的（@layout(.std430)）不说：那几个字节本来就是给对齐的，没人看。
*//
import std.core.fmt;
import basalt.platform.target as platform;
import .hir;
import .types;

/// 结构体里空着的一段：在哪个字段前面（end：最后，凑整个结构体的对齐）、几个字节
const Hole = struct { owner: *Type, field: usize, size: u64, end: bool = false };

fn hole_in(lay: *const platform.Layout, t: *Type) ?Hole {
    if (t.data is .array r) return hole_in(lay, r.elem);
    const s = if (t.data is .struct_ x) x else return null;
    if (s.gpu != 0 or s.backing != null or s.fields.items.len == 0) return null;
    var off: u64 = 0;
    for f, i in s.fields.items, [0..) {
        const at = types.field_offset(lay, s, i);
        if (at > off) return .{ .owner = t, .field = i, .size = at - off };
        if (hole_in(lay, f.ty)) |h| return h;
        off = at + types.type_size(lay, f.ty);
    }
    const all = types.type_size(lay, t);
    return if (all > off) Hole{ .owner = t, .field = s.fields.items.len - 1, .size = all - off, .end = true } else null;
}

// e（可以又切了一段：mem.as_bytes(&h)[4..]）是不是 std.core.mem 的 as_bytes：它的实参
fn seen_as_bytes(b: *Body, e0: *hir.Expr) ?*hir.Expr {
    var e = e0;
    while (e.data is .slice x) e = x.base;
    const c = if (e.data is .call x) x else return null;
    const f = c.callee;
    if (f.decl.name != "as_bytes" or c.args.len != 1 or b.x.c.w.mods[f.unit].src().prefix != "std.core.mem")
        return null;
    return c.args[0];
}

/// 刚查完的调用：收的是只读的（*const T），给出来的只能是读
pub fn check_call(b: *Body, call: *hir.Expr) void {
    const p = seen_as_bytes(b, call) ?? return;
    const read_only = switch (p.ty.data) { .pointer => |x| x.is_const, .slice => |x| x.is_const, else => false };
    if (read_only) warn(b, p);
}

/// 能改的那种交给了要 []const u8 的地方
pub fn check_given(b: *Body, e: *hir.Expr) void {
    warn(b, seen_as_bytes(b, e) ?? return);
}

fn warn(b: *Body, p: *hir.Expr) void {
    const t = switch (p.ty.data) { .pointer => |x| x.elem, .slice => |x| x.elem, else => return };
    const h = hole_in(&b.tt().layout, t) ?? return;
    const f = &h.owner.data.struct_.fields.items[h.field];
    const where = if (h.end) fmt.alloc_print(b.al(), $"after '{f.name}'")
        else fmt.alloc_print(b.al(), $"before '{f.name}'");
    const word = if (h.size == 1) "a byte of padding" else fmt.alloc_print(b.al(), $"{h.size} bytes of padding");
    b.x.c.warn(
        "S127", p.span,
        fmt.alloc_print(
            b.al(),
            $"{tname(b, h.owner)} has {word} {where}, which nothing ever writes: what's in them differs from run to run, and a checksum, a file or a comparison takes them in"
        )
    );
    const size: []const u8 = switch (h.size) {
        1 => "u8 = 0",
        2 => "u16 = 0",
        4 => "u32 = 0",
        else => fmt.alloc_print(b.al(), $"[{h.size}]u8 = #zero([{h.size}]u8)")
    };
    if (h.owner.data.struct_.structural()) return; // 元组、没写类型的结构：没有声明可指
    const at = Span{ .unit = h.owner.data.struct_.named.unit, .begin = f.span.begin, .end = f.span.end };
    b.x.c.note(
        at, fmt.alloc_print(b.al(), $"give them a name: 'pad: {size}' {if (h.end) "after" else "before"} this field")
    );
}

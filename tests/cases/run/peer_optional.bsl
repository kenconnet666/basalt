// 两边是 ?[]u8 和 ?[]const u8（指针一样）：里面的只差 const，合成要求宽的那种
// #output: 3 7 3 lit
// #output: ab lit 3 true V{ .text = "yz" }
import std.io;
const V = union(enum) { none, int: i32, text: []const u8 };
fn m(k: bool, p: *i32) ?*i32 { return if (k) p else null; }
fn cm(k: bool, p: *const i32) ?*const i32 { return if (k) p else null; }
fn own(k: bool, s: []u8) ?[]u8 { return if (k) s else null; }
fn borrow(k: bool) ?[]const u8 { return if (k) "lit" else null; }
fn pass(v: V) V {
    return switch (v) { .text => |t| .{ .text = t[1..] }, else => v };
}
pub fn main() void {
    var buf = [_]u8{ 'a', 'b' };
    var n: i32 = 3;
    const k = #black_box(true);
    const a = if (k) own(true, &buf) else borrow(true);
    const b = if (!k) own(true, &buf) else borrow(true);
    const c = if (k) m(true, &n) else cm(true, &n);
    const d = if (k) m(false, &n) else cm(true, &n);
    // ?? 连着写，两边只差 const（2026-12-28）
    const seven: i32 = 7;
    const e: ?*const i32 = null;
    const f = e ?? m(true, &n) ?? return;
    const g = e ?? m(false, &n) ?? &seven;
    const h = m(true, &n) ?? &seven;
    const i = own(false, &buf) ?? borrow(true) ?? "none";
    io.println($"{f.*} {g.*} {h.*} {i}");
    io.println($"{a ?? "-"} {b ?? "-"} {if (c) |x| x.* else 0} {d == null} {pass(.{ .text = "xyz" }):?}");
}

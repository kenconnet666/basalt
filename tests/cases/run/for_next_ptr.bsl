// #output: c3 b2 a1 | same 2:30 1:20 0:10
// 倒着走拿指针：for *x in xs.reversed()，不拷元素（2026-12-30）
import std.io;

const Row = struct { name: []const u8, n: u32, rest: [200]u8 = undefined };

pub fn main() void {
    const rows = [_]Row{ .{ .name = "a", .n = 1 }, .{ .name = "b", .n = 2 }, .{ .name = "c", .n = 3 } };
    for *r in rows.reversed() { io.print($"{r.name}{r.n} "); }
    var same = true;
    var at: usize = rows.len;
    for *r in rows[0..].reversed() {
        at -= 1;
        same = same and r == &rows[at];
    }
    io.print($"| {if (same) "same" else "copied"}");
    const xs = [_]u32{ 10, 20, 30 };
    for *x, i in xs.reversed(), [0 as usize ..) { io.print($" {2 - i}:{x.*}"); }
    io.println("");
}

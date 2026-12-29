// .{ … } 直接当接收者：同一种类型的一串照数组看；每条路都返回错误的 lambda 接在 ?? 后面；fmt.scan
// #output: x-b abc
// #output: [1, 2, 3]
// #output: 6 -1 -1
// #output: 10 7 / 2026 12 28 / null
import std.core.fmt;
import std.core.mem;
import std.io;
import std.heap;

fn pick(n: i32) !i32 {
    var said: usize = 0;
    const fail = |what: []const u8| => {
        said += what.len;
        return error.bad;
    };
    const v: ?i32 = if (n > 0) n else null;
    const got = v ?? try fail("not above zero");
    if (got > 10) return fail("too big");
    return got * 2;
}

pub fn main() void {
    const a = heap.gpa();
    const s: []const u8 = "x";
    const t = .{ s, "b" }.join(a, "-");
    defer mem.free(a, t);
    const w = [_][]const u8{ "ab", "c" }.concat(a);
    defer mem.free(a, w);
    io.print($"{t} {w}\n");
    const xs = [_]i32{ 1, 2 };
    const all = .{ xs[0..], xs[1..], &[_]i32{3} }.concat(a);
    defer mem.free(a, all);
    io.print($"{[_]i32{ all[0], all[1], all[3] }:?}\n");
    io.print($"{pick(3) catch -1} {pick(0) catch -1} {pick(11) catch -1}\n");
    const h = fmt.scan("@@ -{usize},{usize} @@", "@@ -10,7 @@").!;
    const d = fmt.scan("{year: u16}-{month: u8}-{day: u8}", "2026-12-28").!;
    io.print($"{h.0} {h.1} / {d.year} {d.month} {d.day} / {fmt.scan("{u8}", "300"):?}\n");
}

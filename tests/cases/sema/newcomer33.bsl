// 生成器、列表推导、几个名字一起赋值、切成几段、哈希表的键、没有话的 println：说清这里怎么写
import std.io;
import std.core.collections.{HashMap};

const Pos = struct { x: i32, y: i32 }; // 当键：要 @derive(.eq, .hash)
const rows = [_][]const u8{ "S..", ".#E" };

fn numbers(n: usize) void {
    for i in [0..n) { yield i; } // #error(P001): there's no 'yield': values given one at a time come from a struct with 'pub fn next(self: *Self) ?T'
}

fn swap(p: *Pos) void {
    p.x, p.y = p.y, p.x; // #error(P001): several names are set at once in braces: '.{ a, b } = .{ b, a };'
}

fn places(xs: []const i32) void {
    for row, y in rows { _ = .{ row, y }; } // #error(S010): an index comes from a second sequence, 'for x, i in xs, [0..)'
    for part in xs.chunks(3) { _ = part; } // #error(S012): it's a function of std.core.seq: 'seq.chunks(xs, 3)'
    io.println(); // #error(S010): with nothing to say it's 'println("")'
}

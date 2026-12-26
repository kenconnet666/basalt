// a ++ b：编译期拼字符串和数组（syntax.md 第 8 节）：两边都要编译期就知道，结果是常量（运行时拼用 fmt / List）
// #output: hello, world! 17
// #output: 1 2 3 4 5 (5)
// #output: thin 1,thick 4,round 2 / 3 2 0
import std.io;

const greeting = "hello, " ++ "world";
const banner = greeting ++ "!";
const lows = [_]u32{ 1, 2 };
const all = lows ++ [_]u32{ 3, 4, 5 };

// 编译期跑出来的切片（[]const T）也行：结果是切片，指着只读数据
const Rule = struct { name: []const u8, n: u32 };
fn rules(comptime wide: bool) []const Rule {
    return if (wide) &.{ .{ .name = "thin", .n = 1 }, .{ .name = "thick", .n = 4 } }
        else &.{.{ .name = "round", .n = 2 }};
}
const base: []const Rule = comptime rules(true);
const more = base ++ comptime rules(false);
const mixed = base[0..1] ++ [_]Rule{.{ .name = "x", .n = 0 }}; // 切片接数组
const none: []const Rule = &.{};

pub fn main() void {
    io.println($"{banner} {banner.len + 4}");
    for x in all { io.print($"{x} "); }
    io.println($"({all.len})");
    for r, i in more, [0..) { io.print($"{if (i != 0) "," else ""}{r.name} {r.n}"); }
    io.println($" / {(more).len} {mixed.len} {(none ++ none).len}");
}

// @derive(.order) 收带标签的联合（先比是哪一支）、可空的（没有值的在前）、文字和切片（字典序）、就地写的结构体和元组
import std.core.collections.{List};
import std.core.mem;
import std.core.random.{Random};
import std.io;

const Level = enum { low, high };

@derive(.eq, .order)
const Value = union(enum) {
    none,
    flag: bool,
    number: f64,
    text: []const u8,
    at: struct { x: i32, y: i32 },
    pair: .{ Level, u8 }
};

@derive(.eq, .order)
const Person = struct { last: []const u8, first: ?[]const u8 = null, scores: []const u32 = &.{}, tags: []const []const u8 = &.{} };

@derive(.order) // 枚举要写明了才有先后，照成员的数
const Severity = enum { debug, info, warn = 10, fatal = 5 };

// 照 < 排出来的正好是 xs 的先后；两两比也对：小的在前、不会两头都小
fn in_order(xs: []const $T) bool {
    for *a, i in xs, [0..) {
        for *b, j in xs, [0..) {
            if ((a.* < b.*) != (i < j) or (a.* == b.*) != (i == j) or (a.* >= b.*) != (i >= j)) return false;
        }
    }
    return true;
}

pub fn main() void {
    const values = [_]Value{
        .none, .{ .flag = false }, .{ .flag = true }, .{ .number = -1.5 }, .{ .number = 2 }, .{ .text = "" }, .{ .text = "Z" },
        .{ .text = "a" }, .{ .text = "ab" }, .{ .at = .{ .x = 1, .y = 9 } }, .{ .at = .{ .x = 2, .y = 0 } },
        .{ .pair = .{ .low, 9 } }, .{ .pair = .{ .high, 0 } }
    };
    io.println($"{in_order(&values)}"); // #output: true

    const people = [_]Person{
        .{ .last = "Li" }, .{ .last = "Li", .first = "" }, .{ .last = "Li", .first = "An" },
        .{ .last = "Li", .first = "An", .scores = &.{1} }, .{ .last = "Li", .first = "An", .scores = &.{ 1, 0 } },
        .{ .last = "Li", .first = "An", .scores = &.{2} }, .{ .last = "Li", .first = "An", .scores = &.{2}, .tags = &.{"a"} },
        .{ .last = "Li", .first = "An", .scores = &.{2}, .tags = &.{ "a", "b" } }, .{ .last = "Wang" }
    };
    io.println($"{in_order(&people)}"); // #output: true

    var mixed = List(Value).init(mem.c_allocator());
    defer mixed.deinit();
    mixed.append_slice(&values);
    var r = Random.init(7);
    r.shuffle(mixed.items);
    mixed.items.sort(); // 排序、最大、最小都用得上
    io.println($"{mixed.items.eql(&values)} {mixed.items.max().! == values[^1]}"); // #output: true true
    io.println($"{"abc".precedes("abd")} {(&[_]u32{ 1, 2 }).precedes(&.{ 1, 2 })} {(&[_]Level{.low}).precedes(&.{.high})}"); // #output: true false true
    const least: Severity = .info;
    io.println($"{in_order(&[_]Severity{ .debug, .info, .fatal, .warn })} {Severity.debug < least} {Severity.warn >= least}"); // #output: true true true
}

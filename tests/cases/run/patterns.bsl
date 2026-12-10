// switch 的守卫和解构、字符串 switch、块的值（syntax.md 第 7、11 节）
// #output: square small big rect none
// #output: inner 3 4 z 9
// #output: run run build ? 
// #output: sum 21 swapped 2 1
// #output: block 30 neg -1
// #output: guard 1 2 3
// #release
import std.io;

const Vec2 = struct { x: i32, y: i32 };
const Shape = union(enum) {
    circle: i32,
    rect: Vec2,
    none,
};
const Pair = struct { a: Vec2, z: i32 };

fn label(s: Shape) []const u8 {
    return switch (s) {
        .circle => |r| if (r > 10) "big" else "small",
        .rect => |.{ .x, .y }| where (x == y) "square",
        .rect => "rect",
        .none => "none",
    };
}

fn command(cmd: []const u8) []const u8 {
    return switch (cmd) {
        "run", "r" => "run",
        "build" => "build",
        else => "?",
    };
}

fn classify(n: i32) u8 {
    switch (n) {
        0...9 => {},
        else => {},
    }
    return switch (n) {
        else => 0,
    };
}

fn guard_order(n: u32) u32 {
    return switch (n) {
        1...9 => where (n < 2) 1,
        1...9 => where (n < 5) 2,
        else => 3,
    };
}

pub fn main() void {
    const shapes: [5]Shape = .{ Shape{ .rect = .{ .x = 2, .y = 2 } }, Shape{ .circle = 3 }, Shape{ .circle = 30 }, Shape{ .rect = .{ .x = 1, .y = 5 } }, .none };
    for (shapes, 0..) |s, i| {
        if (i > 0) io.print(" ");
        io.print(label(s));
    }
    io.println("");
    const p = Pair{ .a = .{ .x = 3, .y = 4 }, .z = 9 };
    const maybe: ?Pair = p;
    if (maybe) |.{ .a = .{ .x, .y = height }, .z }| io.println($"inner {x} {height} z {z}");
    io.println($"run {command("r")} {command("build")} {command("x")} ");
    const pts: [3]Vec2 = .{ .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 }, .{ .x = 5, .y = 6 } };
    var sum: i32 = 0;
    for (pts) |.{ .x, .y }| sum += x + y;
    const sw = Vec2{ .x = 1, .y = 2 };
    const swapped = switch (Shape{ .rect = sw }) {
        .rect => |.{ .x = first, .y = second }| Vec2{ .x = second, .y = first },
        else => sw,
    };
    io.println($"sum {sum} swapped {swapped.x} {swapped.y}");
    const total = blk: {
        var t: i32 = 0;
        for (pts) |pt| t += pt.x * 2;
        break :blk t + 12;
    };
    const neg: i32 = sign: {
        if (total < 0) break :sign 1;
        break :sign -1;
    };
    io.println($"block {total} neg {neg}");
    io.println($"guard {guard_order(1)} {guard_order(3)} {guard_order(7)}");
    _ = classify(1);
}

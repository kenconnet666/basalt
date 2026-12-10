// 捕获（syntax.md 第 3、7、10、11 节）：switch 的 |*x| 改载荷、|.{ .x, .y }| 解构；for 的几个序列一起、|*x| 改元素；errdefer |e|；
// 模式（解构、捕获、lambda 和尾随块的参数同一套）：元组按位置、结构体按名字、能套
// #output: 12 25
// #output: 1:10 2:20 3:30
// #output: 2 4 6
// #output: cleanup after bad
// #output: failed: bad
// #output: patterns: 1=2 3=4 5:3 | 4x5 at (1,2) | 7 9 | 11 | 3-4
// #batch: 4
import std.io;

const Vec2 = struct { x: i32, y: i32 };
const Shape = union(enum) { circle: i32, rect: Vec2, none };

fn grow(s: *Shape) void {
    switch (s.*) {
        .circle => |*r| r.* *= 2,
        .rect => |*v| v.x += 1,
        .none => {},
    }
}

fn area(s: Shape) i32 {
    return switch (s) {
        .circle => |r| r * 2,
        .rect => |.{ .x, .y = h }| x * h,
        .none => 0,
    };
}

const Bad = error{bad};

const Rect = struct { pos: Vec2, w: i32, h: i32 };

fn find(xs: []const Vec2, x: i32) ?Vec2 {
    for (xs) |v| {
        if (v.x == x) return v;
    }
    return null;
}

fn apply(v: Vec2, f: Fn(Vec2) i32) i32 {
    return f(v);
}

inline fn each_pair(xs: []const Vec2, body: Fn(Vec2) void) void {
    for (xs) |v| body(v);
}

fn work(fail: bool) Bad!void {
    errdefer |e| {
        if (e == error.bad) io.println("cleanup after bad");
    }
    if (fail) return error.bad;
}

pub fn main() void {
    var c = Shape{ .circle = 3 };
    grow(&c);
    var r = Shape{ .rect = .{ .x = 4, .y = 5 } };
    grow(&r);
    io.println($"{area(c)} {area(r)}");

    const ids = [_]u32{ 1, 2, 3 };
    const vals = [_]u32{ 10, 20, 30 };
    for (ids, vals, 0..) |id, v, i| {
        if (i > 0) io.print(" ");
        io.print($"{id}:{v}");
    }
    io.println("");
    var nums = [_]i32{ 1, 2, 3 };
    for (nums) |*n| n.* *= 2;
    for (nums, 0..) |n, i| {
        if (i > 0) io.print(" ");
        io.print($"{n}");
    }
    io.println("");

    work(false) catch {};
    work(true) catch |e| {
        if (e == error.bad) io.println("failed: bad");
    };

    io.print("patterns:");
    const kvs = [_]Vec2{ .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 } };
    for (kvs) |.{ .x = k, .y = v }| io.print($" {k}={v}");
    const .{ n, .{ .x = nx, .y = _ } } = .{ 5 as i32, kvs[1] }; // 元组里套结构体
    io.print($" {n}:{nx}");
    const rect = Rect{ .pos = .{ .x = 1, .y = 2 }, .w = 4, .h = 5 };
    const .{ .pos = .{ .x, .y }, .w, .h = height } = rect;
    io.print($" | {w}x{height} at ({x},{y})");
    const pts = [_]Vec2{ .{ .x = 7, .y = 9 }, .{ .x = 3, .y = 4 } };
    if (find(&pts, 7)) |.{ .x = px, .y = py }| io.print($" | {px} {py}");
    io.print($" | {apply(pts[1], |.{ .x = a, .y = b }| a + b + 4)}");
    each_pair(pts[1..]) |.{ .x = a, .y = b }| {
        io.print($" | {a}-{b}");
    }
    io.println("");
}

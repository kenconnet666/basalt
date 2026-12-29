// power assert（syntax.md 的测试一节）：#expect 失败时，条件里能打出来的子表达式按算的先后打出值（值只算一次）；
// and 的右边只在左边成立时才算，不提前存
// 按内容比的（可空、结构体、数组、元组、.eql）写两边的值，枚举、联合的标签写名字，x != null 写 x 是什么（2026-12-28）
// #test
// #exit: 1
// #output: #expect(total == price * (qty as f64)) failed: left 36, right 37.5 (==)
// #output:   price = 12.5
// #output:   qty = 3
// #output:   qty as f64 = 3
// #output: #expect(twice(a + 1) - 3 < a and name.len == 3) failed
// #output:   twice(a + 1) - 3 < a = false
// #output: #expect(str.starts_with(s, "xy")) failed
// #output:   s = "hello"
// #output: #expect(half(3) == 2) failed
// #output:   left = null
// #output:   right = 2
// #output: #expect(half(4) == null) failed
// #output:   half(4) = 2
// #output: #expect(p == Point{ .x = 1, .y = 3 }) failed
// #output:   left = Point{ .x = 1, .y = 2 }
// #output:   right = Point{ .x = 1, .y = 3 }
// #output: #expect(xs[0..].eql(ys)) failed
// #output:   xs[0..] = [1, 2]
// #output:   ys = [1, 4]
// #output: #expect(.{ xs[1], "a" } == .{ 2, "b" }) failed
// #output:   left = .{ 2, "a" }
// #output:   right = .{ 2, "b" }
// #output: #expect(c == .green) failed
// #output:   left = .red
// #output:   right = .green
// #output: #expect(s is .rect) failed
// #output:   s = Shape{ .circle = 3 }
// #output: 0 passed, 10 failed
import std.core.str;

fn twice(x: i32) i32 {
    return x * 2;
}

test "两边和里面的值" {
    const price: f64 = 12.5;
    const qty: i32 = 3;
    const total: f64 = 36;
    try #expect(total == price * (qty as f64));
}

test "and 的左边" {
    const a: i32 = 4;
    const name: []const u8 = "abc";
    try #expect(twice(a + 1) - 3 < a and name.len == 3);
}

test "不是比较" {
    const s: []const u8 = "hello";
    try #expect(str.starts_with(s, "xy"));
}

@derive(.eq)
const Point = struct { x: i32, y: i32 };
const Color = enum { red, green };
const Shape = union(enum) { circle: i32, rect: Point };

fn half(x: i32) ?i32 {
    return if (x % 2 == 0) x / 2 else null;
}

test "可空的" {
    try #expect(half(3) == 2);
}

test "该是 null 的" {
    try #expect(half(4) == null);
}

test "结构体" {
    const p = Point{ .x = 1, .y = 2 };
    try #expect(p == Point{ .x = 1, .y = 3 });
}

test "切片" {
    const xs = [_]i32{ 1, 2 };
    const ys: []const i32 = &.{ 1, 4 };
    try #expect(xs[0..].eql(ys));
}

test "元组" {
    const xs = [_]i32{ 1, 2 };
    try #expect(.{ xs[1], "a" } == .{ 2, "b" });
}

test "枚举" {
    const c: Color = .red;
    try #expect(c == .green);
}

test "联合的标签" {
    const s = Shape{ .circle = 3 };
    try #expect(s is .rect);
}

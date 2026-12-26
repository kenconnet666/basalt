// 数组按内容比（== / !=，同元组、字符串），能当 HashMap、Set 的键；大的、带地址的、临时的、元素是结构体和字符串的都行
// #output: true false true
// #output: big true false
// #output: calls 2 true
// #output: words true false
// #output: nested true false
// #output: hash true true false
// #output: keys true false 7 true
// #output: field true
import std.core.collections.{HashMap, Set};
import std.heap;
import std.io;

@derive(.eq, .hash)
const Point = struct { x: i32, y: i32 };
const Grid = struct { cells: [3]u8, name: []const u8 };

var calls: u32 = 0;

fn made(k: i32) [3]i32 {
    calls += 1;
    return .{ k, k + 1, k + 2 };
}

pub fn main() void {
    const a = heap.gpa();
    const x = [3]i32{ 1, 2, 3 };
    var y = x;
    const same = x == y;
    y[1] = 9;
    io.println($"{same} {x == y} {x != y}");

    var big: [100]u16 = undefined;
    for *v, i in &big, [0 as u16..) { v.* = i; }
    var other = big;
    const first = big == other;
    other[99] = 0;
    io.println($"big {first} {big == other}");

    io.println($"calls {if (made(1) == made(1)) calls else 0} {x == made(1)}"); // 两边各算一次
    const words = [2][]const u8{ "ab", "cd" };
    io.println($"words {words == .{ "ab", "cd" }} {words == .{ "ab", "ce" }}");
    const p = [2][2]Point{ .{ .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 } }, .{ .{ .x = 5, .y = 6 }, .{ .x = 7, .y = 8 } } };
    var q = p;
    const before = p == q;
    q[1][0].y = 0;
    io.println($"nested {before} {p == q}");
    io.println($"hash {#hash(x) == #hash([3]i32{ 1, 2, 3 })} {#hash(p) == #hash(p)} {#hash(p) == #hash(q)}");

    var seen = Set([3]i32){};
    defer seen.deinit(a);
    _ = seen.put(a, .{ 1, 2, 3 });
    var by = HashMap([2]Point, u32){};
    defer by.deinit(a);
    by.put(a, p[0], 7);
    io.println($"keys {seen.contains(.{ 1, 2, 3 })} {seen.contains(.{ 3, 2, 1 })} {by.get(p[0]).!} {by.get(p[1]) == null}");
    const g = Grid{ .cells = .{ 1, 2, 3 }, .name = "g" };
    io.println($"field {g.cells == [3]u8{ 1, 2, 3 }}");
}

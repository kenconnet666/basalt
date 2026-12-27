// 格式里算出来的宽度、精度：{s:<{w}}、{x:>{w}.{digits}}（syntax.md 第 17 节）；mem.new、xs.dupe(a)
// #output: |apple     |    3|     1.250|ap|
// #output: |watermelon|   12|    30.000|wa|
// #output: |fig       |  100|     0.333|fi|
// #output: [===================]
// #output: 0000ff          5 {x} a{{{{
// #output:     x     .
// #output: 7 [1, 2, 3]
import std.core.fmt;
import std.core.mem;
import std.heap;
import std.io;

const Row = struct { name: []const u8, count: u32, price: f64 };
const Node = struct { key: u32, next: ?*Node = null };

pub fn main() void {
    const a = heap.gpa();
    const rows = [_]Row{ .{ .name = "apple", .count = 3, .price = 1.25 }, .{ .name = "watermelon", .count = 12, .price = 30 }, .{ .name = "fig", .count = 100, .price = 0.333333 } };
    var w: usize = 0;
    for r in rows { w = #max(w, r.name.len); }
    const digits: u32 = 3;
    for r in rows { io.println($"|{r.name:<{w}}|{r.count:>{w / 2}}|{r.price:>{w}.{digits}}|{r.name:.{2}}|"); }
    io.println($"[{"":=<{w + 9}}]");
    io.println($"{255:0{6}x} {5:{w}} {{x}} {"a":{<5}");
    const s = fmt.alloc_print(a, $"{"x":^{w}}.");
    defer mem.free(a, s);
    io.println(s);

    const n = mem.new(a, Node{ .key = 7 });
    defer mem.destroy(a, n);
    const xs = ([_]u32{ 1, 2, 3 }).dupe(a);
    defer mem.free(a, xs);
    io.println($"{n.key} {xs:?}");
}

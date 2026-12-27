// 交给别的线程、任务、协程跑的函数：元组里的每一项照那个函数的参数定类型（@like(F)），枚举、联合、小整数不用另写类型
// #not: wasm32（wasm32-wasip1 没有线程）
// #output: 24 x
// #output: 7
// #output: up 3
import std.core.co;
import std.heap;
import std.io;
import std.thread;
import std.thread.tasks;

const Shape = union(enum) { circle: f32, square: f32 };
const Way = enum { up, down };

fn area(s: Shape, k: f64, name: []const u8) f64 {
    io.println($"{k * (switch (s) { .circle => |r| 3 * r * r, .square => |x| x * x }) as f64} {name}");
    return k;
}

fn low(x: u8, y: u16) u32 {
    return x as u32 + y;
}

fn go(w: Way, n: u8) void {
    io.println($"{w} {n}");
}

pub fn main() !void {
    const a = heap.gpa();
    var t = try thread.spawn(a, .{}, area, .{ .{ .circle = 2 }, 2, "x" });
    _ = t.join();
    const pool = try tasks.Pool.init(a, .{ .threads = 2 });
    defer pool.deinit();
    try tasks.group(pool, |g| => {
        const f = try g.spawn(low, .{ 3, 4 });
        io.println($"{f.wait()}");
    });
    var c = try co.spawn(.{}, go, .{ .up, 3 });
    c.resume();
    c.deinit();
}

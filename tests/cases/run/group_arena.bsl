// io.Group 拿 Arena 当分配器：任务在别的线程上做完，那一块内存仍由起任务的这边放，不会两个线程同时动一个 Arena
// （2026-12-31：macOS 的 CI 抓到 process.run(io, arena, …) 偶尔停下；原来在干活的线程上放）
// #not: wasm32
// #output: 2000 2000
import std.core.mem;
import std.io;

fn count(n: *u32, by: u32) void {
    for _ in [0 as u32 .. by) { _ = #atomic_rmw(n, .add, 1, .relaxed); }
}

fn all(fs: io.Io) !u32 {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var n: u32 = 0;
    var g = io.Group.init(fs, a);
    defer g.deinit();
    for i in [0 as u32 .. 400) {
        try g.spawn(count, .{ &n, 5 });
        const more = mem.alloc(a, u8, 64 + i % 64); // 这边同时也在要
        more[0] = 1;
        mem.free(a, more);
    }
    try g.join();
    return n;
}

pub fn main() !void {
    const threads = try all(io.blocking());
    const fibers = try io.run(|fs| => all(fs));
    io.println($"{threads} {fibers}");
}

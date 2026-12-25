// 给 basalt profile 看的（debug.py）：主线程多半在 mix 里转，另一个起了名字的线程在 stir 里转，中间歇一会儿
import std.io;
import std.core.mem;
import std.core.time;
import std.thread;

@inline(.never)
fn mix(n: u64) u64 {
    var x = n;
    for _ in [0..20_000) { x = (x ^ (x >> 7)) *% 0x9e37_79b9_7f4a_7c15; }
    return x;
}

@inline(.never)
fn stir(n: u64) u64 {
    var x = n;
    for _ in [0..20_000) { x = (x +% (x << 3)) ^ 0x2545_f491_4f6c_dd1d; }
    return x;
}

fn spin(f: *fn (u64) u64, ms: u64) u64 {
    const start = time.Instant.now();
    var x: u64 = 1;
    while (start.elapsed().ms() < ms) x = f(x);
    return x;
}

fn work(out: *u64) void {
    out.* = spin(stir, 300);
}

pub fn main() !void {
    var other: u64 = 0;
    var t = try thread.spawn(mem.c_allocator(), .{ .name = "stirrer" }, work, .{&other});
    var x = spin(mix, 300);
    t.join();
    thread.sleep(time.Duration.from_ms(200));
    x ^= spin(mix, 200);
    io.println($"done {(x ^ other) != 0}");
}

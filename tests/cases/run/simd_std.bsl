// std.core.simd（std.md 第 4 节）：#cpu_supports（默认目标 x86-64-v3，avx2 一定有）、非规格化浮点清零（MXCSR 按线程）、
// 默认的向量宽度、传 NaN 的 minimum / maximum（#min 取不是 NaN 的那个）；#black_box 让优化器看不见值；
// simd.each / each_mut：按 8 个一批、尾部一个一个，块贴两遍（向量的、一个分量的）
// #only: x86_64（x86 的特性名、MXCSR）
// #not: android（期望照默认档 x86-64-v3 写的；安卓 x86_64 是 v2）
// #output: cpu true true true
// #output: lanes 8 4 32
// #output: denormal before true flushed true after true
// #output: thread option flushed true default false
// #output: nan true true 1 -0
// #output: each 2 5 8 32 35 | 0 1 4 9 100 | sum 55 batches 2 tail 3
// #release
import std.io;
import std.core.simd;
import std.core.mem;
import std.thread;
import std.core.math;

fn ftz_now() bool {
    return simd.flush_denormals();
}

pub fn main() void {
    const v4 = simd.has("x86-64-v3");
    io.println($"cpu {simd.has("sse2")} {simd.has("avx2")} {v4}");
    io.println($"lanes {simd.lanes(f32)} {simd.lanes(f64)} {simd.lanes(u8)}");

    // 编译器以为浮点环境是默认的：常量、x * 1.0 编译时就折掉了，不经 MXCSR；#black_box 让每次都真乘一遍
    const tiny: f32 = 1e-40; // 非规格化的
    const keep = #black_box(tiny) * #black_box(1.0 as f32) != 0;
    simd.set_flush_denormals(true);
    const gone = #black_box(tiny) * #black_box(1.0 as f32) == 0 and simd.flush_denormals();
    simd.set_flush_denormals(false);
    const back = #black_box(tiny) * #black_box(1.0 as f32) != 0 and !simd.flush_denormals();
    io.println($"denormal before {keep} flushed {gone} after {back}");
    // MXCSR 按线程、不继承：thread.spawn 的选项里开（主线程这时没开）
    simd.set_flush_denormals(true);
    var t1 = thread.spawn(mem.c_allocator(), .{ .flush_denormals = true }, ftz_now, .{}) catch return;
    const with_opt = t1.join();
    var t2 = thread.spawn(mem.c_allocator(), .{}, ftz_now, .{}) catch return;
    const without = t2.join();
    simd.set_flush_denormals(false);
    io.println($"thread option flushed {with_opt} default {without}");

    const nan = math.nan;
    const m1 = simd.minimum(nan, 1.0);
    const m2 = simd.maximum(1.0, nan);
    io.println($"nan {m1 != m1} {m2 != m2} {#min(nan, 1.0)} {simd.minimum(-0.0 as f64, 0.0)}");

    // each：y = x * a + y，19 个（两批 8 个、尾部 3 个）；each_mut：就地平方；块里用 #reduce_add 按批加起来
    var xs: [19]f32 = undefined;
    var ys: [19]f32 = undefined;
    for i in [0..19) {
        xs[i] = i as f32;
        ys[i] = 2;
    }
    const a: f32 = 3;
    simd.each(8, xs[0..], ys[0..], |x, y| => {
        y.* = x.* * a + y.*;
    });
    var sq: [11]i32 = undefined;
    for i in [0..11) { sq[i] = i as i32; }
    sq[10] = 10;
    var sum: i32 = 0;
    var batches: u32 = 0;
    var tail: u32 = 0;
    simd.each_mut(4, sq[0..], |y| => {
        sum += #reduce_add(y.*);
        if (#TypeOf(y.*) == #Vector(4, i32)) batches += 1 else tail += 1;
        y.* = y.* * y.*;
    });
    io.println($"each {ys[0]} {ys[1]} {ys[2]} {ys[10]} {ys[11]} | {sq[0]} {sq[1]} {sq[2]} {sq[3]} {sq[10]} | sum {sum} batches {batches} tail {tail}");
}

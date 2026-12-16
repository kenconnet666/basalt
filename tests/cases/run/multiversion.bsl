// 函数多版本（syntax.md 第 6.2 节）：@target(.{ "avx512f" }) 编出带 avx512f 的和默认的两个版本，第一次调时按这台机器挑；
// 显式传入当前版本的 #lanes(f32)，回调不依赖调用者的目标特性。
// #only: x86_64（版本按 x86 的 #cpu_supports 挑）
// #output: sum 136
// #output: picked the version this machine supports
// #output: callback receives version width
// #release
import std.io;

@target(.{ "avx512f" })
fn lanes_here() usize {
    return #lanes(f32);
}

fn with_lanes(n: usize, body: Fn(usize) void) void {
    body(n);
}

@target(.{ "avx512f" })
fn lanes_callback() usize {
    var n: usize = 0;
    with_lanes(#lanes(f32), |k| => {
        n = k;
    });
    return n;
}

// 一次读一个向量寄存器那么多：版本不同，向量的宽度不同
@target(.{ "avx512f" })
fn sum(xs: []const f32) f32 {
    const n = #lanes(f32);
    var acc = #splat(#Vector(n, f32), 0.0);
    var i: usize = 0;
    while (i + n <= xs.len) : (i += n) acc += #load(#Vector(n, f32), xs[i..]);
    var total = #reduce_add(acc);
    while (i < xs.len) : (i += 1) total += xs[i];
    return total;
}

pub fn main() void {
    var xs: [16]f32 = undefined;
    for i in [0..16) { xs[i] = (i + 1) as f32; }
    io.println($"sum {sum(&xs)}");
    const want: usize = if (#cpu_supports("avx512f")) 16 else #lanes(f32); // 默认版本照目标的基线（安卓 x86_64 的 v2 是 4 个）
    if (lanes_here() == want) io.println("picked the version this machine supports");
    if (lanes_callback() == want) io.println("callback receives version width");
}

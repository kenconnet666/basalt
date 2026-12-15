// 函数多版本（syntax.md 第 6.2 节）：@target(.{ "avx512f" }) 编出带 avx512f 的和默认的两个版本，第一次调时按这台机器挑；
// #lanes(T) 在每个版本里按各自的宽度（AVX-512 是 16 个 f32，默认的 AVX2 是 8 个），贴进来的 inline fn（带尾随块调的）也按贴到的版本算；
// 不带尾随块调的 inline fn 是内联的普通函数、照它自己的目标（syntax.md 第 6.2 节）
// #only: x86_64（版本按 x86 的 #cpu_supports 挑）
// #output: sum 136
// #output: picked the version this machine supports
// #output: inline follows the version
// #release
import std.io;

@target(.{ "avx512f" })
fn lanes_here() usize {
    return #lanes(f32);
}

inline fn with_lanes(body: Fn(usize) void) void {
    body(#lanes(f32));
}

@target(.{ "avx512f" })
fn lanes_pasted() usize {
    var n: usize = 0;
    with_lanes() |k| {
        n = k;
    }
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
    for (0..16) |i| xs[i] = (i + 1) as f32;
    io.println($"sum {sum(&xs)}");
    const want: usize = if (#cpu_supports("avx512f")) 16 else #lanes(f32); // 默认版本照目标的基线（安卓 x86_64 的 v2 是 4 个）
    if (lanes_here() == want) io.println("picked the version this machine supports");
    if (lanes_pasted() == want) io.println("inline follows the version");
}

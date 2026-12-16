// aarch64 上的函数多版本（syntax.md 第 6.2 节）：@target(.{ "dotprod" }) 编一个带 dotprod 的版本和默认的，第一次调时按这台机器挑
// （Linux 读 AT_HWCAP、macOS 问 sysctl）；两个版本算出来一样
// #only: aarch64
// #output: sum 136 has neon true
import std.io;
import std.core.simd;

@target(.{"dotprod"})
fn sum(xs: []const u32) u32 {
    var s: u32 = 0;
    for x in xs { s += x; }
    return s;
}

pub fn main() void {
    var xs: [16]u32 = undefined;
    for *x, i in &xs, [0..) { x.* = (i + 1) as u32; }
    io.println($"sum {sum(&xs)} has neon {simd.has("neon")}");
}

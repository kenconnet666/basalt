// PGO（--pgo-gen / --pgo-use=，build.md 第 4.6 节）：release 档先插计数编、跑一遍写 profraw，再合并成 .profdata、按它编这一遍；
// 结果和不用数据时一样（数据只改分支的权重、冷热、内联），运行器另外查 merged.profdata 写出来了
// #pgo
// #output: sum 482355810718
import std.core.io;

fn step(x: u64) u64 {
    if (x % 16 == 0) return x / 2 + 7; // 十六个里走一次：数据里这支是冷的
    return x * 3 + 1;
}

pub fn main() void {
    var s: u64 = 0;
    var x: u64 = 1;
    for (0..1000000) |_| {
        x = step(x) % 1000003;
        s +%= x;
    }
    io.println($"sum {s}");
}

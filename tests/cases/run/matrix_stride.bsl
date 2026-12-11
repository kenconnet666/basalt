// 矩阵带步长的读写（syntax.md 第 6.3 节）：#load(M, xs, .{ .stride = n }) / #store(ys, m, .{ .stride = n })——一列 R 个连着、列和列隔 n 个分量。
// 从 5 行高的大缓冲（按列主序）里读 3×3 的子矩阵；往隔开的位置写；步长是运行时的值也行
// #output: sub 6 8 18 17
// #output: put 0 100 101 102 0 103 104 105 0 106
// #output: runtime 16 17 1
// #release
import std.core.io;

const M3 = #Matrix(3, 3, i32);
const M2 = #Matrix(2, 2, i32);

fn read_2x2(xs: []const i32, stride: usize) M2 {
    return #load(M2, xs, .{ .stride = stride });
}

pub fn main() void {
    // 一列 5 个的缓冲，从第 1 列第 1 行起的 3×3：sub[r, c] = big[6 + 5c + r]
    var big: [25]i32 = undefined;
    for (&big, 0..) |*x, i| x.* = i as i32;
    const sub = #load(M3, big[6..], .{ .stride = 5 });
    io.println($"sub {sub[0, 0]} {sub[2, 0]} {sub[2, 2]} {sub[1, 2]}");

    var out = #zero([12]i32);
    const vals: M3 = .{ 100, 101, 102, 103, 104, 105, 106, 107, 108 };
    #store(out[1..], vals, .{ .stride = 4 }); // 三列隔 4 个：1..3、5..7、9..11
    io.println($"put {out[0]} {out[1]} {out[2]} {out[3]} {out[4]} {out[5]} {out[6]} {out[7]} {out[8]} {out[9]}");

    const r = read_2x2(big[0..], 16); // 步长运行时才知道：第 0 列 0、1，第 1 列 16、17
    io.println($"runtime {r[0, 1]} {r[1, 1]} {r[1, 0]}");
}

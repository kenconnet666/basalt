// @vectorize(.independent)：循环里读写内存的指令标上同一个访问组，llvm.loop.parallel_accesses 指着它；
// 两层都写的，里面那层的两个组都有
import std.io;

@inline(.never)
fn one(ys: []f32, gap: usize, n: usize) void {
    @vectorize(.independent)
    for i in [0..n) { ys[gap + i] = ys[i] * 2; }
}

@inline(.never)
fn plain(ys: []f32, gap: usize, n: usize) void {
    @vectorize
    for i in [0..n) { ys[gap + i] = ys[i] * 2; }
}

@inline(.never)
fn nested(ys: []f32, gap: usize, w: usize, h: usize) void {
    @vectorize(.independent)
    for j in [0..h) {
        ys[gap + j] = 1;
        @vectorize(.independent)
        for i in [0..w) { ys[gap + h + j * w + i] = ys[j * w + i] * 2; }
    }
}

pub fn main() void {
    var ys = #zero([64]f32);
    for *y, i in ys, [0..) { y.* = i as f32; }
    one(&ys, 32, 32);
    plain(&ys, 32, 32);
    nested(&ys, 32, 4, 4);
    io.println(if (ys[63] == 62 and ys[36] == 0 and ys[32] == 1 and ys[51] == 30) "independent ok" else $"{ys[63]} {ys[36]} {ys[32]} {ys[51]}");
}

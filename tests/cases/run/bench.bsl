// basalt bench（build.md 第 3 节）：采样、统计、和基线比（std.core.diag.bench）。用例跑两遍：第一遍 --save=base，
// 第二遍 --baseline=base（和第一遍比）；时间每次不一样，只比不变的几段；返回了错误的基准算失败、别的照跑
// #bench
// #exit: 1
// #output: 排十六个数:
// #output:  samples ×
// #output: FAIL 会出错
// #output:   returned error.boom
// #output:   vs base:

fn sort(xs: []u32) void {
    for i in [1..xs.len) {
        var k = i;
        while (k > 0 and xs[k - 1] > xs[k]) : (k -= 1) {
            const t = xs[k];
            xs[k] = xs[k - 1];
            xs[k - 1] = t;
        }
    }
}

bench "排十六个数" {
    var xs = [_]u32{ 9, 3, 14, 1, 7, 12, 0, 5, 11, 2, 15, 8, 4, 13, 6, 10 };
    sort(#black_box(xs[0..]));
    _ = #black_box(xs[0]);
}

bench "会出错" {
    return error.boom;
}

pub fn main() void {}

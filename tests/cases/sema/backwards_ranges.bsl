// 两端写着数、反了的切片和区间：编译期就报（切片跑起来一定停；循环一圈也不走）
const xs = [_]u32{ 1, 2, 3, 4 };
const three = 3;

fn count(comptime n: usize) usize {
    var sum: usize = 0;
    for i in [1..n) { sum += i; } // n 是 0 的实例：空的，不报
    return sum;
}

pub fn main() void {
    const a = "abc"[2..1]; // #error(S007): this slice ends at 1, before it starts at 2
    const b = xs[three..1]; // #error(S007): this slice ends at 1, before it starts at 3
    const c = xs[2..2]; // 空的，可以
    for i in [10..0) { _ = i; } // #error(S007): a range counts up, so from 10 to 0 it's empty: to go down, count up and subtract, 'for k in [0..9] { const i = 10 - k; … }'
    for i in [10..0] { _ = i; } // #error(S007): 'for k in [0..10] { const i = 10 - k; … }'
    for i in [3..3) { _ = i; }
    for i in [-2..2] { _ = i; }
    _ = .{ a, b, c, count(0) };
}

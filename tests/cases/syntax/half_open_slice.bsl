// 切片写成区间的样子 xs[0..n)：说切片本来就不含末尾；漏了 ']' 的照旧说少了它；倒着数（2027-01-01）
import std.io;

fn show(x: []const u32, k: usize) void { io.println($"{x:?} {k}"); }

pub fn main() void {
    const xs = [_]u32{ 1, 2, 3 };
    const n: usize = 2;
    const a = xs[0..n); // #error(P001): a slice leaves its end out by itself, and closes with ']': 'xs[lo..hi]'
    show(xs[0..n), 1); // #error(P001): 'xs[lo..hi]' ('[lo..hi)' is what a 'for' goes over)
    show(xs[0..n); // #error(P001): expected ']', found ')'
    for i in reversed [0..n) { io.println($"{i} {a:?}"); } // #error(P001): to count down, 'seq.range_down(0, n)'
}

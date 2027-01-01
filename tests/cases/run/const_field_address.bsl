// 类型函数里先算好一份（const b = build(n);），再取它的一部分的地址交给别的编译期函数、运行时也能用：
// 以前 &b.next 说“取不了这个值的地址”（b 在用的地方直接是它的值）。编译期算的正则状态表撞上的（2027-01-01）
// #output: 3 [1, 4, 9] 14 9
import std.io;

const Built = struct { n: usize, squares: [8]u32 };

comptime fn build(n: usize) Built {
    var b = Built{ .n, .squares = #zero };
    for i in [0..n) { b.squares[i] = (i as u32 + 1) * (i as u32 + 1); }
    return b;
}

comptime fn first(comptime N: usize, from: *const [8]u32) [N]u32 { return from[0..N].*; }

fn sum(xs: *const [8]u32) u32 {
    var s: u32 = 0;
    for x in xs { s += x; }
    return s;
}

fn Table(comptime n: usize) type {
    const b = build(n);
    return struct {
        pub const size = b.n;
        pub const at = first(b.n, &b.squares);

        fn total() u32 { return sum(&b.squares); }
        fn last() u32 { const p = &b; return p.squares[b.n - 1]; }
    };
}

pub fn main() void {
    const T = Table(3);
    io.println($"{T.size} {T.at:?} {T.total()} {T.last()}");
}

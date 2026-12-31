// #output: 5 8 4
// 局部类型声明在别的类型解析到一半的时候（数组的长度要编译期跑 made）：它的方法推迟到用到时才定签名，那时正好在试查一个 lambda——
// 以前跟着那个 lambda 一起丢了，没有机器码（2026-12-31，界面库的展厅编不出来）
import std.io;

fn keep(seed: usize, make: Fn(usize) $T) usize {
    var t = make(seed);
    defer t.deinit();
    return t.n;
}

fn made(n: usize) usize {
    const State = struct {
        n: usize = 1,

        pub fn deinit(self: *Self) void { self.n = 0; }
    };
    return keep(n, |x| => {
        var s = State{};
        s.n += x;
        return s;
    });
}

const Outer = struct { xs: [made(4)]u8 = #zero([made(4)]u8) };

pub fn main() void {
    const o = Outer{};
    io.println($"{o.xs.len} {made(7)} {#black_box(made(3))}");
}

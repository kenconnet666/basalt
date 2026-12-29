// comptime var、comptime { … }（syntax.md 第 16 节）：只在编译期有的变量，块里的循环在编译期跑；运行时读到的是常量
// #output: 9 49 2 140 ab3 14
import std.io;

const Point = struct { x: i32, y: i64, z: i32 };

fn twice(x: usize) usize {
    return 2 * x;
}

comptime { // 顶层的：断言布局
    if (#size_of(Point) != (if (#align_of(i64) == 8) 24 else 16)) #compile_error("Point's layout changed"); // i386 的 SysV 上 i64 按 4 对齐
    var total: usize = 0;
    for i in [0..4) { total += i; }
    if (total != 6) #compile_error("never");
}

fn tag(comptime n: usize) []const u8 {
    comptime var s: [3]u8 = undefined;
    comptime {
        s[0] = 'a';
        s[1] = 'b';
        s[2] = '0' + (n as u8);
        if (s[1] != 'b') #compile_error("never");
    }
    return if (n == 3) "ab3" else "?";
}

pub fn main() void {
    comptime var squares: [8]u32 = undefined;
    comptime {
        var i: usize = 0;
        while (i < 8) : (i += 1) squares[i] = (i * i) as u32;
    }
    comptime var ints: usize = 0;
    for f in #fields(Point) {
        if (f.type == i32) ints += 1;
    }
    var sum: u32 = 0;
    for q in squares { sum += q; }
    // 局部 const 的初值编译期能算（k 是 反射循环 的下标）：comptime 里也能读
    var shifted: usize = 0;
    for k in comptime [0..3) {
        const b = (1 as usize) << k;
        shifted += comptime twice(b);
    }
    io.println($"{squares[3]} {squares[7]} {ints} {sum} {tag(3)} {shifted}");
}

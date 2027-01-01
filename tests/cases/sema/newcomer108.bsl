// 写整理照片、读 EXIF 的小工具撞到的（2027-01-01）：字节序运行时才知道、给人看的大小、连同上层一起建文件夹
import std.io;
import std.core.mem;
import std.core.fmt;

const Mode = enum { fast, exact };

fn pick(comptime m: Mode, n: u32) u32 { return if (m == .fast) n else n * 2; }
fn flag(comptime on: bool, n: u32) u32 { return if (on) n else 0; }

fn header(b: []const u8, order: mem.Endian) u32 {
    return mem.read(u32, b, order); // #error(S019): 'order' is only known when the program runs: 'mem.read_ordered(T, bytes, order)' reads in either byte order
}

fn run(m: Mode, on: bool) u32 {
    const a = pick(m, 1); // #error(S019): so call it once for each case: 'switch (m) { .fast => f(…, .fast), .exact => f(…, .exact) }'
    const b = flag(on, 2); // #error(S019): so call it once for each case: 'if (on) f(…, true) else f(…, false)'
    return a + b;
}

// 写 FFT 撞到的：乘加叫什么、向量和数组怎么互转；同一种只列一遍
const Turn = struct {
    re: f32,
    fn operator*(a: Turn, k: f32) Turn { return .{ .re = a.re * k }; }
    fn operator*(k: f32, a: Turn) Turn { return a * k; }
};
fn wide(xs: [4]f32, v: #Vector(4, f32), t: Turn) void {
    const a: #Vector(4, f32) = xs; // #error(S002): (an array is read into a vector with '#load(#Vector(4, f32), &xs)')
    const b: [4]f32 = v; // #error(S002): (a vector is written into an array with '#store(&xs, v)')
    _ = #mul_add(a, v, v); // #error(S001): a * b + c rounded once is '#fma(a, b, c)'
    _ = t * "x"; // #error(S012): Turn has no 'operator*' taking []const u8 (it takes f32)
    _ = b;
}

pub fn main() !void {
    wide(.{ 1, 2, 3, 4 }, .{ 1, 2, 3, 4 }, .{ .re = 1 });
    const n: u64 = 5000;
    io.println($"{n:bytes}"); // #error(S002): a number of bytes as KiB, MiB is a value of its own: '{fmt.bytes(n)}'
    io.println($"{fmt.bytes(n)} {header("abcd", .big)} {run(.fast, true)}");
    try io.blocking().make_dir_all("a/b"); // #error(S012): 'make_path'
}

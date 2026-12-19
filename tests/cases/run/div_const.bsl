// 除以常量（release 档换成乘魔数取高位、2 的幂换成移位）和除以运行时的值一样：各种宽度、正负的除数、边界上的被除数
// #release
// #output: u64 ok
// #output: i64 ok
// #output: u32 ok
// #output: i32 ok
// #output: u8 ok
// #output: i16 ok
import std.io;

@inline(.never)
fn hide(T: type, x: T) T {
    return #black_box(x);
}

const u64_divisors = [_]u64{ 2, 3, 7, 10, 64, 100, 1000, 1000000007, 0x100000001, 0x8000000000000000, 0xffffffffffffffff, 10000000000000000000 };
const i64_divisors = [_]i64{ 2, 3, 7, 10, 64, 1000, 1000000007, 0x7fffffffffffffff, -3, -10, -1024, -1000000007, -0x7fffffffffffffff - 1 };
const u32_divisors = [_]u32{ 2, 3, 6, 7, 10, 24, 60, 1000, 1000000007, 0x80000000, 0xffffffff };
const i32_divisors = [_]i32{ 2, 3, 6, 7, 10, 24, 1000, 1000000007, 0x7fffffff, -3, -7, -10, -16, -1000, -0x80000000 };
const u8_divisors = [_]u8{ 2, 3, 5, 7, 10, 16, 100, 255 };
const i16_divisors = [_]i16{ 2, 3, 7, 10, 60, 1000, 32767, -3, -10, -1000, -32768 };

// 除以常量 d（编译期的）和除以同一个值（运行时才知道）的商、余数不同的个数
fn one(T: type, comptime d: T, ns: []const T) u32 {
    const rd = hide(T, d);
    var bad: u32 = 0;
    for n in ns {
        if (n / d != n / rd or n % d != n % rd) bad += 1;
    }
    return bad;
}

fn report(name: []const u8, bad: u32) void {
    io.println($"{name} {if (bad == 0) "ok" else "BAD"}");
}

fn check_u64(ns: []const u64) void {
    var bad: u32 = 0;
    for d in comptime u64_divisors { bad += one(u64, d, ns); }
    report("u64", bad);
}

fn check_i64(ns: []const i64) void {
    var bad: u32 = 0;
    for d in comptime i64_divisors { bad += one(i64, d, ns); }
    report("i64", bad);
}

fn check_u32(ns: []const u32) void {
    var bad: u32 = 0;
    for d in comptime u32_divisors { bad += one(u32, d, ns); }
    report("u32", bad);
}

fn check_i32(ns: []const i32) void {
    var bad: u32 = 0;
    for d in comptime i32_divisors { bad += one(i32, d, ns); }
    report("i32", bad);
}

fn check_u8(ns: []const u8) void {
    var bad: u32 = 0;
    for d in comptime u8_divisors { bad += one(u8, d, ns); }
    report("u8", bad);
}

fn check_i16(ns: []const i16) void {
    var bad: u32 = 0;
    for d in comptime i16_divisors { bad += one(i16, d, ns); }
    report("i16", bad);
}

pub fn main() void {
    check_u64(&.{ 0, 1, 2, 9, 10, 11, 99, 12345, 0xffffffff, 0x100000000, 0x7fffffffffffffff, 0x8000000000000000, 0xfffffffffffffffe, 0xffffffffffffffff });
    check_i64(&.{ 0, 1, -1, 7, -7, 100, -100, 0x7fffffff, -0x80000000, 0x7fffffffffffffff, -0x7fffffffffffffff, -0x7fffffffffffffff - 1 });
    check_u32(&.{ 0, 1, 9, 10, 99, 0x7fffffff, 0x80000000, 0xfffffffe, 0xffffffff });
    check_i32(&.{ 0, 1, -1, 7, -7, 1000, -1000, 0x7fffffff, -0x7fffffff, -0x80000000 + 1 });
    check_u8(&.{ 0, 1, 9, 10, 99, 127, 128, 200, 254, 255 });
    check_i16(&.{ 0, 1, -1, 7, -7, 1000, -1000, 32767, -32767 });
}

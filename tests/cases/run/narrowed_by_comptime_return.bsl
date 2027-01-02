// 判过空就离开的，离开的那句里面条件是编译期的也算：return if (comptime …) a else b、return switch (编译期的) …（2027-01-02：以前后面还当可空）
// #output: 3 3 3 3 | 1
import builtin;
import std.io;

fn a(x: ?u32) !u32 {
    if (x == null) return if (comptime builtin.os == .windows) error.a else error.b;
    return x;
}

fn b(x: ?u32) !u32 {
    if (x == null) {
        return if (comptime builtin.arch == "x86_64") error.a else if (comptime builtin.os == .linux) error.b else error.c;
    }
    return x;
}

fn c(x: ?u32, T: type) u32 {
    if (x == null) return switch (#type_kind(T)) { .int => 1, else => 2 };
    return x;
}

fn d(x: ?u32, T: type) u32 {
    const y = x;
    if (y == null) { if (comptime T == u8) return 1 else return 2; }
    return y;
}

pub fn main() void { io.println($"{a(3) catch 0} {b(3) catch 0} {c(3, u8)} {d(3, u8)} | {c(null, u8)}"); }

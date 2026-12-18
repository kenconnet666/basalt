// 多路分派：值密的用跳转表（自己的后端），稀的照旧逐个比；负数、区间、超出范围的走 else、错误按编号
// #output: a b c d e f g h other other
// #output: neg zero pos big
// #output: r1 r1 r2 r3 none
// #output: e1 e2 e3 e4 eo
// #output: s1 s2 s3 s4 sx
import std.io;
import std.core.mem;
import std.core.collections.{List};

fn name(k: u32) []const u8 {
    return switch (k) {
        0 => "a",
        1 => "b",
        2 => "c",
        3 => "d",
        4 => "e",
        5 => "f",
        6 => "g",
        7 => "h",
        else => "other",
    };
}

fn sign(x: i32) []const u8 {
    return switch (x) {
        -3, -2, -1 => "neg",
        0 => "zero",
        1, 2, 3, 4 => "pos",
        else => "big",
    };
}

fn ranges(x: u8) []const u8 {
    return switch (x) {
        in [0..3] => "r1",
        in [4..7] => "r2",
        8, 9, 10 => "r3",
        else => "none",
    };
}

fn err_name(e: anyerror) []const u8 {
    return switch (e) {
        error.one => "e1",
        error.two => "e2",
        error.three => "e3",
        error.four => "e4",
        else => "eo",
    };
}

fn sparse(x: u64) []const u8 {
    return switch (x) {
        1 => "s1",
        1000 => "s2",
        1000000 => "s3",
        1000000000000 => "s4",
        else => "sx",
    };
}

fn join(a: mem.Allocator, xs: []const []const u8) []const u8 {
    var out = List(u8).init(a);
    defer out.deinit();
    for x, i in xs, [0..) {
        if (i != 0) out.push(' ');
        out.append_slice(x);
    }
    return mem.dupe(a, u8, out.items);
}

pub fn main() void {
    const a = mem.c_allocator();
    var ks = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 100 };
    _ = &ks;
    var l1 = List([]const u8).init(a);
    defer l1.deinit();
    for k in ks { l1.push(name(k)); }
    io.println(join(a, l1.items));
    io.println(join(a, &.{ sign(-2), sign(0), sign(3), sign(9) }));
    io.println(join(a, &.{ ranges(0), ranges(3), ranges(5), ranges(9), ranges(200) }));
    io.println(join(a, &.{ err_name(error.one), err_name(error.two), err_name(error.three), err_name(error.four), err_name(error.five) }));
    io.println(join(a, &.{ sparse(1), sparse(1000), sparse(1000000), sparse(1000000000000), sparse(7) }));
}

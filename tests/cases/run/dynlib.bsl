// 运行时载进来的动态库（std.md 第 5 节，c.Library）：按名字取出导出的函数、照 C 的调用约定调；
// 库没有是 not_found、符号没有是 null
// #output: abs 7, strlen 5
// #output: missing symbol null
// #output: missing library not_found
import builtin;
import std.core.io;
import std.core.c;

pub fn main() !void {
    const libc: []const u8 = if (builtin.os == .windows) "msvcrt.dll" else "libc.so.6";
    var lib = try c.Library.open(libc);
    defer lib.deinit();
    const abs = lib.symbol(*fn (i32) i32, "abs") orelse return error.no_abs;
    const strlen = lib.symbol(*fn ([*:0]const u8) usize, "strlen") orelse return error.no_strlen;
    io.println($"abs {abs(-7)}, strlen {strlen("hello")}");
    const none = lib.symbol(*fn () void, "basalt_no_such_symbol");
    io.println($"missing symbol {if (none == null) "null" else "found"}");
    if (c.Library.open("basalt-no-such-library-42")) |l| {
        var l2 = l;
        l2.deinit();
        io.println("missing library opened?");
    } else |e| {
        io.println($"missing library {#error_name(e)}");
    }
}

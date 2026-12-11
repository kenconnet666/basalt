// 运行时载进来的动态库（std.md 第 5 节，c.Library）：按名字取出导出的函数、照 C 的调用约定调；
// 库没有是 not_found、符号没有是 null
// #output: abs 7, strlen 5
// #output: missing symbol null
// #output: missing library not_found
// #output: full path ok
import builtin;
import std.core.io;
import std.core.io.process;
import std.core.c;
import std.core.mem;
import std.core.fmt;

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
    // 全路径：Windows 上写 / 也行（LoadLibrary 只认 \，open 换过来）
    const a = mem.c_allocator();
    const full = if (builtin.os == .windows) w: {
        const root = (try process.env_var(a, "SystemRoot")) orelse try mem.dupe(a, u8, "C:\\Windows");
        defer mem.free(a, root);
        for (root) |*ch| {
            if (ch.* == '\\') ch.* = '/';
        }
        break :w try fmt.alloc_print(a, $"{root}/System32/kernel32.dll");
    } else try mem.dupe(a, u8, "/lib/x86_64-linux-gnu/libc.so.6");
    defer mem.free(a, full);
    var whole = try c.Library.open(full);
    whole.deinit();
    io.println("full path ok");
}

// 运行时载进来的动态库（std.md 第 5 节，sys.Library）：按名字取出导出的函数、照 C 的调用约定调；
// 库没有是 not_found、符号没有是 null
// #not: musl（musl 的目标静态链接，不能 dlopen）
// #output: abs 7, strlen 5
// #output: missing symbol null
// #output: missing library not_found
// #output: full path ok
import builtin;
import std.io;
import std.io.process;
import std.sys;
import std.core.mem;
import std.core.fmt;

pub fn main() anyerror!void {
    // macOS 的 C 库在 libSystem 里（文件在 dyld 的共享缓存里、盘上没有，dlopen 照样找得到）；系统按名字比（种子的 builtin.Os 还没有 macos）
    const macos = #tag_name(builtin.os) == "macos";
    const android = builtin.os == .android; // bionic：libc.so（不带版本号），64 位的在 /system/lib64
    const libc: []const u8 = if (builtin.os == .windows) "msvcrt.dll" else if (macos) "libSystem.dylib" else if (android) "libc.so" else "libc.so.6";
    var lib = sys.Library.open(libc) catch |err| return err;
    const abs = lib.symbol(*fn (i32) i32, "abs") orelse { lib.deinit(); return error.no_abs; };
    const strlen = lib.symbol(*fn ([*:0]const u8) usize, "strlen") orelse { lib.deinit(); return error.no_strlen; };
    io.println($"abs {abs(-7)}, strlen {strlen("hello")}");
    const none = lib.symbol(*fn () void, "basalt_no_such_symbol");
    io.println($"missing symbol {if (none == null) "null" else "found"}");
    if (sys.Library.open("basalt-no-such-library-42")) |l| {
        var l2 = l;
        l2.deinit();
        io.println("missing library opened?");
    } else |e| {
        io.println($"missing library {#error_name(e)}");
    }
    // 全路径：Windows 上写 / 也行（LoadLibrary 只认 \，open 换过来）
    const a = mem.c_allocator();
    const full = if (builtin.os == .windows) w: {
        const root = (process.env_var(a, "SystemRoot") catch |err| { lib.deinit(); return err; }) orelse (mem.dupe(a, u8, "C:\\Windows") catch |err| { lib.deinit(); return err; });
        for (root) |*ch| {
            if (ch.* == '\\') ch.* = '/';
        }
        const exit_value = (fmt.alloc_print(a, $"{root}/System32/kernel32.dll") catch |err| { mem.free(a, root); lib.deinit(); return err; });
        mem.free(a, root);
        break :w exit_value;
    } else if (macos) (mem.dupe(a, u8, "/usr/lib/libSystem.B.dylib") catch |err| { lib.deinit(); return err; }) else if (android) (mem.dupe(a, u8, "/system/lib64/libc.so") catch |err| { lib.deinit(); return err; }) else fmt.alloc_print(a, $"/lib/{if (builtin.arch == "i686") "i386-linux-gnu" else if (builtin.arch == "armv7") "arm-linux-gnueabihf" else builtin.arch ++ "-linux-gnu"}/libc.so.6") catch |err| { lib.deinit(); return err; }; // Debian 的多架构布局（i686 的目录叫 i386、armhf 的叫 arm-linux-gnueabihf）
    const failed_with: ?anyerror = finish: {
        // 交叉编译到 aarch64、在 qemu 里跑时（QEMU_LD_PREFIX 指着交叉包的 /usr/aarch64-linux-gnu）C 库在它的 /lib 下
        // 在 x86_64 的机器上跑 i686 的（libc6-i386）：C 库在 /lib32
        var whole = sys.Library.open(full) catch if (builtin.os == .linux) (sys.Library.open("/lib/libc.so.6") catch (sys.Library.open("/lib32/libc.so.6") catch |err| break :finish err)) else break :finish error.not_found;
        whole.deinit();
        io.println("full path ok");
        break :finish null;
    };
    mem.free(a, full);
    lib.deinit();
    if (failed_with) |failure| return failure;
}

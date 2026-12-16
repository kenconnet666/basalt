// 和 C 打交道的小工具（std.md 第 5 节、syntax.md 第 17 节）：C 的基本类型、C 字符串（以 0 结尾）和切片互转、运行时载进来的动态库。

import builtin;
import std.core.mem;

pub const c_char = u8;
pub const c_short = i16;
pub const c_ushort = u16;
pub const c_int = i32;
pub const c_uint = u32;
pub const c_longlong = i64;
pub const c_ulonglong = u64;
pub const c_long = CLong(true); // 按数据模型：Windows（LLP64）和 32 位的目标（ILP32）是 32 位，别的 64 位 Unix（LP64）是 64 位
pub const c_ulong = CLong(false);

// POSIX time64 的 timespec。i686 和 ARMv7 是小端，tv_nsec 为 32 位 long，后面有四字节补齐。
const Timespec32 = struct { sec: i64 = 0, nsec: i32 = 0, reserved: u32 = 0 };
const Timespec64 = struct { sec: i64 = 0, nsec: i64 = 0 };
pub const Timespec = if (#size_of(usize) == 4) Timespec32 else Timespec64;

fn CLong(comptime signed: bool) type {
    if (builtin.os == .windows or #size_of(usize) == 4) {
        return if (signed) i32 else u32;
    } else {
        return if (signed) i64 else u64;
    }
}

// C 的字符串 → 切片（长度不含结尾的 0，不拷贝；结果还能当 [:0]const u8 交回给 C）
pub fn span(p: [*:0]const u8) [:0]const u8 {
    var n: usize = 0;
    while (p[n] != 0) n += 1;
    return p[0..n] as [:0]const u8;
}

// 切片 → 新分配的、后面跟着 0 的一份（.ptr 是 [*:0]u8，交给 C）；用完 free_z
pub fn dupe_z(a: mem.Allocator, s: []const u8) mem.Error![:0]u8 {
    const buf = mem.alloc(a, u8, s.len + 1) catch |err| return err;
    mem.copy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len] as [:0]u8;
}

// 放掉 dupe_z 给的（连结尾的 0）
pub fn free_z(a: mem.Allocator, s: [:0]const u8) void {
    mem.free(a, s.ptr[0 .. s.len + 1]);
}

test "C 的 long 按数据模型：Windows、32 位的目标 4 字节，别的 64 位 Unix 8 字节" {
    const want: usize = if (builtin.os == .windows) 4 else #size_of(usize);
    #expect(#size_of(c_long) == want and #size_of(c_ulong) == want) catch |err| return err;
}

// 按字节拼的读（mem.read 内联、常量折叠以后）在 release 档并成一条读：小端的 u16 / u32 / u64、带偏移的；大端的不并，照样对
// #release
// #output: 807060504030201 7060504 201 1020304 ff0b0a0908070605
import std.io;
import std.core.mem;
import std.core.fmt;

fn r64(p: [*]const u8) u64 {
    return mem.read(u64, p, .little);
}

fn r32(p: [*]const u8) u32 {
    return mem.read(u32, p + 3, .little);
}

fn r16(p: [*]const u8) u16 {
    return mem.read(u16, p, .little);
}

fn rbig(p: [*]const u8) u32 {
    return mem.read(u32, p, .big);
}

pub fn main() void {
    const xs = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 0xff };
    const a = mem.c_allocator();
    io.println(fmt.alloc_print(a, $"{r64(&xs):x} {r32(&xs):x} {r16(&xs):x} {rbig(&xs):x} {r64(xs[4..].ptr):x}"));
}

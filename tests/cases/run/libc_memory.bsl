// 自带的 memcpy / memmove / memset（不链 C 库时用的那一份，x86_64 上是按长度分档的汇编）：0～300 每个长度、几种起点
// 都拷对、不多写一个字节；memmove 重叠的两个方向；返回的是目标
// #output: ok
import std.io;
import std.core.fmt;
import std.core.mem;

extern fn memcpy(dst: [*]u8, src: [*]const u8, n: usize) [*]u8;
extern fn memmove(dst: [*]u8, src: [*]const u8, n: usize) [*]u8;
extern fn memset(dst: [*]u8, byte: i32, n: usize) [*]u8;

const size = 640;
const top = 300;

fn pat(i: usize) u8 {
    return #trunc(u8, i *% 31 +% 7);
}

fn fail(what: []const u8, n: usize, a: usize, b: usize) noreturn {
    io.println(fmt.alloc_print(mem.c_allocator(), $"{what} wrong: n={n} at {a} / {b}"));
    io.process.exit(1);
}

pub fn main() void {
    var src: [size]u8 = undefined;
    var dst: [size]u8 = undefined;
    for *b, i in src[0..], [0..) { b.* = pat(i); }
    const starts = [_]usize{ 0, 1, 3, 7, 8, 15, 16, 33 };
    for n in [0..top] {
        for d in starts {
            for s in starts {
                for *b in dst[0..] { b.* = 0xee; }
                const out = memcpy(dst[0..].ptr + d, src[0..].ptr + s, n);
                if (#int_from_ptr(out) != #int_from_ptr(dst[0..].ptr + d)) fail("memcpy result", n, d, s);
                for b, i in dst[0..], [0..) {
                    const want: u8 = if (i >= d and i < d + n) pat(i - d + s) else 0xee;
                    if (b != want) fail("memcpy", n, d, s);
                }
            }
            // memset：值只看低 8 位
            for *b in dst[0..] { b.* = 0x11; }
            const set = memset(dst[0..].ptr + d, 0x1a5, n);
            if (#int_from_ptr(set) != #int_from_ptr(dst[0..].ptr + d)) fail("memset result", n, d, 0);
            for b, i in dst[0..], [0..) {
                const want: u8 = if (i >= d and i < d + n) 0xa5 else 0x11;
                if (b != want) fail("memset", n, d, 0);
            }
        }
        // memmove：同一块里挪，目标在前、在后、正好重合
        const base: usize = 150;
        const shifts = [_]isize{ -130, -64, -17, -8, -3, -1, 0, 1, 3, 8, 17, 64, 130 };
        for k in shifts {
            for *b, i in dst[0..], [0..) { b.* = pat(i); }
            const to = (base as isize + k) as usize;
            const out = memmove(dst[0..].ptr + to, dst[0..].ptr + base, n);
            if (#int_from_ptr(out) != #int_from_ptr(dst[0..].ptr + to)) fail("memmove result", n, to, base);
            for b, i in dst[0..], [0..) {
                const want: u8 = if (i >= to and i < to + n) pat(i - to + base) else pat(i);
                if (b != want) fail("memmove", n, to, base);
            }
        }
    }
    io.println("ok");
}

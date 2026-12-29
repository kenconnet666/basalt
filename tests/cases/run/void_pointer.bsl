// 任何指针都能直接给 void *（*anyopaque）：一个的、一串的（[*]T、切片的 .ptr）、可空的；只许加 const，去掉 const 的照旧报
// #output: [7, 7, 3, 4] same
import std.io;

extern fn memcmp(a: *const anyopaque, b: *const anyopaque, n: usize) i32;
extern fn memset(p: ?*anyopaque, byte: i32, n: usize) ?*anyopaque;

pub fn main() void {
    var xs = [_]u8{ 1, 2, 3, 4 };
    const s: []u8 = xs[0..];
    _ = memset(s.ptr, 7, 2);
    const again = [_]u8{ 7, 7, 3, 4 };
    const kept: []const u8 = again[0..];
    io.println($"{xs:?} {if (memcmp(kept.ptr, &xs, 4) == 0) "same" else "different"}");
}

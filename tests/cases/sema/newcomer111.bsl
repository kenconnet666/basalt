// 整理照片的小工具里撞到的（2027-01-01）：走一遍可能出错、可能没有的一串；运行时才知道的字节序叫什么
import std.io;
import std.core.fft;
import std.core.mem;
import std.thread.tasks;

fn names(ok: bool) ![]const u32 { return if (ok) &.{ 1, 2 } else error.gone; }

fn some(ok: bool) ?[]const u32 { return if (ok) &.{ 1, 2 } else null; }

pub fn main() void {
    for n in names(true) { io.println($"{n}"); } // #error(S002): it may be an error, 'for x in try names(true)'
    for n in some(true) { io.println($"{n}"); } // #error(S002): it may be null, 'for x in some(true) ?? &.{}'
    const path: []const u8 = "in/a.jpg";
    io.println($"{path.extension()}"); // #error(S012): 'io.path.extension(p)', with the dot
    io.println($"{path.basename()}"); // #error(S012): 'io.path.file_name(p)'
    io.println($"{path.stem()}"); // #error(S012): 'io.path.stem(p)'
    io.println($"{path.exists()}"); // #error(S012): 'io.blocking().stat(p)'
    const kinds = [_][]const u8{ "jpg", "png" };
    io.println($"{kinds[0..]}"); // #error(S002): can't format []const []const u8 in a string: ':?' shows it as a list, '[…]'; one text of them all is 'xs.join(a, ", ")'
    const k = fft.Window.hann.make(f32, mem.c_allocator(), 8); // #error(S012): Window has no method 'make'; did you mean 'table'?
    _ = k;
    var marks = [_]u32{ 1, 2, 3 };
    marks[0..].last_mut().* = 4; // #error(S012): to change it in place take its address, '&xs[^1]' the last one
    const pool = tasks.Pool.init(mem.c_allocator(), .{}) catch return;
    defer pool.deinit();
    const twice = pool.parallel_map(mem.c_allocator(), kinds[0..], |k| => k.len); // #error(S012): write 'tasks.parallel_map(pool, mem.c_allocator(), kinds[0..], |k| => k.len)'
    _ = twice;
    const order: mem.ByteOrder = .little; // #error(S012): 'Endian'
    _ = order;
}

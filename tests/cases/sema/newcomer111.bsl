// 整理照片的小工具里撞到的（2027-01-01）：走一遍可能出错、可能没有的一串；运行时才知道的字节序叫什么
import std.io;
import std.core.mem;

fn names(ok: bool) ![]const u32 { return if (ok) &.{ 1, 2 } else error.gone; }

fn some(ok: bool) ?[]const u32 { return if (ok) &.{ 1, 2 } else null; }

pub fn main() void {
    for n in names(true) { io.println($"{n}"); } // #error(S002): it may be an error, 'for x in try names(true)'
    for n in some(true) { io.println($"{n}"); } // #error(S002): it may be null, 'for x in some(true) ?? &.{}'
    const kinds = [_][]const u8{ "jpg", "png" };
    io.println($"{kinds[0..]}"); // #error(S002): can't format []const []const u8 in a string: ':?' shows it as a list, '[…]'; one text of them all is 'xs.join(a, ", ")'
    const order: mem.ByteOrder = .little; // #error(S012): 'Endian'
    _ = order;
}

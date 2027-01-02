// 调试信息测试用（tests/debug/debug.py）：切出一段、一段里再切、换进制看；断在 io.println 那一行；不是整字节的整数叫自己的名字、只放得进那么多位
import std.io;

const Word = packed struct(u16) { op: u4, rd: u5, k: u7 };

pub fn main() void {
    var regs = [_]u32{ 0, 255, 4096, 7, 9, 11 };
    const bytes: []const u8 = "\x01\x02\x03\xff\x10 plain";
    const at: usize = 2;
    const w = #bit_cast(Word, 0x0a35 as u16);
    const low: i16 = -2;
    var mask: u4 = 9;
    const wide = [_]u64{ 0xfff0_0000_0000_0000, 16 };
    io.println($"{regs[0]} {bytes.len} {at} {w.op} {low} {mask} {wide[0]}");
    mask = 1;
}

// 照别的语言的习惯写：负数当无符号的位来用（2027-01-01）
pub fn main() void {
    var x: u32 = 0;
    x = -38 as u32; // #error(S007): the same bits, as two's complement, are '#bit_cast(u32, -38 as i32)'
    const y = -300 as u8; // #error(S007): the constant -300 doesn't fit in u8
    _ = .{ x, y };
}

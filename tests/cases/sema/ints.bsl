// 整数的规则（syntax.md 第 2.2 节）：字面量落地和装不下、混符号、移位、常量里的除以 0 和溢出、取负、as
import std.core.io;

const Huge = enum(u256) { a, b }; // #error(S007): an enum's tag is at most 128 bits, found u256

fn ints(a: i32, b: u32, n: u8) void {
    const big: u8 = 256; // #error(S007): the constant 256 doesn't fit in u8
    const neg: u32 = -1; // #error(S007): doesn't fit in u32
    const odd: u7 = 127;
    const wide: u128 = 1 << 100;
    const u128_max: u128 = 0xffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff; // 最高位是 1 的 u128 字面量（常量按 512 位有符号算）
    const i128_min: i128 = -0x8000_0000_0000_0000_0000_0000_0000_0000;
    const u128_over: u128 = 0xffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff + 1; // #error(S007): doesn't fit in u128
    const wide_lit: u512 = 0x1_0000_0000_0000_0000_0000_0000_0000_0000; // 129 位的字面量（字面量最多 511 位；类型最宽 u8388608）
    const too_long = 0x8000000000000000_0000000000000000_0000000000000000_0000000000000000_0000000000000000_0000000000000000_0000000000000000_0000000000000000; // #error(S007): the integer literal is too large (more than 511 bits)
    const too_wide: u8388609 = 0; // #error(S001): unknown type 'u8388609'
    _ = big;
    _ = neg;
    _ = odd;
    _ = wide;
    _ = a < b; // #error(S008): signed and unsigned integers don't mix
    _ = a + b; // #error(S008): don't mix
    _ = a < (b as i32);
    _ = b << n;
    _ = b << a; // #error(S002): the shift amount must be an unsigned integer
    _ = b << 32; // #error(S007): shifting u32 by 32 bits
    _ = a / 0; // #error(S007): division by zero
    _ = -b; // #error(S002): can't negate an unsigned integer
    _ = 0 -% b;
    var x = 1; // #error(S006): this literal has no type to land on
    _ = 1 << n; // #error(S006): the shifted literal needs a type
    const c: i8 = 100 + 100; // #error(S007): doesn't fit in i8
    const d: i32 = 2147483647 * 2; // #error(S007): doesn't fit in i32
    _ = x;
    _ = c;
    _ = d;
    const m: u8 = ~0;
    const k: u32 = 1 << n;
    const w: u8 = 250 +% 10;
    _ = .{ m, k, w }; // 元组（第三批起）：元素都有类型
    _ = 3.5 as i32;
    _ = 300 as u8; // #error(S007): the constant 300 doesn't fit in u8
    _ = 1e40 as i32; // #error(S007): doesn't fit in i32
    _ = a as f64;
    const minus: i32 = -5;
    _ = (if (minus < 0) -minus else minus) as u64; // 分支不全是字面量：先按自己的类型（i32）查再转
    _ = (if (minus < 0) 1 else 0) as i64; // 都是字面量：落在 i64 上
}

pub fn main() void {
    ints(1, 2, 3);
}

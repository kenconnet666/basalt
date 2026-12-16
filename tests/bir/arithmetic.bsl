// 两条路径还要对照独立的边界值。参数在运行时传入，防止只测到常量折叠。
import std.io;
import std.core.mem;

@inline(.never)
fn shift(x: u7, amount: u32) u7 {
    return x << amount;
}

@inline(.never)
fn right(x: i7, amount: u32) i7 {
    return x >> amount;
}

@inline(.never)
fn saturated(x: u8, amount: u32) u8 {
    return x <<| amount;
}

@inline(.never)
fn power(x: u32, exponent: u1) u32 {
    return x ** exponent;
}

@inline(.never)
fn cube(x: i32, exponent: u8) i32 {
    return x ** exponent;
}

@inline(.never)
fn product(x: i32, y: i32) i32 {
    return x * y;
}

@inline(.never)
fn negate(x: i32) i32 {
    return -x;
}

@inline(.never)
fn inverse(x: i32) i32 {
    return -%x;
}

@inline(.never)
fn quotient(x: i32, y: i32) i32 {
    return x / y;
}

@inline(.never)
fn remainder(x: i32, y: i32) i32 {
    return x % y;
}

@inline(.never)
fn checked_sub(x: u8, y: u8) ?u8 {
    return #checked_sub(x, y);
}

@inline(.never)
fn checked_mul(x: i8, y: i8) ?i8 {
    return #checked_mul(x, y);
}

@inline(.never)
fn wrapped(x: u8, y: u8) u8 {
    return (x -% y) *% y;
}

@inline(.never)
fn clamped(x: i8, y: i8) i8 {
    return (x -| y) *| y;
}

@inline(.never)
fn bits(x: u32, amount: u8) u32 {
    var m = x;
    m ^= 0x55;
    m <<= amount;
    return (~m & 255) | 256;
}

@inline(.never)
fn mix(x: i32, y: i32) i32 {
    var m = x;
    m *= y;
    m -= y;
    m /= y;
    m %= 17;
    return m;
}

@inline(.never)
fn wide_sum(x: u128, y: u128) ?u128 {
    return #checked_add(x, y);
}

@inline(.never)
fn wide_signed(x: i128, y: i128) i128 {
    return (x -| y) >> 64;
}

@inline(.never)
fn wide_carry(x: u65) u128 {
    return (x +% 1) as u128;
}

@inline(.never)
fn wide_shift(x: i127) i128 {
    return (x >> 64) as i128;
}

// 字面量仍由 i512 保存。落地后的值可以超过它，移位和截取都要保留高位。
@inline(.never)
fn across_words(x: u64, y: u64) u64 {
    const a = ((x as u1024) << 960) | y;
    const b = a +% 1;
    return #trunc(u64, b >> 960) ^ #trunc(u64, b >> 64);
}

@inline(.never)
fn sign_words(x: i64) i64 {
    const v = (x as i769) +% (-1 as i769);
    return #trunc(i64, v >> 640);
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var args = io.process.args(a) catch |err| return err;
    const n = args.list.len as u32;
    args.deinit(a);
    const min: i32 = -2147483648;
    if (across_words(42, ~(0 as u64)) != 43 or across_words(42, 0) != 42) return error.high_words;
    if (sign_words(0) != -1 or sign_words(1) != 0) return error.extended;
    const top: u128 = 0x80000000000000000000000000000000;
    const lowest = #bit_cast(i128, top);
    if (wide_sum(top, top) != null or (wide_sum(top, top - 1) orelse 0) != ~(0 as u128)) return error.carry;
    if (wide_signed(lowest, 1) != -0x8000000000000000 or wide_signed(-1, lowest) != 0x7fffffffffffffff) return error.high;
    if (wide_carry(0x1ffffffffffffffff) != 0 or wide_carry(0xffffffffffffffff) != 0x10000000000000000) return error.odd;
    if (wide_shift(-1) != -1 or wide_shift(-0x40000000000000000000000000000000) != -0x4000000000000000) return error.sign_ext;
    if (power(9, 0) != 1 or power(9, 1) != 9 or cube(-3, 3) != -27) return error.power;
    if (quotient(min, -1) != min or remainder(min, -1) != 0) return error.limit;
    if (quotient(-19, 4) != -4 or remainder(-19, 4) != -3) return error.sign;
    if (negate(17) != -17 or inverse(min) != min or product(7, 6) != 42) return error.neg;
    if (checked_sub(0, 1) != null or checked_mul(32, 4) != null) return error.overflow;
    if ((checked_sub(9, 7) orelse 0) != 2 or (checked_mul(-32, 4) orelse 0) != -128) return error.ok;
    if (wrapped(1, 3) != 250 or clamped(-120, 10) != -128 or clamped(120, 5) != 127) return error.mode;
    if (bits(0x43, 2) != 423 or mix(42, 7) != 7) return error.bits;
    if (saturated(3, 256) != 255 or saturated(0, 256) != 0 or saturated(3, 1) != 6) return error.saturation;
    if (shift(3, 3) != 24 or right(-64, 2) != -16) return error.shift;
    io.println("arithmetic ok");
    if (n == 2) io.println($"wide {shift(1,128)} {right(-64,256)}");
    if (n == 3) io.println($"div {quotient(1,0)}");
    if (n == 4) io.println($"mul {product(min,-1)}");
    if (n == 5) io.println($"neg {negate(min)}");
}

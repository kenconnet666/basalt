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

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var args = io.process.args(a) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        const n = args.list.len as u32;
        const min: i32 = -2147483648;
        if (power(9, 0) != 1 or power(9, 1) != 9 or cube(-3, 3) != -27) break :finish error.power;
        if (quotient(min, -1) != min or remainder(min, -1) != 0) break :finish error.limit;
        if (quotient(-19, 4) != -4 or remainder(-19, 4) != -3) break :finish error.sign;
        if (negate(17) != -17 or inverse(min) != min or product(7, 6) != 42) break :finish error.neg;
        if (checked_sub(0, 1) != null or checked_mul(32, 4) != null) break :finish error.overflow;
        if ((checked_sub(9, 7) orelse 0) != 2 or (checked_mul(-32, 4) orelse 0) != -128) break :finish error.ok;
        if (wrapped(1, 3) != 250 or clamped(-120, 10) != -128 or clamped(120, 5) != 127) break :finish error.mode;
        if (bits(0x43, 2) != 423 or mix(42, 7) != 7) break :finish error.bits;
        if (saturated(3, 256) != 255 or saturated(0, 256) != 0 or saturated(3, 1) != 6) break :finish error.saturation;
        if (shift(3, 3) != 24 or right(-64, 2) != -16) break :finish error.shift;
        io.println("arithmetic ok");
        if (n == 2) io.println($"wide {shift(1,128)} {right(-64,256)}");
        if (n == 3) io.println($"div {quotient(1,0)}");
        if (n == 4) io.println($"mul {product(min,-1)}");
        if (n == 5) io.println($"neg {negate(min)}");
        break :finish null;
    };
    args.deinit(a);
    if (failed_with) |failure| return failure;
}

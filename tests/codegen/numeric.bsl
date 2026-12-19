// 运行时和编译期按声明的位宽计算。数值相同时也要验证实参只按源码顺序求值一次。
import std.io;

var visits: u32 = 0;

@inline(.never)
fn step(n: u32) f64 {
    visits = visits * 10 + n;
    return n as f64;
}

@inline(.never)
fn counts(v: u16) u32 {
    return #clz(v) * 10000 + #ctz(v) * 100 + #pop_count(v);
}

@inline(.never)
fn order(a: i32, b: i32, c: u32) void {
    if (#min(a, b) != a or #max(a, b) != b or #abs(a) != a or #abs(b) != 7) unreachable;
    if (#abs(c) != c or #min(c, 1) != 1 or #max(c, 1) != c) unreachable;
}

@inline(.never)
fn bits(x: u16, n: u16) void {
    if (#bit_reverse(x) != 0xc001 or #byte_swap(x) != 0x0380) unreachable;
    if (#rotl(x, n) != 7 or #rotr(x, n) != 0xc001) unreachable;
}

@inline(.never)
fn odd(a: u24, b: i24, c: u40, d: u56) void {
    if (#byte_swap(a) != 0x563412 or #byte_swap(a) != (comptime #byte_swap(0x123456 as u24))) unreachable;
    if (#byte_swap(b) != -65537 or #byte_swap(b) != (comptime #byte_swap(-2 as i24))) unreachable;
    if (#byte_swap(c) != (comptime #byte_swap(0x1122334455 as u40))) unreachable;
    if (#byte_swap(d) != (comptime #byte_swap(0x11223344556677 as u56))) unreachable;
}

@inline(.never)
fn floats(x: f64, y: f64, n: i32) void {
    if (#floor(x) != 2.0 or #ceil(x) != 3.0 or #round(x) != 3.0 or #trunc(-x) != -2.0) unreachable;
    if (#abs(-x) != x or #sqrt(y) != 2.0 or #pow(y, 0.5) != 2.0 or y ** n != 0.25) unreachable;
    const nan = #bit_cast(f64, 0x7ff8000000000001 as u64);
    if (#min(nan, x) != x or #max(y, nan) != y) unreachable;
}

@inline(.never)
fn transcendentals(zero: f64, one: f64) void {
    if (#sin(zero) != 0.0 or #cos(zero) != 1.0 or #tan(zero) != 0.0) unreachable;
    if (#asin(zero) != 0.0 or #acos(one) != 0.0 or #atan(zero) != 0.0 or #atan2(zero, one) != 0.0) unreachable;
    if (#exp(zero) != 1.0 or #exp2(one) != 2.0) unreachable;
    if (#log(one) != 0.0 or #log2(one) != 0.0 or #log10(one) != 0.0) unreachable;
}

pub fn main() void {
    if (counts(0) != 161600 or counts(0x38) != 100303) unreachable;
    order(-2147483648, 7, 0xffffffff);
    bits(0x8003, 17);
    odd(0x123456, -2, 0x1122334455, 0x11223344556677);
    floats(2.5, 4.0, -1);
    transcendentals(0.0, 1.0);
    if (#fma(step(1), step(2), step(3)) != 5.0 or visits != 123) unreachable;
    io.println("numeric ok");
}

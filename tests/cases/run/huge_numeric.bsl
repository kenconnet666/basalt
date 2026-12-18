// 比 128 位宽的整数的 #pop_count、#ctz、#clz、#min、#max、#rotl、#rotr、#abs、转浮点、转枚举（自己的后端调 std 的 bs_wide_*，和 LLVM 的结果一样）
// #output: 6 4 55 0 256 256
// #output: true 3 true true
// #output: 2 8 true true true
// #output: true 9 9
// #output: 5958262307011166208 15181634343865942016 4895412794951729152 4895412794951729153 0 13830554455654793216
// #output: 2139095040 1904214016 2139095040
// #output: b 1
import std.io;

const Pick = enum(u8) { a = 1, b = 5 };

fn count(x: u256) [3]u32 {
    return .{ #pop_count(x), #ctz(x), #clz(x) };
}

fn pick_min(a: i512, b: i512) i512 {
    return #min(a, b);
}

fn pick_max(a: u256, b: u256) u256 {
    return #max(a, b);
}

fn rot(x: u256, n: u256, left: bool) u256 {
    return if (left) #rotl(x, n) else #rotr(x, n);
}

fn abs_of(x: i512) i512 {
    return #abs(x);
}

fn to_f64(x: i512) u64 {
    return #bit_cast(u64, x as f64);
}

fn to_f32(x: u256) u32 {
    return #bit_cast(u32, x as f32);
}

fn pick(x: i512) Pick {
    return x as Pick;
}

pub fn main() void {
    const big: u256 = (1 << 200) | (1 << 70) | 0xf0;
    const c = count(big);
    const z = count(0);
    io.println($"{c[0]} {c[1]} {c[2]} {z[0]} {z[1]} {z[2]}");

    const neg: i512 = -(1 << 300);
    io.println($"{pick_min(neg, 7) == neg} {pick_min(3, 7)} {pick_max(big, 5) == big} {pick_max(1 << 255, 1 << 254) == 1 << 255}");
    io.println($"{rot(1, 1, true)} {rot(1, 256 + 3, true)} {rot(1, 1, false) == 1 << 255} {rot(rot(big, 77, true), 77, false) == big} {rot(big, 64, true) == (big << 64 | big >> 192)}");
    io.println($"{abs_of(neg) == 1 << 300} {abs_of(-9)} {abs_of(9)}");

    // 转浮点：2^300、负的、2^64 + 2^11（正好一半，舍到偶数）、再加 1（粘滞位让它进位）、最大的 u256 转 f32（无穷）、0
    io.println($"{to_f64(1 << 300)} {to_f64(neg)} {to_f64((1 << 64) + (1 << 11))} {to_f64((1 << 64) + (1 << 11) + 1)} {to_f64(0)} {to_f64(-1)}");
    io.println($"{to_f32(~(0 as u256))} {to_f32(1 << 100)} {to_f32((1 << 130) + (1 << 106) + 1)}");

    var seen: u32 = 0;
    const vs = [_]i512{ 5, 1, 1 << 64 };
    for v in vs[0..2] {
        if (pick(v) == .b) seen += 1;
    }
    io.println($"{#tag_name(pick(5))} {seen}");
}

// 128 位整数的 #abs、#rotl、#rotr、#bit_reverse、#hash、转浮点（含舍入到偶数和粘滞位）、转枚举（自己的后端和 LLVM 的结果一样）
// #output: 5 -170141183460469231731687303715884105728 3
// #output: 2 18446744073709551616 1 170141183460469231731687303715884105728 true true true
// #output: true true
// #output: 0 4607182418800017408 4895412794951729152 4895412794951729152 4895412794951729153 5179139571476070400 true
// #output: 13830554455654793216 14402511608330846208 14118784831806504961 1116684288
// #output: 2139095040 1904214016 3225419776
// #output: b true true
import std.io;

const Pick = enum(u8) { a = 1, b = 5 };

fn abs_of(x: i128) i128 {
    return #abs(x);
}

fn rot(x: u128, n: u128, left: bool) u128 {
    return if (left) #rotl(x, n) else #rotr(x, n);
}

fn rev(x: u128) u128 {
    return #bit_reverse(x);
}

fn hash_of(x: u128) u64 {
    return #hash(x);
}

fn to_f64(x: u128) u64 {
    return #bit_cast(u64, x as f64);
}

fn to_f64_signed(x: i128) u64 {
    return #bit_cast(u64, x as f64);
}

fn to_f32(x: u128) u32 {
    return #bit_cast(u32, x as f32);
}

fn to_f32_signed(x: i128) u32 {
    return #bit_cast(u32, x as f32);
}

fn pick(x: i128) Pick {
    return x as Pick;
}

pub fn main() void {
    const min: i128 = -(1 << 127);
    io.println($"{abs_of(-5)} {abs_of(min)} {abs_of(3)}");

    const one: u128 = 1;
    const x: u128 = 0x0123_4567_89ab_cdef_fedc_ba98_7654_3210;
    io.println($"{rot(one, 1, true)} {rot(one, 64, true)} {rot(one, 0, true)} {rot(one, 1, false)} {rot(x, 200, true) == rot(x, 72, true)} {rot(rot(x, 77, true), 77, false) == x} {rot(x, 64, false) == (x << 64 | x >> 64)}");
    io.println($"{rev(one) == one << 127} {rev(rev(x)) == x}");

    // u128 转 f64：0、1、2^64、2^64 + 2^11（正好一半，舍到偶数）、再加 1（粘滞位让它进位）、2^127、最大值（舍入到 2^128）
    const two64: u128 = 1 << 64;
    io.println($"{to_f64(0)} {to_f64(1)} {to_f64(two64)} {to_f64(two64 + (1 << 11))} {to_f64(two64 + (1 << 11) + 1)} {to_f64(1 << 127)} {to_f64(~(0 as u128)) == to_f64(1 << 127) + (1 << 52)}");
    io.println($"{to_f64_signed(-1)} {to_f64_signed(min)} {to_f64_signed(-(1 << 64) - (1 << 11) - 1)} {to_f64_signed(1000 << 32) >> 32}");
    io.println($"{to_f32(~(0 as u128))} {to_f32(1 << 100)} {to_f32_signed(-3)}");

    var seen: u32 = 0;
    const vs = [_]i128{ 5, 1 };
    for v in vs {
        if (pick(v) == .b) seen += 1;
    }
    io.println($"{#tag_name(pick(5))} {seen == 1} {hash_of(x) == hash_of(rot(rot(x, 3, true), 3, false)) and hash_of(x) != hash_of(x + 1)}");
}

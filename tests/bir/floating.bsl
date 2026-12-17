// 双路径同时检查计算结果和位模式，尤其是无序比较、负零与转换边界。
import std.io;
import builtin;

const bias: f32 = 0.25;

@inline(.never)
fn arithmetic(x: f32, y: f32) f32 {
    var value = -(x - y);
    value *= 3.0;
    value += bias;
    return value / 2.0;
}

@inline(.never)
fn relations(x: f64, y: f64) u32 {
    return (x == y) as u32 + (x != y) as u32 * 2 + (x < y) as u32 * 4 +
        (x <= y) as u32 * 8 + (x > y) as u32 * 16 + (x >= y) as u32 * 32;
}

@inline(.never)
fn negative(x: f32) u32 {
    return #bit_cast(u32, -x);
}

@inline(.never)
fn from_bits(bits: u64) f64 {
    return #bit_cast(f64, bits);
}

@inline(.never)
fn signed(x: f64) i32 {
    return x as i32;
}

@inline(.never)
fn unsigned(x: f64) u32 {
    return x as u32;
}

@inline(.never)
fn convert(a: i32, b: u32) f64 {
    return (a as f64) + (b as f64);
}

@inline(.never)
fn half(x: f32) u16 {
    return #bit_cast(u16, x as f16);
}

@inline(.never)
fn bfloat(x: f16) u16 {
    return #bit_cast(u16, x as bf16);
}

@inline(.never)
fn widen(x: bf16) f32 {
    return (x as f16) as f32;
}

@inline(.never)
fn tiny() u16 {
    const x: f16 = 1.00048828125000000000000000001;
    return #bit_cast(u16, x);
}

@inline(.never)
fn choose(x: f32, y: f64) ?f64 {
    if (x < 0.0) return null;
    return if (x == 0.0) y else x as f64;
}

@inline(.never)
fn update(values: []f32, index: usize) f32 {
    values[index] *= 2.0;
    return values[index];
}

// 循环内外采用相反的浮点模式，验证离开循环后的模式恢复。
@inline(.never)
fn strict_outer(xs: []const f32, seed: f32) f32 {
    var total = seed;
    @float_mode(.fast)
    for x in xs { total += x; }
    return total / seed;
}

@inline(.never)
@float_mode(.fast)
fn fast_outer(xs: []const f32, seed: f32) f32 {
    var total = seed;
    @float_mode(.strict)
    for x in xs { total += x; }
    return total / seed;
}

@inline(.never)
fn encode(x: f32) bf16 {
    return x as bf16;
}

@inline(.never)
fn decode(x: bf16) f32 {
    return x as f32;
}

@inline(.never)
fn roundtrip(x: ?bf16) ?bf16 {
    if (x) |v| return encode(decode(v));
    return null;
}

// 仅 x86_64 检查扩展精度。若先落到 f64，两个差值都会变成零。
@inline(.never)
fn exact_extended() bool {
    if (builtin.arch == "x86_64") {
        const x: f80 = 0.1;
        const y: f128 = 0.1;
        return (x - (0.1 as f64) as f80) < 0.0 and (y - (0.1 as f64) as f128) < 0.0;
    }
    const x: f64 = 0.1;
    return #bit_cast(u64, x) == 0x3fb999999999999a;
}

pub fn main() !void {
    if (arithmetic(2.0, 5.0) != 4.625) return error.arithmetic;
    const nan = from_bits(0x7ff8000000000042);
    const inf = from_bits(0x7ff0000000000000);
    if (relations(nan, nan) != 2 or relations(1.0, nan) != 2) return error.unordered;
    if (relations(-1.0, 0.0) != 14 or relations(inf, 1.0) != 50) return error.order;
    if (relations(-0.0, 0.0) != 41 or negative(0.0) != 0x80000000 or negative(-0.0) != 0) return error.zero;
    if (signed(nan) != 0 or signed(inf) != 2147483647 or signed(-inf) != -2147483648 or signed(-4.75) != -4) return error.signed;
    if (unsigned(nan) != 0 or unsigned(inf) != 4294967295 or unsigned(-1.0) != 0 or unsigned(4.75) != 4) return error.unsigned;
    if (convert(-1, 4294967295) != 4294967294.0) return error.convert;
    if (half(1.5) != 0x3e00 or bfloat(1.5) != 0x3fc0 or widen(1.5) != 1.5 or tiny() != 0x3c01) return error.half;
    if (choose(-1, 9) != null or (choose(0, 9) orelse 0) != 9 or (choose(2, 9) orelse 0) != 2) return error.optional;
    if (roundtrip(null) != null) return error.tag;
    // 中点两侧、进位到无穷、小于最小规格化数和负零。
    if (#bit_cast(u16, encode(#bit_cast(f32, 0x3f808000 as u32))) != 0x3f80) return error.tie_even;
    if (#bit_cast(u16, encode(#bit_cast(f32, 0x3f818000 as u32))) != 0x3f82) return error.tie_odd;
    if (#bit_cast(u16, encode(#bit_cast(f32, 0x7f7fffff as u32))) != 0x7f80) return error.round_inf;
    for i in [0..65536) {
        const bits = i as u16;
        const x = #bit_cast(bf16, bits);
        const y = roundtrip(x);
        if (y == null) return error.lost;
        const actual = #bit_cast(u16, y);
        if ((bits & 0x7fff) > 0x7f80) {
            if ((actual & 0x7fff) <= 0x7f80) return error.lost_nan;
        } else if (actual != bits) return error.roundtrip;
    }
    var data = [_]f32{ 1, 2, 3 };
    if (update(&data, 1) != 4.0 or data[1] != 4.0) return error.memory;
    if (strict_outer(&data, 2.0) != 5.0 or fast_outer(&data, 2.0) != 5.0) return error.mode;
    if (!exact_extended()) return error.extended;
    io.println("floating ok");
}

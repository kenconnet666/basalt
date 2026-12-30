// 显卡的后端（LLVM 23）没有、或者出得不对的运算，每样一行：优化完以后由 selfhost/llvm/spirv/ops.bsl 换掉。都是给 (a, b)、给 u32
pub const count: u32 = 34;

@float_mode(.strict)
pub fn work(k: u32, a: i32, b: i32) u32 {
    const u = #bit_cast(u32, a);
    const w = #bit_cast(u32, b);
    const x = a as f32 * 0.25;
    const y = b as f32 * 0.5;
    return switch (k) {
        0 => bits(a +| b),
        1 => bits(a -| b),
        2 => bits(a *| b), // 积是负的不算溢出
        3 => u +| w,
        4 => u -| w,
        5 => u *| w,
        6 => bits(a <<| (w & 31)),
        7 => u <<| (w & 31),
        8 => bits(#checked_mul(a, b) ?? 7),
        9 => bits(#checked_add(a, b) ?? 7),
        10 => #checked_mul(u, w) ?? 7,
        11 => #clz(a),
        12 => #ctz(a),
        13 => #clz(#trunc(u8, u)) + 100 * #ctz(#trunc(u16, u)),
        14 => if (u > w) u - w else 0, // 优化器认成饱和减
        15 => bits(#trunc(i8, a) *| #trunc(i8, b)),
        16 => u.rotate_left(w & 31),
        17 => u.saturate(u8) as u32,
        18 => #bit_cast(u32, #copy_sign(x, y)),
        19 => #bit_cast(u32, #round(x)), // 正好一半的往远离 0 的方向
        20 => #bit_cast(u32, #round_even(x)),
        21 => #bit_cast(u32, #round(x * y)), // 取整里的减法不许和外面的乘法合成一步
        22 => #bit_cast(u32, (x + y) + (1.5 - x)), // 不许换结合的次序
        23 => #bit_cast(u32, x * y + 0.1), // 乘加不许合成一步
        24 => #bit_cast(u32, x ** 3), // 底数是负的
        25 => #bit_cast(u32, x ** #clz(u) as i32),
        26 => if (x == x) 1 else 0, // 优化器认成“不是 NaN”
        27 => if (x / y != x / y) 1 else 0,
        28 => bits((x * 1e9).saturate(i32)),
        29 => #bit_cast(u32, vector(x, y).z),
        30 => bits(lanes(a, b).y),
        31 => #trunc(u32, #bit_cast(u64, a as i64 *| b as i64) >> 9),
        32 => #bit_cast(u32, #min(x, y) + #max(x, 0)),
        else => bits(a / (b | 1)) ^ bits(a % (b | 1)),
    };
}

fn bits(v: i32) u32 { return #bit_cast(u32, v); }

@float_mode(.strict)
fn vector(x: f32, y: f32) #Vector(3, f32) {
    const v = #Vector(3, f32){ x, y, x - y };
    return #copy_sign(#round(v), v * v - #splat(#Vector(3, f32), 9.0));
}

fn lanes(a: i32, b: i32) #Vector(2, i32) {
    const v = #Vector(2, i32){ a, b };
    return (v *| #Vector(2, i32){ b, a }) -| (v +| v);
}

const Row = struct { a: i32, b: [3]i32, c: ?i32 };

// 指针：先走一格再按下标走（xs[k + 1]）；几处写、几处读被优化器合成一处，写到哪儿、从哪儿读是运行时挑的
//（两个数组、数组里的结构体的不同成员、可空的有没有）——selfhost/llvm/spirv/pointers.bsl
pub fn walked(i: u32, first: i32, second: i32) u32 {
    var xs = [4]i32{ first, 1, 2, 3 };
    var ys = [4]i32{ 4, 5, second, 7 };
    var rows = [2]Row{ .{ .a = 1, .b = .{ 2, 3, 4 }, .c = null }, .{ .a = 5, .b = .{ 6, 7, 8 }, .c = i as i32 } };
    for k in [0 as u32..3) { xs[k + 1] ^= xs[k] +% 1; }
    if (i & 1 == 0) xs[i & 3] = 40 else ys[i >> 1 & 3] = 41;
    if (i % 3 == 0) rows[i & 1].b[i % 3] = 50 else rows[i >> 1 & 1].a = 51;
    if (i % 5 == 0) rows[i & 1].c = 9;
    const got = if (i & 4 == 0) xs[i & 3] else if (i & 2 == 0) ys[i & 3] else rows[i & 1].b[i % 3];
    var h = #bit_cast(u32, got);
    for x in xs { h = h *% 31 +% #bit_cast(u32, x); }
    for x in ys { h = h *% 31 +% #bit_cast(u32, x); }
    for r in rows { h = h *% 31 +% #bit_cast(u32, r.a ^ r.b[0] ^ r.b[1] *% 3 ^ r.b[2] ^ (r.c ?? -1)); }
    return h;
}

//*
IEEE 754 二进制浮点的软件实现：加减乘除、比较、格式之间互转、和整数互转、整数次幂——`Soft(f16)`、`Soft(f32)`、`Soft(f64)`、`Soft(f128)`。
给没有这种浮点指令的目标用：f128（aarch64 的 macOS、Windows、i686 的 C 运行时不带：soft_f128_abi 导出 `__addtf3` 这些），
Cortex-M 的 f32 / f64（M0、M3 没有 FPU，M4F 只有单精度：std.cortex_m 的 builtins 导出 `__aeabi_fadd` 这些）。

照 compiler-rt 的 fp_add_impl / fp_mul_impl / fp_extend_impl / fp_trunc_impl / fp_fixint_impl / int_to_fp_impl 和 comparetf2 写；
除法用逐位的长除法（多算三位再并上余数的粘滞位，舍入和加法共用一套），比 compiler-rt 的牛顿迭代慢，好验证。舍入都是向最近的偶数。
**进出都是位模式（`Rep`），只用整数运算**：这里不能有 `F` 的四则运算（在缺这些函数的目标上会调回自己）。
2026-12-14 由 soft_f128.bsl 泛化来（自己定的：f128 和嵌入式的 f32 / f64 共用一套，宿主上拿硬件的 f32 / f64 逐位对拍）。
*//

// 浮点格式的尾数位数（不算隐含位）
pub fn sig_bits_of(T: type) u32 {
    if (T == f16) {
        return 10;
    } else if (T == bf16) {
        return 7;
    } else if (T == f32) {
        return 23;
    } else if (T == f64) {
        return 52;
    } else if (T == f128) {
        return 112;
    } else {
        #compile_error("soft float formats: f16, bf16, f32, f64, f128");
    }
}

// 移位的位数的类型的宽度：u16 → 4（u4）、u32 → 5、u64 → 6、u128 → 7
fn shift_bits_of(bits: u32) u32 {
    var n: u32 = 0;
    while (((1 as u32) << (n as u5)) < bits) n += 1;
    return n;
}

pub const Soft(F: type) = struct {
    pub const Rep = #Int(.unsigned, #bits(F)); // 位模式
    const SRep = #Int(.signed, #bits(F));
    const Sh = #Int(.unsigned, comptime shift_bits_of(#bits(F)));
    const bits: u32 = #bits(F);
    pub const sig_bits: u32 = comptime sig_bits_of(F);
    const exp_bits: u32 = bits - 1 - sig_bits;
    const max_exp: i32 = ((1 as i32) << (exp_bits as u5)) - 1;
    const bias: i32 = max_exp >> 1;
    const implicit_bit: Rep = (1 as Rep) << (sig_bits as Sh);
    const sig_mask: Rep = implicit_bit - 1;
    pub const sign_bit: Rep = (1 as Rep) << ((bits - 1) as Sh);
    const abs_mask: Rep = sign_bit - 1;
    const inf_rep: Rep = abs_mask ^ sig_mask;
    const quiet_bit: Rep = implicit_bit >> 1;
    const qnan_rep: Rep = inf_rep | quiet_bit;
    pub const one: Rep = (bias as Rep) << (sig_bits as Sh);

    pub fn rep(x: F) Rep {
        return #bit_cast(Rep, x);
    }

    pub fn from_rep(r: Rep) F {
        return #bit_cast(F, r);
    }

    pub fn is_nan(a: Rep) bool {
        return (a & abs_mask) > inf_rep;
    }

    // 移位：位数到位宽及以上的是 0
    fn shl(x: Rep, n: u32) Rep {
        return if (n >= bits) 0 else x << (n as Sh);
    }

    fn shr(x: Rep, n: u32) Rep {
        return if (n >= bits) 0 else x >> (n as Sh);
    }

    // 右移，移掉的位不全是 0 时把最低位置 1（粘滞位）
    fn shr_sticky(x: Rep, n: u32) Rep {
        if (n == 0) return x;
        if (n >= bits) return if (x != 0) 1 else 0;
        const lost = (x << ((bits - n) as Sh)) != 0;
        return (x >> (n as Sh)) | (if (lost) 1 else 0);
    }

    fn exponent_of(r: Rep) i32 {
        return ((r >> (sig_bits as Sh)) & (max_exp as Rep)) as i32;
    }

    // 非规格化数的尾数挪到隐含位上，返回对应的指数（1 - 挪的位数）
    fn normalize(sig: *Rep) i32 {
        const shift = #clz(sig.*) - #clz(implicit_bit);
        sig.* = shl(sig.*, shift);
        return 1 - (shift as i32);
    }

    // 尾数（带三位舍入位）、指数、符号 → 结果：非规格化的先右移，再向最近的偶数舍入（进位会进到指数里，溢出成无穷也对）
    fn round_pack(sig0: Rep, exp0: i32, sign: Rep) Rep {
        var sig = sig0;
        var exp = exp0;
        if (exp >= max_exp) return inf_rep | sign;
        if (exp <= 0) {
            sig = shr_sticky(sig, (1 - exp) as u32);
            exp = 0;
        }
        const rgs = sig & 7;
        var r = ((sig >> 3) & sig_mask) | ((exp as Rep) << (sig_bits as Sh)) | sign;
        if (rgs > 4) r += 1;
        if (rgs == 4) r += r & 1;
        return r;
    }

    // ------------------------------------------------------------ 加减

    pub fn add(a0: Rep, b0: Rep) Rep {
        var a = a0;
        var b = b0;
        const a_abs = a & abs_mask;
        const b_abs = b & abs_mask;
        if (a_abs -% 1 >= inf_rep -% 1 or b_abs -% 1 >= inf_rep -% 1) { // 有 NaN、无穷或者 0
            if (a_abs > inf_rep) return a | quiet_bit;
            if (b_abs > inf_rep) return b | quiet_bit;
            if (a_abs == inf_rep) return if ((a ^ b) == sign_bit) qnan_rep else a; // +∞ + -∞
            if (b_abs == inf_rep) return b;
            if (a_abs == 0) return if (b_abs == 0) a & b else b; // (+0) + (-0) 是 +0
            if (b_abs == 0) return a;
        }
        if (b_abs > a_abs) {
            const t = a;
            a = b;
            b = t;
        }
        var a_exp = exponent_of(a);
        var b_exp = exponent_of(b);
        var a_sig = a & sig_mask;
        var b_sig = b & sig_mask;
        if (a_exp == 0) a_exp = normalize(&a_sig);
        if (b_exp == 0) b_exp = normalize(&b_sig);
        const sign = a & sign_bit;
        const subtraction = ((a ^ b) & sign_bit) != 0;
        a_sig = (a_sig | implicit_bit) << 3; // 多三位：保护位、舍入位、粘滞位
        b_sig = (b_sig | implicit_bit) << 3;
        b_sig = shr_sticky(b_sig, (a_exp - b_exp) as u32);
        if (subtraction) {
            a_sig -= b_sig;
            if (a_sig == 0) return 0; // 正好抵消：+0
            if (a_sig < implicit_bit << 3) {
                const shift = #clz(a_sig) - #clz(implicit_bit << 3);
                a_sig <<= shift as Sh;
                a_exp -= shift as i32;
            }
        } else {
            a_sig += b_sig;
            if (a_sig & (implicit_bit << 4) != 0) {
                a_sig = shr_sticky(a_sig, 1);
                a_exp += 1;
            }
        }
        return round_pack(a_sig, a_exp, sign);
    }

    pub fn sub(a: Rep, b: Rep) Rep {
        return add(a, b ^ sign_bit);
    }

    pub fn neg(a: Rep) Rep {
        return a ^ sign_bit;
    }

    // ------------------------------------------------------------ 乘

    // 位宽 × 位宽 → 两倍：[高, 低]（按半宽拆开乘，乘积都装得下；不要更宽的整数）
    fn wide_mul(a: Rep, b: Rep) [2]Rep {
        const h: Sh = (bits / 2) as Sh;
        const m: Rep = ((1 as Rep) << h) - 1;
        const a0 = a & m;
        const a1 = a >> h;
        const b0 = b & m;
        const b1 = b >> h;
        const p00 = a0 *% b0; // 半宽乘半宽装得下；*% 不带 debug 档的溢出检查（M0 上那个检查本身要调 __aeabi_lmul）
        const p01 = a0 *% b1;
        const p10 = a1 *% b0;
        const p11 = a1 *% b1;
        const mid = (p00 >> h) + (p01 & m) + (p10 & m);
        return .{ p11 + (p01 >> h) + (p10 >> h) + (mid >> h), (p00 & m) | (mid << h) };
    }

    pub fn mul(a: Rep, b: Rep) Rep {
        const sign = (a ^ b) & sign_bit;
        const a_abs = a & abs_mask;
        const b_abs = b & abs_mask;
        var a_exp = exponent_of(a);
        var b_exp = exponent_of(b);
        var a_sig = a & sig_mask;
        var b_sig = b & sig_mask;
        if (a_exp == 0 or a_exp == max_exp or b_exp == 0 or b_exp == max_exp) {
            if (a_abs > inf_rep) return a | quiet_bit;
            if (b_abs > inf_rep) return b | quiet_bit;
            if (a_abs == inf_rep) return if (b_abs != 0) a_abs | sign else qnan_rep; // ∞ × 0
            if (b_abs == inf_rep) return if (a_abs != 0) b_abs | sign else qnan_rep;
            if (a_abs == 0 or b_abs == 0) return sign;
            if (a_exp == 0) a_exp = normalize(&a_sig);
            if (b_exp == 0) b_exp = normalize(&b_sig);
        }
        // 一个尾数先左移指数的位数：乘积的最高位落在高半的隐含位上，或者它下面一位
        const p = wide_mul(a_sig | implicit_bit, (b_sig | implicit_bit) << (exp_bits as Sh));
        var hi = p[0];
        var lo = p[1];
        var exp = a_exp + b_exp - bias;
        if (hi & implicit_bit != 0) { // 乘积在 [2, 4)
            exp += 1;
        } else {
            hi = (hi << 1) | (lo >> ((bits - 1) as Sh));
            lo <<= 1;
        }
        // 换成和加法一样的形式：隐含位往上挪三位、下面 3 位是舍入位，低半剩下的并成粘滞位
        const sig = (hi << 3) | (lo >> ((bits - 3) as Sh)) | (if ((lo << 3) != 0) 1 else 0);
        return round_pack(sig, exp, sign);
    }

    // ------------------------------------------------------------ 除

    pub fn div(a: Rep, b: Rep) Rep {
        const sign = (a ^ b) & sign_bit;
        const a_abs = a & abs_mask;
        const b_abs = b & abs_mask;
        var a_exp = exponent_of(a);
        var b_exp = exponent_of(b);
        var a_sig = a & sig_mask;
        var b_sig = b & sig_mask;
        if (a_exp == 0 or a_exp == max_exp or b_exp == 0 or b_exp == max_exp) {
            if (a_abs > inf_rep) return a | quiet_bit;
            if (b_abs > inf_rep) return b | quiet_bit;
            if (a_abs == inf_rep) return if (b_abs == inf_rep) qnan_rep else a_abs | sign; // ∞ / ∞
            if (b_abs == inf_rep) return sign;
            if (a_abs == 0) return if (b_abs == 0) qnan_rep else sign; // 0 / 0
            if (b_abs == 0) return inf_rep | sign;
            if (a_exp == 0) a_exp = normalize(&a_sig);
            if (b_exp == 0) b_exp = normalize(&b_sig);
        }
        a_sig |= implicit_bit;
        b_sig |= implicit_bit;
        var exp = a_exp - b_exp + bias;
        if (a_sig < b_sig) { // 商在 [1, 2) 里：被除数先翻倍
            a_sig <<= 1;
            exp -= 1;
        }
        // 逐位的长除法：尾数连隐含位再多 3 位，余数不是 0 时并成粘滞位
        var rem = a_sig;
        var q: Rep = 0;
        for _ in [0 .. sig_bits + 4) {
            q <<= 1;
            if (rem >= b_sig) {
                rem -= b_sig;
                q |= 1;
            }
            rem <<= 1;
        }
        if (rem != 0) q |= 1;
        return round_pack(q, exp, sign);
    }

    // ------------------------------------------------------------ 比较

    // compiler-rt 的 __lesf2 / __gesf2：小于是 -1、等于是 0、大于是 1；有 NaN 时给 if_unordered（le 给 1、ge 给 -1，都表示“不成立”）
    pub fn compare(a: Rep, b: Rep, if_unordered: i32) i32 {
        if ((a & abs_mask) > inf_rep or (b & abs_mask) > inf_rep) return if_unordered;
        if (((a | b) & abs_mask) == 0) return 0; // +0 和 -0 相等
        const ai = #bit_cast(SRep, a);
        const bi = #bit_cast(SRep, b);
        if ((ai & bi) >= 0) { // 至少一个不是负的：按有符号整数比
            return if (ai < bi) -1 else if (ai == bi) 0 else 1;
        }
        return if (ai > bi) -1 else if (ai == bi) 0 else 1; // 都是负的：反过来
    }

    pub fn unordered(a: Rep, b: Rep) bool {
        return (a & abs_mask) > inf_rep or (b & abs_mask) > inf_rep;
    }

    // ------------------------------------------------------------ 和别的浮点格式互转

    // 窄的格式（Src 的位模式）→ 这个格式：都是精确的
    pub fn extend(Src: type, x: #Int(.unsigned, #bits(Src))) Rep {
        const m: u32 = comptime sig_bits_of(Src);
        const e: u32 = #bits(Src) - 1 - m;
        const src_bias: i32 = ((1 as i32) << ((e - 1) as u5)) - 1;
        const a = x as Rep;
        // bf16 和 f32 的指数范围相同，次正规数扩展后仍是次正规数。
        if (bias == src_bias) return shl(a, sig_bits - m);
        const src_min_normal: Rep = (1 as Rep) << (m as Sh);
        const src_inf: Rep = (((1 as Rep) << (e as Sh)) - 1) << (m as Sh);
        const src_sign: Rep = (1 as Rep) << ((#bits(Src) - 1) as Sh);
        const a_abs = a & (src_sign - 1);
        var r: Rep = 0;
        if (a_abs -% src_min_normal < src_inf -% src_min_normal) { // 规格化数
            r = shl(a_abs, sig_bits - m) + (((bias - src_bias) as Rep) << (sig_bits as Sh));
        } else if (a_abs >= src_inf) { // 无穷、NaN：尾数原样挪过去（安静位也是）
            r = inf_rep | shl(a_abs & (src_min_normal - 1), sig_bits - m);
        } else if (a_abs != 0) { // 非规格化数：在宽的格式里是规格化的
            const scale = #clz(a_abs) - #clz(src_min_normal);
            r = shl(a_abs, sig_bits - m + scale) ^ implicit_bit;
            r |= ((bias - src_bias - (scale as i32) + 1) as Rep) << (sig_bits as Sh);
        }
        if (a & src_sign != 0) r |= sign_bit;
        return r;
    }

    // 这个格式 → 窄的格式 Dst（它的位模式），向最近的偶数舍入
    pub fn trunc(Dst: type, a: Rep) #Int(.unsigned, #bits(Dst)) {
        const m: u32 = comptime sig_bits_of(Dst);
        const e: u32 = #bits(Dst) - 1 - m;
        const a_abs = a & abs_mask;
        const dst_bias: i32 = ((1 as i32) << ((e - 1) as u5)) - 1;
        const dst_inf_exp: Rep = ((1 as Rep) << (e as Sh)) - 1;
        const round_mask = shl(1, sig_bits - m) - 1;
        const halfway = shl(1, sig_bits - m - 1);
        const underflow = ((bias + 1 - dst_bias) as Rep) << (sig_bits as Sh); // 结果最小的规格化数
        const overflow = ((bias + (dst_inf_exp as i32) - dst_bias) as Rep) << (sig_bits as Sh); // 结果的无穷
        var r: Rep = 0; // 结果的位模式在低位
        // 指数相同的格式直接舍入尾数，包括零和次正规数，不能补隐含整数位。
        if (a_abs < overflow and (bias == dst_bias or a_abs >= underflow)) {
            var x = shr(a_abs, sig_bits - m) - (((bias - dst_bias) as Rep) << (m as Sh));
            const round_bits = a_abs & round_mask;
            if (round_bits > halfway) x += 1;
            if (round_bits == halfway) x += x & 1;
            r = x;
        } else if (a_abs > inf_rep) { // NaN：安静的，尾数的高位留下
            const payload = shr(a_abs & (quiet_bit - 1), sig_bits - m) & (((1 as Rep) << ((m - 1) as Sh)) - 1);
            r = (dst_inf_exp << (m as Sh)) | ((1 as Rep) << ((m - 1) as Sh)) | payload;
        } else if (a_abs >= overflow) {
            r = dst_inf_exp << (m as Sh);
        } else { // 结果是非规格化数或者 0
            const shift = (bias - dst_bias + 1 - exponent_of(a_abs)) as u32;
            if (shift <= sig_bits) {
                const d = shr_sticky((a & sig_mask) | implicit_bit, shift);
                var x = shr(d, sig_bits - m);
                const round_bits = d & round_mask;
                if (round_bits > halfway) x += 1;
                if (round_bits == halfway) x += x & 1;
                r = x;
            }
        }
        if (a & sign_bit != 0) r |= (1 as Rep) << ((#bits(Dst) - 1) as Sh);
        return #trunc(#Int(.unsigned, #bits(Dst)), r);
    }

    // ------------------------------------------------------------ 和整数互转

    // → 有符号整数 I，向 0 截断；超出范围的饱和（同 compiler-rt），NaN 当成超出
    pub fn to_int(I: type, a: Rep) I {
        const n: u32 = #bits(I);
        const U = #Int(.unsigned, #bits(I));
        const ShU = #Int(.unsigned, comptime shift_bits_of(#bits(I)));
        const max: I = #bit_cast(I, ~(0 as U) >> 1);
        const a_abs = a & abs_mask;
        const negative = a & sign_bit != 0;
        const exp = exponent_of(a_abs) - bias;
        if (exp < 0) return 0;
        if (exp >= (n as i32) - 1 or a_abs > inf_rep) {
            if (a_abs > inf_rep) return max;
            if (negative and exp == (n as i32) - 1 and (a_abs & sig_mask) == 0) return -max - 1; // -2^(n-1) 正好放得下
            return if (negative) -max - 1 else max;
        }
        // exp < n - 1：值装得下 I
        const sig = (a_abs & sig_mask) | implicit_bit;
        const mag: U = if (exp < (sig_bits as i32)) shr(sig, sig_bits - (exp as u32)) as U else (sig as U) << ((exp as u32 - sig_bits) as ShU);
        const v = #bit_cast(I, mag);
        return if (negative) -v else v;
    }

    // → 无符号整数 U，向 0 截断；负数是 0、超出范围的饱和
    pub fn to_uint(U: type, a: Rep) U {
        const n: u32 = #bits(U);
        const ShU = #Int(.unsigned, comptime shift_bits_of(#bits(U)));
        const a_abs = a & abs_mask;
        const exp = exponent_of(a_abs) - bias;
        if (a & sign_bit != 0 or exp < 0) return 0;
        if (exp >= (n as i32) or a_abs > inf_rep) return ~(0 as U);
        const sig = (a_abs & sig_mask) | implicit_bit;
        return if (exp < (sig_bits as i32)) shr(sig, sig_bits - (exp as u32)) as U else (sig as U) << ((exp as u32 - sig_bits) as ShU);
    }

    // 无符号整数 → 这个格式（negative 时带上符号）：装得下尾数的是精确的，再大的向最近的偶数舍入，超出范围是无穷
    pub fn from_uint(U: type, x: U, negative: bool) Rep {
        if (x == 0) return 0;
        const ShU = #Int(.unsigned, comptime shift_bits_of(#bits(U)));
        const sign: Rep = if (negative) sign_bit else 0;
        const exp: u32 = #bits(U) - 1 - #clz(x);
        if ((exp as i32) + bias >= max_exp) return inf_rep | sign; // f16 装不下大的整数
        const biased = (((exp as i32) + bias) as Rep) << (sig_bits as Sh);
        var r: Rep = 0;
        if (exp <= sig_bits) {
            r = (((x as Rep) << ((sig_bits - exp) as Sh)) ^ implicit_bit) + biased;
        } else {
            const shift = exp - sig_bits;
            const round_bits = x & (((1 as U) << (shift as ShU)) - 1);
            const half = (1 as U) << ((shift - 1) as ShU);
            r = (((x >> (shift as ShU)) as Rep) ^ implicit_bit) + biased;
            if (round_bits > half) r += 1;
            if (round_bits == half) r += r & 1;
        }
        return r | sign;
    }

    pub fn from_int(I: type, x: I) Rep {
        const U = #Int(.unsigned, #bits(I));
        const negative = x < 0;
        const mag = if (negative) ~#bit_cast(U, x) +% 1 else #bit_cast(U, x); // 最小值也对
        return from_uint(U, mag, negative);
    }

    // ------------------------------------------------------------ 整数次幂（compiler-rt 的 __powisf2 这些）

    pub fn powi(a0: Rep, b0: i32) Rep {
        const recip = b0 < 0;
        var a = a0;
        var b = b0;
        var r = one;
        while (true) {
            if (b & 1 != 0) r = mul(r, a);
            b = b / 2; // 向 0 截断（同 C）
            if (b == 0) break;
            a = mul(a, a);
        }
        return if (recip) div(one, r) else r;
    }
};

// ---------------------------------------------------------------- 测试：f32 / f64 和宿主的硬件逐位比，f128 和 C 运行时自带的比

// 测试用的输入（位模式）：特殊值，再加上各种指数（含非规格化、快溢出的）、各种尾数的随机数
fn sample(F: type, i: usize, s: *u64) Soft(F).Rep {
    const S = Soft(F);
    const R = S.Rep;
    const special = [_]R{ 0, S.sign_bit, S.inf_rep, S.inf_rep | S.sign_bit, S.qnan_rep, S.one, S.one | S.sign_bit, 1, S.sig_mask, S.implicit_bit, S.inf_rep - 1, S.implicit_bit | 1 };
    if (i < special.len) return special[i];
    var r: R = 0;
    for _ in [0 .. (#bits(F) + 63) / 64) {
        s.* ^= s.* << 13;
        s.* ^= s.* >> 7;
        s.* ^= s.* << 17;
        r = (if (#bits(F) > 64) r << 32 << 32 else 0) | (#trunc(R, s.* as u128));
    }
    const pick = s.* % 8;
    const span: u64 = #min(600, (S.max_exp as u64) - 2);
    if (pick < 6) { // 多数落在不会溢出的指数上，乘除也测得到
        const e = (S.bias as u64) - span / 2 + ((s.* >> 20) % span);
        r = (r & (S.sign_bit | S.sig_mask)) | ((e as R) << (S.sig_bits as S.Sh));
    } else if (pick == 6) { // 非规格化
        r &= S.sign_bit | (S.sig_mask >> (((s.* >> 32) % (S.sig_bits as u64)) as S.Sh));
    }
    return r;
}

// 位模式一样；NaN 只比是不是 NaN（payload 各家给的不一样）
fn same(F: type, x: Soft(F).Rep, y: F) bool {
    const S = Soft(F);
    const ny = y != y;
    if (S.is_nan(x) or ny) return S.is_nan(x) and ny;
    return x == S.rep(y);
}

// 四则运算和比较：和 F 本来的运算（宿主的硬件 / C 运行时）逐位比
fn check_ops(F: type, rounds: usize) anyerror!void {
    const S = Soft(F);
    var s: u64 = 0x9e3779b97f4a7c15;
    var t: u64 = 0x2545f4914f6cdd1d;
    for i in [0..rounds) {
        const ar = sample(F, i % 12 + (if (i < 144) 0 else 12), &s);
        const br = sample(F, (i / 12) % 12 + (if (i < 144) 0 else 12), &t);
        const a = S.from_rep(ar);
        const b = S.from_rep(br);
        #expect(same(F, S.add(ar, br), a + b)) catch |err| return err;
        #expect(same(F, S.sub(ar, br), a - b)) catch |err| return err;
        #expect(same(F, S.mul(ar, br), a * b)) catch |err| return err;
        #expect(same(F, S.div(ar, br), a / b)) catch |err| return err;
        #expect((S.compare(ar, br, 1) < 0) == (a < b)) catch |err| return err;
        #expect((S.compare(ar, br, 1) <= 0) == (a <= b)) catch |err| return err;
        #expect((S.compare(ar, br, -1) > 0) == (a > b)) catch |err| return err;
        #expect((S.compare(ar, br, 1) == 0) == (a == b)) catch |err| return err;
        #expect(S.unordered(ar, br) == (a != a or b != b)) catch |err| return err;
    }
}

test "软浮点 f32、f64：加减乘除和比较，同宿主的硬件逐位一样" {
    check_ops(f32, 20000) catch |err| return err;
    check_ops(f64, 20000) catch |err| return err;
}

test "软浮点 f128：加减乘除和比较，同 C 运行时自带的逐位一样" {
    if (!(builtin.arch == "x86_64")) return; // 对拍要宿主自带的四精度运算
    check_ops(f128, 4000) catch |err| return err;
}

// 预期值直接用 IEEE 754 位模式，避免调用方和对照路径同时落到同一个软件实现。
@inline(.never)
fn half_widths(bits: u16, single: u32, double: u64) bool {
    const h = #bit_cast(f16, bits);
    const s = #bit_cast(f32, single);
    const d = #bit_cast(f64, double);
    return #bit_cast(u32, h as f32) == single and #bit_cast(u64, h as f64) == double and
        #bit_cast(u16, s as f16) == bits and #bit_cast(u16, d as f16) == bits;
}

test "软浮点：格式转换保留半精度的符号、次正规数、最大值和无穷" {
    #expect(half_widths(0x8000, 0x80000000, 0x8000000000000000)) catch |err| return err;
    #expect(half_widths(0x0001, 0x33800000, 0x3e70000000000000)) catch |err| return err;
    #expect(half_widths(0xbe00, 0xbfc00000, 0xbff8000000000000)) catch |err| return err;
    #expect(half_widths(0x7bff, 0x477fe000, 0x40effc0000000000)) catch |err| return err;
    #expect(half_widths(0x7c00, 0x7f800000, 0x7ff0000000000000)) catch |err| return err;
}

test "软浮点：格式 bf16 和 f32 的次正规数、舍入与 NaN" {
    const S = Soft(f32);
    #expect(S.trunc(bf16, 0x00008000) == 0) catch |err| return err;
    #expect(S.trunc(bf16, 0x00008001) == 1) catch |err| return err;
    #expect(S.trunc(bf16, 0x807f8000) == 0x8080) catch |err| return err;
    #expect(S.trunc(bf16, 0x3f808000) == 0x3f80) catch |err| return err;
    #expect(S.trunc(bf16, 0x3f818000) == 0x3f82) catch |err| return err;
    #expect(S.trunc(bf16, 0x7f7fffff) == 0x7f80) catch |err| return err;
    #expect(S.trunc(bf16, 0xff800001) == 0xffc0) catch |err| return err;
    for i in [0..65536) {
        const bits = i as u16;
        const wide = S.extend(bf16, bits);
        #expect(wide == (bits as u32) << 16) catch |err| return err;
        const expected = if (S.is_nan(wide)) bits | 0x40 else bits;
        #expect(S.trunc(bf16, wide) == expected) catch |err| return err;
    }
}

test "软浮点：格式之间互转、和整数互转（同宿主的转换比）" {
    const S32 = Soft(f32);
    const S64 = Soft(f64);
    var s: u64 = 0x1234567887654321;
    for i in [0..20000) {
        const d = S64.from_rep(sample(f64, i, &s));
        const f = d as f32;
        // f64 ↔ f32 ↔ f16
        #expect(S64.trunc(f32, S64.rep(d)) == S32.rep(f) or f != f) catch |err| return err;
        #expect(same(f64, S64.extend(f32, S32.rep(f)), f as f64)) catch |err| return err;
        const h = f as f16;
        #expect(S32.trunc(f16, S32.rep(f)) == #bit_cast(u16, h) or h != h) catch |err| return err;
        #expect(same(f32, S32.extend(f16, #bit_cast(u16, h)), h as f32)) catch |err| return err;
        // 整数 → 浮点：64 位的整数进 f64、f32 要舍入
        const n: i64 = #bit_cast(i64, s);
        const k: i32 = #trunc(i32, n);
        #expect(same(f64, S64.from_int(i64, n), n as f64) and same(f32, S32.from_int(i64, n), n as f32)) catch |err| return err;
        #expect(same(f64, S64.from_int(i32, k), k as f64) and same(f32, S32.from_int(i32, k), k as f32)) catch |err| return err;
        #expect(same(f64, S64.from_uint(u64, s, false), s as f64) and same(f32, S32.from_uint(u64, s, false), s as f32)) catch |err| return err;
        // 浮点 → 整数：范围里的向 0 截断（范围外的各家不一样，不比）
        if (d == d and d > -9.0e18 and d < 9.0e18) (#expect(S64.to_int(i64, S64.rep(d)) == (d as i64)) catch |err| return err);
        if (d == d and d > -2.1e9 and d < 2.1e9) (#expect(S64.to_int(i32, S64.rep(d)) == (d as i32)) catch |err| return err);
        if (f == f and f > -2.1e9 and f < 2.1e9) (#expect(S32.to_int(i32, S32.rep(f)) == (f as i32)) catch |err| return err);
        if (d == d and d >= 0 and d < 1.8e19) (#expect(S64.to_uint(u64, S64.rep(d)) == (d as u64)) catch |err| return err);
        if (f == f and f >= 0 and f < 4.2e9) (#expect(S32.to_uint(u32, S32.rep(f)) == (f as u32)) catch |err| return err);
    }
    #expect(S64.to_int(i32, S64.rep(1.0e300)) == 2147483647 and S64.to_int(i32, S64.rep(-1.0e300)) == -2147483648) catch |err| return err;
    #expect(S32.to_uint(u32, S32.rep(-3.5)) == 0) catch |err| return err;
    const two = S64.from_int(i32, 2);
    #expect(S64.powi(two, 10) == S64.rep(1024.0) and S64.powi(two, -2) == S64.rep(0.25)) catch |err| return err;
}

test "软浮点 f128：和 f16 / f32 / f64 互转、和整数互转（同 C 运行时自带的比）" {
    if (!(builtin.arch == "x86_64")) return;
    const S = Soft(f128);
    var s: u64 = 0x1234567887654321;
    for i in [0..3000) {
        const ar = sample(f128, i, &s);
        const a = S.from_rep(ar);
        const d: f64 = a as f64;
        #expect(S.trunc(f64, ar) == #bit_cast(u64, d) or d != d) catch |err| return err;
        #expect(same(f128, S.extend(f64, #bit_cast(u64, d)), d as f128)) catch |err| return err;
        const f: f32 = a as f32;
        #expect(S.trunc(f32, ar) == #bit_cast(u32, f) or f != f) catch |err| return err;
        #expect(same(f128, S.extend(f32, #bit_cast(u32, f)), f as f128)) catch |err| return err;
        const h: f16 = a as f16;
        #expect(S.trunc(f16, ar) == #bit_cast(u16, h) or h != h) catch |err| return err;
        #expect(same(f128, S.extend(f16, #bit_cast(u16, h)), h as f128)) catch |err| return err;
        // 整数 → f128 → 整数：64 位的是精确的，128 位的大数要舍入（和自带的比）
        const n: i64 = #bit_cast(i64, s);
        const x = S.from_int(i64, n);
        #expect(same(f128, x, n as f128) and S.to_int(i64, x) == n) catch |err| return err;
        #expect(S.to_uint(u64, x) == (if (n < 0) 0 else (n as u64))) catch |err| return err;
        const w: i128 = ((n as i128) << 50) + (i as i128);
        #expect(same(f128, S.from_int(i128, w), w as f128) and same(f128, S.from_uint(u128, #bit_cast(u128, w), false), #bit_cast(u128, w) as f128)) catch |err| return err;
        #expect(S.to_int(i128, S.from_int(i128, w)) == (S.from_rep(S.from_int(i128, w)) as i128)) catch |err| return err;
        // 小数向 0 截断
        #expect(S.to_int(i64, S.div(x, S.from_int(i32, 3))) == ((S.from_rep(x) / 3) as i64)) catch |err| return err;
    }
    const two = S.from_int(i32, 2);
    #expect(S.powi(two, 10) == S.from_int(i32, 1024) and S.powi(two, -2) == ((S.bias - 2) as u128) << 112) catch |err| return err;
}

import builtin;

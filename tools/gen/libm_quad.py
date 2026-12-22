"""f128 数学函数（std/crt/libm/quad.bsl）用的常数和表：std/crt/libm/quad_tables.bsl。mpmath 按足够的精度算，舍入到 f128 写成 40 位有效数字的十进制
（编译器把十进制字面量按精确的有理数舍入一次到 f128，36 位以上就能还原出同一个值）。
双字的常数（hi + lo）：hi 是正确舍入的值，lo 是余下的部分再舍入；约化用的常数按要乘的整数的位数截短（乘出来是精确的）。
改了要哪些常数后重新跑：python tools/gen/libm_quad.py
"""
from pathlib import Path

import mpmath

import bsl_fmt

OUT = Path(__file__).resolve().parents[2] / "std" / "crt" / "libm" / "quad_tables.bsl"
mpmath.mp.prec = 600


def round_bits(v, bits):
    """v 舍入到 bits 位有效数字（就近、一样近取偶），返回 mpf（精确）"""
    if v == 0:
        return mpmath.mpf(0)
    sign, man, exp, bc = mpmath.mpf(v)._mpf_
    if bc > bits:
        shift = bc - bits
        r = man >> shift
        rem = man - (r << shift)
        half = 1 << (shift - 1)
        if rem > half or (rem == half and r & 1):
            r += 1
        man, exp = r, exp + shift
    x = mpmath.mpf(man) * mpmath.mpf(2) ** exp
    return -x if sign else x


def q(v):
    """f128 的值（113 位）"""
    return round_bits(v, 113)


def lit(v):
    """f128 的值写成十进制字面量：40 位有效数字够还原"""
    v = q(v)
    if v == 0:
        return "0.0"
    s = mpmath.nstr(v, 40, min_fixed=0, max_fixed=0)
    if "e" not in s:
        s += "e+00"
    mant, ex = s.split("e")
    if "." not in mant:
        mant += ".0"
    s = f"{mant}e{int(ex):+03d}"
    # 负的写成 0.0 - x：无类型的常量先精确地减、再舍入一次。写成 -x 时字面量先落到 f128、取负以后旧的编译器（种子）不当它是常量
    return f"0.0 - {s[1:]}" if s.startswith("-") else s


def dw(v):
    hi = q(v)
    lo = q(v - hi)
    return hi, lo


def split(v, bits):
    """v 拆成三段：前两段各 bits 位（乘上不超过 113 - bits 位的整数是精确的），第三段 113 位"""
    a = round_bits(v, bits)
    b = round_bits(v - a, bits)
    c = q(v - a - b)
    return a, b, c


def two_over_pi_words(n):
    """2/π 的二进制小数，从小数点后第一位起每 64 位一个字"""
    with mpmath.workprec(64 * n + 128):
        x = mpmath.mpf(2) / mpmath.pi
        bits = int(mpmath.floor(x * mpmath.mpf(2) ** (64 * n)))
    return [(bits >> (64 * (n - 1 - k))) & ((1 << 64) - 1) for k in range(n)]


def main():
    out = [
        "// 自动生成（tools/gen/libm_quad.py，mpmath 算的）：f128 数学函数（quad.bsl）的常数和表。不要手改",
        "// 双字（hi + lo）的写成 [2]f128；约化用的常数拆成几段（前几段的位数少：乘上整数是精确的）",
        "",
    ]

    def const(name, v, comment):
        out.append(f"pub const {name}: f128 = {lit(v)}; // {comment}")

    def const_dw(name, v, comment):
        hi, lo = dw(v)
        out.append(f"pub const {name} = [2]f128{{ {lit(hi)}, {lit(lo)} }}; // {comment}")

    ln2 = mpmath.log(2)
    pi = mpmath.pi
    const_dw("ln2", ln2, "ln 2")
    a, b, _ = split(ln2, 98)
    const("ln2_1", a, "ln 2 的前 98 位：乘上 15 位以内的整数（指数）是精确的")
    const("ln2_2", b, "再 98 位")
    a, b, c = split(ln2 / 64, 92)
    const("ln2_64_1", a, "ln2/64 的前 92 位：乘上 21 位以内的整数是精确的")
    const("ln2_64_2", b, "再 92 位")
    const("ln2_64_3", c, "余下的")
    const("inv_ln2_64", 64 / ln2, "64/ln2")
    const_dw("inv_ln2", 1 / ln2, "1/ln2")
    const_dw("inv_ln10", 1 / mpmath.log(10), "1/ln10")
    a, b, _ = split(mpmath.log10(2), 98)
    const("lg2_1", a, "log10(2) 的前 98 位")
    const("lg2_2", b, "再 98 位")
    const_dw("pi", pi, "π")
    const_dw("pi_2", pi / 2, "π/2")
    out.append("")

    out.append("// exp 的多项式：e^r - 1 - r = r²·(1/2! + r/3! + … + r^11/13!)，|r| ≤ ln2/128")
    out.append("pub const exp_c = [_]f128{")
    for n in range(2, 14):
        out.append(f"    {lit(1 / mpmath.factorial(n))},")
    out.append("};")
    out.append("")
    out.append("// 2·atanh(s) = 2s + 2s³·(1/3 + s²/5 + … + s^12/15)，|s| ≤ 1/256")
    out.append("pub const log_c = [_]f128{")
    for n in range(3, 17, 2):
        out.append(f"    {lit(mpmath.mpf(1) / n)},")
    out.append("};")
    out.append("")
    out.append("// sin r = r + r³·(-1/3! + r²/5! - … + r^28/31!)，|r| ≤ π/4")
    out.append("pub const sin_c = [_]f128{")
    for k in range(1, 16):
        out.append(f"    {lit((-1) ** k / mpmath.factorial(2 * k + 1))},")
    out.append("};")
    out.append("")
    out.append("// cos r = 1 - r²/2 + r⁴·(1/4! - r²/6! + … + r^26/30!)")
    out.append("pub const cos_c = [_]f128{")
    for k in range(2, 16):
        out.append(f"    {lit((-1) ** k / mpmath.factorial(2 * k))},")
    out.append("};")
    out.append("")
    out.append("// atan u = u + u³·(-1/3 + u²/5 - … + u^16/19)，|u| ≤ 1/128")
    out.append("pub const atan_c = [_]f128{")
    for k in range(1, 10):
        out.append(f"    {lit(mpmath.mpf((-1) ** k) / (2 * k + 1))},")
    out.append("};")
    out.append("")

    out.append("// 2^(j/64)，j = 0…63")
    out.append("pub const exp2_tab = [64][2]f128{")
    for j in range(64):
        hi, lo = dw(mpmath.mpf(2) ** (mpmath.mpf(j) / 64))
        out.append(f"    .{{ {lit(hi)}, {lit(lo)} }},")
    out.append("};")
    out.append("")
    out.append("// ln(1 + j/64)，j = 0…63")
    out.append("pub const log_tab = [64][2]f128{")
    for j in range(64):
        hi, lo = dw(mpmath.log(1 + mpmath.mpf(j) / 64))
        out.append(f"    .{{ {lit(hi)}, {lit(lo)} }},")
    out.append("};")
    out.append("")
    out.append("// atan(j/64)，j = 0…64")
    out.append("pub const atan_tab = [65][2]f128{")
    for j in range(65):
        hi, lo = dw(mpmath.atan(mpmath.mpf(j) / 64))
        out.append(f"    .{{ {lit(hi)}, {lit(lo)} }},")
    out.append("};")
    out.append("")

    n = 262  # 指数最大 16271（113 位的整数尾数）：要到第 16270 + 384 位
    words = two_over_pi_words(n)
    out.append("// 2/π 的二进制小数，从小数点后第一位起每 64 位一格（Payne–Hanek 约化，最大的 f128 要到第 16654 位）")
    out.append(f"pub const two_over_pi = [{n}]u64{{")
    for i in range(0, n, 4):
        out.append("    " + ", ".join(f"0x{w:016x}" for w in words[i:i + 4]) + ",")
    out.append("};")
    out.append("")
    OUT.write_text("\n".join(out), encoding="utf-8", newline="\n")
    bsl_fmt.fmt(OUT)
    print(f"{OUT}: {len(out)} lines")


if __name__ == "__main__":
    main()

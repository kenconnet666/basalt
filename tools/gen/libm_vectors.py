"""数学函数的测试向量（std/crt/libm/vectors.bsl）：mpmath 按足够的精度算出正确舍入的结果，测试要求 1 ulp 以内。

输入照各函数的难处挑：均匀的、对数分布的大小、π/2 的整数倍附近（三角函数的约化）、很大的（Payne–Hanek）、特殊值。
固定的随机种子：重新生成时结果一样。改了要哪些函数、哪些输入后重新跑：python tools/gen/libm_vectors.py
"""
import math
import random
import struct
from pathlib import Path

import mpmath

import bsl_fmt

OUT = Path(__file__).resolve().parents[2] / "std" / "crt" / "libm" / "vectors.bsl"


def bits64(x):
    return struct.unpack("<Q", struct.pack("<d", x))[0]


def bits32(x):
    return struct.unpack("<I", struct.pack("<f", x))[0]


def to32(x):
    try:
        return struct.unpack("<f", struct.pack("<f", x))[0]
    except OverflowError:  # 超出 f32 的范围：舍入成无穷
        return math.copysign(math.inf, x)


def correctly_rounded(fn, args, single):
    """fn 在 args 上的值，舍入到 f64（single 时到 f32）；mpmath 的精度按参数的大小加（大的参数约化要多的位）"""
    biggest = max((abs(a) for a in args if math.isfinite(a)), default=1.0)
    extra = int(math.log2(biggest)) if biggest > 1 else 0
    with mpmath.workprec(256 + extra):
        v = fn(*[mpmath.mpf(a) for a in args])
        if isinstance(v, mpmath.mpc):
            return float("nan")
        r = float(v)  # mpmath 的 float() 是正确舍入到 f64
        if single:
            # 先到 f64 再到 f32 是两次舍入：在 f32 的两个相邻值的中点附近时按高精度的值定
            r32 = to32(r)
            lo, hi = sorted((r32, math.nextafter(r32, math.inf) if r32 < r else math.nextafter(r32, -math.inf)))
            mid = (mpmath.mpf(lo) + mpmath.mpf(hi)) / 2
            r = lo if v < mid else hi if v > mid else r32
            return to32(r)
        return r


def inputs_trig(rng, single):
    xs = [0.0, -0.0, 1e-300 if not single else 1e-40, 0.5, 1.0, 2.0, 3.0, 1e5, 1e10, 1e22]
    xs += [rng.uniform(-math.pi, math.pi) for _ in range(120)]
    for _ in range(60):  # π/2 的整数倍附近
        k = rng.randint(1, 2000)
        x = k * math.pi / 2
        for _ in range(rng.randint(0, 3)):
            x = math.nextafter(x, math.inf)
        xs.append(x if rng.random() < 0.5 else -x)
    xs += [10 ** rng.uniform(-10, 3) * rng.choice((1, -1)) for _ in range(60)]
    xs += [10 ** rng.uniform(3, 38 if single else 300) * rng.choice((1, -1)) for _ in range(60)]
    return xs


def inputs_exp(rng, single):
    lo, hi = (-103.9, 88.7) if single else (-745.1, 709.78)
    xs = [0.0, -0.0, 1.0, -1.0, 0.5, 1e-20, -1e-20, hi, lo]
    xs += [rng.uniform(lo, hi) for _ in range(150)]
    xs += [10 ** rng.uniform(-12, 0) * rng.choice((1, -1)) for _ in range(60)]
    xs += [k * math.log(2) * (1 + rng.uniform(-1e-9, 1e-9)) for k in range(-20, 21)]
    return xs


def inputs_exp2(rng, single):
    lo, hi = (-149.9, 127.9) if single else (-1074.9, 1023.9)
    xs = [0.0, 1.0, -1.0, 0.5, 10.0, -10.5, 1e-20, hi, lo]
    xs += [rng.uniform(lo, hi) for _ in range(150)]
    xs += [rng.uniform(-1, 1) for _ in range(60)]
    xs += [rng.randint(-60, 60) + rng.choice((0.0, 1 / 256, 1 / 512, 1 / 3)) for _ in range(40)]
    return xs


def inputs_log(rng, single):
    lo, hi = (-44, 38) if single else (-307, 308)
    xs = [1.0, 2.0, 10.0, 0.5, 1e-310 if not single else 1e-40, 5e-324 if not single else 1e-45]
    xs += [10 ** rng.uniform(lo, hi) for _ in range(150)]
    xs += [1 + 10 ** rng.uniform(-15, -0.3) * rng.choice((1, -1)) for _ in range(80)]
    xs += [rng.uniform(0.5, 2) for _ in range(40)]
    return xs


def inputs_atan(rng, single):
    xs = [0.0, -0.0, 1.0, -1.0, 0.4375, 0.6875, 1.1875, 2.4375, 1e30, -1e30]
    xs += [10 ** rng.uniform(-10, 20) * rng.choice((1, -1)) for _ in range(150)]
    xs += [rng.uniform(-3, 3) for _ in range(80)]
    return xs


def inputs_asin(rng, single):
    xs = [0.0, -0.0, 1.0, -1.0, 0.5, -0.5, 0.975, 1e-20, -1e-10]
    xs += [rng.uniform(-1, 1) for _ in range(150)]
    xs += [(1 - 10 ** rng.uniform(-15 if not single else -7, -0.3)) * rng.choice((1, -1)) for _ in range(60)]
    xs += [10 ** rng.uniform(-12, -0.31) * rng.choice((1, -1)) for _ in range(40)]
    return xs


def inputs_atan2(rng, single):
    pairs = [(0.0, -1.0), (-0.0, 1.0), (1.0, 0.0), (-1.0, -0.0), (1.0, 1.0), (1e300, 1e-300) if not single else (1e30, 1e-30)]
    for _ in range(250):
        y = 10 ** rng.uniform(-20, 20) * rng.choice((1, -1))
        x = 10 ** rng.uniform(-20, 20) * rng.choice((1, -1))
        pairs.append((y, x))
    for _ in range(60):
        x = rng.uniform(-2, 2)
        pairs.append((rng.uniform(-2, 2), x))
    return pairs


def inputs_pow(rng, single):
    big = 38 if single else 300
    pairs = [(2.0, 10.0), (2.0, 0.5), (10.0, -2.0), (0.5, 3.0), (-2.0, 3.0), (-2.0, -2.0), (1.0000001, 1e7)]
    for _ in range(150):
        pairs.append((10 ** rng.uniform(-10, 10), rng.uniform(-30, 30)))
    for _ in range(50):  # 负数的整数次幂
        pairs.append((-(10 ** rng.uniform(-3, 3)), float(rng.randint(-40, 40))))
    for _ in range(50):  # x 接近 1、|y| 很大
        pairs.append((1 + 10 ** rng.uniform(-12, -2) * rng.choice((1, -1)), 10 ** rng.uniform(2, 12) * rng.choice((1, -1))))
    for _ in range(40):  # 结果接近上溢、下溢
        x = 10 ** rng.uniform(0.1, 3)
        y = rng.uniform(0.9, 1.0) * big * math.log(10) / math.log(x) * rng.choice((1, -1))
        pairs.append((x, y))
    return pairs


def inputs_fmod(rng, single):
    big = 38 if single else 300
    tiny = -44 if single else -320
    pairs = [(5.5, 2.0), (-5.5, 2.0), (1e30, 3.0), (3.0, 1e30), (7.0, 7.0), (-0.0, 1.0)]
    for _ in range(200):
        pairs.append((10 ** rng.uniform(-10, big) * rng.choice((1, -1)), 10 ** rng.uniform(-10, 10) * rng.choice((1, -1))))
    for _ in range(40):  # 次正规数
        pairs.append((10 ** rng.uniform(tiny, tiny + 10), 10 ** rng.uniform(tiny, tiny + 5)))
    return pairs


FUNCS = [
    # 名字、mpmath 的函数、输入
    ("sin", mpmath.sin, inputs_trig),
    ("cos", mpmath.cos, inputs_trig),
    ("tan", mpmath.tan, inputs_trig),
    ("exp", mpmath.exp, inputs_exp),
    ("exp2", lambda x: mpmath.power(2, x), inputs_exp2),
    ("log", mpmath.log, inputs_log),
    ("log2", lambda x: mpmath.log(x, 2), inputs_log),
    ("log10", mpmath.log10, inputs_log),
    ("atan", mpmath.atan, inputs_atan),
    ("asin", mpmath.asin, inputs_asin),
    ("acos", mpmath.acos, inputs_asin),
    ("atan2", mpmath.atan2, inputs_atan2),
    ("pow", mpmath.power, inputs_pow),
    ("fmod", None, inputs_fmod),  # C 的 fmod 是精确的、符号跟着 x（mpmath.fmod 跟着 y、没有 -0）：用 math.fmod
]


# ---------------------------------------------------------------- f128（std/crt/libm/quad.bsl）

F128_INF = 0x7FFF << 112


def to_f128(v):
    """mpf（高精度算的）正确舍入到 f128 的位（次正规数、上溢都照 IEEE）"""
    if mpmath.isnan(v):
        return F128_INF | (1 << 111)
    if mpmath.isinf(v):
        return F128_INF | ((1 << 127) if v < 0 else 0)
    if v == 0:
        return 0
    sign, man, exp, bc = v._mpf_
    top = exp + bc - 1
    if top < -16494 - 2:  # 不到最小的次正规数的一半
        return sign << 127
    if top > 16384:
        return (sign << 127) | F128_INF
    q = max(top - 112, -16382 - 112)  # 舍入到 2^q 的整数倍
    shift = q - exp
    if shift > 0:
        r = man >> shift
        rem = man - (r << shift)
        half = 1 << (shift - 1)
        if rem > half or (rem == half and r & 1):
            r += 1
    else:
        r = man << -shift
    if r >> 113:
        r >>= 1
        q += 1
    s = sign << 127
    if r >> 112 == 0:
        return s | r
    f = q + 112 + 16383
    if f >= 0x7FFF:
        return s | F128_INF
    return s | (f << 112) | (r - (1 << 112))


def from_f128(b):
    """f128 的位 → 精确的 mpf"""
    f = (b >> 112) & 0x7FFF
    frac = b & ((1 << 112) - 1)
    neg = b >> 127
    if f == 0x7FFF:
        return mpmath.nan if frac else (-mpmath.inf if neg else mpmath.inf)
    with mpmath.workprec(256):
        v = mpmath.ldexp(mpmath.mpf(frac if f == 0 else frac | (1 << 112)), (1 if f == 0 else f) - 16383 - 112)
    return -v if neg else v


def q128(v):
    """v 舍入成 f128 的值（mpf）：输入用（转换时精度要够，不然 mpf() 先按默认的 53 位舍入了）"""
    with mpmath.workprec(20000):
        return from_f128(to_f128(mpmath.mpf(v)))


def rand128(rng, lo, hi, signed=True):
    """[lo, hi) 里均匀的 f128"""
    with mpmath.workprec(256):
        v = mpmath.mpf(lo) + (mpmath.mpf(hi) - lo) * mpmath.mpf(rng.getrandbits(120)) / mpmath.mpf(2) ** 120
    return q128(-v if signed and rng.random() < 0.5 else v)


def rand128_log(rng, lo10, hi10, signed=True):
    """10^lo10 … 10^hi10 对数分布的 f128（尾数随机）"""
    with mpmath.workprec(256):
        v = mpmath.power(10, mpmath.mpf(lo10) + (hi10 - lo10) * mpmath.mpf(rng.getrandbits(64)) / 2 ** 64)
        v *= 1 + mpmath.mpf(rng.getrandbits(100)) / mpmath.mpf(2) ** 110
    return q128(-v if signed and rng.random() < 0.5 else v)


def correctly_rounded128(fn, args):
    biggest = max((abs(a) for a in args if mpmath.isfinite(a)), default=mpmath.mpf(1))
    extra = int(mpmath.log(biggest, 2)) if biggest > 1 else 0
    with mpmath.workprec(320 + extra):
        v = fn(*args)
        if isinstance(v, mpmath.mpc):
            return None
        return to_f128(v)


def inputs128_trig(rng):
    xs = [q128(x) for x in (0, 0.5, 1, 2, 3, 1e5, 1e10, 1e22, "1e300", "1e4000", "1.18e4932")]
    xs.append(from_f128(0x3FC6 << 112))  # 2^-57
    xs += [rand128(rng, 0, mpmath.pi) for _ in range(80)]
    with mpmath.workprec(400):
        for _ in range(50):  # π/2 的整数倍附近（最近的几个 f128）
            k = rng.choice((rng.randint(1, 2000), rng.randint(1, 10 ** 15)))
            b = to_f128(k * mpmath.pi / 2) + rng.randint(-2, 2)
            xs.append(from_f128(b | (rng.getrandbits(1) << 127)))
    xs += [rand128_log(rng, -10, 3) for _ in range(40)]
    xs += [rand128_log(rng, 3, 4930) for _ in range(40)]
    return xs


def inputs128_exp(rng):
    xs = [q128(x) for x in (0, 1, -1, 0.5, "1e-36", "-1e-36", 11356, -11432, 11356.5, -11433.4)]
    xs += [rand128(rng, 0, 11356) for _ in range(80)]
    xs += [rand128_log(rng, -30, 0) for _ in range(40)]
    with mpmath.workprec(256):
        xs += [q128(k * mpmath.log(2) * (1 + mpmath.mpf(rng.uniform(-1e-30, 1e-30)))) for k in range(-12, 13)]
    return xs


def inputs128_exp2(rng):
    xs = [q128(x) for x in (0, 1, -1, 0.5, 10, -10.5, "1e-36", 16383.9, -16494.5, -16400)]
    xs += [rand128(rng, 0, 16383) for _ in range(60)]
    xs += [rand128(rng, 0, 1) for _ in range(40)]
    xs += [q128(rng.randint(-60, 60) + rng.choice((0.0, 1 / 256, 1 / 512, 1 / 3))) for _ in range(30)]
    return xs


def inputs128_log(rng):
    xs = [q128(x) for x in (1, 2, 10, 0.5, 1000, "1e-4940", "1e4930")]
    xs.append(from_f128(1))  # 最小的次正规数
    xs += [rand128_log(rng, -4931, 4932, signed=False) for _ in range(80)]
    with mpmath.workprec(256):
        xs += [q128(1 + mpmath.power(10, -rng.uniform(1, 33)) * rng.choice((1, -1))) for _ in range(50)]
    xs += [rand128(rng, 0.5, 2, signed=False) for _ in range(40)]
    return xs


def inputs128_atan(rng):
    xs = [q128(x) for x in (0, 1, -1, 0.4375, 0.6875, 1.1875, 2.4375, "1e40", "-1e40", 0.015625, 0.0078125)]
    xs += [rand128_log(rng, -20, 40) for _ in range(80)]
    xs += [rand128(rng, 0, 3) for _ in range(50)]
    return xs


def inputs128_asin(rng):
    xs = [q128(x) for x in (0, 1, -1, 0.5, -0.5, 0.975, "1e-20", "-1e-10")]
    xs += [rand128(rng, 0, 1) for _ in range(80)]
    with mpmath.workprec(256):
        xs += [q128((1 - mpmath.power(10, -rng.uniform(0.3, 33))) * rng.choice((1, -1))) for _ in range(40)]
    xs += [rand128_log(rng, -30, -0.31) for _ in range(30)]
    return xs


def inputs128_atan2(rng):
    pairs = [(q128(1), q128(1)), (q128(-1), q128(-3)), (q128("1e4000"), q128("1e-4000")), (q128("1e-4000"), q128(-2))]
    pairs += [(rand128_log(rng, -40, 40), rand128_log(rng, -40, 40)) for _ in range(120)]
    pairs += [(rand128(rng, 0, 2), rand128(rng, 0, 2)) for _ in range(40)]
    return pairs


def inputs128_pow(rng):
    pairs = [(q128(2), q128(10)), (q128(2), q128(0.5)), (q128(10), q128(-2)), (q128(-2), q128(3)), (q128(-2), q128(-2))]
    pairs += [(rand128_log(rng, -30, 30, signed=False), rand128(rng, 0, 60)) for _ in range(80)]
    pairs += [(q128(-(10 ** rng.uniform(-3, 3))), q128(rng.randint(-40, 40))) for _ in range(30)]
    with mpmath.workprec(256):
        for _ in range(40):  # x 接近 1、|y| 很大
            x = q128(1 + mpmath.power(10, -rng.uniform(2, 30)) * rng.choice((1, -1)))
            pairs.append((x, rand128_log(rng, 2, 30)))
        for _ in range(30):  # 结果接近上溢、下溢
            x = rand128_log(rng, 0.1, 3, signed=False)
            y = q128(rng.uniform(0.95, 1.0) * 4932 * mpmath.log(10) / mpmath.log(x) * rng.choice((1, -1)))
            pairs.append((x, y))
    return pairs


def inputs128_sqrt(rng):
    xs = [q128(x) for x in (1, 2, 4, 0.5, 10, "1e-4940", "1e4930")]
    xs += [from_f128(1), from_f128(rng.getrandbits(112))]  # 次正规数
    xs += [rand128_log(rng, -4931, 4932, signed=False) for _ in range(80)]
    return xs


FUNCS128 = [
    ("sqrt", mpmath.sqrt, inputs128_sqrt),
    ("exp", mpmath.exp, inputs128_exp),
    ("exp2", lambda x: mpmath.power(2, x), inputs128_exp2),
    ("log", mpmath.log, inputs128_log),
    ("log2", lambda x: mpmath.log(x, 2), inputs128_log),
    ("log10", mpmath.log10, inputs128_log),
    ("sin", mpmath.sin, inputs128_trig),
    ("cos", mpmath.cos, inputs128_trig),
    ("tan", mpmath.tan, inputs128_trig),
    ("atan", mpmath.atan, inputs128_atan),
    ("asin", mpmath.asin, inputs128_asin),
    ("acos", mpmath.acos, inputs128_asin),
    ("atan2", mpmath.atan2, inputs128_atan2),
    ("pow", mpmath.power, inputs128_pow),
]


def inputs128_fma(rng):
    """{a, b, c}：一般的、互相抵消的（c ≈ -a·b）、结果是次正规数的"""
    triples = []
    for _ in range(60):
        triples.append((rand128_log(rng, -30, 30), rand128_log(rng, -30, 30), rand128_log(rng, -30, 30)))
    with mpmath.workprec(400):
        for _ in range(40):
            a, b = rand128_log(rng, -5, 5), rand128_log(rng, -5, 5)
            c = from_f128(to_f128(-a * b) + rng.randint(-3, 3))
            triples.append((a, b, c))
        for _ in range(20):
            a, b = rand128_log(rng, -2470, -2460), rand128_log(rng, -2470, -2460)
            triples.append((a, b, rand128_log(rng, -4940, -4935)))
    return triples


def f128_vectors(rng, out):
    for name, fn, gen in FUNCS128:
        rows = []
        for x in gen(rng):
            args = x if isinstance(x, tuple) else (x,)
            y = correctly_rounded128(fn, args)
            if y is None:
                continue
            rows.append(tuple(to_f128(a) for a in args) + (y,))
        out.append(f"pub const {name}_f128 = [_][{len(rows[0])}]u128{{")
        for row in rows:
            out.append("    .{ " + ", ".join(f"0x{v:032x}" for v in row) + " },")
        out.append("};")
        out.append("")
    out.append("pub const fma_f128 = [_][4]u128{")
    for a, b, c in inputs128_fma(rng):
        exact = mpmath.fadd(mpmath.fmul(a, b, exact=True), c, exact=True)
        out.append("    .{ " + ", ".join(f"0x{to_f128(v):032x}" for v in (a, b, c, exact)) + " },")
    out.append("};")
    out.append("")


def main():
    rng = random.Random(20261217)
    out = [
        "// 自动生成（tools/gen/libm_vectors.py，mpmath 算的正确舍入的结果）：数学函数的测试向量，{ 输入的位, 结果的位 }。不要手改",
        "",
    ]
    for name, fn, gen in FUNCS:
        for single in (False, True):
            rows = []
            for x in gen(rng, single):
                args = x if isinstance(x, tuple) else (x,)
                if single:
                    args = tuple(to32(a) for a in args)
                if fn is None:
                    y = math.fmod(*args)  # 精确：结果放得进参数的格式
                    y = to32(y) if single else y
                else:
                    y = correctly_rounded(fn, args, single)
                if math.isnan(y):
                    continue
                conv = bits32 if single else bits64
                rows.append(tuple(conv(a) for a in args) + (conv(y),))
            width = 32 if single else 64
            digits = width // 4
            n = len(rows[0])
            out.append(f"pub const {name}_f{width} = [_][{n}]u{width}{{")
            for row in rows:
                out.append("    .{ " + ", ".join(f"0x{v:0{digits}x}" for v in row) + " },")
            out.append("};")
            out.append("")
    f128_vectors(rng, out)  # 接在后面：前面的随机数序列不变，f64 / f32 的向量照旧
    OUT.write_text("\n".join(out), encoding="utf-8", newline="\n")
    bsl_fmt.fmt(OUT)
    print(f"{OUT}: {sum(1 for l in out if l.startswith('    .'))} vectors")


if __name__ == "__main__":
    main()

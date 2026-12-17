"""数学函数的测试向量（std/core/math/libm/vectors.bsl）：mpmath 按足够的精度算出正确舍入的结果，测试要求 1 ulp 以内。

输入照各函数的难处挑：均匀的、对数分布的大小、π/2 的整数倍附近（三角函数的约化）、很大的（Payne–Hanek）、特殊值。
固定的随机种子：重新生成时结果一样。改了要哪些函数、哪些输入后重新跑：python tools/gen_libm_vectors.py
"""
import math
import random
import struct
from pathlib import Path

import mpmath

OUT = Path(__file__).resolve().parents[1] / "std" / "core" / "math" / "libm" / "vectors.bsl"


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


def main():
    rng = random.Random(20261217)
    out = [
        "// 自动生成（tools/gen_libm_vectors.py，mpmath 算的正确舍入的结果）：数学函数的测试向量，{ 输入的位, 结果的位 }。不要手改",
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
    OUT.write_text("\n".join(out), encoding="utf-8", newline="\n")
    print(f"{OUT}: {sum(1 for l in out if l.startswith('    .'))} vectors")


if __name__ == "__main__":
    main()

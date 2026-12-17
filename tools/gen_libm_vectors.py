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
    return struct.unpack("<f", struct.pack("<f", x))[0]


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


FUNCS = [
    # 名字、mpmath 的函数、输入
    ("sin", mpmath.sin, inputs_trig),
    ("cos", mpmath.cos, inputs_trig),
    ("tan", mpmath.tan, inputs_trig),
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
                if single:
                    x = to32(x)
                y = correctly_rounded(fn, (x,), single)
                if math.isnan(y):
                    continue
                rows.append((bits32(x), bits32(y)) if single else (bits64(x), bits64(y)))
            width = 32 if single else 64
            digits = width // 4
            out.append(f"pub const {name}_f{width} = [_][2]u{width}{{")
            for a, b in rows:
                out.append(f"    .{{ 0x{a:0{digits}x}, 0x{b:0{digits}x} }},")
            out.append("};")
            out.append("")
    OUT.write_text("\n".join(out), encoding="utf-8", newline="\n")
    print(f"{OUT}: {sum(1 for l in out if l.startswith('    .'))} vectors")


if __name__ == "__main__":
    main()

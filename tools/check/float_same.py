"""随机的浮点算式：编译期算的、debug 跑的、release 跑的，每一位都一样（NaN 只看是不是 NaN）。

    python -X utf8 tools/check/float_same.py --exe build/win-debug/basalt.exe --n 300 --seed 1

f32 / f64 / f16 的加减乘除、开方、取整、大小、绝对值、互相转换、和整数互转，喂边上的值（0、-0、极大、极小、非规格化、无穷、NaN）。
2026-12-29 加的；整数的是 expr_same.py，语句的是 stmt_same.py。
"""
import argparse
import pathlib
import random
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = ROOT / "basalt-out" / "float_same"
TYPES = {"f32": 32, "f64": 64, "f16": 16}
INTS = ["i8", "u8", "i32", "u32", "i64", "u64", "u16", "i128"]
EDGE = {
    "f64": [0, 1 << 63, 0x3FF0000000000000, 0xBFF8000000000000, 0x7FEFFFFFFFFFFFFF, 1, 0x000FFFFFFFFFFFFF, 0x7FF0000000000000, 0xFFF0000000000000, 0x7FF8000000000000, 0x3FB999999999999A,
            0x43E0000000000000, 0xC1E0000000200000, 0x36A0000000000000, 0x47EFFFFFF0000000],
    "f32": [0, 1 << 31, 0x3F800000, 0xBFC00000, 0x7F7FFFFF, 1, 0x007FFFFF, 0x7F800000, 0xFF800000, 0x7FC00000, 0x3DCCCCCD, 0x4F000000, 0x5F000000, 0x4B000001, 0x33800000],
    "f16": [0, 1 << 15, 0x3C00, 0xBE00, 0x7BFF, 1, 0x03FF, 0x7C00, 0xFC00, 0x7E00, 0x2E66, 0x7800],
}


class Gen:
    def __init__(self, rng, params):
        self.r, self.params = rng, params

    def leaf(self, t):
        mine = [n for n, p in self.params if p == t]
        if mine and self.r.random() < 0.8:
            return self.r.choice(mine)
        return f"({self.r.choice(['0.1', '1.5', '-2.75', '3.0', '1e-3', '1000.0' if t == 'f16' else '100000.0', '-0.0'])} as {t})"

    def e(self, t, d):
        r = self.r
        if d <= 0:
            return self.leaf(t)
        k = r.randrange(14)
        if k < 5:
            return f"({self.e(t, d - 1)} {r.choice('+-*/')} {self.e(t, d - 1)})"
        if k == 5:
            return f"#{r.choice(['sqrt', 'abs', 'floor', 'ceil', 'trunc', 'round'])}({self.e(t, d - 1)})"
        if k == 6:
            return f"#{r.choice(['min', 'max'])}({self.e(t, d - 1)}, {self.e(t, d - 1)})"
        if k == 7:
            return f"(-{self.e(t, d - 1)})"
        if k < 10:
            o = r.choice([x for x in TYPES if x != t])
            return f"({self.e(o, d - 1)} as {t})"
        if k == 10:
            i = r.choice(INTS)
            return f"({self.e(r.choice(list(TYPES)), d - 1)}.saturate({i}) as {t})"
        if k == 11:
            o = r.choice(list(TYPES))
            return f"(if ({self.e(o, d - 1)} {r.choice(['<', '<=', '>', '>=', '==', '!='])} {self.e(o, d - 1)}) {self.e(t, d - 1)} else {self.e(t, d - 1)})"
        if k == 12:
            n = r.choice([0, 1, 2, 3, 5, 7, -1, -2, 13])
            return f"({self.e(t, d - 1)} ** {n})" if r.random() < 0.5 else f"({self.e(t, d - 1)} ** {self.e(r.choice(list(TYPES)), d - 1)}.saturate(i8) as i32)"
        return f"#copy_sign({self.e(t, d - 1)}, {self.leaf(t)})"  # 符号只从参数来：算出来的 NaN 是正是负，IEEE 没定


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--exe", type=pathlib.Path, required=True)
    p.add_argument("--n", type=int, default=300)
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--depth", type=int, default=4)
    p.add_argument("--flags", default="", type=str.split)
    a = p.parse_args()
    a.exe = a.exe.resolve()
    rng = random.Random(a.seed)
    OUT.mkdir(parents=True, exist_ok=True)
    funcs, calls, texts = [], [], []
    for k in range(a.n):
        params = [(f"p{i}", rng.choice(list(TYPES))) for i in range(rng.randrange(1, 4))]
        t = rng.choice(list(TYPES))
        text = Gen(rng, params).e(t, rng.randrange(1, a.depth + 1))
        texts.append(text)
        funcs.append(f"fn f{k}({', '.join(f'{n}: {q}' for n, q in params)}) u64 {{\n    {''.join(f'_ = {n}; ' for n, _ in params)}\n    const v: {t} = {text};\n    return if (v != v) 0x7a7a else #bit_cast(u{TYPES[t]}, v) as u64;\n}}\n")
        for _ in range(8):
            args = [(rng.choice(EDGE[q]) if rng.random() < 0.7 else rng.getrandbits(TYPES[q]), q) for _, q in params]
            said = ", ".join(f"#bit_cast({q}, {v:#x} as u{TYPES[q]})" for v, q in args)
            seen = ", ".join(f"hide(#bit_cast({q}, {v:#x} as u{TYPES[q]}))" for v, q in args)
            calls.append(f"    {{ const c = comptime f{k}({said}); const r = f{k}({seen}); io.println($\"{k} {{c:x}} {{r:x}} {said.replace('#bit_cast', '')}\"); }}\n".replace("    {", "    if (yes()) {", 1))
    parts = [calls[i:i + 120] for i in range(0, len(calls), 120)]
    src = ("import std.io;\n\n@inline(.never)\nfn hide(x: $T) T {\n    var y = x;\n    return (&y as *volatile T).*;\n}\n\n@inline(.never)\nfn yes() bool { return hide(1 as u8) == 1; }\n\n" + "\n".join(funcs)
           + "".join(f"\n@inline(.never)\nfn part{i}() void {{\n{''.join(c)}}}\n" for i, c in enumerate(parts)) + "\npub fn main() void {\n" + "".join(f"    part{i}();\n" for i in range(len(parts))) + "}\n")
    (OUT / "main.bsl").write_text(src, encoding="utf-8", newline="\n")
    bad, first = 0, None
    for how in ([], ["--release"]):
        name = "release.exe" if how else "debug.exe"
        r = subprocess.run([str(a.exe), "build", "main.bsl", "-o", name] + how + a.flags, cwd=OUT, stdin=subprocess.DEVNULL, capture_output=True, text=True, encoding="utf-8")
        if r.returncode:
            print("can't build it:", "\n".join(x for x in r.stderr.split("\n") if "error[" in x)[:1800] or r.stderr[-1500:])
            return 2
        r = subprocess.run([str(OUT / name)], stdin=subprocess.DEVNULL, capture_output=True, text=True, encoding="utf-8")
        if r.returncode:
            print(f"{name} stopped: {r.stderr[:600]}")
            bad += 1
        lines = r.stdout.split("\n")
        first = first or lines
        seen = set()
        for x, y in zip(lines, first):
            w = x.split(" ", 3)
            if len(w) < 4 or w[0] in seen:
                continue
            if w[1] != w[2] or w[2] != y.split(" ", 3)[2]:
                seen.add(w[0])
                bad += 1
                print(f"{name} f{w[0]}: comptime {w[1]}, run {w[2]}, debug run {y.split(' ', 3)[2]}  for {w[3]}\n    {texts[int(w[0])][:260]}")
    print(f"{a.n} expressions, 8 inputs each, {bad} differ")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())

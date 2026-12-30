"""随机的整数算式：编译期算的、debug 跑的、release 跑的、照定义用 Python 算的，四份必须一样（查代码生成和编译期求值的错）。

    python -X utf8 tools/check/expr_same.py --exe build/win-debug/basalt.exe --n 300 --seed 1

每个函数几个不同宽度的参数、一棵随机的算式树（回绕 / 饱和的加减乘、位运算、移位、除、余、宽窄和符号的转换、if、switch、位计数……），喂几组数，
边上的值（最大、最小、-1、0）居多。2026-12-29 加的。
"""
import argparse
import pathlib
import random
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = ROOT / "basalt-out" / "expr_same"
TYPES = ["i8", "u8", "i16", "u16", "i32", "u32", "i64", "u64", "i128", "u128", "u7", "i13", "u24", "i33", "u53"]


def bits(t):
    return int(t[1:])


def signed(t):
    return t[0] == "i"


def lo(t):
    return -(1 << bits(t) - 1) if signed(t) else 0


def hi(t):
    return (1 << bits(t) - 1) - 1 if signed(t) else (1 << bits(t)) - 1


def wrap(t, x):
    x &= (1 << bits(t)) - 1
    return x - (1 << bits(t)) if signed(t) and x >> bits(t) - 1 else x


def clamp(t, x):
    return min(max(x, lo(t)), hi(t))


def raw(t, x):
    return x & (1 << bits(t)) - 1


def tdiv(a, b):
    q = abs(a) // abs(b)
    return q if (a < 0) == (b < 0) else -q


PLAIN = False  # 不出可空的（??）和 switch 表达式：WGSL 那条路没有


class Gen:
    def __init__(self, rng, params):
        self.r, self.params = rng, params

    def leaf(self, t):
        mine = [n for n, p in self.params if p == t]
        if mine and self.r.random() < 0.75:
            n = self.r.choice(mine)
            return n, lambda e, n=n: e[n]
        v = self.r.choice([0, 1, 2, 3, hi(t), lo(t), self.r.randint(lo(t), hi(t))])
        return (f"({v} as {t})" if v >= 0 else f"(({v}) as {t})"), lambda e, v=v: v

    def expr(self, t, d):
        r = self.r
        if d <= 0:
            return self.leaf(t)
        k = r.randrange(19)
        n = bits(t)
        if k < 3:
            op = r.choice(["+%", "-%", "*%", "+|", "-|", "*|"])
            (a, fa), (b, fb) = self.expr(t, d - 1), self.expr(t, d - 1)
            do = {"+": lambda x, y: x + y, "-": lambda x, y: x - y, "*": lambda x, y: x * y}[op[0]]
            fit = wrap if op[1] == "%" else clamp
            return f"({a} {op} {b})", lambda e: fit(t, do(fa(e), fb(e)))
        if k < 5:
            op = r.choice("&|^")
            (a, fa), (b, fb) = self.expr(t, d - 1), self.expr(t, d - 1)
            do = {"&": lambda x, y: x & y, "|": lambda x, y: x | y, "^": lambda x, y: x ^ y}[op]
            return f"({a} {op} {b})", lambda e: do(fa(e), fb(e))
        if k == 5:
            a, fa = self.expr(t, d - 1)
            return f"(~{a})", lambda e: wrap(t, ~fa(e))
        if k == 6:
            a, fa = self.expr(t, d - 1)
            s = r.randrange(n)
            if r.random() < 0.5:
                return f"({a} << {s})", lambda e: wrap(t, fa(e) << s)
            return f"({a} >> {s})", lambda e: fa(e) >> s
        if k == 7:
            (a, fa), (b, fb) = self.expr(t, d - 1), self.expr(t, d - 1)
            by = f"({b} & 7 | 1)" if n > 4 else "3"
            val = (lambda e: fb(e) & 7 | 1) if n > 4 else (lambda e: 3)
            if r.random() < 0.5:
                return f"({a} / {by})", lambda e: tdiv(fa(e), val(e))
            return f"({a} % {by})", lambda e: fa(e) - tdiv(fa(e), val(e)) * val(e)
        if k < 11:  # 别的宽度、别的符号来的
            o = r.choice([x for x in TYPES if x != t])
            a, fa = self.expr(o, d - 1)
            if lo(o) >= lo(t) and hi(o) <= hi(t) and r.random() < 0.6:
                return f"({a} as {t})", fa
            how = r.choice([0, 1, 3]) if PLAIN else r.randrange(4)
            if how == 0 and bits(o) > n:
                return f"#trunc({t}, {a})", lambda e: wrap(t, fa(e))
            if how == 1 and bits(o) == n:
                return f"#bit_cast({t}, {a})", lambda e: wrap(t, fa(e))
            if how == 2:
                b, fb = self.leaf(t)
                return f"({a}.checked_cast({t}) ?? {b})", lambda e: fa(e) if lo(t) <= fa(e) <= hi(t) else fb(e)
            return f"{a}.saturate({t})", lambda e: clamp(t, fa(e))
        if k == 11:
            c, fc = self.cond(d - 1)
            (a, fa), (b, fb) = self.expr(t, d - 1), self.expr(t, d - 1)
            return f"(if ({c}) {a} else {b})", lambda e: fa(e) if fc(e) else fb(e)
        if k == 12:
            (a, fa), (b, fb) = self.expr(t, d - 1), self.expr(t, d - 1)
            w = r.choice(["min", "max"])
            do = min if w == "min" else max
            return f"#{w}({a}, {b})", lambda e: do(fa(e), fb(e))
        if k == 13 and not signed(t) and n in (8, 16, 32, 64, 128):
            a, fa = self.expr(t, d - 1)
            s = r.randrange(1, n)
            w = r.choice(["rotate_left", "rotate_right", "reverse_bits"] + (["swap_bytes"] if n > 8 else []))
            if w[:3] == "rot":
                s2 = s if w == "rotate_left" else n - s
                return f"{a}.{w}({s})", lambda e: raw(t, fa(e) << s2) | fa(e) >> n - s2
            if w == "reverse_bits":
                return f"{a}.{w}()", lambda e: int(format(fa(e), f"0{n}b")[::-1], 2)
            return f"{a}.{w}()", lambda e: int.from_bytes(fa(e).to_bytes(n // 8, "little"), "big")
        if k == 14 and t == "u32":
            o = r.choice(TYPES)
            a, fa = self.expr(o, d - 1)
            w = r.choice(["#clz", "#ctz", "#pop_count"])
            m = bits(o)
            do = {"#clz": lambda x: m - x.bit_length(), "#ctz": lambda x: m if x == 0 else (x & -x).bit_length() - 1, "#pop_count": lambda x: bin(x).count("1")}[w]
            return f"{w}({a})", lambda e: do(raw(o, fa(e)))
        if k == 15 and n > 4 and not PLAIN:
            s, fs = self.expr(t, d - 1)
            xs = [self.expr(t, d - 2) for _ in range(3)]
            return (f"(switch ({s} & 3) {{ 0 => {xs[0][0]}, 1 => {xs[1][0]}, else => {xs[2][0]} }})",
                    lambda e: xs[min(fs(e) & 3, 2)][1](e))
        if k == 16 and not PLAIN:  # 装得下给和 / 差 / 积，装不下给别的
            op = r.choice(["add", "sub", "mul"])
            (a, fa), (b, fb), (c, fc) = self.expr(t, d - 1), self.expr(t, d - 1), self.leaf(t)
            do = {"add": lambda x, y: x + y, "sub": lambda x, y: x - y, "mul": lambda x, y: x * y}[op]
            return f"(#checked_{op}({a}, {b}) ?? {c})", lambda e: v if lo(t) <= (v := do(fa(e), fb(e))) <= hi(t) else fc(e)
        if k == 17 and "u32" in TYPES and n & (n - 1) == 0:  # 移的位数是算出来的
            (a, fa), (b, fb) = self.expr(t, d - 1), self.expr("u32", d - 1)
            op = r.choice(["<<", ">>", "<<|"])
            by = lambda e: fb(e) & (n - 1)
            do = {"<<": lambda x, s: wrap(t, x << s), ">>": lambda x, s: x >> s, "<<|": lambda x, s: clamp(t, x << s)}[op]
            return f"({a} {op} ({b} & {n - 1}))", lambda e: do(fa(e), by(e))
        return self.leaf(t)

    def cond(self, d):
        t = self.r.choice(TYPES)
        (a, fa), (b, fb) = self.expr(t, d), self.expr(t, d)
        op = self.r.choice(["==", "!=", "<", "<=", ">", ">="])
        do = {"==": lambda x, y: x == y, "!=": lambda x, y: x != y, "<": lambda x, y: x < y, "<=": lambda x, y: x <= y,
              ">": lambda x, y: x > y, ">=": lambda x, y: x >= y}[op]
        return f"{a} {op} {b}", lambda e: do(fa(e), fb(e))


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
    funcs, calls, want, texts = [], [], [], []
    for k in range(a.n):
        params = [(f"p{i}", rng.choice(TYPES)) for i in range(rng.randrange(2, 5))]
        t = rng.choice(TYPES)
        text, run = Gen(rng, params).expr(t, rng.randrange(2, a.depth + 1))
        texts.append(text)
        funcs.append(f"fn f{k}({', '.join(f'{n}: {p}' for n, p in params)}) {t} {{\n    {''.join(f'_ = {n}; ' for n, _ in params)}\n    return {text};\n}}\n")
        rows = []
        for _ in range(6):
            env = {n: rng.choice([0, 1, hi(p), lo(p), wrap(p, -1), rng.randint(lo(p), hi(p)), rng.randint(lo(p), hi(p))]) for n, p in params}
            rows.append(", ".join(str(env[n]) for n, _ in params))
            want.append(run(env))
        calls.append(f"    const c{k} = comptime [_]{t}{{ {', '.join(f'f{k}({r})' for r in rows)} }};\n"
                     f"    for x in c{k} {{ io.println($\"c {k} {{x}}\"); }}\n"
                     + "".join(f"    io.println($\"r {k} {{f{k}({', '.join(f'hide({v} as {p})' for v, (_, p) in zip(r.split(', '), params))})}}\");\n" for r in rows))
    # 分成几个函数：一个函数里几千句，debug 档的栈太大
    parts = [calls[i:i + 25] for i in range(0, len(calls), 25)]
    src = ("import std.io;\n\n@inline(.never)\nfn hide(x: $T) T {\n    var y = x;\n    return (&y as *volatile T).*;\n}\n\n" + "\n".join(funcs)
           + "".join(f"\n@inline(.never)\nfn part{i}() void {{\n{''.join(c)}}}\n" for i, c in enumerate(parts))
           + "\npub fn main() void {\n" + "".join(f"    part{i}();\n" for i in range(len(parts))) + "}\n")
    (OUT / "main.bsl").write_text(src, encoding="utf-8", newline="\n")
    bad = 0
    for how in ([], ["--release"]):
        name = "release.exe" if how else "debug.exe"
        r = subprocess.run([str(a.exe), "build", "main.bsl", "-o", name] + how + a.flags, cwd=OUT, stdin=subprocess.DEVNULL, capture_output=True, text=True, encoding="utf-8")
        if r.returncode:
            print("can't build it:", "\n".join(x for x in r.stderr.split("\n") if "error" in x)[:1800] or r.stderr[-1500:])
            return 2
        r = subprocess.run([str(OUT / name)], stdin=subprocess.DEVNULL, capture_output=True, text=True, encoding="utf-8")
        if r.returncode:
            print(f"{name} stopped: {r.stderr[:600]}")
            bad += 1
        got = {"c": [], "r": []}
        for line in r.stdout.split("\n"):
            if line[:2] in ("c ", "r "):
                got[line[0]].append(line.split(" ")[2])
        seen = set()
        for kind, xs in got.items():
            for i, (x, y) in enumerate(zip(xs, want)):
                if x != str(y) and (kind, i // 6) not in seen:
                    seen.add((kind, i // 6))
                    bad += 1
                    print(f"{'comptime' if kind == 'c' else name} f{i // 6} input {i % 6}: got {x}, want {y}\n    {texts[i // 6][:300]}")
    print(f"{a.n} expressions, {len(want)} values each way, {bad} differ")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())

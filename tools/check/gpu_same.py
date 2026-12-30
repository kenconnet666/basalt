"""随机的算式：同一份 basalt 函数编成计算核在显卡上算、在处理器上算、照定义用 Python 算，三份一样（查 SPIR-V、WGSL 两条路的代码生成）。

    python -X utf8 tools/check/gpu_same.py --exe build/win-debug/basalt.exe --n 60 --seed 1 [--types i8,u8,i16,u16,i32,u32] [--wgsl] [--float]

要有 Vulkan 的机器（没有的跳过）。--float 的函数都标 .strict；AMD 的 Windows 驱动（26.x）自己把“常量 - (x + 常量)”合成一步，
NoContraction 也拦不住，偶尔差一位的先看是不是这个。算式的生成器同 expr_same.py。2026-12-29 加的。
"""
import argparse
import pathlib
import random
import re
import struct
import subprocess
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import expr_same as m

ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = ROOT / "basalt-out" / "gpu_same"
ROWS = 64


class Floats:
    """f32 的算式：只用 Vulkan 要求算准的（除法、开方、三角函数许差几个 ulp；非规格化数许当成 0，参数里不给）。没有照定义的答案，拿处理器的比"""

    def __init__(self, rng):
        self.r = rng

    def e(self, d):
        r = self.r
        if d <= 0:
            return r.choice(["a", "b", "c", "(i as f32)", "(u as f32)", "(0.5 as f32)", "(-2.75 as f32)", "(3.0 as f32)", "(1000.25 as f32)"])
        k = r.randrange(12)
        if k < 4:
            return f"({self.e(d - 1)} {r.choice('+-*')} {self.e(d - 1)})"
        if k < 6:
            return f"#{r.choice(['abs', 'floor', 'ceil', 'trunc', 'round', 'round_even'])}({self.e(d - 1)})"
        if k == 6:
            return f"#{r.choice(['min', 'max'])}({self.e(d - 1)}, {self.e(d - 1)})"
        if k == 7:
            return f"(-{self.e(d - 1)})"
        if k == 8:
            return f"({self.e(d - 1)}.saturate({r.choice(['i32', 'u32', 'i16', 'u8'])}) as f32)"
        if k == 9:
            return f"(if ({self.e(d - 1)} {r.choice(['<', '<=', '>', '>=', '==', '!='])} {self.e(d - 1)}) {self.e(d - 1)} else {self.e(d - 1)})"
        if k == 10:
            return f"({self.e(d - 1)} ** {r.randrange(0, 5)})"
        return f"#copy_sign({self.e(d - 1)}, {r.choice(['a', 'b', 'c'])})"

    def input(self):
        r = self.r
        x = r.choice([0.0, -0.0, 0.5, -0.5, 1.5, 2.5, -2.5, 0.49999997, 8388607.5, 16777217.0, -3e9, 5e9, 1e30, 255.5, r.uniform(-10, 10), r.uniform(-1e6, 1e6)])
        return struct.unpack("<i", struct.pack("<f", x))[0]


STMT_HEAD = '''
const Pair = struct {
    a: i32 = 1,
    c: [3]i32 = .{ 3, 4, 5 },
    d: ?i32 = null,

    fn total(self: Pair) i32 {
        var n = self.a;
        for x in self.c { n = n *% 31 +% x; }
        return n ^ (self.d ?? -7);
    }

    fn turned(self: Pair, by: i32) Pair {
        var one = self;
        one.a ^= by;
        one.c[0] = self.c[2] +% by;
        one.c[2] = self.c[0];
        if (by & 1 != 0) one.d = by;
        return one;
    }
};

fn sum(xs: [4]i32, from: i32) i32 {
    var n: i32 = 0;
    for x, i in xs, [0 as i32 ..) {
        if (i < from) continue;
        n = n +% (x ^ i);
    }
    return n;
}

fn first_of(xs: [4]i32, want: i32) ?i32 {
    for x, i in xs, [0 as i32 ..) { if (x & 7 == want & 7) return i; }
    return null;
}

fn steps(x: i32) i32 {
    var n = x & 0xffff;
    var k: i32 = 0;
    while (n > 1) : (k += 1) {
        if (n & 1 == 0) {
            n >>= 1;
            continue;
        }
        if (k > 20) return -k;
        n = (n *% 3 +% 1) & 0xffff;
    }
    return k;
}

fn mix(h: u32, x: i32) u32 {
    const n = (h ^ #bit_cast(u32, x)) *% 0x01000193;
    return n ^ n >> 15;
}
'''


class Statements:
    """控制流：循环、break / continue、switch、提前 return、数组按算出来的下标读写、结构体和可空"""

    def __init__(self, rng):
        self.r, self.names, self.loops = rng, 0, 0

    def e(self, d=2):
        r = self.r
        if d <= 0 or r.random() < 0.3:
            return r.choice(["x", "y", "z", str(r.randrange(100)), f"xs[{r.randrange(4)}]", f"ys[{r.randrange(4)}]", "p.a", f"q.c[{r.randrange(3)}]", "(o ?? 5)", "(p.d ?? x)"])
        k = r.randrange(11)
        if k < 5:
            return f"({self.e(d - 1)} {r.choice(['+%', '-%', '*%', '^', '&', '|'])} {self.e(d - 1)})"
        if k == 5:
            return f"(if ({self.c(d - 1)}) (x +% {self.e(d - 1)}) else {self.e(d - 1)})"
        if k == 6:
            return f"{r.choice(['xs', 'ys'])}[({self.e(d - 1)} & 3) as usize]"
        if k == 7:
            return r.choice(["p.total()", "q.total()", f"q.turned({self.e(d - 1)}).total()", f"sum(xs, {r.randrange(5)})", f"(first_of(ys, {self.e(d - 1)}) ?? 9)"])
        if k == 8:
            return f"steps({self.e(d - 1)})"
        if k == 9:
            return f"((x +% {self.e(d - 1)}) >> {r.randrange(1, 9)})"
        return f"(switch ((x ^ {self.e(d - 1)}) & 3) {{ 0 => (y +% {self.e(d - 1)}), 1, 2 => {self.e(d - 1)}, else => z }})"

    def c(self, d):
        r = self.r
        k = r.randrange(5)
        if k == 0:
            return f"o {r.choice(['==', '!='])} null"
        if k == 1 and d > 0:
            return f"({self.c(d - 1)} {r.choice(['and', 'or'])} {self.c(d - 1)})"
        return f"(x ^ {self.e(d)}) {r.choice(['==', '!=', '<', '<=', '>', '>='])} {self.e(d)}"

    def place(self):
        r = self.r
        return r.choice(["x", "y", "z", f"xs[{r.randrange(4)}]", f"ys[({self.e(1)} & 3) as usize]", "p.a", f"q.c[{r.randrange(3)}]"])

    def block(self, d, pad):
        return "".join(self.s(d, pad) for _ in range(self.r.randrange(1, 4)))

    def s(self, d, pad):
        r = self.r
        k = r.randrange(16)
        if d <= 0 or k < 4:
            return f"{pad}{self.place()} {r.choice(['=', '+%=', '^='])} {self.e()};\n"
        if k == 4:
            return f"{pad}h = mix(h, {self.e()});\n"
        if k == 5:
            return pad + r.choice(["p = q", "q = p", "xs = ys", "o = null", f"o = {self.e(1)}", "p.d = o", f"p = q.turned({self.e(1)})", "q = .{ .a = y }"]) + ";\n"
        if k < 9:
            other = f" else {{\n{self.block(d - 1, pad + '    ')}{pad}}}" if r.random() < 0.5 else ""
            return f"{pad}if ({self.c(1)}) {{\n{self.block(d - 1, pad + '    ')}{pad}}}{other}\n"
        if k < 12:
            self.names += 1
            n = f"i{self.names}"
            self.loops += 1
            body = self.block(d - 1, pad + "    ")
            self.loops -= 1
            how = r.randrange(3)
            if how == 0:
                return f"{pad}for {n} in [0 as i32..{r.randrange(1, 6)}) {{\n{pad}    x +%= {n};\n{body}{pad}}}\n"
            if how == 1:
                return f"{pad}var {n}: i32 = 0;\n{pad}while ({n} < (y & 7)) : ({n} += 1) {{\n{body}{pad}}}\n"
            return f"{pad}for {n} in ys {{\n{pad}    z ^= {n};\n{body}{pad}}}\n"
        if k == 12 and self.loops:
            return f"{pad}if ({self.c(1)}) {r.choice(['break', 'continue'])};\n"
        if k == 13:
            return f"{pad}if ({self.c(1)}) return mix(h, {self.e(1)});\n"
        if k == 14:
            arms = "".join(f"{pad}    {n} => {{\n{self.block(d - 1, pad + '        ')}{pad}    }},\n" for n in ("0", "1, 3", "in [4..6]"))
            return f"{pad}switch ({self.e(1)} & 7) {{\n{arms}{pad}    else => {self.place()} +%= 1,\n{pad}}}\n"
        self.names += 1
        return f"{pad}if (o) |got{self.names}| {{\n{pad}    x ^= got{self.names};\n{self.block(d - 1, pad + '    ')}{pad}}}\n"

    def body(self, d):
        return ("    var x = v[0];\n    var y = v[1];\n    var z = v[2];\n    var xs = v;\n    var ys = [4]i32{ v[3], 7, v[0] ^ 9, -4 };\n"
                "    var p = Pair{ .a = y };\n    var q = Pair{ .c = .{ z, 1, x } };\n    var o: ?i32 = if (z & 1 == 0) z else null;\n    var h: u32 = 0x811c9dc5;\n"
                "    x +%= 1;\n    y ^= 2;\n    z +%= 3;\n    xs[1] ^= 1;\n    ys[2] ^= 1;\n    p.a +%= 1;\n    q.a +%= 1;\n    if (o == 6) o = 7;\n"
                + "".join(self.s(d, "    ") for _ in range(self.r.randrange(4, 9)))
                + "    for k in xs { h = mix(h, k); }\n    for k in ys { h = mix(h, k); }\n    return mix(mix(mix(h, x ^ y), z ^ p.total()), q.total() ^ (o ?? 1));\n")


def close(x, y):
    """位一样；两边都是 NaN（带什么位不定）；0 和 -0、非规格化的数当成一样"""
    small = lambda v: v & 0x7F800000 == 0
    nan = lambda v: v & 0x7FFFFFFF > 0x7F800000
    return x == y or nan(x) and nan(y) or small(x) and small(y)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--exe", type=pathlib.Path, required=True)
    p.add_argument("--n", type=int, default=60)
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--depth", type=int, default=5)
    p.add_argument("--types", default="i32,u32")
    p.add_argument("--float", action="store_true", help="f32 的算式，和处理器比")
    p.add_argument("--stmt", action="store_true", help="语句程序（控制流、数组、结构体），和处理器比")
    p.add_argument("--wgsl", action="store_true", help="编成 WGSL、经 naga 转成 SPIR-V 再跑（要 naga：cargo install naga-cli）")
    a = p.parse_args()
    a.exe = a.exe.resolve()
    m.TYPES = a.types.split(",")
    rng = random.Random(a.seed)
    (OUT / "kernels").mkdir(parents=True, exist_ok=True)
    edge = [0, 1, 2, -1, -2, 2**31 - 1, -2**31, 31, 32, 255, 65535]
    rows = [[rng.choice(edge) if rng.random() < 0.6 else rng.getrandbits(32) - 2**31 for _ in range(4)] for _ in range(ROWS)]
    funcs, texts, wants = [], [], []
    if a.float:
        make = Floats(rng)
        rows = [[make.input(), make.input(), make.input(), r[3]] for r in rows]
        for k in range(a.n):
            texts.append(make.e(rng.randrange(1, a.depth + 1)))
            funcs.append(f"@float_mode(.strict)\npub fn g{k}(v: [4]i32) u32 {{\n    const a = #bit_cast(f32, v[0]);\n    const b = #bit_cast(f32, v[1]);\n    const c = #bit_cast(f32, v[2]);\n    const i = v[3];\n"
                         f"    const u = #bit_cast(u32, v[3]);\n    _ = a; _ = b; _ = c; _ = i; _ = u;\n    return #bit_cast(u32, {texts[-1]});\n}}\n")
    if a.stmt:
        funcs.append(STMT_HEAD)
        for k in range(a.n):
            texts.append("\n" + Statements(rng).body(a.depth - 1))
            funcs.append(f"pub fn g{k}(v: [4]i32) u32 {{\n{texts[-1][1:]}}}\n")
    for k in range(0 if a.float or a.stmt else a.n):
        params = [(f"p{i}", rng.choice(["i32", "u32"])) for i in range(4)]
        t = rng.choice(["i32", "u32"])
        text, run = m.Gen(rng, params).expr(t, rng.randrange(2, a.depth + 1))
        texts.append(text)
        args = ", ".join(f"#bit_cast(u32, v[{i}])" if q == "u32" else f"v[{i}]" for i, (_, q) in enumerate(params))
        whole = f"f{k}({args})" if t == "u32" else f"#bit_cast(u32, f{k}({args}))"
        funcs.append(f"fn f{k}({', '.join(f'{n}: {q}' for n, q in params)}) {t} {{\n    {''.join(f'_ = {n}; ' for n, _ in params)}\n    return {text};\n}}\n"
                     f"pub fn g{k}(v: [4]i32) u32 {{ return {whole}; }}\n")
        wants.append([m.raw("u32", run({n: m.wrap(q, v) for (n, q), v in zip(params, r)})) for r in rows])
    ops = "\n".join(funcs)
    (OUT / "kernels/ops.bsl").write_text(ops, encoding="utf-8", newline="\n")
    (OUT / "ops.bsl").write_text(ops, encoding="utf-8", newline="\n")
    (OUT / "kernels/package.jsonc").write_text('{ "name": "gpu_same_kernels", "target": "spirv-vulkan" }\n', encoding="utf-8")
    (OUT / "package.jsonc").write_text('{ "name": "gpu_same" }\n', encoding="utf-8")
    # 几个函数一个核（语句程序一个一个来：LLVM 整理几千个基本块的函数要几十秒）
    each = 1 if a.stmt else a.n
    groups = [range(i, min(i + each, a.n)) for i in range(0, a.n, each)]
    (OUT / "kernels/go.bsl").write_text("import std.gpu;\nimport .ops;\n" + "".join(
        f"\n@kernel(64)\npub fn go{g[0]}(out: gpu.RwBuffer(u32), src: gpu.Buffer(i32)) void {{\n    const i = gpu.global_id().x;\n"
        "    const v = [4]i32{ src[i * 4], src[i * 4 + 1], src[i * 4 + 2], src[i * 4 + 3] };\n"
        + "".join(f"    out[{k * ROWS} + i] = ops.g{k}(v);\n" for k in g) + "}\n" for g in groups), encoding="utf-8", newline="\n")
    (OUT / "main.bsl").write_text('''import std.core.mem;
import std.gpu;
import std.io;
import .ops;

const spv = #gpu_module("kernels/go.bsl");
const rows = [_][4]i32{
''' + "".join(f"    .{{ {', '.join(map(str, r))} }},\n" for r in rows) + f'''}};

fn run(dev: *gpu.Device, name: [:0]const u8, out: gpu.DeviceBuffer(u32), src: gpu.DeviceBuffer(i32)) !void {{
    var go = try dev.kernel(spv, name);
    defer go.deinit();
    try go.dispatch(.{{ out, src }}, .{{ 1, 1, 1 }});
}}

pub fn main() !void {{
    var dev = gpu.Device.init(mem.c_allocator()) catch return io.println("no gpu");
    defer dev.deinit();
    var src = try dev.buffer(i32, {ROWS * 4});
    defer src.deinit();
    for r, i in rows, [0..) {{ for x, k in r, [0..) {{ src.items[i * 4 + k] = x; }} }}
    var out = try dev.buffer(u32, {ROWS * a.n});
    defer out.deinit();
''' + "".join(f'    try run(&dev, "go{g[0]}", out, src);\n' for g in groups) + "".join(f"    for r, i in rows, [0..) {{ io.println($\"{k} {{i}} {{out.items[{k * ROWS} + i]}} {{ops.g{k}(r)}}\"); }}\n" for k in range(a.n)) + "}\n", encoding="utf-8", newline="\n")
    if a.wgsl:
        for cmd in ([str(a.exe), "build", "kernels/go.bsl", "--target=wgsl-webgpu", "-o", "go.wgsl"], ["naga", "go.wgsl", "go.spv"]):
            r = subprocess.run(cmd, cwd=OUT, stdin=subprocess.DEVNULL, capture_output=True, text=True, encoding="utf-8")
            if r.returncode:
                print(f"{cmd[0]}:", (r.stderr or r.stdout)[-1500:])
                return 2
        text = (OUT / "main.bsl").read_text(encoding="utf-8").replace('#gpu_module("kernels/go.bsl")', '#embed_file("go.spv")')
        for entry in re.findall(r"@compute.*\nfn (\w+)\(", (OUT / "go.wgsl").read_text(encoding="utf-8")):  # 入口的名字带着模块的前缀
            text = text.replace(f'"{entry.rsplit("_", 1)[1]}"', f'"{entry}"')
        (OUT / "main.bsl").write_text(text, encoding="utf-8", newline="\n")
    r = subprocess.run([str(a.exe), "build", "main.bsl", "--release", "-o", "main.exe"], cwd=OUT, stdin=subprocess.DEVNULL, capture_output=True, text=True, encoding="utf-8")
    if r.returncode:
        print("can't build it:", "\n".join(x for x in r.stderr.split("\n") if "error" in x)[:2000] or r.stderr[-1500:])
        return 2
    r = subprocess.run([str(OUT / "main.exe")], stdin=subprocess.DEVNULL, capture_output=True, text=True, encoding="utf-8", timeout=120)
    if r.returncode or "no gpu" in r.stdout:
        print("it stopped:" if r.returncode else "no Vulkan here", r.stderr[:900])
        return 2 if r.returncode else 0
    bad, seen, many = 0, set(), 0
    for line in r.stdout.split("\n"):
        w = line.split()
        if len(w) != 4:
            continue
        k, i, got, cpu = map(int, w)
        many += 1
        want = cpu if a.float or a.stmt else wants[k][i]
        if (not close(got, cpu) if a.float else got != want or cpu != want) and k not in seen:
            seen.add(k)
            bad += 1
            print(f"f{k} input {rows[i]}: gpu {got}, cpu {cpu}, want {want}\n    {texts[k][:300 if not a.stmt else 60]}")
    print(f"{a.n} expressions, {many} values, {bad} differ")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())

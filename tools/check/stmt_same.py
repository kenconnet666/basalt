"""随机的语句程序：编译期跑的、debug 跑的、release 跑的，三份结果必须一样（查代码生成、优化属性和编译期求值的错）。

    python -X utf8 tools/check/stmt_same.py --exe build/win-debug/basalt.exe --n 120 --seed 1

每个函数一堆变量（整数、数组、结构体、可空、切片、指针），随机的赋值、整个拷贝、交换、循环、break / continue、switch、defer、
错误、解构、闭包、方法调用，三个里有一个返回大结构体，一路把看得见的值混进一个散列，最后给出来。整数的算式另有 expr_same.py。2026-12-29 加的。
"""
import argparse
import pathlib
import random
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = ROOT / "basalt-out" / "stmt_same"

HEAD = '''import std.io;

@derive(.eq)
const Pair = struct {
    a: i32 = 1,
    b: u8 = 2,
    c: [3]i16 = .{ 3, 4, 5 },
    d: ?i32 = null,

    fn total(self: *const Pair) i32 {
        var n = self.a +% self.b as i32;
        for x in self.c { n = n *% 31 +% x as i32; }
        return n ^ (self.d ?? -7);
    }

    fn turn(self: *Pair, by: i32) void {
        self.a ^= by;
        self.b = #trunc(u8, by);
        const first = self.c[0];
        self.c[0] = self.c[1];
        self.c[1] = self.c[2];
        self.c[2] = first +% #trunc(i16, by);
    }

    fn turned(self: Pair, by: i32) Pair {
        var one = self;
        one.turn(by);
        return one;
    }
};

// 结构体里套结构体、数组里放结构体：整个拷贝、按指针改
const Nest = struct {
    top: Pair = .{},
    all: [2]Pair = .{ .{ .a = 11 }, .{ .a = 12, .d = 13 } },
    left: u16 = 7,
    big: i64 = 1,

    fn total(self: Nest) i32 {
        var n = self.top.total() ^ self.left as i32;
        for *p in &self.all { n = n *% 17 +% p.total(); }
        return n +% #trunc(i32, self.big);
    }

    fn other(self: *Nest, i: i32) *Pair {
        return if (i & 1 == 0) &self.top else &self.all[(i >> 1 & 1) as usize];
    }
};

fn grown(n: *Nest, by: i32) Nest {
    const was = n.*;
    n.top.turn(by);
    n.big = n.big *% 31 +% by as i64;
    n.all[0] = n.all[1];
    return was;
}

fn first_of(xs: []const i32, want: i32) ?usize {
    for x, i in xs, [0..) { if (x & 7 == want & 7) return i; }
    return null;
}

const Shape = union(enum) { none, dot: i32, box: Pair, list: [4]i32 };

fn mix(h: *u64, x: i32) void {
    h.* = (h.* ^ #bit_cast(u32, x) as u64) *% 0x100000001b3;
    h.* ^= h.* >> 29;
}

fn bump(p: *i32, by: i32) i32 {
    const was = p.*;
    p.* +%= by;
    return was;
}

fn sum(xs: []const i32) i32 {
    var n: i32 = 0;
    for x, i in xs, [0 as i32 ..) { n = n +% (x ^ i); }
    return n;
}

fn rolled(xs: [4]i32, by: i32) [4]i32 {
    var out = xs;
    for *x, i in &out, [0 as usize ..) { x.* = xs[(i + 1) & 3] +% by; }
    return out;
}

fn halved(x: i32) !i32 {
    if (x & 1 != 0) return error.odd;
    if (x < 0) return error.negative;
    return x >> 1;
}

fn chained(x: i32) !i32 {
    const y = try halved(x);
    return try halved(y) +% 1;
}

fn both(x: i32) .{ i32, i32 } {
    return .{ x >> 3, x & 7 };
}

fn each(xs: []const i32, f: Fn(i32) void) void {
    for x in xs { f(x); }
}

fn shape_of(x: i32, p: Pair, xs: [4]i32) Shape {
    return switch (x & 3) { 0 => .none, 1 => .{ .dot = x }, 2 => .{ .box = p }, else => .{ .list = xs } };
}

@inline(.never)
fn hide(x: i32) i32 {
    var y = x;
    return (&y as *volatile i32).*;
}
'''


class Gen:
    def __init__(self, rng):
        self.r, self.names, self.loops = rng, 0, 0
        self.consts = []  # 这会儿看得见的只读的 i32
        self.gives = ""  # 正在写的函数给什么类型；空的是 u64 的散列

    def name(self, head):
        self.names += 1
        return f"{head}{self.names}"

    def e(self, d=2):
        """i32 的算式：不会停下来的"""
        r = self.r
        if d <= 0 or r.random() < 0.3:
            return r.choice(["x", "y", "z", "seed", str(r.randrange(100)), f"xs[{r.randrange(4)}]", f"ys[{r.randrange(4)}]", "p.a", "q.a", "(p.b as i32)",
                             f"(q.c[{r.randrange(3)}] as i32)", "(o ?? 5)", "(p.d ?? x)"] + self.consts * 2)
        k = r.randrange(15)
        if k < 6:
            return f"({self.e(d - 1)} {r.choice(['+%', '-%', '*%', '^', '&', '|'])} {self.e(d - 1)})"
        if k == 6:
            return f"(if ({self.c(d - 1)}) {self.v(d - 1)} else {self.v(d - 1)})"
        if k == 7:
            return f"xs[({self.e(d - 1)} & 3) as usize]"
        if k == 8:
            return r.choice(["p.total()", "q.total()", f"q.turned({self.e(d - 1)}).total()", f"sum(xs[{r.randrange(3)}..])", f"sum(ys[0..{r.randrange(5)}])", "sum(&rolled(xs, y))", "w.total()", "w.other(x).total()", f"grown(&w, {self.e(d - 1)}).total()",
                             f"((first_of(&ys, {self.e(d - 1)}) ?? 9) as i32)", "w.all[1].a", "(w.top.d ?? z)"])
        if k == 9:
            return f"({r.choice(['halved', 'chained'])}({self.e(d - 1)}) catch {self.e(d - 1)})"
        if k == 10:
            return f"({self.v(d - 1)} >> {r.randrange(1, 9)})"
        if k == 11:
            return f"(#trunc(i8, {self.v(d - 1)}) as i32)"
        if k == 12:
            return f"bump(&{r.choice(['x', 'y', 'z', 'xs[1]', 'p.a'])}, {self.e(d - 1)})"
        if k == 13:
            return f"both({self.e(d - 1)}).{r.randrange(2)}"
        return f"rolled(ys, {self.e(d - 1)})[{r.randrange(4)}]"

    def v(self, d):
        x = self.e(d)
        return x if any(c.isalpha() for c in x) else f"(x +% {x})"

    def c(self, d):
        r = self.r
        k = r.randrange(6)
        if k == 0:
            return f"o {r.choice(['==', '!='])} null"
        if k == 1:
            return r.choice(["p == q", "xs == ys", "p.c != q.c"])
        if k == 2 and d > 0:
            return f"({self.c(d - 1)} {r.choice(['and', 'or'])} {self.c(d - 1)})"
        return f"{self.v(d)} {r.choice(['==', '!=', '<', '<=', '>', '>='])} {self.e(d)}"

    def place(self):
        r = self.r
        return r.choice(["x", "y", "z", f"xs[{r.randrange(4)}]", f"ys[({self.e(1)} & 3) as usize]", "p.a", "q.a", "w.top.a", f"w.all[({self.e(1)} & 1) as usize].a",
                         f"w.other({self.e(1)}).a", f"xs[(bump(&x, 1) & 3) as usize]"])

    def block(self, d, pad):
        kept = list(self.consts)
        out = "".join(self.stmt(d, pad) for _ in range(self.r.randrange(1, 4)))
        self.consts = kept
        return out

    def stmt(self, d, pad):
        r = self.r
        p = "    " * pad
        k = r.randrange(27)
        if d <= 0 and k >= 13:
            k = r.randrange(13)
        if k < 3:
            return f"{p}{self.place()} {r.choice(['=', '+%=', '-%=', '^=', '*%='])} {self.e()};\n"
        if k == 3:
            return p + r.choice(["xs = ys;", "ys = xs;", "p = q;", "q = p;", f"xs = rolled(xs, {self.e(1)});", f"q = p.turned({self.e(1)});", f"p = q.turned({self.e(1)});",
                                 f"q = .{{ .a = {self.e(1)}, .d = o, .c = p.c }};", "p.c = q.c;", "w.top = p;", "p = w.all[1];", "w.all = .{ p, q };", f"w = grown(&w, {self.e(1)});",
                                 f"w.all[1] = w.other({self.e(1)}).*;", "w.top = w.all[0].turned(3);", f"w.other({self.e(1)}).* = q;"]) + "\n"
        if k == 4:
            a, b = r.sample(["x", "y", "z", "xs[0]", "xs[2]", "ys[3]", "p.a", "q.a"], 2)
            return f"{p}.{{ {a}, {b} }} = .{{ {b}, {a} }};\n"
        if k == 5:
            return f"{p}mix(&h, {self.e()});\n"
        if k == 6:
            return f"{p}{r.choice(['p', 'q'])}.turn({self.e()});\n"
        if k == 7:
            return p + r.choice([f"o = {self.e()};", "o = null;", f"o = if ({self.c(1)}) {self.v(1)} else null;", f"p.d = {self.e(1)};", "q.d = p.d;", "o = q.d;"]) + "\n"
        if k == 8:
            n = self.name("k")
            out = f"{p}const {n} = {self.v(2)};\n"
            self.consts.append(n)
            return out
        if k == 9:
            a, b = self.name("m"), self.name("m")
            out = f"{p}const .{{ {a}, {b} }} = both({self.e()});\n"
            self.consts += [a, b]
            return out
        if k == 10:
            return f"{p}defer {self.place()} +%= {self.e(1)};\n"
        if k == 11:
            n = self.name("at")
            self.consts.append(f"{n}.*")  # 后面接着用：整个赋值以后它指着的是新的
            return f"{p}const {n} = &{r.choice(['x', 'y', 'xs[1]', 'q.a', 'ys[2]', 'w.top.a', 'w.all[1].a'])};\n{p}{n}.* = {n}.* *% 3 +% {self.e(1)};\n"
        if k == 12:
            n = self.name("cut")
            lo = r.randrange(3)
            self.consts.append(f"{n}[0]")
            return f"{p}const {n} = {r.choice(['xs', 'ys'])}[{lo}..];\n{p}{n}[0] = {self.e(1)};\n{p}mix(&h, sum({n}));\n"
        if k < 16:
            other = f" else {{\n{self.block(d - 1, pad + 1)}{p}}}" if r.random() < 0.5 else ""
            return f"{p}if ({self.c(2)}) {{\n{self.block(d - 1, pad + 1)}{p}}}{other}\n"
        if k < 19:
            i = self.name("i")
            head, more = r.choice([(f"for {i} in [0 as i32 .. {r.randrange(1, 6)})", [i]), (f"for {i} in xs", [i]), (f"for *{i} in &ys", []),
                                   (f"for {i}, {i}n in ys, [0 as i32 ..)", [i, i + "n"])])
            kept = list(self.consts)
            self.consts += more
            self.loops += 1
            own = f"{p}    {i}.* +%= {self.e(1)};\n" if "*" in head.split(" in ")[0] else ""
            body = own + self.block(d - 1, pad + 1)
            if r.random() < 0.4:
                body += f"{p}    if ({self.c(1)}) {r.choice(['break', 'continue'])};\n{p}    mix(&h, {self.e(1)});\n"
            self.loops -= 1
            self.consts = kept
            return f"{p}{head} {{\n{body}{p}}}\n"
        if k == 19:
            i = self.name("n")
            return f"{p}var {i}: u32 = {r.randrange(1, 6)};\n{p}while ({i} != 0) : ({i} -= 1) {{\n{self.block(d - 1, pad + 1)}{p}}}\n"
        if k == 20:
            n = self.name("got")
            self.consts.append(n)
            inner = self.block(d - 1, pad + 1)
            self.consts.pop()
            return f"{p}if (o) |{n}| {{\n{inner}{p}}} else {{\n{self.block(d - 1, pad + 1)}{p}}}\n"
        if k == 21:
            return (f"{p}switch ({self.v(1)} & 7) {{\n{p}    0 => {{\n{self.block(d - 1, pad + 2)}{p}    }},\n{p}    in [1..3] => {self.place()} +%= {self.e(1)},\n"
                    f"{p}    else => {{\n{self.block(d - 1, pad + 2)}{p}    }},\n{p}}}\n")
        if k == 22:
            return (f"{p}{self.place()} = chained({self.e()}) catch |e| switch (e) {{ error.odd => {self.v(1)}, error.negative => {self.v(1)} }};\n")
        if k == 23:
            n = self.name("f")
            return f"{p}each(xs[0..], |{n}| => {{\n{p}    {r.choice(['x', 'y', 'z'])} +%= {n} ^ {self.e(1)};\n{p}    mix(&h, {n});\n{p}}});\n"
        if k == 24:
            n = self.name("s")
            return (f"{p}switch (shape_of({self.e(1)}, {r.choice(['p', 'q'])}, {r.choice(['xs', 'ys'])})) {{\n{p}    .none => mix(&h, 1),\n{p}    .dot => |{n}| mix(&h, {n}),\n"
                    f"{p}    .box => |{n}| {{ mix(&h, {n}.total()); p.a ^= {n}.a; }},\n{p}    .list => |{n}| {{ xs = {n}; mix(&h, sum(&{n})); }},\n{p}}}\n")
        if k == 25:
            n = self.name("v")
            return f"{p}var {n} = shape_of({self.e(1)}, q, ys);\n{p}switch ({n}) {{ .box => |*b{n}| b{n}.turn({self.e(1)}), .dot => |*b{n}| b{n}.* +%= 3, else => {{}} }}\n{p}if ({n} is .box w{n}) mix(&h, w{n}.total());\n"
        if self.loops:
            return f"{p}if ({self.c(1)}) {r.choice(['break', 'continue'])};\n"
        return f"{p}if ({self.c(1)}) return {self.leave()};\n"

    def leave(self):
        """return 后面写什么：大结构体的多半是同一个局部变量（返回值直接造在调用方给的地方，release 档才做）"""
        r = self.r
        if not self.gives:
            return f"h ^ {r.randrange(1000)}"
        some = ["w"] * 4 if self.pure else ["w", "w", "from.*", ".{ .top = p }"]
        if "?" in self.gives:
            some += ["null", f"if ({self.c(1)}) null else w"]
        if "!" in self.gives:
            some += ["error.odd"]
        return r.choice(some)

    def maker(self, k):
        """返回大结构体（或者它的可选、错误联合）的函数，和调它、把结果混进散列的那个"""
        r = self.r
        self.gives, self.pure = r.choice(["Nest", "?Nest", "!Nest", "!?Nest"]), r.random() < 0.8
        clean = "    errdefer out.* +%= w.total();\n" if "!" in self.gives and r.random() < 0.5 else ""
        seen = "    defer out.* +%= w.total();\n" if r.random() < 0.3 else ""
        body = "".join(self.stmt(2, 1) for _ in range(r.randrange(3, 8)))
        last = self.leave()
        got = {"Nest": "from = {m}; mix(&h, from.total());",
               "?Nest": "if ({m}) |r| {{ mix(&h, r.total()); from = r; }} else mix(&h, 1);",
               "!Nest": "if ({m}) |r| {{ mix(&h, r.total()); from = r; }} else |e| mix(&h, if (e == error.odd) 2 else 3);",
               "!?Nest": "if ({m}) |r| {{ if (r) |n| {{ mix(&h, n.total()); from = n; }} else mix(&h, 4); }} else |e| mix(&h, if (e == error.odd) 2 else 3);"}[self.gives]
        gives, self.gives = self.gives, ""
        calls = "".join("    " + got.format(m=f"made{k}(seed +% {i}, &from, &out)") + "\n    mix(&h, out);\n" for i in range(3))
        return f'''
@inline(.never)
fn made{k}(seed: i32, from: *const Nest, out: *i32) {gives} {{
    var h: u64 = 0xcbf29ce484222325;
    var x = seed;
    var y: i32 = {r.randrange(-50, 50)};
    var z = seed *% 7;
    var xs = [4]i32{{ seed, 2, 3, 4 }};
    var ys = [4]i32{{ 9, 8, seed ^ 5, 6 }};
    var p = Pair{{}};
    var q = Pair{{ .a = seed, .d = 4 }};
    var w = Nest{{ .top = q, .big = from.big }};
    var o: ?i32 = if (seed & 1 == 0) seed else null;
    _ = .{{ &x, &y, &z, &xs, &ys, &p, &q, &o, &h }};
{clean}{seen}{body}    w.left ^= #trunc(u16, h);
    return {last};
}}

fn g{k}(seed: i32) u64 {{
    var h: u64 = 0xcbf29ce484222325;
    var out: i32 = 3;
    var from = Nest{{ .big = seed as i64 }};
{calls}    return h;
}}
'''

    def function(self, k):
        body = "".join(self.stmt(3, 1) for _ in range(self.r.randrange(5, 12)))
        return f'''
fn g{k}(seed: i32) u64 {{
    var h: u64 = 0xcbf29ce484222325;
    var x = seed;
    var y: i32 = {self.r.randrange(-50, 50)};
    var z = seed *% 7;
    var xs = [4]i32{{ seed, 2, 3, 4 }};
    var ys = [4]i32{{ 9, 8, seed ^ 5, 6 }};
    var p = Pair{{}};
    var q = Pair{{ .a = seed, .d = 4 }};
    var w = Nest{{ .top = q }};
    var o: ?i32 = if (seed & 1 == 0) seed else null;
    _ = .{{ &x, &y, &z, &xs, &ys, &p, &q, &o, &w }};
{body}    for v in xs {{ mix(&h, v); }}
    for v in ys {{ mix(&h, v); }}
    mix(&h, x ^ y);
    mix(&h, z +% p.total());
    mix(&h, q.total() ^ (o ?? 77));
    mix(&h, w.total());
    return h;
}}
'''


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--exe", type=pathlib.Path, required=True)
    p.add_argument("--n", type=int, default=120)
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--flags", default="", type=str.split)
    a = p.parse_args()
    a.exe = a.exe.resolve()
    rng = random.Random(a.seed)
    OUT.mkdir(parents=True, exist_ok=True)
    seeds = [0, 1, -1, 6, 1000003, -2147483648]
    funcs = [Gen(rng).maker(k) if k % 3 == 2 else Gen(rng).function(k) for k in range(a.n)]
    calls = [f"    const c{k} = comptime [_]u64{{ {', '.join(f'g{k}({s})' for s in seeds)} }};\n    io.println($\"c {k} {{c{k}[0]:x}} {{c{k}[1]:x}} {{c{k}[2]:x}} {{c{k}[3]:x}} {{c{k}[4]:x}} {{c{k}[5]:x}}\");\n"
             f"    io.println($\"r {k} " + " ".join(f"{{g{k}(hide({s})):x}}" for s in seeds) + "\");\n" for k in range(a.n)]
    parts = [calls[i:i + 20] for i in range(0, len(calls), 20)]
    text = HEAD + "".join(funcs) + "".join(f"\n@inline(.never)\nfn part{i}() void {{\n{''.join(c)}}}\n" for i, c in enumerate(parts)) + "\npub fn main() void {\n" + "".join(f"    part{i}();\n" for i in range(len(parts))) + "}\n"
    (OUT / "main.bsl").write_text(text, encoding="utf-8", newline="\n")
    rows, bad = {}, 0
    for how in ([], ["--release"]):
        name = "release.exe" if how else "debug.exe"
        r = subprocess.run([str(a.exe), "build", "main.bsl", "-o", name] + how + a.flags, cwd=OUT, stdin=subprocess.DEVNULL, capture_output=True, text=True, encoding="utf-8")
        if r.returncode:
            e = [x for x in r.stderr.split("\n") if "error" in x or "panic" in x]
            print("can't build it:", "\n".join(e)[:2500] or r.stderr[-1500:])
            return 2
        r = subprocess.run([str(OUT / name)], stdin=subprocess.DEVNULL, capture_output=True, text=True, encoding="utf-8", timeout=60)
        if r.returncode:
            print(f"{name} stopped: {r.stderr[:900]}")
            bad += 1
        for line in r.stdout.split("\n"):
            w = line.split(" ")
            if w[0] in ("c", "r"):
                rows.setdefault(int(w[1]), {})[("comptime " if w[0] == "c" else "run ") + name] = w[2:]
    for k, got in sorted(rows.items()):
        if len({tuple(v) for v in got.values()}) > 1:
            bad += 1
            print(f"g{k} differs:")
            for how, v in got.items():
                print(f"    {how:22} {' '.join(v)}")
    print(f"{a.n} functions, {len(seeds)} inputs, {bad} differ")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())

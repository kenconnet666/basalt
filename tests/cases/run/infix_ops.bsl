// 符号运算符和内建的 |>、**（syntax.md 第 6.4 节）：类型里写的（按左边、右边的类型找）、模块里写的（import 了才生效、几份按参数挑、泛型的、
// pub import 转出的）；x |> f(a) 是 f(x, a)；** 的整数、浮点、向量、没定类型的常量、优先级和右结合
// #output: mat 19 22 43 50
// #output: in true false
// #output: concat 1 2 3
// #output: union 7 1 3 6
// #output: dot 32
// #output: approx true
// #output: pipe 12 12 3 5 6
// #output: block 6
// #output: try 42 err
// #output: pow 1024 1 0 27 -8 3
// #output: powf 9 1.4142135623730951 0.25 8
// #output: vec 4 9
// #output: const 256 0.5 0.01 9 512
// #output: prec 13 true 7
import std.io;
import ._modules.sets;
import ._modules.sets.{operator∪, operator∩, operator⋅, operator≈};

const Mat2 = struct {
    a: i32,
    b: i32,
    c: i32,
    d: i32,

    pub fn operator⊗(x: Mat2, y: Mat2) Mat2 {
        return .{ .a = x.a * y.a + x.b * y.c, .b = x.a * y.b + x.b * y.d, .c = x.c * y.a + x.d * y.c, .d = x.c * y.b + x.d * y.d };
    }
};

const Bits = struct {
    v: u64,

    // 左边是基本类型：在右边的类型里找
    pub fn operator∈(i: u6, s: Bits) bool {
        return (s.v >> i) & 1 != 0;
    }
};

const Path = struct {
    parts: [3]u8,
    n: usize,

    pub fn operator<>(x: Path, y: u8) Path {
        var r = x;
        r.parts[r.n] = y;
        r.n += 1;
        return r;
    }
};

fn add(x: i32, y: i32) i32 {
    return x + y;
}

fn twice(x: i32) i32 {
    return x * 2;
}

const Counter = struct {
    n: i32,

    pub fn bump(self: Counter, k: i32) i32 {
        return self.n + k;
    }
};

fn each(xs: []const i32, body: Fn(i32) void) void {
    for x in xs { body(x); }
}

fn parse(x: i32) error{bad}!i32 {
    return if (x > 0) x else error.bad;
}

fn via_try(x: i32) error{bad}!i32 {
    const parsed = parse(x) catch |err| return err;
    return parsed |> add(1);
}

pub fn main() void {
    const m = Mat2{ .a = 1, .b = 2, .c = 3, .d = 4 } ⊗ Mat2{ .a = 5, .b = 6, .c = 7, .d = 8 };
    io.println($"mat {m.a} {m.b} {m.c} {m.d}");
    const bits = Bits{ .v = 0b101 };
    if ((2 as u6) ∉ bits or !((1 as u6) ∉ bits)) #panic("derived membership");
    io.println($"in {(2 as u6) ∈ bits} {(1 as u6) ∈ bits}");
    const p = Path{ .parts = .{ 0, 0, 0 }, .n = 0 } <> 1 <> 2 <> 3;
    io.println($"concat {p.parts[0]} {p.parts[1]} {p.parts[2]}");
    const u: u32 = 5;
    const w: u8 = 1;
    io.println($"union {u ∪ 3} {u ∩ 3} {w ∪ 2} {sets.xor_inside(5, 3)}");
    const v = #Vector(3, i32){ 1, 2, 3 };
    io.println($"dot {v ⋅ #Vector(3, i32){ 4, 5, 6 }}");
    io.println($"approx {0.1 + 0.2 ≈ 0.3}");

    const c = Counter{ .n = 1 };
    io.println($"pipe {5 |> add(7)} {6 |> twice} {c |> Counter.bump(1) |> add(1)} {(1 |> add(2)) + 2} {3 |> twice}");
    var sum: i32 = 0;
    const xs = [_]i32{ 1, 2, 3 };
    xs[0..] |> each(|x| => {
        sum += x;
    });
    io.println($"block {sum}");
    const ok = via_try(41) catch 0;
    const bad = if (via_try(0)) |_| "ok" else |_| "err";
    io.println($"try {ok} {bad}");

    const n: u32 = 10;
    const base: i32 = -2;
    const k: u8 = 3;
    io.println($"pow {(2 as i64) ** n} {base ** 0} {(0 as u8) ** 5} {(3 as u16) ** k} {base ** k} {(3 as i32) ** 1}");
    const x: f64 = 3;
    const two: f64 = 2;
    io.println($"powf {x ** 2} {two ** 0.5} {two ** -2} {two ** (3 as i32)}");
    const vf = #Vector(2, f32){ 2, 3 };
    const sq = vf ** 2;
    io.println($"vec {sq.x} {sq.y}");
    const buf: [2 ** 8]u8 = undefined;
    const half: f64 = 2 ** -1;
    const hundredth: f64 = 0.1 ** 2;
    io.println($"const {buf.len} {half} {hundredth} {(-3) ** 2} {2 ** 3 ** 2}");
    io.println($"prec {1 + 3 * 2 ** 2} {(2 * 3 |> twice) == 12} {1 |> add(2) |> add(4)}");
}

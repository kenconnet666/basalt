// 运算符重载（syntax.md 第 6 节）：+ * 一元 -、按右边的类型选哪一份、== 推出 !=、< 推出 > <= >=、operator[] 返回指针当左值、+=、返回别的类型（表达式 DSL）、
// 左边是标量、operator+= 原地改、多个下标、operator[..]、operator~、枚举的 operator<
// #output: add: 5 7 9 | 2 3 4 | true
// #output: scale: 2 4 6 | 4 10 18
// #output: neg: -1 -2 -3
// #output: eq: true false true
// #output: order: true false true false
// #output: index: 20 99
// #output: compound: 6 12 18 | 2 3 4
// #output: dsl: age >= 18
// #output: scalar left: 2 4 6 | acc 3 (in place)
// #output: grid: 7 5 | slice 3 [2 3 7]
// #output: bits: 245 | prio: true false
// #output: in: true false true | true false
import std.io;

const Vec3 = struct {
    x: f32,
    y: f32,
    z: f32,

    pub fn all(v: f32) Vec3 {
        return .{ .x = v, .y = v, .z = v };
    }

    pub fn operator+(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
    }
    pub fn operator*(a: Vec3, k: f32) Vec3 {
        return .{ .x = a.x * k, .y = a.y * k, .z = a.z * k };
    }
    pub fn operator*(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x * b.x, .y = a.y * b.y, .z = a.z * b.z };
    }
    pub fn operator*(k: f32, a: Vec3) Vec3 {
        return a * k;
    }
    pub fn operator-(a: Vec3) Vec3 {
        return .{ .x = -a.x, .y = -a.y, .z = -a.z };
    }
    pub fn operator==(a: Vec3, b: Vec3) bool {
        return a.x == b.x and a.y == b.y and a.z == b.z;
    }
};

const Money = struct {
    cents: i64,

    pub fn operator<(a: Money, b: Money) bool {
        return a.cents < b.cents;
    }
};

const Grid = struct {
    cells: [4]i32,

    pub fn operator[](self: *Grid, i: usize) *i32 {
        return &self.cells[i];
    }
};

const Cond = struct { col: []const u8, min: i32 };

const Col = struct {
    name: []const u8,

    pub fn operator>=(c: Col, v: i32) Cond {
        return .{ .col = c.name, .min = v };
    }
};

// 复合赋值单独重载（原地改）
const Acc = struct {
    n: i32,
    adds: i32 = 0,

    pub fn operator+=(a: *Acc, b: i32) void {
        a.n += b;
        a.adds += 1;
    }
};

// 多个下标、切片（缺的上界用 len()）
const Mat = struct {
    cells: [6]i32,
    w: usize,

    pub fn operator[](m: *Mat, x: usize, y: usize) *i32 {
        return &m.cells[y * m.w + x];
    }
    pub fn operator[..](m: *Mat, lo: usize, hi: usize) []i32 {
        return m.cells[lo..hi];
    }
    pub fn len(m: *const Mat) usize {
        _ = m;
        return 6;
    }
};

const Bits = struct {
    v: u8,

    pub fn operator~(b: Bits) Bits {
        return .{ .v = ~b.v };
    }
};

// 枚举写了 operator< 就能比大小（== 照旧是枚举自己的）
const Prio = enum {
    low,
    high,

    pub fn operator<(a: Prio, b: Prio) bool {
        return (a as u8) < (b as u8);
    }
};

// x in xs 调 xs.contains(x)
const Evens = struct {
    pub fn contains(self: *const Evens, x: i32) bool {
        _ = self;
        return x % 2 == 0;
    }
};

fn show(v: Vec3) void {
    io.print($"{v.x} {v.y} {v.z}");
}

fn yes(b: bool) void {
    io.print(if (b) " true" else " false");
}

pub fn main() void {
    const a: Vec3 = .{ .x = 1, .y = 2, .z = 3 };
    const b: Vec3 = .{ .x = 4, .y = 5, .z = 6 };
    io.print("add: ");
    show(a + b);
    io.print(" | ");
    show(a + .all(1)); // 右边以点开头的：照运算符的参数类型认
    io.println($" | {a * .all(0) == .all(0)}");
    io.print("scale: ");
    show(a * 2);
    io.print(" | ");
    show(a * b);
    io.println("");
    io.print("neg: ");
    show(-a);
    io.println("");

    io.print("eq:");
    yes(a == a);
    yes(a == b);
    yes(a != b);
    io.println("");

    const cheap = Money{ .cents = 5 };
    const dear = Money{ .cents = 9 };
    io.print("order:");
    yes(dear > cheap);
    yes(dear <= cheap);
    yes(cheap <= cheap);
    yes(cheap >= dear);
    io.println("");

    var g = Grid{ .cells = .{ 10, 20, 30, 40 } };
    g[2] = 99;
    io.println($"index: {g[1]} {g[2]}");

    var v = a;
    v += a;
    v += a;
    var vs = [_]Vec3{ a, a };
    vs[1] += .{ .x = 1, .y = 1, .z = 1 };
    io.print("compound: ");
    show(v * 2);
    io.print(" | ");
    show(vs[1]);
    io.println("");

    const age = Col{ .name = "age" };
    const c = age >= 18;
    io.println($"dsl: {c.col} >= {c.min}");

    io.print("scalar left: ");
    show(2 * a);
    var acc = Acc{ .n = 1 };
    acc += 2;
    io.println($" | acc {acc.n} (in place)");

    var m = Mat{ .cells = .{ 0, 1, 2, 3, 4, 5 }, .w = 3 };
    m[1, 1] = 7;
    const part = m[2..5];
    const tail = m[3..];
    io.println($"grid: {m[1, 1]} {m[2, 1]} | slice {tail.len} [{part[0]} {part[1]} {part[2]}]");

    const bits = ~Bits{ .v = 10 };
    const hi = Prio.high;
    io.print($"bits: {bits.v} | prio:");
    yes(hi > .low);
    yes(hi <= .low);
    io.println("");

    const n: i32 = 7;
    const evens = Evens{};
    io.print("in:");
    yes(n in [0..10));
    yes(n in [0..7));
    yes(n in [0..7]);
    io.print(" |");
    yes(n + 1 in evens);
    yes(n in evens);
    io.println("");
}

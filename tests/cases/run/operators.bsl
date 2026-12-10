// 运算符重载（syntax.md 第 6 节）：+ * 一元 -、按右边的类型选哪一份、== 推出 !=、< 推出 > <= >=、operator[] 返回指针当左值、+=、返回别的类型（表达式 DSL）
// #output: add: 5 7 9
// #output: scale: 2 4 6 | 4 10 18
// #output: neg: -1 -2 -3
// #output: eq: true false true
// #output: order: true false true false
// #output: index: 20 99
// #output: compound: 6 12 18 | 2 3 4
// #output: dsl: age >= 18
// #batch: 3
import std.io;

const Vec3 = struct {
    x: f32,
    y: f32,
    z: f32,

    pub fn operator+(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
    }
    pub fn operator*(a: Vec3, k: f32) Vec3 {
        return .{ .x = a.x * k, .y = a.y * k, .z = a.z * k };
    }
    pub fn operator*(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x * b.x, .y = a.y * b.y, .z = a.z * b.z };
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
    io.println("");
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
}

// 接口（syntax.md 第 12.1 节）：按结构满足（不写 impl）、where 约束、&x as Shape 经函数表调、附带方法、use 带进别的接口的方法、
// 指向 const 的接口值
// #output: total: 6.28 7
// #output: circle 3.14 / rect 6 / rect 6
// #output: described: circle 3.14
// #output: count: 3 clicker
// #batch: 3
import std.io;

const Shape = interface {
    fn area(self: *const Self) f32;
    fn name(self: *const Self) []const u8;

    fn describe(self: *const Self) void {
        io.print(self.name());
        io.print($" {self.area()}");
    }
};

const Counter = interface {
    fn bump(self: *Self) void;
    fn get(self: *const Self) u32;
};

const Thing = interface {
    use Counter;
    fn label(self: *const Self) []const u8;
};

const Circle = struct {
    r: f32,

    pub fn area(self: *const Circle) f32 {
        return 3.14 * self.r * self.r;
    }
    pub fn name(self: *const Circle) []const u8 {
        _ = self;
        return "circle";
    }
};

const Rect = struct {
    w: f32,
    h: f32,

    pub fn area(self: *const Rect) f32 {
        return self.w * self.h;
    }
    pub fn name(self: *const Rect) []const u8 {
        _ = self;
        return "rect";
    }
};

const Clicker = struct {
    n: u32 = 0,

    pub fn bump(self: *Clicker) void {
        self.n += 1;
    }
    pub fn get(self: *const Clicker) u32 {
        return self.n;
    }
    pub fn label(self: *const Clicker) []const u8 {
        _ = self;
        return "clicker";
    }
};

fn total_area(xs: []const $T) f32 where T: Shape {
    var s: f32 = 0;
    for (xs) |*x| s += x.area();
    return s;
}

fn draw_all(shapes: []const Shape) void {
    for (shapes, 0..) |s, i| {
        if (i > 0) io.print(" / ");
        io.print(s.name());
        io.print($" {s.area()}");
    }
    io.println("");
}

fn bump3(t: Thing) u32 {
    t.bump();
    t.bump();
    t.bump();
    return t.get();
}

pub fn main() void {
    const circles = [_]Circle{ .{ .r = 1 }, .{ .r = 1 } };
    const rects = [_]Rect{ .{ .w = 2, .h = 3 }, .{ .w = 1, .h = 1 } };
    io.println($"total: {total_area(circles[0..])} {total_area(rects[0..])}");

    const c = Circle{ .r = 1 };
    const r = Rect{ .w = 2, .h = 3 };
    const shapes = [_]Shape{ &c as Shape, &r as Shape, &r as Shape };
    draw_all(shapes[0..]);

    const s = &c as Shape;
    io.print("described: ");
    s.describe();
    io.println("");

    var k = Clicker{};
    const t = &k as Thing;
    io.print($"count: {bump3(t)} ");
    io.println(t.label());
}

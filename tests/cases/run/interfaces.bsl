// 接口（syntax.md 第 12.1 节）：按结构满足（不写 impl）、where 约束、&x as Shape 经函数表调、附带方法、use 带进别的接口的方法、
// 指向 const 的接口值
// #output: total: 6.28 7
// #output: circle 3.14 / rect 6 / rect 6
// #output: described: circle 3.14
// #output: count: 3 clicker
// #output: via where: rect 6
// #output: explicit: circle 3.14 | [sq 4] | sq 4
// #output: sum: 10
import std.core.io;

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

// 自己写了 describe（覆盖默认实现），里面调被覆盖的那个
const Square = struct {
    side: f32,

    pub fn area(self: *const Square) f32 {
        return self.side * self.side;
    }
    pub fn name(self: *const Square) []const u8 {
        _ = self;
        return "sq";
    }
    pub fn describe(self: *const Square) void {
        io.print("[");
        Shape.describe_default(self);
        io.print("]");
    }
};

// 关联类型：满足它的类型写同名的 pub const，约束里用 I.Item
const Iter = interface {
    const Item: type;
    fn next(self: *Self) ?Item;
};

const Countdown = struct {
    pub const Item = u32;
    n: u32,

    pub fn next(self: *Countdown) ?u32 {
        if (self.n == 0) return null;
        self.n -= 1;
        return self.n;
    }
};

fn sum(it: $I) I.Item where I: Iter {
    var s: I.Item = 0;
    var x = it;
    while (x.next()) |v| s += v;
    return s;
}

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

// T 自己没有 describe：约束的接口有（默认实现按 T 展开一份，直接调）
fn show(x: *const $T) void where T: Shape {
    x.describe();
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

    io.print("via where: ");
    show(&r);
    io.println("");

    // 对具体的类型调接口的默认实现要写明是哪个接口的；经接口值调走到覆盖的
    const q = Square{ .side = 2 };
    io.print("explicit: ");
    Shape.describe(&c);
    io.print(" | ");
    Shape.describe(&q);
    io.print(" | ");
    Shape.describe_default(&q);
    io.println("");

    io.println($"sum: {sum(Countdown{ .n = 5 })}");
}

// run/modules.bsl 用的模块：和 shapes 互相 import
import .shapes;

pub const Vec2 = struct {
    x: i32,
    y: i32,
    pub fn sub(self: Vec2, o: Vec2) Vec2 { return Vec2{ .x = self.x - o.x, .y = self.y - o.y }; }
};

pub var counter: i32 = 0;

pub fn dot(a: Vec2, b: Vec2) i32 {
    counter += 1;
    return a.x * b.x + a.y * b.y;
}

pub fn unit_area() i32 {
    const r = shapes.Rect{ .min = Vec2{ .x = 0, .y = 0 }, .max = Vec2{ .x = 1, .y = 1 } };
    return r.width() * hidden();
}

fn hidden() i32 { return 1; }

pub fn at(xs: []const i32, i: usize) i32 {
    return xs[i];
}

// 私有的函数经别名转出（run/fn_alias）
fn times_seven(x: i32) i32 {
    return x * 7;
}

pub const seven_times = times_seven;

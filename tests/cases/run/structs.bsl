// 结构体和方法：字段默认值、按值的 self、经指针的 self（自动取地址）、嵌套的结构体、结构体当参数和返回值
// #output: len2 = 25
// #output: scaled = 6 8
// #output: box = 1 2 7 10
import std.core.io;

const Vec2 = struct {
    x: i32,
    y: i32 = 0,

    pub fn len2(self: Vec2) i32 {
        return self.x * self.x + self.y * self.y;
    }

    pub fn scale(self: *Vec2, k: i32) void {
        self.x *= k;
        self.y *= k;
    }

    pub fn add(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
};

const Box = struct {
    min: Vec2,
    max: Vec2,
};

fn print_vec(v: Vec2) void {
    io.print($"{v.x} {v.y}");
}

pub fn main() void {
    var v = Vec2{ .x = 3, .y = 4 };
    io.println($"len2 = {v.len2()}");
    const k: i32 = 2;
    v.scale(k);
    io.print("scaled = ");
    print_vec(v);
    io.println("");
    var b = Box{ .min = .{ .x = 1, .y = 2 }, .max = Vec2.add(v, .{ .x = 1 }) };
    b.max.y += 2;
    io.print("box = ");
    print_vec(b.min);
    io.print(" ");
    print_vec(b.max);
    io.println("");
}

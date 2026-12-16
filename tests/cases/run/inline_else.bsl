// 捕获多个变体时，同一段代码按每个载荷的类型分别检查。
// 载荷类型不一样也能用同一个方法名
// #output: circle 12, square 16, tri 6, none 0
// #output: kinds circle square
import std.io;

const Circle = struct {
    r: u32,

    pub fn area(self: Circle) u32 {
        return 3 * self.r * self.r;
    }
};

const Square = struct {
    side: u32,

    pub fn area(self: Square) u32 {
        return self.side * self.side;
    }
};

const Tri = struct {
    b: u32,
    h: u32,

    pub fn area(self: Tri) u32 {
        return self.b * self.h / 2;
    }
};

const Shape = union(enum) { circle: Circle, square: Square, tri: Tri, none };

fn area(s: Shape) u32 {
    return switch (s) {
        .none => 0,
        else => |x| x.area(),
    };
}

fn round(s: Shape) []const u8 {
    return switch (s) {
        .circle, .square => |x| if (x.area() > 0) #tag_name(s) else "zero",
        else => "-",
    };
}

pub fn main() void {
    io.println($"circle {area(.{ .circle = .{ .r = 2 } })}, square {area(.{ .square = .{ .side = 4 } })}, tri {area(.{ .tri = .{ .b = 3, .h = 4 } })}, none {area(.none)}");
    io.println($"kinds {round(.{ .circle = .{ .r = 1 } })} {round(.{ .square = .{ .side = 1 } })}");
}

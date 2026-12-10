// 枚举、带标签的联合、switch（syntax.md 第 7 节）：.名字 按期望的类型找、switch 穷尽、区间、捕获载荷、switch 当值、枚举和整数互转
// #output: green = 5
// #output: area = 12
// #output: area = 3
// #output: area = 0
// #output: grade A F C
// #output: names red green blue
// #release
// #batch: 2
import std.io;

const Color = enum(u8) { red, green = 5, blue };

const Vec2 = struct { x: f32, y: f32 };

const Shape = union(enum) {
    circle: f32,
    rect: Vec2,
    none,

    pub fn area(self: Shape) f32 {
        return switch (self) {
            .circle => |r| 3 * r * r,
            .rect => |r| r.x * r.y,
            .none => 0,
        };
    }
};

fn grade(score: u32) u8 {
    return switch (score) {
        90...100 => 'A',
        70...89 => 'C',
        else => 'F',
    };
}

fn name(c: Color) []const u8 {
    switch (c) {
        .red => return "red",
        .green => return "green",
        .blue => return "blue",
    }
}

pub fn main() void {
    io.println($"green = {Color.green as u8}");
    const shapes: [3]Shape = .{ Shape{ .rect = .{ .x = 3, .y = 4 } }, Shape{ .circle = 1 }, .none };
    for (shapes) |s| {
        io.println($"area = {s.area() as i64}");
    }
    io.print("grade ");
    const scores: [3]u32 = .{ 95, 12, 75 };
    for (scores, 0..) |sc, i| {
        if (i > 0) io.print(" ");
        const g = [1]u8{grade(sc)};
        io.print(&g);
    }
    io.println("");
    io.print("names");
    const all: [3]Color = .{ .red, .green, .blue };
    for (all) |col| {
        io.print(" ");
        io.print(name(col));
    }
    io.println("");
    const s: Shape = .none;
    if (s != .none) io.println("wrong");
    if ((6 as Color) != .blue) io.println("wrong enum");
}

// 枚举、带标签的联合、switch（syntax.md 第 7 节）：.名字 按期望的类型找、switch 穷尽、区间、捕获载荷、switch 当值、枚举和整数互转
// #output: green = 5
// #output: area = 12
// #output: area = 3
// #output: area = 0
// #output: grade A F C
// #output: names red green blue
// #release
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
        in [90..100] => 'A',
        in [70..89] => 'C',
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
    for s in shapes {
        io.println($"area = {s.area() as i64}");
    }
    io.print("grade ");
    const scores: [3]u32 = .{ 95, 12, 75 };
    for sc, i in scores, [0..) {
        if (i > 0) io.print(" ");
        const g = [1]u8{grade(sc)};
        io.print(&g);
    }
    io.println("");
    io.print("names");
    const all: [3]Color = .{ .red, .green, .blue };
    for col in all {
        io.print(" ");
        io.print(name(col));
    }
    io.println("");
    const s: Shape = .none;
    if (s != .none) io.println("wrong");
    if ((6 as Color) != .blue) io.println("wrong enum");
    const names = [_][]const u8{ "circle", "rect", "none" };
    if (names[#tag(shapes[0]) as usize] != "rect" or #tag(shapes[1]) != .circle or #tag(s) == #tag(shapes[0])) io.println("wrong tag");
    // 一支是 .名字：照另一支的类型；两支都是、经泛型的参数传：落到参数的类型上
    const c: Color = .green;
    const other = if (scores[1] > 50) .red else c;
    var filled = [2]Color{ .blue, .blue };
    filled[0..1].fill(if (scores[0] > 50) .red else .green);
    if (other != .green or filled[0] != .red or filled[1] != .blue) io.println("wrong if");
}

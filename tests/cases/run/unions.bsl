// 带标签的联合（syntax.md 第 7 节）：|*r| 改载荷、union(E) 用显式的标签枚举、含联合的全局常量、switch 当值、枚举和联合的方法、和 .名字 比
// #output: grown 4 6
// #output: kind 1 2 0
// #output: table 2 5 0
// #output: wrapped 7
// #output: next green blue red
// #output: sign -1 0 1
// #release
import std.io;

const Kind = enum { num, text, empty };

const Value = union(Kind) {
    text: []const u8,
    num: i64,
    empty,

    pub fn kind_code(self: Value) u8 {
        return switch (self) {
            .num => 1,
            .text => 2,
            .empty => 0,
        };
    }
};

const Color = enum(u8) {
    red,
    green,
    blue,

    pub fn next(self: Color) Color {
        return switch (self) {
            .red => .green,
            .green => .blue,
            .blue => .red,
        };
    }
};

const Shape = union(enum) {
    circle: i32,
    rect: struct { w: i32, h: i32 },
    none,
};

const Boxed = struct { id: u8, shape: Shape };

const table: [3]Shape = .{ Shape{ .circle = 2 }, Shape{ .rect = .{ .w = 5, .h = 1 } }, .none };
const boxed: Boxed = .{ .id = 7, .shape = Shape{ .circle = 3 } };

fn grow(s: *Shape) void {
    switch (s.*) {
        .circle => |*r| r.* += 1,
        .rect => |*r| {
            r.w *= 2;
            r.h *= 2;
        },
        .none => {},
    }
}

fn first_size(s: Shape) i32 {
    return switch (s) {
        .circle => |r| r,
        .rect => |r| r.w,
        .none => 0,
    };
}

fn sign(x: i32) i32 {
    const s = switch (x) {
        in [-2147483648..-1] => -1 as i32,
        0 => 0,
        else => 1,
    };
    return s;
}

pub fn main() void {
    var a = Shape{ .circle = 3 };
    var b = Shape{ .rect = .{ .w = 2, .h = 3 } };
    grow(&a);
    grow(&b);
    io.println($"grown {a.circle} {b.rect.h}");
    const vs: [3]Value = .{ Value{ .num = 5 }, Value{ .text = "hi" }, .empty };
    io.println($"kind {vs[0].kind_code()} {vs[1].kind_code()} {vs[2].kind_code()}");
    io.println($"table {first_size(table[0])} {first_size(table[1])} {first_size(table[2])}");
    if (boxed.shape == .circle) io.println($"wrapped {boxed.id}");
    var c = Color.red;
    io.print("next");
    for _ in [0..3) {
        c = c.next();
        io.print(switch (c) {
            .red => " red",
            .green => " green",
            .blue => " blue",
        });
    }
    io.println("");
    io.println($"sign {sign(-5)} {sign(0)} {sign(9)}");
    if (Shape.none != .none or table[2] != .none) io.println("wrong");
}

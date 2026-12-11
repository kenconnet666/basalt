// 读的不是联合当前的变体：debug 档 panic，打出 .bsl 里的位置
// #exit: 101
// #output: panic: read a union variant that isn't the active one
// #output: at tests/cases/run/union_tag.bsl:13
import std.core.io;

const Shape = union(enum) {
    circle: f32,
    side: i32,
};

fn side_of(s: Shape) i32 {
    return s.side;
}

pub fn main() void {
    io.println($"{side_of(Shape{ .side = 4 })}");
    io.println($"{side_of(Shape{ .circle = 1.5 })}");
}

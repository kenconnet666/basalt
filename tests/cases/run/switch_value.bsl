// switch 当值：类型由第一个有类型的分支定，在它前面的字面量落上去（同 if 的两支）
// #output: 0 7 300 0.5 -1
import std.io;

fn width(format: u8, small: u8, big: u16) u32 {
    const more = switch (format) {
        0 => 0,
        1 => small as u32,
        else => big as u32,
    };
    return more;
}

fn half(x: u8, y: f32) f32 {
    const v = switch (x) {
        0 => 1,
        1 => y,
        else => 0.5,
    };
    return v;
}

fn pick(x: i32) ?i32 {
    const v = switch (x) {
        0 => -1,
        in [1..3] => return null,
        else => x,
    };
    return v;
}

pub fn main() void {
    io.println($"{width(0, 7, 300)} {width(1, 7, 300)} {width(2, 7, 300)} {half(9, 2)} {pick(0) ?? 9}");
}

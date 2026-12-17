// ??：左边没有值时取右边；右边可以是值，也可以是离开语句
// #output: 1 9 -1 3
import std.io;

fn find(x: i32) ?i32 {
    if (x < 0) return null;
    return x;
}

fn pick(x: i32) i32 {
    const v = find(x) ?? return -1;
    return v;
}

pub fn main() void {
    const a = find(1) ?? 9;
    const b = find(-1) ?? 9;
    var sum = 0 as i32;
    for i in [0..3) {
        const n = find((i as i32) - 1) ?? continue;
        sum += n + 2;
    }
    io.println($"{a} {b} {pick(-5)} {sum - 2}");
}

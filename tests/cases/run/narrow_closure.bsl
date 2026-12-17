// 判过不是 null 的局部常量，闭包里也当它的载荷
// #output: 4 12
// #output: inside 2
import std.io;

fn find(x: i32) ?i32 {
    if (x < 0) return null;
    return x + 1;
}

pub fn main() void {
    const v = find(1);
    if (v == null) return;
    const twice: Fn() i32 = || => v * 2;
    const nested: Fn() i32 = || => {
        const inner: Fn() i32 = || => v + 10;
        return inner();
    };
    io.println($"{twice()} {nested()}");
    const inside: Fn() i32 = || => {
        if (v == null) return 0;
        return v;
    };
    io.println($"inside {inside()}");
}

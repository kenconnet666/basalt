// 两支都是常量算式的 if，类型从外面来：后面的 as、另一边、要的地方
// #output: 1 5 1073741828 6 2
import std.io;

pub fn main() void {
    var on = false;
    on = !on;
    const s: u32 = 4;
    const x = (if (on) 1 else 0) as u32;
    const y = s | (if (on) 1 else 0) as u32;
    const z = s | (if (on) 1 << 30 else 0) as u32;
    const w = s | (if (on) 7 & 3 ^ 1 else 1 | 2);
    const v = (if (on) 17 % 5 else -(1 << 3)) as i8;
    io.println($"{x} {y} {z} {w} {v}");
}

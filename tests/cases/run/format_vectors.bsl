// 向量直接写在洞里，写了格式的数组、切片也行：格式管里面每一个数
// #output: [0.5, -2, 10000000000] [0.50, -2.00, 10000000000.00] [1, -2, 30, 400] [   1,   -2,   30,  400] [1, -4, 20000000000]
// #output: [0.333, 2.000, 1234.500] [2.0, 1234.5] 01c810 [0.3333333333333333, 2, 1234.5]
// #output: [true, false]
import std.io;

const F3 = #Vector(3, f32);

pub fn main() void {
    const p = F3{ 0.5, -2, 1e10 };
    const q = #Vector(4, i32){ 1, -2, 30, 400 };
    const xs = [_]f64{ 1.0 / 3.0, 2, 1234.5 };
    const bytes = [_]u8{ 1, 200, 16 };
    io.println($"{p} {p:.2} {q} {q:4} {p + p}");
    io.println($"{xs:.3} {xs[1..]:.1} {bytes:02x} {xs:?}");
    io.println($"{#Vector(2, bool){ true, false }}");
}

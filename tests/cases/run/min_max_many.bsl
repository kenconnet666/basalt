// #min、#max 收三个以上：整数、浮点、向量、字面量混着、编译期算得出来的
// #output: 1 9 7
// #output: 0.5 2.5
// #output: [1, 2, 0] [4, 5, 6]
// #output: 16 40
import std.io;

const V = #Vector(3, i32);
const most = #max(4, 16, 9);

pub fn main() void {
    var a: u8 = 3;
    var b: u8 = 9;
    a += 0;
    b += 0;
    const w: usize = 40;
    io.println($"{#min(a, b, 1)} {#max(1, a, b, 2)} {#min(#max(a, b, 5), 7, 200)}");
    const x: f32 = 1.5;
    io.println($"{#min(x, 0.5, 2)} {#max(x, x + 1, 0)}");
    const v = V{ 1, 5, 6 };
    io.println($"{#min(v, V{ 4, 2, 9 }, V{ 3, 3, 0 })} {#max(v, V{ 4, 2, 0 }, 0)}");
    const room: [most]u8 = undefined;
    io.println($"{room.len} {#max(w, 16, room.len)}");
}

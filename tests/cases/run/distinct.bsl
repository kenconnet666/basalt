// distinct（syntax.md 第 2 节）：同样的表示、不能混用；同一个 distinct 之间照底下的类型算，结果还是它；
// 字面量落到它上面；进出写 as；窄整数照样按位宽回绕；C 里就是 typedef
// #output: 7 walked
// #output: 3
// #output: 2 1 true
// #output: 44 -5
// #batch: 3
import std.io;

pub const Meters = distinct f32;
const UserId = distinct u32;
const Small = distinct u8;

fn walk(d: Meters) void {
    io.println($"{d as i64} walked");
}

fn next(id: UserId) UserId {
    return id + 1;
}

pub fn main() void {
    const a = 3.5 as Meters;
    var b: Meters = 2;
    b *= 1.75;
    walk(a + b);
    const total: f64 = (a + b) as f64 / 2;
    io.println($"{total as i64}");
    const id: UserId = 1;
    const n = next(id);
    io.print($"{n as u32} {id as u32} ");
    io.println(if (n > id and n == 2) "true" else "false");
    const big: Small = 200;
    const sum = big + 100 as Small;
    io.println($"{sum as u8} {(-a - 1.5) as i32}");
}

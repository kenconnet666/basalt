// distinct（syntax.md 第 2 节）：同样的表示、不能混用；同一个 distinct 之间照底下的类型算，结果还是它；
// 字面量落到它上面；进出写 as；窄整数照整数的规矩（溢出是非法行为，要回绕写 +%）
// #output: 7 walked
// #output: 3
// #output: 2 1 true
// #output: 44 -5
// #output: 2.5 9 none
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

// 同一种浮点之间的 as（f32 ↔ Meters）不出转换指令；distinct 的值直接包成 !?D
fn half(x: f32) Meters {
    return (x / 2) as Meters;
}

fn find(id: UserId) !?UserId {
    if (id as u32 == 0) return error.zero;
    if (id as u32 > 100) return null;
    return id + 8;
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
    const sum = big +% 100 as Small;
    io.println($"{sum as u8} {(-a - 1.5) as i32}");
    const h = half(5);
    const found = (find(id) catch unreachable).!;
    const miss = find(500 as UserId) catch unreachable;
    io.println($"{h as f32} {found as u32} {if (miss == null) "none" else "some"}");
}

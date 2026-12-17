// 判空收窄：var、and / or 两边、赋值以后
// #output: 2 3 7 stop 12
import std.io;

fn find(x: i32) ?i32 {
    if (x < 0) return null;
    return x;
}

fn both(a: i32, b: i32) i32 {
    const x = find(a);
    const y = find(b);
    if (x == null or y == null) return -1;
    return x + y;
}

pub fn main() void {
    var x = find(1);
    if (x == null) return;
    x = x + 1;
    const two = x + 0;
    var y = find(3);
    var shown = 0 as i32;
    if (y != null and y > 2) shown = y;
    io.print($"{two} {shown} {both(3, 4)} ");
    x = find(-1);
    if (x == null) io.print("stop ");
    var total = find(0);
    if (total == null) return;
    for i in [0..4) { total += (i as i32) * 2; }
    io.println($"{total}");
}

// 求值的先后（syntax.md 第 21.1 节）：实参从左到右；and / or 的右边、if 当值的两支只在条件成立时算，
// 里面有几个带调用的实参时照样从左到右，切片的底只算一次
// #output: args: 1 2 3
// #output: and: 4 5 yes calls=2
// #output: or: calls=0
// #output: cond: 10 20 v=30 calls=2
// #output: slice: two calls=1
// #output: print: [noisy]7
import std.core.io;

// io.print 的洞在写它的时候才算（syntax.md 第 15 节：前面的字先出去，洞里的调用自己打的跟在后面）
fn noisy() i32 {
    io.print("[noisy]");
    return 7;
}

var calls: u32 = 0;
var data: [4]i32 = .{ 1, 2, 3, 4 };

fn tick(v: i32) i32 {
    calls += 1;
    io.print($" {v}");
    return v;
}

fn sum3(a: i32, b: i32, c: i32) i32 {
    return a + b + c;
}

fn big(x: i32) bool {
    return x > 5;
}

fn items() []i32 {
    calls += 1;
    return data[0..];
}

fn report() void {
    io.println($" calls={calls}");
    calls = 0;
}

pub fn main() void {
    io.print("args:");
    _ = sum3(tick(1), tick(2), tick(3));
    io.println("");
    const on = calls > 0;
    const off = calls == 0;
    calls = 0;

    io.print("and:");
    if (off and big(sum3(tick(6), tick(7), 0))) io.print(" no");
    if (on and big(sum3(tick(4), tick(5), 0))) io.print(" yes");
    report();

    io.print("or:");
    if (on or big(sum3(tick(8), tick(9), 0))) calls += 0;
    report();

    io.print("cond:");
    const v: i32 = if (on) sum3(tick(10), tick(20), 0) else sum3(tick(30), tick(40), 0);
    io.print($" v={v}");
    report();

    io.print("slice:");
    if (on and items()[1..3].len == 2) io.print(" two");
    report();

    io.println($"print: {noisy()}");
}

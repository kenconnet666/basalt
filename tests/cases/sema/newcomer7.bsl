// 新手写法（第七批）：按字走字符串、把函数的地址当回调、拿数组比大小
import std.io;

fn twice(f: Fn(i32) i32, x: i32) i32 {
    return f(f(x));
}

fn inc(x: i32) i32 {
    return x + 1;
}

@layout(.c) // #error(S025): a struct is laid out like C's already: drop '@layout'
const Header = struct { kind: u16, size: u32 };

fn half(x: $T) T {
    return x / 2;
}

fn bump(p: *$T) void {
    p.* += 1;
}

fn a_number() i32 {
    return 2;
}

fn pair_of(x: i32) .{ i32, bool } {
    return .{ x + 1, x > 0 };
}

pub fn main() void {
    const three: i32 = 3;
    bump(three); // #error(S002): 'bump' takes *$T for 'p', found i32; pass its address, with '&'
    io.println($"{half(3.0)}"); // #error(S026): can't infer the type of 'x': give the literal a type, e.g. '3.0 as f64'
    const loud = 3 > a_number();
    const gain = if (loud) 1.0 else 0.45; // #error(S006): both branches are literals, so 'gain' needs a type: 'const gain: f64 = …'
    io.println($"{gain}");
    const p = pair_of(3);
    io.println($"{p[0]} {p.1}"); // #error(S002): a tuple's elements are taken with '.0', not '[…]'
    io.println($"{Header{ .kind = 1, .size = 2 }.size}");
    const s = "角亢氐";
    for c in s.chars() { io.print($"{c}"); } // #error(S012): text is UTF-8 bytes: 'for c in text.chars(s)' goes by code points
    io.println($"{twice(&inc, 1)}"); // #error(S016): a function is already a value: write its name without the '&'
    const a = [2]i32{ 1, 2 };
    const b = [2]i32{ 1, 2 };
    if (a < b) io.println("less");
    if (a[0..] < b[0..]) io.println("less"); // #error(S002): which one comes first is 'xs.precedes(ys)'
    if (a == b) io.println("same");
}

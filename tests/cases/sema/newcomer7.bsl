// 新手写法（第七批）：按字走字符串、把函数的地址当回调、拿数组比大小
import std.io;

fn twice(f: Fn(i32) i32, x: i32) i32 {
    return f(f(x));
}

fn inc(x: i32) i32 {
    return x + 1;
}

pub fn main() void {
    const s = "角亢氐";
    for c in s.chars() { io.print($"{c}"); } // #error(S012): text is UTF-8 bytes: 'for c in text.chars(s)' goes by code points
    io.println($"{twice(&inc, 1)}"); // #error(S016): a function is already a value: write its name without the '&'
    const a = [2]i32{ 1, 2 };
    const b = [2]i32{ 1, 2 };
    if (a < b) io.println("less"); // #error(S002): can't compare [2]i32 with '<'
    if (a == b) io.println("same");
}

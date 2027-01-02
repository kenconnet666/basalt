// 函数当值交出去：*fn 表里的、Fn 参数，中间各有一层编译器造的转接函数（debug.py 的 thunks）。步入直接进到写的那个，栈里也没有它们。
// 行号写在 debug.py 里
import std.io;

const Run = *fn (i32) i32;

@inline(.never)
fn twice(x: i32) i32 {
    return x * 2;
}

@inline(.never)
fn first(x: i32) i32 {
    return table[0](x) + 1;
}

const table = [_]Run{ twice, |x| => x };

@inline(.never)
fn apply(f: Fn(i32) i32, x: i32) i32 {
    return f(x);
}

pub fn main() void {
    io.println($"{apply(first, 3)}");
}

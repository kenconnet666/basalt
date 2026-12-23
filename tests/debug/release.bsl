// release 档在自研调试器里：断点、内联层、寄存器里的变量看得到，没有值了的写 <optimized out>（tests/debug/debug.py 按行号下断点）
import std.io;

@inline(.never)
fn show(text: []const u8, n: i32) i32 {
    io.println(text); // 断点 show 停在这一行（里面内联了 io 的几层）
    const head = #black_box(text[0]); // 停在上一行时还没算出来：调试器写 <optimized out>
    if (head == 0) return 0;
    return n + 1;
}

fn twice(text: []const u8, n: i32) i32 {
    const once = show(text, n);
    return show(text, once);
}

pub fn main() void {
    const word: []const u8 = #black_box("tea" as []const u8);
    if (twice(word, #black_box(4 as i32)) != 6) #panic("bad");
}

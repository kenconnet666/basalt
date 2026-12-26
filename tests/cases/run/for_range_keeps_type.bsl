// 和别的序列并排的区间照写明的整数类型数：[0 as u32..) 的下标是 u32，不用再写 as；有负的、封顶的也一样；没写类型还是 usize
// #output: 0a 1b 2c
// #output: -1a 0b 1c
// #output: 5a 6b 7c
// #output: 3
// #output: 0 1 2 | 0 1 2 3 4
import std.io;

fn show(i: u32, c: []const u8) void { io.print($"{i}{c}"); }

pub fn main() void {
    const xs = [3][]const u8{ "a", "b", "c" };
    for x, i in xs, [0 as u32..) {
        if (i > 0) io.print(" ");
        show(i, x);
    }
    io.println("");
    for x, i in xs, [-1 as i32..) {
        const y: i32 = i;
        if (y > -1) io.print(" ");
        io.print($"{y}{x}");
    }
    io.println("");
    for x, i in xs, [5 as u16..8 as u16) {
        const y: u16 = i;
        if (y > 5) io.print(" ");
        io.print($"{y}{x}");
    }
    io.println("");
    var n: usize = 0;
    for _, i in xs, [0..) { n = i + 1; }
    io.println($"{n}");
    var near = xs.len == 3;
    for i in [0 as u32..(if (near) 3 else 1)) { show(i, if (i < 2) " " else " | "); } // 右端点是两边都是字面量的 if：照左端点落地
    near = false;
    const wide: u64 = 5; // 右边更宽：照旧放宽
    for i in [0 as u32..wide) { io.print($"{i}{if (i < 4) " " else "\n"}"); }
}

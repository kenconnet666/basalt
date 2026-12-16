// 跨模块调用普通函数和回调。外层提前返回直接写在调用者的循环里。
// #output: 1 2 3 sum=6
// #output: found 2 none
// #output: early 2
// #output: calls 3
import std.io;
import ._modules.blocks;

fn first_big(xs: []const i32) i32 {
    for x in xs {
        if (x > 1) {
            return x;
        }
    }
    return -1;
}

pub fn main() void {
    const xs = [_]i32{ 1, 2, 3 };
    var sum: i32 = 0;
    blocks.each(&xs, |x| => {
        io.print($"{x} ");
        sum += x;
    });
    io.println($"sum={sum}");
    const i = blocks.find(&xs, |x| => x == 3);
    const j = blocks.find(&xs, |x| => x > 10);
    io.println($"found {i orelse 99} {if (j) |_| "some" else "none"}");
    io.println($"early {first_big(&xs)}");
    io.println($"calls {blocks.count()}");
}

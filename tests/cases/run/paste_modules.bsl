// 别的模块里的 inline fn 贴进来（syntax.md 第 13.1 节）：体按它自己的模块查（它的私有函数、全局变量），
// 尾随块和 lambda 按调用处查（块里的 return 是外层函数的）；泛型的 inline fn 带着推出来的绑定贴
// #output: 1 2 3 sum=6
// #output: found 2 none
// #output: early 2
// #output: calls 4
import std.core.io;
import ._modules.blocks;

fn first_big(xs: []const i32) i32 {
    blocks.each(xs) |x| {
        if (x > 1) return x;
    }
    return -1;
}

pub fn main() void {
    const xs = [_]i32{ 1, 2, 3 };
    var sum: i32 = 0;
    blocks.each(&xs) |x| {
        io.print($"{x} ");
        sum += x;
    }
    io.println($"sum={sum}");
    const i = blocks.find(&xs, |x| x == 3);
    const j = blocks.find(&xs, |x| x > 10);
    io.println($"found {i orelse 99} {if (j) |_| "some" else "none"}");
    io.println($"early {first_big(&xs)}");
    io.println($"calls {blocks.count()}");
}

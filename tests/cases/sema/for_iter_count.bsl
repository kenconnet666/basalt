// 迭代器旁边只能有一个数数的 [lo..)
import std.io;

pub fn main() void {
    const xs = [_]i32{ 1, 2 };
    for line, x in "a\nb".lines(), xs { io.println($"{line}{x}"); } // #error(S002): goes alone or with one count: 'for x, i in it, [0..)'
    for line, i in "a\nb".lines(), [0..2) { io.println($"{line}{i}"); } // #error(S002): goes alone or with one count
    for *line, i in "a\nb".lines(), [0..) { io.println($"{line}{i}"); } // #error(S016)
}

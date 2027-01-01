// 照别的语言的习惯写：倒着走（2027-01-01）
import std.io;

pub fn main() void {
    const xs = [_]u32{ 1, 2, 3 };
    for x in reversed(&xs) { io.println($"{x}"); } // #error(S001): it's a method: 'for x in xs.reversed()'; to count down, 'seq.range_down(0, n)'
}

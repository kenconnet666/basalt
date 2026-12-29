// 别的语言里倒着数、隔几个数的写法：区间不是值，没有方法
import std.core.seq;
import std.io;

pub fn main() void {
    const n: usize = 4;
    for i in [0..n).reversed() { io.println($"{i}"); } // #error(P001): to count down, 'seq.range_down(0, n)' ('import std.core.seq')
    for i in [1..n].rev() { io.println($"{i}"); } // #error(P001): to count down, 'seq.range_down(1, n + 1)'
    for i in [0..10).step_by(3) { io.println($"{i}"); } // #error(P001): the sequence is 'seq.range(0, 10).step_by(3)'
    for i in seq.range_down(1, n) { io.println($"{i}"); }
}

// 符号代数、小 make 里撞到的写法：枚举按名字取、大写的类型名不猜成小写的函数
import std.core.collections.{HashMap, OrderedMap}; // #error(S012): a map kept in the order of its keys is 'SortedMap(K, V)'
import std.core.fmt;
import std.io;

const Func = enum { sin, cos };

fn show(w: *fmt.Writer, x: i32) !void { try w.print($"{x}"); } // #error(S012): module 'fmt' has no 'Writer': it's in 'std.io'

pub fn main() void {
    const f = Func.from_name("sin") ?? return; // #error(S012): 'fmt.parse_enum(Func, "sin")' finds the member with this name
    const g = fmt.parse_enum(Func, "cos") ?? return;
    const m = HashMap(i32, i32){};
    io.println($"{f} {g} {m.len()}");
}

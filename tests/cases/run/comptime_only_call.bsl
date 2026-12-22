// 返回只在编译期有的类型（含 type 字段的结构体）的函数在运行时的代码里调：这一次调用在编译期算（同 comptime f()）——
// 原来生成的代码引用一个不存在的函数（invalid IR）；`comptime a and b` 里 b 不在 comptime 里，ORM 的外键检查踩过
// #output: 1 3
import std.io;

const Rel = struct { target: type, n: usize };

fn rel() Rel {
    return .{ .target = u8, .n = 1 };
}

fn rel_of(T: type) Rel {
    return .{ .target = T, .n = #size_of(T) - 1 };
}

pub fn main() void {
    var x: usize = 0;
    if (comptime rel().n == 1 and rel().n > 0) x = 1;
    const y = rel_of(u32).n;
    io.println($"{x} {y}");
}

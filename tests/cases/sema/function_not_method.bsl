// 把模块里的函数当成方法调：这个文件 import 的模块（或者点名 import 的、自己写的）里有同名的函数、第一个参数正是这个类型时，
// 说它是函数、值写在第一个实参。接口类型（Io）和普通类型都说；没有这样的函数照旧
import std.io;
import std.core.mem;
import ._modules.lib;
import ._modules.lib.{Point};

fn shift(p: *Point, d: i32) void {
    p.x += d;
}

fn area(p: Point) i32 {
    return p.x * p.x;
}

pub fn main() !void {
    const text = try io.blocking().read_file(mem.c_allocator(), "x.txt"); // #error(S012): Io has no method 'read_file': 'io.read_file' is a function, not a method: write 'io.read_file(x, …)' with the value as its first argument
    _ = text;
    var p = Point{ .x = 1 };
    p.shift(2); // #error(S012): Point has no method 'shift': 'shift' is a function, not a method: write 'shift(x, …)' with the value as its first argument
    _ = p.area(); // #error(S012): Point has no method 'area': 'area' is a function, not a method
    _ = p.twice(); // #error(S012): Point has no method 'twice'
    p.nothing(); // #error(S012): Point has no method 'nothing'
}

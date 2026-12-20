// 依赖包的 pub const 里放着函数的地址：应用只用包里别的东西时也要编得过（reach.bsl 的 reach_globals）；用了常量里的函数也对
// #output: 1 42
import std.io;
import fnconst;

pub fn main() void {
    io.println($"{fnconst.one()} {fnconst.table.f()}");
}

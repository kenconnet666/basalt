// main 返回 u8：就是退出码，defer 照常跑（syntax.md 第 10.2 节）
// #output: closing
// #exit: 7
import std.io;

pub fn main() u8 {
    defer io.println("closing");
    return 7;
}

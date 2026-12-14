// 结束本进程、给退出码（std.md 第 3.3 节，io.process.exit）：C 的缓冲照常写出去、后面的不跑
// #exit: 3
// #output: before
import std.io;
import std.io.process;

pub fn main() void {
    io.println("before");
    process.exit(3);
}

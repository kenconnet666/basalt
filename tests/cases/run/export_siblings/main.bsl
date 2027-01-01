// 同一个文件夹里几个文件各导出一个同名的（一个文件一个插件，都叫 plugin）：只因为在同文件夹才读进来的那个不导出
// #output: 1 2
import std.io;
import .one;

pub fn main() void {
    io.println($"{one.plugin()} {one.both()}");
}

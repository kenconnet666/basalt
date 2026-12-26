// 标准库的名字写了整条路径：说该 import 什么、然后怎么写
import std.io;

fn show(w: std.io.Writer) void { _ = w; } // #error(S001): 'import std.io.{Writer};' at the top, then 'Writer'

pub fn main() void {
    const a = std.core.mem.c_allocator(); // #error(S001): 'import std.core.mem;' at the top, then 'mem.c_allocator'
    var xs = std.core.collections.List(i32).init(a); // #error(S001): 'import std.core.collections.{List};' at the top, then 'List'
    xs.push(1);
    const m: std.core.collections.HashMap(u32, u32) = .{}; // #error(S001): 'import std.core.collections.{HashMap};' at the top
    _ = m;
    io.println("");
}

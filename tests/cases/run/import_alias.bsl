// 导入列表里给名字起别名（build.md 第 1 节）：只在这个文件里换个名字；原来的名字留给自己的声明
// #output: 3 xyz
// #output: 2 7
// #output: abc
import std.core.mem.{copy as copy_bytes};
import std.core.collections.{List as Vec};
import std.core.mem;
import std.io;

fn copy(n: usize) usize { // 和 mem.copy 重名：导入的那个叫 copy_bytes
    return n + 1;
}

const List = struct { text: []const u8 }; // 自己的 List；标准库的那个叫 Vec

pub fn main() void {
    var to: [3]u8 = undefined;
    copy_bytes(&to, "xyz");
    io.println($"{copy(2)} {to[0..]}");
    var xs = Vec(i32).init(mem.c_allocator());
    defer xs.deinit();
    xs.push(3);
    xs.push(4);
    io.println($"{xs.items.len} {xs.items[0] + xs.items[1]}");
    io.println((List{ .text = "abc" }).text);
}

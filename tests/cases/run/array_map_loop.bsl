// 保序的表：直接 for、items() 都行（items 是它自己的方法，不当成别的语言的写法）；叫 match 的函数在 for 里照常调
// #output: 3=30 1=10 3=30 1=10 bc
import std.io;
import std.core.mem;
import std.core.collections.{ArrayHashMap};

fn match(s: []const u8) []const u8 { return s[1..]; }

pub fn main() void {
    const a = mem.c_allocator();
    var m: ArrayHashMap(u32, u32) = .{};
    defer m.deinit(a);
    m.put(a, 3, 30);
    m.put(a, 1, 10);
    for e in m.items() { io.print($"{e.key}={e.value} "); }
    for e in m { io.print($"{e.key}={e.value} "); }
    for c in match("abc") { io.print(if (c == 'b') "b" else "c"); }
    io.println("");
}

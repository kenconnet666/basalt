// for k, v in 一个自己就报错的式子：说它自己的错，不说“一个序列、两个捕获”
import std.core.collections.{HashMap};
import std.core.mem;
import std.io;

pub fn main() void {
    const a = mem.c_allocator();
    var outer: HashMap(u32, HashMap(u32, u32)) = .{};
    defer outer.deinit(a);
    outer.get_or_put(a, 1, .{}).put(a, 5, 6);
    for k, v in outer.get(1).! { io.println($"{k} {v}"); } // #error(S029): use get_ptr
    for k, v in outer.get_ptr(1).! { io.println($"{k} {v}"); }
}

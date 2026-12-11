// 容器的 get 不按值给出有 deinit 的元素（拷出来的还归容器管）：编译期报错，附注先指到调用处、再指到类型写出来的地方
import std.core.mem;
import std.core.collections.{List, HashMap};

pub fn main() void {
    const a = mem.c_allocator();
    var m: HashMap(u32, List(u8)) = .{};
    defer m.deinit(a);
    if (m.get_ptr(1)) |l| _ = l.items.len; // 用指针看：可以
    const copy = m.get(1); // #error(S029): use get_ptr
    _ = copy;
    var counts: HashMap(u32, u32) = .{};
    defer counts.deinit(a);
    _ = counts.get(1); // 没有 deinit 的照常能拷
}

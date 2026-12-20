// #Item(x)：序列、迭代器、容器、查询值的元素类型（x 是值或者类型）
// #output: ok 1 4 2 4 8
import std.io;
import std.core.mem;
import std.core.collections.{List};

const Counter = struct {
    n: u32 = 0,

    pub fn next(self: *Counter) ?u16 {
        if (self.n >= 3) return null;
        self.n += 1;
        return self.n as u16;
    }
};

const Wrapped = struct {
    pub const Item = i64;
    pub fn size(self: Wrapped) usize {
        _ = self;
        return 0;
    }
};

pub fn main() void {
    const arr = [_]u8{ 1, 2, 3 };
    const sl: []const i32 = &.{};
    var c = Counter{};
    var list = List(f32).init(mem.c_allocator());
    defer list.deinit();
    const w = Wrapped{};
    var ok = true;
    if (#Item(arr) != u8) ok = false;
    if (#Item(sl) != i32) ok = false;
    if (#Item(c) != u16) ok = false;
    if (#Item(list) != f32) ok = false;
    if (#Item(w) != i64 or #Item(Wrapped) != i64) ok = false;
    io.println($"{if (ok) "ok" else "bad"} {#size_of(#Item(arr))} {#size_of(#Item(sl))} {#size_of(#Item(c))} {#size_of(#Item(list))} {#size_of(#Item(w))}");
}

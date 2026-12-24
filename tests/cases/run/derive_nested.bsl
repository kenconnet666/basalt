// 类型里套的类型上的属性：@derive（==、哈希、顺序、打印）、@flags 同模块级的一样生效；泛型的类型函数里套的也一样
// （原来套在里面的把属性丢了：写了 @derive(.eq) 用 == 还报“没有 operator==”）
// #output: 7 true Outer.Key{ .a = 1, .b = 0 } true true
import std.io;
import std.core.collections.{HashMap};
import std.core.mem;

const Outer = struct {
    n: i32 = 0,

    @derive(.eq, .hash, .order, .format)
    pub const Key = struct { a: u8 = 0, b: u64 = 0 };

    @flags
    pub const Bits = enum { read, write, exec };

    pub fn Box(T: type) type {
        return struct {
            v: T,

            @derive(.eq)
            pub const Pair = struct { x: T, y: T };
        };
    }
};

pub fn main() void {
    const a = mem.c_allocator();
    var m = HashMap(Outer.Key, i32){};
    defer m.deinit(a);
    m.put(a, .{ .a = 1 }, 7);
    const k = Outer.Key{ .a = 1 };
    const rw = Outer.Bits.read | Outer.Bits.write;
    const P = Outer.Box(i32).Pair;
    io.println(
        $"{m.get(k).!} {k < Outer.Key{ .a = 2 }} {k} {rw & Outer.Bits.write == Outer.Bits.write} {P{ .x = 1, .y = 2 } == P{ .x = 1, .y = 2 }}"
    );
}

// 就地写的 struct { … }：只有字段的不用先起名字——List 的元素、Fn 的返回类型、字段、参数、局部变量；字段名和类型一样就是同一个类型
// #output: 3 2.5
// #output: 7 x
// #output: 1 2 / 3 4
// #output: 5
// #output: true
import std.io;
import std.core.mem;
import std.core.collections.{List};

const Door = struct {
    at: struct { x: f32, y: f32 },
    tag: struct { n: i32, name: []const u8 },
};

fn sum(p: struct { a: i32, b: i32 }) i32 { return p.a + p.b; }

pub fn main() void {
    const near: Fn(f32) struct { q: u32, far: f32 } = |p| => .{ .q = p as u32 + 1, .far = p + 0.5 };
    const d = near(2);
    io.println($"{d.q} {d.far}");
    const door = Door{ .at = .{ .x = 1, .y = 2 }, .tag = .{ .n = 7, .name = "x" } };
    io.println($"{door.tag.n} {door.tag.name}");
    var xs = List(struct { a: i32, b: i32 }).init(mem.c_allocator());
    defer xs.deinit();
    xs.push(.{ .a = 1, .b = 2 });
    xs.push(.{ .a = 3, .b = 4 });
    io.println($"{xs.items[0].a} {xs.items[0].b} / {xs.items[1].a} {xs.items[1].b}");
    var last: struct { a: i32, b: i32 } = xs.items[0];
    last.b = 4;
    io.println($"{sum(last)}");
    io.println($"{#TypeOf(last) == #TypeOf(xs.items[0])}");
}

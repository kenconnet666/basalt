// 结构体字面量的字段照写的先后算，和字段声明的先后没关系（以前照声明的先后：拷走的 arena 是分配之前的，再切就盖掉前面的）
// #output: 3 1 2 | 1 2 2
// #output: 2 3 1
// #output: 5 1 2 0
// #output: false 7 8
// #output: 1 2 2

import std.core.mem;
import std.io;

const Count = struct {
    n: i32 = 0,

    fn next(self: *Count) i32 {
        self.n += 1;
        return self.n;
    }
};
const Three = struct { first: i32, second: i32, third: i32 };
const Held = struct { c: Count, a: i32, b: i32 };
const Mixed = struct { x: i32, y: i32, z: i32, w: i32 = 0 };
const Owner = struct { arena: mem.Arena, names: []const u32, more: []const u32 };

fn swapped() Three {
    var c = Count{};
    return .{ .second = c.next(), .third = c.next(), .first = c.next() };
}

fn late() Held {
    var c = Count{};
    return .{ .a = c.next(), .b = c.next(), .c };
}

fn owner(a: mem.Allocator) Owner {
    var arena = mem.Arena.init(a);
    const al = arena.allocator();
    return .{ .names = mem.dupe(al, u32, &.{ 7, 8, 9 }), .more = mem.dupe(al, u32, &.{4}), .arena };
}

const known = comptime late();

pub fn main() void {
    const s = swapped();
    const l = late();
    io.println($"{s.first} {s.second} {s.third} | {l.a} {l.b} {l.c.n}");
    var c = Count{};
    const o = Three{ .third = c.next(), .first = c.next(), .second = c.next() };
    io.println($"{o.first} {o.second} {o.third}");
    // 常量、没副作用的夹在中间；读一个变量在它被改之前
    var n = Count{ .n = 5 };
    const m = Mixed{ .x = n.n, .z = (|| => { n.n = 1; return n.next(); })(), .y = n.n - 1 };
    io.println($"{m.x} {m.y} {m.z} {m.w}");
    var own = owner(mem.c_allocator());
    defer own.arena.deinit();
    const more = mem.alloc(own.arena.allocator(), u32, 16);
    more.fill(0);
    io.println($"{more.ptr == own.names.ptr} {own.names[0]} {own.names[1]}");
    io.println($"{known.a} {known.b} {known.c.n}");
}

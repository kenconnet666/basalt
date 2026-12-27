// 自举的检查器补上的写法：函数体里声明的类型、类型函数里 return struct { … }、Box(u16){} 空字面量、
// 编译期函数调用、没定类型的常量取反、&.{ … } 落在指针上（栈上的临时值）、switch 分支里的常量名和 as
// #output: local 3 ok 7 c
// #output: box 3 2 9 4 Box(u16) 0
// #output: comptime 6 not -6 255
// #output: ptr 15 none 12
// #output: switch ten one other
// #output: lambda 10 c 2 box 5
import std.io;

const ten: u32 = 10;
const Kind = enum(u8) { one = 1, two = 2 };

fn Box(T: type) type {
    return struct {
        v: T = 0,
        n: usize = #size_of(T),

        pub fn get(self: Self) T {
            return self.v;
        }
    };
}

const Cfg = struct { n: u32 = 1, m: u32 = 2 };

fn total(c: *const Cfg) u32 {
    return c.n + c.m;
}

fn maybe(c: ?*const Cfg) u32 {
    return if (c) |x| x.n * x.m else 0;
}

fn name(x: u32) []const u8 {
    return switch (x) {
        ten => "ten",
        Kind.one as u32 => "one",
        else => "other",
    };
}

fn sum_indices() u32 {
    var sum: u32 = 0;
    for i in [0..4) { sum += i as u32; }
    return sum;
}

pub fn main() void {
    const Local = struct {
        x: i32 = 3,

        fn twice(self: Self) i32 {
            return self.x * 2 + 1;
        }
    };
    const Id = distinct u32;
    const Color = enum { red, green, c };
    const l = Local{};
    const id: Id = 7 as Id;
    const color = Color.c;
    io.println($"local {l.x} {if (l.twice() == 7) "ok" else "bad"} {id as u32} {#tag_name(color)}");

    const B = Box(u16);
    const b1 = B{ .v = 3 };
    var b2: Box(u32) = .{};
    b2.v = 9;
    const b3 = Box(u8){};
    io.println($"box {b1.get()} {b1.n} {b2.v} {b2.n} {#type_name(B)} {b3.v}");

    const sum = comptime sum_indices();
    const mask: u8 = ~0;
    io.println($"comptime {sum} not {~5} {mask}");

    io.println($"ptr {total(&.{ .n = 13 })} {if (maybe(null) == 0) "none" else "?"} {maybe(&.{ .n = 3, .m = 4 })}");
    io.println($"switch {name(10)} {name(1)} {name(5)}");

    // lambda 里也认得外面函数的局部类型：造值、枚举值、套一层 lambda 里的、当泛型的参数、挑出来抓的
    const make: Fn(i32) i32 = |x| => {
        const inner: Fn() Local = || => Local{ .x = x + 1 };
        const one: Local = inner();
        return one.twice() - 1;
    };
    const pick: Fn(bool) Color = |yes| => if (yes) Color.c else .red;
    const wide: Fn() usize = || => #size_of(Id) / 2 + (id as usize - 7);
    const boxed: Fn(u16) u16 = |v| => (B{ .v = v }).get();
    io.println($"lambda {make(4)} {#tag_name(pick(true))} {wide()} box {boxed(5)}");
}

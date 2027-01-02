// export 给 C 的类型（syntax.md 第 17.6 节）：各种形状的导出去，C 那边照生成的头文件量大小、对齐、每个字段的位置，和 basalt 自己量的逐个比
// #not: wasm32, 32bit（wasm 上没有 C 编译器；32 位的交叉编译没有 C 库可链，2027-01-01 手工对过 i686、armv7）
// #output: 80 checked, 0 wrong
// #output: 6 200 -5 0xffffffffffff0000 99 2
import std.core.c.{span};
import std.io;

/// 自己指自己的、两个互相指着的：只要先有名字（以前没完没了地展开，编译器栈溢出）
pub const Node = struct { next: ?*Node, prev: ?*const Node, v: u8 };
pub const Ping = struct { other: ?*Pong, n: u16 };
pub const Pong = struct { other: ?*Ping, by: Ping, tail: u8 };
pub const Plain = struct { a: u8, b: u32, c: u16, d: f64 };
@layout(.packed) pub const Packed = struct { a: u8, b: u32, c: u16 };
pub const Lined = struct { a: u8, @align(32) b: u32, c: u8 };
@align(64) pub const Cache = struct { a: u32, b: u8 };
pub const Grid = struct { m: [3][4]f32, n: [2]Plain, p: [2]*const u8 };
pub const Maybe = struct { a: ?u8, b: ?f64, c: ?*u8, d: ?Plain, e: u8 };
pub const Views = struct { s: []const u8, t: []Plain, u: []const []const u8, v: []*Node, w: [][4]u8 };
pub const Shape = union(enum) { dot, circle: f32, rect: Plain, new: u8 };
pub const Kind = enum(u8) { small = 1, large = 200 };
pub const Far = enum(u64) { low = 1, high = 0xffff_ffff_ffff_0000 };
pub const Signed = enum(i16) { down = -5, up = 7 };
pub const Uses = struct { k: Kind, s: Shape, f: Far, i: Signed, z: u8 };
/// 里面的函数指针按值收自己
pub const Calls = struct { f: *fn (n: *Node, c: Calls) Plain, g: ?*fn () void, x: u8 };
pub const Pair = struct { t: .{ u8, f64, *Node }, k: u8 };
pub const Bits = packed struct(u32) { a: u3, b: u13, c: u16 };
pub const Mixed = struct { a: u8, b: Bits, v: #Vector(4, f32), c: bool };
/// 64 位的才写得出来（32 位的 clang 没有 __int128）：那边只有名字
pub const Wide = struct { a: u8, w: u128 };
/// C / C++ 的关键字后面多一个 _
pub const Words = struct { new: u32, class: u8, int: u16 };
/// 不是 pub 的：C 那边只有名字，里面的列表、自己指自己都不用管
const Hidden = struct { inner: [3]?[]const Hidden, count: u32 };

export fn take(
    a: *const Node, b: *const Pong, c: *const Packed, d: *const Lined, e: *const Cache, f: *const Grid, g: *const Maybe
) void { _ = .{ a, b, c, d, e, f, g }; }
export fn take_more(a: *const Views, b: *const Uses, c: *const Calls, d: *const Pair, e: *const Mixed, f: *const Words) void {
    _ = .{ a, b, c, d, e, f };
}

var held = Hidden{ .inner = .{ null, null, null }, .count = 99 };

export fn wide(w: *const Wide) u64 { return w.w as u64; }
export fn hidden() *Hidden { return &held; }
export fn hidden_count(h: *const Hidden) u32 { return h.count; }

/// 按值进出的
export fn sum(p: Plain, s: Shape, m: ?u32) ?u32 {
    const r: u32 = switch (s) { .rect => |x| x.b, .circle => |x| x as u32, .dot => 0, .new => |n| n };
    return if (p.b + r == 0) null else p.b + r + (m ?? 0);
}

// check.c：第 i 样是什么、C 那边量的多大
extern fn measured(i: usize, at: *usize) ?[*:0]const u8;
extern fn used(i: usize) u64;

fn place(T: type) []const usize {
    return comptime places(T);
}

fn places(T: type) []const usize {
    var out: [#fields(T).len + 2]usize = undefined;
    out[0] = #size_of(T);
    out[1] = #align_of(T);
    for f, i in #fields(T), [2..) { out[i] = #offset_of(T, f.name); }
    return out[0..];
}

pub fn main() u8 {
    const want = comptime place(Node) ++ place(Ping) ++ place(Pong) ++ place(Plain) ++ place(Packed) ++ place(Lined)
        ++ place(Cache) ++ place(Grid) ++ place(Maybe) ++ place(Views) ++ place(Uses) ++ place(Calls) ++ place(Pair)
        ++ place(Mixed) ++ place(Words);
    var wrong: usize = 0;
    var at: usize = 0;
    for w, i in want, [0..) {
        const what = measured(i, &at) ?? { wrong += 1; continue; };
        if (at == w) continue;
        io.println($"{span(what)}: C {at}, basalt {w}");
        wrong += 1;
    }
    if (measured(want.len, &at) != null) wrong += 1;
    io.println($"{want.len} checked, {wrong} wrong");
    io.println($"{used(0)} {used(1)} {#bit_cast(i64, used(2))} 0x{used(3):x} {used(4)} {used(5)}");
    return if (wrong == 0) 0 else 1;
}

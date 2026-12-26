// 泛型调用：后面参数的类型里用到的 T 由前面的实参定了，就照它查实参——&.{ 1, 2 }、.{ … }、.red、null、分支里的字面量都不用写类型
// #output: 2 2 2 1
// #output: 3 7
// #output: green - 4
// #output: 9 3
// #output: [1, 2, 0]
import std.core.mem;
import std.io;

const P = struct { x: i32 = 0, y: i32 = 0 };
const Color = enum { red, green };

fn put(dest: []$T, src: []const T) usize {
    for x, i in src, [0..) { dest[i] = x; }
    return src.len;
}

fn set(p: *$T, v: T) void {
    p.* = v;
}

fn or_else(x: ?$T, v: ?T) ?T {
    return x ?? v;
}

// T 有哪些字段：一个枚举
fn Field(T: type) type {
    comptime var es: [#fields(T).len]#EnumField = undefined;
    comptime {
        for f, i in #fields(T), [0..) { es[i] = .{ .name = f.name, .value = i as i64 }; }
    }
    return #Enum(&es);
}

// 编译期参数的类型也能用到推出来的 T
fn at(xs: []const $T, comptime key: Field(T)) i32 {
    return #field(xs[0], #tag_name(key));
}

fn fill(dest: []$T, comptime n: usize, v: [n]T) void {
    mem.copy(dest[0..n], &v);
}

pub fn main() void {
    var b: [4]u8 = undefined;
    var ps: [2]P = undefined;
    io.println($"{put(b[0..2], "ab")} {put(b[0..], &.{ 1, 2 })} {put(&ps, &.{ .{ .x = 1 }, .{} })} {ps[0].x}");
    var p = P{};
    const big = b[0] == 1;
    set(&p, .{ .x = 3, .y = 7 });
    io.println($"{p.x} {p.y}");
    var c: Color = .red;
    set(&c, if (big) .green else .red);
    var o: ?u8 = 4;
    const four = or_else(o, null).!;
    set(&o, null);
    io.println($"{c} {if (o == null) "-" else "?"} {four}");
    io.println($"{or_else(o, 9).!} {at(&[_]P{p}, .x)}");
    var three: [3]i64 = .{ 0, 0, 0 };
    fill(&three, 2, .{ 1, 2 });
    io.println($"{three:?}");
}

// const x = comptime …（明写了编译期算的）是静态的：&x 是一份常量的地址，能带出函数。编译期算出来的表就这样交出去；
// 没写 comptime 的 const 照旧不行（sema/escape）
// #output: 3 x true label 4
// #output: point spot sun
import std.io;

const Fd = struct { name: []const u8, wide: bool = false };

fn list(T: type) [#fields(T).len]Fd {
    var out: [#fields(T).len]Fd = undefined;
    for f, i in #fields(T), [0..) { out[i] = .{ .name = f.name, .wide = #size_of(f.type) > 4 }; }
    return out;
}

fn fields_of(T: type) []const Fd {
    const all = comptime list(T);
    return &all;
}

fn names(T: type) [#fields(T).len][]const u8 {
    var out: [#fields(T).len][]const u8 = undefined;
    for m, i in #fields(T), [0..) { out[i] = m.name; }
    return out;
}

fn names_of(T: type) []const []const u8 {
    const all = comptime names(T);
    return &all;
}

fn four() *const i32 {
    const n: i32 = comptime 2 + 2;
    return &n;
}

const Point = struct { x: i32, y: i64, label: []const u8 };
const Kind = enum { point, spot, sun };

pub fn main() void {
    const fs = fields_of(Point);
    io.println($"{fs.len} {fs[0].name} {fs[1].wide} {fs[2].name} {four().*}");
    const ns = names_of(Kind);
    io.println($"{ns[0]} {ns[1]} {ns[2]}");
}

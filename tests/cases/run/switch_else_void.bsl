// 泛型里给任意的联合写的 else => |x|：不带值的变体 x 是个 void，能接着交给别的泛型函数（写序列化的都这样，2027-01-01）
// #output: {empty: null}
// #output: {circle: 2.5}
// #output: {name: "cat"}
// #output: {inner: {name: "x"}}
import std.io;

const Shape = union(enum) { empty, circle: f32, name: []const u8 };
const Box = union(enum) { nothing, inner: Shape };

fn show(v: $T) void {
    switch (comptime #type_kind(T)) {
        .void => io.print("null"),
        .float => io.print($"{v}"),
        .slice => io.print($"\"{v}\""),
        .union_ => switch (v) {
            else => |x| {
                io.print($"{{{#tag_name(v)}: ");
                show(x);
                io.print("}");
            },
        },
        else => #compile_error($"can't show a {T}"),
    }
}

pub fn main() void {
    for s in [_]Shape{ .empty, .{ .circle = 2.5 }, .{ .name = "cat" } } { show(s); io.println(""); }
    show(Box{ .inner = .{ .name = "x" } });
    io.println("");
}

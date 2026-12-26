// 元组类型起名字：模块里的、类型里的、函数里的；小写开头的还是几个类型组成的值
// #output: 1 a 2 3 true 8
// #output: 2 u8 i64
import std.io;

pub const Row = .{ i32, []const u8 };
const kinds = .{ u8, i64 };

const Table = struct {
    pub const Cell = .{ u8, Row };

    cells: [2]Cell,
};

fn second(r: Row) []const u8 { return r.1; }

pub fn main() void {
    const Point = .{ u32, u32 };
    const p: Point = .{ 2, 3 };
    const t = Table{ .cells = .{ .{ 7, .{ 1, "a" } }, .{ 8, .{ 2, "b" } } } };
    var maybe: ?Row = null;
    maybe = t.cells[0].1;
    io.println($"{(t.cells[0].1).0} {second(maybe.!)} {p.0} {p.1} {maybe != null} {t.cells[1].0}");
    io.println($"{#fields(#TypeOf(kinds)).len} {#type_name(kinds.0)} {#type_name(kinds.1)}");
}

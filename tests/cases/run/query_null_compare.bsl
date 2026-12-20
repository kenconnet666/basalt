// 查询的 where 里 ?T 比 T：没有值就不成立（同 SQL 的 NULL）；有值照 T 比。== null / != null 不受影响
// #output: 36 52 | bob
import std.io;

const P = struct { name: []const u8, age: ?i32 };

pub fn main() void {
    const ps = [_]P{ .{ .name = "ada", .age = 36 }, .{ .name = "bob", .age = null }, .{ .name = "cy", .age = 20 }, .{ .name = "dee", .age = 52 } };
    const min: i32 = 30;
    var first = true;
    for p in (from x in ps where x.age >= min select x) {
        if (!first) io.print(" ");
        first = false;
        io.print($"{p.age.!}");
    }
    io.print(" | ");
    for p in (from x in ps where x.age == null select x) {
        io.print($"{p.name}");
    }
    io.println("");
}

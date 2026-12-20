// left join：右边没配上时范围变量是 null，o.x 照 o?.x 走（整个是 null）；配上几个就几行
// #output: ada 10 | ada 20 | bob - | cy -
import std.io;

const User = struct { id: u32, name: []const u8 };
const Order = struct { user_id: u32, total: i64 };

pub fn main() void {
    const users = [_]User{ .{ .id = 1, .name = "ada" }, .{ .id = 2, .name = "bob" }, .{ .id = 3, .name = "cy" } };
    const orders = [_]Order{ .{ .user_id = 1, .total = 10 }, .{ .user_id = 1, .total = 20 } };
    var first = true;
    for r in (from u in users left join o in orders on u.id equals o.user_id select .{ .name = u.name, .total = o.total }) {
        if (!first) io.print(" | ");
        first = false;
        io.print($"{r.name} ");
        if (r.total) |t| io.print($"{t}") else io.print("-");
    }
    io.println("");
}

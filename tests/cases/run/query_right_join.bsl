// right join：右边的每个元素都出现；左边没配上的 u 是 null，u.x 照 u?.x 走（整个是 null）；配上几个就几行
// #output: ada 10 | ada 20 | - 30 | cy 40
import std.io;

const User = struct { id: u32, name: []const u8 };
const Order = struct { user_id: u32, total: i64 };

pub fn main() void {
    const users = [_]User{ .{ .id = 1, .name = "ada" }, .{ .id = 2, .name = "bob" }, .{ .id = 3, .name = "cy" } };
    const orders = [_]Order{ .{ .user_id = 1, .total = 10 }, .{ .user_id = 1, .total = 20 }, .{ .user_id = 9, .total = 30 }, .{ .user_id = 3, .total = 40 } };
    var first = true;
    for r in (from u in users right join o in orders on u.id equals o.user_id select .{ .name = u.name, .total = o.total }) {
        if (!first) io.print(" | ");
        first = false;
        if (r.name) |n| io.print($"{n} ") else io.print("- ");
        io.print($"{r.total}");
    }
    io.println("");
}

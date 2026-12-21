// left join 以后再 orderby：范围变量过了分界还是“取字段遇 null 整个是 null”（o.total 照 o?.total 走），没配上的行也在
// #output: ada 10 | ada 20 | bob - | cy -
import std.io;
import std.core.mem;

const User = struct { id: u32, name: []const u8 };
const Order = struct { id: u32, user_id: u32, total: i64 };

pub fn main() !void {
    const users = [_]User{ .{ .id = 1, .name = "ada" }, .{ .id = 2, .name = "bob" }, .{ .id = 3, .name = "cy" } };
    const orders = [_]Order{ .{ .id = 1, .user_id = 1, .total = 10 }, .{ .id = 2, .user_id = 1, .total = 20 } };
    const a = mem.c_allocator();
    var rows = from u in users left join o in orders on u.id equals o.user_id orderby u.id select .{ .name = u.name, .total = o.total } collect list(a);
    defer rows.deinit(a);
    var first = true;
    for r in rows.items {
        if (!first) io.print(" | ");
        first = false;
        io.print($"{r.name} ");
        if (r.total) |t| io.print($"{t}") else io.print("-");
    }
    io.println("");
}

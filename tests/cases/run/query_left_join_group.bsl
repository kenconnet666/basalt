// left join 以后按左边分组：没配上的是一个 null 成员——count() 数成员（所以没订单的用户是 1），
// 只数配上的用 count_if(|x| => x != null)；sum 这类取值的写 x?.total ?? 0（null 成员当 0）
// #output: ada n=2 orders=2 total=30
// #output: bob n=1 orders=0 total=0
// #output: cy n=1 orders=0 total=0
// #output: 没订单的用户: bob cy
import std.io;
import std.core.mem;

const User = struct { id: u32, name: []const u8 };
const Order = struct { user_id: u32, total: i64 };

pub fn main() !void {
    const users = [_]User{ .{ .id = 1, .name = "ada" }, .{ .id = 2, .name = "bob" }, .{ .id = 3, .name = "cy" } };
    const orders = [_]Order{ .{ .user_id = 1, .total = 10 }, .{ .user_id = 1, .total = 20 } };
    const a = mem.c_allocator();
    var rows = from u in users left join o in orders on u.id equals o.user_id group o by u.name into g select .{ .name = g.key, .n = g.count(), .orders = g.count_if(|x| => x != null), .total = g.sum(|x| => x?.total ?? 0) } collect list(a);
    defer rows.deinit(a);
    for r in rows.items { io.println($"{r.name} n={r.n} orders={r.orders} total={r.total}"); }
    // 没有订单的用户（所有成员都是 null）
    var idle = from u in users left join o in orders on u.id equals o.user_id group o by u.name into g where g.all(|x| => x == null) select g.key collect list(a);
    defer idle.deinit(a);
    io.print("没订单的用户:");
    for n in idle.items { io.print($" {n}"); }
    io.println("");
}

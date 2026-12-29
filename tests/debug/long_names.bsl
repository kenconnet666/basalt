// 调试信息测试用（tests/debug/debug.py）：名字太长的泛型实例在调试器里叫短的——起过别名的叫别名，没起的照报错里的写法；
// 十进制是它的值；字段里的一串字符串列出来；step 走进去
import std.io;
import std.core.mem;
import std.core.collections.{List};

const Setting = struct { name: []const u8, limit: u32, ratio: f32, on: bool, note: []const u8 = "" };

/// 实参里带着一整个常量：符号名里抄的是它的全部内容
fn Shop(comptime set: Setting, T: type) type {
    return struct {
        items: List(T),
        sold: u32 = 0,

        pub fn sell(self: *Self, item: T) u32 {
            self.items.push(item);
            self.sold += set.limit;
            return self.sold;
        }
    };
}

const Good = struct { sku: []const u8, price: d64 };
const Corner = Shop(.{ .name = "the shop on the corner of the street", .limit = 3, .ratio = 0.5, .on = true }, Good);

const Order = struct { who: []const u8, wants: []const []const u8, total: d128 };

fn check_out(shop: *Corner, order: Order) u32 {
    var other: Shop(.{ .name = "another shop, the one behind the station", .limit = 5, .ratio = 0.25, .on = false }, u8) = .{
        .items = .init(mem.c_allocator())
    };
    defer other.items.deinit();
    _ = other.sell(7);
    const n = shop.sell(.{ .sku = "P-002", .price = 10.69 });
    return n + order.wants.len as u32;
}

pub fn main() void {
    var shop = Corner{ .items = .init(mem.c_allocator()) };
    defer shop.items.deinit();
    const wants = [_][]const u8{ "P-001=1", "P-002=3" };
    io.println($"{check_out(&shop, .{ .who = "ann", .wants = &wants, .total = -12.50 })}");
}

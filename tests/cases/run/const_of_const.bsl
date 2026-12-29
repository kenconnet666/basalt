// 常量里放别的常量的地址：指着的就是原来那个（字段、元素也是），不是抄出来的一份；抹掉类型的（*const anyopaque，函数表）也还是它
// #output: true true true
// #output: true true
// #output: 3 7 9
// #output: true true 30 b
// #output: true 5
import std.io;

const One = struct { a: *fn (i32) i32 = |x| => x + 1, b: u32 = 7 };
const Two = struct { a: *fn (i32) i32 = |x| => x + 2, b: u32 = 9 };
const one = One{};
const two = Two{};
const nums = [_]u32{ 10, 20, 30 };

const tables = [2]*const anyopaque{ &one, &two };
const typed: *const One = &one;
const Holder = struct { tables: [2]*const anyopaque = tables, extra: ?*const Two = &two };

const Node = struct { name: []const u8, next: ?*const Node };
const last = Node{ .name = "b", .next = null };
const first = Node{ .name = "a", .next = &last };

const third: *const u32 = &nums[2];
const inner: *const u32 = &two.b;
const erased_inner: *const anyopaque = &one.b;

fn address(p: *const anyopaque) usize { return #int_from_ptr(p); }

fn pick(which: *const One = &one) u32 { return which.b - 2; }

pub fn main() void {
    io.println($"{address(tables[0]) == address(&one)} {address(tables[1]) == address(&two)} {address(typed) == address(&one)}");
    const h = Holder{};
    io.println($"{address(h.tables[0]) == address(&one)} {address(h.extra.!) == address(&two)}");
    io.println($"{(h.tables[1] as *const Two).a(1)} {(tables[0] as *const One).b} {inner.*}");
    io.println($"{address(third) == address(&nums[2])} {address(erased_inner) == address(&one.b)} {third.*} {first.next.!.name}");
    const local: *const anyopaque = &two;
    io.println($"{address(local) == address(tables[1])} {pick()}");
}

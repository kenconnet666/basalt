// 内存里的数据处理（用户 2026-12-21 定：去掉 from … select，统一用链；std.core.seq，照 Java Stream、Kotlin Sequence、Rust Iterator 补齐）：
// 不分配的一节（filter / map / take …）是一个循环；要分配的（order_by / group_by / join / unique）分配器写在调用处
// #output: adults: ada cy
// #output: sorted: cy ada bob
// #output: join: ada:tea ada:pen cy:map
// #output: left: bob:-
// #output: group: london 2 106 / paris 1 12
// #output: agg: 3 118 39.33 ada cy true
// #output: text: ada, bob, cy
import std.io;
import std.core.mem;
import std.core.seq;

const User = struct { name: []const u8, age: u32, city: []const u8 };
const Order = struct { user: []const u8, item: []const u8 };

pub fn main() void {
    const a = mem.c_allocator();
    const users = [_]User{
        .{ .name = "ada", .age = 36, .city = "london" },
        .{ .name = "bob", .age = 12, .city = "paris" },
        .{ .name = "cy", .age = 70, .city = "london" },
    };
    const orders = [_]Order{ .{ .user = "ada", .item = "tea" }, .{ .user = "ada", .item = "pen" }, .{ .user = "cy", .item = "map" } };

    io.print("adults:");
    for name in seq.items(users[0..]).filter(|u| => u.age >= 18).map(|u| => u.name) { io.print($" {name}"); }
    io.println("");

    io.print("sorted:");
    for u in seq.items(users[0..]).order_by(a, |u| => u.city).then_by_desc(|u| => u.age) { io.print($" {u.name}"); }
    io.println("");

    io.print("join:");
    for p in seq.items(users[0..]).join(a, orders[0..], |u| => u.name, |o| => o.user) { io.print($" {p.a.name}:{p.b.item}"); }
    io.println("");

    io.print("left:");
    for p in seq.items(users[0..]).left_join(a, orders[0..], |u| => u.name, |o| => o.user).filter(|p| => p.b == null) { io.print($" {p.a.name}:-"); }
    io.println("");

    io.print("group:");
    var first_group = true;
    for g in seq.items(users[0..]).group_by(a, |u| => u.city) {
        io.print($"{if (first_group) " " else " / "}{g.key} {g.count()} {g.sum(|u| => u.age)}");
        first_group = false;
    }
    io.println("");

    const n = seq.items(users[0..]).count();
    const total = seq.items(users[0..]).map(|u| => u.age).sum();
    const avg = seq.items(users[0..]).map(|u| => u.age).avg().!;
    const oldest = seq.items(users[0..]).max_by(|u| => u.age).!;
    const any_kid = seq.items(users[0..]).any(|u| => u.age < 18);
    io.println($"agg: {n} {total} {avg:.2} {seq.items(users[0..]).min_by(|u| => u.name).!.name} {oldest.name} {any_kid}");

    const names = seq.items(users[0..]).map(|u| => u.name).join_text(a, ", ");
    defer mem.free(a, names);
    io.println($"text: {names}");
}

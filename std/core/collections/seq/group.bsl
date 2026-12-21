//*
序列上要分配的几节（分配器写在调用处，不藏分配）：
- group_by(a, 键)：按键分组，键按第一次出现的先后，给一个个 Group（同 C# 的 GroupBy、Kotlin 的 groupBy、Java 的 groupingBy）；
  组的成员是借的，整条链放掉（跑完、for 结束）以后失效——要留下来就在 map 里取出需要的值；
- unique(a) / unique_by(a, 键)：去重，留第一次出现的（同 Java 的 distinct、Kotlin 的 distinctBy；distinct 是 basalt 的关键字）；
- join / left_join(a, 另一边, 左键, 右键)：哈希连接（同 C# 的 Join、LINQ 的 join … on … equals …）：先把另一边按键收进表，
  再一个个走自己，配上的给 .{ .a, .b }；left_join 没配上的也给一次，b 是 null。
*//

import std.core.mem;
import std.core.collections.list.{RawList};
import std.core.collections.hash_map.{HashMap, Set};
import std.core.collections.grouping.{Grouping, Group};

pub const Groups(K: type, V: type) = struct {
    a: mem.Allocator,
    g: Grouping(K, V),
    i: usize = 0,

    pub fn next(self: *Self) ?Group(K, V) {
        if (self.i >= self.g.len()) return null;
        defer self.i += 1;
        return self.g.at(self.i);
    }

    pub fn deinit(self: *Self) void {
        self.g.deinit(self.a);
    }
};

pub const Distinct(I: type, K: type) = struct {
    a: mem.Allocator,
    src: I,
    key: ?Fn(Item(I)) K = null, // null：按元素自己去重（K 就是元素的类型）
    seen: Set(K) = .{},

    pub fn next(self: *Self) ?Item(I) {
        while (self.src.next()) |x| {
            const k: K = if (self.key) |f| f(x) else to_key(K, x);
            if (!self.seen.put(self.a, k)) return x; // put 给的是原来有没有
        }
        return null;
    }

    pub fn deinit(self: *Self) void {
        self.seen.deinit(self.a);
        drop(&self.src);
    }
};

// distinct() 的键就是元素自己（只在 K 是元素的类型时走到）
fn to_key(K: type, x: $T) K {
    if (comptime K == T) {
        return x;
    } else {
        unreachable;
    }
}

pub const Join(I: type, U: type, K: type, comptime left: bool) = struct {
    a: mem.Allocator,
    src: I,
    kl: Fn(Item(I)) K,
    table: HashMap(K, RawList(U)) = .{},
    cur: ?Item(I) = null,
    list: []const U = &.{},
    j: usize = 0,

    pub fn next(self: *Self) ?Pair(Item(I), JoinB(U, left)) {
        while (true) {
            if (self.cur) |x| {
                if (self.j < self.list.len) {
                    defer self.j += 1;
                    return .{ .a = x, .b = self.list[self.j] };
                }
                self.cur = null;
            }
            const x = self.src.next() ?? return null;
            const hit = self.table.get_ptr(self.kl(x));
            if (hit) |l| {
                self.cur = x;
                self.list = l.items;
                self.j = 0;
            } else if (comptime left) {
                return .{ .a = x, .b = null };
            }
        }
    }

    pub fn deinit(self: *Self) void {
        var it = self.table.iter();
        while (it.next()) |e| e.value.deinit(self.a);
        self.table.deinit(self.a);
        drop(&self.src);
    }
};

// join 给的 .b：left_join 的是 ?U
pub fn JoinB(U: type, comptime left: bool) type {
    if (comptime left) {
        return ?U;
    } else {
        return U;
    }
}

// 另一边按键收进表（键一样的按出现的先后排在一个 List 里）
pub fn build_table(a: mem.Allocator, U: type, K: type, other: $J, kr: Fn(U) K) HashMap(K, RawList(U)) {
    var t = HashMap(K, RawList(U)){};
    for u in other {
        const k = kr(u);
        if (t.get_ptr(k)) |l| {
            l.push(a, u);
        } else {
            var l: RawList(U) = .{};
            l.push(a, u);
            t.put(a, k, l);
        }
    }
    return t;
}

import std.core.testing;
import .index.{items, Pair, Item, drop};

const Order = struct { id: i32, user: i32, total: i32 };
const User = struct { id: i32, name: []const u8 };

test "group_by / unique / unique_by / join / left_join" {
    const a = testing.allocator();
    const orders = [_]Order{ .{ .id = 1, .user = 1, .total = 10 }, .{ .id = 2, .user = 2, .total = 5 }, .{ .id = 3, .user = 1, .total = 7 } };
    const users = [_]User{ .{ .id = 1, .name = "ada" }, .{ .id = 2, .name = "bob" }, .{ .id = 3, .name = "cy" } };
    var sums = items(orders[0..]).group_by(a, |o| => o.user).map(|g| => .{ .user = g.key, .n = g.count(), .total = g.sum(|o| => o.total) }).collect(a);
    defer sums.deinit(a);
    try #expect(sums.items.len == 2 and sums.items[0].user == 1 and sums.items[0].n == 2 and sums.items[0].total == 17);
    const xs = [_]i32{ 3, 1, 3, 2, 1 };
    try #expect(items(xs[0..]).unique(a).count() == 3);
    try #expect(items(users[0..]).unique_by(a, |u| => u.name.len).count() == 2);
    var pairs = items(orders[0..]).join(a, users[0..], |o| => o.user, |u| => u.id).map(|p| => .{ .id = p.a.id, .name = p.b.name }).collect(a);
    defer pairs.deinit(a);
    try #expect(pairs.items.len == 3 and pairs.items[1].name == "bob" and pairs.items[2].name == "ada");
    const left = items(users[0..]).left_join(a, orders[0..], |u| => u.id, |o| => o.user).filter(|p| => p.b == null).map(|p| => p.a.name).first();
    try #expect(left.! == "cy");
}

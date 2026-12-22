//*
序列上要分配的几节（分配器写在调用处，不藏分配）：
- group_by(a, 键)：按键分组，键按第一次出现的先后，给一个个 Group（同 C# 的 GroupBy、Kotlin 的 groupBy、Java 的 groupingBy）；
  组的成员是借的，整条链放掉（跑完、for 结束）以后失效——要留下来就在 map 里取出需要的值；
- unique(a) / unique_by(a, 键)：去重，留第一次出现的（同 Java 的 distinct、Kotlin 的 distinctBy；distinct 是 basalt 的关键字）；
- join / left_join(a, 另一边, 左键, 右键)：哈希连接（同 C# 的 Join、LINQ 的 join … on … equals …）：先把另一边按键收进表，
  再一个个走自己，配上的给 .{ .a, .b }；left_join 没配上的也给一次，b 是 null；right_join 反过来，a 是 null；
- group_join：每个配上它的一组（.b 是切片）；cross_join：每一对。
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

// right_join：另一边按键收进表，走自己；配过的记下，走完再给另一边没配上的
pub const RightJoin(I: type, U: type, K: type) = struct {
    a: mem.Allocator,
    src: I,
    kl: Fn(Item(I)) K,
    others: RawList(U) = .{},
    table: HashMap(K, RawList(usize)) = .{}, // 键 → 在 others 里第几个
    hit: RawList(bool) = .{},
    cur: ?Item(I) = null,
    list: []const usize = &.{},
    j: usize = 0,
    rest: usize = 0, // 自己走完以后：others 看到第几个

    pub fn init(a: mem.Allocator, src: I, other: $J, kl: Fn(Item(I)) K, kr: Fn(U) K) Self {
        var out = Self{ .a, .src, .kl };
        for u in other {
            const k = kr(u);
            const i = out.others.items.len;
            out.others.push(a, u);
            out.hit.push(a, false);
            if (out.table.get_ptr(k)) |l| {
                l.push(a, i);
            } else {
                var l: RawList(usize) = .{};
                l.push(a, i);
                out.table.put(a, k, l);
            }
        }
        return out;
    }

    pub fn next(self: *Self) ?RightPair(Item(I), U) {
        while (true) {
            if (self.cur) |x| {
                if (self.j < self.list.len) {
                    const i = self.list[self.j];
                    self.j += 1;
                    self.hit.items[i] = true;
                    return .{ .a = x, .b = self.others.items[i] };
                }
                self.cur = null;
            }
            const x = self.src.next() ?? break;
            const l = self.table.get_ptr(self.kl(x)) ?? continue;
            self.cur = x;
            self.list = l.items;
            self.j = 0;
        }
        while (self.rest < self.others.items.len) {
            const i = self.rest;
            self.rest += 1;
            if (!self.hit.items[i]) return .{ .a = null, .b = self.others.items[i] };
        }
        return null;
    }

    pub fn deinit(self: *Self) void {
        var it = self.table.iter();
        while (it.next()) |e| e.value.deinit(self.a);
        self.table.deinit(self.a);
        self.others.deinit(self.a);
        self.hit.deinit(self.a);
        drop(&self.src);
    }
};

pub const RightPair(T: type, U: type) = struct { a: ?T, b: U };

pub const GroupJoin(I: type, U: type, K: type) = struct {
    a: mem.Allocator,
    src: I,
    kl: Fn(Item(I)) K,
    table: HashMap(K, RawList(U)) = .{},

    pub fn next(self: *Self) ?Pair(Item(I), []const U) {
        const x = self.src.next() ?? return null;
        const l = self.table.get_ptr(self.kl(x));
        return .{ .a = x, .b = if (l) |xs| xs.items else &.{} };
    }

    pub fn deinit(self: *Self) void {
        var it = self.table.iter();
        while (it.next()) |e| e.value.deinit(self.a);
        self.table.deinit(self.a);
        drop(&self.src);
    }
};

pub const CrossJoin(I: type, U: type) = struct {
    a: mem.Allocator,
    src: I,
    list: RawList(U),
    cur: ?Item(I) = null,
    j: usize = 0,

    pub fn next(self: *Self) ?Pair(Item(I), U) {
        if (self.list.items.len == 0) return null;
        if (self.cur == null or self.j == self.list.items.len) {
            self.cur = self.src.next() ?? return null;
            self.j = 0;
        }
        defer self.j += 1;
        return .{ .a = self.cur.!, .b = self.list.items[self.j] };
    }

    pub fn deinit(self: *Self) void {
        self.list.deinit(self.a);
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
    const orders = [_]Order{
        .{ .id = 1, .user = 1, .total = 10 },
        .{ .id = 2, .user = 2, .total = 5 },
        .{ .id = 3, .user = 1, .total = 7 }
    };
    const users = [_]User{ .{ .id = 1, .name = "ada" }, .{ .id = 2, .name = "bob" }, .{ .id = 3, .name = "cy" } };
    var sums = items(orders[0..])
        .group_by(a, |o| => o.user)
        .map(|g| => .{ .user = g.key, .n = g.count(), .total = g.sum(|o| => o.total) })
        .collect(a);
    defer sums.deinit(a);
    try #expect(sums.items.len == 2 and sums.items[0].user == 1 and sums.items[0].n == 2 and sums.items[0].total == 17);
    const xs = [_]i32{ 3, 1, 3, 2, 1 };
    try #expect(items(xs[0..]).unique(a).count() == 3);
    try #expect(items(users[0..]).unique_by(a, |u| => u.name.len).count() == 2);
    var pairs = items(orders[0..])
        .join(a, users[0..], |o| => o.user, |u| => u.id)
        .map(|p| => .{ .id = p.a.id, .name = p.b.name })
        .collect(a);
    defer pairs.deinit(a);
    try #expect(pairs.items.len == 3 and pairs.items[1].name == "bob" and pairs.items[2].name == "ada");
    const left = items(users[0..])
        .left_join(a, orders[0..], |u| => u.id, |o| => o.user)
        .filter(|p| => p.b == null)
        .map(|p| => p.a.name)
        .first();
    try #expect(left.! == "cy");
}

test "right_join / group_join / cross_join" {
    const a = testing.allocator();
    const orders = [_]Order{
        .{ .id = 1, .user = 1, .total = 10 },
        .{ .id = 2, .user = 9, .total = 5 },
        .{ .id = 3, .user = 1, .total = 7 }
    };
    const users = [_]User{ .{ .id = 3, .name = "cy" }, .{ .id = 1, .name = "ada" }, .{ .id = 2, .name = "bob" } };
    var right = items(orders[0..])
        .right_join(a, users[0..], |o| => o.user, |u| => u.id)
        .map(|p| => .{ .order = if (p.a) |o| o.id else 0, .name = p.b.name })
        .collect(a);
    defer right.deinit(a);
    try #expect(right.items.len == 4
        and right.items[0].order == 1
        and right.items[1].order == 3
        and right.items[1].name == "ada");
    try #expect(right.items[2].order == 0 and right.items[2].name == "cy" and right.items[3].name == "bob"); // 没配上的照另一边的先后
    var sums = items(users[0..]).group_join(a, orders[0..], |u| => u.id, |o| => o.user).map(|p| => p.b.len).collect(a);
    defer sums.deinit(a);
    const sums_want = [_]usize{ 0, 2, 0 };
    try #expect(items(sums.items).equals(sums_want[0..]));
    try #expect(items(users[0..]).cross_join(a, orders[0..]).count() == 9
        and items(users[0..]).cross_join(a, orders[0..0]).count() == 0);
}

test "equals：长短不一样、内容不一样都不等" {
    const xs = [_]i32{ 1, 2, 3 };
    try #expect(items(xs[0..]).equals(xs[0..]) and items(xs[0..0]).equals(xs[0..0]));
    try #expect(!items(xs[0..]).equals(xs[0..2])
        and !items(xs[0..2]).equals(xs[0..])
        and !items(xs[0..2]).equals(items(xs[0..]).skip(1)));
}

test "associate / fold_by / count_by / min_max / is_empty / reversed" {
    const a = testing.allocator();
    const orders = [_]Order{
        .{ .id = 1, .user = 1, .total = 10 },
        .{ .id = 2, .user = 2, .total = 5 },
        .{ .id = 3, .user = 1, .total = 7 }
    };
    var last = items(orders[0..]).associate(a, |o| => o.user, |o| => o.id);
    defer last.deinit(a);
    try #expect(last.len() == 2 and last.get(1).! == 3 and last.get(2).! == 2);
    var totals = items(orders[0..]).fold_by(a, |o| => o.user, 100 as i32, |sum, o| => sum + o.total);
    defer totals.deinit(a);
    try #expect(totals.get(1).! == 117 and totals.get(2).! == 105);
    var counts = items(orders[0..]).count_by(a, |o| => o.user);
    defer counts.deinit(a);
    try #expect(counts.get(1).! == 2 and counts.get(2).! == 1);
    const ends = items(orders[0..]).map(|o| => o.total).min_max().!;
    try #expect(ends.min == 5 and ends.max == 10 and items(orders[0..0]).map(|o| => o.total).min_max() == null);
    try #expect(items(orders[0..0]).is_empty() and !items(orders[0..]).is_empty());
    try #expect(items(orders[0..]).filter(|o| => o.user == 1).reversed(a).map(|o| => o.id).first().! == 3);
}

//*
查询的分组（syntax.md 第 14 节、query.md 第 2 节）：`from u in users group u by u.city into g where g.count() > 1 select … collect list(a)`
里，`group … into g` 以后的子句是在“一组一组”上跑的：编译器把 group 前面的子句收进一个 Grouping(K, V)（键按第一次出现的先后），
再一组组交给后面的子句，`g` 就是一个 Group(K, V)。

Group 的聚合方法收 lambda（`g.sum(|x| => x.age)`）；`min` / `max` / `avg` / `first` 没有成员时是 null。
*//

import std.core.mem;
import std.core.testing;
import std.core.collections.list.{RawList};
import std.core.collections.hash_map.{HashMap};

// 一组：键和这一组的成员（借的：Grouping 放掉以后失效）
pub const Group(K: type, V: type) = struct {
    key: K,
    items: []const V,

    pub fn count(self: Self) usize {
        return self.items.len;
    }

    /// 满足条件的成员个数。left join 之后没配上的是一个 null 成员，count() 也会数它：只数配上的写 g.count_if(|x| => x != null)
    pub fn count_if(self: Self, f: Fn(V) bool) usize {
        var n: usize = 0;
        for x in self.items {
            if (f(x)) n += 1;
        }
        return n;
    }

    pub fn any(self: Self, f: Fn(V) bool) bool {
        for x in self.items {
            if (f(x)) return true;
        }
        return false;
    }

    pub fn all(self: Self, f: Fn(V) bool) bool {
        for x in self.items {
            if (!f(x)) return false;
        }
        return true;
    }

    // 成员的和（空的是 0）
    pub fn sum(self: Self, f: Fn(V) $R) R {
        var acc: R = 0;
        for x in self.items { acc += f(x); }
        return acc;
    }

    pub fn min(self: Self, f: Fn(V) $R) ?R {
        var best: ?R = null;
        for x in self.items {
            const v = f(x);
            if (best) |b| { if (v < b) best = v; } else best = v;
        }
        return best;
    }

    pub fn max(self: Self, f: Fn(V) $R) ?R {
        var best: ?R = null;
        for x in self.items {
            const v = f(x);
            if (best) |b| { if (v > b) best = v; } else best = v;
        }
        return best;
    }

    // 平均（没有成员是 null）
    pub fn avg(self: Self, f: Fn(V) $R) ?f64 {
        if (self.items.len == 0) return null;
        var acc: f64 = 0;
        for x in self.items { acc += f(x) as f64; }
        return acc / (self.items.len as f64);
    }

    pub fn first(self: Self) ?V {
        return if (self.items.len == 0) null else self.items[0];
    }

    pub fn last(self: Self) ?V {
        return if (self.items.len == 0) null else self.items[self.items.len - 1];
    }
};

// 按键分组：键按第一次出现的先后，每个键一组成员（成员按放进来的先后）
pub const Grouping(K: type, V: type) = struct {
    keys: RawList(K) = .{},
    lists: RawList(RawList(V)) = .{},
    index: HashMap(K, usize) = .{},

    pub fn push(self: *Self, a: mem.Allocator, k: K, v: V) void {
        if (self.index.get_ptr(k)) |at| {
            self.lists.items[at.*].push(a, v);
            return;
        }
        self.index.put(a, k, self.keys.items.len);
        self.keys.push(a, k);
        var fresh: RawList(V) = .{};
        fresh.push(a, v);
        self.lists.push(a, fresh);
    }

    pub fn len(self: *const Self) usize {
        return self.keys.items.len;
    }

    // 第 i 组
    pub fn at(self: *const Self, i: usize) Group(K, V) {
        return .{ .key = self.keys.items[i], .items = self.lists.items[i].items };
    }

    pub fn deinit(self: *Self, a: mem.Allocator) void {
        for *l in self.lists.items { l.deinit(a); }
        self.lists.deinit(a);
        self.keys.deinit(a);
        self.index.deinit(a);
    }
};

test "分组：键按第一次出现的先后，成员按放进来的先后；聚合方法" {
    const a = testing.allocator();
    var g: Grouping([]const u8, u32) = .{};
    defer g.deinit(a);
    g.push(a, "london", 36);
    g.push(a, "paris", 12);
    g.push(a, "london", 70);
    try #expect(g.len() == 2);
    const first = g.at(0);
    try #expect(first.key == "london" and first.count() == 2);
    try #expect(first.sum(|x| => x) == 106);
    try #expect(first.max(|x| => x).! == 70 and first.min(|x| => x).! == 36);
    try #expect(first.any(|x| => x > 60) and !first.all(|x| => x > 60));
    const second = g.at(1);
    try #expect(second.key == "paris" and second.avg(|x| => x).! == 12.0);
}

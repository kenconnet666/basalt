//*
序列上的集合运算和分批（分配器写在调用处；index.bsl 的方法包着它们）：
- union_distinct / intersect / except(a, 另一边)：两边合起来去重 / 两边都有的 / 只有自己有的；都去重、按自己这边第一次出现的先后
  （同 C# 的 Union / Intersect / Except；union 是关键字，名字同 basalt-query 的 union_distinct）；不去重的合并是 chain；
- batches(a, n)：每 n 个一批（最后一批可能不满）。每一批借着同一块内存，取下一批就盖掉——要留下来的先拷；切片上不分配的是 chunks。
*//

import std.core.mem;
import std.core.collections.list.{RawList};
import std.core.collections.hash_map.{Set};

// 自己这边的元素里，另一边有（want 是真）或者没有（假）的，去重
pub const Within(I: type, comptime want: bool) = struct {
    a: mem.Allocator,
    src: I,
    other: Set(Item(I)),
    seen: Set(Item(I)) = .{},

    pub fn next(self: *Self) ?Item(I) {
        while (self.src.next()) |x| {
            if (self.other.contains(x) == want and !self.seen.put(self.a, x)) return x;
        }
        return null;
    }

    pub fn deinit(self: *Self) void {
        self.other.deinit(self.a);
        self.seen.deinit(self.a);
        drop(&self.src);
    }
};

// 另一边（切片、序列、带 next() 的）收成集合
pub fn set_of(a: mem.Allocator, T: type, other: $J) Set(T) {
    var out = Set(T){};
    for x in other { _ = out.put(a, x); }
    return out;
}

pub const Batches(I: type) = struct {
    a: mem.Allocator,
    src: I,
    n: usize,
    buf: RawList(Item(I)) = .{},

    pub fn next(self: *Self) ?[]const Item(I) {
        self.buf.clear();
        while (self.buf.items.len < self.n) {
            self.buf.push(self.a, self.src.next() ?? break);
        }
        return if (self.buf.items.len == 0) null else self.buf.items;
    }

    pub fn deinit(self: *Self) void {
        self.buf.deinit(self.a);
        drop(&self.src);
    }
};

import std.core.testing;
import .index.{items, range, Item, drop};

test "union_distinct / intersect / except：去重、按自己这边的先后" {
    const a = testing.allocator();
    const xs = [_]i32{ 3, 1, 3, 2, 1 };
    const ys = [_]i32{ 2, 5, 3, 5 };
    var both = items(xs[0..]).intersect(a, ys[0..]).collect(a);
    defer both.deinit(a);
    const both_want = [_]i32{ 3, 2 };
    try #expect(items(both.items).equals(both_want[0..]));
    var only = items(xs[0..]).except(a, items(ys[0..]).filter(|y| => y != 2)).collect(a); // 另一边也能是一条链
    defer only.deinit(a);
    const only_want = [_]i32{ 1, 2 };
    try #expect(items(only.items).equals(only_want[0..]));
    var all = items(xs[0..]).union_distinct(a, items(ys[0..])).collect(a);
    defer all.deinit(a);
    const all_want = [_]i32{ 3, 1, 2, 5 };
    try #expect(items(all.items).equals(all_want[0..]));
    const none: []const i32 = &.{};
    try #expect(items(xs[0..]).intersect(a, none).count() == 0 and items(none).except(a, ys[0..]).first() == null);
}

test "batches：最后一批不满；0 当 1；提前停下照样放掉" {
    const a = testing.allocator();
    var sizes = range(0, 7).batches(a, 3).map(|b| => b.len * 100 + b[0]).collect(a);
    defer sizes.deinit(a);
    const sizes_want = [_]usize{ 300, 303, 106 };
    try #expect(items(sizes.items).equals(sizes_want[0..]));
    try #expect(range(0, 2).batches(a, 0).count() == 2 and range(0, 0).batches(a, 4).count() == 0);
    for b in range(0, 100).batches(a, 10) {
        if (b[0] == 20) break;
    }
}

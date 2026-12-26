//*
保序的哈希表（docs/std.md 第 1 节）：按放进去的顺序排着（entries 直接下标、for），另有一张键 → 下标的 HashMap 来找。
remove 保序（后面的往前挪，O(n)），swap_remove 不保序（最后一个填过来，O(1)）。全 0（.{}）就是空的；要分配的方法收分配器。只给一个线程用。

    var m: ArrayHashMap([]const u8, u32) = .{};
    // 用完后调用 m.deinit(a)，提前返回也要释放。
    try m.put(a, "b", 2);
    for e in m.entries.items { … }     // 按放进去的顺序
*//

import std.core.mem;

pub const ArrayHashMap(K: type, V: type) = struct {
    entries: RawList(Entry(K, V)) = .{},
    index: HashMap(K, usize) = .{},

    pub fn deinit(self: *Self, a: mem.Allocator) void {
        self.entries.deinit(a);
        self.index.deinit(a);
    }

    pub fn len(self: *const Self) usize {
        return self.entries.items.len;
    }

    pub fn is_empty(self: *const Self) bool {
        return self.entries.items.len == 0;
    }

    // 按放进去的顺序
    pub fn items(self: *const Self) []Entry(K, V) {
        return self.entries.items;
    }

    // 键对应的值（拷一份；有 deinit 的值不给拷，用 get_ptr）；没有是 null
    pub fn get(self: *const Self, k: K) ?V {
        if (comptime #has_method(V, "deinit"))
            #compile_error($"ArrayHashMap.get gives a copy, and {#type_name(V)} has a 'deinit' (the copy still belongs to the container): use get_ptr");
        const i = self.index.get(k) ?? return null;
        return self.entries.items[i].value;
    }

    // 值的指针（能改）；没有是 null。增删以后不能再用
    pub fn get_ptr(self: *const Self, k: K) ?*V {
        const i = self.index.get(k) ?? return null;
        return &self.entries.items[i].value;
    }

    pub fn contains(self: *const Self, k: K) bool {
        return self.index.contains(k);
    }

    // 放进去（放在最后）；已经有这个键就换掉值、位置不变
    pub fn put(self: *Self, a: mem.Allocator, k: K, v: V) void {
        if (self.index.get(k)) |i| {
            self.entries.items[i].value = v;
            return;
        }
        self.entries.push(a, .{ .key = k, .value = v });
        self.index.put(a, k, self.entries.items.len - 1);
    }

    // 键对应的值的指针；没有就先放进 v（放在最后）。增删以后指针不能再用
    pub fn get_or_put(self: *Self, a: mem.Allocator, k: K, v: V) *V {
        const i = self.index.get_or_put(a, k, self.entries.items.len).*;
        if (i == self.entries.items.len) self.entries.push(a, .{ .key = k, .value = v });
        return &self.entries.items[i].value;
    }

    // 拿掉，后面的往前挪（保序，O(n)）；返回它的值，没有是 null
    pub fn remove(self: *Self, k: K) ?V {
        const i = self.index.remove(k) ?? return null;
        const e = self.entries.remove(i);
        for *moved in self.entries.items[i..] { self.index.get_ptr(moved.key).!.* -= 1; }
        return e.value;
    }

    // 拿掉，最后一个填过来（不保序，O(1)）；返回它的值，没有是 null
    pub fn swap_remove(self: *Self, k: K) ?V {
        const i = self.index.remove(k) ?? return null;
        const e = self.entries.swap_remove(i);
        if (i < self.entries.items.len) self.index.get_ptr(self.entries.items[i].key).!.* = i;
        return e.value;
    }

    pub fn clear(self: *Self) void {
        self.entries.clear();
        self.index.clear();
    }
};

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "get_or_put：没有的放在最后，有的位置不变" {
    const a = testing.allocator();
    var m: ArrayHashMap([]const u8, u32) = .{};
    defer m.deinit(a);
    for w in ([_][]const u8{ "b", "a", "b", "c", "b" }) { m.get_or_put(a, w, 0).* += 1; }
    try #expect(m.len() == 3 and m.items()[0].key == "b" and m.items()[0].value == 3 and m.items()[2].key == "c");
}

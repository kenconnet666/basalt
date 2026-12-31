//*
保序的哈希表（docs/std.md 第 1 节）：按放进去的顺序排着（entries 直接下标、for），另有一张键 → 下标的 HashMap 来找。
remove 保序（后面的往前挪，O(n)），swap_remove 不保序（最后一个填过来，O(1)）。全 0（.{}）就是空的；要分配的方法收分配器。只给一个线程用。

    var m: ArrayHashMap([]const u8, u32) = .{};
    // 用完后调用 m.deinit(a)，提前返回也要释放。
    try m.put(a, "b", 2);
    for e in m { … e.key … e.value … }  // 按放进去的顺序
*//

import std.core.mem;

pub const ArrayHashMap(K: type, V: type) = struct {
    entries: RawList(Entry(K, V)) = .{},
    index: HashMap(K, usize) = .{},

    pub fn deinit(self: *Self, a: mem.Allocator) void {
        self.entries.deinit(a);
        self.index.deinit(a);
    }

    /// 拷一份，从 a 分配（按值拷，次序照旧）
    @also_called("copy", "duplicate", "dupe")
    pub fn clone(self: *const Self, a: mem.Allocator) Self {
        return .{ .entries = self.entries.clone(a), .index = self.index.clone(a) };
    }

    /// other 里的都放进来：没有的接在最后，键一样的换成 other 的值、位置不动
    @also_called("merge", "update", "extend", "add_all", "insert_all")
    pub fn put_all(self: *Self, a: mem.Allocator, other: *const Self) void {
        for e in other.items() { self.put(a, e.key, e.value); }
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

    // for e in m：同 HashMap，一项是 *Entry（键别改）
    pub fn iter(self: *const Self) ArrayMapIter(K, V) {
        return .{ .rest = self.entries.items };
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
    @keeps
    pub fn put(self: *Self, a: mem.Allocator, k: K, v: V) void {
        if (self.index.get(k)) |i| {
            self.entries.items[i].value = v;
            return;
        }
        self.entries.push(a, .{ .key = k, .value = v });
        self.index.put(a, k, self.entries.items.len - 1);
    }

    // 键对应的值的指针；没有就先放进 v（放在最后）。增删以后指针不能再用
    @keeps
    pub fn get_or_put(self: *Self, a: mem.Allocator, k: K, v: V) *V {
        const i = self.index.get_or_put(a, k, self.entries.items.len).*;
        if (i == self.entries.items.len) self.entries.push(a, .{ .key = k, .value = v });
        return &self.entries.items[i].value;
    }

    // 拿掉，后面的往前挪（保序，O(n)）；返回它的值，没有是 null
    @discardable
    pub fn remove(self: *Self, k: K) ?V {
        const i = self.index.remove(k) ?? return null;
        const e = self.entries.remove(i);
        for *moved in self.entries.items[i..] { self.index.get_ptr(moved.key).!.* -= 1; }
        return e.value;
    }

    // 拿掉，最后一个填过来（不保序，O(1)）；返回它的值，没有是 null
    @discardable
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

pub const ArrayMapIter(K: type, V: type) = struct {
    rest: []Entry(K, V),

    // 下一个；完了是 null
    pub fn next(self: *Self) ?*Entry(K, V) {
        if (self.rest.len == 0) return null;
        defer self.rest = self.rest[1..];
        return &self.rest[0];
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

test "直接 for、items()：都按放进去的顺序，值能就地改" {
    const a = testing.allocator();
    var m: ArrayHashMap([]const u8, i32) = .{};
    defer m.deinit(a);
    for name, i in [_][]const u8{ "c", "a", "b" }, [0..) { m.put(a, name, i as i32); }
    for e in m { e.value += 10; }
    var sum: i32 = 0;
    for e in m.items() { sum = sum * 10 + e.value - 10; }
    var names: [3]u8 = undefined;
    for e, i in m, [0..) { names[i] = e.key[0]; }
    for .{ .key, .value } in m.items() { try #expect(m.get(key) == value); }
    try #expect(sum == 12 and names[0..] == "cab");
}

test "clone、put_all：各是各的一份，次序照旧；键一样的换值不挪位置" {
    const a = testing.allocator();
    var m: ArrayHashMap([]const u8, u32) = .{};
    defer m.deinit(a);
    m.put(a, "b", 1);
    m.put(a, "a", 2);
    var c = m.clone(a);
    defer c.deinit(a);
    c.put(a, "b", 9);
    c.put(a, "c", 3);
    try #expect(m.len() == 2 and m.get("b") == 1);
    m.put_all(a, &c);
    try #expect(m.len() == 3 and m.items()[0].key == "b" and m.items()[0].value == 9 and m.items()[2].key == "c");
}

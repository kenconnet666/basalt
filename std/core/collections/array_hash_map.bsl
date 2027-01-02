//*
保序的哈希表（docs/std.md 第 1 节）：按放进去的顺序排着（entries 直接下标、for），另有一张键 → 下标的 HashMap 来找。
remove 保序（后面的往前挪，O(n)），swap_remove 不保序（最后一个填过来，O(1)）。全 0（.{}）就是空的；要分配的方法收分配器。只给一个线程用。

    var m: ArrayHashMap([]const u8, u32) = .{};
    // 用完后调用 m.deinit(a)，提前返回也要释放。
    m.put(a, "b", 2);
    for e in m { … e.key … e.value … }  // 按放进去的顺序
*//

import std.core.mem;

pub const ArrayHashMap(K: type, V: type) = struct {
    entries: RawList(Entry(K, V)) = .{},
    index: HashMap(K, usize) = .{},

    pub const Key = K;
    pub const Value = V;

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

    /// 存着的那一项（同 HashMap.get_entry）：值能改、键别改；没有是 null。增删以后不能再用
    @also_called("get_key_value", "find_entry", "get_key", "getEntry")
    pub fn get_entry(self: *const Self, k: K) ?*Entry(K, V) {
        const i = self.index.get(k) ?? return null;
        return &self.entries.items[i];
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

    /// 同 HashMap.get_or_put_copy：头一次放进去时抄一份键
    @also_called("get_or_put_dupe", "entry_ref", "get_or_put_owned", "put_copy")
    pub fn get_or_put_copy(self: *Self, a: mem.Allocator, k: K, v: V) *V {
        if (self.get_ptr(k)) |p| return p;
        return self.get_or_put(a, mem.dupe(a, #elem(K), k), v);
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

    /// 只留 keep 说要的，次序照旧（同 HashMap.retain）
    @also_called("filter_in_place", "keep_if")
    pub fn retain(self: *Self, keep: Fn(K, *V) bool) void {
        var n: usize = 0;
        for *e in self.entries.items {
            if (!keep(e.key, &e.value)) { _ = self.index.remove(e.key); continue; }
            if (&self.entries.items[n] != e) {
                self.entries.items[n] = e.*;
                self.index.get_ptr(e.key).!.* = n;
            }
            n += 1;
        }
        self.entries.truncate(n);
    }

    /// 换成这个次序（稳定的）：m.sort_by(|x, y| => x.value > y.value)。之后遍历就照它，找还是一样快
    @also_called("sort", "sort_by_value", "sort_unstable_by")
    pub fn sort_by(self: *Self, less: Fn(*const Entry(K, V), *const Entry(K, V)) bool) void {
        self.entries.items.sort_by(less);
        for e, i in self.entries.items, [0..) {
            const at = self.index.get_ptr(e.key) ?? #panic(
                "a key of this map has changed since it was put in: its text was in memory that is gone or used again (get_or_put_copy keeps a copy)"
            );
            at.* = i;
        }
    }

    /// 每一项抄成一个切片，从 a 分配（同 HashMap.to_slice；不想抄的直接看 items()）
    pub fn to_slice(self: *const Self, a: mem.Allocator) []Entry(K, V) {
        return mem.dupe(a, Entry(K, V), self.entries.items);
    }

    /// 键抄成一个切片，从 a 分配，照放进去的次序
    pub fn keys(self: *const Self, a: mem.Allocator) []K {
        const out = mem.alloc(a, K, self.len());
        for *k, e in out, self.entries.items { k.* = e.key; }
        return out;
    }

    /// 值抄成一个切片，和 keys 给的次序一样
    pub fn values(self: *const Self, a: mem.Allocator) []V {
        const out = mem.alloc(a, V, self.len());
        for *v, e in out, self.entries.items { v.* = e.value; }
        return out;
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

test "get_entry：存着的键和值" {
    const a = testing.allocator();
    var m: ArrayHashMap([]const u8, u32) = .{};
    defer m.deinit(a);
    m.put(a, "x", 1);
    m.get_entry("x").!.value = 5;
    try #expect(m.get("x") == 5 and m.get_entry("x").!.key == "x" and m.get_entry("y") == null);
}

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

test "retain、sort_by 以后还找得到；keys、values、to_slice 照次序" {
    const a = testing.allocator();
    var m: ArrayHashMap([]const u8, u32) = .{};
    defer m.deinit(a);
    for k, v in [_][]const u8{ "c", "a", "d", "b" }, [_]u32{ 3, 1, 4, 2 } { m.put(a, k, v); }
    m.retain(|k, v| => { v.* *= 10; return k != "d"; });
    try #expect(m.len() == 3 and m.get("d") == null and m.get("b") == 20);
    m.sort_by(|x, y| => x.value > y.value);
    const ks = m.keys(a);
    defer mem.free(a, ks);
    const vs = m.values(a);
    defer mem.free(a, vs);
    try #expect(ks[0] == "c" and ks[2] == "a" and vs[0] == 30 and vs[2] == 10);
    try #expect(m.get("a") == 10 and m.remove("c") == 30 and m.get("a") == 10 and m.items()[1].key == "a");
    const all = m.to_slice(a);
    defer mem.free(a, all);
    try #expect(all.len == 2 and all[0].key == "b");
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

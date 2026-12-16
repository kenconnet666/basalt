//*
绑在 arena 上的容器（std.md 第 5 节，第十五批）：一次性的、跟着一块 arena 一起放的列表和表——不用每次传分配器、也不用 deinit，
arena reset / deinit 时连同它们一起没了。arena.list(T)、arena.map(K, V) 造（mem.Arena 上的方法）。只给一个线程用（arena 也是）。

    var arena = mem.Arena.init(mem.c_allocator());
    // 用完后调用 arena.deinit()，提前返回也要释放。
    var names = arena.list([]const u8);
    try names.push("a");                     // 不传分配器
    var seen = arena.map([]const u8, u32);
    try seen.put("a", 1);

增删和普通的 List、HashMap 一样（底下就是它们，分配器是这块 arena 的）；扩容时旧的那块留在 arena 里，到 reset 才回收。
*//

import std.core.mem;
import .list.{List};
import .hash_map.{HashMap, MapIter};

pub const ArenaList(T: type) = struct {
    arena: *mem.Arena,
    inner: List(T) = .{},

    pub fn len(self: *const Self) usize {
        return self.inner.len();
    }

    // 装着的那些（增删以后要重新拿：可能搬了家）
    pub fn items(self: *const Self) []T {
        return self.inner.as_slice();
    }

    pub fn push(self: *Self, x: T) mem.Error!void {
        return self.inner.push(self.arena.allocator(), x);
    }

    pub fn append_slice(self: *Self, xs: []const T) mem.Error!void {
        return self.inner.append_slice(self.arena.allocator(), xs);
    }

    pub fn insert(self: *Self, i: usize, x: T) mem.Error!void {
        return self.inner.insert(self.arena.allocator(), i, x);
    }

    pub fn pop(self: *Self) ?T {
        return self.inner.pop();
    }

    pub fn remove(self: *Self, i: usize) T {
        return self.inner.remove(i);
    }

    pub fn swap_remove(self: *Self, i: usize) T {
        return self.inner.swap_remove(i);
    }

    pub fn clear(self: *Self) void {
        self.inner.clear();
    }
};

pub const ArenaMap(K: type, V: type) = struct {
    arena: *mem.Arena,
    inner: HashMap(K, V) = .{},

    pub fn len(self: *const Self) usize {
        return self.inner.len();
    }

    pub fn get(self: *const Self, k: K) ?V {
        return self.inner.get(k);
    }

    pub fn get_ptr(self: *const Self, k: K) ?*V {
        return self.inner.get_ptr(k);
    }

    pub fn contains(self: *const Self, k: K) bool {
        return self.inner.contains(k);
    }

    pub fn put(self: *Self, k: K, v: V) mem.Error!void {
        return self.inner.put(self.arena.allocator(), k, v);
    }

    pub fn remove(self: *Self, k: K) ?V {
        return self.inner.remove(k);
    }

    pub fn clear(self: *Self) void {
        self.inner.clear();
    }

    pub fn iter(self: *const Self) MapIter(K, V) {
        return self.inner.iter();
    }
};

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "绑在 arena 上的列表和表：不传分配器、不 deinit，arena 放掉时一起没了（测试分配器查泄漏）" {
    var arena = mem.Arena.init(testing.allocator());
    const failed_with: ?anyerror = finish: {
        var xs = arena.list(u32);
        for (0..100) |i| (xs.push(i as u32) catch |err| break :finish err);
        const more = [_]u32{ 7, 8 };
        xs.append_slice(&more) catch |err| break :finish err;
        #expect(xs.len() == 102 and xs.items()[101] == 8 and xs.pop().? == 8) catch |err| break :finish err;
        var m = arena.map([]const u8, u32);
        m.put("a", 1) catch |err| break :finish err;
        m.put("b", 2) catch |err| break :finish err;
        m.put("a", 3) catch |err| break :finish err;
        #expect(m.len() == 2 and m.get("a").? == 3 and m.contains("b") and m.remove("b").? == 2) catch |err| break :finish err;
        var total: u32 = 0;
        var it = m.iter();
        while (it.next()) |e| total += e.value;
        #expect(total == 3) catch |err| break :finish err;
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}

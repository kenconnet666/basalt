//*
动态数组（docs/std.md 第 1、5 节）：items 是装着的那些（直接下标、for），cap 是分配了多少。
全 0（.{}）就是空的；要分配的方法收分配器（不存在里面：同一个 List 一直用同一个分配器）。只给一个线程用。

    var xs: List(u32) = .{};
    // 用完后调用 xs.deinit(a)，提前返回也要释放。
    try xs.push(a, 5);
    for (xs.items) |x| …
*//

import std.core.mem;

pub const List(T: type) = struct {
    items: []T = &.{},
    cap: usize = 0,

    // 先分配好 n 个的地方
    pub fn init_capacity(a: mem.Allocator, n: usize) mem.Error!Self {
        var self: Self = .{};
        self.ensure_capacity(a, n) catch |err| return err;
        return self;
    }

    // 放掉分配的（之后又是空的）
    pub fn deinit(self: *Self, a: mem.Allocator) void {
        mem.free(a, self.items.ptr[0..self.cap]);
        self.* = .{};
    }

    pub fn len(self: *const Self) usize {
        return self.items.len;
    }

    pub fn is_empty(self: *const Self) bool {
        return self.items.len == 0;
    }

    // 交出装着的那些（按长度重新分配，调用方 mem.free）；之后 List 是空的
    @releases
    pub fn to_owned_slice(self: *Self, a: mem.Allocator) mem.Error![]T {
        const out = mem.realloc(a, self.items.ptr[0..self.cap], self.items.len) catch |err| return err;
        self.* = .{};
        return out;
    }

    // 不拷贝的视图（同 items）
    pub fn as_slice(self: *const Self) []T {
        return self.items;
    }

    // 最后一个；空的是 null
    pub fn last(self: *const Self) ?T {
        if (self.items.len == 0) return null;
        return self.items[^1];
    }

    // 至少能放 n 个（不够时按两倍长）
    pub fn ensure_capacity(self: *Self, a: mem.Allocator, n: usize) mem.Error!void {
        if (n <= self.cap) return;
        return self.grow(a, n);
    }

    // 扩容：少走的那条路（同 Rust 的 RawVec::grow_one 标 #[cold]）。调它的分支跟着当冷的，
    // 不内联：push 这些热的内联进调用方时不把扩容的代码一起带进去
    @cold
    @inline(.never)
    fn grow(self: *Self, a: mem.Allocator, n: usize) mem.Error!void {
        var cap = if (self.cap < 8) 8 else self.cap * 2;
        if (cap < n) cap = n;
        const grown = mem.realloc(a, self.items.ptr[0..self.cap], cap) catch |err| return err;
        self.items = grown[0..self.items.len];
        self.cap = cap;
    }

    // 放到最后
    pub fn push(self: *Self, a: mem.Allocator, x: T) mem.Error!void {
        const n = self.items.len;
        if (n == self.cap) (self.grow(a, n + 1) catch |err| return err);
        self.items = self.items.ptr[0 .. n + 1];
        self.items[n] = x;
    }

    // 一串都放到最后
    pub fn append_slice(self: *Self, a: mem.Allocator, xs: []const T) mem.Error!void {
        const n = self.items.len;
        self.ensure_capacity(a, n + xs.len) catch |err| return err;
        self.items = self.items.ptr[0 .. n + xs.len];
        for (xs, 0..) |x, i| self.items[n + i] = x;
    }

    // 拿掉最后一个；空的是 null
    pub fn pop(self: *Self) ?T {
        const n = self.items.len;
        if (n == 0) return null;
        const x = self.items[n - 1];
        self.items = self.items[0 .. n - 1];
        return x;
    }

    // 插在第 i 个前面（i 可以等于长度：放到最后），后面的往后挪
    pub fn insert(self: *Self, a: mem.Allocator, i: usize, x: T) mem.Error!void {
        const n = self.items.len;
        _ = self.items.ptr[0..n][i..]; // i ≤ 长度（debug 档查）
        self.ensure_capacity(a, n + 1) catch |err| return err;
        self.items = self.items.ptr[0 .. n + 1];
        var k = n;
        while (k > i) : (k -= 1) self.items[k] = self.items[k - 1];
        self.items[i] = x;
    }

    // 把 [start, start + n) 换成 xs（长度可以不同，后面的跟着挪；同 Zig 的 replaceRange）
    pub fn replace_range(self: *Self, a: mem.Allocator, start: usize, n: usize, xs: []const T) mem.Error!void {
        const old = self.items.len;
        const end = start + n;
        _ = self.items[start..end]; // 范围在里面（debug 档查）
        const len = old - n + xs.len;
        if (xs.len > n) {
            self.ensure_capacity(a, len) catch |err| return err;
            self.items = self.items.ptr[0..len];
            mem.copy_backwards(self.items[start + xs.len .. len], self.items[end..old]);
        } else if (xs.len < n) {
            mem.copy_forwards(self.items[start + xs.len .. len], self.items[end..old]);
            self.items = self.items[0..len];
        }
        mem.copy_forwards(self.items[start .. start + xs.len], xs);
    }

    // 拿掉第 i 个，后面的往前挪（保序，O(n)）
    pub fn remove(self: *Self, i: usize) T {
        const x = self.items[i];
        const n = self.items.len;
        for (i .. n - 1) |k| self.items[k] = self.items[k + 1];
        self.items = self.items[0 .. n - 1];
        return x;
    }

    // 拿掉第 i 个，最后一个填过来（不保序，O(1)）
    pub fn swap_remove(self: *Self, i: usize) T {
        const x = self.items[i];
        const n = self.items.len;
        self.items[i] = self.items[n - 1];
        self.items = self.items[0 .. n - 1];
        return x;
    }

    // 清空（留着分配的）
    pub fn clear(self: *Self) void {
        self.items = self.items[0..0];
    }

    // 拷一份（元素按值拷）
    pub fn clone(self: *const Self, a: mem.Allocator) mem.Error!Self {
        var out = Self.init_capacity(a, self.items.len) catch |err| return err;
        out.items = out.items.ptr[0..self.items.len];
        for (self.items, 0..) |x, i| out.items[i] = x;
        return out;
    }
};

import std.core.testing;

test "replace_range：变长、变短、一样长、在末尾" {
    const a = testing.allocator();
    var xs: List(u8) = .{};
    const failed_with: ?anyerror = finish: {
        xs.append_slice(a, "hello world") catch |err| break :finish err;
        xs.replace_range(a, 6, 5, "basalt!") catch |err| break :finish err;
        #expect(xs.items == "hello basalt!") catch |err| break :finish err;
        xs.replace_range(a, 0, 6, "") catch |err| break :finish err;
        #expect(xs.items == "basalt!") catch |err| break :finish err;
        xs.replace_range(a, 0, 3, "BAS") catch |err| break :finish err;
        #expect(xs.items == "BASalt!") catch |err| break :finish err;
        xs.replace_range(a, xs.items.len, 0, "?") catch |err| break :finish err;
        #expect(xs.items == "BASalt!?") catch |err| break :finish err;
        break :finish null;
    };
    xs.deinit(a);
    if (failed_with) |failure| return failure;
}

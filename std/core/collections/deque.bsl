//*
双端队列（docs/std.md 第 1、5 节）：环形缓冲，两头 O(1) 放、拿，q[i] 按从前往后的下标。
全 0（.{}）就是空的；要分配的方法收分配器。只给一个线程用。

    var q: Deque(u32) = .{};
    // 用完后调用 q.deinit(a)，提前返回也要释放。
    q.push_back(a, 1);
    q.push_front(a, 0);
    while (q.pop_front()) |x| …
*//

import std.core.mem;
import .list.{Looked, look};

pub const Deque(T: type) = struct {
    buf: []T = &.{}, // 容量是 2 的幂（下标按位与回绕）
    head: usize = 0, // 第一个在 buf 里的位置
    count: usize = 0,

    pub fn deinit(self: *Self, a: mem.Allocator) void {
        mem.free(a, self.buf);
        self.* = .{};
    }

    pub fn len(self: *const Self) usize {
        return self.count;
    }

    pub fn is_empty(self: *const Self) bool {
        return self.count == 0;
    }

    // 从前往后第 i 个（拷一份；有 deinit 的不给拷，用 get_ptr。i < 长度，debug 档查）
    pub fn get(self: *const Self, i: usize) T {
        if (comptime #has_method(T, "deinit"))
            #compile_error($"Deque.get gives a copy, and {#type_name(T)} has a 'deinit' (the copy still belongs to the container): use get_ptr");
        return self.get_ptr(i).*;
    }

    // 第 i 个的指针（能改；增删以后不能再用）
    pub fn get_ptr(self: *const Self, i: usize) *T {
        _ = &self.buf[0..self.count][i]; // 下标查
        return &self.buf[(self.head + i) & (self.buf.len - 1)];
    }

    // q[i]：从前往后第 i 个（i < 长度，debug 档查）；q 能改时 q[i] = x、&q[i] 也行
    pub fn operator[](self: *Self, i: usize) *T {
        return self.get_ptr(i);
    }

    pub fn operator[](self: *const Self, i: usize) *const T {
        return self.get_ptr(i);
    }

    // 最前面的、最后面的（有 deinit 的给指针，同 for 走一遍时）
    pub fn front(self: *const Self) ?Looked(T) {
        if (self.count == 0) return null;
        return look(self.get_ptr(0));
    }

    pub fn back(self: *const Self) ?Looked(T) {
        if (self.count == 0) return null;
        return look(self.get_ptr(self.count - 1));
    }

    @keeps
    pub fn push_back(self: *Self, a: mem.Allocator, x: T) void {
        if (self.count == self.buf.len) self.grow(a);
        self.buf[(self.head + self.count) & (self.buf.len - 1)] = x;
        self.count += 1;
    }

    @keeps
    pub fn push_front(self: *Self, a: mem.Allocator, x: T) void {
        if (self.count == self.buf.len) self.grow(a);
        self.head = (self.head + self.buf.len - 1) & (self.buf.len - 1);
        self.buf[self.head] = x;
        self.count += 1;
    }

    @discardable
    pub fn pop_front(self: *Self) ?T {
        if (self.count == 0) return null;
        const x = self.buf[self.head];
        self.head = (self.head + 1) & (self.buf.len - 1);
        self.count -= 1;
        return x;
    }

    @discardable
    pub fn pop_back(self: *Self) ?T {
        if (self.count == 0) return null;
        self.count -= 1;
        return self.buf[(self.head + self.count) & (self.buf.len - 1)];
    }

    // 清空（留着分配的）
    pub fn clear(self: *Self) void {
        self.head = 0;
        self.count = 0;
    }

    // 从前往后：for x in q { … }；有 deinit 的（装着一个个 List）x 是指针，还归队列管
    pub fn iter(self: *const Self) DequeIter(T) {
        return .{ .deque = self };
    }

    // 满了：容量翻倍，元素按顺序搬到新缓冲的开头
    fn grow(self: *Self, a: mem.Allocator) void {
        const cap: usize = if (self.buf.len == 0) 8 else self.buf.len * 2;
        const buf = mem.alloc(a, T, cap);
        for i in [0..self.count) { buf[i] = self.buf[(self.head + i) & (self.buf.len - 1)]; }
        mem.free(a, self.buf);
        self.buf = buf;
        self.head = 0;
    }
};

pub const DequeIter(T: type) = struct {
    deque: *const Deque(T),
    next_index: usize = 0,

    pub fn next(self: *Self) ?Looked(T) {
        if (self.next_index >= self.deque.count) return null;
        defer self.next_index += 1;
        return look(self.deque.get_ptr(self.next_index));
    }
};

import std.core.testing;
import .list.{List};

test "装着要释放的、可能出错的：照样走一遍、看两头、按下标改" {
    const a = testing.allocator();
    var q: Deque(List(u32)) = .{};
    defer {
        for x in q { x.deinit(); }
        q.deinit(a);
    }
    for k in [1 as u32 .. 4) {
        var one = List(u32).init(a);
        for i in [0..k) { one.push(i); }
        q.push_back(a, one);
    }
    var n: usize = 0;
    for x in q { n = n * 10 + x.items.len; }
    try #expect(n == 123 and q.front().!.items.len == 1 and q.back().!.items.len == 3);
    var f: Deque(!u32) = .{};
    defer f.deinit(a);
    f.push_back(a, 3);
    f.push_back(a, 4);
    f[0] = error.nope;
    n = 0;
    for x in f { n = n * 10 + (x catch 1); }
    try #expect(n == 14);
}

test "下标：从前往后数，绕过了末尾的照样；能赋值、能取地址，只读的只能看" {
    const a = testing.allocator();
    var q: Deque(i32) = .{};
    defer q.deinit(a);
    for i in [0 as i32 .. 6) { q.push_back(a, i); }
    for _ in [0 as u32 .. 3) { _ = q.pop_front(); }
    for i in [6 as i32 .. 9) { q.push_back(a, i); } // 3 4 5 6 7 8，后几个绕到了开头
    q[0] = 30;
    q[5] += 1;
    const p = &q[1];
    p.* = 40;
    const seen: *const Deque(i32) = &q;
    var all: [6]i32 = undefined;
    for *x, i in all, [0..) { x.* = seen[i]; }
    try #expect(all == [_]i32{ 30, 40, 5, 6, 7, 9 });
}

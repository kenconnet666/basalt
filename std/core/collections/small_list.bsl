//*
小列表（docs/std.md 第 1、5 节）：前 n 个放在自己里面（不分配），多了才搬到堆上（之后同 List）。
常是很少几个、偶尔很多的（一个节点的子节点、一个实体的组件）。全 0 就是空的；要分配的方法收分配器。只给一个线程用。

    var xs: SmallList(u32, 4) = .{};
    // 用完后调用 xs.deinit(a)，提前返回也要释放。
    try xs.push(a, 1);
    for x in xs.items() { … }
*//

import std.core.mem;

pub const SmallList(T: type, comptime n: usize) = struct {
    inline_buf: [n]T = undefined,
    heap: []T = &.{}, // 搬到堆上以后：容量是 heap.len
    count: usize = 0,

    pub fn deinit(self: *Self, a: mem.Allocator) void {
        mem.free(a, self.heap);
        self.heap = &.{};
        self.count = 0;
    }

    pub fn len(self: *const Self) usize {
        return self.count;
    }

    pub fn is_empty(self: *const Self) bool {
        return self.count == 0;
    }

    // 装着的那些（增删以后要重新拿：可能搬了家）
    pub fn items(self: *Self) []T {
        if (self.heap.len > 0) return self.heap[0..self.count];
        return self.inline_buf[0..self.count];
    }

    // 是不是还在自己里面（没分配过）
    pub fn is_inline(self: *const Self) bool {
        return self.heap.len == 0;
    }

    pub fn push(self: *Self, a: mem.Allocator, x: T) mem.Error!void {
        if (self.heap.len == 0 and self.count < n) {
            self.inline_buf[self.count] = x;
            self.count += 1;
            return;
        }
        if (self.heap.len == 0) { // 搬到堆上
            const heap = mem.alloc(a, T, n * 2 + 1) catch |err| return err;
            for i in [0..self.count) { heap[i] = self.inline_buf[i]; }
            self.heap = heap;
        } else if (self.count == self.heap.len) {
            self.heap = mem.realloc(a, self.heap, self.heap.len * 2) catch |err| return err;
        }
        self.heap[self.count] = x;
        self.count += 1;
    }

    pub fn pop(self: *Self) ?T {
        if (self.count == 0) return null;
        self.count -= 1;
        if (self.heap.len > 0) return self.heap[self.count];
        return self.inline_buf[self.count];
    }

    // 清空（堆上的留着）
    pub fn clear(self: *Self) void {
        self.count = 0;
    }
};

//*
优先队列（docs/std.md 第 1、5 节）：二叉堆，less(a, b) 为真的 a 先出来（less 是 "<" 就是小的先出）。
放、拿 O(log n)，看最前面的 O(1)。比较函数在 init 时给，不给就是小的先出；要分配的方法收分配器。只给一个线程用。
比较可以看外面的东西（最短路按外头的距离表排：init(|x, y| => far[x.*] < far[y.*])），那时队列不能比它看的东西活得久（S031 查）。

    var q = PriorityQueue(Job).init(by_deadline);   // fn by_deadline(a: *const Job, b: *const Job) bool
    // 用完后调用 q.deinit(a)，提前返回也要释放。
    q.push(a, job);
    while (q.pop()) |j| …
*//

import std.core.mem;

/// less 说该在前面的先出来，比较函数给 init：PriorityQueue(Job).init(by_deadline)；不给是小的先出，PriorityQueue(u32).init()，大的先出是 init(|a, b| => a.* > b.*)
pub const PriorityQueue(T: type) = struct {
    items: []T = &.{},
    cap: usize = 0,
    less: Fn(*const T, *const T) bool,

    /// less(a, b) 为真的 a 先出来；不给就用 <（T 得能比大小）
    pub fn init(less: Fn(*const T, *const T) bool = |a, b| => a.* < b.*) Self {
        return .{ .less };
    }

    pub fn deinit(self: *Self, a: mem.Allocator) void {
        mem.free(a, self.items.ptr[0..self.cap]);
        self.items = &.{};
        self.cap = 0;
    }

    pub fn len(self: *const Self) usize {
        return self.items.len;
    }

    pub fn is_empty(self: *const Self) bool {
        return self.items.len == 0;
    }

    // 最前面的（不拿出来）
    @also_called("top", "front", "first", "head")
    pub fn peek(self: *const Self) ?T {
        if (self.items.len == 0) return null;
        return self.items[0];
    }

    @keeps
    pub fn push(self: *Self, a: mem.Allocator, x: T) void {
        const n = self.items.len;
        if (n == self.cap) {
            const cap: usize = if (self.cap < 8) 8 else self.cap * 2;
            const grown = mem.realloc(a, self.items.ptr[0..self.cap], cap);
            self.items = grown[0..n];
            self.cap = cap;
        }
        self.items = self.items.ptr[0 .. n + 1];
        self.items[n] = x;
        self.sift_up(n);
    }

    // 拿出最前面的；空的是 null
    @discardable
    @also_called("remove_or_null", "remove_min", "remove_max", "dequeue", "poll", "delete_min", "extract_min")
    pub fn pop(self: *Self) ?T {
        const n = self.items.len;
        if (n == 0) return null;
        const top = self.items[0];
        self.items[0] = self.items[n - 1];
        self.items = self.items[0 .. n - 1];
        if (n > 1) self.sift_down(0);
        return top;
    }

    /// 最前面的换成 x，给出原来的：比 pop 再 push 省一半的比较（几路归并：这一路往前走了一格）。元素是指针、指着的东西变了的，
    /// 拿它自己换它自己。空的队列不行
    @discardable
    @also_called("heapreplace", "replace", "update_top", "replace_first", "fix", "peek_mut", "pop_push")
    pub fn replace_top(self: *Self, x: T) T {
        const top = self.items[0];
        self.items[0] = x;
        self.sift_down(0);
        return top;
    }

    // 全拿掉；分配的留着接着用
    pub fn clear(self: *Self) void {
        self.items = self.items[0..0];
    }

    fn sift_up(self: *Self, start: usize) void {
        var i = start;
        while (i > 0) {
            const parent = (i - 1) / 2;
            if (!self.less(&self.items[i], &self.items[parent])) break;
            const t = self.items[i];
            self.items[i] = self.items[parent];
            self.items[parent] = t;
            i = parent;
        }
    }

    fn sift_down(self: *Self, start: usize) void {
        var i = start;
        const n = self.items.len;
        while (true) {
            const l = 2 * i + 1;
            if (l >= n) break;
            var best = l;
            if (l + 1 < n and self.less(&self.items[l + 1], &self.items[l])) best = l + 1;
            if (!self.less(&self.items[best], &self.items[i])) break;
            const t = self.items[i];
            self.items[i] = self.items[best];
            self.items[best] = t;
            i = best;
        }
    }
};

import std.core.testing;

test "三路归并：走了一格的换到该在的地方" {
    const a = testing.allocator();
    const Way = struct { xs: []const u32, at: usize = 0 };
    var ways = [_]Way{ .{ .xs = &.{ 1, 4, 9 } }, .{ .xs = &.{ 2, 3, 10, 11 } }, .{ .xs = &.{5} } };
    var q = PriorityQueue(*Way).init(|x, y| => x.*.xs[x.*.at] < y.*.xs[y.*.at]);
    defer q.deinit(a);
    for *w in ways { q.push(a, w); }
    var out: [8]u32 = undefined;
    for *o in out {
        const w = q.peek().!;
        o.* = w.xs[w.at];
        w.at += 1;
        if (w.at < w.xs.len) q.replace_top(w) else q.pop();
    }
    try #expect(out == .{ 1, 2, 3, 4, 5, 9, 10, 11 } and q.is_empty());
}

test "比较看外头的表：最短路；比较里的数跟着表变" {
    const a = testing.allocator();
    const Edge = struct { to: u32, cost: u32 };
    const roads = [_][]const Edge{
        &.{ .{ .to = 1, .cost = 7 }, .{ .to = 2, .cost = 1 } },
        &.{.{ .to = 3, .cost = 1 }},
        &.{ .{ .to = 1, .cost = 2 }, .{ .to = 3, .cost = 9 } },
        &.{}
    };
    var far = [4]u32{ 0, 1000, 1000, 1000 };
    var q = PriorityQueue(u32).init(|x, y| => far[x.*] < far[y.*]);
    defer q.deinit(a);
    q.push(a, 0);
    while (q.pop()) |u| {
        for e in roads[u] {
            if (far[u] + e.cost >= far[e.to]) continue;
            far[e.to] = far[u] + e.cost;
            q.push(a, e.to);
        }
    }
    try #expect(far == .{ 0, 3, 1, 4 });
}

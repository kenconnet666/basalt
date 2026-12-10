// 分配器和测试分配器（std.md 第 5 节、build.md 第 3 节）：按类型的 alloc / free / create / destroy / dupe / realloc；
// Arena、FixedBuffer、Pool(T)；放了就没事，没放的报泄漏（打出分配处的 .bsl 行，这个测试算失败）
// #test
// #exit: 1
// #output: ok   放了就没事
// #output: leak: 1 block (5 bytes) not freed
// #output: 5 bytes allocated at tests/cases/run/memory.bsl:41
// #output: FAIL 忘了放
// #output: ok   按字节的
// #output: ok   arena
// #output: ok   固定缓冲
// #output: ok   对象池
// #output: ok   自己写的分配器
// #output: 6 passed, 1 failed
// #batch: 3
import std.mem;
import std.testing;

const Point = struct { x: i32, y: i32 };

test "放了就没事" {
    const a = testing.allocator();
    const buf = try mem.alloc(a, u8, 16);
    defer mem.free(a, buf);
    mem.set(buf, 7);
    try #expect(buf[3] == 7);
    const copy = try mem.dupe(a, u8, "basalt");
    defer mem.free(a, copy);
    try #expect(mem.eql(copy, "basalt"));
    const p = try mem.create(a, Point);
    defer mem.destroy(a, p);
    p.* = .{ .x = 1, .y = 2 };
    var xs = try mem.alloc(a, u32, 2);
    xs = try mem.realloc(a, xs, 100);
    defer mem.free(a, xs);
    try #expect(xs.len == 100);
    try #expect((try mem.alloc(a, u64, 0)).len == 0);
}

test "忘了放" {
    const a = testing.allocator();
    const s = try mem.dupe(a, u8, "hello");
    try #expect(s.len == 5);
}

test "按字节的" {
    try #expect(mem.index_of("basalt", 'a').? == 1);
    try #expect(mem.align_forward(13, 8) == 16);
}

test "arena" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var total: usize = 0;
    for (0..1000) |i| {
        const xs = try mem.alloc(a, u64, i % 7 + 1);
        xs[0] = i;
        total += xs.len;
    }
    try #expect(total == 3997);
    const big = try mem.alloc(a, u8, 100_000); // 比块大：单独一块
    big[99_999] = 1;
    arena.reset();
    const again = try mem.alloc(a, u32, 4);
    again[3] = 9;
}

test "固定缓冲" {
    var buf: [64]u8 = undefined;
    var fb = mem.FixedBuffer.init(&buf);
    const a = fb.allocator();
    const xs = try mem.alloc(a, u8, 32);
    try #expect(fb.end == 32);
    mem.free(a, xs); // 最后一块：收回
    try #expect(fb.end == 0);
    _ = try mem.alloc(a, u8, 60);
    try #expect_error(error.out_of_memory, mem.alloc(a, u8, 8));
    fb.reset();
    const ys = try mem.alloc(a, u16, 4);
    try #expect(ys.len == 4);
}

test "对象池" {
    var pool = mem.Pool(Point).init(testing.allocator());
    defer pool.deinit();
    var last: *Point = try pool.create();
    for (0..200) |i| {
        last = try pool.create();
        last.* = .{ .x = i as i32, .y = 0 };
    }
    pool.destroy(last);
    const again = try pool.create();
    try #expect(again == last); // 放回去的先用
}

/// 数一数分配了几次，其余交给后备分配器
const Counting = struct {
    inner: mem.Allocator,
    count: u32 = 0,

    pub fn alloc(self: *Counting, size: usize, align: usize) ?[*]u8 {
        self.count += 1;
        return self.inner.alloc(size, align);
    }

    pub fn resize(self: *Counting, p: [*]u8, old: usize, new: usize, align: usize) bool {
        return self.inner.resize(p, old, new, align);
    }

    pub fn free(self: *Counting, p: [*]u8, size: usize, align: usize) void {
        self.inner.free(p, size, align);
    }
};

test "自己写的分配器" {
    var counting = Counting{ .inner = testing.allocator() };
    const a = &counting as mem.Allocator;
    const s = try mem.dupe(a, u8, "abc");
    mem.free(a, s);
    try #expect(counting.count == 1);
}

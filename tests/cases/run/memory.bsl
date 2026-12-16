// 分配器和测试分配器（std.md 第 5 节、build.md 第 3 节）：按类型的 alloc / free / create / destroy / dupe / realloc；
// Arena、FixedBuffer、Pool(T)；放了就没事，没放的报泄漏（打出分配处的 .bsl 行，这个测试算失败）
// #test
// #exit: 1
// #output: ok   放了就没事
// #output: leak: 1 block (5 bytes) not freed
// #output: tests/cases/run/memory.bsl:45 (memory.test.2)
// #output: FAIL 忘了放
// #output: ok   按字节的
// #output: ok   arena
// #output: ok   固定缓冲
// #output: ok   对象池
// #output: ok   自己写的分配器
// #output: 6 passed, 1 failed
import std.core.mem;
import std.core.testing;

const Point = struct { x: i32, y: i32 };

test "放了就没事" {
    const a = testing.allocator();
    const buf = mem.alloc(a, u8, 16) catch |err| return err;
    mem.set(buf, 7);
    #expect(buf[3] == 7) catch |err| { mem.free(a, buf); return err; };
    const copy = mem.dupe(a, u8, "basalt") catch |err| { mem.free(a, buf); return err; };
    #expect(copy == "basalt") catch |err| { mem.free(a, copy); mem.free(a, buf); return err; };
    const p = mem.create(a, Point) catch |err| { mem.free(a, copy); mem.free(a, buf); return err; };
    p.* = .{ .x = 1, .y = 2 };
    var xs = mem.alloc(a, u32, 2) catch |err| { mem.destroy(a, p); mem.free(a, copy); mem.free(a, buf); return err; };
    xs = mem.realloc(a, xs, 100) catch |err| { mem.destroy(a, p); mem.free(a, copy); mem.free(a, buf); return err; };
    const failed_with: ?anyerror = finish: {
    #expect(xs.len == 100) catch |err| break :finish err;
    #expect((mem.alloc(a, u64, 0) catch |err| break :finish err).len == 0) catch |err| break :finish err;
        break :finish null;
    };
    mem.free(a, xs);
    mem.destroy(a, p);
    mem.free(a, copy);
    mem.free(a, buf);
    if (failed_with) |failure| return failure;
}

test "忘了放" {
    const a = testing.allocator();
    const s = mem.dupe(a, u8, "hello") catch |err| return err;
    #expect(s.len == 5) catch |err| return err;
}

test "按字节的" {
    #expect("basalt".index_of_byte('a').? == 1) catch |err| return err;
    #expect(mem.align_forward(13, 8) == 16) catch |err| return err;
}

test "arena" {
    var arena = mem.Arena.init(testing.allocator());
    const failed_with: ?anyerror = finish: {
    const a = arena.allocator();
    var total: usize = 0;
    for (0..1000) |i| {
        const xs = mem.alloc(a, u64, i % 7 + 1) catch |err| break :finish err;
        xs[0] = i;
        total += xs.len;
    }
    #expect(total == 3997) catch |err| break :finish err;
    const big = mem.alloc(a, u8, 100_000) catch |err| break :finish err; // 比块大：单独一块
    big[99_999] = 1;
    arena.reset();
    const again = mem.alloc(a, u32, 4) catch |err| break :finish err;
    again[3] = 9;
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}

test "固定缓冲" {
    var buf: [64]u8 = undefined;
    var fb = mem.FixedBuffer.init(&buf);
    const a = fb.allocator();
    const xs = mem.alloc(a, u8, 32) catch |err| return err;
    #expect(fb.end == 32) catch |err| return err;
    mem.free(a, xs); // 最后一块：收回
    #expect(fb.end == 0) catch |err| return err;
    _ = mem.alloc(a, u8, 60) catch |err| return err;
    #expect_error(error.out_of_memory, mem.alloc(a, u8, 8)) catch |err| return err;
    fb.reset();
    const ys = mem.alloc(a, u16, 4) catch |err| return err;
    #expect(ys.len == 4) catch |err| return err;
}

test "对象池" {
    var pool = mem.Pool(Point).init(testing.allocator());
    const failed_with: ?anyerror = finish: {
    var last: *Point = pool.create() catch |err| break :finish err;
    for (0..200) |i| {
        last = pool.create() catch |err| break :finish err;
        last.* = .{ .x = i as i32, .y = 0 };
    }
    pool.destroy(last);
    const again = pool.create() catch |err| break :finish err;
    #expect(again == last) catch |err| break :finish err; // 放回去的先用
        break :finish null;
    };
    pool.deinit();
    if (failed_with) |failure| return failure;
}

// 数一数分配了几次，其余交给后备分配器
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
    const s = mem.dupe(a, u8, "abc") catch |err| return err;
    mem.free(a, s);
    #expect(counting.count == 1) catch |err| return err;
}

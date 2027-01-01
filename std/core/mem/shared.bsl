//*
几处一起拿着的一个值，最后一个放手的把它放掉（2026-12-28 自己定的；C++ 的 shared_ptr、Rust 的 Arc）。
一条消息发给几百个连接、一份配置几个线程看：谁最后用完说不准的时候用它；说得准的（多数时候）还是谁造谁放，var + defer。

    const p = mem.Shared([]u8).init(a, fmt.alloc_print(a, $"…"));
    defer p.deinit();                      // 我这一份
    for c in clients { c.outbox.try_put(fs, p.share()); }    // 每人一份，用完各自 deinit
    ws.send_text(p.value().*);

- 计数是原子的，能交给别的线程；值本身不带锁：几处一起改的自己加锁。
- 最后一份放手时：T 有 deinit() 的调它（收分配器的 HashMap、RawList 这些，把 a 给它）；T 是切片的，连它指着的那段一起还给 a（要是从 a 分配的）。
- 拷一个 Shared 不算多一份（就是个指针）：多一份写 share()。
*//

import .index as mem;

pub const Shared(T: type) = struct {
    box: *Box,

    const Box = struct { count: u32, a: mem.Allocator, value: T };

    /// 装进去，这是头一份
    @also_called("new", "make", "create", "make_shared")
    pub fn init(a: mem.Allocator, value: T) Self {
        const box = mem.create(a, Box);
        box.* = .{ .count = 1, .a, .value };
        return .{ .box };
    }

    /// 再来一份：和原来那份各自 deinit
    @also_called("clone", "retain", "add_ref", "ref", "acquire", "copy")
    pub fn share(self: Self) Self {
        _ = #atomic_rmw(&self.box.count, .add, 1, .relaxed);
        return self;
    }

    @also_called("get", "ptr", "deref", "borrow", "as_ref")
    pub fn value(self: Self) *T {
        return &self.box.value;
    }

    /// 现在有几份（别处可能正在加减：只当看看）
    @also_called("strong_count", "use_count", "ref_count")
    pub fn count(self: Self) u32 {
        return #atomic_load(&self.box.count, .relaxed);
    }

    /// 放手；最后一份的把值也放掉
    @also_called("release", "drop", "unref")
    pub fn deinit(self: Self) void {
        if (#atomic_rmw(&self.box.count, .sub, 1, .acq_rel) != 1) return;
        const box = self.box;
        const a = box.a;
        if (comptime #has_method(T, "deinit") and #params(T.deinit).len == 2) box.value.deinit(a)
        else if (comptime #has_method(T, "deinit")) box.value.deinit()
        else if (comptime #type_kind(T) == .slice) mem.free(a, box.value);
        mem.destroy(a, box);
    }
};

import std.core.testing;
import std.core.collections.{HashMap};

test const Thing = struct {
    gone: *u32,
    fn deinit(self: *Thing) void { self.gone.* += 1; }
};

// 交过来的一份：用完自己放
test fn passed_on(q: Shared([]u8)) void {
    defer q.deinit();
    if (q.count() == 2 and q.value().* == "hello") q.value().*[0] = 'H';
}

// 放掉头一份、第二份以后，里面的东西各放过几次
test fn shared_twice(a: mem.Allocator, gone: *u32) .{ u32, u32 } {
    const t = Shared(Thing).init(a, .{ .gone });
    const u = t.share();
    t.deinit();
    const between = gone.*;
    u.deinit();
    return .{ between, gone.* };
}

test "装着放掉时要分配器的（HashMap）：最后一份放手时连它一起放" {
    const a = testing.allocator();
    var m: HashMap(u32, u32) = .{};
    m.put(a, 1, 10);
    const p = Shared(HashMap(u32, u32)).init(a, m);
    const q = p.share();
    defer q.deinit();
    p.deinit();
    try #expect(q.value().get(1) == 10);
}

test "几份、最后一份放掉" {
    const a = testing.allocator();
    const p = Shared([]u8).init(a, mem.dupe(a, u8, "hello"));
    defer p.deinit();
    passed_on(p.share());
    try #expect(p.count() == 1 and p.value().* == "Hello");
    var gone: u32 = 0;
    const counts = shared_twice(a, &gone);
    try #expect(counts.0 == 0 and counts.1 == 1);
}

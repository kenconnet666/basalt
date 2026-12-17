// 第四批的容器（std.md 第 1、5 节）：Deque、PriorityQueue、BitSet、SmallList、SlotMap；测试分配器查没放的
// #test
// #no-snapshot
// #output: ok   deque
// #output: ok   priority queue
// #output: ok   bit set
// #output: ok   small list
// #output: ok   slot map
// #output: 5 passed
import std.core.{Deque, PriorityQueue, BitSet, SmallList, SlotMap};
import std.core.collections.{Handle};
import std.core.testing;

test "deque" {
    const a = testing.allocator();
    var q: Deque(u32) = .{};
    const run_checks: Fn() anyerror!void = || => {
        for i in [0..20) { (try q.push_back(a, i as u32)); }
        try q.push_front(a, 100);
        try #expect(q.len() == 21 and q.front().! == 100 and q.back().! == 19);
        try #expect(q.pop_front().! == 100 and q.pop_back().! == 19);
        try #expect(q.get(0) == 0 and q.get(18) == 18);
        var sum: u32 = 0;
        var it = q.iter();
        while (it.next()) |x| sum += x;
        try #expect(sum == 171);
        while (q.pop_front()) |_| {}
        try #expect(q.is_empty() and q.pop_back() == null);
    };
    const result = run_checks();
    q.deinit(a);
    return result;
}

fn smaller(x: *const i32, y: *const i32) bool {
    return x.* < y.*;
}

test "priority queue" {
    const a = testing.allocator();
    var q = PriorityQueue(i32).init(smaller);
    const run_checks: Fn() anyerror!void = || => {
        const xs = [_]i32{ 5, -1, 9, 3, 3, 0, 12, -7 };
        for x in xs { (try q.push(a, x)); }
        try #expect(q.peek().! == -7);
        var prev: i32 = -100;
        var n: u32 = 0;
        while (q.pop()) |x| {
            try #expect(x >= prev);
            prev = x;
            n += 1;
        }
        try #expect(n == 8 and q.is_empty());
    };
    const result = run_checks();
    q.deinit(a);
    return result;
}

test "bit set" {
    const a = testing.allocator();
    var s = try BitSet.init(a, 130);
    const run_checks: Fn() anyerror!void = || => {
        s.set(0);
        s.set(64);
        s.set(129);
        s.toggle(5);
        s.toggle(5);
        try #expect(s.is_set(64) and !s.is_set(5) and s.count() == 3);
        var seen: [3]usize = undefined;
        var k: usize = 0;
        var it = s.iter();
        while (it.next()) |i| {
            seen[k] = i;
            k += 1;
        }
        try #expect(k == 3 and seen[0] == 0 and seen[1] == 64 and seen[2] == 129);
        s.unset(64);
        try s.resize(a, 65);
        try #expect(s.count() == 1 and s.len() == 65);
        s.clear_all();
        try #expect(s.count() == 0);
    };
    const result = run_checks();
    s.deinit(a);
    return result;
}

test "small list" {
    const a = testing.allocator();
    var xs: SmallList(u32, 4) = .{};
    const run_checks: Fn() anyerror!void = || => {
        for i in [0..4) { (try xs.push(a, i as u32)); }
        try #expect(xs.is_inline() and xs.len() == 4);
        try xs.push(a, 4);
        try #expect(!xs.is_inline() and xs.items()[4] == 4 and xs.items()[0] == 0);
        for i in [5..40) { (try xs.push(a, i as u32)); }
        try #expect(xs.len() == 40 and xs.pop().! == 39);
    };
    const result = run_checks();
    xs.deinit(a);
    return result;
}

test "slot map" {
    const a = testing.allocator();
    var m: SlotMap([]const u8) = .{};
    const run_checks: Fn() anyerror!void = || => {
        const h1 = try m.insert(a, "one");
        const h2 = try m.insert(a, "two");
        try #expect(m.len() == 2 and m.get(h1).! == "one");
        try #expect(m.remove(h1).! == "one");
        try #expect(m.get(h1) == null and !m.contains(h1));
        const h3 = try m.insert(a, "three"); // 用回 h1 的槽，代数不一样
        try #expect(h3.index == h1.index and h3.generation != h1.generation);
        try #expect(m.get(h1) == null and m.get(h3).! == "three");
        const none: Handle = .{};
        try #expect(m.get(none) == null);
        var n: u32 = 0;
        var it = m.iter();
        while (it.next()) |e| {
            try #expect(m.get(e.handle).! == e.value.*);
            n += 1;
        }
        try #expect(n == 2 and m.get(h2).! == "two");
    };
    const result = run_checks();
    m.deinit(a);
    return result;
}

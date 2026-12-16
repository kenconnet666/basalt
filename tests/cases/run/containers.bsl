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
        for i in [0..20) { (q.push_back(a, i as u32) catch |err| return err); }
        q.push_front(a, 100) catch |err| return err;
        #expect(q.len() == 21 and q.front().? == 100 and q.back().? == 19) catch |err| return err;
        #expect(q.pop_front().? == 100 and q.pop_back().? == 19) catch |err| return err;
        #expect(q.get(0) == 0 and q.get(18) == 18) catch |err| return err;
        var sum: u32 = 0;
        var it = q.iter();
        while (it.next()) |x| sum += x;
        #expect(sum == 171) catch |err| return err;
        while (q.pop_front()) |_| {}
        #expect(q.is_empty() and q.pop_back() == null) catch |err| return err;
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
        for x in xs { (q.push(a, x) catch |err| return err); }
        #expect(q.peek().? == -7) catch |err| return err;
        var prev: i32 = -100;
        var n: u32 = 0;
        while (q.pop()) |x| {
            #expect(x >= prev) catch |err| return err;
            prev = x;
            n += 1;
        }
        #expect(n == 8 and q.is_empty()) catch |err| return err;
    };
    const result = run_checks();
    q.deinit(a);
    return result;
}

test "bit set" {
    const a = testing.allocator();
    var s = BitSet.init(a, 130) catch |err| return err;
    const run_checks: Fn() anyerror!void = || => {
        s.set(0);
        s.set(64);
        s.set(129);
        s.toggle(5);
        s.toggle(5);
        #expect(s.is_set(64) and !s.is_set(5) and s.count() == 3) catch |err| return err;
        var seen: [3]usize = undefined;
        var k: usize = 0;
        var it = s.iter();
        while (it.next()) |i| {
            seen[k] = i;
            k += 1;
        }
        #expect(k == 3 and seen[0] == 0 and seen[1] == 64 and seen[2] == 129) catch |err| return err;
        s.unset(64);
        s.resize(a, 65) catch |err| return err;
        #expect(s.count() == 1 and s.len() == 65) catch |err| return err;
        s.clear_all();
        #expect(s.count() == 0) catch |err| return err;
    };
    const result = run_checks();
    s.deinit(a);
    return result;
}

test "small list" {
    const a = testing.allocator();
    var xs: SmallList(u32, 4) = .{};
    const run_checks: Fn() anyerror!void = || => {
        for i in [0..4) { (xs.push(a, i as u32) catch |err| return err); }
        #expect(xs.is_inline() and xs.len() == 4) catch |err| return err;
        xs.push(a, 4) catch |err| return err;
        #expect(!xs.is_inline() and xs.items()[4] == 4 and xs.items()[0] == 0) catch |err| return err;
        for i in [5..40) { (xs.push(a, i as u32) catch |err| return err); }
        #expect(xs.len() == 40 and xs.pop().? == 39) catch |err| return err;
    };
    const result = run_checks();
    xs.deinit(a);
    return result;
}

test "slot map" {
    const a = testing.allocator();
    var m: SlotMap([]const u8) = .{};
    const run_checks: Fn() anyerror!void = || => {
        const h1 = m.insert(a, "one") catch |err| return err;
        const h2 = m.insert(a, "two") catch |err| return err;
        #expect(m.len() == 2 and m.get(h1).? == "one") catch |err| return err;
        #expect(m.remove(h1).? == "one") catch |err| return err;
        #expect(m.get(h1) == null and !m.contains(h1)) catch |err| return err;
        const h3 = m.insert(a, "three") catch |err| return err; // 用回 h1 的槽，代数不一样
        #expect(h3.index == h1.index and h3.generation != h1.generation) catch |err| return err;
        #expect(m.get(h1) == null and m.get(h3).? == "three") catch |err| return err;
        const none: Handle = .{};
        #expect(m.get(none) == null) catch |err| return err;
        var n: u32 = 0;
        var it = m.iter();
        while (it.next()) |e| {
            #expect(m.get(e.handle).? == e.value.*) catch |err| return err;
            n += 1;
        }
        #expect(n == 2 and m.get(h2).? == "two") catch |err| return err;
    };
    const result = run_checks();
    m.deinit(a);
    return result;
}

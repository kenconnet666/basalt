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
    const failed_with: ?anyerror = finish: {
        for (0..20) |i| (q.push_back(a, i as u32) catch |err| break :finish err);
        q.push_front(a, 100) catch |err| break :finish err;
        #expect(q.len() == 21 and q.front().? == 100 and q.back().? == 19) catch |err| break :finish err;
        #expect(q.pop_front().? == 100 and q.pop_back().? == 19) catch |err| break :finish err;
        #expect(q.get(0) == 0 and q.get(18) == 18) catch |err| break :finish err;
        var sum: u32 = 0;
        var it = q.iter();
        while (it.next()) |x| sum += x;
        #expect(sum == 171) catch |err| break :finish err;
        while (q.pop_front()) |_| {}
        #expect(q.is_empty() and q.pop_back() == null) catch |err| break :finish err;
        break :finish null;
    };
    q.deinit(a);
    if (failed_with) |failure| return failure;
}

fn smaller(x: *const i32, y: *const i32) bool {
    return x.* < y.*;
}

test "priority queue" {
    const a = testing.allocator();
    var q = PriorityQueue(i32).init(smaller);
    const failed_with: ?anyerror = finish: {
        const xs = [_]i32{ 5, -1, 9, 3, 3, 0, 12, -7 };
        for (xs) |x| (q.push(a, x) catch |err| break :finish err);
        #expect(q.peek().? == -7) catch |err| break :finish err;
        var prev: i32 = -100;
        var n: u32 = 0;
        while (q.pop()) |x| {
            #expect(x >= prev) catch |err| break :finish err;
            prev = x;
            n += 1;
        }
        #expect(n == 8 and q.is_empty()) catch |err| break :finish err;
        break :finish null;
    };
    q.deinit(a);
    if (failed_with) |failure| return failure;
}

test "bit set" {
    const a = testing.allocator();
    var s = BitSet.init(a, 130) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        s.set(0);
        s.set(64);
        s.set(129);
        s.toggle(5);
        s.toggle(5);
        #expect(s.is_set(64) and !s.is_set(5) and s.count() == 3) catch |err| break :finish err;
        var seen: [3]usize = undefined;
        var k: usize = 0;
        var it = s.iter();
        while (it.next()) |i| {
            seen[k] = i;
            k += 1;
        }
        #expect(k == 3 and seen[0] == 0 and seen[1] == 64 and seen[2] == 129) catch |err| break :finish err;
        s.unset(64);
        s.resize(a, 65) catch |err| break :finish err;
        #expect(s.count() == 1 and s.len() == 65) catch |err| break :finish err;
        s.clear_all();
        #expect(s.count() == 0) catch |err| break :finish err;
        break :finish null;
    };
    s.deinit(a);
    if (failed_with) |failure| return failure;
}

test "small list" {
    const a = testing.allocator();
    var xs: SmallList(u32, 4) = .{};
    const failed_with: ?anyerror = finish: {
        for (0..4) |i| (xs.push(a, i as u32) catch |err| break :finish err);
        #expect(xs.is_inline() and xs.len() == 4) catch |err| break :finish err;
        xs.push(a, 4) catch |err| break :finish err;
        #expect(!xs.is_inline() and xs.items()[4] == 4 and xs.items()[0] == 0) catch |err| break :finish err;
        for (5..40) |i| (xs.push(a, i as u32) catch |err| break :finish err);
        #expect(xs.len() == 40 and xs.pop().? == 39) catch |err| break :finish err;
        break :finish null;
    };
    xs.deinit(a);
    if (failed_with) |failure| return failure;
}

test "slot map" {
    const a = testing.allocator();
    var m: SlotMap([]const u8) = .{};
    const failed_with: ?anyerror = finish: {
        const h1 = m.insert(a, "one") catch |err| break :finish err;
        const h2 = m.insert(a, "two") catch |err| break :finish err;
        #expect(m.len() == 2 and m.get(h1).? == "one") catch |err| break :finish err;
        #expect(m.remove(h1).? == "one") catch |err| break :finish err;
        #expect(m.get(h1) == null and !m.contains(h1)) catch |err| break :finish err;
        const h3 = m.insert(a, "three") catch |err| break :finish err; // 用回 h1 的槽，代数不一样
        #expect(h3.index == h1.index and h3.generation != h1.generation) catch |err| break :finish err;
        #expect(m.get(h1) == null and m.get(h3).? == "three") catch |err| break :finish err;
        const none: Handle = .{};
        #expect(m.get(none) == null) catch |err| break :finish err;
        var n: u32 = 0;
        var it = m.iter();
        while (it.next()) |e| {
            #expect(m.get(e.handle).? == e.value.*) catch |err| break :finish err;
            n += 1;
        }
        #expect(n == 2 and m.get(h2).? == "two") catch |err| break :finish err;
        break :finish null;
    };
    m.deinit(a);
    if (failed_with) |failure| return failure;
}

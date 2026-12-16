// 容器（std.md 第 1、5 节）：List、HashMap、Set、ArrayHashMap；键可以是整数、字符串、@derive(.eq, .hash) 的结构体；遍历时改了会 panic；
// 测试分配器查没放的
// #test
// #exit: 1
// #no-snapshot
// #output: ok   list
// #output: ok   hash map
// #output: ok   很多键
// #output: ok   结构体当键
// #output: ok   set
// #output: ok   保序的
// #output: panic: the map changed while iterating it
// #output: FAIL 遍历时改了会 panic
// #output: 6 passed, 1 failed
import std.core.{List, HashMap, Set, ArrayHashMap};
import std.core.testing;
import std.core.mem;

test "list" {
    const a = testing.allocator();
    var xs: List(u32) = .{};
    for i in [0..100) { (xs.push(a, i as u32) catch |err| { xs.deinit(a); return err; }); }
    #expect(xs.len() == 100) catch |err| { xs.deinit(a); return err; };
    #expect(xs.items[42] == 42) catch |err| { xs.deinit(a); return err; };
    #expect(xs.pop().? == 99) catch |err| { xs.deinit(a); return err; };
    xs.insert(a, 0, 1000) catch |err| { xs.deinit(a); return err; };
    #expect(xs.items[0] == 1000 and xs.items[1] == 0) catch |err| { xs.deinit(a); return err; };
    #expect(xs.remove(0) == 1000) catch |err| { xs.deinit(a); return err; };
    #expect(xs.swap_remove(0) == 0 and xs.items[0] == 98) catch |err| { xs.deinit(a); return err; };
    xs.append_slice(a, &.{}) catch |err| { xs.deinit(a); return err; };
    const extra = [_]u32{ 7, 8 };
    xs.append_slice(a, extra[0..]) catch |err| { xs.deinit(a); return err; };
    #expect(xs.last().? == 8) catch |err| { xs.deinit(a); return err; };
    var copy = xs.clone(a) catch |err| { xs.deinit(a); return err; };
    #expect(copy.len() == xs.len()) catch |err| { copy.deinit(a); xs.deinit(a); return err; };
    var taken = mem.replace(&copy, .{}); // 拿走：原处是空的，拿走的归这里放（测试分配器查漏放、放两次）
    const run_checks: Fn() anyerror!void = || => {
        #expect(copy.is_empty() and taken.len() == xs.len()) catch |err| return err;
        xs.clear();
        #expect(xs.is_empty() and xs.pop() == null) catch |err| return err;
    };
    const result = run_checks();
    taken.deinit(a);
    copy.deinit(a);
    xs.deinit(a);
    return result;
}

test "hash map" {
    const a = testing.allocator();
    var ages: HashMap([]const u8, u32) = .{};
    const run_checks: Fn() anyerror!void = || => {
        ages.put(a, "ada", 36) catch |err| return err;
        ages.put(a, "linus", 54) catch |err| return err;
        ages.put(a, "ada", 37) catch |err| return err; // 换掉值
        #expect(ages.len() == 2) catch |err| return err;
        #expect(ages.get("ada").? == 37) catch |err| return err;
        #expect(ages.get("grace") == null) catch |err| return err;
        ages.get_ptr("linus").?.* += 1;
        #expect(ages.get("linus").? == 55) catch |err| return err;
        #expect(ages.remove("ada").? == 37) catch |err| return err;
        ages.put(a, "ada", 38) catch |err| return err;
        const gone = ages.remove_entry("ada").?;
        #expect(gone.key == "ada" and gone.value == 38 and ages.remove_entry("ada") == null) catch |err| return err;
        #expect(!ages.contains("ada") and ages.len() == 1) catch |err| return err;
        var sum: u32 = 0;
        var it = ages.iter();
        while (it.next()) |e| sum += e.value;
        #expect(sum == 55) catch |err| return err;
    };
    const result = run_checks();
    ages.deinit(a);
    return result;
}

test "很多键" {
    const a = testing.allocator();
    var m: HashMap(u64, u64) = .{};
    const run_checks: Fn() anyerror!void = || => {
        for i in [0..10_000) { (m.put(a, i * 7, i) catch |err| return err); }
        #expect(m.len() == 10_000) catch |err| return err;
        for i in [0..10_000) { (#expect(m.get(i * 7).? == i) catch |err| return err); }
        for i in [0..10_000) {
            if (i % 3 == 0) _ = m.remove(i * 7);
        }
        #expect(m.len() == 6666) catch |err| return err;
        #expect(m.get(3 * 7) == null and m.get(4 * 7).? == 4) catch |err| return err;
        for i in [0..5000) { (m.put(a, i * 7, i + 1) catch |err| return err); } // 删过的格子再用
        #expect(m.len() == 8333) catch |err| return err;
        m.clear();
        #expect(m.is_empty() and m.get(7) == null) catch |err| return err;
    };
    const result = run_checks();
    m.deinit(a);
    return result;
}

@derive(.eq, .hash)
const Cell = struct { x: i32, y: i32 };

test "结构体当键" {
    const a = testing.allocator();
    var grid: HashMap(Cell, []const u8) = .{};
    const run_checks: Fn() anyerror!void = || => {
        grid.put(a, .{ .x = 1, .y = 2 }, "tree") catch |err| return err;
        #expect(grid.get(.{ .x = 1, .y = 2 }).? == "tree") catch |err| return err;
        #expect(grid.get(.{ .x = 2, .y = 1 }) == null) catch |err| return err;
    };
    const result = run_checks();
    grid.deinit(a);
    return result;
}

test "set" {
    const a = testing.allocator();
    var seen: Set([]const u8) = .{};
    const run_checks: Fn() anyerror!void = || => {
        #expect(!(seen.put(a, "a") catch |err| return err)) catch |err| return err;
        #expect(seen.put(a, "a") catch |err| return err) catch |err| return err;
        _ = seen.put(a, "b") catch |err| return err;
        #expect(seen.len() == 2 and seen.contains("b")) catch |err| return err;
        #expect(seen.remove("a") and !seen.contains("a")) catch |err| return err;
        const owned = mem.dupe(a, u8, "own") catch |err| return err; // 自己的一份当键：take 还回来、放掉
        _ = seen.put(a, owned) catch |err| return err;
        const back = seen.take("own").?;
        #expect(back.ptr == owned.ptr and seen.take("own") == null) catch |err| return err;
        mem.free(a, back);
        var n: usize = 0;
        var it = seen.iter();
        while (it.next()) |k| n += k.len;
        #expect(n == 1) catch |err| return err;
    };
    const result = run_checks();
    seen.deinit(a);
    return result;
}

test "保序的" {
    const a = testing.allocator();
    var m: ArrayHashMap([]const u8, u32) = .{};
    const run_checks: Fn() anyerror!void = || => {
        m.put(a, "c", 3) catch |err| return err;
        m.put(a, "a", 1) catch |err| return err;
        m.put(a, "b", 2) catch |err| return err;
        m.put(a, "a", 10) catch |err| return err;
        #expect(m.items()[1].value == 10) catch |err| return err;
        #expect(m.remove("c").? == 3) catch |err| return err;
        #expect(m.items()[0].key == "a" and m.get("b").? == 2) catch |err| return err;
        m.put(a, "d", 4) catch |err| return err;
        #expect(m.swap_remove("a").? == 10) catch |err| return err;
        #expect(m.items()[0].key == "d" and m.get("d").? == 4 and m.len() == 2) catch |err| return err;
    };
    const result = run_checks();
    m.deinit(a);
    return result;
}

test "遍历时改了会 panic" {
    const a = testing.allocator();
    var m: HashMap(u32, u32) = .{};
    const run_checks: Fn() anyerror!void = || => {
        m.put(a, 1, 1) catch |err| return err;
        var it = m.iter();
        while (it.next()) |e| e.value += 1;
        #expect(m.get(1).? == 2) catch |err| return err;
        it = m.iter();
        _ = it.next();
        m.put(a, 2, 2) catch |err| return err;
        _ = it.next();
    };
    const result = run_checks();
    m.deinit(a);
    return result;
}

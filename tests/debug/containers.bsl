// 调试信息测试用（tests/debug/debug.py）：std 的容器的 lldb 格式化器（runtime/basalt_lldb.py）——List 是装着的那些（RawList(u8) 是字符串）、
// Deque 从头到尾按顺序、HashMap 只列有东西的格子（[键] = 值）、Set 列键、SortedMap / SortedSet 照键的次序、Atomic 是里面的值；断在最后一行看
import std.io;
import std.core.mem;
import std.core.collections.{List, Deque, HashMap, RawList, Set, SortedMap, SortedSet};
import std.core.atomic.{Atomic};

pub fn main() !void {
    const a = mem.c_allocator();
    var xs = List(i32).init(a);
    xs.push(4);
    xs.push(5);
    var text = List(u8).init(a);
    text.append_slice("hey");
    var m: HashMap(u32, i32) = .{};
    m.put(a, 7, 70);
    m.put(a, 9, 90);
    var q: Deque(u16) = .{};
    q.push_back(a, 1);
    q.push_front(a, 2);
    var s: Set(u32) = .{};
    _ = s.put(a, 3);
    var o: SortedMap(u32, i32) = .{}; // 好几层的树
    for i in [0 as i32 .. 200) { o.put(a, (i * 73 % 200) as u32, -i); }
    var w: SortedSet([]const u8) = .{};
    for x in ([_][]const u8{ "pear", "fig", "apple" }) { _ = w.put(a, x); }
    var n = Atomic(u32).init(5);
    _ = n.load(.relaxed);
    io.print($"{xs.items.len} {text.items.len} {m.count} {q.count} {s.len()}\n");
    w.deinit(a);
    o.deinit(a);
    s.deinit(a);
    q.deinit(a);
    m.deinit(a);
    text.deinit();
    xs.deinit();
}

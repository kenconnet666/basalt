// 调试信息测试用（tests/debug/debug.py）：std 的容器的 lldb 格式化器（runtime/basalt_lldb.py）——List 是装着的那些（RawList(u8) 是字符串）、
// Deque 从头到尾按顺序、HashMap 只列有东西的格子（[键] = 值）、Set 列键、Atomic 是里面的值；断在最后一行看
import std.io;
import std.core.mem;
import std.core.collections.{List, Deque, HashMap, RawList, Set};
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
    var n = Atomic(u32).init(5);
    _ = n.load(.relaxed);
    io.print($"{xs.items.len} {text.items.len} {m.count} {q.count} {s.len()}\n");
    s.deinit(a);
    q.deinit(a);
    m.deinit(a);
    text.deinit();
    xs.deinit();
}

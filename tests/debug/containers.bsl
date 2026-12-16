// 调试信息测试用（tests/debug/debug.py）：std 的容器的 lldb 格式化器（runtime/basalt_lldb.py）——List 是装着的那些（List(u8) 是字符串）、
// Deque 从头到尾按顺序、HashMap 只列有东西的格子（[键] = 值）、Set 列键、Atomic 是里面的值；断在最后一行看
import std.io;
import std.core.mem;
import std.core.collections.{List, HashMap, Deque, Set};
import std.core.atomic.{Atomic};

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var xs: List(i32) = .{};
    xs.push(a, 4) catch |err| { xs.deinit(a); return err; };
    xs.push(a, 5) catch |err| { xs.deinit(a); return err; };
    var text: List(u8) = .{};
    text.append_slice(a, "hey") catch |err| { text.deinit(a); xs.deinit(a); return err; };
    var m: HashMap(u32, i32) = .{};
    m.put(a, 7, 70) catch |err| { m.deinit(a); text.deinit(a); xs.deinit(a); return err; };
    m.put(a, 9, 90) catch |err| { m.deinit(a); text.deinit(a); xs.deinit(a); return err; };
    var q: Deque(u16) = .{};
    q.push_back(a, 1) catch |err| { q.deinit(a); m.deinit(a); text.deinit(a); xs.deinit(a); return err; };
    q.push_front(a, 2) catch |err| { q.deinit(a); m.deinit(a); text.deinit(a); xs.deinit(a); return err; };
    var s: Set(u32) = .{};
    _ = s.put(a, 3) catch |err| { s.deinit(a); q.deinit(a); m.deinit(a); text.deinit(a); xs.deinit(a); return err; };
    var n = Atomic(u32).init(5);
    _ = n.load(.relaxed);
    io.print($"{xs.items.len} {text.items.len} {m.count} {q.count} {s.len()}\n");
    s.deinit(a);
    q.deinit(a);
    m.deinit(a);
    text.deinit(a);
    xs.deinit(a);
}

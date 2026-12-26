// 套着的可选：?T 交给 ??T 包一层（空的 ?T 包起来不是空）；容器里放可选的值、指针
// #release
// #output: pop true true | null
// #output: map true true false
// #output: deque true true
// #output: wrap true false 7
// #output: pointers true true true true
import std.io;
import std.core.mem;
import std.core.collections.{Deque, HashMap, List, RawList};

fn wrap(x: ?u32) ??u32 { return x; }

fn maybe(on: bool) ??u32 {
    if (on) return 7;
    return null;
}

pub fn main() void {
    const a = mem.c_allocator();
    var xs: RawList(?u32) = .{};
    defer xs.deinit(a);
    xs.push(a, 1);
    xs.push(a, null);
    const last = xs.pop();
    io.println($"pop {last != null} {last.! == null} | {last.!:?}");
    var m: HashMap(u32, ?u32) = .{};
    defer m.deinit(a);
    m.put(a, 1, null);
    io.println($"map {m.get(1) != null} {m.get(1).! == null} {m.get(2) != null}");
    var d: Deque(?u32) = .{};
    defer d.deinit(a);
    d.push_back(a, null);
    io.println($"deque {d.pop_front() != null} {d.pop_front() == null}");
    io.println($"wrap {wrap(null) != null} {maybe(false) != null} {maybe(true).!.!}");
    var n: u32 = 3;
    var ps = List(?*u32).init(a);
    defer ps.deinit();
    ps.push(&n);
    ps.push(null);
    const none = ps.pop();
    const some = ps.pop();
    io.println($"pointers {none != null} {none.! == null} {some.!.!.* == 3} {ps.pop() == null}");
}

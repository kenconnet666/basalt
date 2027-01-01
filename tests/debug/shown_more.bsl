// 调试信息测试用（tests/debug/debug.py）：别的容器、共享的值、带数据的锁、元组、几种选一在调试器里的样子；断在最后一行看
import std.io;
import std.core.mem;
import std.core.time.{Date};
import std.core.collections.{ArenaList, ArrayHashMap, BitSet, PriorityQueue, SlotMap, SmallList, SoA};
import std.thread.{sync};

const P = struct { x: i32, name: []const u8 };

pub fn main() void {
    const a = mem.c_allocator();
    var ah: ArrayHashMap([]const u8, u32) = .{};
    ah.put(a, "one", 1);
    ah.put(a, "two", 2);
    var bits = BitSet.init(a, 70);
    bits.set(3);
    bits.set(65);
    var sm: SlotMap(P) = .{};
    const h = sm.insert(a, .{ .x = 1, .name = "p" });
    var sl: SmallList(u32, 2) = .{};
    for i in [0 as u32 .. 3) { sl.push(a, i); }
    var so: SoA(P) = .{};
    so.push(a, .{ .x = 5, .name = "q" });
    so.push(a, .{ .x = 6, .name = "r" });
    const sh = mem.Shared([]u8).init(a, mem.dupe(a, u8, "hello"));
    var lk = sync.Locked(u32){ .value = 9 };
    var q = PriorityQueue(u32).init();
    q.push(a, 4);
    q.push(a, 2);
    var arena = mem.Arena.init(a);
    var al = arena.list(u32);
    al.push(7);
    var am = arena.map([]const u8, u32);
    am.put("k", 8);
    const d: ?Date = .of(2027, 1, 1);
    const f: !u32 = error.nope;
    const g: !u32 = 3;
    const t = .{ 1 as u32, "two", 3.5 as f64 };
    const s: []const P = &.{ .{ .x = 1, .name = "a" }, .{ .x = 2, .name = "b" } };
    const u: u32 | []const u8 = "either";
    io.println($"{ah.len()} {bits.count()} {sm.contains(h)} {sl.len()} {so.len} {sh.count()} {lk.value} {q.len()} {al.items().len} {am.len()} {d.!} {f catch 0} {g catch 0} {t.0} {s.len} {u is u32}");
}

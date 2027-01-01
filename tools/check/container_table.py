"""“容器 × 装什么”整张表：标准库的每一种容器装没有 ==、没有哈希、没有先后的东西（列表、回调、没写 @derive 的结构体、错误联合、
对齐到 64 的、零大小的……），把它的方法挨个用一遍。泛型的容器只在装普通的数、字时测过，装别的才编不过（type_table.py 是反过来的那张）。

    python -X utf8 tools/check/container_table.py build/win-debug/basalt.exe [--only=片段]

2027-01-01 加的，起因：EnumArray(Side, List(u32)) 整个编不过（它写着 @derive(.eq)，List 比不了）。
"""
import type_table as table

table.HEAD = """import std.io;
import std.core.mem;
import std.core.fmt;
import std.core.seq;
import std.core.co;
import std.thread;
import std.thread.{sync, tasks, lockfree};
import std.core.collections.{
    ArenaList, ArrayHashMap, Deque, EnumArray, Entry, HashMap, List, PriorityQueue, RawList, Set, SlotMap, SmallList,
    SoA, SortedMap
};

const Side = enum { left, right };
const Plain = struct { n: u32 };
const Some = union(enum) { none, n: u32, many: []const u32 };
const Empty = struct {};
@align(64)
const Wide = struct { n: u32 };
const Bits = packed struct(u16) { n: u12, on: bool, rest: u3 = 0 };
const Speaker = interface { fn say(self: *const Self) u32; };
const Cat = struct { n: u32, pub fn say(self: *const Cat) u32 { return self.n; } };
const one_plain = Plain{ .n = 1 };
const two_plain = Plain{ .n = 2 };
const one_cat = Cat{ .n = 1 };
const two_cat = Cat{ .n = 2 };
fn one() u32 { return 1; }
fn two() u32 { return 2; }
fn some(a: mem.Allocator, n: u32) List(u32) { var out = List(u32).init(a); for i in [0..n) { out.push(i); } return out; }
fn some_raw(a: mem.Allocator, n: u32) RawList(u32) { var out: RawList(u32) = .{}; for i in [0..n) { out.push(a, i); } return out; }
fn map_of(a: mem.Allocator, n: u32) HashMap(u32, u32) { var out: HashMap(u32, u32) = .{}; for i in [0..n) { out.put(a, i, i); } return out; }
"""
# 名字、类型、第一个、第二个、怎么看出是第几个（x → u32：头一个给 1、后一个给 2）
KINDS = [
    ("number", "u32", "1", "2", "x"),
    ("plain", "Plain", ".{ .n = 1 }", ".{ .n = 2 }", "x.n"),
    ("list", "List(u32)", "some(al, 1)", "some(al, 2)", "x.items.len as u32"),
    ("raw_list", "RawList(u32)", "some_raw(al, 1)", "some_raw(al, 2)", "x.items.len as u32"),
    ("map", "HashMap(u32, u32)", "map_of(al, 1)", "map_of(al, 2)", "x.len() as u32"),
    ("closure", "Fn() u32", "one", "two", "x()"),
    ("function", "*fn () u32", "one", "two", "x()"),
    ("either", "Some", ".{ .n = 1 }", ".{ .many = &.{ 1, 2 } }", "switch (x) { .none => 0, .n => |n| n, .many => |m| m.len as u32 }"),
    ("maybe", "?Plain", "null", ".{ .n = 2 }", "if (x) |p| p.n else 1"),
    ("maybe_maybe", "??u32", "null", "2", "if (x) |p| p ?? 9 else 1"),
    ("failing", "!u32", "error.nope", "2", "x catch 1"),
    ("big", "[40]u32", "#splat([40]u32, 1)", "#splat([40]u32, 2)", "x[39]"),
    ("wide", "Wide", ".{ .n = 1 }", ".{ .n = 2 }", "if (#int_from_ptr(&x) % 64 == 0) x.n else 77"),
    ("bits", "Bits", ".{ .n = 1, .on = true }", ".{ .n = 2, .on = false }", "x.n as u32"),
    ("pointer", "*const Plain", "&one_plain", "&two_plain", "x.n"),
    ("speaker", "Speaker", "&one_cat as Speaker", "&two_cat as Speaker", "x.say()"),
    ("vector", "#Vector(8, f32)", "#splat(#Vector(8, f32), 1)", "#splat(#Vector(8, f32), 2)", "x[7] as u32"),
    ("slices", "[][]const u8", "table_of(al, 1)", "table_of(al, 2)", "x.len as u32"),
    ("tuple", ".{ Plain, u8 }", ".{ one_plain, 7 }", ".{ two_plain, 7 }", "x.0.n"),
    ("wide_int", "u200", "1", "2", "x as u32"),
]
table.HEAD += "fn table_of(a: mem.Allocator, n: usize) [][]const u8 { return mem.alloc(a, []const u8, n); }\n"
for k, kind, first, second, how in KINDS:
    # 给的是值还是指针两样都收：retain、for 遇到大的、要释放的给指针
    table.HEAD += f"fn seen_{k}(x: {kind}) u32 {{ return {how}; }}\n"
    table.HEAD += f"fn look_{k}(x: $X) u32 {{ if (comptime X == *{kind} or X == *const {kind}) return seen_{k}(x.*) else return seen_{k}(x); }}\n"
    table.HEAD += f"fn make_{k}(al: mem.Allocator) {kind} {{ _ = al; return {second}; }}\n"
    table.HEAD += f"fn lazy_{k}() {kind} {{ const al = mem.c_allocator(); _ = al; return {second}; }}\n"
    table.HEAD += f"fn gen_{k}(y: *co.Yielder({kind}), al: mem.Allocator) !void {{ _ = al; try y.put({first}); try y.put({second}); }}\n"
table.TYPES = [k[:4] for k in KINDS]
table.OPS = [
    ("list", """    var xs = List(T).init(al);
    xs.push(A); xs.push(B); xs.insert(1, B); xs.append_slice(&[_]T{ A, B });
    const last = xs.pop().!;
    const a = xs.remove(0);
    const b = xs.swap_remove(0);
    const ys = mem.dupe(al, T, xs.items).len;
    for x in xs.items { io.print($"{look_K(x)}"); }
    io.print($" {look_K(last)} {xs.items.len} {ys} {look_K(a)}{look_K(b)}");
""", "12 2 2 2 12"),
    ("list_more", """    var xs = List(T).init(al);
    for i in [0..40) { xs.push(if (i % 2 == 0) A else B); }
    xs.retain(|x| => look_K(x) == 2);
    xs.items.reverse();
    const own = xs.to_owned_slice();
    io.print($"{own.len} {look_K(own[19])} {xs.items.len}");
""", "20 2 0"),
    ("map_value", """    var m: HashMap(u32, T) = .{};
    for i in [0 as u32 .. 50) { m.put(al, i, if (i % 2 == 0) A else B); }
    const p = m.get_or_put(al, 7, A);
    const taken = m.remove(8).!;
    m.retain(|k, _| => k < 10);
    var n: u32 = 0;
    for _, v in m { n += look_K(v); }
    for *v in m.values(al) { n += look_K(v.*); }
    for e in m.to_slice(al) { n += look_K(e.value); }
    const again = m.clone(al);
    io.print($"{look_K(p.*)} {look_K(taken)} {n} {m.len()} {look_K(m.get_ptr(3).!)} {look_K(m.get_ptr(4).!)} {again.len()}");
""", "2 1 42 9 2 1 9"),
    ("sorted_value", """    var m: SortedMap(u32, T) = .{};
    for i in [0 as u32 .. 50) { m.put(al, i, if (i % 2 == 0) A else B); }
    const taken = m.remove(al, 8).!;
    m.retain(al, |k, _| => k < 10);
    var n: u32 = 0;
    for _, v in m { n += look_K(v); }
    for e in m.to_slice(al) { n += look_K(e.value); }
    const end = m.pop_last(al).!;
    const again = m.clone(al);
    io.print($"{look_K(taken)} {n} {look_K(end.value)} {look_K(m.first().!.value)} {m.len()} {again.len()}");
""", "1 28 2 1 8 8"),
    ("array_map_value", """    var m: ArrayHashMap(u32, T) = .{};
    for i in [0 as u32 .. 50) { m.put(al, i, if (i % 2 == 0) A else B); }
    const taken = m.remove(8).!;
    _ = m.swap_remove(9);
    m.retain(|k, _| => k < 10);
    var n: u32 = 0;
    for *e in m.items() { n += look_K(e.value); }
    for *v in m.values(al) { n += look_K(v.*); }
    const again = m.clone(al);
    io.print($"{look_K(taken)} {n} {m.len()} {look_K(m.get_ptr(3).!)} {again.len()}");
""", "1 24 8 2 8"),
    ("deque", """    var q: Deque(T) = .{};
    for i in [0..20) { if (i % 2 == 0) q.push_back(al, A) else q.push_front(al, B); }
    var n: u32 = 0;
    for x in q { n += look_K(x); }
    q[1] = A;
    io.print($"{n} {look_K(q.pop_front().!)} {look_K(q.pop_back().!)} {look_K(q.get_ptr(0))} {look_K(&q[q.len() - 1])} {q.len()}");
""", "30 2 1 1 1 18"),
    ("enum_array", """    var t = EnumArray(Side, T).filled(A);
    t[.right] = B;
    var n: u32 = 0;
    for _, v in t { n = n * 10 + look_K(v); }
    const u = EnumArray(Side, T).init(.{ .left = B, .right = A });
    io.print($"{n} {look_K(u[.left])}");
""", "12 2"),
    ("queue", """    var q = PriorityQueue(T).init(|a, b| => look_K(a.*) < look_K(b.*));
    q.push(al, B); q.push(al, A); q.push(al, B); q.push(al, A);
    io.print($"{look_K(q.peek().!)} ");
    while (q.pop()) |x| { io.print($"{look_K(x)}"); }
""", "1 1122"),
    ("slots", """    var s: SlotMap(T) = .{};
    const a = s.insert(al, A);
    const b = s.insert(al, B);
    const gone = s.remove(a).!;
    const c = s.insert(al, A);
    var n: u32 = 0;
    for e in s { n += look_K(e.value); }
    io.print($"{look_K(gone)} {look_K(s.get_ptr(b).!)} {s.contains(a)} {look_K(s.get_ptr(c).!.*)} {n}");
""", "1 2 false 1 3"),
    ("small", """    var s: SmallList(T, 2) = .{};
    for i in [0..5) { s.push(al, if (i % 2 == 0) A else B); }
    const last = s.pop().!;
    var n: u32 = 0;
    for x in s.items() { n = n * 10 + look_K(x); }
    io.print($"{look_K(last)} {n}");
""", "1 1212"),
    ("columns", """    var s: SoA(struct { id: u8, v: T }) = .{};
    for i in [0 as u8 .. 9) { s.push(al, .{ .id = i, .v = if (i % 2 == 0) A else B }); }
    const out = s.swap_remove(1);
    s.set(0, .{ .id = 9, .v = B });
    io.print($"{look_K(out.v)} {look_K(s.get(0).v)} {look_K(s.items("v")[2])} {look_K(s.pop().!.v)}");
""", "2 2 1 2"),
    ("arena", """    var arena = mem.Arena.init(al);
    defer arena.deinit();
    var xs = arena.list(T);
    xs.push(A); xs.push(B);
    var m = arena.map([]const u8, T);
    m.put("a", A); m.put("b", B);
    m.get_or_put("b", A).* = A;
    io.print($"{look_K(xs.items()[1])} {look_K(m.get_ptr("b").!)} {m.values().len}");
""", "2 1 2"),
    ("seq", """    const xs = [_]T{ A, B, A, B };
    const got = seq.items(xs[0..]).filter(|x| => look_K(x) == 2).collect(al).items;
    const all = seq.items(xs[0..]).map(|x| => look_K(x)).sum();
    const pairs = seq.items(xs[0..]).enumerate().skip(1).take(2).collect(al).items;
    io.print($"{got.len} {look_K(got[0])} {all} {pairs.len} {look_K(seq.items(xs[0..]).last().!)}");
""", "2 2 6 2 2"),
    ("seq_group", """    const xs = [_]T{ A, B, A, B, B };
    for g in seq.items(xs[0..]).group_by(al, |x| => look_K(x)) { io.print($"{g.key}:{g.count()}:{look_K(g.first().!)} "); }
    const sorted = seq.items(xs[0..]).order_by(al, |x| => look_K(x)).collect(al).items;
    io.print($"{look_K(sorted[1])}{look_K(sorted[2])}");
""", "1:2:1 2:3:2 12"),
    ("slice", """    var xs = [_]T{ B, A, B, A };
    xs[0..].sort_by_key(|x| => look_K(x.*));
    xs[0..].reverse();
    xs[0..].swap(0, 3);
    const copy = mem.dupe(al, T, xs[0..]);
    copy.fill(B);
    const at = xs[0..].index_where(|x| => look_K(x) == 2) ?? 9;
    for x in xs { io.print($"{look_K(x)}"); }
    io.print($" {look_K(copy[3])} {at}");
""", "1212 2 1"),
]
table.OPS += [
    ("channel", """    var c = thread.Channel(T).init(al, 4);
    defer c.deinit();
    try c.send(A);
    const fits = c.try_send(B);
    c.close();
    io.print($"{fits} ");
    while (c.recv()) |x| { io.print($"{look_K(x)}"); }
""", "true 12"),
    ("lock_free", """    var q = try lockfree.MpmcQueue(T).init(al, 4);
    defer q.deinit(al);
    var r = try lockfree.SpscRing(T).init(al, 4);
    defer r.deinit(al);
    const ok = q.push(A) and q.push(B) and r.push(B) and r.push(A);
    io.print($"{ok} {look_K(q.pop().!)}{look_K(q.pop().!)}{look_K(r.pop().!)}{look_K(r.pop().!)}");
""", "true 1221"),
    ("locked", """    var l = sync.Locked(T){ .value = A };
    var w = sync.RwLocked(T){ .value = A };
    l.with_lock(|v| => { v.* = B; });
    var g = l.lock();
    const n = look_K(g.value.*);
    g.deinit();
    io.print($"{n} {w.with_read(|v| => look_K(v.*))}");
""", "2 1"),
    ("lazy", """    var z = sync.Lazy(T){ .make = lazy_K };
    io.print($"{look_K(z.get().*)}{look_K(z.get().*)}");
""", "22"),
    ("shared", """    const p = mem.Shared(T).init(al, B);
    const q = p.share();
    io.print($"{look_K(q.value().*)} {p.count()}");
    q.deinit();
    p.deinit();
""", "2 2"),
    ("pool", """    var p = mem.Pool(T).init(al);
    defer p.deinit();
    const x = try p.create();
    x.* = A;
    const y = try p.create();
    y.* = B;
    p.destroy(x);
    const z = try p.create();
    z.* = B;
    io.print($"{look_K(y.*)}{look_K(z.*)}");
""", "22"),
    ("thread_result", """    var t = try thread.spawn(al, .{}, make_K, .{al});
    io.print($"{look_K(t.join())}");
""", "2"),
    ("task_result", """    const p = try tasks.Pool.init(al, .{ .threads = 2 });
    defer p.deinit();
    var n: u32 = 0;
    try tasks.group(p, |g| => {
        const f = try g.spawn(make_K, .{al});
        n = look_K(f.wait());
    });
    io.print($"{n}");
""", "2"),
    ("generator", """    var g = co.generator(T, .{}, gen_K, .{al});
    defer g.deinit();
    while (g.next()) |x| { io.print($"{look_K(x)}"); }
""", "12"),
    ("field", """    const Held = struct { id: u8, v: T, more: [2]T, perhaps: ?T = null };
    var h = Held{ .id = 1, .v = A, .more = .{ A, B } };
    h.perhaps = B;
    const moved = h;
    const k = &moved;
    io.print($"{look_K(k.v)}{look_K(k.more[1])}{look_K(h.perhaps.!)}");
""", "122"),
]
table.OUT = table.ROOT / "basalt-out" / "containers"
table.REFUSED = {"field": {"failing"}}  # 错误联合再可空要写 !?T

if __name__ == "__main__":
    raise SystemExit(table.main())

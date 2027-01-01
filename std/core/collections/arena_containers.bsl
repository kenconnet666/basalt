//*
绑在 arena 上的容器（std.md 第 5 节，第十五批）：一次性的、跟着一块 arena 一起放的列表和表——不用每次传分配器、也不用 deinit，
arena reset / deinit 时连同它们一起没了。arena.list(T)、arena.map(K, V) 造（mem.Arena 上的方法）。只给一个线程用（arena 也是）。

    var arena = mem.Arena.init(mem.c_allocator());
    // 用完后调用 arena.deinit()，提前返回也要释放。
    var names = arena.list([]const u8);
    try names.push("a");                     // 不传分配器
    var seen = arena.map([]const u8, u32);
    try seen.put("a", 1);

增删和普通的 List、HashMap 一样（底下就是它们，分配器是这块 arena 的）；扩容时旧的那块留在 arena 里，到 reset 才回收。
*//

import std.core.fmt;
import std.core.mem;
import .list.{Looked, RawList};
import .hash_map.{Entry, HashMap, MapIter};

pub const ArenaList(T: type) = struct {
    arena: *mem.Arena,
    inner: RawList(T) = .{},

    pub fn len(self: *const Self) usize {
        return self.inner.len();
    }

    pub fn is_empty(self: *const Self) bool {
        return self.inner.is_empty();
    }

    // 装着的那些（增删以后要重新拿：可能搬了家）
    pub fn items(self: *const Self) []T {
        return self.inner.as_slice();
    }

    @keeps
    pub fn push(self: *Self, x: T) void {
        self.inner.push(self.arena.allocator(), x);
    }

    @keeps
    pub fn append_slice(self: *Self, xs: []const T) void {
        self.inner.append_slice(self.arena.allocator(), xs);
    }

    /// 接一段带值的文字：out.print($"{name} = {n}\n");（只有装字节的有）
    @also_called("printf", "write_fmt", "append_fmt", "format")
    pub fn print(self: *Self, s: fmt.Interp) void {
        self.inner.print(self.arena.allocator(), s);
    }

    // 按 order 追加一个整数的 #bits(I) / 8 个字节（只对字节的列表：目标文件、调试信息、转储的写出；同 Zig 的 writer().writeInt）
    pub fn append_int(self: *Self, I: type, v: I, comptime order: mem.Endian) void {
        self.inner.append_int(self.arena.allocator(), I, v, order);
    }

    @keeps
    pub fn insert(self: *Self, i: usize, x: T) void {
        self.inner.insert(self.arena.allocator(), i, x);
    }

    pub fn first(self: *const Self) ?T {
        return self.inner.first();
    }

    pub fn last(self: *const Self) ?T {
        return self.inner.last();
    }

    @discardable
    pub fn pop(self: *Self) ?T {
        return self.inner.pop();
    }

    @discardable
    pub fn remove(self: *Self, i: usize) T {
        return self.inner.remove(i);
    }

    @discardable
    pub fn swap_remove(self: *Self, i: usize) T {
        return self.inner.swap_remove(i);
    }

    pub fn retain(self: *Self, keep: Fn(Looked(T)) bool) void {
        self.inner.retain(keep);
    }

    pub fn truncate(self: *Self, n: usize) void {
        self.inner.truncate(n);
    }

    pub fn clear(self: *Self) void {
        self.inner.clear();
    }
};

pub const ArenaMap(K: type, V: type) = struct {
    arena: *mem.Arena,
    inner: HashMap(K, V) = .{},

    pub fn len(self: *const Self) usize {
        return self.inner.len();
    }

    pub fn get(self: *const Self, k: K) ?V {
        return self.inner.get(k);
    }

    pub fn get_ptr(self: *const Self, k: K) ?*V {
        return self.inner.get_ptr(k);
    }

    pub fn contains(self: *const Self, k: K) bool {
        return self.inner.contains(k);
    }

    @keeps
    pub fn put(self: *Self, k: K, v: V) void {
        self.inner.put(self.arena.allocator(), k, v);
    }

    /// 有就给值的地址、没有先放进 v：数数 `m.get_or_put(word, 0).* += 1`；键留不住的用 get_or_put_copy
    @keeps
    pub fn get_or_put(self: *Self, k: K, v: V) *V {
        return self.inner.get_or_put(self.arena.allocator(), k, v);
    }

    /// 同 get_or_put，头一次放时把键抄一份进这块 arena（读缓冲里的一段）
    pub fn get_or_put_copy(self: *Self, k: K, v: V) *V {
        return self.inner.get_or_put_copy(self.arena.allocator(), k, v);
    }

    @discardable
    pub fn remove(self: *Self, k: K) ?V {
        return self.inner.remove(k);
    }

    /// 只留 keep 说要的
    @also_called("filter_in_place", "keep_if")
    pub fn retain(self: *Self, keep: Fn(K, Looked(V)) bool) void {
        self.inner.retain(keep);
    }

    pub fn is_empty(self: *const Self) bool {
        return self.inner.is_empty();
    }

    pub fn clear(self: *Self) void {
        self.inner.clear();
    }

    /// 键抄成一个切片，放在这块 arena 里；次序不定，要排好的接着 .sort()
    pub fn keys(self: *const Self) []K {
        return self.inner.keys(self.arena.allocator());
    }

    /// 值抄成一个切片，和 keys 给的次序一样
    pub fn values(self: *const Self) []V {
        return self.inner.values(self.arena.allocator());
    }

    /// 每一项（键和值）抄成一个切片：要排序时用，m.to_slice().sort_by_key(|e| => e.value)
    pub fn to_slice(self: *const Self) []Entry(K, V) {
        return self.inner.to_slice(self.arena.allocator());
    }

    pub fn iter(self: *const Self) MapIter(K, V) {
        return self.inner.iter();
    }
};

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "绑在 arena 上的列表和表：不传分配器、不 deinit，arena 放掉时一起没了（测试分配器查泄漏）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    var xs = arena.list(u32);
    for i in [0..100) { (xs.push(i as u32)); }
    const more = [_]u32{ 7, 8 };
    xs.append_slice(&more);
    try #expect(xs.len() == 102 and xs.items()[101] == 8 and xs.pop().! == 8);
    var words = arena.list(u8);
    words.append_slice("n=");
    words.print($"{xs.len()}");
    try #expect(words.items() == "n=101");
    var m = arena.map([]const u8, u32);
    m.put("a", 1);
    m.put("b", 2);
    m.put("a", 3);
    try #expect(m.len() == 2 and m.get("a").! == 3 and m.contains("b") and m.remove("b").! == 2);
    var total: u32 = 0;
    var it = m.iter();
    while (it.next()) |e| total += e.value;
    try #expect(total == 3);
}

test "绑在 arena 上的表：数数、留几个、键和值抄出来排好、一项项走" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    var n = arena.map([]const u8, u32);
    try #expect(n.is_empty());
    for w in "b a c a b a".split(" ") { n.get_or_put(w, 0).* += 1; }
    var line = [_]u8{ 'a', 'd' };
    for *c in &line { n.get_or_put_copy((c as [*]u8)[0..1], 10).* += 1; } // 键抄过：缓冲改了不受影响
    line[1] = 'x';
    const order = n.to_slice();
    order.sort_by_key(|e| => .{ -(e.value as i32), e.key });
    try #expect(order.len == 4 and order[0].key == "d" and order[0].value == 11 and order[1].key == "a");
    const names = n.keys();
    names.sort();
    try #expect(names[0] == "a" and names[3] == "d" and n.values().len == 4);
    n.retain(|_, v| => v > 1);
    var sum: u32 = 0;
    for _, v in n { sum += v; }
    try #expect(n.len() == 3 and sum == 4 + 2 + 11);
}

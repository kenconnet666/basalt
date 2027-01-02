//*
哈希表（docs/std.md 第 1、5 节）：Swiss table。每个格子一个控制字节（空 0x80、删过 0xfe，有东西的是哈希的低 7 位），
8 个一组放进一个 u64、一次比完一组（SWAR；第六批有了 SIMD 换成一次 16 个）；按组探查（第 k 次跳 k 组）。
键的哈希是 #hash（整数、字符串按内容、@derive(.hash) 的结构体、元组……），比较是 ==。最多装到 7/8，满了容量翻倍。
全 0（.{}）就是空的；要分配的方法收分配器。只给一个线程用；一边遍历一边增删 debug 档会 panic（靠修改计数）。
哈希的种子每个进程随机（防碰撞攻击，运行时的 bs_hash_seed），测试里固定：遍历的顺序每次运行不一样。Set(K) 是只有键的。

    var ages: HashMap([]const u8, u32) = .{};
    // 用完后调用 ages.deinit(a)，提前返回也要释放。
    ages.put(a, "ada", 36);
    if (ages.get("ada")) |n| …
    ages.get_or_put(a, "bob", 0).* += 1;      // 没有就先放进 0
    var it = ages.iter();
    while (it.next()) |e| … e.key … e.value …
*//

import std.core.mem;
import builtin;

const empty: u8 = 0x80;
const deleted: u8 = 0xfe;
const lsbs: u64 = 0x0101010101010101;
const msbs: u64 = 0x8080808080808080; // 一组全空

// 一组里控制字节等于 b 的（对上的字节最高位是 1）；可能有误报，调用方还要比键
fn match_byte(group: u64, b: u8) u64 {
    const x = group ^ (lsbs * (b as u64));
    return (x -% lsbs) & ~x & msbs; // SWAR：借位就是要的（回绕的减）
}

// 一组里空着的（0x80：最高位是 1、第 1 位是 0）
fn match_empty(group: u64) u64 {
    return group & ~(group << 6) & msbs;
}

// 一组里空着或删过的（最高位是 1）
fn match_free(group: u64) u64 {
    return group & msbs;
}

// 掩码里最低的那个字节是第几个
fn first(mask: u64) usize {
    return (#ctz(mask) >> 3) as usize;
}

// 装了 cap 个格子最多放几个（7/8）
fn max_load(cap: usize) usize {
    return cap - (cap >> 3);
}

pub const Entry(K: type, V: type) = struct {
    key: K,
    value: V,
};

pub const HashMap(K: type, V: type) = struct {
    /// 键、值是什么类型：泛型代码拿到一张表时问（`T.Key`、`T.Value`）
    pub const Key = K;
    pub const Value = V;

    ctrl: []u64 = &.{},         // 每组 8 个控制字节
    slots: []Entry(K, V) = &.{}, // 格子（个数是 2 的幂，至少 8）
    count: usize = 0,
    growth_left: usize = 0,     // 还能放几个（删过的格子也占着）
    version: u32 = 0,           // 增删一次加一（遍历时查）

    pub fn deinit(self: *Self, a: mem.Allocator) void {
        mem.free(a, self.ctrl);
        mem.free(a, self.slots);
        self.* = .{};
    }

    pub fn len(self: *const Self) usize {
        return self.count;
    }

    pub fn is_empty(self: *const Self) bool {
        return self.count == 0;
    }

    // 键对应的值（拷一份；有 deinit 的值不给拷，用 get_ptr）；没有是 null
    @also_called("try_get_value")
    pub fn get(self: *const Self, k: K) ?V {
        if (comptime #has_method(V, "deinit"))
            #compile_error($"HashMap.get gives a copy, and {#type_name(V)} has a 'deinit' (the copy still belongs to the container): use get_ptr");
        const i = self.find(k, #hash(k)) ?? return null;
        return self.slots[i].value;
    }

    // 键对应的值的指针（能改）；没有是 null。增删以后不能再用
    @also_called("get_mut", "get_pointer")
    pub fn get_ptr(self: *const Self, k: K) ?*V {
        const i = self.find(k, #hash(k)) ?? return null;
        return &self.slots[i].value;
    }

    /// 表里存着的那一项：要存着的那个键的时候用（键是表自己的一份，别处想借着它），值能改、键别改。没有是 null，增删以后不能再用
    @also_called("get_key_value", "find_entry", "get_key", "getEntry")
    pub fn get_entry(self: *const Self, k: K) ?*Entry(K, V) {
        const i = self.find(k, #hash(k)) ?? return null;
        return &self.slots[i];
    }

    pub fn contains(self: *const Self, k: K) bool {
        return self.find(k, #hash(k)) != null;
    }

    // 放进去；已经有这个键就换掉值（分配失败停下，要接住用 try_put）
    @keeps
    @also_called("insert_or_assign", "add_or_update")
    pub fn put(self: *Self, a: mem.Allocator, k: K, v: V) void {
        self.try_put(a, k, v) catch mem.out_of_memory();
    }

    pub fn try_put(self: *Self, a: mem.Allocator, k: K, v: V) !void {
        const h = #hash(k);
        if (self.find(k, h)) |i| {
            self.slots[i].value = v;
            return;
        }
        if (self.growth_left == 0) (try self.grow(a));
        _ = self.insert_new(k, v, h);
        self.version +%= 1;
    }

    // 键对应的值的指针；没有就先放进 v。只找一遍：计数写 m.get_or_put(a, k, 0).* += 1，一个键一串写 m.get_or_put(a, k, .{}).push(a, x)。
    // 键留不住的（读缓冲里的一段、临时区里的）用 get_or_put_copy。增删以后指针不能再用
    @keeps
    @also_called("or_default", "get_or_put_value")
    pub fn get_or_put(self: *Self, a: mem.Allocator, k: K, v: V) *V {
        return self.try_get_or_put(a, k, v) catch mem.out_of_memory();
    }

    /// 同 get_or_put，键是一段字、活得没有表久时用：头一次放进去时从 a 抄一份，以后不抄——按行数数写
    /// n.get_or_put_copy(a, word, 0).* += 1。抄的那些归你放（a 给区的就一起放）
    @also_called("get_or_put_dupe", "entry_ref", "get_or_put_owned", "put_copy")
    pub fn get_or_put_copy(self: *Self, a: mem.Allocator, k: K, v: V) *V {
        if (self.get_ptr(k)) |p| return p;
        return self.get_or_put(a, mem.dupe(a, #elem(K), k), v);
    }

    pub fn try_get_or_put(self: *Self, a: mem.Allocator, k: K, v: V) !*V {
        const h = #hash(k);
        if (self.find(k, h)) |i| return &self.slots[i].value;
        if (self.growth_left == 0) (try self.grow(a));
        const i = self.insert_new(k, v, h);
        self.version +%= 1;
        return &self.slots[i].value;
    }

    /// 拿掉键，返回它的值；没有是 null
    @also_called("take", "pop", "swap_remove", "remove_by_key")
    @discardable
    pub fn remove(self: *Self, k: K) ?V {
        const e = self.remove_entry(k) ?? return null;
        return e.value;
    }

    // 拿掉键，返回表里存的键和值（键是表自己的一份时用它放掉）；没有是 null
    @also_called("fetch_remove", "remove_fetch")
    @discardable
    pub fn remove_entry(self: *Self, k: K) ?Entry(K, V) {
        const i = self.find(k, #hash(k)) ?? return null;
        self.version +%= 1;
        return self.take_out(i);
    }

    /// 只留 keep 说要的，一遍走完：m.retain(|k, v| => v.used)。键、值是表自己的一份时，在 keep 里放掉不要的那份再给 false；
    /// 值有 deinit 的给的是指针（不给拷，同 get）：m.retain(|_, v| => { if (v.alive()) return true; v.deinit(a); return false; })
    @also_called("filter_in_place", "keep_if")
    pub fn retain(self: *Self, keep: Fn(K, Looked(V)) bool) void {
        self.version +%= 1;
        for *s, i in self.slots, [0..) {
            if (self.ctrl_at(i) & 0x80 == 0 and !keep(s.key, look(&s.value))) _ = self.take_out(i);
        }
    }

    // 拿掉第 i 格
    fn take_out(self: *Self, i: usize) Entry(K, V) {
        const e = self.slots[i];
        // 这组里还有空的：探查到这组本来就会停，直接设成空；不然设成删过（后面的探查要接着往下走）
        if (match_empty(self.ctrl[i >> 3]) != 0) {
            self.set_ctrl(i, empty);
            self.growth_left += 1;
        } else {
            self.set_ctrl(i, deleted);
        }
        self.count -= 1;
        return e;
    }

    // 清空（留着分配的）
    pub fn clear(self: *Self) void {
        for g in [0..self.ctrl.len) { self.ctrl[g] = msbs; }
        self.count = 0;
        self.growth_left = max_load(self.slots.len);
        self.version +%= 1;
    }

    /// 每一项抄成一个切片，从 a 分配（要排序、交出去时用：xs.sort_by(|x, y| => x.value > y.value)）
    pub fn to_slice(self: *const Self, a: mem.Allocator) []Entry(K, V) {
        const out = mem.alloc(a, Entry(K, V), self.len());
        var i: usize = 0;
        for e in self.* {
            out[i] = e.*;
            i += 1;
        }
        return out;
    }

    /// 键抄成一个切片，从 a 分配；次序不定，要排好的接着 xs.sort()
    pub fn keys(self: *const Self, a: mem.Allocator) []K {
        const out = mem.alloc(a, K, self.len());
        var i: usize = 0;
        for e in self.* {
            out[i] = e.key;
            i += 1;
        }
        return out;
    }

    /// 值抄成一个切片，和 keys 给的次序一样
    pub fn values(self: *const Self, a: mem.Allocator) []V {
        const out = mem.alloc(a, V, self.len());
        var i: usize = 0;
        for e in self.* {
            out[i] = e.value;
            i += 1;
        }
        return out;
    }

    /// 拷一份，从 a 分配。键、值按值拷：键是字符串时两份指着同样的字
    @also_called("copy", "duplicate", "dupe")
    pub fn clone(self: *const Self, a: mem.Allocator) Self {
        return .{
            .ctrl = mem.dupe(a, u64, self.ctrl), .slots = mem.dupe(a, Entry(K, V), self.slots), .count = self.count,
            .growth_left = self.growth_left
        };
    }

    /// other 里的都放进来；键一样的换成 other 的值
    @also_called("merge", "update", "extend", "add_all", "insert_all")
    pub fn put_all(self: *Self, a: mem.Allocator, other: *const Self) void {
        var it = other.iter();
        while (it.next()) |e| self.put(a, e.key, e.value);
    }

    // 遍历（顺序不定）：while (it.next()) |e| …；遍历时增删会 panic
    pub fn iter(self: *const Self) MapIter(K, V) {
        return .{ .map = self, .version = self.version };
    }

    fn find(self: *const Self, k: K, h: u64) ?usize {
        if (self.slots.len == 0) return null;
        const mask = self.ctrl.len - 1;
        const h2 = #trunc(u8, h & 0x7f);
        var g = #trunc(usize, h >> 7) & mask; // 32 位的目标上截掉高位（as 会查放不放得下）
        var step: usize = 0;
        while (true) {
            const group = self.ctrl[g];
            var m = match_byte(group, h2);
            while (m != 0) : (m &= m - 1) {
                const i = (g << 3) + first(m);
                if (alike(self.slots[i].key, k)) return i;
            }
            if (match_empty(group) != 0) return null;
            step += 1;
            g = (g + step) & mask;
        }
    }

    // 键还不在里面、有地方（growth_left > 0）
    fn insert_new(self: *Self, k: K, v: V, h: u64) usize {
        const i = self.free_slot(h);
        if (self.ctrl_at(i) == empty) self.growth_left -= 1;
        self.set_ctrl(i, #trunc(u8, h & 0x7f));
        self.slots[i] = .{ .key = k, .value = v };
        self.count += 1;
        return i;
    }

    // 探查路上第一个空着或删过的格子（总有：最多装到 7/8）
    fn free_slot(self: *const Self, h: u64) usize {
        const mask = self.ctrl.len - 1;
        var g = #trunc(usize, h >> 7) & mask; // 32 位的目标上截掉高位（as 会查放不放得下）
        var step: usize = 0;
        while (true) {
            const m = match_free(self.ctrl[g]);
            if (m != 0) return (g << 3) + first(m);
            step += 1;
            g = (g + step) & mask;
        }
    }

    fn ctrl_at(self: *const Self, i: usize) u8 {
        return #trunc(u8, self.ctrl[i >> 3] >> ((i & 7) << 3));
    }

    fn set_ctrl(self: *Self, i: usize, b: u8) void {
        const shift = (i & 7) << 3;
        const g = self.ctrl[i >> 3] & ~((0xff as u64) << shift);
        self.ctrl[i >> 3] = g | ((b as u64) << shift);
    }

    // 满了：删过的多（东西不到一半）就原样大小重排，不然容量翻倍（少走的那条路，同 List.grow）
    @cold
    @inline(.never)
    fn grow(self: *Self, a: mem.Allocator) !void {
        const cap = self.slots.len;
        var want: usize = 8;
        if (cap != 0) want = if (self.count * 2 < max_load(cap)) cap else cap * 2;
        const ctrl = try mem.try_alloc(a, u64, want >> 3); // try_put 要能交出 error.out_of_memory：这里用 try_ 版
        errdefer mem.free(a, ctrl);
        const slots = try mem.try_alloc(a, Entry(K, V), want);
        for g in [0..ctrl.len) { ctrl[g] = msbs; }
        const old_ctrl = self.ctrl;
        const old_slots = self.slots;
        self.ctrl = ctrl;
        self.slots = slots;
        self.count = 0;
        self.growth_left = max_load(want);
        for *e, i in old_slots, [0..) {
            if (old_ctrl[i >> 3] >> ((i & 7) << 3) & 0x80 == 0) _ = self.insert_new(e.key, e.value, #hash(e.key));
        }
        mem.free(a, old_ctrl);
        mem.free(a, old_slots);
    }
};

pub const MapIter(K: type, V: type) = struct {
    map: *const HashMap(K, V),
    version: u32,
    next_slot: usize = 0,

    // 下一个（键别改）；完了是 null
    pub fn next(self: *Self) ?*Entry(K, V) {
        if (builtin.mode == .debug) { // release 档不查（编译期就去掉）
            if (self.version != self.map.version) #panic("the map changed while iterating it");
        }
        while (self.next_slot < self.map.slots.len) {
            const i = self.next_slot;
            self.next_slot += 1;
            if (self.map.ctrl_at(i) & 0x80 == 0) return &self.map.slots[i];
        }
        return null;
    }
};

// 集合：只有键的哈希表（值是空的）
pub const Set(K: type) = struct {
    map: HashMap(K, Nothing) = .{},

    pub fn deinit(self: *Self, a: mem.Allocator) void {
        self.map.deinit(a);
    }

    pub fn len(self: *const Self) usize {
        return self.map.count;
    }

    pub fn is_empty(self: *const Self) bool {
        return self.map.count == 0;
    }

    pub fn contains(self: *const Self, k: K) bool {
        return self.map.contains(k);
    }

    /// 集合里存着的、和 k 一样的那个（文字只留一份、大家借它的时候用）；没有是 null
    @also_called("find", "get_stored", "intern")
    pub fn get(self: *const Self, k: K) ?K {
        return (self.map.get_entry(k) ?? return null).key;
    }

    /// 放进去；是新放的给 true，本来就有是 false：if (!seen.put(a, x)) continue; // 见过了（分配失败停下，要接住用 try_put）
    // 2026-12-31 以前反过来，给的是“原来有没有”：和 Rust 的 insert、Java / C# / Swift 的 add 都相反，照习惯写编得过、悄悄全错
    @also_called("add", "insert", "append", "push", "add_if_absent")
    @discardable
    @keeps
    pub fn put(self: *Self, a: mem.Allocator, k: K) bool {
        return self.try_put(a, k) catch mem.out_of_memory();
    }

    pub fn try_put(self: *Self, a: mem.Allocator, k: K) !bool {
        if (self.map.contains(k)) return false;
        try self.map.try_put(a, k, .{});
        return true;
    }

    // 拿掉；返回原来有没有
    @discardable
    @also_called("discard")
    pub fn remove(self: *Self, k: K) bool {
        return self.map.remove(k) != null;
    }

    /// 只留 keep 说要的
    @also_called("filter_in_place", "keep_if")
    pub fn retain(self: *Self, keep: Fn(K) bool) void {
        self.map.retain(|k, _| => keep(k));
    }

    // 拿掉，返回集合里存的那个键（键是集合自己的一份时用它放掉）；没有是 null
    pub fn take(self: *Self, k: K) ?K {
        const e = self.map.remove_entry(k) ?? return null;
        return e.key;
    }

    pub fn clear(self: *Self) void {
        self.map.clear();
    }

    /// 每一个抄成一个切片，从 a 分配
    pub fn to_slice(self: *const Self, a: mem.Allocator) []K {
        const out = mem.alloc(a, K, self.len());
        var i: usize = 0;
        for x in self.* {
            out[i] = x;
            i += 1;
        }
        return out;
    }

    /// 拷一份，从 a 分配（按值拷：字符串的两份指着同样的字）
    @also_called("copy", "duplicate", "dupe")
    pub fn clone(self: *const Self, a: mem.Allocator) Self {
        return .{ .map = self.map.clone(a) };
    }

    /// other 里的都放进来（并集）
    @also_called("merge", "update", "extend", "add_all", "insert_all", "union", "union_with")
    pub fn put_all(self: *Self, a: mem.Allocator, other: *const Self) void {
        self.map.put_all(a, &other.map);
    }

    /// other 里的每一个这里都有（other 是它的子集；两个一样也算）
    @also_called("is_superset", "is_superset_of", "issuperset", "includes_all", "has_all")
    pub fn contains_all(self: *const Self, other: *const Self) bool {
        if (other.len() > self.len()) return false;
        for x in other.* { if (!self.contains(x)) return false; }
        return true;
    }

    /// 两边有没有共同的；没有就是不相交
    @also_called("intersects", "overlaps", "has_any", "shares")
    pub fn contains_any(self: *const Self, other: *const Self) bool {
        const few = if (self.len() < other.len()) self else other;
        const many = if (self.len() < other.len()) other else self;
        for x in few.* { if (many.contains(x)) return true; }
        return false;
    }

    /// other 里的都拿掉（差集）：要原来的留着，先 clone
    @also_called("difference_update", "except_with", "subtract", "exclude", "discard_all", "minus")
    pub fn remove_all(self: *Self, other: *const Self) void {
        if (self == other) return self.clear();
        if (other.len() > self.len()) return self.retain(|x| => !other.contains(x));
        for x in other.* { _ = self.remove(x); }
    }

    /// 只留 other 里也有的（交集）：要原来的留着，先 clone
    @also_called("intersection_update", "intersect_with", "retain_all", "intersect")
    pub fn keep_all(self: *Self, other: *const Self) void {
        self.retain(|x| => other.contains(x));
    }

    pub fn iter(self: *const Self) SetIter(K) {
        return .{ .inner = self.map.iter() };
    }
};

pub const SetIter(K: type) = struct {
    inner: MapIter(K, Nothing),

    pub fn next(self: *Self) ?K {
        const e = self.inner.next() ?? return null;
        return e.key;
    }
};

// 集合的值：什么也没有（C 里是空的结构体，不占地方）
pub const Nothing = struct {};

// ---------------------------------------------------------------- 测试

import std.core.testing;
import .list.{RawList};

test "get_entry、Set.get：给的是表里存着的那个键，值能改" {
    const a = testing.allocator();
    var m: HashMap([]const u8, u32) = .{};
    defer m.deinit(a);
    const own = "ab";
    m.put(a, own, 1);
    const asked = mem.dupe(a, u8, "ab");
    defer mem.free(a, asked);
    const e = m.get_entry(asked).!;
    e.value += 1;
    try #expect(e.key.ptr == own.ptr and m.get("ab") == 2 and m.get_entry("c") == null);
    var s: Set([]const u8) = .{};
    defer s.deinit(a);
    s.put(a, own);
    try #expect(s.get(asked).!.ptr == own.ptr and s.get("c") == null);
}

test "get_or_put：有就给、没有先放进去，都是同一个地址；长大以后照样对" {
    const a = testing.allocator();
    var m: HashMap(u32, u64) = .{};
    defer m.deinit(a);
    for i in [0 as u32 .. 1000) { m.get_or_put(a, i % 37, 0).* += 1; }
    try #expect(m.len() == 37 and m.get(0).! == 28 and m.get(36).! == 27);
    const p = m.get_or_put(a, 5, 99);
    try #expect(p == m.get_ptr(5).! and p.* == 27);
    var lists: HashMap([]const u8, RawList(u8)) = .{};
    defer { for e in lists { e.value.deinit(a); } lists.deinit(a); }
    for w in ([_][]const u8{ "ada", "bob", "ann" }) { lists.get_or_put(a, w[0..1], .{}).push(a, w[1]); }
    try #expect(lists.get_ptr("a").!.items == "dn" and lists.len() == 2);
}

test const Owned = struct {
    text: []u8,
    pub fn deinit(self: *Owned) void { mem.free(testing.allocator(), self.text); }
};

test "retain：值有 deinit 的给指针，不要的当场放掉" {
    const a = testing.allocator();
    var m: HashMap(u32, Owned) = .{};
    defer {
        for _, *v in m { v.deinit(); }
        m.deinit(a);
    }
    for i in [0 as u32 .. 40) { m.put(a, i, .{ .text = mem.dupe(a, u8, "abc") }); }
    m.retain(|k, v| => {
        if (k % 4 == 0) return true;
        v.deinit();
        return false;
    });
    try #expect(m.len() == 10 and m.get_ptr(8).!.text == "abc" and !m.contains(9));
}

test "retain：只留说要的，拿掉的再放得回来；集合一样" {
    const a = testing.allocator();
    var m: HashMap(u32, u32) = .{};
    defer m.deinit(a);
    for i in [0 as u32 .. 500) { m.put(a, i, i * 2); }
    m.retain(|k, v| => k % 3 == 0 and v < 600);
    try #expect(m.len() == 100 and m.get(297).! == 594 and m.get(300) == null and m.get(1) == null);
    for i in [0 as u32 .. 500) { m.put(a, i, i); }
    try #expect(m.len() == 500 and m.get(299).! == 299);
    m.retain(|_, _| => false);
    try #expect(m.len() == 0 and m.get(0) == null);
    var s: Set(u32) = .{};
    defer s.deinit(a);
    for i in [0 as u32 .. 40) { s.put(a, i); }
    s.retain(|x| => x >= 30);
    try #expect(s.len() == 10 and s.contains(30) and !s.contains(29));
}

test "clone、put_all：映射、集合都是；拷出来的各是各的，空的也行" {
    const a = testing.allocator();
    var m: HashMap(u32, u32) = .{};
    defer m.deinit(a);
    var none = m.clone(a);
    defer none.deinit(a);
    for i in [0 as u32 .. 100) { m.put(a, i, i * 2); }
    _ = m.remove(7);
    var c = m.clone(a);
    defer c.deinit(a);
    c.put(a, 7, 1);
    c.put(a, 3, 0);
    try #expect(m.get(7) == null and m.get(3) == 6 and c.len() == 100 and none.is_empty());
    m.put_all(a, &c);
    try #expect(m.len() == 100 and m.get(7) == 1 and m.get(3) == 0 and m.get(50) == 100);
    var s: Set(u32) = .{};
    defer s.deinit(a);
    _ = s.put(a, 1);
    var t = s.clone(a);
    defer t.deinit(a);
    _ = t.put(a, 2);
    s.put_all(a, &t);
    try #expect(s.len() == 2 and s.contains(2));
}

test "两个集合：都有、有共同的、减去、只留共同的；自己和自己" {
    const a = testing.allocator();
    var x: Set(u32) = .{};
    defer x.deinit(a);
    var y: Set(u32) = .{};
    defer y.deinit(a);
    for i in [0 as u32 .. 10) { x.put(a, i); if (i % 3 == 0) y.put(a, i); } // y 是 0 3 6 9
    try #expect(x.contains_all(&y) and !y.contains_all(&x) and x.contains_all(&x) and x.contains_any(&y));
    y.put(a, 50);
    try #expect(!x.contains_all(&y));
    var z = x.clone(a);
    defer z.deinit(a);
    z.keep_all(&y);
    try #expect(z.len() == 4 and z.contains(9) and !z.contains(50));
    x.remove_all(&y);
    try #expect(x.len() == 6 and !x.contains_any(&y) and x.contains(1));
    y.remove_all(&x);
    try #expect(y.len() == 5);
    y.remove_all(&y);
    try #expect(y.is_empty() and x.contains_all(&y) and !x.contains_any(&y));
}

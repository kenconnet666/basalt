//*
位集合（docs/std.md 第 1、5 节）。

BitSet：n 位，每位一个 bool，按 u64 一组存；count 用 #pop_count，遍历设了的位用 #ctz。
全 0（.{}）是 0 位的；resize 改位数（新加的位是 0）。要分配的方法收分配器。只给一个线程用。

    var seen = try BitSet.init(a, 1000);
    // 用完后调用 seen.deinit(a)，提前返回也要释放。
    seen.set(42);
    if (seen.is_set(42)) …
    var it = seen.iter();
    while (it.next()) |i| …

EnumSet(E)：枚举的成员的集合，一个整数那么大，不用分配，能直接复制、比相等；成员按声明的次序占一位（值不连续也行，最多 128 个）。

    var channels = EnumSet(Channel).of(&.{ .email, .sms });
    channels = channels.with(.sms, false);
    if (channels.contains(.email)) …
    var it = channels.iter();
    while (it.next()) |x| …

EnumArray(E, T)：枚举的每个成员一格 T，拿成员当下标。一个数组那么大、不用分配，成员个个都有，没有“缺这个键”：

    var men = EnumArray(Side, EnumArray(Kind, u64)).filled(.filled(0));
    men[side][.pawn] |= bit;
    const worth = EnumArray(Kind, i32).init(.{ .pawn = 100, .knight = 320, … });   // 一个个写着名字，少写一个是编译错误
    for k, n in worth { … }
*//

import std.core.mem;
import .hash_map.{Entry};
import builtin;
import std.core.testing;

pub const BitSet = struct {
    words: []u64 = &.{},
    bits: usize = 0,

    // n 位，全是 0
    pub fn init(a: mem.Allocator, n: usize) BitSet {
        var s: BitSet = .{};
        s.resize(a, n);
        return s;
    }

    /// 一位都没设
    pub fn is_empty(self: *const BitSet) bool {
        for w in self.words { if (w != 0) return false; }
        return true;
    }

    /// 每一位都变回 0，位数不变
    @also_called("unset_all", "reset", "clear_all", "zero")
    pub fn clear(self: *BitSet) void {
        self.words.fill(0);
    }

    pub fn deinit(self: *BitSet, a: mem.Allocator) void {
        mem.free(a, self.words);
        self.* = .{};
    }

    // 改成 n 位：多出来的是 0，少了就去掉后面的
    pub fn resize(self: *BitSet, a: mem.Allocator, n: usize) void {
        const want = n.div_ceil(64);
        if (want != self.words.len) {
            const old = self.words.len;
            self.words = mem.realloc(a, self.words, want);
            for w in [old..want) { self.words[w] = 0; }
        }
        if (n < self.bits and n % 64 != 0) self.words[n / 64] &= ((1 as u64) << ((n % 64) as u32)) - 1; // 去掉的位清成 0
        self.bits = n;
    }

    pub fn len(self: *const BitSet) usize {
        return self.bits;
    }

    // 成员判断允许查询域外的值，is_set 仍检查下标。
    pub fn contains(self: *const BitSet, i: usize) bool {
        return i < self.bits and self.is_set(i);
    }

    pub fn is_set(self: *const BitSet, i: usize) bool {
        return self.words[self.index(i)] & mask(i) != 0;
    }

    pub fn set(self: *BitSet, i: usize) void {
        self.words[self.index(i)] |= mask(i);
    }

    pub fn unset(self: *BitSet, i: usize) void {
        self.words[self.index(i)] &= ~mask(i);
    }

    pub fn toggle(self: *BitSet, i: usize) void {
        self.words[self.index(i)] ^= mask(i);
    }

    // 设了几位
    pub fn count(self: *const BitSet) usize {
        var n: usize = 0;
        for w in self.words { n += #pop_count(w) as usize; }
        return n;
    }

    // 全部清成 0
    pub fn clear_all(self: *BitSet) void {
        for w in [0..self.words.len) { self.words[w] = 0; }
    }

    // 设了的位从小到大：while (it.next()) |i| …
    pub fn iter(self: *const BitSet) BitIter {
        return .{ .set = self, .current = if (self.words.len > 0) self.words[0] else 0 };
    }

    // 子集（syntax.md 第 6.4 节的符号运算符；位数可以不一样，多出来的位当 0）：a ⊆ b 是 a 设了的位 b 都设了，
    // a ⊂ b 还要 b 多设了别的（真子集）；⊇ ⊃ 反过来
    pub fn operator⊆(a: BitSet, b: BitSet) bool {
        return subset(a, b);
    }

    pub fn operator⊂(a: BitSet, b: BitSet) bool {
        return subset(a, b) and !subset(b, a);
    }

    pub fn operator⊇(a: BitSet, b: BitSet) bool {
        return subset(b, a);
    }

    pub fn operator⊃(a: BitSet, b: BitSet) bool {
        return subset(b, a) and !subset(a, b);
    }

    fn subset(a: BitSet, b: BitSet) bool {
        for w, i in a.words, [0..) {
            const other: u64 = if (i < b.words.len) b.words[i] else 0;
            if (w & ~other != 0) return false;
        }
        return true;
    }

    // i 在第几个 word；i < 位数在 debug 档查（word 的下标查不到同一个 word 里多出来的位）
    fn index(self: *const BitSet, i: usize) usize {
        if (builtin.mode == .debug) {
            if (i >= self.bits) #panic("BitSet: bit index out of range");
        }
        return i / 64;
    }

    fn mask(i: usize) u64 {
        return (1 as u64) << ((i % 64) as u32);
    }
};

pub const BitIter = struct {
    set: *const BitSet,
    word_index: usize = 0,
    current: u64, // 这个 word 里还没给出去的位

    pub fn next(self: *BitIter) ?usize {
        while (self.current == 0) {
            self.word_index += 1;
            if (self.word_index >= self.set.words.len) return null;
            self.current = self.set.words[self.word_index];
        }
        const bit = #ctz(self.current) as usize;
        self.current &= self.current - 1;
        return self.word_index * 64 + bit;
    }
};

/// 枚举 E 的全部成员，按声明的顺序：for k in enum_values(Kind) { … }
@also_called("values", "enum_members", "all_values", "get_values", "variants")
pub fn enum_values(E: type) []const E {
    const all = comptime every(E);
    return &all;
}

fn every(E: type) [#fields(E).len]E {
    var out: [#fields(E).len]E = undefined;
    for f, i in #fields(E), [0..) { out[i] = #field(E, f.name); }
    return out;
}

/// 枚举 E 的成员的集合：值，改动都给一个新的（with）或者原地改（set）
pub fn EnumSet(E: type) type {
    const members = #fields(E);
    if (members.len > 128) #compile_error("EnumSet: at most 128 members");
    const Word = if (members.len <= 8) u8 else if (members.len <= 16) u16 else if (members.len <= 32) u32
        else if (members.len <= 64) u64 else u128;
    return struct {
        bits: Word = 0,

        pub fn of(xs: []const E) EnumSet(E) {
            var out = EnumSet(E){};
            for x in xs { out.set(x, true); }
            return out;
        }

        pub fn all() EnumSet(E) {
            var out = EnumSet(E){};
            for f in #fields(E) { out.set(#field(E, f.name), true); }
            return out;
        }

        pub fn contains(self: EnumSet(E), x: E) bool {
            return self.bits & place(x) != 0;
        }

        pub fn set(self: *EnumSet(E), x: E, on: bool) void {
            if (on) self.bits |= place(x) else self.bits &= ~place(x);
        }

        /// 加上或去掉一个以后的
        pub fn with(self: EnumSet(E), x: E, on: bool) EnumSet(E) {
            var out = self;
            out.set(x, on);
            return out;
        }

        pub fn count(self: EnumSet(E)) usize {
            return #pop_count(self.bits) as usize;
        }

        pub fn is_empty(self: EnumSet(E)) bool {
            return self.bits == 0;
        }

        /// 按声明的次序一个个给：while (it.next()) |x| …
        pub fn iter(self: EnumSet(E)) EnumIter(E) {
            return .{ .left = self };
        }

        /// 当 HashMap 的键用（#hash）
        pub fn hash(self: EnumSet(E)) u64 {
            return #hash(self.bits);
        }

        pub fn operator==(a: EnumSet(E), b: EnumSet(E)) bool {
            return a.bits == b.bits;
        }

        pub fn operator|(a: EnumSet(E), b: EnumSet(E)) EnumSet(E) {
            return .{ .bits = a.bits | b.bits };
        }

        pub fn operator&(a: EnumSet(E), b: EnumSet(E)) EnumSet(E) {
            return .{ .bits = a.bits & b.bits };
        }

        pub fn operator⊆(a: EnumSet(E), b: EnumSet(E)) bool {
            return a.bits & ~b.bits == 0;
        }

        // 第几个成员那一位；值从 0 挨着排的（没写值的枚举）就是值自己
        fn place(x: E) Word {
            if (comptime dense(E)) return (1 as Word) << (x as u32);
            for f, i in #fields(E), [0..) { if (x == #field(E, f.name)) return (1 as Word) << (i as u32); }
            return 0; // 不是声明的成员
        }
    };
}

/// 枚举的每个成员一格 T：`count[.red] += 1`、`for k, n in count { … }`（原地改：`for *n in &count.items`）。items 照声明的次序排
@also_called("EnumMap", "EnumTable", "EnumIndexedArray")
@derive(.eq, .hash)
pub const EnumArray(E: type, T: type) = struct {
    items: [#fields(E).len]T,

    /// 一个个写着名字：EnumArray(Side, u32).init(.{ .white = 1, .black = 2 })。少写、写错名字是编译错误
    @also_called("of", "from", "init_default")
    pub fn init(xs: EachMember(E, T)) Self {
        var out: Self = undefined;
        for f, i in #fields(E), [0..) { out.items[i] = #field(xs, f.name); }
        return out;
    }

    /// 每一格都是 x
    @also_called("splat", "fill", "init_fill", "repeat")
    pub fn filled(x: T) Self {
        return .{ .items = #splat([#fields(E).len]T, x) };
    }

    pub fn operator[](self: *Self, x: E) *T {
        return &self.items[index_of(E, x)];
    }

    pub fn operator[](self: *const Self, x: E) *const T {
        return &self.items[index_of(E, x)];
    }

    /// 照声明的次序一格格给：for k, n in count
    pub fn iter(self: *const Self) EnumArrayIter(E, T) {
        return .{ .items = self.items[0..] };
    }
};

pub const EnumArrayIter(E: type, T: type) = struct {
    items: []const T,
    at: usize = 0,

    pub fn next(self: *Self) ?Entry(E, T) {
        if (self.at == self.items.len) return null;
        defer self.at += 1;
        return .{ .key = enum_values(E)[self.at], .value = self.items[self.at] };
    }
};

// 枚举的每个成员一个字段、都是 T
fn EachMember(E: type, T: type) type {
    comptime var fs: [#fields(E).len]#StructField = undefined;
    for f, i in #fields(E), [0..) { fs[i] = .{ .name = f.name, .type = T }; }
    return #Struct(&fs);
}

// 第几个成员；值从 0 挨着排的就是值自己，不是声明的成员的是 0
fn index_of(E: type, x: E) usize {
    if (comptime dense(E)) return x as usize;
    for f, i in #fields(E), [0..) { if (x == #field(E, f.name)) return i; }
    return 0;
}

fn dense(E: type) bool {
    for f, i in #fields(E), [0..) { if (f.value != i as i64) return false; }
    return true;
}

pub fn EnumIter(E: type) type {
    return struct {
        left: EnumSet(E),

        pub fn next(self: *EnumIter(E)) ?E {
            if (self.left.bits == 0) return null;
            const i = #ctz(self.left.bits) as usize;
            self.left.bits &= self.left.bits - 1;
            for f, k in #fields(E), [0..) { if (k == i) return #field(E, f.name); }
            return null;
        }
    };
}

test "BitSet：清零以后位数不变；一位都没设说得出来" {
    const a = testing.allocator();
    var s = BitSet.init(a, 130);
    defer s.deinit(a);
    try #expect(s.is_empty());
    s.set(129);
    try #expect(!s.is_empty() and s.count() == 1);
    s.clear();
    try #expect(s.is_empty() and s.len() == 130 and !s.is_set(129));
}

test "EnumArray：拿成员当下标，能改能读、能套着用；值不挨着的枚举也行" {
    const Side = enum { white, black };
    const Kind = enum(u8) { food = 3, home = 1, fun = 9 };
    var n = EnumArray(Side, EnumArray(Kind, u32)).filled(.filled(0));
    n[.black][.fun] += 5;
    n[.black][.fun] *= 2;
    n[.white][.food] = 1;
    const side = Side.black;
    try #expect(n[side][.fun] == 10 and n[.black][.food] == 0 and n[.white].items[0] == 1);
    var sum: u32 = 0;
    for k in enum_values(Kind) { sum += n[.black][k] + n[.white][k]; }
    try #expect(sum == 11);
    const was = n;
    n[.white][.home] = 7;
    try #expect(was != n and was[.black] == n[.black]);
    const worth = comptime EnumArray(Kind, i32).init(.{ .home = 320, .food = 100, .fun = 500 });
    try #expect(worth[.home] == 320 and worth.items[0] == 100);
    var seen: i32 = 0;
    for k, x in worth { seen = seen * 10 + k as i32 + x; }
    try #expect(seen == ((3 + 100) * 10 + 1 + 320) * 10 + 9 + 500);
}

test "enum_values：全部成员，按声明的顺序；是运行时的普通切片" {
    const Kind = enum(u8) { food = 3, home = 1, fun = 9 };
    try #expect(enum_values(Kind).len == 3);
    var sum: u32 = 0;
    for k, i in enum_values(Kind), [0..) { sum += (k as u32) * (i as u32 + 1); }
    try #expect(sum == 3 + 2 + 27);
}

test "EnumSet：值不挨着的也行；加、去、并、交、子集；按声明的次序给" {
    const Day = enum { mon, tue, wed };
    const Code = enum(i32) { ok = 200, moved = 301, gone = 410, bad = -1 };
    var d = EnumSet(Day).of(&.{ .wed, .mon });
    try #expect(d.contains(.mon) and !d.contains(.tue) and d.count() == 2 and #size_of(EnumSet(Day)) == 1);
    d = d.with(.mon, false).with(.tue, true);
    try #expect(d == EnumSet(Day).of(&.{ .tue, .wed }) and d ⊆ EnumSet(Day).all() and !(EnumSet(Day).all() ⊆ d));
    const c = EnumSet(Code).of(&.{ .bad, .moved });
    var it = (c | EnumSet(Code).of(&.{ .ok })).iter();
    try #expect(it.next().! == .ok and it.next().! == .moved and it.next().! == .bad and it.next() == null);
    try #expect((c & EnumSet(Code).of(&.{ .gone })).is_empty());
}

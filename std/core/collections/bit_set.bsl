//*
位集合（docs/std.md 第 1、5 节）：n 位，每位一个 bool，按 u64 一组存；count 用 #pop_count，遍历设了的位用 #ctz。
全 0（.{}）是 0 位的；resize 改位数（新加的位是 0）。要分配的方法收分配器。只给一个线程用。

    var seen = try BitSet.init(a, 1000);
    // 用完后调用 seen.deinit(a)，提前返回也要释放。
    seen.set(42);
    if (seen.is_set(42)) …
    var it = seen.iter();
    while (it.next()) |i| …
*//

import std.core.mem;
import builtin;

pub const BitSet = struct {
    words: []u64 = &.{},
    bits: usize = 0,

    // n 位，全是 0
    pub fn init(a: mem.Allocator, n: usize) mem.Error!BitSet {
        var s: BitSet = .{};
        s.resize(a, n) catch |err| return err;
        return s;
    }

    pub fn deinit(self: *BitSet, a: mem.Allocator) void {
        mem.free(a, self.words);
        self.* = .{};
    }

    // 改成 n 位：多出来的是 0，少了就去掉后面的
    pub fn resize(self: *BitSet, a: mem.Allocator, n: usize) mem.Error!void {
        const want = n.div_ceil(64);
        if (want != self.words.len) {
            const old = self.words.len;
            self.words = mem.realloc(a, self.words, want) catch |err| return err;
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

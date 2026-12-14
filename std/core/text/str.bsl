//*
字符串的操作（std.md 第 5 节）：std 给内建类型挂的方法（用户 2026-12-11 定）——在 []const u8 上写 s.trim()、s.split(",")，
函数就是这里的（第一个参数是接收者）；方法只来自 std 固定的模块（字节的切片先找这里、再找 std.core.slice），用户不能往里加。
按字节算（下标、长度都是字节，UTF-8 的多字节字符照样能整个找、整个切）；按码点、字素、大小写折叠的在 std.core.text。

    const name = line.trim();
    if (name.starts_with("#")) continue;
    var it = row.split(",");                     // 分隔符是一段（可以是一个字符）：s.split(", ")
    while (it.next()) |field| …
    var ls = text.lines();                       // \n 或者 \r\n 分行，不带换行符
    while (ls.next()) |l| …
    const at = s.index_of("==") orelse return error.syntax;   // 找一个字节写 s.index_of_byte('=')
    if (s.split_once("=")) |kv| use(kv.head, kv.tail);
    const up = try s.to_upper_ascii(a);          // 要分配的收分配器
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.text.regex;
import std.core.collections.slice;

// 去掉两头的 ASCII 空白
pub fn trim(s: []const u8) []const u8 {
    return trim_end(trim_start(s));
}

pub fn trim_start(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and ascii.is_space(s[i])) i += 1;
    return s[i..];
}

pub fn trim_end(s: []const u8) []const u8 {
    var n = s.len;
    while (n > 0 and ascii.is_space(s[n - 1])) n -= 1;
    return s[0..n];
}

// 去掉两头属于 chars 的字节
pub fn trim_chars(s: []const u8, chars: []const u8) []const u8 {
    var lo: usize = 0;
    var hi = s.len;
    while (lo < hi and index_of_byte(chars, s[lo]) != null) lo += 1;
    while (hi > lo and index_of_byte(chars, s[hi - 1]) != null) hi -= 1;
    return s[lo..hi];
}

pub fn starts_with(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and s[0..prefix.len] == prefix;
}

pub fn ends_with(s: []const u8, suffix: []const u8) bool {
    return s.len >= suffix.len and s[s.len - suffix.len ..] == suffix;
}

// 以 prefix 开头时去掉它；不是的给 null
pub fn strip_prefix(s: []const u8, prefix: []const u8) ?[]const u8 {
    return if (starts_with(s, prefix)) s[prefix.len..] else null;
}

pub fn strip_suffix(s: []const u8, suffix: []const u8) ?[]const u8 {
    return if (ends_with(s, suffix)) s[0 .. s.len - suffix.len] else null;
}

// 第一次出现的位置（空的一段在 0）：先找第一个字节再比整段
pub fn index_of(s: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > s.len) return null;
    const last = s.len - needle.len;
    var i: usize = 0;
    while (i <= last) {
        i += index_of_byte(s[i .. last + 1], needle[0]) orelse return null;
        if (s[i .. i + needle.len] == needle) return i;
        i += 1;
    }
    return null;
}

// 一个字节第一次出现的位置（字符字面量 '=' 是没定类型的整数，单独一个函数：同 Go 的 IndexByte）
// 按向量比（std.core.collections.slice 的 index_of）。写全名：字节切片的方法先找这个模块（s.index_of 是找一段），会找到别的函数
@allow(.style)
pub fn index_of_byte(s: []const u8, c: u8) ?usize {
    return slice.index_of(s, c);
}

// 最后一次出现的位置
pub fn last_index_of(s: []const u8, needle: []const u8) ?usize {
    if (needle.len > s.len) return null;
    var i = s.len - needle.len + 1;
    while (i > 0) {
        i -= 1;
        if (s[i .. i + needle.len] == needle) return i;
    }
    return null;
}

// 正则（std.core.text.regex 编好的）：整个 s 都匹配吗、s 里有没有匹配、第一个匹配在哪——同 re.matches(s) / re.is_match(s) / re.find(s)，
// 写成字符串的方法（2026-12-13 方法写法盘点时加的）
pub fn matches(s: []const u8, re: *regex.Regex) bool {
    return re.matches(s);
}

pub fn has_match(s: []const u8, re: *regex.Regex) bool {
    return re.is_match(s);
}

pub fn find(s: []const u8, re: *regex.Regex) ?regex.Match {
    return re.find(s);
}

pub fn contains(s: []const u8, needle: []const u8) bool {
    return index_of(s, needle) != null;
}

// 有没有 w 这个完整的词：前后不连着名字里的字（字母、数字、_、非 ASCII 的字节）。"a d64 b".contains_word("d64") 是真，"d640" 里没有
pub fn contains_word(s: []const u8, w: []const u8) bool {
    if (w.len == 0) return false;
    var from: usize = 0;
    while (index_of(s[from..], w)) |k| {
        const at = from + k;
        const end = at + w.len;
        if ((at == 0 or !word_byte(s[at - 1])) and (end == s.len or !word_byte(s[end]))) return true;
        from = at + 1;
    }
    return false;
}

fn word_byte(c: u8) bool {
    return ascii.is_ident(c) or c >= 0x80;
}

// 出现了几次（不重叠地数；空的一段不数）
pub fn count(s: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    if (needle.len == 0) return 0;
    var rest = s;
    while (index_of(rest, needle)) |at| {
        n += 1;
        rest = rest[at + needle.len ..];
    }
    return n;
}

// 按分隔符切开（split 返回的）：每次 next 给一段，分隔符不算在里面；连着两个分隔符中间是空的一段，开头、结尾的也是
pub const Split = struct {
    rest: ?[]const u8,
    sep: []const u8,

    pub fn next(self: *Split) ?[]const u8 {
        const s = self.rest orelse return null;
        if (index_of(s, self.sep)) |i| {
            self.rest = s[i + self.sep.len ..];
            return s[0..i];
        }
        self.rest = null;
        return s;
    }

    // 还没切的部分（next 给了 null 以后是 null）
    pub fn remaining(self: *const Split) ?[]const u8 {
        return self.rest;
    }
};

// 分隔符不能是空的
pub fn split(s: []const u8, sep: []const u8) Split {
    if (sep.len == 0) #panic("str.split: the separator is empty");
    return .{ .rest = s, .sep };
}

// 一行行（lines 返回的）：\n 或者 \r\n 结尾，给的行不带换行符；最后一行没有换行符也给，结尾的换行符后面不再给空行
pub const Lines = struct {
    rest: []const u8,

    pub fn next(self: *Lines) ?[]const u8 {
        if (self.rest.len == 0) return null;
        const s = self.rest;
        if (index_of_byte(s, '\n')) |i| {
            self.rest = s[i + 1 ..];
            return if (i > 0 and s[i - 1] == '\r') s[0 .. i - 1] else s[0..i];
        }
        self.rest = "";
        return s;
    }
};

pub fn lines(s: []const u8) Lines {
    return .{ .rest = s };
}

// 第一个分隔符前后的两段（split_once 返回的）
pub const Pair = struct { head: []const u8, tail: []const u8 };

// 在第一个分隔符处切成两段；没有分隔符给 null
pub fn split_once(s: []const u8, sep: []const u8) ?Pair {
    const at = index_of(s, sep) orelse return null;
    return .{ .head = s[0..at], .tail = s[at + sep.len ..] };
}

// ASCII 的字母换成小写 / 大写（别的字节原样；完整的大小写映射在 std.core.text）；结果从 a 分配
pub fn to_lower_ascii(s: []const u8, a: mem.Allocator) mem.Error![]u8 {
    const out = try mem.alloc(a, u8, s.len);
    for (s, 0..) |c, i| out[i] = if (c >= 'A' and c <= 'Z') c + 32 else c;
    return out;
}

pub fn to_upper_ascii(s: []const u8, a: mem.Allocator) mem.Error![]u8 {
    const out = try mem.alloc(a, u8, s.len);
    for (s, 0..) |c, i| out[i] = if (c >= 'a' and c <= 'z') c - 32 else c;
    return out;
}

// 把每一处 old 换成 new（不重叠，从左往右）；old 不能是空的；结果从 a 分配
pub fn replace(s: []const u8, a: mem.Allocator, old: []const u8, new: []const u8) mem.Error![]u8 {
    if (old.len == 0) #panic("str.replace: the text to replace is empty");
    const n = count(s, old);
    const out = try mem.alloc(a, u8, s.len - n * old.len + n * new.len);
    var from: usize = 0;
    var to: usize = 0;
    while (index_of(s[from..], old)) |at| {
        mem.copy(out[to .. to + at], s[from .. from + at]);
        to += at;
        mem.copy(out[to .. to + new.len], new);
        to += new.len;
        from += at + old.len;
    }
    mem.copy(out[to..], s[from..]);
    return out;
}

// 重复 n 次；结果从 a 分配
pub fn repeat(s: []const u8, a: mem.Allocator, n: usize) mem.Error![]u8 {
    const out = try mem.alloc(a, u8, s.len * n);
    for (0..n) |i| mem.copy(out[i * s.len .. (i + 1) * s.len], s);
    return out;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "去空白、前后缀" {
    try #expect(trim("  a b \r\n") == "a b");
    try #expect(trim_start("\t x ") == "x ");
    try #expect(trim_end(" x \n") == " x");
    try #expect(trim_chars("--x--", "-") == "x");
    try #expect(starts_with("hello", "he") and !starts_with("he", "hello"));
    try #expect(ends_with("hello", "lo"));
    try #expect(strip_prefix("v1.2", "v").? == "1.2" and strip_prefix("1.2", "v") == null);
    try #expect(strip_suffix("a.bsl", ".bsl").? == "a");
}

test "找：一个字节、一段、从后面找、数" {
    try #expect(index_of_byte("a=b=c", '=').? == 1);
    try #expect(index_of("a==b", "==").? == 1);
    try #expect(last_index_of("a=b=c", "=").? == 3);
    try #expect(last_index_of("ab ab", "ab").? == 3);
    try #expect(index_of_byte("abc", 'x') == null and !contains("abc", "cd") and contains("abc", "bc"));
    try #expect(count("a,b,,c", ",") == 3 and count("aaaa", "aa") == 2);
    try #expect(index_of("GET / HTTP/1.1\r\n\r\nbody", "\r\n\r\n").? == 14 and index_of("aaab", "ab").? == 2);
    try #expect(index_of("abc", "").? == 0 and index_of("abc", "abcd") == null and index_of("abc", "x") == null);
    try #expect(trim_chars("  x y \t", " \t") == "x y" and trim_chars(" \t ", " \t") == "");
    try #expect(starts_with("Content-Length", "Content") and !starts_with("Con", "Content"));
    try #expect(ends_with("a.tar.gz", ".gz") and !ends_with("gz", ".gz"));
}

test "切开：按分隔符、行、切一次" {
    var it = split("a,,b,", ",");
    try #expect(it.next().? == "a");
    try #expect(it.next().? == "");
    try #expect(it.next().? == "b");
    try #expect(it.next().? == "");
    try #expect(it.next() == null);
    var it2 = split("x, y, z", ", ");
    try #expect(it2.next().? == "x" and it2.next().? == "y" and it2.next().? == "z" and it2.next() == null);
    var ls = lines("one\r\ntwo\n\nthree");
    try #expect(ls.next().? == "one" and ls.next().? == "two" and ls.next().? == "" and ls.next().? == "three" and ls.next() == null);
    var ls2 = lines("a\n");
    try #expect(ls2.next().? == "a" and ls2.next() == null);
    const kv = split_once("k=v=w", "=").?;
    try #expect(kv.head == "k" and kv.tail == "v=w");
    try #expect(split_once("kv", "=") == null);
}

test "要分配的：大小写、替换、重复、接起来" {
    const a = testing.allocator();
    const up = try to_upper_ascii("abc 中", a);
    defer mem.free(a, up);
    try #expect(up == "ABC 中");
    const low = try to_lower_ascii("ABC", a);
    defer mem.free(a, low);
    try #expect(low == "abc");
    const r = try replace("a-b-c", a, "-", "--");
    defer mem.free(a, r);
    try #expect(r == "a--b--c");
    const rep = try repeat("ab", a, 3);
    defer mem.free(a, rep);
    try #expect(rep == "ababab");
    const parts = [_][]const u8{ "x", "y", "z" };
    const j = try (&parts).join(a, ", ");
    defer mem.free(a, j);
    try #expect(j == "x, y, z");
}

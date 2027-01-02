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
    const at = s.index_of("==") ?? return error.syntax;   // 找一个字节写 s.index_of_byte('=')
    if (s.split_once("=")) |kv| use(kv.head, kv.tail);
    const up = s.to_upper_ascii(a);          // 要分配的收分配器
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.text.regex;
import std.core.collections.slice;
import std.core.collections.list.{RawList};

/// 去掉两头的空白；给了 chars 是去掉两头属于 chars 的字节："/a/b/".trim("/") 是 "a/b"
@also_called("trim_chars", "trim_matches", "trim_space", "trim_whitespace")
pub fn trim(s: []const u8, chars: ?[]const u8 = null) []const u8 {
    return trim_end(trim_start(s, chars), chars);
}

/// 同 trim，只去开头的
pub fn trim_start(s: []const u8, chars: ?[]const u8 = null) []const u8 {
    var i: usize = 0;
    while (i < s.len and trims(s[i], chars)) i += 1;
    return s[i..];
}

/// 同 trim，只去末尾的："\r\n"、最后的 "/" 这些
pub fn trim_end(s: []const u8, chars: ?[]const u8 = null) []const u8 {
    var n = s.len;
    while (n > 0 and trims(s[n - 1], chars)) n -= 1;
    return s[0..n];
}

fn trims(c: u8, chars: ?[]const u8) bool {
    return if (chars) |x| index_of_byte(x, c) != null else ascii.is_space(c);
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

// 找一段时一次筛几个开始的位置：目标的向量宽度（SSE / NEON 16、AVX2 32、AVX-512 64）；没有 SIMD 的目标一个个看
const scan: usize = if (#lanes(u8) > 16) #lanes(u8) else 16;
const ScanV = #Vector(scan, u8);
const scan_on = #lanes(u8) >= 16;

// 第一次出现的位置（空的一段在 0）。一次筛 scan 个开始的位置：第一个字节和最后一个字节都对上的才比中间
// （W. Muła 的 SIMD 子串查找；只看首字节时 "the" 这种常见的开头几乎处处要比）。2026-12-14 量的（x86-64-v3，
// 1 MiB 的英文里找末尾的 11 个字节）：只看首字节 1.50 ms，首尾一起筛 62 µs
@also_called("index")
pub fn index_of(s: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > s.len) return null;
    if (needle.len == 1) return index_of_byte(s, needle[0]);
    const last = s.len - needle.len; // 最后一个能开始的位置
    const k = needle.len - 1;
    var i: usize = 0;
    if (scan_on) {
        const head = #splat(ScanV, needle[0]);
        const tail = #splat(ScanV, needle[k]);
        while (i + scan - 1 <= last) : (i += scan) { // 开始的位置 i .. i + scan - 1 都能开始（末字节读到 i + k + scan - 1 < s.len）
            var m = #bitmask((#load(ScanV, s[i..].ptr) == head) & (#load(ScanV, s[i + k ..].ptr) == tail)) as u64;
            while (m != 0) {
                const j = i + #ctz(m);
                if (s[j .. j + needle.len] == needle) return j;
                m &= m - 1;
            }
        }
    }
    while (i <= last) : (i += 1) {
        if (s[i] == needle[0] and s[i + k] == needle[k] and s[i .. i + needle.len] == needle) return i;
    }
    return null;
}

// 一个字节第一次出现的位置（字符字面量 '=' 是没定类型的整数，单独一个函数：同 Go 的 IndexByte）
// 按向量比（std.core.collections.slice 的 index_of）。写全名：字节切片的方法先找这个模块（s.index_of 是找一段），会找到别的函数
@allow(.style)
@also_called("index_of_scalar", "index_of_char", "find_byte", "find_char", "strchr", "memchr", "index_byte")
pub fn index_of_byte(s: []const u8, c: u8) ?usize {
    return slice.index_of(s, c);
}

/// set 里随便哪一个字节最早在哪：line.index_of_any(" \t")；没有是 null
@also_called("find_any", "index_any", "find_first_of", "strpbrk", "index_of_first")
pub fn index_of_any(s: []const u8, set: []const u8) ?usize {
    for c, i in s, [0..) { if (set.index_of_byte(c) != null) return i; }
    return null;
}

/// set 里随便哪一个字节最后在哪：path.last_index_of_any("/\\")；没有是 null
@also_called("rfind_any", "last_index_any", "find_last_of", "index_of_last")
pub fn last_index_of_any(s: []const u8, set: []const u8) ?usize {
    for c, i in s.reversed(), [0..) { if (set.index_of_byte(c) != null) return s.len - 1 - i; }
    return null;
}

// from 那一行的结尾：from 起第一个换行符的位置，没有是 s.len（按向量找；扫注释、按行切用）
pub fn line_end(s: []const u8, from: usize) usize {
    return from + (index_of_byte(s[from..], '\n') ?? s.len - from);
}

/// 从第 from 个字节起找，给的还是在整个 s 里的位置；from 过了末尾是 null
@also_called("index_of_pos", "find_from", "index_of_after", "indexOfPos")
pub fn index_of_from(s: []const u8, needle: []const u8, from: usize) ?usize {
    if (from > s.len) return null;
    return from + (index_of(s[from..], needle) ?? return null);
}

// 最后一次出现的位置（空的一段在 s.len）：同 index_of 首尾一起筛，从后往前一次看 scan 个开始的位置
pub fn last_index_of(s: []const u8, needle: []const u8) ?usize {
    if (needle.len > s.len) return null;
    if (needle.len == 0) return s.len;
    const k = needle.len - 1;
    var end = s.len - needle.len + 1; // 还没看的开始位置是 0 .. end
    if (scan_on) {
        const head = #splat(ScanV, needle[0]);
        const tail = #splat(ScanV, needle[k]);
        while (end >= scan) {
            const i = end - scan;
            var m = #bitmask((#load(ScanV, s[i..].ptr) == head) & (#load(ScanV, s[i + k ..].ptr) == tail)) as u64;
            while (m != 0) {
                const top = 63 - #clz(m); // 最靠后的候选
                const j = i + top;
                if (s[j .. j + needle.len] == needle) return j;
                m ^= (1 as u64) << top;
            }
            end = i;
        }
    }
    while (end > 0) {
        end -= 1;
        if (s[end] == needle[0] and s[end + k] == needle[k] and s[end .. end + needle.len] == needle) return end;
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

/// 有没有这个字节：methods.contains_byte(0)、line.contains_byte(',')；一段字用 contains
@also_called("contains_char", "contains_scalar", "has_byte", "has_char", "includes_byte")
pub fn contains_byte(s: []const u8, c: u8) bool {
    return index_of_byte(s, c) != null;
}

/// 全是 ASCII（没有一个字节在 0x80 以上）
@also_called("all_ascii")
pub fn is_ascii(s: []const u8) bool {
    var i: usize = 0;
    while (i + 8 <= s.len) : (i += 8) { if (mem.int_at(u64, s, i, .little) & 0x8080_8080_8080_8080 != 0) return false; }
    while (i < s.len) : (i += 1) { if (s[i] >= 0x80) return false; }
    return true;
}

/// 两段字一不一样，英文字母不分大小写（别的照原样比；各种语言的大小写折叠在 std.core.text.case）
@also_called(
    "equals_ignore_case", "eq_ignore_case", "eq_ignore_ascii_case", "is_equal_ignore_case", "equal_fold", "eql_fold",
    "casecmp"
)
pub fn eql_ignore_case(s: []const u8, other: []const u8) bool {
    return ascii.eql_ignore_case(s, other);
}

/// 同 starts_with，英文字母不分大小写：协议里的命令、头（"Bearer "、"MAIL FROM:"）
@also_called("istarts_with", "starts_with_fold", "has_prefix_fold")
pub fn starts_with_ignore_case(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and ascii.eql_ignore_case(s[0..prefix.len], prefix);
}

/// 同 ends_with，英文字母不分大小写：文件的后缀
@also_called("iends_with", "ends_with_fold", "has_suffix_fold")
pub fn ends_with_ignore_case(s: []const u8, suffix: []const u8) bool {
    return s.len >= suffix.len and ascii.eql_ignore_case(s[s.len - suffix.len ..], suffix);
}

/// 同 strip_prefix，英文字母不分大小写；不以它开头的给 null
@also_called("strip_prefix_fold", "cut_prefix_ignore_case")
pub fn strip_prefix_ignore_case(s: []const u8, prefix: []const u8) ?[]const u8 {
    return if (starts_with_ignore_case(s, prefix)) s[prefix.len..] else null;
}

/// 同 contains，英文字母不分大小写：搜索框里打的字
@also_called("icontains", "contains_ignoring_case", "localized_case_insensitive_contains")
pub fn contains_ignore_case(s: []const u8, needle: []const u8) bool {
    return index_of_ignore_case(s, needle) != null;
}

/// 同 index_of，英文字母不分大小写
@also_called("ifind", "stristr", "find_ignore_case")
pub fn index_of_ignore_case(s: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > s.len) return null;
    const last = s.len - needle.len;
    const k = needle.len - 1;
    var i: usize = 0;
    if (scan_on) { // 首尾两个字节一起筛：字母先都变成小写（大小写差的那一位补上）再比
        const head_bit = #splat(ScanV, case_bit(needle[0]));
        const tail_bit = #splat(ScanV, case_bit(needle[k]));
        const head = #splat(ScanV, needle[0] | case_bit(needle[0]));
        const tail = #splat(ScanV, needle[k] | case_bit(needle[k]));
        while (i + scan - 1 <= last) : (i += scan) {
            const front = (#load(ScanV, s[i..].ptr) | head_bit) == head;
            const back = (#load(ScanV, s[i + k ..].ptr) | tail_bit) == tail;
            var m = #bitmask(front & back) as u64;
            while (m != 0) {
                const j = i + #ctz(m);
                if (ascii.eql_ignore_case(s[j .. j + needle.len], needle)) return j;
                m &= m - 1;
            }
        }
    }
    while (i <= last) : (i += 1) { if (ascii.eql_ignore_case(s[i .. i + needle.len], needle)) return i; }
    return null;
}

// 英文字母大小写差的那一位；别的字节没有大小写，是 0
fn case_bit(c: u8) u8 {
    return if (ascii.is_alpha(c)) 0x20 else 0;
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
        const s = self.rest ?? return null;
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

    /// 剩下的都收成一列，从 a 分配（每段还指着原来的字）
    @also_called("collect", "to_list", "to_vec", "to_array", "to_owned_slice", "all")
    pub fn to_slice(self: Split, a: mem.Allocator) [][]const u8 {
        return gather(self, a);
    }
};

fn gather(it0: $I, a: mem.Allocator) [][]const u8 {
    var out: RawList([]const u8) = .{};
    var it = it0;
    while (it.next()) |x| out.push(a, x);
    return out.to_owned_slice(a);
}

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

    /// 剩下的都收成一列，从 a 分配（每段还指着原来的字）
    @also_called("collect", "to_list", "to_vec", "to_array", "to_owned_slice", "all")
    pub fn to_slice(self: Lines, a: mem.Allocator) [][]const u8 {
        return gather(self, a);
    }
};

@also_called("split_lines", "splitlines")
pub fn lines(s: []const u8) Lines {
    return .{ .rest = s };
}

// 一个个词（split_whitespace 返回的）：空白（空格、制表符、换行）隔开的，连着几个空白算一个，开头结尾的不出空的一段
pub const SplitWhitespace = struct {
    rest: []const u8,

    pub fn next(self: *SplitWhitespace) ?[]const u8 {
        var from: usize = 0;
        while (from < self.rest.len and ascii.is_space(self.rest[from])) from += 1;
        if (from == self.rest.len) { self.rest = ""; return null; }
        var to = from;
        while (to < self.rest.len and !ascii.is_space(self.rest[to])) to += 1;
        const word = self.rest[from..to];
        self.rest = self.rest[to..];
        return word;
    }

    /// 剩下的都收成一列，从 a 分配（每段还指着原来的字）
    @also_called("collect", "to_list", "to_vec", "to_array", "to_owned_slice", "all")
    pub fn to_slice(self: SplitWhitespace, a: mem.Allocator) [][]const u8 {
        return gather(self, a);
    }
};

/// 按空白切成一个个词（只认 ASCII 的空白；按 Unicode 的规则分词是 text.words）
@also_called("words", "fields", "split_words", "split_ascii_whitespace", "tokens")
pub fn split_whitespace(s: []const u8) SplitWhitespace {
    return .{ .rest = s };
}

// 一组字节里的任何一个都算分隔符（split_any 返回的）
pub const SplitAny = struct {
    rest: ?[]const u8,
    set: []const u8,

    pub fn next(self: *SplitAny) ?[]const u8 {
        const s = self.rest ?? return null;
        for c, i in s, [0..) {
            if (index_of_byte(self.set, c) == null) continue;
            self.rest = s[i + 1 ..];
            return s[0..i];
        }
        self.rest = null;
        return s;
    }

    /// 剩下的都收成一列，从 a 分配（每段还指着原来的字）
    @also_called("collect", "to_list", "to_vec", "to_array", "to_owned_slice", "all")
    pub fn to_slice(self: SplitAny, a: mem.Allocator) [][]const u8 {
        return gather(self, a);
    }
};

/// 遇到 set 里的哪个字节都切开："a, b".split_any(", ") 是 "a"、""、"b"。挨着的分隔符中间是空的一段，不要的跳过：if (w.len == 0) continue
@also_called("tokenize_any", "tokenize", "split_set", "splitAny", "split_chars")
pub fn split_any(s: []const u8, set: []const u8) SplitAny {
    return .{ .rest = s, .set };
}

// 第一个分隔符前后的两段（split_once 返回的）
pub const Pair = struct { head: []const u8, tail: []const u8 };

// 在第一个分隔符处切成两段；没有分隔符给 null
@also_called("partition", "cut", "splitn")
pub fn split_once(s: []const u8, sep: []const u8) ?Pair {
    const at = index_of(s, sep) ?? return null;
    return .{ .head = s[0..at], .tail = s[at + sep.len ..] };
}

/// 第一个 sep 前面的那段，没有 sep 就是整个 s：去掉行尾的注释 `line.before("#").trim()`、去掉 URL 的参数 `url.before("?")`
@also_called("substring_before", "up_to", "until", "take_until", "before_first")
pub fn before(s: []const u8, sep: []const u8) []const u8 {
    return s[0 .. index_of(s, sep) ?? s.len];
}

/// 第一个 sep 后面的那段，没有 sep 是空的（before 是前面那段）：网址里问号后面的 `url.after("?")`
@also_called("substring_after", "after_first", "skip_until")
pub fn after(s: []const u8, sep: []const u8) []const u8 {
    const at = index_of(s, sep) ?? return s[s.len..];
    return s[at + sep.len ..];
}

/// 最后一段：最后一个 sep 后面的，没有 sep 就是整个 s（"assets:bank:cny" 按 ":" 是 "cny"，"cash" 是 "cash"）
@also_called("substring_after_last", "last_part", "last_segment")
pub fn after_last(s: []const u8, sep: []const u8) []const u8 {
    const at = last_index_of(s, sep) ?? return s;
    return s[at + sep.len ..];
}

/// 去掉最后一段：最后一个 sep 前面的，没有 sep 是空的（和 after_last 合起来是整个 s）
@also_called("substring_before_last", "without_last")
pub fn before_last(s: []const u8, sep: []const u8) []const u8 {
    return s[0 .. last_index_of(s, sep) ?? 0];
}

// 同 split_once，在最后一个分隔符处切："a/b/c" → "a/b" 和 "c"
@also_called("rsplit_once", "rpartition", "rsplit", "rsplitn", "split_once_last", "split_last_once", "cut_last")
pub fn split_last(s: []const u8, sep: []const u8) ?Pair {
    const at = last_index_of(s, sep) ?? return null;
    return .{ .head = s[0..at], .tail = s[at + sep.len ..] };
}

// ASCII 的字母换成小写 / 大写（别的字节原样；完整的大小写映射在 std.core.text）；结果从 a 分配
pub fn to_lower_ascii(s: []const u8, a: mem.Allocator) []u8 {
    const out = mem.alloc(a, u8, s.len);
    for c, i in s, [0..) { out[i] = if (c >= 'A' and c <= 'Z') c + 32 else c; }
    return out;
}

pub fn to_upper_ascii(s: []const u8, a: mem.Allocator) []u8 {
    const out = mem.alloc(a, u8, s.len);
    for c, i in s, [0..) { out[i] = if (c >= 'a' and c <= 'z') c - 32 else c; }
    return out;
}

// 把每一处 old 换成 new（不重叠，从左往右）；old 不能是空的；结果从 a 分配
pub fn replace(s: []const u8, a: mem.Allocator, old: []const u8, new: []const u8) []u8 {
    if (old.len == 0) #panic("str.replace: the text to replace is empty");
    const n = count(s, old);
    const out = mem.alloc(a, u8, s.len - n * old.len + n * new.len);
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
pub fn repeat(s: []const u8, a: mem.Allocator, n: usize) []u8 {
    const out = mem.alloc(a, u8, s.len * n);
    for i in [0..n) { mem.copy(out[i * s.len .. (i + 1) * s.len], s); }
    return out;
}

// ---------------------------------------------------------------- 测试

/// 按字节的字典序比：s 在前给 -1、一样给 0、在后给 1（UTF-8 的字节序就是码点的先后；同 C 的 strcmp 的符号）
@also_called("order", "cmp", "compare_to", "strcmp", "locale_compare", "three_way")
pub fn compare(s: []const u8, other: []const u8) i32 { return mem.compare(s, other); }

/// 同 compare，英文字母不分大小写（只差大小写的算一样，给 0）：文件名、程序名排给人看
@also_called("strcasecmp", "stricmp", "compare_to_ignore_case", "case_insensitive_compare", "order_ignore_case")
pub fn compare_ignore_case(s: []const u8, other: []const u8) i32 {
    for i in [0..#min(s.len, other.len)) {
        const x = ascii.to_lower(s[i]);
        const y = ascii.to_lower(other[i]);
        if (x != y) return if (x < y) -1 else 1;
    }
    if (s.len == other.len) return 0;
    return if (s.len < other.len) -1 else 1;
}

/// 按人看的先后比：连着的数字当一个数（图2 在图10 前面），别的照字节，同 compare 给 -1、0、1。只差前面补的 0 时（01 和 1）照字节，
/// 所以完全一样才是 0：files.sort_by(|x, y| => x.compare_natural(y.*) < 0)
@also_called("natural_compare", "natsort", "strnatcmp", "alphanum", "natural_order", "natural_cmp", "natural_less")
pub fn compare_natural(s: []const u8, other: []const u8) i32 {
    var i: usize = 0;
    var j: usize = 0;
    while (i < s.len and j < other.len) {
        if (ascii.is_digit(s[i]) and ascii.is_digit(other[j])) {
            const x = whole_number(s, &i);
            const y = whole_number(other, &j);
            if (x.len != y.len) return if (x.len < y.len) -1 else 1; // 去掉了前面的 0：位数多的大
            const c = x.compare(y);
            if (c != 0) return c;
            continue;
        }
        if (s[i] != other[j]) return if (s[i] < other[j]) -1 else 1;
        i += 1;
        j += 1;
    }
    if (i < s.len or j < other.len) return if (i == s.len) -1 else 1;
    return s.compare(other);
}

// 从 at 起的一串数字，不带前面的 0；at 挪到它后面
fn whole_number(s: []const u8, at: *usize) []const u8 {
    var from = at.*;
    while (from < s.len and s[from] == '0') from += 1;
    var to = from;
    while (to < s.len and ascii.is_digit(s[to])) to += 1;
    at.* = to;
    return s[from..to];
}

/// 拷一份（从 a 分配）：拿着驱动、缓冲给的借用的文本，要留到以后用时
pub fn dupe(s: []const u8, a: mem.Allocator) []u8 {
    return mem.dupe(a, u8, s);
}

/// 前面补 fill，补到 width 个码点（够长的原样，不截断；同 JavaScript 的 padStart）；结果从 a 分配
pub fn pad_start(s: []const u8, a: mem.Allocator, width: usize, fill: u8) []u8 {
    return pad(s, a, width, fill, true);
}

/// 后面补 fill，补到 width 个码点（同 padEnd）；结果从 a 分配
pub fn pad_end(s: []const u8, a: mem.Allocator, width: usize, fill: u8) []u8 {
    return pad(s, a, width, fill, false);
}

fn pad(s: []const u8, a: mem.Allocator, width: usize, fill: u8, front: bool) []u8 {
    var n: usize = 0; // 码点数：不是 10xxxxxx 的字节各算一个
    for c in s {
        if ((c & 0xC0) != 0x80) n += 1;
    }
    const extra = if (width > n) width - n else 0;
    const out = mem.alloc(a, u8, s.len + extra);
    const at = if (front) extra else 0;
    for i in [0..extra) {
        out[if (front) i else s.len + i] = fill;
    }
    for c, i in s, [0..) {
        out[at + i] = c;
    }
    return out;
}

import std.core.testing;

test "去空白、前后缀" {
    try #expect("MAIL from:<a>".starts_with_ignore_case("mail FROM:") and !"MA".starts_with_ignore_case("mail"));
    try #expect("a.JPG".ends_with_ignore_case(".jpg") and !".jp".ends_with_ignore_case(".jpg"));
    try #expect("bearer x".strip_prefix_ignore_case("Bearer ").! == "x"
        and "basic x".strip_prefix_ignore_case("Bearer ") == null);
    try #expect("a/b\\c".last_index_of_any("/\\") == 3
        and "abc".last_index_of_any("/") == null
        and "/".last_index_of_any("/") == 0);
    try #expect(trim("  a b \r\n") == "a b");
    try #expect(trim_start("\t x ") == "x ");
    try #expect(trim_end(" x \n") == " x");
    try #expect(trim("--x--", "-") == "x" and trim_start("--x--", "-") == "x--" and trim_end("a/b//", "/") == "a/b");
    try #expect(starts_with("hello", "he") and !starts_with("he", "hello"));
    try #expect(ends_with("hello", "lo"));
    try #expect(strip_prefix("v1.2", "v").! == "1.2" and strip_prefix("1.2", "v") == null);
    try #expect(strip_suffix("a.bsl", ".bsl").! == "a");
}

test "找：一个字节、一段、从后面找、数" {
    try #expect(index_of_byte("a=b=c", '=').! == 1);
    try #expect(index_of("a==b", "==").! == 1);
    try #expect(last_index_of("a=b=c", "=").! == 3);
    try #expect(last_index_of("ab ab", "ab").! == 3);
    try #expect(index_of_byte("abc", 'x') == null and !contains("abc", "cd") and contains("abc", "bc"));
    try #expect(contains_byte("a\x00b", 0) and !contains_byte("ab", ',') and !contains_byte("", 'a'));
    try #expect(count("a,b,,c", ",") == 3 and count("aaaa", "aa") == 2);
    try #expect(index_of("GET / HTTP/1.1\r\n\r\nbody", "\r\n\r\n").! == 14 and index_of("aaab", "ab").! == 2);
    try #expect(index_of("abc", "").! == 0 and index_of("abc", "abcd") == null and index_of("abc", "x") == null);
    try #expect(trim("  x y \t", " \t") == "x y" and trim(" \t ", " \t") == "");
    try #expect(starts_with("Content-Length", "Content") and !starts_with("Con", "Content"));
    try #expect(ends_with("a.tar.gz", ".gz") and !ends_with("gz", ".gz"));
}

// 按向量筛的和逐个位置比的一样：长短跨过几个向量、首尾字节一样的、重叠的、找不到的
test "找一段：按向量筛和逐个比一样" {
    var text: [700]u8 = undefined;
    var x: u32 = 1;
    for *c in &text {
        x = x *% 1103515245 +% 12345;
        c.* = "abcab "[(x >> 16) % 6];
    }
    const needles = [_][]const u8{
        "ab", "aba", "abcab", "a a", "  ", "cabca", "bb bb b", "abcabcabcabcabcabcabcabcabcabcabcabc", "z", "a"
    };
    for nd in needles {
        for n in ([_]usize{ 0, 1, 15, 16, 17, 31, 33, 63, 65, 200, 700 }) {
            const t = text[700 - n ..];
            var first: ?usize = null;
            var last: ?usize = null;
            if (nd.len <= t.len) {
                for i in [0 .. t.len - nd.len + 1) {
                    if (t[i .. i + nd.len] == nd) {
                        if (first == null) first = i;
                        last = i;
                    }
                }
            }
            try #expect((index_of(t, nd) ?? 9999) == (first ?? 9999));
            try #expect((last_index_of(t, nd) ?? 9999) == (last ?? 9999));
        }
    }
    try #expect(last_index_of("abc", "").! == 3);
    // 不分大小写的：和两边都变成小写再找一样
    for *c, i in &text, [0..) { if (i % 3 == 0) c.* = ascii.to_upper(c.*); }
    var low: [700]u8 = undefined;
    for c, i in text, [0..) { low[i] = ascii.to_lower(c); }
    for nd in needles {
        for n in ([_]usize{ 0, 1, 15, 16, 17, 31, 33, 63, 65, 200, 700 }) {
            const found = index_of_ignore_case(text[700 - n ..], nd);
            try #expect((found ?? 9999) == (index_of(low[700 - n ..], nd) ?? 9999));
        }
    }
    try #expect("chrome".compare_ignore_case("Code") < 0 and "Code".compare_ignore_case("CODE") == 0);
    try #expect("a".compare_ignore_case("AB") < 0 and "_b".compare_ignore_case("Ab") < 0);
    try #expect("".is_ascii() and "hello, world".is_ascii() and !"hello, wörld".is_ascii() and !"你".is_ascii());
    try #expect("Connection Reset".contains_ignore_case("RESET") and !"a[b".contains_ignore_case("A{B"));
    try #expect("Größe".index_of_ignore_case("SSE") == null and "ab@x".index_of_ignore_case("`") == null);
    try #expect("Content-Type".eql_ignore_case("content-type"));
    try #expect(line_end("ab\ncd", 0) == 2
        and line_end("ab\ncd", 3) == 5
        and line_end("ab\n", 2) == 2
        and line_end("", 0) == 0);
}

test "切开的收成一列：几种都行，空的一段也在" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const xs = "a,,b".split(",").to_slice(a);
    try #expect(xs.len == 3 and xs[1] == "" and xs[2] == "b" and "".split(",").to_slice(a).len == 1);
    try #expect(" x  y\n".split_whitespace().to_slice(a).len == 2 and "p\r\nq\n".lines().to_slice(a)[1] == "q");
    try #expect("1, 2".split_any(", ").to_slice(a).len == 3);
}

test "切开：按分隔符、行、切一次" {
    var it = split("a,,b,", ",");
    try #expect(it.next().! == "a");
    try #expect(it.next().! == "");
    try #expect(it.next().! == "b");
    try #expect(it.next().! == "");
    try #expect(it.next() == null);
    var it2 = split("x, y, z", ", ");
    try #expect(it2.next().! == "x" and it2.next().! == "y" and it2.next().! == "z" and it2.next() == null);
    var ls = lines("one\r\ntwo\n\nthree");
    try #expect(ls.next().! == "one"
        and ls.next().! == "two"
        and ls.next().! == ""
        and ls.next().! == "three"
        and ls.next() == null);
    var ls2 = lines("a\n");
    try #expect(ls2.next().! == "a" and ls2.next() == null);
    try #expect(before("a = 1  # note # more", "#") == "a = 1  "
        and before("plain", "#") == "plain"
        and before("#", "#") == "");
    try #expect(after_last("a:b:c", ":") == "c" and before_last("a:b:c", ":") == "a:b");
    try #expect(after_last("cash", ":") == "cash" and before_last("cash", ":") == "" and after_last("a:", ":") == "");
    try #expect(after("/orders?page=2&q=a?b", "?") == "page=2&q=a?b"
        and after("/orders", "?") == ""
        and after("a?", "?") == "");
    const kv = split_once("k=v=w", "=").!;
    try #expect(kv.head == "k" and kv.tail == "v=w");
    try #expect(split_once("kv", "=") == null);
}

test "按空白切成词：连着的空白算一个，开头结尾的不出空的一段；全是空白的一个也没有" {
    var it = "  one\ttwo \r\n three ".split_whitespace();
    try #expect(it.next().! == "one" and it.next().! == "two" and it.next().! == "three" and it.next() == null);
    try #expect(it.next() == null);
    var none = " \n ".split_whitespace();
    try #expect(none.next() == null);
}

test "要分配的：大小写、替换、重复、接起来" {
    const a = testing.allocator();
    const up = to_upper_ascii("abc 中", a);
    defer mem.free(a, up);
    try #expect(up == "ABC 中");
    const low = to_lower_ascii("ABC", a);
    defer mem.free(a, low);
    try #expect(low == "abc");
    const r = replace("a-b-c", a, "-", "--");
    defer mem.free(a, r);
    try #expect(r == "a--b--c");
    const rep = repeat("ab", a, 3);
    defer mem.free(a, rep);
    try #expect(rep == "ababab");
    const parts = [_][]const u8{ "x", "y", "z" };
    const j = (&parts).join(a, ", ");
    defer mem.free(a, j);
    try #expect(j == "x, y, z");
}

test "比先后、拷一份、补齐（按码点数）" {
    try #expect("abc".compare("abd") == -1
        and "abd".compare("abc") == 1
        and "ab".compare("abc") == -1
        and "abc".compare("abc") == 0);
    try #expect("中".compare("a") == 1);
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    try #expect("x".dupe(a) == "x");
    try #expect("alice".pad_start(a, 7, '*') == "**alice" and "alice".pad_end(a, 7, '-') == "alice--");
    try #expect("alice".pad_start(a, 3, '*') == "alice" and "中文".pad_start(a, 4, ' ') == "  中文");
}

test "compare_natural：数字当一个数比，前面补 0 的也一样大，很长的数不溢出；完全一样才是 0" {
    var names = [_][]const u8{ "图10", "图2", "图1", "a10b2", "a10b10", "a9", "v1.10.0", "v1.9.3", "图02", "图" };
    names[0..].sort_by(|x, y| => x.compare_natural(y.*) < 0);
    const want = [_][]const u8{ "a9", "a10b2", "a10b10", "v1.9.3", "v1.10.0", "图", "图1", "图02", "图2", "图10" };
    for x, y in names, want { try #expect(x == y); }
    try #expect("x99999999999999999999998".compare_natural("x99999999999999999999999") == -1);
    try #expect("a1".compare_natural("a1") == 0
        and "a01".compare_natural("a1") != 0
        and "0".compare_natural("00") == -1);
}

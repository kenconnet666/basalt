//*
最像的名字：名字拼错时报错里那句“是不是想写 …”（自己写，界限照 rustc 的 find_best_match_for_name、
TypeScript 的 getSpellingSuggestion）。

    var n = text.Nearest.to("widht");
    for f in fields { n.offer(f.name); }
    if (n.found()) |name| { … }          // "width"

怎么算像：只差大小写、下划线的最像（startsWith 是 starts_with）；不然看编辑距离（加、删、改一个字，或者相邻两个字对调，各算 1），不超过名字长度的三分之一
（3～5 个字的名字差 1，6～8 个字的差 2……）。一两个字的名字只认大小写不同的：差一个字的到处都是。
一样近的：不比 name 短的优先（漏打一个字比多打一个字常见：printn 是 println 不是 print），再是和 name 开头相同的字多的
（last_index_of_byte 是 last_index_of，不是一样差 5 个字的 index_of_byte），再取字典序小的——
结果不跟着候选给的先后变（候选常是从哈希表里遍历出来的）。按字节算，名字都是 ASCII 时就是按字；超过 64 字节的名字不比。

别的叫法：候选里要是有 alternates 里的名字（调用的人给的同义的名字：append 之于 push），它比拼写上差几个字的优先
（写的是另一套叫法里拼对了的词：rfind 是 last_index_of，不是只差一个字的 find）；只差大小写、下划线的还是最优先。
候选里有好几个时给 alternates 里排在前面的。

    var n = text.Nearest.to("append");
    n.alternates = &.{ "push", "add" };
    n.offer("push");
    n.pick()                              // "push"

多了、少了几个词：上面两样都没有时，候选里要是有“name 去掉 / 添上开头或结尾的几个词”的（last_index_of_byte 之于
last_index_of、sort 之于 sort_by），给它——名字是照着别的库猜的，词都拼对了，编辑距离却差得远。共同的那一段要有两个词
或者 4 个字以上（get 之于 get_or_put 这种太泛的不提）；有好几个时取共同的那段最长的，一样长的开头相同的优先。
拼写上要改三个字以上才像的也排在它后面：delete_file 是 delete，不是整个换了一个词的 delete_tree。
*//

import .ascii;

/// 编辑距离：x 变成 y 最少几步（加、删、改一个字节，或者相邻两个对调）。有一边超过 64 字节时给 max(u32)
pub fn edit_distance(x: []const u8, y: []const u8) u32 {
    if (x.len > longest or y.len > longest) return 0xffffffff;
    // 三行滚着用：before 是上上行（对调要看它）
    var rows: [3][longest + 1]u32 = undefined;
    var before: usize = 0;
    var prev: usize = 1;
    var row: usize = 2;
    for j in [0 .. y.len + 1) { rows[prev][j] = j as u32; }
    for cx, i in x, [0..) {
        rows[row][0] = (i + 1) as u32;
        for cy, j in y, [0..) {
            var d = #min(rows[prev][j + 1] + 1, rows[row][j] + 1);
            d = #min(d, rows[prev][j] + (if (cx == cy) 0 else 1));
            if (i > 0 and j > 0 and cx == y[j - 1] and x[i - 1] == cy) d = #min(d, rows[before][j - 1] + 1);
            rows[row][j + 1] = d;
        }
        const spare = before;
        before = prev;
        prev = row;
        row = spare;
    }
    return rows[prev][y.len];
}

const longest = 64;

// 开头有几个字节一样
fn shared_start(x: []const u8, y: []const u8) usize {
    var n: usize = 0;
    while (n < x.len and n < y.len and x[n] == y[n]) n += 1;
    return n;
}

fn less(x: []const u8, y: []const u8) bool {
    for c, i in x, [0..) {
        if (i == y.len) return false;
        if (c != y[i]) return c < y[i];
    }
    return x.len < y.len;
}

/// 一个个给候选，留下和 name 最像的那个
pub const Nearest = struct {
    name: []const u8,
    best: []const u8 = "",
    distance: u32 = 0xffffffff, // best 离 name 多远；只差大小写、下划线的算 0
    alternates: []const []const u8 = &.{}, // name 的别的叫法，更该给的在前：拼写上没有像的时，候选里有其中一个就给它
    other: []const u8 = "", // 候选里碰上的那个别的叫法
    other_rank: usize = 0, // 它在 alternates 里排第几
    part: []const u8 = "", // 候选里和 name 只差开头或结尾几个词的那个
    part_shared: usize = 0, // 共同的那一段多长
    part_head: bool = false, // 共同的是开头那段

    pub fn to(name: []const u8) Nearest {
        return .{ .name };
    }

    /// 最多差几个字还算像
    pub fn limit(self: *const Nearest) u32 {
        return if (self.name.len < 3) 0 else (self.name.len / 3) as u32;
    }

    pub fn offer(self: *Nearest, candidate: []const u8) void {
        if (candidate.len == 0 or candidate == self.name) return;
        for alt, rank in self.alternates, [0..) {
            if (!same_loosely(candidate, alt)) continue;
            if (self.other.len == 0
                    or rank < self.other_rank
                    or (rank == self.other_rank and less(candidate, self.other))) {
                self.other = candidate;
                self.other_rank = rank;
            }
            break;
        }
        if (same_loosely(candidate, self.name)) {
            if (self.distance != 0 or less(candidate, self.best)) self.best = candidate;
            self.distance = 0;
            return;
        }
        if (words_apart(self.name, candidate)) |head| {
            // read_uleb：要的是 uleb，不是什么都读的 read——只剩一个动词的，别的都比它像
            const shared = if (head and candidate in .{ "read", "write", "make", "load", "find" }) 1
                else #min(self.name.len, candidate.len);
            if (shared > self.part_shared
                    or (shared == self.part_shared
                        and (if (head != self.part_head) head else less(candidate, self.part)))) {
                self.part = candidate;
                self.part_shared = shared;
                self.part_head = head;
            }
        }
        const most = self.limit();
        const apart = if (candidate.len > self.name.len) candidate.len - self.name.len
            else self.name.len - candidate.len;
        if (apart > most) return; // 长度就差得比界限多：不用算
        const d = edit_distance(self.name, candidate);
        if (d > most or d > self.distance) return;
        if (d == self.distance) {
            const short = candidate.len < self.name.len;
            const best_short = self.best.len < self.name.len;
            if (short != best_short) { if (short) return; } else {
                const mine = shared_start(self.name, candidate);
                const held = shared_start(self.name, self.best);
                if (mine < held or (mine == held and !less(candidate, self.best))) return;
            }
        }
        self.best = candidate;
        self.distance = d;
    }

    /// 拼写上最像的那个（没有是 null）
    pub fn found(self: *const Nearest) ?[]const u8 {
        return if (self.best.len == 0) null else self.best;
    }

    /// 只差大小写、下划线的那个；没有就给候选里那个别的叫法（rfind 是 last_index_of，不是只差一个字的 find）；
    /// 再没有给拼写上最像的（只差一两个字），然后是只差开头或结尾几个词的，然后是差得更多的；都没有是 ""
    pub fn pick(self: *const Nearest) []const u8 {
        if (self.distance == 0 and self.best.len != 0) return self.best;
        if (self.other.len != 0) return self.other;
        if (self.part.len != 0 and self.distance >= 3) return self.part;
        return if (self.best.len != 0) self.best else self.part;
    }
};

// x、y 一个是另一个去掉开头或结尾的几个词（词之间是下划线）：共同的是开头那段给 true，是结尾那段给 false；不是给 null。
// 共同的那段（短的那个）要有两个词或者 4 个字以上。x 是写的那个
fn words_apart(x: []const u8, y: []const u8) ?bool {
    const short = if (x.len < y.len) x else y;
    const long = if (x.len < y.len) y else x;
    if (short.len + 2 > long.len or short.len > longest) return null;
    var words: usize = 1;
    for c in short { if (c == '_') words += 1; }
    const from = long.len - short.len;
    const last = long[from - 1] == '_' and long[from..] == short;
    if (last and short.len == 3 and short.ptr == y.ptr) return false; // 前面多写了词（CSS 的 flex-end 是 end）：三个字的也认
    if (short.len < 4 and words < 2) return null;
    if (long[short.len] == '_' and long[0..short.len] == short) return true;
    if (last) return false;
    return if (short.ptr == x.ptr and long[0..short.len] == short) true else null; // 写的是简写：align 是 alignment
}

/// 照词头找（打几个字跳到一个名字，同 JetBrains 的 Go to Symbol）：q 的字按先后都在 name 里，每个要么紧跟着上一个，要么是一个词的开头
/// （下划线、点、连字符后面，小写后面的大写，数字的头一个）。不分大小写：gop 是 get_or_put，rdf 不是 read_file（d 不是词头，也不挨着 r）
@also_called("camel_hump", "fuzzy_match", "subsequence", "matches_initials", "hump_match")
pub fn matches_words(name: []const u8, q: []const u8) bool {
    return from_word(name, q, 0, false);
}

/// name 的第 i 个字是不是一个词的开头
pub fn at_word(name: []const u8, i: usize) bool {
    if (i == 0 or name[i - 1] in .{ '_', '-', '.', ' ' }) return true;
    if (ascii.is_upper(name[i])) // HTTPHead 的 Head 也是
        return !ascii.is_upper(name[i - 1]) or i + 1 < name.len and ascii.is_lower(name[i + 1]);
    return ascii.is_digit(name[i]) and !ascii.is_digit(name[i - 1]);
}

// q 剩下的从 name 的 at 起放得下没有；next：at 紧跟在刚对上的那个字后面
fn from_word(name: []const u8, q: []const u8, at: usize, next: bool) bool {
    if (q.len == 0) return true;
    if (name.len - at < q.len) return false;
    if (q[0] in .{ '_', ' ', '-', '.' }) return from_word(name, q[1..], at, next); // 打出来的隔开符：不当字找
    for i in [at..name.len) {
        if (ascii.to_lower(name[i]) != ascii.to_lower(q[0])) continue;
        if ((at_word(name, i) or next and i == at) and from_word(name, q[1..], i + 1, true)) return true;
    }
    return false;
}

test "照词头找" {
    for x in [_][2][]const u8{
        .{ "get_or_put", "gop" },
        .{ "get_or_put", "getp" },
        .{ "HashMap", "hm" },
        .{ "HashMap", "hashm" },
        .{ "read_file", "refi" },
        .{ "io.read_file", "rf" }, .{ "read_file", "read file" }, .{ "utf16_len", "u1l" }, .{ "parseHTTPHead", "phh" }
    } { try #expect(matches_words(x[0], x[1])); }
    for x in [_][2][]const u8{
        .{ "QueueFamilyProperties", "rope" },
        .{ "read_file", "rdf" },
        .{ "smoothstep", "smtp" },
        .{ "get", "gett" },
        .{ "", "a" }
    } { try #expect(!matches_words(x[0], x[1])); }
}

/// 不管大小写和下划线是不是一个名字（startsWith、starts_with、STARTS_WITH）
pub fn same_loosely(x: []const u8, y: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < x.len and x[i] == '_') i += 1;
        while (j < y.len and y[j] == '_') j += 1;
        if (i == x.len or j == y.len) return i == x.len and j == y.len;
        if (ascii.to_lower(x[i]) != ascii.to_lower(y[j])) return false;
        i += 1;
        j += 1;
    }
}

/// 是不是同样几个词，先后、单复数不管：stream_events 和 EventStream、max_int 和 int_max。一个词的不算（那就是 same_loosely）
pub fn same_words(x: []const u8, y: []const u8) bool {
    var a: [most_words][]const u8 = undefined;
    var b: [most_words][]const u8 = undefined;
    const n = split_words(x, &a);
    if (n < 2 or n != split_words(y, &b)) return false;
    var used: u32 = 0;
    for w in a[0..n] {
        var found = false;
        for v, k in b[0..n], [0..) {
            const bit = (1 as u32) << (k as u5);
            if (used & bit != 0 or !same_stem(w, v)) continue;
            used |= bit;
            found = true;
            break;
        }
        if (!found) return false;
    }
    return true;
}

const most_words = 8;

// 在下划线、小写接大写的地方切；多过 most_words 个的给 0（当比不了）
fn split_words(s: []const u8, out: *[most_words][]const u8) usize {
    var n: usize = 0;
    var from: usize = 0;
    for i in [1 .. s.len + 1) {
        const cut = i == s.len or s[i] == '_' or s[from] == '_' or ascii.is_upper(s[i]) and !ascii.is_upper(s[i - 1]);
        if (!cut) continue;
        const word = s[from..i];
        from = i;
        if (word == "_" or word.len == 0) continue;
        if (n == most_words) return 0;
        out[n] = word;
        n += 1;
    }
    return n;
}

fn same_stem(x: []const u8, y: []const u8) bool {
    const a = if (x.len > 3 and x[^1] | 0x20 == 's') x[0..^1] else x;
    const b = if (y.len > 3 and y[^1] | 0x20 == 's') y[0..^1] else y;
    return ascii.eql_ignore_case(a, b);
}

// ---------------------------------------------------------------- 测试

test "同样几个词：先后、单复数、大小写不管；少一个词、换一个词的不是" {
    for x in [_][2][]const u8{
        .{ "stream_events", "event_stream" }, .{ "EventStream", "stream_events" }, .{ "max_int", "int_max" },
        .{ "readFileLines", "read_lines_file" }
    } { try #expect(same_words(x[0], x[1])); }
    for x in [_][2][]const u8{
        .{ "stream", "stream" }, .{ "read_file", "read_files_all" }, .{ "read_file", "write_file" }, .{ "a_a", "a_b" },
        .{ "", "" }, .{ "_", "_" }
    } { try #expect(!same_words(x[0], x[1])); }
}

test "编辑距离：加、删、改、相邻对调各算 1" {
    try #expect(edit_distance("", "") == 0 and edit_distance("abc", "") == 3 and edit_distance("", "ab") == 2);
    try #expect(edit_distance("kitten", "sitting") == 3 and edit_distance("flaw", "lawn") == 2);
    try #expect(edit_distance("widht", "width") == 1 and edit_distance("coutn", "count") == 1);
    try #expect(edit_distance("ab", "ba") == 1 and edit_distance("abc", "cab") == 2);
    try #expect(edit_distance("push", "pussh") == 1 and edit_distance("printn", "println") == 1);
    var long: [65]u8 = undefined;
    for *c in &long { c.* = 'a'; }
    try #expect(edit_distance(&long, "a") == 0xffffffff and edit_distance(long[0..64], long[0..63]) == 1);
}

test "最像的名字：界限跟着名字的长度，只差大小写的最像，一样近的按固定的规矩挑" {
    var n = Nearest.to("widht");
    for c in ([_][]const u8{ "x", "y", "height", "width", "widths" }) { n.offer(c); }
    try #expect(n.found().! == "width" and n.distance == 1);

    var far = Nearest.to("count");
    for c in ([_][]const u8{ "total", "mount", "counter", "amount" }) { far.offer(c); }
    try #expect(far.found().! == "mount"); // counter 差 2，5 个字的名字只让差 1

    var none = Nearest.to("frobnicate");
    for c in ([_][]const u8{ "init", "deinit", "push", "frobnicate" }) { none.offer(c); } // 自己不算
    try #expect(none.found() == null);

    var short = Nearest.to("i"); // 一两个字的：差一个字的到处都是，只认大小写
    for c in ([_][]const u8{ "j", "k", "ix" }) { short.offer(c); }
    try #expect(short.found() == null);
    short.offer("I");
    try #expect(short.found().! == "I");

    var cased = Nearest.to("Println");
    for c in ([_][]const u8{ "printn", "println", "print" }) { cased.offer(c); }
    try #expect(cased.found().! == "println" and cased.distance == 0);

    var tie = Nearest.to("lenght");
    for c in ([_][]const u8{ "length", "lengths" }) { tie.offer(c); }
    try #expect(tie.found().! == "length");

    // 一样近的：不比它短的优先，再按字典序；先后不管
    for order in ([_][3][]const u8{ .{ "print", "println", "printf" }, .{ "println", "printf", "print" } }) {
        var t = Nearest.to("printn");
        for c in order { t.offer(c); }
        try #expect(t.found().! == "printf"); // printf、println 都是改 / 加一个字：取字典序小的；print 比它短，排后面
    }
    var only_short = Nearest.to("pussh");
    only_short.offer("push");
    try #expect(only_short.found().! == "push");
}

test "最像的名字：只差下划线和大小写的算同一个；候选里有别的叫法时它比差几个字的优先" {
    try #expect(same_loosely("startsWith", "starts_with") and same_loosely("_a_B", "ab") and same_loosely("", "__"));
    try #expect(!same_loosely("starts", "starts_with") and !same_loosely("ab", "abc") and !same_loosely("a_c", "abc"));

    var camel = Nearest.to("toStr"); // 5 个字、差 2 步：按编辑距离不算像，按“只差下划线和大小写”算
    for c in ([_][]const u8{ "to_int", "to_str", "store" }) { camel.offer(c); }
    try #expect(camel.pick() == "to_str" and camel.distance == 0);

    var other = Nearest.to("append");
    other.alternates = &.{ "push", "add" };
    for c in ([_][]const u8{ "pop", "push", "len" }) { other.offer(c); }
    try #expect(other.found() == null and other.pick() == "push");

    var ranked = Nearest.to("size"); // 候选里有两个别的叫法：给排在前面的
    ranked.alternates = &.{ "len", "count" };
    for c in ([_][]const u8{ "count", "len" }) { ranked.offer(c); }
    try #expect(ranked.pick() == "len");

    var both = Nearest.to("rfind"); // 差一个字的 find 是另一个意思：给同义的那个
    both.alternates = &.{ "last_index_of", "rindex" };
    for c in ([_][]const u8{ "find", "last_index_of" }) { both.offer(c); }
    try #expect(both.pick() == "last_index_of" and both.found().! == "find");

    var cased = Nearest.to("indexOf"); // 只差大小写、下划线的还是最优先
    cased.alternates = &.{ "find", "position" };
    for c in ([_][]const u8{ "find", "index_of" }) { cased.offer(c); }
    try #expect(cased.pick() == "index_of");

    var none = Nearest.to("append");
    none.alternates = &.{ "push", "add" };
    none.offer("pop");
    try #expect(none.pick() == "");
}

test "最像的名字：只差开头或结尾几个词的排在拼写、别的叫法后面；共同的那段要够长，取最长的" {
    var more = Nearest.to("last_index_of_byte"); // 拼写上两个都差 5 个字：开头相同的字多的优先
    for c in ([_][]const u8{ "index_of", "index_of_byte", "last_index_of", "len" }) { more.offer(c); }
    try #expect(more.found().! == "last_index_of");
    var long = Nearest.to("contains_ignoring_ascii_case"); // 差得比界限多：拼写上不像，按词算
    for c in ([_][]const u8{ "contains", "len" }) { long.offer(c); }
    try #expect(long.found() == null and long.pick() == "contains");
    var heads = Nearest.to("trim_start_matches_all");
    for c in ([_][]const u8{ "trim_start", "matches_all" }) { heads.offer(c); }
    try #expect(heads.pick() == "matches_all");
    var same = Nearest.to("parse_float"); // 共同的一样长：开头相同的优先
    for c in ([_][]const u8{ "float", "parse" }) { same.offer(c); }
    try #expect(same.found() == null and same.pick() == "parse");

    var fewer = Nearest.to("get");
    for c in ([_][]const u8{ "get_or_put", "try_get" }) { fewer.offer(c); }
    try #expect(fewer.pick() == ""); // 3 个字一个词：太泛，不提
    var four = Nearest.to("trim_whitespace");
    for c in ([_][]const u8{ "trim", "trimmed_copy" }) { four.offer(c); }
    try #expect(four.pick() == "trim");
    var enough = Nearest.to("starts");
    for c in ([_][]const u8{ "starts_with", "ends_with" }) { enough.offer(c); }
    try #expect(enough.pick() == "starts_with");
    var tail = Nearest.to("to_upper_case");
    for c in ([_][]const u8{ "to_upper", "upper_case", "case" }) { tail.offer(c); }
    try #expect(tail.pick() == "upper_case"); // 共同的那段更长

    var spelled = Nearest.to("index_of_bite"); // 拼写上有像的：还是它
    for c in ([_][]const u8{ "index_of", "index_of_byte" }) { spelled.offer(c); }
    try #expect(spelled.pick() == "index_of_byte");
    var whole = Nearest.to("delete_file"); // 整个换了一个词的（差 3 个字）排在后面
    for c in ([_][]const u8{ "delete_tree", "delete" }) { whole.offer(c); }
    try #expect(whole.pick() == "delete" and whole.found().! == "delete_tree");
    var glued = Nearest.to("pushing"); // 不在词的边界上断开的不算
    glued.offer("push");
    try #expect(glued.pick() == "");
}

test "最像的名字：简写的给全称（align 是 alignment）；前面多写了词、剩下三个字的也认（flex_end 是 end）" {
    var a = Nearest.to("align");
    for x in [_][]const u8{ "width", "alignment", "title" } { a.offer(x); }
    try #expect(a.pick() == "alignment");
    var e = Nearest.to("flex_end");
    for x in [_][]const u8{ "start", "center", "end" } { e.offer(x); }
    try #expect(e.pick() == "end");
}

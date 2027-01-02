//*
文字（std.md 第 5 节，自己写，参考 utf8proc、unicode-segmentation、ICU 的做法）：[]const u8 就是 UTF-8。

    var it = text.chars(s);
    while (it.next()) |cp| { … }               // 码点；不合法的字节给 U+FFFD
    var g = text.graphemes(s);
    while (g.next()) |cluster| { … }           // 字素（用户看到的“一个字”，UAX #29）
    var w = text.words(s);
    while (w.next()) |seg| if (text.is_word(seg)) { … }   // 词边界（UAX #29；词、空白、标点各是一段）
    var lb = text.line_breaks(s);
    while (lb.next()) |b| { … }                // 能换行的地方 b.pos、必须换行的 b.mandatory（UAX #14）
    const n = try text.normalize(a, s, .nfc);   // 规范化（UAX #15：.nfc / .nfd / .nfkc / .nfkd）
    const low = try text.to_lower(a, s);        // 完整的大小写映射（ß → SS 这类一对多的也对；土耳其语的是 to_lower_turkic）
    if (text.eql_fold(x, y)) { … }              // 不分大小写地比（大小写折叠，不分配）
    const w = text.width(s);                     // 终端里占几列
    if (text.is_letter(cp)) { … }                // 码点是什么：is_letter、is_number、is_whitespace、is_punctuation、is_uppercase、is_lowercase
    if (text.category(cp) == .sc) { … }          // 一般类别；text.script(cp) 是文字的名字（"Greek"、"Han"……）

表从 Unicode 17.0 的字符数据库生成（tools/gen/ucd.py → ucd/ 下的 *.bin，#embed_file 进来，二分查）；ASCII 走快路。
边界：解码照 Unicode 的规矩拒绝过长的编码、代理区和大于 U+10FFFF 的；大小写映射的上下文只看希腊文词尾的 Σ（Final_Sigma），
按语言的只有土耳其语 / 阿塞拜疆语（*_turkic），立陶宛语的保留点不做（用得到的极少）。
*//

pub import .string.{String}; // 拥有的、能长的字符串：var s = text.String.init(a); s.append("…"); s.print($"…"); s.str()
pub import .edits.{Edits, Edit}; // 一批改动（照 magic-string）：text.Edits
pub import .diff; // 差异（Myers、histogram）、统一格式：text.diff.lines / unified
pub import .line_index.{LineIndex, line_starts}; // 行表：偏移和行、列互换
pub import .glob.{glob, glob_any}; // 文件名的通配（*、**、?、[…]）：text.glob("src/**/*.bsl", path)
pub import .ascii; // ASCII 的字节分类和大小写：text.ascii.is_digit(c)
pub import .charset; // 别的编码（GBK、Big5、Shift_JIS、windows-1252……）和 UTF-8 互转：text.charset.decode(a, bytes, .gbk)
pub import .bidi; // 双向文字（阿拉伯文、希伯来文；UAX #9）：text.bidi.resolve(a, s, null)
pub import .nearest.{Nearest, edit_distance, matches_words, at_word, same_loosely, same_words}; // 最像的名字（拼错时的“是不是想写 …”）：text.Nearest.to(name)
pub import .html; // 放进网页的字（& < > 引号换成实体）：$"<b>{text.html.text(name)}</b>"
pub import .table.{Table}; // 一列列对齐的表：命令行工具打结果
pub import .url; // URL 解析（RFC 3986）和百分号编码：text.url.parse("postgres://u:p@h:5432/db?x=1")
import std.core.mem;
import std.core.collections;
import std.core.collections.list.{RawList};

pub const replacement: u32 = 0xFFFD;

// ---------------------------------------------------------------- UTF-8

// 一个一个码点地走；pos 是下一个码点的字节位置
pub const Chars = struct {
    s: []const u8,
    pos: usize = 0,

    pub fn next(self: *Chars) ?u32 {
        if (self.pos >= self.s.len) return null;
        const d = decode(self.s[self.pos..]);
        self.pos += d.len;
        return d.cp;
    }
};

pub fn chars(s: []const u8) Chars {
    return .{ .s };
}

// 解一个码点：cp 和它占的字节数（不合法时 cp 是 U+FFFD、吃掉一个字节）
pub const Decoded = struct { cp: u32, len: usize, ok: bool };

pub fn decode(s: []const u8) Decoded {
    const bad = Decoded{ .cp = replacement, .len = 1, .ok = false };
    if (s.len == 0) return .{ .cp = replacement, .len = 0, .ok = false };
    const b0 = s[0] as u32;
    if (b0 < 0x80) return .{ .cp = b0, .len = 1, .ok = true };
    var n: usize = 0;
    var cp: u32 = 0;
    var min: u32 = 0;
    if (b0 & 0xE0 == 0xC0) {
        n = 2;
        cp = b0 & 0x1F;
        min = 0x80;
    } else if (b0 & 0xF0 == 0xE0) {
        n = 3;
        cp = b0 & 0x0F;
        min = 0x800;
    } else if (b0 & 0xF8 == 0xF0) {
        n = 4;
        cp = b0 & 0x07;
        min = 0x10000;
    } else {
        #branch_hint(.cold); // 不合法的首字节（不合法的编码都少走；ASCII 和多字节的不分冷热：中文的文字里三字节的多）
        return bad;
    }
    if (#unlikely(s.len < n)) return bad;
    for i in [1..n) {
        const b = s[i] as u32;
        if (#unlikely(b & 0xC0 != 0x80)) return bad;
        cp = (cp << 6) | (b & 0x3F);
    }
    if (#unlikely(cp < min or cp > 0x10FFFF or (cp >= 0xD800 and cp < 0xE000))) return bad; // 过长的编码、太大、代理区
    return .{ .cp, .len = n, .ok = true };
}

/// 一份合法的：坏的字节各换成一个 U+FFFD（新分配的）。是别的编码的（GBK……）用 charset.to_utf8
@also_called("from_utf8_lossy", "to_valid_utf8", "scrub", "to_well_formed", "replace_invalid", "lossy")
pub fn to_valid(a: mem.Allocator, s: []const u8) []u8 {
    var out: RawList(u8) = .{};
    var rest = s;
    while (true) {
        const n = first_invalid(rest) ?? rest.len;
        out.append_slice(a, rest[0..n]);
        if (n == rest.len) return out.to_owned_slice(a);
        out.append_slice(a, "\u{fffd}");
        rest = rest[n + 1 ..];
    }
}

/// 开头最多 most 个字节，不把一个字切成两半：往定长的地方放（日志的一格、数据库里限长的一列、界面的缓冲）用它，直接写 `s[0..n]` 会留下半个字。
/// 按看得见的字、按宽度截的是 graphemes、width
@also_called("floor_char_boundary", "floor_char", "truncate", "truncate_utf8", "utf8_prefix", "limit_bytes", "cut")
pub fn clip(s: []const u8, most: usize) []const u8 {
    if (s.len <= most) return s;
    var n = most;
    while (n > 0 and s[n] & 0xc0 == 0x80) n -= 1; // 落在一个字的中间：退到它开头
    return s[0..n];
}

/// 开头最多占 columns 列的一段（终端、等宽的表格：中文占两列），不把一个看得见的字切开
@also_called(
    "truncate_width", "cut_columns", "clip_columns", "fit_width", "truncate_to_width", "fit", "ellipsize", "shorten"
)
pub fn clip_width(s: []const u8, columns: usize) []const u8 {
    if (s.len <= columns) return s; // 一个字节至多一列
    var it = graphemes(s);
    var w: usize = 0;
    var n: usize = 0;
    while (it.next()) |g| {
        w += width(g);
        if (w > columns) break;
        n += g.len;
    }
    return s[0..n];
}

// 第一个不合法的字节在哪；都合法是 null（问“是不是合法的 UTF-8”就是 `text.first_invalid(s) == null`）
pub fn first_invalid(s: []const u8) ?usize {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] < 0x80) { // ASCII（源码里几乎全是）：不用解，一次看 8 个
            i += 1;
            while (i + 8 <= s.len and mem.int_at(u64, s, i, .little) & 0x8080_8080_8080_8080 == 0) { i += 8; }
            continue;
        }
        if (s[i] > 0xe0 and s[i] < 0xf0 and s[i] != 0xed and i + 3 <= s.len) { // 三字节的，汉字都在这里：后两个是接着的就行
            if (mem.int_at(u16, s, i + 1, .little) & 0xc0c0 != 0x8080) return i;
            i += 3;
            continue;
        }
        const d = decode(s[i..]);
        if (!d.ok) return i;
        i += d.len;
    }
    return null;
}

// 码点的个数（不合法的字节各算一个 U+FFFD）
pub fn count(s: []const u8) usize {
    var it = chars(s);
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

/// 从第 from 个字（码点）起的 n 个：张三丰 的 (1, 1) 是 三；没有那么多就到结尾，from 在结尾以后是空的。不拷贝。
/// 照字节取写 s[a..b]，只要开头的用 clip（字节）、clip_width（终端的列）
@also_called("substring", "substr", "sub_string", "mid", "char_slice", "utf8_slice", "sub", "char_substring")
pub fn slice_chars(s: []const u8, from: usize, n: usize) []const u8 {
    var it = chars(s);
    for _ in [0..from) { if (it.next() == null) return s[s.len..]; }
    const begin = it.pos;
    for _ in [0..n) { if (it.next() == null) break; }
    return s[begin..it.pos];
}

// UTF-16（Windows 的接口给的）→ 新分配的 UTF-8；落单的代理写 U+FFFD
pub fn from_utf16(a: mem.Allocator, w: []const u16) []u8 {
    var out: RawList(u8) = .{};
    var i: usize = 0;
    while (i < w.len) : (i += 1) {
        var cp = w[i] as u32;
        if (cp >= 0xD800 and cp < 0xDC00 and i + 1 < w.len and w[i + 1] >= 0xDC00 and w[i + 1] < 0xE000) {
            i += 1;
            cp = 0x10000 + ((cp - 0xD800) << 10) + (w[i] as u32 - 0xDC00);
        }
        var b: [4]u8 = undefined;
        out.append_slice(a, b[0..encode(cp, &b)]);
    }
    return out.to_owned_slice(a);
}

import std.core.testing;

test "末尾那个看得见的字：一个表情、带音标的、换行都算一个" {
    for x in [_][2][]const u8{
        .{ "", "" },
        .{ "a", "a" },
        .{ "ab", "b" },
        .{ "你好", "好" },
        .{ "xe\u{301}", "e\u{301}" },
        .{ "x\r\n", "\r\n" },
        .{ "hi 👨‍👩‍👧", "👨‍👩‍👧" }, .{ "👍🏽👍🏽", "👍🏽" }, .{ "🇨🇳🇯🇵", "🇯🇵" }
    } { try #expect(last_grapheme(x[0]) == x[1]); }
}

test "是不是合法的 UTF-8：坏在哪、换成 U+FFFD；和一个个码点走出来的一样" {
    const a = testing.allocator();
    const good = "plain ascii, a little more than eight bytes; 汉字😀 \u{fffd}";
    try #expect(first_invalid(good) == null and first_invalid("") == null);
    for bad, at in .{
        "\xff", "ab\xe6\xb1", "汉\x80x", "0123456789abcdef\xc0\x80", "\xed\xa0\x80", "\xf4\x90\x80\x80"
    }, [_]usize{ 0, 2, 3, 16, 0, 0 } {
        try #expect(first_invalid(bad) == at);
        const clean = to_valid(a, bad);
        defer mem.free(a, clean);
        try #expect(first_invalid(clean) == null and count(clean) == count(bad));
    }
    const clean = to_valid(a, "a\xffb\xe6");
    defer mem.free(a, clean);
    try #expect(clean == "a\u{fffd}b\u{fffd}");
}

test "码点是字母、数字、空白、标点" {
    for cp in [_]u32{ 'a', 'Z', 'é', 'ж', '中', 'か', '한' } {
        try #expect(is_letter(cp) and !is_number(cp) and !is_punctuation(cp));
    }
    for cp in [_]u32{ '0', '９', '٣', 'Ⅳ', '½' } { try #expect(is_number(cp) and !is_letter(cp)); }
    for cp in [_]u32{ ' ', '\n', '\u{a0}', '\u{3000}', '\u{2028}' } { try #expect(is_whitespace(cp)); }
    for cp in [_]u32{ '，', '。', '「', '!', '-' } { try #expect(is_punctuation(cp) and !is_whitespace(cp)); }
    try #expect(!is_whitespace('\u{200b}') and !is_punctuation('+') and !is_letter('@') and !is_letter('['));
    try #expect(is_uppercase('Ж') and is_lowercase('ß') and !is_uppercase('中') and !is_lowercase('中'));
}

test "clip：最多几个字节，不留半个字" {
    try #expect(clip("abc", 5) == "abc" and clip("abc", 2) == "ab" and clip("", 0) == "");
    try #expect(clip("a起风了", 4) == "a起" and clip("a起风了", 5) == "a起" and clip("a起风了", 6) == "a起");
    try #expect(clip("起", 2) == "" and clip("😀x", 4) == "😀" and clip("😀x", 3) == "");
}

test "slice_chars：从第几个字起的几个字；不够的到结尾" {
    try #expect(slice_chars("张三丰", 1, 1) == "三" and slice_chars("张三丰", 1, 9) == "三丰");
    try #expect(slice_chars("a起b", 0, 2) == "a起" and slice_chars("abc", 2, 0) == "");
    try #expect(slice_chars("abc", 3, 1) == "" and slice_chars("abc", 7, 1) == "" and slice_chars("", 0, 1) == "");
}

/// 同 from_utf16，到头一个 0 为止：Windows 填的定长数组（info.szDevice、e.szExeFile）、GetWindowTextW 的缓冲区，后面的是没用过的
@also_called("from_wide", "wide_to_utf8", "from_wstring", "from_lpwstr", "utf16_to_utf8", "from_wide_z")
pub fn from_utf16_z(a: mem.Allocator, w: []const u16) []u8 {
    return from_utf16(a, w[0 .. w.index_of(0) ?? w.len]);
}

/// UTF-8 → UTF-16，末尾带 0（不算在长度里）：交给 Windows 的 …W 函数，.ptr 就是它要的 LPCWSTR。坏的字节换成 U+FFFD；从 a 分配
@also_called("to_wide", "utf8_to_utf16", "wide", "to_utf16_z", "utf16_z", "encode_utf16", "to_wstring", "to_lpcwstr")
pub fn to_utf16(a: mem.Allocator, s: []const u8) [:0]u16 {
    var n: usize = 0;
    for c in chars(s) { n += if (c >= 0x10000) 2 else 1; }
    const out = mem.alloc(a, u16, n + 1);
    var at: usize = 0;
    for c in chars(s) {
        if (c >= 0x10000) {
            out[at] = (0xd800 + ((c - 0x10000) >> 10)) as u16;
            out[at + 1] = (0xdc00 + ((c - 0x10000) & 0x3ff)) as u16;
            at += 2;
        } else {
            out[at] = c as u16;
            at += 1;
        }
    }
    out[n] = 0;
    return out[0..n] as [:0]u16;
}

test "to_utf16：带 0 结尾，转回来一样；代理对" {
    const a = testing.allocator();
    for s in [_][]const u8{ "", "C:\\窗口", "a中😀" } {
        const w = to_utf16(a, s);
        defer mem.free(a, w.ptr[0 .. w.len + 1]);
        const back = from_utf16(a, w);
        defer mem.free(a, back);
        try #expect(back == s and w.ptr[w.len] == 0);
        const again = from_utf16_z(a, w.ptr[0 .. w.len + 1]);
        defer mem.free(a, again);
        try #expect(again == s);
    }
}

test "from_utf16：基本平面、代理对、落单的代理" {
    const a = testing.allocator();
    const s = from_utf16(a, &[_]u16{ 'a', 0x4E2D, 0xD83D, 0xDE00, 0xD83D });
    defer mem.free(a, s);
    try #expect(s == "a中😀\u{FFFD}");
}

test "clip_width：照占几列截，不切开看得见的字" {
    try #expect(clip_width("a起风了", 4) == "a起"
        and clip_width("a起风了", 5) == "a起风"
        and clip_width("abc", 9) == "abc");
    try #expect(clip_width("👍x", 1) == ""
        and clip_width("👍x", 2) == "👍"
        and clip_width("👨‍👩‍👧x", 5) == ""
        and clip_width("e\u{301}x", 1) == "e\u{301}");
}

// 一个码点编成 UTF-8，写进 buf；返回占了几个字节（不合法的码点写 U+FFFD）
pub fn encode(cp_in: u32, buf: *[4]u8) usize {
    var cp = cp_in;
    if (cp > 0x10FFFF or (cp >= 0xD800 and cp < 0xE000)) cp = replacement;
    if (cp < 0x80) {
        buf[0] = cp as u8;
        return 1;
    }
    if (cp < 0x800) {
        buf[0] = (0xC0 | (cp >> 6)) as u8;
        buf[1] = (0x80 | (cp & 0x3F)) as u8;
        return 2;
    }
    if (cp < 0x10000) {
        buf[0] = (0xE0 | (cp >> 12)) as u8;
        buf[1] = (0x80 | ((cp >> 6) & 0x3F)) as u8;
        buf[2] = (0x80 | (cp & 0x3F)) as u8;
        return 3;
    }
    buf[0] = (0xF0 | (cp >> 18)) as u8;
    buf[1] = (0x80 | ((cp >> 12) & 0x3F)) as u8;
    buf[2] = (0x80 | ((cp >> 6) & 0x3F)) as u8;
    buf[3] = (0x80 | (cp & 0x3F)) as u8;
    return 4;
}

fn push_utf8(a: mem.Allocator, out: *collections.RawList(u8), cp: u32) void {
    var buf: [4]u8 = undefined;
    const n = encode(cp, &buf);
    out.append_slice(a, buf[0..n]);
}

// ---------------------------------------------------------------- 表（tools/gen/ucd.py 的格式）

const gcb_table = #embed_file("ucd/gcb.bin");
const wb_table = #embed_file("ucd/wb.bin");
const lb_table = #embed_file("ucd/lb.bin");
const width_table = #embed_file("ucd/width.bin");
const ccc_table = #embed_file("ucd/ccc.bin");
const decomp_table = #embed_file("ucd/decomp.bin");
const kdecomp_table = #embed_file("ucd/kdecomp.bin"); // 兼容分解里和规范分解不一样的
const comp_table = #embed_file("ucd/comp.bin");
const lower_table = #embed_file("ucd/lower.bin");
const upper_table = #embed_file("ucd/upper.bin");
const fold_table = #embed_file("ucd/fold.bin");
const gc_table = #embed_file("ucd/gc.bin");
const script_table_bin = #embed_file("ucd/script.bin");
const gc_ranges = #embed_file("ucd/gc_ranges.bin"); // 同样的内容写成区间：正则的 \p{…} 要整张走一遍
const script_ranges = #embed_file("ucd/script_ranges.bin");
const script_names = #embed_file("ucd/script_names.bin");
const script_codes = #embed_file("ucd/script_codes.bin");
const emoji_table = #embed_file("ucd/emoji.bin");
const bidi_table = #embed_file("ucd/bidi.bin");
const bracket_table = #embed_file("ucd/bracket.bin");
const mirror_table = #embed_file("ucd/mirror.bin");
const decomp1_table = #embed_file("ucd/decomp1.bin");

// 值表：每个码点一个字节，三级（码点的高 12 位、中 5 位、低 4 位），查一次读三个数；不是码点的是 0。
// 原来是区间表加二分，排版时是最费的几个函数之一；换成三级一共从 92 KB 变成 119 KB
fn value_of(t: []const u8, cp: u32) u32 {
    if (cp >= 0x110000) return 0;
    const middle = t[4 + (cp >> 9)] as usize * 32 + ((cp >> 4) & 31);
    const leaf = mem.int_at(u16, t, 4 + 0x880 + middle * 2, .little) as usize;
    return t[mem.int_at(u32, t, 0, .little) as usize + leaf * 16 + (cp & 15)];
}

// 映射表里的一串码点（池里的 [start, start + len)）
const Seq = struct {
    t: []const u8,
    start: usize,
    len: usize,

    fn at(self: Seq, i: usize) u32 {
        return mem.int_at(u32, self.t, self.start + i * 4, .little);
    }
};

// 映射表：u32 条数，n 条（码点、起点 << 8 | 个数），后面是码点池
fn map_lookup(t: []const u8, cp: u32) ?Seq {
    const n = mem.int_at(u32, t, 0, .little) as usize;
    var lo: usize = 0;
    var hi: usize = n;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const key = mem.int_at(u32, t, 4 + mid * 8, .little);
        if (cp < key) hi = mid else if (cp > key) lo = mid + 1 else {
            const v = mem.int_at(u32, t, 4 + mid * 8 + 4, .little);
            return Seq{ .t, .start = 4 + n * 8 + ((v >> 8) as usize) * 4, .len = (v & 0xFF) as usize };
        }
    }
    return null;
}

// ---------------------------------------------------------------- 一般类别、文字（正则的 \p{…} 也用）

// 一般类别（Unicode 的两个字母的分类，小写；没分配的码点是 cn）。顺序就是 gc.bin 里的值
pub const Category = enum(u8) {
    cn, lu, ll, lt, lm, lo, mn, mc, me, nd, nl, no, pc, pd, ps, pe, pi, pf, po, sm, sc, sk, so, zs, zl, zp, cc, cf, cs,
    co
};

pub fn category(cp: u32) Category {
    return value_of(gc_table, cp) as u8 as Category;
}

/// 字母（L*）：拉丁、希腊……，汉字、假名、谚文也算；数字、标点、单独的音标记号不算。一个字节的用 ascii.is_alpha
@also_called("is_alpha", "is_alphabetic")
pub fn is_letter(cp: u32) bool {
    if (cp < 0x80) return (cp | 0x20) -% 'a' < 26;
    return category(cp) in .{ .lu, .ll, .lt, .lm, .lo };
}

/// 数字（N*）：0–9、别的文字的数字、罗马数字、上标、分数。只要 0–9 的用 ascii.is_digit
@also_called("is_numeric", "is_digit")
pub fn is_number(cp: u32) bool {
    if (cp < 0x80) return cp -% '0' < 10;
    return category(cp) in .{ .nd, .nl, .no };
}

/// 空白（Unicode 的 White_Space）：空格、制表、换行、不断行的空格、全角空格……；零宽的不算
@also_called("is_space", "is_blank")
pub fn is_whitespace(cp: u32) bool {
    if (cp < 0x80) return cp == ' ' or (cp >= '\t' and cp <= '\r');
    return cp in .{ 0x85, 0xa0, 0x1680, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 } or (cp >= 0x2000 and cp <= 0x200a);
}

/// 标点（P*）：，。「」也算；+ $ 这些是符号（S*），不算
@also_called("is_punct")
pub fn is_punctuation(cp: u32) bool {
    return category(cp) in .{ .pc, .pd, .ps, .pe, .pi, .pf, .po };
}

@also_called("is_upper")
pub fn is_uppercase(cp: u32) bool {
    return category(cp) == .lu;
}

@also_called("is_lower")
pub fn is_lowercase(cp: u32) bool {
    return category(cp) == .ll;
}

// 双向类别（UAX #9；阿拉伯字母是 al、数字是 en……）：bidi.bsl 用
pub fn bidi_class(cp: u32) bidi.Class {
    return value_of(bidi_table, cp) as u8 as bidi.Class;
}

// 成对的括号：它那一对里开的那个（规范等价的归到一起，比的时候不管写的是哪个）、自己是不是开的；不是括号给 null
pub const Bracket = struct { opening: u32, is_open: bool };

pub fn paired_bracket(cp: u32) ?Bracket {
    const at = map_lookup(bracket_table, cp) ?? return null;
    return .{ .opening = at.at(0), .is_open = at.at(1) != 0 };
}

// 从右往左排时换成的镜像字（( → )、« → »）；没有的是 null
pub fn mirrored(cp: u32) ?u32 {
    return if (map_lookup(mirror_table, cp)) |x| x.at(0) else null;
}

// 码点属于哪种文字（Scripts.txt 的长名字："Latin"、"Greek"、"Han"、"Common"……）；没列的是 "Unknown"
pub fn script(cp: u32) []const u8 {
    const v = value_of(script_table_bin, cp);
    if (v == 0) return "Unknown";
    return script_name(v - 1) ?? "Unknown";
}

// 同 script，给四个字母的代码（ISO 15924："Latn"、"Hani"、"Zyyy" 通用、"Zinh" 跟着前面的……）：字体、BCP 47 的语言标签用它；没列的是 "Zzzz"
pub fn script_code(cp: u32) []const u8 {
    const v = value_of(script_table_bin, cp) as usize * 4;
    return if (v == 0) "Zzzz" else script_codes[v - 4 .. v];
}

// 第 k 个文字的名字（script_names.bin 的第 k 行）
fn script_name(k: u32) ?[]const u8 {
    var line: u32 = 0;
    var start: usize = 0;
    for c, i in script_names, [0..) {
        if (c != 10) continue; // 换行
        if (line == k) return script_names[start..i];
        line += 1;
        start = i + 1;
    }
    return null;
}

// 码点的闭区间
pub const Range = struct { lo: u32, hi: u32 };

// 值一样的一段码点：[lo, hi] 都是 value
pub const TableRange = struct { lo: u32, hi: u32, value: u32 };

// 按码点从小到大走一张区间表（不用分配，编译期也能跑；表里没列的码点值是 0）。查一个码点用上面的值表，这种只给要整张走的用
pub const TableIter = struct {
    t: []const u8,
    i: usize = 0,

    pub fn next(self: *TableIter) ?TableRange {
        if (self.i * 8 >= self.t.len) return null;
        const lo = mem.int_at(u32, self.t, self.i * 8, .little);
        const packed = mem.int_at(u32, self.t, self.i * 8 + 4, .little);
        self.i += 1;
        return .{ .lo, .hi = packed & 0x1FFFFF, .value = packed >> 21 };
    }
};

// 一般类别的区间：value 是 Category 的序号（没分配的码点 cn 不在里面）。正则编 \p{L} 这类用
pub fn category_table() TableIter {
    return .{ .t = gc_ranges };
}

// 文字的区间：value 是 script_id 给的编号
pub fn script_table() TableIter {
    return .{ .t = script_ranges };
}

// 文字的编号（名字不分大小写，"greek" 也行）；没有这个文字是 null
pub fn script_id(name: []const u8) ?u32 {
    var k: u32 = 0;
    var start: usize = 0;
    for c, i in script_names, [0..) { // 一行一个，走一遍
        if (c != 10) continue;
        if (ascii.eql_ignore_case(script_names[start..i], name)) return k + 1;
        k += 1;
        start = i + 1;
    }
    return null;
}

// ---------------------------------------------------------------- 宽度

// 一个码点在终端里占几列：控制字符、组合符号、零宽的 0，东亚的宽字符、全角、emoji 2，别的 1
pub fn char_width(cp: u32) u8 {
    if (cp < 0x20 or (cp >= 0x7F and cp < 0xA0)) return 0;
    if (cp < 0x300) return 1;
    const v = value_of(width_table, cp);
    return if (v == 1) 0 else if (v == 2) 2 else 1;
}

// 一段字在终端里占几列
pub fn width(s: []const u8) usize {
    var it = chars(s);
    var w: usize = 0;
    while (it.next()) |cp| w += char_width(cp) as usize;
    return w;
}

// ---------------------------------------------------------------- 字素（UAX #29）

// 断开属性（值的低 4 位，gen_ucd.py 的 GCB）、Extended_Pictographic、InCB
const gb_other: u32 = 0;
const gb_cr: u32 = 1;
const gb_lf: u32 = 2;
const gb_control: u32 = 3;
const gb_extend: u32 = 4;
const gb_zwj: u32 = 5;
const gb_ri: u32 = 6;
const gb_prepend: u32 = 7;
const gb_spacing: u32 = 8;
const gb_l: u32 = 9;
const gb_v: u32 = 10;
const gb_t: u32 = 11;
const gb_lv: u32 = 12;
const gb_lvt: u32 = 13;
const incb_consonant: u32 = 1;
const incb_linker: u32 = 2;
const incb_extend: u32 = 3;

const Props = struct { gb: u32, pict: bool, incb: u32 };

fn props(cp: u32) Props {
    if (cp < 0x80) { // ASCII：只有 CR、LF、控制字符和别的
        const gb = if (cp == '\r') gb_cr
            else if (cp == '\n') gb_lf
            else if (cp < 0x20 or cp == 0x7F) gb_control
            else gb_other;
        return .{ .gb, .pict = false, .incb = 0 };
    }
    const v = value_of(gcb_table, cp);
    return .{ .gb = v & 15, .pict = (v >> 4) & 1 == 1, .incb = (v >> 5) & 3 };
}

// 是不是图形表情（Extended_Pictographic）：零宽连接符后面跟着它才连成一个
pub fn pictographic(cp: u32) bool {
    return props(cp).pict;
}

// 一个一个字素地走（扩展字素簇，UAX #29 的 GB3～GB999，含 Unicode 15.1 的 GB9c）
pub const Graphemes = struct {
    s: []const u8,
    pos: usize = 0,

    pub fn next(self: *Graphemes) ?[]const u8 {
        if (self.pos >= self.s.len) return null;
        const start = self.pos;
        var d = decode(self.s[self.pos..]);
        self.pos += d.len;
        var prev = props(d.cp);
        var ri: usize = if (prev.gb == gb_ri) 1 else 0; // 连着的区域指示符的个数（GB12 / GB13 按对）
        var pict = prev.pict; // 到这里是 ExtPict Extend*
        var pict_zwj = false; // 到这里是 ExtPict Extend* ZWJ（GB11）
        var incb: u32 = if (prev.incb == incb_consonant) 1 else 0; // GB9c：1 是辅音后跟着 Extend / Linker，2 是其中有过 Linker
        while (self.pos < self.s.len) {
            d = decode(self.s[self.pos..]);
            const cur = props(d.cp);
            if (boundary(prev, cur, ri, pict_zwj, incb)) break;
            ri = if (cur.gb == gb_ri) ri + 1 else 0;
            pict_zwj = cur.gb == gb_zwj and pict;
            pict = cur.pict or (pict and cur.gb == gb_extend);
            if (cur.incb == incb_consonant) {
                incb = 1;
            } else if (incb != 0 and cur.incb == incb_linker) {
                incb = 2;
            } else if (incb == 0 or cur.incb != incb_extend) {
                incb = 0;
            }
            prev = cur;
            self.pos += d.len;
        }
        return self.s[start..self.pos];
    }
};

// prev 和 cur 之间断不断
fn boundary(prev: Props, cur: Props, ri: usize, pict_zwj: bool, incb: u32) bool {
    const p = prev.gb;
    const c = cur.gb;
    if (p == gb_cr and c == gb_lf) return false; // GB3
    if (p == gb_control or p == gb_cr or p == gb_lf) return true; // GB4
    if (c == gb_control or c == gb_cr or c == gb_lf) return true; // GB5
    if (p == gb_l and (c == gb_l or c == gb_v or c == gb_lv or c == gb_lvt)) return false; // GB6
    if ((p == gb_lv or p == gb_v) and (c == gb_v or c == gb_t)) return false; // GB7
    if ((p == gb_lvt or p == gb_t) and c == gb_t) return false; // GB8
    if (c == gb_extend or c == gb_zwj) return false; // GB9
    if (c == gb_spacing) return false; // GB9a
    if (p == gb_prepend) return false; // GB9b
    if (incb == 2 and cur.incb == incb_consonant) return false; // GB9c
    if (pict_zwj and cur.pict) return false; // GB11
    if (p == gb_ri and c == gb_ri and ri % 2 == 1) return false; // GB12 / GB13
    return true; // GB999
}

pub fn graphemes(s: []const u8) Graphemes {
    return .{ .s };
}

/// 末尾那个看得见的字（一个字素）：输入框里退格删掉的就是它，光标往左挪一格也是它那么长。空的给空的
///     const from = at - text.last_grapheme(s[0..at]).len;
@also_called(
    "prev_char", "previous_char", "char_before", "last_char", "prev_grapheme", "prev_boundary", "floor_char_boundary"
)
pub fn last_grapheme(s: []const u8) []const u8 {
    // 两个挨着的 ASCII（\r\n 除外）中间一定断得开：从那里往后走就够，不用从头
    var from = s.len -| 1;
    while (from > 0 and (s[from] >= 0x80 or s[from - 1] >= 0x80 or s[from - 1] == '\r')) from -= 1;
    var last: []const u8 = "";
    var it = graphemes(s[from..]);
    while (it.next()) |g| { last = g; }
    return last;
}

// 字素的个数
pub fn count_graphemes(s: []const u8) usize {
    var g = graphemes(s);
    var n: usize = 0;
    while (g.next()) |_| n += 1;
    return n;
}

// 一个字素按彩色的表情显示，还是按普通文字（UTS #51）：U+FE0F / U+FE0E 说了算；没写的看基字符默认哪种，
// 带肤色、用 ZWJ 连起来的、键帽都是表情
pub fn shows_as_emoji(cluster: []const u8) bool {
    if (cluster.len < 2) return false; // ASCII 的一个字
    if (cluster.contains("\u{FE0F}")) return true;
    if (cluster.contains("\u{FE0E}")) return false;
    const base = decode(cluster);
    const kind = value_of(emoji_table, base.cp);
    if (kind & 1 != 0) return true;
    if (kind & 2 != 0) {
        var it = chars(cluster[base.len..]);
        while (it.next()) |cp| if (cp == 0x200D or cp in [0x1F3FB..0x1F3FF]) return true;
    }
    return cluster.ends_with("\u{20E3}");
}

// ---------------------------------------------------------------- 词（UAX #29 的词边界）

// 词的断开属性（gen_ucd.py 的 WB）；第 5 位是 Extended_Pictographic
const wb_cr: u32 = 1;
const wb_lf: u32 = 2;
const wb_newline: u32 = 3;
const wb_extend: u32 = 4;
const wb_zwj: u32 = 5;
const wb_ri: u32 = 6;
const wb_format: u32 = 7;
const wb_katakana: u32 = 8;
const wb_hebrew: u32 = 9;
const wb_aletter: u32 = 10;
const wb_single_quote: u32 = 11;
const wb_double_quote: u32 = 12;
const wb_midnumlet: u32 = 13;
const wb_midletter: u32 = 14;
const wb_midnum: u32 = 15;
const wb_numeric: u32 = 16;
const wb_extendnumlet: u32 = 17;
const wb_wsegspace: u32 = 18;
const wb_none: u32 = 0xFF; // 开头 / 末尾外面

fn wb_raw(cp: u32) u32 {
    if (cp < 0x80) { // ASCII 走快路
        if ((cp >= 'a' and cp <= 'z') or (cp >= 'A' and cp <= 'Z')) return wb_aletter;
        if (cp >= '0' and cp <= '9') return wb_numeric;
    }
    return value_of(wb_table, cp);
}

fn wb_of(cp: u32) u32 {
    return wb_raw(cp) & 31;
}

fn wb_ignorable(p: u32) bool {
    return p == wb_extend or p == wb_format or p == wb_zwj;
}

fn wb_ahletter(p: u32) bool {
    return p == wb_aletter or p == wb_hebrew;
}

fn wb_midnumletq(p: u32) bool {
    return p == wb_midnumlet or p == wb_single_quote;
}

// 以 end 结尾的那个码点的开头
fn cp_start_before(s: []const u8, end: usize) usize {
    var j = end - 1;
    var n: usize = 0;
    while (j > 0 and n < 3 and s[j] & 0xC0 == 0x80) {
        j -= 1;
        n += 1;
    }
    return j;
}

// 往回看的“有效”字符（WB4：跟在别的字符后面的 Extend / Format / ZWJ 当作没有；
// 开头、CR / LF / Newline 后面紧跟着的吸不住，按它自己算）：结尾在 end 之前的那个的属性和开头
const WbAt = struct {
    p: u32,
    start: usize,
};

fn wb_back(s: []const u8, end: usize) WbAt {
    var j = end;
    while (j > 0) {
        const st = cp_start_before(s, j);
        const p = wb_of(decode(s[st..j]).cp);
        if (!wb_ignorable(p) or st == 0) return .{ .p, .start = st };
        const before = wb_of(decode(s[cp_start_before(s, st)..st]).cp);
        if (before == wb_cr or before == wb_lf or before == wb_newline) return .{ .p, .start = st };
        j = st;
    }
    return .{ .p = wb_none, .start = 0 };
}

// 从 at 开始的字符后面的“有效”字符（跳过吸在它后面的 Extend / Format / ZWJ）的属性
fn wb_after(s: []const u8, at: usize) u32 {
    var i = at + decode(s[at..]).len;
    while (i < s.len) {
        const d = decode(s[i..]);
        const p = wb_of(d.cp);
        if (!wb_ignorable(p)) return p;
        i += d.len;
    }
    return wb_none;
}

// 在 i（码点的开头，0 < i < s.len）断不断：UAX #29 的 WB3～WB999
fn word_break_at(s: []const u8, i: usize) bool {
    const raw_prev = decode(s[cp_start_before(s, i)..i]).cp;
    const raw_next = decode(s[i..]).cp;
    const pa = wb_of(raw_prev);
    const b = wb_of(raw_next);
    if (pa == wb_cr and b == wb_lf) return false; // WB3
    if (pa == wb_newline or pa == wb_cr or pa == wb_lf) return true; // WB3a
    if (b == wb_newline or b == wb_cr or b == wb_lf) return true; // WB3b
    if (pa == wb_zwj and (wb_raw(raw_next) & 32) != 0) return false; // WB3c
    if (pa == wb_wsegspace and b == wb_wsegspace) return false; // WB3d
    if (wb_ignorable(b)) return false; // WB4
    const prev = wb_back(s, i);
    const a = prev.p;
    if (wb_ahletter(a) and wb_ahletter(b)) return false; // WB5
    if (wb_ahletter(a) and (b == wb_midletter or wb_midnumletq(b)) and wb_ahletter(wb_after(s, i))) return false; // WB6
    const a2 = if (prev.start > 0) wb_back(s, prev.start).p else wb_none;
    if (wb_ahletter(a2) and (a == wb_midletter or wb_midnumletq(a)) and wb_ahletter(b)) return false; // WB7
    if (a == wb_hebrew and b == wb_single_quote) return false; // WB7a
    if (a == wb_hebrew and b == wb_double_quote and wb_after(s, i) == wb_hebrew) return false; // WB7b
    if (a2 == wb_hebrew and a == wb_double_quote and b == wb_hebrew) return false; // WB7c
    if (a == wb_numeric and b == wb_numeric) return false; // WB8
    if (wb_ahletter(a) and b == wb_numeric) return false; // WB9
    if (a == wb_numeric and wb_ahletter(b)) return false; // WB10
    if (a2 == wb_numeric and (a == wb_midnum or wb_midnumletq(a)) and b == wb_numeric) return false; // WB11
    if (a == wb_numeric and (b == wb_midnum or wb_midnumletq(b)) and wb_after(s, i) == wb_numeric) return false; // WB12
    if (a == wb_katakana and b == wb_katakana) return false; // WB13
    if ((wb_ahletter(a) or a == wb_numeric or a == wb_katakana or a == wb_extendnumlet) and b == wb_extendnumlet)
        return false; // WB13a
    if (a == wb_extendnumlet and (wb_ahletter(b) or b == wb_numeric or b == wb_katakana)) return false; // WB13b
    if (a == wb_ri and b == wb_ri) { // WB15 / WB16：区域指示符两个一对
        var n: usize = 0;
        var at = prev;
        while (at.p == wb_ri) {
            n += 1;
            if (at.start == 0) break;
            at = wb_back(s, at.start);
        }
        return n % 2 == 0;
    }
    return true; // WB999
}

// 一段一段地走（词、空白、标点各自是段，同 ICU 的词边界、Rust 的 split_word_bounds）；
// 只要词的用 is_word(seg) 筛
pub const Words = struct {
    s: []const u8,
    pos: usize = 0,

    pub fn next(self: *Words) ?[]const u8 {
        if (self.pos >= self.s.len) return null;
        const start = self.pos;
        var i = start + decode(self.s[start..]).len;
        while (i < self.s.len and !word_break_at(self.s, i)) i += decode(self.s[i..]).len;
        self.pos = i;
        return self.s[start..i];
    }
};

pub fn words(s: []const u8) Words {
    return .{ .s };
}

/// 有几个词：空白、标点不算；汉字一个字一段（不查词典），所以中文数出来就是字数
@also_called("word_count", "num_words")
pub fn count_words(s: []const u8) usize {
    var it = words(s);
    var n: usize = 0;
    while (it.next()) |w| { if (is_word(w)) n += 1; }
    return n;
}

// 这一段是不是词：有字母、数字、片假名、表意文字这类（不是空白、标点、符号的段）
pub fn is_word(seg: []const u8) bool {
    var it = chars(seg);
    while (it.next()) |cp| {
        const c = category(cp);
        if (c == .lu or c == .ll or c == .lt or c == .lm or c == .lo or c == .nd or c == .nl or c == .no or c == .mc)
            return true;
    }
    return false;
}

// ---------------------------------------------------------------- 换行（UAX #14）

// 换行的类（顺序同 gen_ucd.py 的 LB；LB1 生成时已经解析好：AI / SG / XX 算 AL、SA 算 CM 或 AL；CJ 按选项定，见 lb_unit）
const Lb = enum(u8) {
    al, bk, cr, lf, nl, sp, zw, zwj, cm, wj, gl, cl, cp, ex, is, sy, op, qu, ns, b2,
    ba, bb, hy, hh, cb, in, nu, pr, po, hl, id, eb, em, jl, jv, jt, h2, h3, ri, ak,
    ap, as_, vf, vi, cj,
    none, // 开头之前（sot）、末尾之后（eot）
};

// 换行按语言的定制（UAX #14 第 8 节；默认就是 UAX #14 的默认规则）
pub const LineBreakOptions = struct {
    // 日文、中文的小假名这类（CJ）：默认同 NS（前面不断，CSS 的 line-break: strict）；loose 时同 ID（前面能断，CSS 的 normal / loose）
    cj_loose: bool = false,
    // 韩文按空格断：谚文的音节和字母（JL / JV / JT / H2 / H3）同 AL，词里不断（CSS 的 word-break: keep-all）
    keep_hangul: bool = false,
};

// 一个单位：基字符加上挂在它后面的 CM / ZWJ（LB9），按基字符的类算；没挂上的 CM / ZWJ 算 AL（LB10）
const LbUnit = struct {
    start: usize,
    end: usize,
    c: Lb,
    ea: bool = false, // $EastAsian（East_Asian_Width 是 F / W / H）
    pict: bool = false, // Extended_Pictographic
    cn: bool = false, // 没分配的码点（LB30b）
    pi: bool = false, // 一般类别 Pi / Pf（LB15a、LB15b、LB19）
    pf: bool = false,
    circle: bool = false, // U+25CC 虚线圆（LB28a 的 ◌）
    zwj_end: bool = false, // 最后一个码点是 ZWJ（LB8a）
};

fn lb_raw(cp: u32) u32 {
    if ((cp >= 'a' and cp <= 'z') or (cp >= 'A' and cp <= 'Z')) return 0; // AL
    return value_of(lb_table, cp);
}

fn lb_unit(s: []const u8, at: usize, opts: LineBreakOptions) LbUnit {
    if (at >= s.len) return .{ .start = at, .end = at, .c = .none };
    const d = decode(s[at..]);
    const v = lb_raw(d.cp);
    const base = (v & 63) as u8 as Lb;
    var u = LbUnit{ .start = at, .end = at + d.len, .c = base, .ea = (v >> 6) & 1 == 1, .pict = (v >> 7) & 1 == 1 };
    if (base == .cj) u.c = if (opts.cj_loose) .id else .ns; // LB1 的 CJ：按选项
    if (opts.keep_hangul and (base == .jl or base == .jv or base == .jt or base == .h2 or base == .h3)) u.c = .al;
    u.zwj_end = base == .zwj;
    if (base == .cm or base == .zwj) { // LB10：当 U+0041 A
        u.c = .al;
        u.ea = false;
        u.pict = false;
    } else if (base == .qu) {
        const g = category(d.cp);
        u.pi = g == .pi;
        u.pf = g == .pf;
    } else if (d.cp == 0x25CC) {
        u.circle = true;
    } else if (u.pict) {
        u.cn = category(d.cp) == .cn;
    }
    if (base == .bk or base == .cr or base == .lf or base == .nl or base == .sp or base == .zw) return u;
    while (u.end < s.len) { // LB9
        const e = decode(s[u.end..]);
        const c = (lb_raw(e.cp) & 63) as u8 as Lb;
        if (c != .cm and c != .zwj) break;
        u.end += e.len;
        u.zwj_end = c == .zwj;
    }
    return u;
}

fn lb_in(c: Lb, set: []const Lb) bool {
    for x in set {
        if (c == x) return true;
    }
    return false;
}

// 能换行的地方：pos 前面能断；mandatory 是必须断（硬换行之后，末尾也算，LB3）
pub const Break = struct {
    pos: usize,
    mandatory: bool,
};

// 一个一个地给出能换行的地方（UAX #14 的默认规则 LB2～LB31，Unicode 17）。不分配：往前的上下文记在状态里，
// 往后最多看两个单位（LB15b、LB15c、LB19a、LB25、LB28a）。东亚的属性、类的解析照默认的来（不按语言定制）
pub const LineBreaks = struct {
    s: []const u8,
    opts: LineBreakOptions = .{},
    u: LbUnit = .{ .start = 0, .end = 0, .c = .none }, // 上一个单位：下一个断点在它后面找
    started: bool = false,
    done: bool = false,
    pp: Lb = .none, // u 前面那个单位的类（none 是 sot）
    pp_ea: bool = false,
    pp_circle: bool = false,
    before_sp: Lb = .none, // 到 u 为止最后一个不是 SP 的单位的类（SP* 的规则：LB8、LB14、LB16、LB17）
    open_quote: bool = false, // 那个单位是 LB15a 的开引号（Pi 的 QU，前面是 sot / BK / CR / LF / NL / OP / QU / GL / SP / ZW）
    num: u8 = 0, // LB25：1 是在 NU (SY | IS)* 里，2 是 NU (SY | IS)* (CL | CP) 之后
    ri: usize = 0, // 到 u 为止连着的 RI 单位的个数（LB30a）

    pub fn next(self: *LineBreaks) ?Break {
        if (self.done or self.s.len == 0) return null;
        if (!self.started) {
            self.started = true;
            self.u = lb_unit(self.s, 0, self.opts);
            self.note(self.u, .none);
        }
        while (self.u.end < self.s.len) {
            const v = lb_unit(self.s, self.u.end, self.opts);
            const r = self.rule(v);
            self.note(v, self.u.c);
            self.pp = self.u.c;
            self.pp_ea = self.u.ea;
            self.pp_circle = self.u.circle;
            self.u = v;
            if (r != 0) return .{ .pos = v.start, .mandatory = r == 2 };
        }
        self.done = true;
        return .{ .pos = self.s.len, .mandatory = true }; // LB3
    }

    // 走到 v（它前面的单位的类是 before，开头是 none）：更新往前看的状态
    fn note(self: *LineBreaks, v: LbUnit, before: Lb) void {
        if (v.c != .sp) {
            self.before_sp = v.c;
            self.open_quote = v.c == .qu
                and v.pi
                and lb_in(before, &.{ .none, .bk, .cr, .lf, .nl, .op, .qu, .gl, .sp, .zw });
        }
        if (v.c == .nu) {
            self.num = 1;
        } else if (self.num == 1 and (v.c == .sy or v.c == .is)) {
            self.num = 1;
        } else if (self.num == 1 and (v.c == .cl or v.c == .cp)) {
            self.num = 2;
        } else {
            self.num = 0;
        }
        self.ri = if (v.c == .ri) (if (before == .ri) self.ri + 1 else 1) else 0;
    }

    // u 和 v 之间：0 不断、1 能断、2 必须断（规则按 UAX #14 第 6 节的顺序，先对上的算）
    fn rule(self: *const LineBreaks, v: LbUnit) u8 {
        const s = self.s;
        const u = self.u;
        const a = u.c;
        const b = v.c;
        if (a == .bk) return 2; // LB4
        if (a == .cr and b == .lf) return 0; // LB5
        if (a == .cr or a == .lf or a == .nl) return 2;
        if (b == .bk or b == .cr or b == .lf or b == .nl) return 0; // LB6
        if (b == .sp or b == .zw) return 0; // LB7
        const last = if (a == .sp) self.before_sp else a; // 跳过空格往前看的那个（X SP* 的规则）
        if (last == .zw) return 1; // LB8
        if (u.zwj_end) return 0; // LB8a
        if (a == .wj or b == .wj) return 0; // LB11
        if (a == .gl) return 0; // LB12
        if (b == .gl and !lb_in(a, &.{ .sp, .ba, .hy, .hh })) return 0; // LB12a
        if (lb_in(b, &.{ .cl, .cp, .ex, .sy })) return 0; // LB13
        if (last == .op) return 0; // LB14
        if (self.open_quote) return 0; // LB15a
        if (b == .qu
                and v.pf
                and lb_in(lb_unit(s, v.end, self.opts).c, &.{
                    .sp, .gl, .wj, .cl, .qu, .cp, .ex, .is, .sy, .bk, .cr, .lf, .nl, .zw, .none
                }))
            return 0; // LB15b
        if (a == .sp and b == .is and lb_unit(s, v.end, self.opts).c == .nu) return 1; // LB15c
        if (b == .is) return 0; // LB15d
        if ((last == .cl or last == .cp) and b == .ns) return 0; // LB16
        if (last == .b2 and b == .b2) return 0; // LB17
        if (a == .sp) return 1; // LB18
        if (b == .qu and !v.pi) return 0; // LB19
        if (a == .qu and !u.pf) return 0;
        if (b == .qu and !u.ea) return 0; // LB19a
        if (b == .qu and !lb_unit(s, v.end, self.opts).ea) return 0;
        if (a == .qu and !v.ea) return 0;
        if (a == .qu and (self.pp == .none or !self.pp_ea)) return 0;
        if (a == .cb or b == .cb) return 1; // LB20
        if ((a == .hy or a == .hh)
                and (b == .al or b == .hl)
                and lb_in(self.pp, &.{ .none, .bk, .cr, .lf, .nl, .sp, .zw, .cb, .gl }))
            return 0; // LB20a
        if (lb_in(b, &.{ .ba, .hh, .hy, .ns }) or a == .bb) return 0; // LB21
        if (self.pp == .hl and (a == .hy or a == .hh) and b != .hl) return 0; // LB21a
        if (a == .sy and b == .hl) return 0; // LB21b
        if (b == .in) return 0; // LB22
        const a_letter = a == .al or a == .hl;
        const b_letter = b == .al or b == .hl;
        if ((a_letter and b == .nu) or (a == .nu and b_letter)) return 0; // LB23
        if (a == .pr and lb_in(b, &.{ .id, .eb, .em })) return 0; // LB23a
        if (lb_in(a, &.{ .id, .eb, .em }) and b == .po) return 0;
        if (((a == .pr or a == .po) and b_letter) or (a_letter and (b == .pr or b == .po))) return 0; // LB24
        if (self.num == 2 and (b == .po or b == .pr)) return 0; // LB25：NU (SY | IS)* (CL | CP) × (PO | PR)
        if (self.num == 1 and (b == .po or b == .pr or b == .nu)) return 0; // NU (SY | IS)* × (PO | PR | NU)
        if ((a == .po or a == .pr) and b == .op) {
            const w = lb_unit(s, v.end, self.opts);
            if (w.c == .nu or (w.c == .is and lb_unit(s, w.end, self.opts).c == .nu)) return 0;
        }
        if ((a == .po or a == .pr or a == .hy or a == .is) and b == .nu) return 0;
        if (a == .jl and lb_in(b, &.{ .jl, .jv, .h2, .h3 })) return 0; // LB26
        if ((a == .jv or a == .h2) and (b == .jv or b == .jt)) return 0;
        if ((a == .jt or a == .h3) and b == .jt) return 0;
        const korean: []const Lb = &.{ .jl, .jv, .jt, .h2, .h3 };
        if ((lb_in(a, korean) and b == .po) or (a == .pr and lb_in(b, korean))) return 0; // LB27
        if (a_letter and b_letter) return 0; // LB28
        const a_ak = a == .ak or a == .as_ or u.circle; // LB28a
        const b_ak = b == .ak or b == .as_ or v.circle;
        if (a == .ap and b_ak) return 0;
        if (a_ak and (b == .vf or b == .vi)) return 0;
        if ((self.pp == .ak or self.pp == .as_ or self.pp_circle) and a == .vi and (b == .ak or v.circle)) return 0;
        if (a_ak and b_ak and lb_unit(s, v.end, self.opts).c == .vf) return 0;
        if (a == .is and b_letter) return 0; // LB29
        if ((a_letter or a == .nu) and b == .op and !v.ea) return 0; // LB30
        if (a == .cp and !u.ea and (b_letter or b == .nu)) return 0;
        if (a == .ri and b == .ri and self.ri % 2 == 1) return 0; // LB30a
        if (b == .em and (a == .eb or (u.pict and u.cn))) return 0; // LB30b
        return 1; // LB31
    }
};

pub fn line_breaks(s: []const u8) LineBreaks {
    return .{ .s };
}

// 同 line_breaks，按语言定制（日文的严 / 松、韩文按空格）
pub fn line_breaks_with(s: []const u8, opts: LineBreakOptions) LineBreaks {
    return .{ .s, .opts };
}

// ---------------------------------------------------------------- 规范化（UAX #15）

// nfc / nfd：规范的合成 / 分解；nfkc / nfkd：兼容的（全角、上标、连字这类也换成普通的：NFKC 是标识符、搜索用的）
pub const Form = enum { nfc, nfd, nfkc, nfkd };

// 谚文音节按算法分解、组合（UAX #15 第 3.12 节的常量）
const s_base: u32 = 0xAC00;
const l_base: u32 = 0x1100;
const v_base: u32 = 0x1161;
const t_base: u32 = 0x11A7;
const l_count: u32 = 19;
const v_count: u32 = 21;
const t_count: u32 = 28;
const n_count: u32 = 588; // v_count * t_count
const s_count: u32 = 11172; // l_count * n_count

// 规范合并类：跟在基字后面的记号按它排先后；0 是不参加排的（基字）
pub fn combining_class(cp: u32) u8 {
    return ccc(cp) as u8;
}

fn ccc(cp: u32) u32 {
    if (cp < 0x300) return 0;
    return value_of(ccc_table, cp);
}

// 快速否定：能当合成的后一个的、能拆的码点各散进一张位表，不在里面的不用二分（整形时一个字问一次，绝大多数都不能）
const Bits = [256]u64;

fn spread(cp: u32) u32 {
    return (cp *% 0x9e3779b1) >> 18; // 14 位
}

fn seen_in(bits: *const Bits, cp: u32) bool {
    const h = spread(cp);
    return bits[(h >> 6) as usize] >> (h & 63) as u6 & 1 != 0;
}

fn mark_all(t: []const u8, from: usize, step: usize, n: usize) Bits {
    var bits: Bits = undefined;
    for *w in bits { w.* = 0; }
    for i in [0..n) {
        const h = spread(mem.int_at(u32, t, from + i * step, .little));
        bits[(h >> 6) as usize] |= (1 as u64) << (h & 63) as u6;
    }
    return bits;
}

const seconds = comptime mark_all(comp_table, 4, 12, comp_table.len / 12);
const splittable = comptime mark_all(decomp_table, 4, 8, mem.int_at(u32, decomp_table, 0, .little) as usize);

// 规范分解拆一步：ệ → ẹ + ̂（拆到底是 normalize 的 .nfd）；只换成一个字的 second 是 0；不能拆是 null
pub const Split = struct { first: u32, second: u32 };

pub fn decompose_once(cp: u32) ?Split {
    if (cp >= s_base and cp < s_base + s_count) {
        const i = cp - s_base;
        if (i % t_count != 0) return .{ .first = cp - i % t_count, .second = t_base + i % t_count };
        return .{ .first = l_base + i / n_count, .second = v_base + (i % n_count) / t_count };
    }
    if (cp < 0xc0 or !seen_in(&splittable, cp)) return null;
    const x = map_lookup(decomp1_table, cp) ?? map_lookup(decomp_table, cp) ?? return null;
    return .{ .first = x.at(0), .second = if (x.len > 1) x.at(1) else 0 };
}

// 一个码点的规范（compat 时是兼容）分解（递归到底）追加到 out
fn decompose_into(a: mem.Allocator, out: *collections.RawList(u32), cp: u32, compat: bool) void {
    if (cp >= s_base and cp < s_base + s_count) {
        const i = cp - s_base;
        out.push(a, l_base + i / n_count);
        out.push(a, v_base + (i % n_count) / t_count);
        if (i % t_count != 0) (out.push(a, t_base + i % t_count));
        return;
    }
    if (compat and cp >= 0xA0) { // 最小的是 U+00A0（不换行的空格 → 空格）
        if (map_lookup(kdecomp_table, cp)) |seq| {
            for k in [0..seq.len) { (out.push(a, seq.at(k))); }
            return;
        }
    }
    if (cp >= 0xC0) {
        if (map_lookup(decomp_table, cp)) |seq| {
            for k in [0..seq.len) { (out.push(a, seq.at(k))); }
            return;
        }
    }
    out.push(a, cp);
}

// 两个码点能合成的（主合成字）；不能是 null
pub fn compose(first: u32, second: u32) ?u32 {
    if (first >= l_base and first < l_base + l_count and second >= v_base and second < v_base + v_count)
        return s_base + ((first - l_base) * v_count + (second - v_base)) * t_count;
    if (first >= s_base
            and first < s_base + s_count
            and (first - s_base) % t_count == 0
            and second > t_base
            and second < t_base + t_count)
        return first + (second - t_base);
    if (!seen_in(&seconds, second)) return null;
    var lo: usize = 0;
    var hi: usize = comp_table.len / 12;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const a = mem.int_at(u32, comp_table, mid * 12, .little);
        const b = mem.int_at(u32, comp_table, mid * 12 + 4, .little);
        if (first < a or (first == a and second < b)) hi = mid
        else if (first > a or second > b) lo = mid + 1
        else return mem.int_at(u32, comp_table, mid * 12 + 8, .little);
    }
    return null;
}

// 规范化成 NFC / NFKC（合成）或 NFD / NFKD（分解）；新分配的一份，用完 mem.free。全是 ASCII 时直接拷
pub fn normalize(a: mem.Allocator, s: []const u8, form: Form) ![]u8 {
    const compat = form == .nfkc or form == .nfkd;
    var all_ascii = true;
    for b in s { if (b >= 0x80) all_ascii = false; }
    if (all_ascii) return mem.dupe(a, u8, s);
    var cps: collections.RawList(u32) = .{};
    defer cps.deinit(a);
    var it = chars(s);
    while (it.next()) |cp| (decompose_into(a, &cps, cp, compat));
    // 规范排序：连着的非起始字符按组合类稳定地排（插入排序，一段通常就一两个）
    const xs = cps.items;
    var i: usize = 1;
    while (i < xs.len) : (i += 1) {
        const c = ccc(xs[i]);
        if (c == 0) continue;
        var j = i;
        while (j > 0 and ccc(xs[j - 1]) > c) : (j -= 1) {
            const t = xs[j];
            xs[j] = xs[j - 1];
            xs[j - 1] = t;
        }
    }
    var out: collections.RawList(u8) = .{};
    errdefer out.deinit(a);
    if (form == .nfd or form == .nfkd) {
        for cp in xs { (push_utf8(a, &out, cp)); }
        return out.to_owned_slice(a);
    }
    // 规范合成：起始字符和后面没被挡住的字符能合成就合成（中间有组合类 0 或不小于它的字符就挡住了）
    var n: usize = 0; // 合成后的放在 xs 的前面
    var starter: ?usize = null;
    var last_ccc: u32 = 0;
    for cp in xs {
        const c = ccc(cp);
        if (starter) |st| {
            const adjacent = n == st + 1;
            if (adjacent or (last_ccc != 0 and last_ccc < c)) {
                if (compose(xs[st], cp)) |m| {
                    xs[st] = m;
                    continue;
                }
            }
        }
        if (c == 0) starter = n;
        last_ccc = c;
        xs[n] = cp;
        n += 1;
    }
    for cp in xs[0..n] { (push_utf8(a, &out, cp)); }
    return out.to_owned_slice(a);
}

// ---------------------------------------------------------------- 大小写

fn map_case(
    a: mem.Allocator, s: []const u8, t: []const u8, ascii_lo: u8, ascii_hi: u8, ascii_delta: i32, turkic: bool
) ![]u8 {
    var out: collections.RawList(u8) = .{};
    errdefer out.deinit(a);
    out.ensure_capacity(a, s.len);
    const lower = t.ptr == lower_table.ptr;
    var drop_dot = false; // 土耳其语的小写：I 和后面的 U+0307 并成了 i，那个 U+0307 不要
    var it = chars(s);
    while (true) {
        const start = it.pos;
        const cp = it.next() ?? break;
        if (cp == 0x3A3 and lower and final_sigma(s, start, it.pos)) { // 词尾的 Σ 小写是 ς
            push_utf8(a, &out, 0x3C2);
            continue;
        }
        if (turkic) { // SpecialCasing.txt 里 tr / az 的几条
            if (lower and cp == 'I') {
                drop_dot = dot_follows(s, it.pos); // Before_Dot：İ 是 i，不然是 ı
                push_utf8(a, &out, if (drop_dot) 'i' else 0x131);
                continue;
            }
            if (lower and cp == 0x307 and drop_dot) {
                drop_dot = false;
                continue;
            }
            if (lower and cp == 0x130) { // İ → i
                out.push(a, 'i');
                continue;
            }
            if (!lower and cp == 'i') { // i → İ
                push_utf8(a, &out, 0x130);
                continue;
            }
        }
        if (cp < 0x80) {
            const b = cp as u8;
            out.push(a, if (b >= ascii_lo and b <= ascii_hi) ((b as i32) + ascii_delta) as u8 else b);
        } else if (map_lookup(t, cp)) |seq| {
            for k in [0..seq.len) { (push_utf8(a, &out, seq.at(k))); }
        } else {
            push_utf8(a, &out, cp);
        }
    }
    return out.to_owned_slice(a);
}

// Unicode 的 Final_Sigma（SpecialCasing.txt）：前面（跳过不管大小写的）是有大小写的字母、后面（同样跳过）不是
fn final_sigma(s: []const u8, start: usize, end: usize) bool {
    var i = start;
    var cased_before = false;
    while (i > 0) {
        var j = i - 1;
        while (j > 0 and s[j] & 0xC0 == 0x80) j -= 1; // 往回找码点的开头
        const cp = decode(s[j..]).cp;
        i = j;
        if (case_ignorable(cp)) continue;
        cased_before = cased(cp);
        break;
    }
    if (!cased_before) return false;
    var it = Chars{ .s, .pos = end };
    while (it.next()) |cp| {
        if (case_ignorable(cp)) continue;
        return !cased(cp);
    }
    return true;
}

fn cased(cp: u32) bool {
    const c = category(cp);
    return c == .lu or c == .ll or c == .lt;
}

// 不管大小写的（近似 Case_Ignorable：组合记号、格式字符、修饰字母和符号、撇号和几个点）
fn case_ignorable(cp: u32) bool {
    if (cp == '\'' or cp == '.' or cp == ':' or cp == 0xB7 or cp == 0x2019) return true;
    const c = category(cp);
    return c == .mn or c == .me or c == .cf or c == .lm or c == .sk;
}

// I 后面（隔着的组合类不是 0 和 230 的不算）紧跟着 U+0307（SpecialCasing 的 Before_Dot）
fn dot_follows(s: []const u8, from: usize) bool {
    var it = Chars{ .s, .pos = from };
    while (it.next()) |cp| {
        if (cp == 0x307) return true;
        const c = ccc(cp);
        if (c == 0 or c == 230) return false;
    }
    return false;
}

// 小写（完整的映射：一个字可能变几个，İ → i̇；词尾的 Σ 变 ς）；新分配的一份
pub fn to_lower(a: mem.Allocator, s: []const u8) ![]u8 {
    return map_case(a, s, lower_table, 'A', 'Z', 32, false);
}

// 大写（ß → SS、ﬁ → FI）；新分配的一份
pub fn to_upper(a: mem.Allocator, s: []const u8) ![]u8 {
    return map_case(a, s, upper_table, 'a', 'z', -32, false);
}

// 土耳其语 / 阿塞拜疆语的小写：I → ı、İ → i、I 加 U+0307 → i；别的同 to_lower
pub fn to_lower_turkic(a: mem.Allocator, s: []const u8) ![]u8 {
    return map_case(a, s, lower_table, 'A', 'Z', 32, true);
}

// 土耳其语 / 阿塞拜疆语的大写：i → İ；别的同 to_upper
pub fn to_upper_turkic(a: mem.Allocator, s: []const u8) ![]u8 {
    return map_case(a, s, upper_table, 'a', 'z', -32, true);
}

// 大小写折叠（CaseFolding 的 C + F：比较、查找用，不是给人看的小写）；新分配的一份
pub fn fold(a: mem.Allocator, s: []const u8) ![]u8 {
    return map_case(a, s, fold_table, 'A', 'Z', 32, false);
}

// 折叠后的码点一个一个地给（不分配）
const Folded = struct {
    it: Chars,
    seq: ?Seq = null,
    k: usize = 0,

    fn next(self: *Folded) ?u32 {
        if (self.seq) |seq| {
            if (self.k < seq.len) {
                self.k += 1;
                return seq.at(self.k - 1);
            }
            self.seq = null;
        }
        const cp = self.it.next() ?? return null;
        if (cp < 0x80) return if (cp >= 'A' and cp <= 'Z') cp + 32 else cp;
        if (map_lookup(fold_table, cp)) |seq| {
            self.seq = seq;
            self.k = 1;
            return seq.at(0);
        }
        return cp;
    }
};

// 不分大小写地比（按大小写折叠，Straße 和 STRASSE 相等；不分配）
pub fn eql_fold(x: []const u8, y: []const u8) bool {
    var fx = Folded{ .it = chars(x) };
    var fy = Folded{ .it = chars(y) };
    while (true) {
        const a = fx.next();
        const b = fy.next();
        if (a == null and b == null) return true;
        if (a == null or b == null) return false;
        if (a != b) return false;
    }
}

// ---------------------------------------------------------------- 简单折叠（正则的 (?i)）

// 一对一的大小写折叠（CaseFolding 的 C；ß 这类折成几个字的不算，同 RE2 的 (?i)）
pub fn simple_fold(cp: u32) u32 {
    if (cp < 0x80) return if (cp >= 'A' and cp <= 'Z') cp + 32 else cp;
    if (map_lookup(fold_table, cp)) |seq| {
        if (seq.len == 1) return seq.at(0);
    }
    return cp;
}

// 一对一折叠的每一对（从、到）：先 A～Z → a～z，再是表里的
pub const FoldPairs = struct {
    i: usize = 0,

    pub fn next(self: *FoldPairs) ?[2]u32 {
        while (true) {
            const k = self.i;
            self.i += 1;
            if (k < 26) return .{ 'A' + (k as u32), 'a' + (k as u32) };
            const e = k - 26;
            if (e >= mem.int_at(u32, fold_table, 0, .little) as usize) return null;
            const v = mem.int_at(u32, fold_table, 4 + e * 8 + 4, .little);
            if (v & 0xFF != 1) continue;
            const n = mem.int_at(u32, fold_table, 0, .little) as usize;
            return .{
                mem.int_at(u32, fold_table, 4 + e * 8, .little),
                mem.int_at(u32, fold_table, 4 + n * 8 + ((v >> 8) as usize) * 4, .little)
            };
        }
    }
};

pub fn fold_pairs() FoldPairs {
    return .{};
}

// 和 cp 折叠成同一个码点的都放进 out（含 cp 自己，k → k K K（开尔文））；给出个数（最多 8 个，Unicode 里一组最多 4 个）
pub fn case_orbit(cp: u32, out: *[8]u32) usize {
    const target = simple_fold(cp);
    var n: usize = 1;
    out[0] = target;
    var it = fold_pairs();
    while (it.next()) |pair| {
        if (pair[1] == target and n < out.len) {
            out[n] = pair[0];
            n += 1;
        }
    }
    return n;
}

test "count_words：空白、标点不算；汉字一个字算一个" {
    try #expect(count_words("Hello, world! it's 3.14") == 4 and count_words("") == 0);
    try #expect(count_words("你好，world") == 3);
}

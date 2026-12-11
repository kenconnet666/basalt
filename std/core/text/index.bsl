//*
文字（std.md 第 5 节，自己写，参考 utf8proc、unicode-segmentation、ICU 的做法）：[]const u8 就是 UTF-8。

    var it = text.chars(s);
    while (it.next()) |cp| { … }               // 码点；不合法的字节给 U+FFFD
    var g = text.graphemes(s);
    while (g.next()) |cluster| { … }           // 字素（用户看到的“一个字”，UAX #29）
    const n = try text.normalize(a, s, .nfc);   // 规范化（UAX #15：.nfc / .nfd / .nfkc / .nfkd）
    const low = try text.to_lower(a, s);        // 完整的大小写映射（ß → SS 这类一对多的也对；土耳其语的是 to_lower_turkic）
    if (text.eql_fold(x, y)) { … }              // 不分大小写地比（大小写折叠，不分配）
    const w = text.width(s);                     // 终端里占几列
    if (text.category(cp) == .lu) { … }          // 一般类别；text.script(cp) 是文字的名字（"Greek"、"Han"……）

表从 Unicode 17.0 的字符数据库生成（tools/gen_ucd.py → 同目录的 *.bin，#embed_file 进来，二分查）；ASCII 走快路。
边界：解码照 Unicode 的规矩拒绝过长的编码、代理区和大于 U+10FFFF 的；大小写映射的上下文只看希腊文词尾的 Σ（Final_Sigma），
按语言的只有土耳其语 / 阿塞拜疆语（*_turkic），立陶宛语的保留点没做。
*//

import std.core.mem;
import std.core.collections;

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
    return .{ .s = s };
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
        return bad;
    }
    if (s.len < n) return bad;
    for (1..n) |i| {
        const b = s[i] as u32;
        if (b & 0xC0 != 0x80) return bad;
        cp = (cp << 6) | (b & 0x3F);
    }
    if (cp < min or cp > 0x10FFFF or (cp >= 0xD800 and cp < 0xE000)) return bad; // 过长的编码、太大、代理区
    return .{ .cp = cp, .len = n, .ok = true };
}

// 第一个不合法的字节在哪（都合法是 null）
pub fn first_invalid(s: []const u8) ?usize {
    var i: usize = 0;
    while (i < s.len) {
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

fn push_utf8(a: mem.Allocator, out: *collections.List(u8), cp: u32) mem.Error!void {
    var buf: [4]u8 = undefined;
    const n = encode(cp, &buf);
    try out.append_slice(a, buf[0..n]);
}

// ---------------------------------------------------------------- ASCII

// ASCII 的大写→小写（新分配的一份；非 ASCII 的字节照拷）
pub fn to_lower_ascii(a: mem.Allocator, s: []const u8) mem.Error![]u8 {
    const out = try mem.dupe(a, u8, s);
    for (out) |*c| if (c.* >= 'A' and c.* <= 'Z') c.* = c.* + 32;
    return out;
}

pub fn to_upper_ascii(a: mem.Allocator, s: []const u8) mem.Error![]u8 {
    const out = try mem.dupe(a, u8, s);
    for (out) |*c| if (c.* >= 'a' and c.* <= 'z') c.* = c.* - 32;
    return out;
}

// 不分 ASCII 大小写地比
pub fn eql_ignore_case_ascii(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, 0..) |x, i| {
        const y = b[i];
        const lx = if (x >= 'A' and x <= 'Z') x + 32 else x;
        const ly = if (y >= 'A' and y <= 'Z') y + 32 else y;
        if (lx != ly) return false;
    }
    return true;
}

// ---------------------------------------------------------------- 表（tools/gen_ucd.py 的格式）

const gcb_table = #embed_file("gcb.bin");
const width_table = #embed_file("width.bin");
const ccc_table = #embed_file("ccc.bin");
const decomp_table = #embed_file("decomp.bin");
const kdecomp_table = #embed_file("kdecomp.bin"); // 兼容分解里和规范分解不一样的
const comp_table = #embed_file("comp.bin");
const lower_table = #embed_file("lower.bin");
const upper_table = #embed_file("upper.bin");
const fold_table = #embed_file("fold.bin");
const gc_table = #embed_file("gc.bin");
const script_table_bin = #embed_file("script.bin");
const script_names = #embed_file("script_names.bin");

fn u32_at(b: []const u8, i: usize) u32 {
    return (b[i] as u32) | ((b[i + 1] as u32) << 8) | ((b[i + 2] as u32) << 16) | ((b[i + 3] as u32) << 24);
}

// 区间表：每条 8 字节（lo、hi | 值 << 21），按 lo 排好；没列的是 0
fn range_value(t: []const u8, cp: u32) u32 {
    var lo: usize = 0;
    var hi: usize = t.len / 8;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const first = u32_at(t, mid * 8);
        const packed = u32_at(t, mid * 8 + 4);
        if (cp < first) hi = mid else if (cp > (packed & 0x1FFFFF)) lo = mid + 1 else return packed >> 21;
    }
    return 0;
}

// 映射表里的一串码点（池里的 [start, start + len)）
const Seq = struct {
    t: []const u8,
    start: usize,
    len: usize,

    fn at(self: Seq, i: usize) u32 {
        return u32_at(self.t, self.start + i * 4);
    }
};

// 映射表：u32 条数，n 条（码点、起点 << 8 | 个数），后面是码点池
fn map_lookup(t: []const u8, cp: u32) ?Seq {
    const n = u32_at(t, 0) as usize;
    var lo: usize = 0;
    var hi: usize = n;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const key = u32_at(t, 4 + mid * 8);
        if (cp < key) hi = mid else if (cp > key) lo = mid + 1 else {
            const v = u32_at(t, 4 + mid * 8 + 4);
            return Seq{ .t = t, .start = 4 + n * 8 + ((v >> 8) as usize) * 4, .len = (v & 0xFF) as usize };
        }
    }
    return null;
}

// ---------------------------------------------------------------- 一般类别、文字（正则的 \p{…} 也用）

// 一般类别（Unicode 的两个字母的分类，小写；没分配的码点是 cn）。顺序就是 gc.bin 里的值
pub const Category = enum(u8) { cn, lu, ll, lt, lm, lo, mn, mc, me, nd, nl, no, pc, pd, ps, pe, pi, pf, po, sm, sc, sk, so, zs, zl, zp, cc, cf, cs, co };

pub fn category(cp: u32) Category {
    return range_value(gc_table, cp) as u8 as Category;
}

// 码点属于哪种文字（Scripts.txt 的长名字："Latin"、"Greek"、"Han"、"Common"……）；没列的是 "Unknown"
pub fn script(cp: u32) []const u8 {
    const v = range_value(script_table_bin, cp);
    if (v == 0) return "Unknown";
    return script_name(v - 1) orelse "Unknown";
}

// 第 k 个文字的名字（script_names.bin 的第 k 行）
fn script_name(k: u32) ?[]const u8 {
    var line: u32 = 0;
    var start: usize = 0;
    for (script_names, 0..) |c, i| {
        if (c != 10) continue; // 换行
        if (line == k) return script_names[start..i];
        line += 1;
        start = i + 1;
    }
    return null;
}

// 码点的闭区间
pub const Range = struct { lo: u32, hi: u32 };

// 区间表里的一段：[lo, hi] 的码点都是 value
pub const TableRange = struct { lo: u32, hi: u32, value: u32 };

// 按码点从小到大走一张区间表（不用分配，编译期也能跑；表里没列的码点值是 0）
pub const TableIter = struct {
    t: []const u8,
    i: usize = 0,

    pub fn next(self: *TableIter) ?TableRange {
        if (self.i * 8 >= self.t.len) return null;
        const lo = u32_at(self.t, self.i * 8);
        const packed = u32_at(self.t, self.i * 8 + 4);
        self.i += 1;
        return .{ .lo = lo, .hi = packed & 0x1FFFFF, .value = packed >> 21 };
    }
};

// 一般类别的区间：value 是 Category 的序号（没分配的码点 cn 不在里面）。正则编 \p{L} 这类用
pub fn category_table() TableIter {
    return .{ .t = gc_table };
}

// 文字的区间：value 是 script_id 给的编号
pub fn script_table() TableIter {
    return .{ .t = script_table_bin };
}

// 文字的编号（名字不分大小写，"greek" 也行）；没有这个文字是 null
pub fn script_id(name: []const u8) ?u32 {
    var k: u32 = 0;
    var start: usize = 0;
    for (script_names, 0..) |c, i| { // 一行一个，走一遍
        if (c != 10) continue;
        if (eql_ignore_case_ascii(script_names[start..i], name)) return k + 1;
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
    const v = range_value(width_table, cp);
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
        const gb = if (cp == '\r') gb_cr else if (cp == '\n') gb_lf else if (cp < 0x20 or cp == 0x7F) gb_control else gb_other;
        return .{ .gb = gb, .pict = false, .incb = 0 };
    }
    const v = range_value(gcb_table, cp);
    return .{ .gb = v & 15, .pict = (v >> 4) & 1 == 1, .incb = (v >> 5) & 3 };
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
    return .{ .s = s };
}

// 字素的个数
pub fn count_graphemes(s: []const u8) usize {
    var g = graphemes(s);
    var n: usize = 0;
    while (g.next()) |_| n += 1;
    return n;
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

fn ccc(cp: u32) u32 {
    if (cp < 0x300) return 0;
    return range_value(ccc_table, cp);
}

// 一个码点的规范（compat 时是兼容）分解（递归到底）追加到 out
fn decompose_into(a: mem.Allocator, out: *collections.List(u32), cp: u32, compat: bool) mem.Error!void {
    if (cp >= s_base and cp < s_base + s_count) {
        const i = cp - s_base;
        try out.push(a, l_base + i / n_count);
        try out.push(a, v_base + (i % n_count) / t_count);
        if (i % t_count != 0) try out.push(a, t_base + i % t_count);
        return;
    }
    if (compat and cp >= 0xA0) { // 最小的是 U+00A0（不换行的空格 → 空格）
        if (map_lookup(kdecomp_table, cp)) |seq| {
            for (0..seq.len) |k| try out.push(a, seq.at(k));
            return;
        }
    }
    if (cp >= 0xC0) {
        if (map_lookup(decomp_table, cp)) |seq| {
            for (0..seq.len) |k| try out.push(a, seq.at(k));
            return;
        }
    }
    try out.push(a, cp);
}

// 两个码点能合成的（主合成字）；不能是 null
fn compose(first: u32, second: u32) ?u32 {
    if (first >= l_base and first < l_base + l_count and second >= v_base and second < v_base + v_count)
        return s_base + ((first - l_base) * v_count + (second - v_base)) * t_count;
    if (first >= s_base and first < s_base + s_count and (first - s_base) % t_count == 0 and second > t_base and second < t_base + t_count)
        return first + (second - t_base);
    var lo: usize = 0;
    var hi: usize = comp_table.len / 12;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const a = u32_at(comp_table, mid * 12);
        const b = u32_at(comp_table, mid * 12 + 4);
        if (first < a or (first == a and second < b)) hi = mid else if (first > a or second > b) lo = mid + 1 else return u32_at(comp_table, mid * 12 + 8);
    }
    return null;
}

// 规范化成 NFC / NFKC（合成）或 NFD / NFKD（分解）；新分配的一份，用完 mem.free。全是 ASCII 时直接拷
pub fn normalize(a: mem.Allocator, s: []const u8, form: Form) mem.Error![]u8 {
    const compat = form == .nfkc or form == .nfkd;
    var ascii = true;
    for (s) |b| if (b >= 0x80) ascii = false;
    if (ascii) return mem.dupe(a, u8, s);
    var cps: collections.List(u32) = .{};
    defer cps.deinit(a);
    var it = chars(s);
    while (it.next()) |cp| try decompose_into(a, &cps, cp, compat);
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
    var out: collections.List(u8) = .{};
    errdefer out.deinit(a);
    if (form == .nfd or form == .nfkd) {
        for (xs) |cp| try push_utf8(a, &out, cp);
        return out.to_owned_slice(a);
    }
    // 规范合成：起始字符和后面没被挡住的字符能合成就合成（中间有组合类 0 或不小于它的字符就挡住了）
    var n: usize = 0; // 合成后的放在 xs 的前面
    var starter: ?usize = null;
    var last_ccc: u32 = 0;
    for (xs) |cp| {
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
    for (xs[0..n]) |cp| try push_utf8(a, &out, cp);
    return out.to_owned_slice(a);
}

// ---------------------------------------------------------------- 大小写

fn map_case(a: mem.Allocator, s: []const u8, t: []const u8, ascii_lo: u8, ascii_hi: u8, ascii_delta: i32, turkic: bool) mem.Error![]u8 {
    var out: collections.List(u8) = .{};
    errdefer out.deinit(a);
    try out.ensure_capacity(a, s.len);
    const lower = t.ptr == lower_table.ptr;
    var drop_dot = false; // 土耳其语的小写：I 和后面的 U+0307 并成了 i，那个 U+0307 不要
    var it = chars(s);
    while (true) {
        const start = it.pos;
        const cp = it.next() orelse break;
        if (cp == 0x3A3 and lower and final_sigma(s, start, it.pos)) { // 词尾的 Σ 小写是 ς
            try push_utf8(a, &out, 0x3C2);
            continue;
        }
        if (turkic) { // SpecialCasing.txt 里 tr / az 的几条
            if (lower and cp == 'I') {
                drop_dot = dot_follows(s, it.pos); // Before_Dot：İ 是 i，不然是 ı
                try push_utf8(a, &out, if (drop_dot) 'i' else 0x131);
                continue;
            }
            if (lower and cp == 0x307 and drop_dot) {
                drop_dot = false;
                continue;
            }
            if (lower and cp == 0x130) { // İ → i
                try out.push(a, 'i');
                continue;
            }
            if (!lower and cp == 'i') { // i → İ
                try push_utf8(a, &out, 0x130);
                continue;
            }
        }
        if (cp < 0x80) {
            const b = cp as u8;
            try out.push(a, if (b >= ascii_lo and b <= ascii_hi) ((b as i32) + ascii_delta) as u8 else b);
        } else if (map_lookup(t, cp)) |seq| {
            for (0..seq.len) |k| try push_utf8(a, &out, seq.at(k));
        } else {
            try push_utf8(a, &out, cp);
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
    var it = Chars{ .s = s, .pos = end };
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
    var it = Chars{ .s = s, .pos = from };
    while (it.next()) |cp| {
        if (cp == 0x307) return true;
        const c = ccc(cp);
        if (c == 0 or c == 230) return false;
    }
    return false;
}

// 小写（完整的映射：一个字可能变几个，İ → i̇；词尾的 Σ 变 ς）；新分配的一份
pub fn to_lower(a: mem.Allocator, s: []const u8) mem.Error![]u8 {
    return map_case(a, s, lower_table, 'A', 'Z', 32, false);
}

// 大写（ß → SS、ﬁ → FI）；新分配的一份
pub fn to_upper(a: mem.Allocator, s: []const u8) mem.Error![]u8 {
    return map_case(a, s, upper_table, 'a', 'z', -32, false);
}

// 土耳其语 / 阿塞拜疆语的小写：I → ı、İ → i、I 加 U+0307 → i；别的同 to_lower
pub fn to_lower_turkic(a: mem.Allocator, s: []const u8) mem.Error![]u8 {
    return map_case(a, s, lower_table, 'A', 'Z', 32, true);
}

// 土耳其语 / 阿塞拜疆语的大写：i → İ；别的同 to_upper
pub fn to_upper_turkic(a: mem.Allocator, s: []const u8) mem.Error![]u8 {
    return map_case(a, s, upper_table, 'a', 'z', -32, true);
}

// 大小写折叠（CaseFolding 的 C + F：比较、查找用，不是给人看的小写）；新分配的一份
pub fn fold(a: mem.Allocator, s: []const u8) mem.Error![]u8 {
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
        const cp = self.it.next() orelse return null;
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
        if (a.? != b.?) return false;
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
            if (e >= u32_at(fold_table, 0) as usize) return null;
            const v = u32_at(fold_table, 4 + e * 8 + 4);
            if (v & 0xFF != 1) continue;
            const n = u32_at(fold_table, 0) as usize;
            return .{ u32_at(fold_table, 4 + e * 8), u32_at(fold_table, 4 + n * 8 + ((v >> 8) as usize) * 4) };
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

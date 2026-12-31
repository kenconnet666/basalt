//*
别的编码和 UTF-8 互转（std.md 第 5 节；2026-12-31 自己定的）：老的中文网页和邮件、Windows 上 Excel 存的 CSV、日文的 Shift_JIS……

    const s = charset.to_utf8(a, bytes);                       // 不知道是哪种：有 BOM 照它，是合法的 UTF-8 就是 UTF-8，不然猜一个
    const s = charset.decode(a, bytes, .gbk);                  // 知道的；认不出的字节写成 U+FFFD
    const cs = charset.Charset.from_name("gb2312") ?? .utf_8;  // 网页、邮件头上写的名字
    const back = try charset.encode(a, s, .gbk);               // 那种编码里没有的字是 error.not_in_charset（附着是哪个字）
    const back = try charset.encode(a, s, .gbk, .{ .missing = "?" });  // 或者写成别的
    var r = charset.Reader.init(a, file.reader(), .gbk);       // 大文件一段段地转：读 r.reader()
    defer r.deinit();

照 WHATWG 的编码标准（浏览器都是它）：gb2312、gbk 都按 GBK 认，iso-8859-1、ascii 按 windows-1252；gb18030 认全部 Unicode。
另加 cp437（老的 zip 里的名字）。表由 tools/gen/charset.py 生成；用到这个模块的程序多 180 KB。
encode 出来的 UTF-16 不带 BOM。
*//
import std.core.collections.{List};
import std.core.io;
import std.core.mem;
import std.core.text;
import std.core.text.ascii;

/// 哪种编码。次序同 labels.txt；from_name 认各种别名
pub const Charset = enum(u8) {
    utf_8, utf_16le, utf_16be, gbk, gb18030, big5, shift_jis, euc_jp, iso_2022_jp, euc_kr,
    windows_1252, windows_874, windows_1250, windows_1251, windows_1253, windows_1254, windows_1255, windows_1256,
    windows_1257, windows_1258,
    ibm437, ibm866, iso_8859_2, iso_8859_3, iso_8859_4, iso_8859_5, iso_8859_6, iso_8859_7, iso_8859_8, iso_8859_10,
    iso_8859_13, iso_8859_14,
    iso_8859_15, iso_8859_16, koi8_r, koi8_u, macintosh, x_mac_cyrillic,

    /// 正式的名字："GBK"、"Shift_JIS"、"windows-1252"
    pub fn name(self: Charset) []const u8 {
        var it = labels.split("\n");
        var i: usize = 0;
        while (it.next()) |line| : (i += 1) { if (i == self as usize) return line.before("\t"); }
        unreachable;
    }

    /// 照名字找，大小写、两头的空白不管："gb2312"、"latin1"、"cp932"；不认识的是 null
    @also_called("for_label", "lookup", "parse")
    pub fn from_name(label: []const u8) ?Charset {
        const want = label.trim();
        if (want.len == 0) return null;
        var it = labels.split("\n");
        var i: u8 = 0;
        while (it.next()) |line| : (i += 1) {
            const .{ .head = main, .tail = others } = line.split_once("\t") ?? break;
            if (ascii.eql_ignore_case(main, want)) return i as Charset;
            var other = others.split(" ");
            while (other.next()) |x| { if (x.len != 0 and ascii.eql_ignore_case(x, want)) return i as Charset; }
        }
        return null;
    }
};

const labels = #embed_file("labels.txt");
const gb18030_index = #embed_file("gb18030.bin");
const gb18030_ranges = #embed_file("gb18030_ranges.bin");
const big5_index = #embed_file("big5.bin");
const big5_plane2 = #embed_file("big5_plane2.bin");
const jis0208_index = #embed_file("jis0208.bin");
const jis0212_index = #embed_file("jis0212.bin");
const euc_kr_index = #embed_file("euc_kr.bin");
const single_index = #embed_file("single.bin");

fn word(table: []const u8, i: usize) u32 {
    return if (i * 2 + 2 <= table.len) mem.int_at(u16, table, i * 2, .little) as u32 else 0;
}

// ---------------------------------------------------------------- 转成 UTF-8

/// 整段转成 UTF-8（新分配的）。开头有 BOM 的照 BOM，不管 from 说是什么；认不出的字节写成 U+FFFD
pub fn decode(a: mem.Allocator, bytes: []const u8, from: Charset) []u8 {
    var out = List(u8).init(a);
    var d = Decoder{ .charset = from };
    d.push(&out, bytes, true);
    return out.to_owned_slice();
}

/// 不知道是哪种编码的一段字：猜出来再转（charset.guess）
pub fn to_utf8(a: mem.Allocator, bytes: []const u8) []u8 {
    return decode(a, bytes, guess(bytes));
}

/// 第一处认不出的字节在哪；都认得是 null（“是不是合法的 GBK”就是 charset.first_invalid(s, .gbk) == null）
pub fn first_invalid(bytes: []const u8, from: Charset) ?usize {
    var d = Decoder{ .charset = from };
    var i: usize = 0;
    while (i < bytes.len) {
        const x = d.step(bytes[i..], true);
        if (x.cp == bad) return i;
        i += x.used;
    }
    return null;
}

const bad = 0xffff_ffff; // 认不出
const none = 0xffff_fffe; // 换编码的记号（ISO-2022-JP），没有字

const Step = struct {
    used: usize = 0, // 用掉几个字节；0 是不够，等下一段
    cp: u32 = none,
    mark: u32 = 0, // 跟在后面的一个组合记号：Big5 里有四个字是两个码点
};

/// 一段一段地转：字可以断在两段中间
pub const Decoder = struct {
    charset: Charset, // 开头有 BOM 的，读到以后换成它说的
    wrong: usize = 0, // 认不出、写成 U+FFFD 的有几处
    fresh: bool = true, // 还没看过开头
    left: [4]u8 = undefined, // 上一段末尾没凑齐的
    left_len: usize = 0,
    mode: Mode = .ascii,
    just_changed: bool = false, // 刚换过编码、还没有字：连着换两次算错

    const Mode = enum { ascii, roman, katakana, kanji };

    /// 又来了一段：转出来的接在 out 后面。last 是没有下一段了（凑不齐的写成 U+FFFD）
    pub fn push(self: *Decoder, out: *List(u8), bytes: []const u8, last: bool) void {
        var rest = bytes;
        if (self.left_len != 0) {
            var room: [8]u8 = undefined;
            const old = self.left_len;
            mem.copy(room[0..], self.left[0..old]);
            const more = #min(rest.len, 4);
            mem.copy(room[old..], rest[0..more]);
            const all = room[0 .. old + more];
            const end = last and more == rest.len;
            if (self.waiting(all, end)) return;
            var i = self.skip_bom(all);
            while (i < old) {
                const x = self.step(all[i..], end);
                if (x.used == 0) return self.hold(all[i..]);
                self.put(out, x);
                i += x.used;
            }
            self.left_len = 0;
            rest = rest[i - old ..];
        } else {
            if (self.waiting(rest, last)) return;
            rest = rest[self.skip_bom(rest)..];
        }
        const plain = self.charset not in .{ .utf_16le, .utf_16be, .iso_2022_jp }; // 小于 0x80 的就是 ASCII
        while (rest.len != 0) {
            if (plain and rest[0] < 0x80) {
                var n: usize = 1;
                while (n + 8 <= rest.len and mem.int_at(u64, rest, n, .little) & 0x8080_8080_8080_8080 == 0) { n += 8; }
                while (n < rest.len and rest[n] < 0x80) { n += 1; }
                out.append_slice(rest[0..n]);
                rest = rest[n..];
                continue;
            }
            const x = self.step(rest, last);
            if (x.used == 0) return self.hold(rest);
            self.put(out, x);
            rest = rest[x.used..];
        }
    }

    // 开头不到 3 个字节、后面还有：等看清有没有 BOM
    fn waiting(self: *Decoder, s: []const u8, last: bool) bool {
        if (!self.fresh or last or s.len >= 3) return false;
        self.hold(s);
        return true;
    }

    fn hold(self: *Decoder, s: []const u8) void {
        mem.move(self.left[0..], s);
        self.left_len = s.len;
    }

    fn skip_bom(self: *Decoder, s: []const u8) usize {
        if (!mem.replace(&self.fresh, false)) return 0;
        const got = from_bom(s) ?? return 0;
        self.charset = got.charset;
        return got.len;
    }

    fn put(self: *Decoder, out: *List(u8), x: Step) void {
        if (x.cp == none) return;
        if (x.cp == bad) self.wrong += 1;
        var four: [4]u8 = undefined;
        out.append_slice(four[0..text.encode(if (x.cp == bad) 0xfffd else x.cp, &four)]);
        if (x.mark != 0) out.append_slice(four[0..text.encode(x.mark, &four)]);
    }

    fn step(self: *Decoder, s: []const u8, last: bool) Step {
        const b = s[0] as u32;
        return switch (self.charset) {
            .utf_8 => utf8_step(s, last),
            .utf_16le => utf16_step(s, last, .little),
            .utf_16be => utf16_step(s, last, .big),
            .gbk, .gb18030 => gb_step(s, last),
            .iso_2022_jp => self.jis_step(s, last),
            .big5, .shift_jis, .euc_jp, .euc_kr => two_step(self.charset, s, last),
            else => if (b < 0x80) .{ .used = 1, .cp = b }
                else .{ .used = 1, .cp = known(word(single_index, single_at(self.charset) + b - 0x80)) },
        };
    }

    // ISO-2022-JP：ESC 开头的记号换字符集，汉字是两个 0x21～0x7E
    fn jis_step(self: *Decoder, s: []const u8, last: bool) Step {
        const b = s[0] as u32;
        if (b == 0x1b) {
            if (s.len < 3 and !last and (s.len == 1 or s[1] == '$' or s[1] == '(')) return .{};
            const to: ?Mode = if (s.len < 3) null else switch (s[1] as u32 << 8 | s[2]) {
                0x2842 => .ascii,
                0x284a => .roman,
                0x2849 => .katakana,
                0x2440, 0x2442 => .kanji,
                else => null
            };
            // 不认识的：ESC 算错，后面的照原来的编码念
            self.mode = to ?? { self.just_changed = false; return .{ .used = 1, .cp = bad }; };
            return .{ .used = 3, .cp = if (mem.replace(&self.just_changed, true)) bad else none };
        }
        self.just_changed = false;
        switch (self.mode) {
            .ascii, .roman => {
                if (b >= 0x80 or b == 0x0e or b == 0x0f) return .{ .used = 1, .cp = bad };
                return .{
                    .used = 1,
                    .cp = if (self.mode == .ascii) b else if (b == 0x5c) 0xa5 else if (b == 0x7e) 0x203e else b
                };
            },
            .katakana => return .{ .used = 1, .cp = if (b in [0x21..0x5f]) 0xff61 - 0x21 + b else bad },
            .kanji => {
                if (b not in [0x21..0x7e]) return .{ .used = 1, .cp = bad };
                if (s.len < 2) return if (last) .{ .used = 1, .cp = bad } else .{};
                const c = s[1] as u32;
                if (c == 0x1b) return .{ .used = 1, .cp = bad };
                return .{
                    .used = 2,
                    .cp = if (c in [0x21..0x7e]) known(word(jis0208_index, (b - 0x21) * 94 + c - 0x21)) else bad
                };
            },
        }
    }
};

fn known(cp: u32) u32 { return if (cp == 0) bad else cp; }

fn single_at(cs: Charset) usize { return ((cs as usize) - (Charset.windows_1252 as usize)) * 128; }

fn utf8_step(s: []const u8, last: bool) Step {
    const b = s[0] as u32;
    if (b < 0x80) return .{ .used = 1, .cp = b };
    const n: usize = if (b in [0xc2..0xdf]) 2
        else if (b in [0xe0..0xef]) 3
        else if (b in [0xf0..0xf4]) 4
        else return .{ .used = 1, .cp = bad };
    // 第二个字节的范围挡住过长的、代理区、大于 U+10FFFF 的
    var low: u8 = switch (b) { 0xe0 => 0xa0, 0xf0 => 0x90, else => 0x80 };
    var high: u8 = switch (b) { 0xed => 0x9f, 0xf4 => 0x8f, else => 0xbf };
    var cp = b & (0x7f as u32 >> n as u5);
    for i in [1..n) {
        if (i == s.len) return if (last) .{ .used = i, .cp = bad } else .{};
        if (s[i] < low or s[i] > high) return .{ .used = i, .cp = bad };
        cp = cp << 6 | (s[i] & 0x3f) as u32;
        low = 0x80;
        high = 0xbf;
    }
    return .{ .used = n, .cp };
}

fn utf16_step(s: []const u8, last: bool, comptime order: mem.Endian) Step {
    if (s.len < 2) return if (last) .{ .used = s.len, .cp = bad } else .{};
    const u = mem.int_at(u16, s, 0, order) as u32;
    if (u not in [0xd800..0xdfff]) return .{ .used = 2, .cp = u };
    if (u >= 0xdc00) return .{ .used = 2, .cp = bad };
    if (s.len < 4) return if (last) .{ .used = s.len, .cp = bad } else .{};
    const v = mem.int_at(u16, s, 2, order) as u32;
    if (v not in [0xdc00..0xdfff]) return .{ .used = 2, .cp = bad };
    return .{ .used = 4, .cp = 0x10000 + ((u - 0xd800) << 10 | v - 0xdc00) };
}

fn gb_step(s: []const u8, last: bool) Step {
    const b = s[0] as u32;
    if (b < 0x80) return .{ .used = 1, .cp = b };
    if (b == 0x80) return .{ .used = 1, .cp = 0x20ac };
    if (b == 0xff) return .{ .used = 1, .cp = bad };
    if (s.len < 2) return if (last) .{ .used = 1, .cp = bad } else .{};
    const c = s[1] as u32;
    if (c in ['0'..'9']) {
        if (s.len >= 3 and s[2] not in [0x81..0xfe]) return .{ .used = 1, .cp = bad };
        if (s.len < 4) return if (last) .{ .used = s.len, .cp = bad } else .{};
        if (s[3] not in ['0'..'9']) return .{ .used = 1, .cp = bad };
        const at = (((b - 0x81) * 10 + c - '0') * 126 + s[2] - 0x81) * 10 + s[3] - '0';
        return .{ .used = 4, .cp = gb_range(at) };
    }
    const cp = if (c in [0x40..0x7e] or c in [0x80..0xfe]) known(word(
        gb18030_index, (b - 0x81) * 190 + c - (if (c < 0x7f) 0x40 else 0x41)
    ))
        else bad;
    return .{ .used = if (cp == bad and c < 0x80) 1 else 2, .cp };
}

// 四个字节的那部分：第几个 → 码点
fn gb_range(at: u32) u32 {
    if ((at > 39419 and at < 189000) or at > 1237575) return bad;
    if (at == 7457) return 0xe7c7;
    var i = gb18030_ranges.len / 8;
    while (i != 0) {
        i -= 1;
        const from = mem.int_at(u32, gb18030_ranges, i * 8, .little);
        if (from <= at) return mem.int_at(u32, gb18030_ranges, i * 8 + 4, .little) + at - from;
    }
    return bad;
}

// 一个或两个字节一个字的（EUC-JP 还有三个字节的）
fn two_step(cs: Charset, s: []const u8, last: bool) Step {
    const b = s[0] as u32;
    if (b < 0x80) return .{ .used = 1, .cp = b };
    if (cs == .shift_jis) {
        if (b == 0x80) return .{ .used = 1, .cp = 0x80 };
        if (b in [0xa1..0xdf]) return .{ .used = 1, .cp = 0xff61 - 0xa1 + b };
    }
    const lead = switch (cs) {
        .shift_jis => b in [0x81..0x9f] or b in [0xe0..0xfc],
        .euc_jp => b == 0x8e or b == 0x8f or b in [0xa1..0xfe],
        else => b in [0x81..0xfe]
    };
    if (!lead) return .{ .used = 1, .cp = bad };
    if (s.len < 2) return if (last) .{ .used = 1, .cp = bad } else .{};
    const c = s[1] as u32;
    var x = Step{ .used = 2, .cp = bad };
    switch (cs) {
        .big5 => if (c in [0x40..0x7e] or c in [0xa1..0xfe]) {
            const at = (b - 0x81) * 157 + c - (if (c < 0x7f) 0x40 else 0x62);
            switch (at) {
                1133, 1135 => { x.cp = 0xca; x.mark = if (at == 1133) 0x304 else 0x30c; },
                1164, 1166 => { x.cp = 0xea; x.mark = if (at == 1164) 0x304 else 0x30c; },
                else => x.cp = known(big5_cp(at)),
            }
        },
        .shift_jis => if (c in [0x40..0x7e] or c in [0x80..0xfc]) {
            const at = (b - (if (b < 0xa0) 0x81 else 0xc1)) * 188 + c - (if (c < 0x7f) 0x40 else 0x41);
            x.cp = if (at in [8836..10715]) 0xe000 - 8836 + at else known(word(jis0208_index, at)); // 用户自己造的字那一块
        },
        .euc_kr => if (c in [0x41..0xfe]) { x.cp = known(word(euc_kr_index, (b - 0x81) * 190 + c - 0x41)); },
        else => if (b == 0x8e) { if (c in [0xa1..0xdf]) x.cp = 0xff61 - 0xa1 + c; } else if (c in [0xa1..0xfe]) {
            if (b != 0x8f) x.cp = known(word(jis0208_index, (b - 0xa1) * 94 + c - 0xa1))
            else {
                if (s.len < 3) return if (last) .{ .used = 2, .cp = bad } else .{};
                const d = s[2] as u32;
                if (d in [0xa1..0xfe]) x.cp = known(word(jis0212_index, (c - 0xa1) * 94 + d - 0xa1));
                x.used = if (x.cp == bad and d < 0x80) 2 else 3;
                return x;
            }
        },
    }
    if (x.cp == bad and c < 0x80) x.used = 1; // 后面那个是 ASCII：只丢前一个，不吃掉人家的引号、换行
    return x;
}

fn big5_cp(at: usize) u32 {
    const low = word(big5_index, at);
    if (low == 0) return 0;
    return if (big5_plane2[at / 8] >> (at % 8) as u3 & 1 != 0) 0x20000 | low else low;
}

const Bom = struct { charset: Charset, len: usize };

fn from_bom(s: []const u8) ?Bom {
    if (s.starts_with("\xef\xbb\xbf")) return .{ .charset = .utf_8, .len = 3 };
    if (s.starts_with("\xff\xfe")) return .{ .charset = .utf_16le, .len = 2 };
    if (s.starts_with("\xfe\xff")) return .{ .charset = .utf_16be, .len = 2 };
    return null;
}

/// 包在一个 Reader 外面：从里面读出来的是 UTF-8
pub const Reader = struct {
    from: io.Reader,
    decoder: Decoder,
    out: List(u8), // 转好、还没给出去的
    given: usize = 0,
    done: bool = false,

    pub fn init(a: mem.Allocator, from: io.Reader, charset: Charset) Reader {
        return .{ .from, .decoder = .{ .charset }, .out = .init(a) };
    }

    pub fn deinit(self: *Reader) void { self.out.deinit(); }

    pub fn reader(self: *Reader) io.Reader { return self as io.Reader; }

    pub fn read(self: *Reader, buf: []u8) !usize {
        while (self.given == self.out.items.len) {
            if (self.done) return 0;
            self.out.clear();
            self.given = 0;
            var room: [16 * 1024]u8 = undefined;
            const n = try self.from.read(&room);
            self.done = n == 0;
            self.decoder.push(&self.out, room[0..n], self.done);
        }
        const n = #min(buf.len, self.out.items.len - self.given);
        mem.copy(buf, self.out.items[self.given..][0..n]);
        self.given += n;
        return n;
    }
};

// ---------------------------------------------------------------- 猜

/// 猜一段字是哪种编码：BOM、合法的 UTF-8 说了算；网页、XML 看开头写着的（<meta charset="gbk">）；别的照每种编码念一遍，看念出来像不像话（常用的汉字、假名、谚文有多少）。
/// 中文、日文、韩文、俄文认得出，剩下的都当 windows-1252。只看头一个不是 ASCII 的字节起的 64 KB；很短的（一两个字的文件名）可能猜错，知道的别猜
@also_called("detect", "sniff", "chardet")
pub fn guess(bytes: []const u8) Charset {
    if (from_bom(bytes)) |b| return b.charset;
    const window = 64 * 1024;
    const head = bytes[0..#min(bytes.len, window)];
    if (without_bom(head)) |cs| return cs;
    // 前面一大段全是 ASCII 的（带英文说明的数据、程序），从头一个不是的看起：它一定是一个字的开头
    var from: usize = 0;
    while (from + 8 <= bytes.len and mem.int_at(u64, bytes, from, .little) & 0x8080_8080_8080_8080 == 0) { from += 8; }
    while (from < bytes.len and bytes[from] < 0x80) { from += 1; }
    const s = if (from == bytes.len) head else bytes[from..#min(bytes.len, from + window)];
    if (is_utf8(s)) return if (s.contains("\x1b$B") or s.contains("\x1b$@")) .iso_2022_jp else .utf_8;
    if (declared(head)) |cs| return cs;
    var usual = #splat([328]u64, 0); // U+4E00～U+9FFF 里常用的
    var it = text.chars(common);
    while (it.next()) |c| {
        if (c >= 0x4e00) usual[(c - 0x4e00) / 64] |= (1 as u64) << (c % 64) as u6; // 分行写的，中间有换行
    }
    var best = Charset.windows_1252;
    var most: f64 = 0.2;
    for cs in [_]Charset{ .gbk, .big5, .shift_jis, .euc_jp, .euc_kr } {
        const x = likeness(s, cs, &usual);
        if (x > most) { most = x; best = cs; }
    }
    if (best != .windows_1252) return best;
    var high: usize = 0;
    var letters = [_]usize{ 0, 0 }; // 0xC0～0xDF、0xE0～0xFF：西里尔字母在这两段，哪段是小写两种编码正相反
    for c in s {
        if (c >= 0x80) high += 1;
        if (c >= 0xc0) letters[if (c < 0xe0) 0 else 1] += 1;
    }
    if (high >= 6 and (letters[0] + letters[1]) * 10 >= high * 9 and high * 2 > s.len)
        return if (letters[1] >= letters[0]) .windows_1251 else .koi8_r;
    // 一个常用字也没有，可是每两个字节正好是一个字、后一个都不是 ASCII：生僻的人名、地名
    return if (likeness(s, .gbk, &usual) == 0 and pairs(s)) .gbk else .windows_1252;
}

// 网页的 <meta charset=…>、XML 的 encoding="…"、CSS 的 @charset "…"：前 1024 个字节里写着的
fn declared(s: []const u8) ?Charset {
    const head = s[0..#min(s.len, 1024)];
    const start = head.trim_start();
    if (start.len == 0 or start[0] not in .{ '<', '@' }) return null;
    for key in [_][]const u8{ "charset", "encoding" } {
        const at = head.index_of_ignore_case(key) ?? continue;
        const rest = head[at + key.len ..].trim_start(" \t=\"'");
        const to = rest.index_of_any(" \t\"';>/?") ?? continue;
        if (Charset.from_name(rest[0..to])) |cs| return if (cs in .{ .utf_16le, .utf_16be }) null else cs; // 念得到这一行就不是 UTF-16
    }
    return null;
}

// 念出来的字里有多少像话的，0 到 1；念不通的是 -1
fn likeness(s: []const u8, cs: Charset, usual: *const [328]u64) f64 {
    var d = Decoder{ .charset = cs, .fresh = false };
    var n: usize = 0;
    var good: f64 = 0;
    var i: usize = 0;
    while (i < s.len) {
        const x = d.step(s[i..], false);
        if (x.used == 0) break; // 最后一个字切断了
        i += x.used;
        if (x.cp < 0x80) continue;
        n += 1;
        if (x.cp == bad) { d.wrong += 1; continue; }
        good += switch (cs) {
            .gbk, .big5 => if (x.cp in [0x4e00..0x9fff] and usual[(x.cp - 0x4e00) / 64] >> (x.cp % 64) as u6 & 1 != 0) 1
                else 0,
            .euc_kr => if (x.cp in [0xac00..0xd7a3]) 1 else -1,
            else => if (x.cp in [0x3040..0x309f]) 1.5
                else if (x.cp in [0x30a0..0x30ff]) 1
                else if (x.cp in [0xff61..0xff9f]) -0.5
                else 0,
        };
    }
    return if (d.wrong * 50 > n) -1 else good / n as f64;
}

fn pairs(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] < 0x80) { i += 1; continue; }
        if (i + 1 < s.len and s[i + 1] < 0xa1) return false;
        i += 2;
    }
    return i == s.len;
}

// 没有 BOM 的 UTF-16：字母、空格、换行多的话，隔一个字节就是一个 0
fn without_bom(s: []const u8) ?Charset {
    var count = [_]usize{ 0, 0 };
    for c, i in s, [0..) { if (c == 0) count[i % 2] += 1; }
    const half = s.len / 2;
    if (half < 2) return null;
    if (count[1] * 4 > half and count[0] * 20 < count[1]) return .utf_16le;
    if (count[0] * 4 > half and count[1] * 20 < count[0]) return .utf_16be;
    return null;
}

// 都合法；最后一个字可以是切断了的，前面得有过别的多字节的字
fn is_utf8(s: []const u8) bool {
    var many = false;
    var i: usize = 0;
    while (i < s.len) {
        const x = utf8_step(s[i..], false);
        if (x.used == 0) return many;
        if (x.cp == bad) return false;
        many = many or x.used > 1;
        i += x.used;
    }
    return true;
}

// 最常用的三百来个汉字，简体、繁体
const common =
    \\的一是不了在人有我他这个们中来上大为和国地到以说时要就出会可也你对生能而子那得于着下自之年过发后作里用道行所然家种事成方
    \\多经么去法学如都同现当没动面起看定天分还进好小部其些主样理心她本前开但因只从想实日军者意无力它与长把机十民第公此已工使情
    \\明性知全三又关点正业外将两高间由问很最重并物手应战向头文体政美相见被利什二等产或新己制身果加西斯月话合回特代内信表化老给
    \\世位次度门任常先海通教儿原东声提立及比员解水名真论处走义各入几口认条平系气题活尔更别打女变四神总何电数安少报才结反受目太
    \\量再感建务做接必场件计管期市直德资命山金指克许统区保至队形社便空决治展马科司五基眼书非则听白却界达光放强即像难且权思王象
    \\完设式色路记南品住告类求据程北边死张该交规万取拉格望觉术领共确传师观清今切院让识候带导争运這個們來為國說時對會過發後裡種
    \\經麼學現當沒動還進樣開實軍無與長機從關點業將兩間問戰頭體見產東聲員論處義幾認條氣題變總電數報結務場計資許區隊決馬書聽卻達
    \\強難權類據邊張該規萬術領確傳師觀讓識帶導爭運
;

// ---------------------------------------------------------------- 从 UTF-8 转出去

pub const EncodeOptions = struct {
    missing: ?[]const u8 = null, // 那种编码里没有的字写成什么（ASCII）；不写就是错误
};

/// UTF-8 → 那种编码（新分配的）。没有的字是 error.not_in_charset（附着是哪个字），给了 missing 就写它
pub fn encode(a: mem.Allocator, s: []const u8, to: Charset, o: EncodeOptions = .{}) ![]u8 {
    var out = List(u8).init(a);
    errdefer out.deinit();
    var e = Encoder{ .a, .to };
    defer if (e.back.len != 0) mem.free(a, e.back);
    var rest = s;
    while (rest.len != 0) {
        const d = text.decode(rest);
        rest = rest[d.len..];
        if (e.put(&out, d.cp)) continue;
        const instead = o.missing ?? { tell(d.cp, to); return error.not_in_charset; };
        for c in instead { _ = e.put(&out, c as u32); }
    }
    if (e.mode != .ascii) out.append_slice("\x1b(B");
    return out.to_owned_slice();
}

extern fn bs_error_about(text: [*]const u8, n: usize) void; // std.diag 的 error_about（这里在它下面，不依赖它）

fn tell(cp: u32, to: Charset) void {
    var room: [64]u8 = undefined;
    var four: [4]u8 = undefined;
    var n = text.encode(cp, &four);
    mem.copy(room[0..], four[0..n]);
    for part in [_][]const u8{ " isn't in ", to.name() } {
        mem.copy(room[n..], part);
        n += part.len;
    }
    bs_error_about(&room, n);
}

const Encoder = struct {
    a: mem.Allocator,
    to: Charset,
    back: []u16 = &.{}, // 码点 → 第几个加一；碰到头一个不是 ASCII 的字才造
    mode: Decoder.Mode = .ascii,

    // 写一个字；这种编码里没有是 false
    fn put(e: *Encoder, out: *List(u8), cp: u32) bool {
        switch (e.to) {
            .utf_8 => {
                var four: [4]u8 = undefined;
                out.append_slice(four[0..text.encode(cp, &four)]);
                return true;
            },
            .utf_16le, .utf_16be => {
                if (cp < 0x10000) e.unit(out, cp) else {
                    e.unit(out, 0xd800 + ((cp - 0x10000) >> 10));
                    e.unit(out, 0xdc00 + (cp - 0x10000 & 0x3ff));
                }
                return true;
            },
            .iso_2022_jp => return e.put_jis(out, cp),
            else => {},
        }
        if (cp < 0x80) { out.push(cp as u8); return true; }
        if (e.to as usize >= Charset.windows_1252 as usize) {
            for i in [0..128) {
                if (word(single_index, single_at(e.to) + i) != cp) continue;
                out.push((0x80 + i) as u8);
                return true;
            }
            return false;
        }
        const at = e.find(cp);
        switch (e.to) {
            .gbk, .gb18030 => {
                if (cp == 0xe5e5) return false; // 两边都有歧义，标准里不让写
                if (cp == 0x20ac and e.to == .gbk) { out.push(0x80); return true; }
                if (e.to == .gb18030) for old in &moved { if (old[0] == cp) { two(out, old[1]); return true; } }
                if (at) |i| two(out, (i / 190 + 0x81) << 8 | (i % 190) + (if (i % 190 < 0x3f) 0x40 else 0x41))
                else if (e.to == .gbk) return false
                else gb_four(out, cp);
            },
            .big5 => {
                const i = at ?? return false;
                two(out, (i / 157 + 0x81) << 8 | (i % 157) + (if (i % 157 < 0x3f) 0x40 else 0x62));
            },
            .euc_kr => { const i = at ?? return false; two(out, (i / 190 + 0x81) << 8 | (i % 190) + 0x41); },
            .euc_jp, .shift_jis => {
                const shift = e.to == .shift_jis;
                if (cp == 0xa5 or cp == 0x203e) { out.push(if (cp == 0xa5) '\\' else '~'); return true; }
                if (shift and cp == 0x80) { out.push(0x80); return true; }
                if (cp in [0xff61..0xff9f]) {
                    if (!shift) out.push(0x8e);
                    out.push((cp - 0xff61 + 0xa1) as u8);
                    return true;
                }
                const i = (if (cp == 0x2212) e.find(0xff0d) else at) ?? return false;
                if (!shift) { two(out, (i / 94 + 0xa1) << 8 | (i % 94) + 0xa1); return true; }
                two(
                    out,
                    (i / 188 + (if (i / 188 < 0x1f) 0x81
                        else 0xc1)) << 8 | (i % 188) + (if (i % 188 < 0x3f) 0x40 else 0x41)
                );
            },
            else => unreachable,
        }
        return true;
    }

    fn unit(e: *Encoder, out: *List(u8), u: u32) void {
        if (e.to == .utf_16le) out.append_int(u16, u as u16, .little) else out.append_int(u16, u as u16, .big);
    }

    fn put_jis(e: *Encoder, out: *List(u8), cp_in: u32) bool {
        var cp = cp_in;
        if (cp in .{ 0x0e, 0x0f, 0x1b }) return false; // 会被当成换编码的记号
        if (cp < 0x80 and (e.mode == .ascii or (e.mode == .roman and cp != 0x5c and cp != 0x7e))) {
            out.push(cp as u8);
            return true;
        }
        if (cp < 0x80) { e.change(out, .ascii); out.push(cp as u8); return true; }
        if (cp == 0xa5 or cp == 0x203e) {
            e.change(out, .roman);
            out.push(if (cp == 0xa5) 0x5c else 0x7e);
            return true;
        }
        if (cp == 0x2212) cp = 0xff0d;
        if (cp in [0xff61..0xff9f]) cp = full_katakana[cp - 0xff61] as u32; // 这里没有半角的片假名：写成全角的
        const i = e.find(cp) ?? return false;
        e.change(out, .kanji);
        two(out, (i / 94 + 0x21) << 8 | (i % 94) + 0x21);
        return true;
    }

    fn change(e: *Encoder, out: *List(u8), to: Decoder.Mode) void {
        if (e.mode == to) return;
        e.mode = to;
        out.append_slice(switch (to) {
            .ascii => "\x1b(B",
            .roman => "\x1b(J",
            .katakana => "\x1b(I",
            .kanji => "\x1b$B"
        });
    }

    // 这个码点是表里的第几个。有几处重的，取哪一个照标准
    fn find(e: *Encoder, cp: u32) ?u32 {
        const table: []const u8 = switch (e.to) {
            .gbk, .gb18030 => gb18030_index,
            .big5 => big5_index,
            .euc_kr => euc_kr_index,
            else => jis0208_index
        };
        if (cp >= 0x10000) {
            if (e.to != .big5 or cp >> 16 != 2) return null;
            for i in [5024 .. table.len / 2) { if (big5_cp(i) == cp) return i as u32; }
            return null;
        }
        if (e.back.len == 0) {
            e.back = mem.alloc(e.a, u16, 0x10000);
            for *x in e.back { x.* = 0; }
            // 从后往前：留下的是头一个
            var i = table.len / 2;
            while (i != 0) {
                i -= 1;
                if (e.to == .big5 and (i < 5024 or big5_cp(i) >> 16 != 0)) continue; // 香港增补字符集只读不写
                if (e.to == .shift_jis and i in [8272..8835]) continue;
                e.back[word(table, i)] = (i + 1) as u16;
            }
            if (e.to == .big5) for i2 in [5024 .. table.len / 2) { // 这几个取后一个
                if (word(table, i2) in .{ 0x2550, 0x255e, 0x2561, 0x256a, 0x5341, 0x5345 })
                    e.back[word(table, i2)] = (i2 + 1) as u16;
            }
            e.back[0] = 0; // 表里空着的
        }
        return if (e.back[cp] == 0) null else e.back[cp] as u32 - 1;
    }
};

fn two(out: *List(u8), x: u32) void {
    out.push((x >> 8) as u8);
    out.push((x & 0xff) as u8);
}

fn gb_four(out: *List(u8), cp: u32) void {
    var at: u32 = 7457;
    if (cp != 0xe7c7) {
        var i = gb18030_ranges.len / 8;
        while (i != 0) {
            i -= 1;
            const from = mem.int_at(u32, gb18030_ranges, i * 8 + 4, .little);
            if (from <= cp) { at = mem.int_at(u32, gb18030_ranges, i * 8, .little) + cp - from; break; }
        }
    }
    out.append_slice(&.{
        (at / 12600 + 0x81) as u8, (at / 1260 % 10 + '0') as u8, (at / 10 % 126 + 0x81) as u8, (at % 10 + '0') as u8
    });
}

// 2005 版把这几个私用区的字挪到了正式的码点上，老的码点照老的写
const moved = [_][2]u32{
    .{ 0xe81e, 0xfe59 },
    .{ 0xe826, 0xfe61 },
    .{ 0xe82b, 0xfe66 },
    .{ 0xe82c, 0xfe67 },
    .{ 0xe832, 0xfe6d },
    .{ 0xe843, 0xfe7e },
    .{ 0xe854, 0xfe90 }, .{ 0xe864, 0xfea0 }
};

// U+FF61～U+FF9F 的全角
const full_katakana = [_]u16{
    0x3002, 0x300c, 0x300d, 0x3001, 0x30fb, 0x30f2, 0x30a1, 0x30a3, 0x30a5, 0x30a7, 0x30a9, 0x30e3, 0x30e5, 0x30e7,
    0x30c3, 0x30fc,
    0x30a2, 0x30a4, 0x30a6, 0x30a8, 0x30aa, 0x30ab, 0x30ad, 0x30af, 0x30b1, 0x30b3, 0x30b5, 0x30b7, 0x30b9, 0x30bb,
    0x30bd, 0x30bf,
    0x30c1, 0x30c4, 0x30c6, 0x30c8, 0x30ca, 0x30cb, 0x30cc, 0x30cd, 0x30ce, 0x30cf, 0x30d2, 0x30d5, 0x30d8, 0x30db,
    0x30de, 0x30df,
    0x30e0, 0x30e1, 0x30e2, 0x30e4, 0x30e6, 0x30e8, 0x30e9, 0x30ea, 0x30eb, 0x30ec, 0x30ed, 0x30ef, 0x30f3, 0x309b,
    0x309c
};

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.hash.{crc32};
import std.core.random.{Random};

test "前面很长一段 ASCII 的也看得到后面的" {
    const a = testing.allocator();
    const long = "0123456789 abc\n".repeat(a, 20_000);
    defer mem.free(a, long);
    const s = [_][]const u8{ long, "\xd0\xd5\xc3\xfb,\xb9\xa4\xd7\xca\n" }.concat(a);
    defer mem.free(a, s);
    try #expect(guess(long) == .utf_8 and guess(s) == .gbk);
}

test "网页、XML 开头写着的" {
    for x in [_].{ []const u8, Charset }{
        .{ "\n<html><head><meta charset=big5><title>\xc4\xe3", .big5 },
        .{ "<META http-equiv='Content-Type' content='text/html; Charset=windows-1251'>\xc4\xe3", .windows_1251 },
        .{ "<?xml version='1.0' encoding = \"Shift_JIS\" ?><a>\xc4\xe3", .shift_jis },
        .{ "@charset \"euc-kr\";\xc4\xe3", .euc_kr },
        .{ "<meta charset=gbk>你好", .utf_8 }, // 写的是 GBK，其实是 UTF-8：信字节
        .{ "<meta charset=klingon>\xc4\xe3\xba\xc3", .gbk },
        .{ "charset=big5 \xc4\xe3\xba\xc3", .gbk }, // 不是网页
    } { try #expect(guess(x.0) == x.1); }
}

test "名字和别名" {
    try #expect(Charset.from_name("GB2312").! == .gbk
        and Charset.from_name(" latin1 ").! == .windows_1252
        and Charset.from_name("utf8").! == .utf_8);
    try #expect(Charset.from_name("x-mac-ukrainian").! == .x_mac_cyrillic and Charset.from_name("cp437").! == .ibm437);
    try #expect(Charset.from_name("") == null and Charset.from_name("klingon") == null);
    try #expect(Charset.gbk.name() == "GBK"
        and Charset.x_mac_cyrillic.name() == "x-mac-cyrillic"
        and Charset.koi8_r.name() == "KOI8-R");
    for f in #fields(Charset) {
        const cs = f.value as Charset;
        try #expect(Charset.from_name(cs.name()).! == cs);
    }
}

test "几种编码里的同一句话，来回都对" {
    const a = testing.allocator();
    const T = struct { cs: Charset, utf8: []const u8, bytes: []const u8 };
    for t in [_]T{
        .{ .cs = .gbk, .utf8 = "你好，世界€", .bytes = "\xc4\xe3\xba\xc3\xa3\xac\xca\xc0\xbd\xe7\x80" },
        .{ .cs = .gb18030, .utf8 = "你好😀é", .bytes = "\xc4\xe3\xba\xc3\x94\x39\xfc\x36\xa8\xa6" },
        .{ .cs = .big5, .utf8 = "繁體中文", .bytes = "\xc1\x63\xc5\xe9\xa4\xa4\xa4\xe5" },
        .{
            .cs = .shift_jis,
            .utf8 = "日本語ｱﾊﾟｰﾄ表",
            .bytes = "\x93\xfa\x96\x7b\x8c\xea\xb1\xca\xdf\xb0\xc4\x95\x5c"
        },
        .{ .cs = .euc_jp, .utf8 = "日本語ｱ", .bytes = "\xc6\xfc\xcb\xdc\xb8\xec\x8e\xb1" },
        .{ .cs = .iso_2022_jp, .utf8 = "ab日本!", .bytes = "ab\x1b$BF|K\\\x1b(B!" },
        .{ .cs = .euc_kr, .utf8 = "안녕하세요", .bytes = "\xbe\xc8\xb3\xe7\xc7\xcf\xbc\xbc\xbf\xe4" },
        .{ .cs = .windows_1251, .utf8 = "Привет", .bytes = "\xcf\xf0\xe8\xe2\xe5\xf2" },
        .{ .cs = .windows_1252, .utf8 = "café “x”", .bytes = "caf\xe9 \x93x\x94" },
        .{ .cs = .ibm437, .utf8 = "é║α", .bytes = "\x82\xba\xe0" },
        .{ .cs = .utf_16le, .utf8 = "a你😀", .bytes = "a\x00\x60\x4f\x3d\xd8\x00\xde" },
        .{ .cs = .utf_16be, .utf8 = "a你", .bytes = "\x00a\x4f\x60" },
    } {
        const s = decode(a, t.bytes, t.cs);
        defer mem.free(a, s);
        try #expect(s == t.utf8);
        const back = try encode(a, t.utf8, t.cs);
        defer mem.free(a, back);
        try #expect(back == t.bytes);
        try #expect(first_invalid(t.bytes, t.cs) == null);
    }
}

test "认不出的写成 U+FFFD，后面是 ASCII 的不吃掉；BOM 说了算；没有的字" {
    const a = testing.allocator();
    const s = decode(a, "\xc4\"x\xff\xc4", .gbk);
    defer mem.free(a, s);
    try #expect(s == "\u{fffd}\"x\u{fffd}\u{fffd}");
    try #expect(first_invalid("ab\xc4\"", .gbk).! == 2);
    const t = decode(a, "\xef\xbb\xbf你", .gbk);
    defer mem.free(a, t);
    try #expect(t == "你");
    const u = decode(a, "\xe4\xbd!\xf0\x9f\x98", .utf_8); // 差一截的算一处，不是一个字节一处
    defer mem.free(a, u);
    try #expect(u == "\u{fffd}!\u{fffd}");
    try #expect_error(error.not_in_charset, encode(a, "a😀", .gbk));
    const v = try encode(a, "a😀b", .gbk, .{ .missing = "?" });
    defer mem.free(a, v);
    try #expect(v == "a?b");
}

test "一段段地转：字断在哪都一样；Reader" {
    const a = testing.allocator();
    for cs in [_]Charset{
        .gb18030, .big5, .shift_jis, .euc_jp, .iso_2022_jp, .euc_kr, .utf_8, .utf_16le, .windows_1252
    } {
        var rng = Random.init(7 + cs as u64);
        var bytes: [400]u8 = undefined;
        for _ in [0..60) {
            for *b in &bytes {
                b.* = if (rng.below(3) == 0) "\x1b$B(J\x8e\x8f09\x81\xfe"[rng.range(usize, 0, 11)] else rng.int(u8);
            }
            const whole = decode(a, &bytes, cs);
            defer mem.free(a, whole);
            var out = List(u8).init(a);
            defer out.deinit();
            var d = Decoder{ .charset = cs };
            var i: usize = 0;
            while (i < bytes.len) {
                const n = #min(rng.range(usize, 0, 5), bytes.len - i);
                d.push(&out, bytes[i..][0..n], false);
                i += n;
            }
            d.push(&out, "", true);
            try #expect(out.items == whole and text.first_invalid(whole) == null);
        }
    }
    var from = io.BytesReader.init("\xc4\xe3\xba\xc3,1\n");
    var r = Reader.init(a, from.reader(), .gbk);
    defer r.deinit();
    var buf: [4]u8 = undefined;
    var got = List(u8).init(a);
    defer got.deinit();
    while (true) {
        const n = try r.read(&buf);
        if (n == 0) break;
        got.append_slice(buf[0..n]);
    }
    try #expect(got.items == "你好,1\n");
}

// 全部双字节的组合解出来是什么，整个钉住（2026-12-31 和 Chromium、Node 的 TextDecoder 逐行对过）
test "每两个字节：和浏览器一样" {
    const a = testing.allocator();
    var bytes = List(u8).init(a);
    defer bytes.deinit();
    for b in [0..256) { for c in [0..256) { bytes.append_slice(&.{ b as u8, c as u8, 'A', '\n' }); } }
    for x in [_].{ Charset, u32 }{
        .{ .gbk, 0x0b4b2ead },
        .{ .big5, 0x69e227bf },
        .{ .shift_jis, 0xff010be0 },
        .{ .euc_jp, 0x3febb8e1 },
        .{ .euc_kr, 0x9b240443 },
        .{ .iso_2022_jp, 0xb4d624d4 },
        .{ .utf_8, 0x249d3fd2 },
        .{ .windows_1255, 0x74ac694e }
    } {
        const s = decode(a, bytes.items, x.0);
        defer mem.free(a, s);
        try #expect(crc32(s) == x.1);
    }
}

test "猜编码" {
    const a = testing.allocator();
    const T = struct { cs: Charset, s: []const u8 };
    for t in [_]T{
        .{ .cs = .gbk, .s = "姓名,部门,工资\n张三,销售部,8000\n李四,研发部,12000\n" },
        .{ .cs = .gbk, .s = "新建文本文档" }, .{ .cs = .gbk, .s = "工作簿1" },
        .{ .cs = .big5, .s = "這是一份從舊的電腦上拿下來的文件，裡面是繁體中文。" },
        .{ .cs = .shift_jis, .s = "これは古いパソコンから持ってきた文書です。" },
        .{ .cs = .euc_jp, .s = "これは古いパソコンから持ってきた文書です。" },
        .{ .cs = .iso_2022_jp, .s = "これは古い文書です。" },
        .{ .cs = .euc_kr, .s = "이것은 오래된 컴퓨터에서 가져온 문서입니다." },
        .{ .cs = .windows_1251, .s = "Это старый документ с другого компьютера." },
        .{ .cs = .koi8_r, .s = "Это старый документ с другого компьютера." },
        .{ .cs = .windows_1252, .s = "Le café est fermé à Noël, déjà vu l'été dernier." },
        .{ .cs = .windows_1252, .s = "Müller, Köln: Straße 5" },
        .{ .cs = .utf_8, .s = "你好" }, .{ .cs = .utf_8, .s = "plain" }, .{ .cs = .utf_8, .s = "" },
        .{ .cs = .utf_16le, .s = "name,value\n你好,1\n" },
        .{ .cs = .utf_16be, .s = "name,value\n你好,1\n" },
    } {
        const bytes = try encode(a, t.s, t.cs);
        defer mem.free(a, bytes);
        try #expect(guess(bytes) == t.cs);
        const back = to_utf8(a, bytes);
        defer mem.free(a, back);
        try #expect(back == t.s);
    }
}

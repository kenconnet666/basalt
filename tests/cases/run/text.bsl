// std.core.text（std.md 第 5 节）：字素和词（UAX #29）、换行（UAX #14）、规范化（UAX #15）、完整的大小写映射和折叠、终端宽度（表从 UCD 17.0 生成）。
// 官方的 GraphemeBreakTest（766 条）、WordBreakTest（1944 条）、LineBreakTest（19338 条）和 NormalizationTest（20034 条，NFC / NFD / NFKC / NFKD 四种）这版全过；这里只留各种规则的代表
// #output: graphemes 7: é | 👨‍👩‍👧 | 🇨🇳 | 🇺🇸 | क्ष | CRLF | a
// #output: nfc 2 3 nfd 18 6 hangul true
// #output: case STRASSE İ→i̇ 3 fold true true false
// #output: sigma οδος σας σ σ'ς
// #output: nfkc ffi25 ² 2 ガ nfkd 3
// #output: turkic ıstanbul istanbul í İZİN general i
// #output: width 4 1 2
// #output: words The|quick|brown|fox|can’t|jump|32.3|feet|right segments 23
// #output: lines The |quick |(“brown”) |fox |can’t |jump |32.3 |feet, |right?
// #output: tailor あッ|た / あ|ッ|た | 안|녕 |세|계 / 안녕 |세계
// #output: lines2 a!|b |$(12.35) |2,1234 |中|文|字。|「引」|x|——|y
// #output: words2 étude|中|文|カタカナ|🇨🇳|🇺🇸|a_b
import std.io;
import std.core.mem;
import std.core.text;

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    const s = "e\u{301}\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{1F1E8}\u{1F1F3}\u{1F1FA}\u{1F1F8}\u{915}\u{94D}\u{937}\r\na";
    var g = text.graphemes(s);
    io.print($"graphemes {text.count_graphemes(s)}:");
    var first = true;
    while (g.next()) |c| {
        const shown: []const u8 = if (c == "\r\n") "CRLF" else c;
        io.print($"{if (first) " " else " | "}{shown}");
        first = false;
    }
    io.println("");

    const nfc = text.normalize(a, "e\u{301}", .nfc) catch |err| return err; // → é（U+00E9）
    const nfd = text.normalize(a, "\u{E9}", .nfd) catch |err| { mem.free(a, nfc); return err; }; // → e + U+0301
    const jamo = text.normalize(a, "\u{D55C}\u{AE00}", .nfd) catch |err| { mem.free(a, nfd); mem.free(a, nfc); return err; }; // 한글 → 六个字母
    const back = text.normalize(a, jamo, .nfc) catch |err| { mem.free(a, jamo); mem.free(a, nfd); mem.free(a, nfc); return err; };
    io.println($"nfc {nfc.len} {nfd.len} nfd {jamo.len} {text.count(jamo)} hangul {back == "\u{D55C}\u{AE00}"}");

    const up = text.to_upper(a, "stra\u{DF}e") catch |err| { mem.free(a, back); mem.free(a, jamo); mem.free(a, nfd); mem.free(a, nfc); return err; };
    const low = text.to_lower(a, "\u{130}") catch |err| { mem.free(a, up); mem.free(a, back); mem.free(a, jamo); mem.free(a, nfd); mem.free(a, nfc); return err; };
    const f1 = text.eql_fold("Stra\u{DF}e", "STRASSE");
    const f2 = text.eql_fold("\u{3A3}\u{391}\u{3A3}", "\u{3C3}\u{3B1}\u{3C2}"); // ΣΑΣ / σας
    const f3 = text.eql_fold("abc", "abd");
    io.println($"case {up} \u{130}→{low} {low.len} fold {f1} {f2} {f3}");
    // 词尾的 Σ 小写是 ς（前面有字母、后面没有），单独的、词中间的是 σ；撇号不算断开
    const sg = text.to_lower(a, "\u{39F}\u{394}\u{39F}\u{3A3} \u{3A3}\u{391}\u{3A3} \u{3A3}") catch |err| { mem.free(a, low); mem.free(a, up); mem.free(a, back); mem.free(a, jamo); mem.free(a, nfd); mem.free(a, nfc); return err; };
    const ap = text.to_lower(a, "\u{3A3}'\u{3A3}") catch |err| { mem.free(a, sg); mem.free(a, low); mem.free(a, up); mem.free(a, back); mem.free(a, jamo); mem.free(a, nfd); mem.free(a, nfc); return err; };
    io.println($"sigma {sg} {ap}");
    // 兼容的规范化：连字 ﬃ、全角的数字、上标换成普通的；NFKC 把半角的カ和浊点合成ガ，NFKD 拆成两个
    const k1 = text.normalize(a, "\u{FB03}\u{FF12}\u{FF15}", .nfkc) catch |err| { mem.free(a, ap); mem.free(a, sg); mem.free(a, low); mem.free(a, up); mem.free(a, back); mem.free(a, jamo); mem.free(a, nfd); mem.free(a, nfc); return err; };
    const k2 = text.normalize(a, "\u{B2}", .nfc) catch |err| { mem.free(a, k1); mem.free(a, ap); mem.free(a, sg); mem.free(a, low); mem.free(a, up); mem.free(a, back); mem.free(a, jamo); mem.free(a, nfd); mem.free(a, nfc); return err; };
    const k3 = text.normalize(a, "\u{B2}", .nfkc) catch |err| { mem.free(a, k2); mem.free(a, k1); mem.free(a, ap); mem.free(a, sg); mem.free(a, low); mem.free(a, up); mem.free(a, back); mem.free(a, jamo); mem.free(a, nfd); mem.free(a, nfc); return err; };
    const k4 = text.normalize(a, "\u{FF76}\u{FF9E}", .nfkc) catch |err| { mem.free(a, k3); mem.free(a, k2); mem.free(a, k1); mem.free(a, ap); mem.free(a, sg); mem.free(a, low); mem.free(a, up); mem.free(a, back); mem.free(a, jamo); mem.free(a, nfd); mem.free(a, nfc); return err; };
    const k5 = text.normalize(a, "\u{FF76}\u{FF9E}", .nfkd) catch |err| { mem.free(a, k4); mem.free(a, k3); mem.free(a, k2); mem.free(a, k1); mem.free(a, ap); mem.free(a, sg); mem.free(a, low); mem.free(a, up); mem.free(a, back); mem.free(a, jamo); mem.free(a, nfd); mem.free(a, nfc); return err; };
    io.println($"nfkc {k1} {k2} {k3} {k4} nfkd {text.count(k5) + 1}");
    // 土耳其语：I → ı、İ → i、I 加 U+0307 → i（隔着不是 0 / 230 类的不算）、i → İ；通用的规则里 I → i
    const t1 = text.to_lower_turkic(a, "Istanbul") catch |err| { mem.free(a, k5); mem.free(a, k4); mem.free(a, k3); mem.free(a, k2); mem.free(a, k1); mem.free(a, ap); mem.free(a, sg); mem.free(a, low); mem.free(a, up); mem.free(a, back); mem.free(a, jamo); mem.free(a, nfd); mem.free(a, nfc); return err; };
    const t2 = text.to_lower_turkic(a, "\u{130}stanbul") catch |err| { mem.free(a, t1); mem.free(a, k5); mem.free(a, k4); mem.free(a, k3); mem.free(a, k2); mem.free(a, k1); mem.free(a, ap); mem.free(a, sg); mem.free(a, low); mem.free(a, up); mem.free(a, back); mem.free(a, jamo); mem.free(a, nfd); mem.free(a, nfc); return err; };
    const t3 = text.to_lower_turkic(a, "I\u{307}\u{301}") catch |err| { mem.free(a, t2); mem.free(a, t1); mem.free(a, k5); mem.free(a, k4); mem.free(a, k3); mem.free(a, k2); mem.free(a, k1); mem.free(a, ap); mem.free(a, sg); mem.free(a, low); mem.free(a, up); mem.free(a, back); mem.free(a, jamo); mem.free(a, nfd); mem.free(a, nfc); return err; };
    const t4 = text.to_upper_turkic(a, "izin") catch |err| { mem.free(a, t3); mem.free(a, t2); mem.free(a, t1); mem.free(a, k5); mem.free(a, k4); mem.free(a, k3); mem.free(a, k2); mem.free(a, k1); mem.free(a, ap); mem.free(a, sg); mem.free(a, low); mem.free(a, up); mem.free(a, back); mem.free(a, jamo); mem.free(a, nfd); mem.free(a, nfc); return err; };
    const t5 = text.to_lower(a, "I") catch |err| { mem.free(a, t4); mem.free(a, t3); mem.free(a, t2); mem.free(a, t1); mem.free(a, k5); mem.free(a, k4); mem.free(a, k3); mem.free(a, k2); mem.free(a, k1); mem.free(a, ap); mem.free(a, sg); mem.free(a, low); mem.free(a, up); mem.free(a, back); mem.free(a, jamo); mem.free(a, nfd); mem.free(a, nfc); return err; };
    io.println($"turkic {t1} {t2} {t3} {t4} general {t5}");

    io.println($"width {text.width("\u{4E2D}a\u{301}b")} {text.char_width(0x301) + 1} {text.char_width(0x1F600)}");
    // 词边界：词、空白、标点各是一段，is_word 只留词；撇号、小数点在词 / 数里面不断开
    var w = text.words("The quick (\u{201C}brown\u{201D}) fox can\u{2019}t jump 32.3 feet, right?");
    var line = Line{};
    var n: usize = 0;
    while (w.next()) |seg| {
        n += 1;
        if (text.is_word(seg)) line.add(seg);
    }
    io.println($"words {line.text()} segments {n}");
    // 组合记号跟着前面的字（WB4）、表意文字一个字一段、片假名连着、区域指示符两个一对、下划线连着字母
    var w2 = text.words("e\u{301}tude \u{4E2D}\u{6587} \u{30AB}\u{30BF}\u{30AB}\u{30CA} \u{1F1E8}\u{1F1F3}\u{1F1FA}\u{1F1F8} a_b");
    var line2 = Line{};
    while (w2.next()) |seg| {
        if (seg[0] != ' ') line2.add(seg);
    }
    io.println($"words2 {line2.text()}");
    // 换行：空格后面能断；括号、引号、数里面不断；表意文字之间能断、句号和闭括号前面不断；硬换行之后必须断（!）
    const l1 = breaks("The quick (\u{201C}brown\u{201D}) fox can\u{2019}t jump 32.3 feet, right?");
    io.println($"lines {l1.text()}");
    const l2 = breaks("a\nb $(12.35) 2,1234 \u{4E2D}\u{6587}\u{5B57}\u{3002}\u{300C}\u{5F15}\u{300D}x\u{2014}\u{2014}y");
    io.println($"lines2 {l2.text()}");
    // 按语言的定制：小假名 ッ（CJ）默认前面不断（strict），loose 能断；韩文默认音节之间能断，keep_hangul 只在空格断
    const kana = "\u{3042}\u{30C3}\u{305F}";
    const hangul = "\u{C548}\u{B155} \u{C138}\u{ACC4}";
    const kj1 = breaks_with(kana, .{});
    const kj2 = breaks_with(kana, .{ .cj_loose = true });
    const ko1 = breaks_with(hangul, .{});
    const ko2 = breaks_with(hangul, .{ .keep_hangul = true });
    io.println($"tailor {kj1.text()} / {kj2.text()} | {ko1.text()} / {ko2.text()}");
    mem.free(a, t5);
    mem.free(a, t4);
    mem.free(a, t3);
    mem.free(a, t2);
    mem.free(a, t1);
    mem.free(a, k5);
    mem.free(a, k4);
    mem.free(a, k3);
    mem.free(a, k2);
    mem.free(a, k1);
    mem.free(a, ap);
    mem.free(a, sg);
    mem.free(a, low);
    mem.free(a, up);
    mem.free(a, back);
    mem.free(a, jamo);
    mem.free(a, nfd);
    mem.free(a, nfc);
}

// 用 | 连起来的几段（定长的缓冲，够用例用）
const Line = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn add(self: *Line, s: []const u8) void {
        if (self.len > 0) {
            self.buf[self.len] = '|';
            self.len += 1;
        }
        for (s) |c| {
            self.buf[self.len] = c;
            self.len += 1;
        }
    }

    fn mark(self: *Line, c: u8) void {
        self.buf[self.len] = c;
        self.len += 1;
    }

    fn text(self: *const Line) []const u8 {
        return self.buf[0..self.len];
    }
};

// 按能换行的地方切开、用 | 连起来（必须断的写 !，换行符本身不写）
fn breaks(s: []const u8) Line {
    return breaks_with(s, .{});
}

fn breaks_with(s: []const u8, opts: text.LineBreakOptions) Line {
    var line = Line{};
    var it = text.line_breaks_with(s, opts);
    var start: usize = 0;
    while (it.next()) |b| {
        var seg = s[start..b.pos];
        if (seg.len > 0 and seg[^1] == '\n') seg = seg[0..^1];
        line.add(seg);
        if (b.mandatory and b.pos < s.len) line.mark('!');
        start = b.pos;
    }
    return line;
}

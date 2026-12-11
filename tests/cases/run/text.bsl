// std.core.text（std.md 第 5 节）：字素（UAX #29）、规范化（UAX #15）、完整的大小写映射和折叠、终端宽度（表从 UCD 17.0 生成）。
// 官方的 GraphemeBreakTest（766 条）和 NormalizationTest（20034 条，NFC / NFD / NFKC / NFKD 四种）这版全过；这里只留各种规则的代表
// #output: graphemes 7: é | 👨‍👩‍👧 | 🇨🇳 | 🇺🇸 | क्ष | CRLF | a
// #output: nfc 2 3 nfd 18 6 hangul true
// #output: case STRASSE İ→i̇ 3 fold true true false
// #output: sigma οδος σας σ σ'ς
// #output: nfkc ffi25 ² 2 ガ nfkd 3
// #output: turkic ıstanbul istanbul í İZİN general i
// #output: width 4 1 2
import std.core.io;
import std.core.mem;
import std.core.text;

pub fn main() !void {
    const a = mem.c_allocator();
    const s = "e\u{301}\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{1F1E8}\u{1F1F3}\u{1F1FA}\u{1F1F8}\u{915}\u{94D}\u{937}\r\na";
    var g = text.graphemes(s);
    io.print($"graphemes {text.count_graphemes(s)}:");
    var first = true;
    while (g.next()) |c| {
        const shown: []const u8 = if (mem.eql(c, "\r\n")) "CRLF" else c;
        io.print($"{if (first) " " else " | "}{shown}");
        first = false;
    }
    io.println("");

    const nfc = try text.normalize(a, "e\u{301}", .nfc); // → é（U+00E9）
    defer mem.free(a, nfc);
    const nfd = try text.normalize(a, "\u{E9}", .nfd); // → e + U+0301
    defer mem.free(a, nfd);
    const jamo = try text.normalize(a, "\u{D55C}\u{AE00}", .nfd); // 한글 → 六个字母
    defer mem.free(a, jamo);
    const back = try text.normalize(a, jamo, .nfc);
    defer mem.free(a, back);
    io.println($"nfc {nfc.len} {nfd.len} nfd {jamo.len} {text.count(jamo)} hangul {mem.eql(back, "\u{D55C}\u{AE00}")}");

    const up = try text.to_upper(a, "stra\u{DF}e");
    defer mem.free(a, up);
    const low = try text.to_lower(a, "\u{130}");
    defer mem.free(a, low);
    const f1 = text.eql_fold("Stra\u{DF}e", "STRASSE");
    const f2 = text.eql_fold("\u{3A3}\u{391}\u{3A3}", "\u{3C3}\u{3B1}\u{3C2}"); // ΣΑΣ / σας
    const f3 = text.eql_fold("abc", "abd");
    io.println($"case {up} \u{130}→{low} {low.len} fold {f1} {f2} {f3}");
    // 词尾的 Σ 小写是 ς（前面有字母、后面没有），单独的、词中间的是 σ；撇号不算断开
    const sg = try text.to_lower(a, "\u{39F}\u{394}\u{39F}\u{3A3} \u{3A3}\u{391}\u{3A3} \u{3A3}");
    defer mem.free(a, sg);
    const ap = try text.to_lower(a, "\u{3A3}'\u{3A3}");
    defer mem.free(a, ap);
    io.println($"sigma {sg} {ap}");
    // 兼容的规范化：连字 ﬃ、全角的数字、上标换成普通的；NFKC 把半角的カ和浊点合成ガ，NFKD 拆成两个
    const k1 = try text.normalize(a, "\u{FB03}\u{FF12}\u{FF15}", .nfkc);
    defer mem.free(a, k1);
    const k2 = try text.normalize(a, "\u{B2}", .nfc);
    defer mem.free(a, k2);
    const k3 = try text.normalize(a, "\u{B2}", .nfkc);
    defer mem.free(a, k3);
    const k4 = try text.normalize(a, "\u{FF76}\u{FF9E}", .nfkc);
    defer mem.free(a, k4);
    const k5 = try text.normalize(a, "\u{FF76}\u{FF9E}", .nfkd);
    defer mem.free(a, k5);
    io.println($"nfkc {k1} {k2} {k3} {k4} nfkd {text.count(k5) + 1}");
    // 土耳其语：I → ı、İ → i、I 加 U+0307 → i（隔着不是 0 / 230 类的不算）、i → İ；通用的规则里 I → i
    const t1 = try text.to_lower_turkic(a, "Istanbul");
    defer mem.free(a, t1);
    const t2 = try text.to_lower_turkic(a, "\u{130}stanbul");
    defer mem.free(a, t2);
    const t3 = try text.to_lower_turkic(a, "I\u{307}\u{301}");
    defer mem.free(a, t3);
    const t4 = try text.to_upper_turkic(a, "izin");
    defer mem.free(a, t4);
    const t5 = try text.to_lower(a, "I");
    defer mem.free(a, t5);
    io.println($"turkic {t1} {t2} {t3} {t4} general {t5}");

    io.println($"width {text.width("\u{4E2D}a\u{301}b")} {text.char_width(0x301) + 1} {text.char_width(0x1F600)}");
}

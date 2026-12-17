// std.core.regex 按 UTF-8 的码点（std.md 第 5 节）：. 和字符类吃一个码点、\p{…} 的一般类别和文字、\x{…}；
// 懒 DFA 找位置、有捕获组时 Pike VM 补上分组；DFA 的缓存清太多次时改用 Pike VM，结果一样；compile_static 编译期就编好；
// (?i)（一对一的大小写折叠，管到所在的组结尾）、命名的分组
// #output: dot true false false
// #output: range αβγ
// #output: scripts 世界 Привет 3
// #output: props A1 !? true
// #output: hex true true
// #output: neg é
// #output: repeat true false
// #output: groups ünïcode cödé
// #output: anchors true false true
// #output: is_match true false
// #output: errors syntax syntax syntax syntax
// #output: blowup true 16
// #output: static ωμέγα 42 true
// #output: fold true true true false
// #output: scoped true false true false
// #output: negfold false false true
// #output: named bob example.org true
// #output: named errors syntax syntax syntax syntax
// #output: static named HÉLLO
// #release
import std.io;
import std.core.mem;
import std.heap;
import std.core.regex;

fn show(m: ?regex.Match, s: []const u8) []const u8 {
    if (m) |x| return s[x.start..x.end];
    return "none";
}

fn err_name(p: []const u8) []const u8 {
    var re = regex.compile(heap.gpa(), p) catch |e| return #error_name(e);
    re.deinit();
    return "ok";
}

pub fn main() !void {
    const a = heap.gpa();

    var one = try regex.compile(a, "^.$");
    const bad = [_]u8{0xFF};
    io.println($"dot {one.matches("é")} {one.matches("ab")} {one.matches(bad[0..])}");

    var greek = regex.compile(a, "[α-ω]+") catch |err| { one.deinit(); return err; };
    io.println($"range {show(greek.find("abc αβγ!"), "abc αβγ!")}");

    const mixed = "Hello 世界 Привет";
    var han = regex.compile(a, "\\p{Han}+") catch |err| { greek.deinit(); one.deinit(); return err; };
    var cyr = regex.compile(a, "\\p{cyrillic}+") catch |err| { han.deinit(); greek.deinit(); one.deinit(); return err; };
    var word = regex.compile(a, "\\pL+") catch |err| { cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    var words: usize = 0;
    var at: usize = 0;
    while (word.find_at(mixed, at)) |m| {
        words += 1;
        at = m.end;
    }
    io.println($"scripts {show(han.find(mixed), mixed)} {show(cyr.find(mixed), mixed)} {words}");

    var upper_digit = regex.compile(a, "\\p{Lu}\\p{Nd}") catch |err| { word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    var not_letter = regex.compile(a, "[^\\p{L}\\s]+") catch |err| { upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    var any = regex.compile(a, "^\\p{Any}*$") catch |err| { not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    io.println($"props {show(upper_digit.find("xA1y"), "xA1y")} {show(not_letter.find("hé !? ok"), "hé !? ok")} {any.matches("任何\n东西")}");

    var cp = regex.compile(a, "\\x{4E2D}\\xE9") catch |err| { any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    var esc = regex.compile(a, "\\$\\.\\(") catch |err| { cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    io.println($"hex {cp.matches("中é")} {esc.matches("$.(")}");

    var neg = regex.compile(a, "[^a-z]+") catch |err| { esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    io.println($"neg {show(neg.find("abcéf"), "abcéf")}");

    var rep = regex.compile(a, "é{2}") catch |err| { neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    const half = [_]u8{ 0xC3, 0xA9, 0xA9 }; // é 再跟一个续字节：重复的是整个码点，不是最后一个字节
    io.println($"repeat {rep.matches("éé")} {rep.matches(half[0..])}");

    var mail = regex.compile(a, "(\\p{L}+)@(\\p{L}+)\\.com") catch |err| { rep.deinit(); neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    const addr = "to: ünïcode@cödé.com";
    const m = mail.find(addr);
    if (m == null) { mail.deinit(); rep.deinit(); neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return error.no_match; }
    io.println($"groups {m.group(addr, 1) orelse "?"} {m.group(addr, 2) orelse "?"}");

    var tail = regex.compile(a, "\\d+$") catch |err| { mail.deinit(); rep.deinit(); neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    var cat = regex.compile(a, "\\bcat\\b") catch |err| { tail.deinit(); mail.deinit(); rep.deinit(); neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    io.println($"anchors {tail.find("a1 b22") != null} {cat.find("concatenate") != null} {cat.find("the cat!") != null}");

    var needle = regex.compile(a, "z[0-9]{3}z") catch |err| { cat.deinit(); tail.deinit(); mail.deinit(); rep.deinit(); neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    const hay = mem.alloc(a, u8, 100000) catch |err| { needle.deinit(); cat.deinit(); tail.deinit(); mail.deinit(); rep.deinit(); neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    mem.set(hay, 'y');
    hay[77777] = 'z';
    hay[77778] = '1';
    hay[77779] = '2';
    hay[77780] = '3';
    hay[77781] = 'z';
    io.println($"is_match {needle.is_match(hay)} {needle.is_match(hay[0..77780])}");

    io.println($"errors {err_name("\\p{Nope}")} {err_name("\\q")} {err_name("\\x{110000}")} {err_name("[\\p{L")}");

    // 倒数第 16 个是 a：DFA 的状态有 2^16 个，50 万个字节里缓存清太多次（实测清到第 9 次），改用 Pike VM
    var blow = regex.compile(a, "[ab]*a[ab]{15}$") catch |err| { mem.free(a, hay); needle.deinit(); cat.deinit(); tail.deinit(); mail.deinit(); rep.deinit(); neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    const ab = mem.alloc(a, u8, 500000) catch |err| { blow.deinit(); mem.free(a, hay); needle.deinit(); cat.deinit(); tail.deinit(); mail.deinit(); rep.deinit(); neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    var x: u32 = 7;
    for *c in ab {
        x = x *% 1103515245 +% 12345;
        c.* = if ((x >> 16) & 1 == 0) 'a' else 'b';
    }
    ab[^16] = 'a';
    const bm = blow.find(ab);
    if (bm == null) { mem.free(a, ab); blow.deinit(); mem.free(a, hay); needle.deinit(); cat.deinit(); tail.deinit(); mail.deinit(); rep.deinit(); neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return error.no_match; }
    io.println($"blowup {bm.start == 0 and bm.end == ab.len} {bm.end - bm.start - (ab.len - 16)}");

    var st = regex.compile_static(a, "(\\p{Greek}+)-(\\d+)") catch |err| { mem.free(a, ab); blow.deinit(); mem.free(a, hay); needle.deinit(); cat.deinit(); tail.deinit(); mail.deinit(); rep.deinit(); neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    const id = "id: ωμέγα-42!";
    const sm = st.find(id);
    if (sm == null) { st.deinit(); mem.free(a, ab); blow.deinit(); mem.free(a, hay); needle.deinit(); cat.deinit(); tail.deinit(); mail.deinit(); rep.deinit(); neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return error.no_match; }
    io.println($"static {sm.group(id, 1) orelse "?"} {sm.group(id, 2) orelse "?"} {st.is_match("α-1")}");

    // (?i)：一对一的大小写折叠（k 也认开尔文符号 U+212A，σ 也认 ς Σ），字符类、取反的也一样；只管到所在的组结尾
    var ci = regex.compile(a, "(?i)straße|k[a-c]+|σ") catch |err| { st.deinit(); mem.free(a, ab); blow.deinit(); mem.free(a, hay); needle.deinit(); cat.deinit(); tail.deinit(); mail.deinit(); rep.deinit(); neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    io.println($"fold {ci.matches("STRAßE")} {ci.matches("\u{212A}ABC")} {ci.matches("ς")} {ci.matches("STRASSE")}");
    var part = regex.compile(a, "a(?i:b)c|x(?i)y") catch |err| { ci.deinit(); st.deinit(); mem.free(a, ab); blow.deinit(); mem.free(a, hay); needle.deinit(); cat.deinit(); tail.deinit(); mail.deinit(); rep.deinit(); neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    io.println($"scoped {part.matches("aBc")} {part.matches("ABc")} {part.matches("xY")} {part.matches("XY")}");
    var negc = regex.compile(a, "(?i)[^k]") catch |err| { part.deinit(); ci.deinit(); st.deinit(); mem.free(a, ab); blow.deinit(); mem.free(a, hay); needle.deinit(); cat.deinit(); tail.deinit(); mail.deinit(); rep.deinit(); neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    io.println($"negfold {negc.matches("K")} {negc.matches("\u{212A}")} {negc.matches("j")}");

    // 命名的分组：(?P<name> ) 和 (?<name> )；名字重了、(?<= 是写法错
    var named = regex.compile(a, "(?P<user>[a-z]+)@(?<host>[a-z.]+)") catch |err| { negc.deinit(); part.deinit(); ci.deinit(); st.deinit(); mem.free(a, ab); blow.deinit(); mem.free(a, hay); needle.deinit(); cat.deinit(); tail.deinit(); mail.deinit(); rep.deinit(); neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    const contact = "mail bob@example.org now";
    const nm = named.find(contact);
    if (nm == null) { named.deinit(); negc.deinit(); part.deinit(); ci.deinit(); st.deinit(); mem.free(a, ab); blow.deinit(); mem.free(a, hay); needle.deinit(); cat.deinit(); tail.deinit(); mail.deinit(); rep.deinit(); neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return error.no_match; }
    io.println($"named {nm.group(contact, named.group_index("user").!) orelse "?"} {nm.group(contact, named.group_index("host").!) orelse "?"} {named.group_index("nope") == null}");
    io.println($"named errors {err_name("(?<a>x)(?<a>y)")} {err_name("(?<=a)b")} {err_name("(?<1x>a)")} {err_name("(?i")}");
    var sn = regex.compile_static(a, "(?i)(?<word>héllo)") catch |err| { named.deinit(); negc.deinit(); part.deinit(); ci.deinit(); st.deinit(); mem.free(a, ab); blow.deinit(); mem.free(a, hay); needle.deinit(); cat.deinit(); tail.deinit(); mail.deinit(); rep.deinit(); neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return err; };
    const hi = "say HÉLLO";
    const snm = sn.find(hi);
    if (snm == null) { sn.deinit(); named.deinit(); negc.deinit(); part.deinit(); ci.deinit(); st.deinit(); mem.free(a, ab); blow.deinit(); mem.free(a, hay); needle.deinit(); cat.deinit(); tail.deinit(); mail.deinit(); rep.deinit(); neg.deinit(); esc.deinit(); cp.deinit(); any.deinit(); not_letter.deinit(); upper_digit.deinit(); word.deinit(); cyr.deinit(); han.deinit(); greek.deinit(); one.deinit(); return error.no_match; }
    io.println($"static named {snm.group(hi, sn.group_index("word").!) orelse "?"}");
    sn.deinit();
    named.deinit();
    negc.deinit();
    part.deinit();
    ci.deinit();
    st.deinit();
    mem.free(a, ab);
    blow.deinit();
    mem.free(a, hay);
    needle.deinit();
    cat.deinit();
    tail.deinit();
    mail.deinit();
    rep.deinit();
    neg.deinit();
    esc.deinit();
    cp.deinit();
    any.deinit();
    not_letter.deinit();
    upper_digit.deinit();
    word.deinit();
    cyr.deinit();
    han.deinit();
    greek.deinit();
    one.deinit();
}

//*
照着样子读一行字（2026-12-28 自己定的）：C 的 sscanf、Python 的 parse。样子在编译期拆开，结果的类型就是样子里写的那几个：

    const h = fmt.scan("@@ -{usize},{usize} @@", line) ?? continue;   // 元组 .{ usize, usize }：h.0、h.1
    const d = fmt.scan("{year: u16}-{month: u8}-{day: u8}", s) ?? return error.bad_date;   // 写了名字的是结构体：d.year
    const kv = fmt.scan("{} = {}", line) ?? continue;                 // {} 是字，读到后面那段字为止

- 洞里写类型：整数（u8、i32、usize……）、f32、f64；不写的是字（指着 s，不拷）；_ 是跳过去的字。
- 洞外面的字照原样对；一个空格对上一个到几个空格、制表符。花括号自己写两遍。
- 整个 s 都要对上，装不下的数也算对不上：给 null。十六进制这样的先当字读出来，再 fmt.parse_int(u32, x, 16)。
*//

import .parse.{parse_int, parse_float};

/// 照 pattern 读 s；对不上是 null
@also_called("sscanf", "scanf", "sscan", "unformat", "parse_format")
pub fn scan(comptime pattern: []const u8, s: []const u8) ?Scanned(pattern) {
    const parts = comptime split(pattern).parts;
    var out: Scanned(pattern) = undefined;
    var rest = s[after(comptime parts[0].before, s) ?? return null ..];
    for i in comptime [0 .. parts.len - 1) {
        const hole = comptime parts[i];
        const then = comptime parts[i + 1].before;
        const T = Kind(hole.ty);
        var n: usize = 0;
        if (comptime T == []const u8) {
            if (comptime then.len == 0) n = rest.len // 最后一个洞：剩下的都是它的
            else while (after(then, rest[n..]) == null) : (n += 1) { if (n >= rest.len) return null; }
            if (comptime hole.ty != "_") #field(out, comptime name_of(hole)) = rest[0..n];
        } else {
            n = number(rest, comptime #type_kind(T) == .float);
            #field(out, comptime name_of(hole)) = if (comptime #type_kind(T) == .float) (parse_float(
                T, rest[0..n]
            ) catch return null)
                else (parse_int(T, rest[0..n]) catch return null);
        }
        rest = rest[n..];
        rest = rest[after(then, rest) ?? return null ..];
    }
    return if (rest.len == 0) out else null;
}

/// scan(pattern, …) 给的类型
pub fn Scanned(comptime pattern: []const u8) type {
    const found = comptime split(pattern);
    if (comptime found.what.len != 0) #compile_error_at(pattern, comptime found.at, comptime found.what);
    comptime var fs: [found.parts.len]#StructField = undefined;
    comptime var n: usize = 0;
    for i in comptime [0 .. found.parts.len - 1) {
        const hole = comptime found.parts[i];
        if (comptime hole.ty != "_") {
            comptime { fs[n] = .{ .name = name_of(hole), .type = Kind(hole.ty) }; }
            comptime { n += 1; }
        }
    }
    return #Struct(fs[0..n]);
}

// 样子的一段：照原样对的字，和它后面的洞（最后一段没有洞）。place 是没写名字的第几个
const Part = struct { before: []const u8 = "", name: []const u8 = "", place: usize = 0, ty: []const u8 = "" };

// what 不空是样子写错了：第 at 个字节，说错在哪
fn Split(comptime n: usize) type {
    return struct { parts: [n]Part, at: usize = 0, what: []const u8 = "" };
}

fn name_of(comptime p: Part) []const u8 {
    return if (p.name.len != 0) p.name else comptime $"{p.place}";
}

fn holes(p: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < p.len) : (i += 1) {
        if (p[i] == '{') { if (i + 1 < p.len and p[i + 1] == '{') i += 1 else n += 1; }
    }
    return n;
}

fn split(comptime p: []const u8) Split(holes(p) + 1) {
    var out = Split(holes(p) + 1){ .parts = #splat(Part{}) };
    const parts = &out.parts;
    const bad = |at: usize, what: []const u8| => { out.at = at; out.what = what; };
    var from: usize = 0;
    var i: usize = 0;
    var k: usize = 0;
    var kept: usize = 0;
    var named = false;
    while (i < p.len) : (i += 1) {
        const c = p[i];
        if ((c == '{' or c == '}') and i + 1 < p.len and p[i + 1] == c) { i += 1; continue; }
        if (c == '}') { bad(i, "this '}' closes nothing (one to match is written '}}')"); return out; }
        if (c != '{') continue;
        parts[k].before = p[from..i];
        if (k > 0 and i == from and (parts[k - 1].ty == "" or parts[k - 1].ty == "_")) {
            bad(i, "nothing between them tells where the text before this one ends");
            return out;
        }
        const close = i + (p[i..].index_of_byte('}') ?? {
            bad(i, "this '{' is never closed (one to match is written '{{')");
            return out;
        });
        const inside = p[i + 1 .. close];
        const colon = inside.index_of_byte(':');
        parts[k].ty = (if (colon) |x| inside[x + 1 ..] else inside).trim();
        if (parts[k].ty != "_") {
            if (colon) |x| parts[k].name = inside[0..x].trim();
            if (kept > 0 and named != (colon != null)) {
                bad(i, "either every piece has a name, '{x: i32}', or none has");
                return out;
            }
            named = colon != null;
            parts[k].place = kept;
            kept += 1;
        }
        k += 1;
        i = close;
        from = close + 1;
    }
    parts[k].before = p[from..];
    return out;
}

// 洞里写的类型
fn Kind(comptime name: []const u8) type {
    if (name in .{ "", "_" }) return []const u8;
    if (name == "usize") return usize;
    if (name == "isize") return isize;
    if (name == "f32") return f32;
    if (name == "f64") return f64;
    if (name[0] == 'u' or name[0] == 'i') {
        const n = comptime width(name) ?? 0;
        if (n != 0 and name[0] == 'u') return #Int(.unsigned, n);
        if (n != 0) return #Int(.signed, n);
    }
    #compile_error($"'{name}' isn't read here: it's an integer (i32, u8, usize), f32, f64, or nothing for text");
}

fn width(name: []const u8) ?u16 {
    const n = parse_int(u16, name[1..]) catch return null;
    return if (n in [1..128]) n else null;
}

// s 开头照 want 对上，给对上了多长；一个空格对几个都行，写两遍的花括号是一个
fn after(want: []const u8, s: []const u8) ?usize {
    var at: usize = 0;
    var i: usize = 0;
    while (i < want.len) : (i += 1) {
        const c = want[i];
        if (at >= s.len or s[at] != c and !(c == ' ' and s[at] == '\t')) return null;
        at += 1;
        if (c == '{' or c == '}') i += 1;
        if (c == ' ') { while (at < s.len and (s[at] == ' ' or s[at] == '\t')) at += 1; }
    }
    return at;
}

// s 开头的数有多长
fn number(s: []const u8, real: bool) usize {
    var i: usize = 0;
    if (i < s.len and (s[i] == '-' or s[i] == '+')) i += 1;
    while (i < s.len and is_digit(s[i])) i += 1;
    if (!real) return i;
    if (i + 1 < s.len and s[i] == '.' and is_digit(s[i + 1])) {
        i += 1;
        while (i < s.len and is_digit(s[i])) i += 1;
    }
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        var j = i + 1;
        if (j < s.len and (s[j] == '-' or s[j] == '+')) j += 1;
        if (j < s.len and is_digit(s[j])) {
            while (j < s.len and is_digit(s[j])) j += 1;
            i = j;
        }
    }
    return i;
}

fn is_digit(c: u8) bool {
    return c >= '0' and c <= '9';
}

test "照着样子读：元组、带名字的、字、跳过去的、几个空格" {
    const h = scan("@@ -{usize},{usize} +{usize},{usize} @@{_}", "@@ -10,7 +12,9 @@ fn main").!;
    try #expect(h.0 == 10 and h.1 == 7 and h.2 == 12 and h.3 == 9);
    const d = scan("{year: u16}-{month: u8}-{day: u8}", "2026-12-28").!;
    try #expect(d.year == 2026 and d.month == 12 and d.day == 28);
    const kv = scan("{} = {}", "name  = a = b").!;
    try #expect(kv.0 == "name" and kv.1 == "a = b");
    const p = scan("{x: f64}, {y: f32} {what: }", "-1.5e2,   0.5 far").!;
    try #expect(p.x == -150 and p.y == 0.5 and p.what == "far");
    try #expect(scan("move {u8} from {u8}", "move 300 from 1") == null); // 装不下
    try #expect(scan("move {u8} from {u8}", "move 3 from 1 x") == null); // 后面多了
    try #expect(scan("{{{i32}}}", "{-4}").!.0 == -4);
    try #expect(scan("{i32}", "") == null);
}

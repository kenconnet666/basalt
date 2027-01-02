//*
改一份人写的 JSON / JSONC：只动那一处的文字，注释、排版、次序、别的值一个字不变（配置文件：package.jsonc、settings.json）。

    const new = try json.edit(a, source, "editor.font.size", 14 as i32); // 有就换掉，没有就加上；路上没有的对象补上
    const less = try json.erase(a, source, "editor.font");               // 去掉；没有的原样

路径同 json.Value.at：点隔开，数组里是第几个（正好是长度的接在最后）。要改好几处的一处处来；只要“哪一段换成什么”的用 json.change
（编辑器的改法）。整棵换着算的是 json.Value.with_at / without_at，两边的结果一样。
*//
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import .json;

/// 一处改动：source[begin..end] 换成 text
pub const Change = struct {
    begin: usize,
    end: usize,
    text: []const u8,

    pub fn apply(self: Change, a: mem.Allocator, source: []const u8) []u8 {
        return fmt.alloc_print(a, $"{source[0..self.begin]}{self.text}{source[self.end..]}");
    }
};

/// 把 path 处的值换成 v（没有的加上），给出新的整份文字。v 是什么都行：数、文字、结构体、json.Value。
/// 要从数、文字里往下走的，数组里隔着空的是 error.no_such_path；本来就不是 JSON 的是 error.syntax
@also_called("modify", "set_in_text", "update_text", "patch_text", "set_preserving", "edit_text")
pub fn edit(a: mem.Allocator, source: []const u8, path: []const u8, v: $T) ![]u8 {
    var tmp = mem.Arena.init(a);
    defer tmp.deinit();
    const c = try change(tmp.allocator(), source, path, v);
    return c.apply(a, source);
}

/// 去掉 path 处的那一项（连同它的逗号、它自己占的行），给出新的整份文字；没有的原样
@also_called("remove_in_text", "delete_in_text", "unset_in_text", "erase_text")
pub fn erase(a: mem.Allocator, source: []const u8, path: []const u8) ![]u8 {
    var tmp = mem.Arena.init(a);
    defer tmp.deinit();
    const ta = tmp.allocator();
    var now = source;
    while (try erasing(ta, now, path)) |c| {
        const listed = now[(try find(ta, now, steps(ta, path))).in.open] == '[';
        now = c.apply(ta, now);
        if (listed) break; // 对象里一个键写了两遍的都去掉；数组里后面的会顶上来，只去一个
    }
    return mem.dupe(a, u8, now);
}

/// 同 edit，只给出哪一段换成什么
pub fn change(@arena a: mem.Allocator, source: []const u8, path: []const u8, v: $T) !Change {
    return change_at(a, source, steps(a, path), try json.to_text(a, v));
}

/// 同 change，路径是一串键（键自己带点的："deps" 里的 "ui.kit"），值已经是一段 JSON 文字
pub fn change_at(@arena a: mem.Allocator, source: []const u8, path: []const []const u8, value: []const u8) !Change {
    const at = try find(a, source, path);
    const style = Style.of(source);
    if (at.item) |it|
        return .{ .begin = it.value, .end = it.end, .text = style.show(a, value, pad_at(source, it.value)) };
    // 路上缺的几层一层套一层
    var text = value;
    var i = at.missing.len;
    const outer: usize = if (at.null_at != null) 0 else 1; // 最外面那一层是 in 里的一项，不套
    while (i > outer) {
        i -= 1;
        text = fmt.alloc_print(a, $"{{{try json.quote(a, at.missing[i])}:{text}}}");
    }
    if (at.null_at) |from|
        return .{ .begin = from, .end = from + 4, .text = style.show(a, text, pad_at(source, from)) };
    return at.in.add(a, source, &style, at.missing[0], text);
}

/// 同 erase，只给出哪一段换成什么；没有那一项的是 null
pub fn erasing(@arena a: mem.Allocator, source: []const u8, path: []const u8) !?Change {
    return erasing_at(a, source, steps(a, path));
}

/// 同 erasing，路径是一串键（键自己带点的："deps" 里的 "ui.kit"）
pub fn erasing_at(@arena a: mem.Allocator, source: []const u8, path: []const []const u8) !?Change {
    const at = find(a, source, path) catch |e| return if (e == error.no_such_path) null else e;
    const it = at.item ?? return null;
    if (path.len == 0) return null;
    const after = it.comma ?? it.end;
    if (at.in.count == 1
            and source[at.in.open + 1 .. it.begin].trim().len == 0
            and source[after..at.in.close].trim().len == 0) // 只有它：剩下一对空的括号
        return .{ .begin = at.in.open + 1, .end = at.in.close, .text = "" };
    const line = source[0..it.begin].last_index_of("\n") ?? 0;
    const own_line = source[line..it.begin].trim().len == 0; // 前面只有缩进
    if (it.comma != null or it.before == null) {
        const tail = rest_of_line(source, after);
        if (own_line and line != 0) if (tail) |end| return .{ .begin = line, .end = end, .text = "" };
        var end = after;
        while (end < source.len and source[end] == ' ') end += 1;
        return .{ .begin = it.begin, .end = end, .text = "" };
    }
    // 最后一项、后面没有逗号：前一项的逗号也去掉，它们之间的注释留着
    const before = it.before;
    const kept = fmt.alloc_print(a, $"{source[before.end..before.comma - 1]}{source[before.comma..it.begin]}");
    const end = if (own_line) rest_of_line(source, it.end) ?? it.end else it.end;
    return .{ .begin = before.end, .end, .text = kept.trim_end() };
}

// ---------------------------------------------------------------- 找

// 找到的那一项：begin 是键（数组里就是值）在哪，[value, end) 是值，comma 是后面那个逗号的后面
const Item = struct { begin: usize, value: usize, end: usize, comma: ?usize, before: ?Before = null };
const Before = struct { end: usize, comma: usize }; // 前一项的值到哪、它的逗号的后面

const At = struct {
    item: ?Item = null, // 有这一项
    in: Inside = .{}, // 它在（该在）哪一对括号里
    missing: []const []const u8 = &.{}, // 没有：从 in 起缺的几段
    null_at: ?usize = null // 走到一个 null：整个换成对象
};

// 一对括号里面
const Inside = struct {
    open: usize = 0,
    close: usize = 0,
    count: usize = 0,
    last: Item = .{ .begin = 0, .value = 0, .end = 0, .comma = null },

    // 在最后加一项
    fn add(
        self: *const Inside, @arena a: mem.Allocator, source: []const u8, style: *const Style, name: []const u8,
        text: []const u8
    ) !Change {
        const pad = pad_at(source, self.open);
        const lines = self.count != 0 and source[self.open..self.last.begin].contains("\n");
        const inner = if (lines) pad_at(source, self.last.begin) else fmt.alloc_print(a, $"{pad}{style.unit}");
        const shown = style.show(a, text, inner);
        const entry = if (source[self.open] == '[') shown
            else fmt.alloc_print(a, $"{try json.quote(a, name)}{style.colon}{shown}");
        const nl = style.newline;
        if (self.count == 0) {
            const room = source[self.open + 1 .. self.close];
            if (room.trim().len != 0) { // 里面只有注释：加在它们后面
                const from = self.open + 1 + room.trim_end().len;
                return .{
                    .begin = from,
                    .end = self.close,
                    .text = fmt.alloc_print(a, $"{nl}{inner}{entry}{nl}{pad}")
                };
            }
            return .{
                .begin = self.open + 1, .end = self.close,
                .text = if (style.one_line) fmt.alloc_print(a, $"{style.gap}{entry}{style.gap}")
                    else fmt.alloc_print(a, $"{nl}{inner}{entry}{nl}{pad}")
            };
        }
        const from = self.last.end;
        const after = self.last.comma ?? from;
        const lead = if (self.last.comma == null) "," else "";
        const trail = if (self.last.comma == null) "" else ","; // 本来最后就带逗号的照样带
        if (!lines) {
            const space = if (style.colon.len > 1) " " else "";
            return .{ .begin = after, .end = after, .text = fmt.alloc_print(a, $"{lead}{space}{entry}{trail}") };
        }
        // 接在最后一项那一行的末尾：行尾的注释是它的，逗号补在值后面，不补进注释里
        const end = rest_of_line(source, after) ?? after;
        return .{
            .begin = from,
            .end,
            .text = fmt.alloc_print(a, $"{lead}{source[from..end]}{nl}{inner}{entry}{trail}")
        };
    }
};

fn steps(@arena a: mem.Allocator, path: []const u8) []const []const u8 {
    var parts = List([]const u8).init(a);
    if (path.len != 0) { for p in path.split(".") { parts.push(p); } }
    return parts.items;
}

fn find(@arena a: mem.Allocator, source: []const u8, parts: []const []const u8) !At {
    var s = Scan{ .text = source };
    try s.space();
    var out = At{};
    var k: usize = 0;
    while (true) {
        const from = s.i;
        if (k == parts.len) {
            if (out.item == null) { // 整个文件
                try s.value(0);
                out.item = .{ .begin = from, .value = from, .end = s.i, .comma = null };
            }
            return out;
        }
        const what = s.peek();
        if (what == 0) return error.syntax;
        if (what != '{' and what != '[') {
            if (!source[from..].starts_with("null")) return error.no_such_path;
            return .{ .missing = parts[k..], .null_at = from };
        }
        out = try inside(a, &s, parts[k]);
        const it = out.item ?? {
            if (what == '[') { // 数组：正好接在最后的才行
                const n = fmt.parse_int(usize, parts[k]) catch return error.no_such_path;
                if (n != out.in.count or k + 1 != parts.len) return error.no_such_path;
            }
            out.missing = parts[k..];
            return out;
        };
        k += 1;
        s.i = it.value;
    }
}

// 走完一对括号：里面叫 name 的（数组里第 name 个）是哪一项，重复的算最后一个
fn inside(@arena a: mem.Allocator, s: *Scan, name: []const u8) !At {
    var out = At{ .in = .{ .open = s.i } };
    const is_list = s.peek() == '[';
    const want: ?usize = if (is_list) fmt.parse_int(usize, name) catch null else null;
    const closing: u8 = if (is_list) ']' else '}';
    s.i += 1;
    var before: ?Before = null;
    while (true) {
        try s.space();
        if (s.peek() == closing) break;
        if (out.in.count != 0 and before == null) return error.syntax; // 两项之间没有逗号
        var it = Item{ .begin = s.i, .value = s.i, .end = 0, .comma = null, .before };
        var same = want != null and want == out.in.count;
        if (!is_list) {
            try s.string();
            same = (json.parse([]const u8, a, s.text[it.begin..s.i]) catch return error.syntax) == name;
            try s.space();
            if (s.peek() != ':') return error.syntax;
            s.i += 1;
            try s.space();
            it.value = s.i;
        }
        try s.value(0);
        it.end = s.i;
        try s.space();
        before = null;
        if (s.peek() == ',') {
            s.i += 1;
            it.comma = s.i;
            before = .{ .end = it.end, .comma = s.i };
        }
        out.in.count += 1;
        out.in.last = it;
        if (same) out.item = it;
    }
    out.in.close = s.i;
    return out;
}

// 顺着文字走，只认得出一个值到哪为止
const Scan = struct {
    text: []const u8,
    i: usize = 0,

    fn peek(self: *const Scan) u8 { return if (self.i < self.text.len) self.text[self.i] else 0; }

    // 空白和注释
    fn space(self: *Scan) !void {
        const t = self.text;
        while (self.i < t.len) {
            const rest = t[self.i..];
            if (rest[0] in .{ ' ', '\t', '\r', '\n' }) self.i += 1
            else if (rest.starts_with("//")) self.i = t.line_end(self.i)
            else if (rest.starts_with("/*")) self.i += (rest.index_of("*/") ?? return error.syntax) + 2
            else return;
        }
    }

    fn string(self: *Scan) !void {
        if (self.peek() != '"') return error.syntax;
        self.i += 1;
        while (self.peek() != '"') {
            if (self.i >= self.text.len) return error.syntax;
            self.i += if (self.peek() == '\\') 2 else 1;
        }
        self.i += 1;
    }

    fn value(self: *Scan, deep: u32) !void {
        if (deep > 512) return error.syntax;
        const c = self.peek();
        if (c == '"') return self.string();
        if (c == '{' or c == '[') {
            self.i += 1;
            while (true) {
                try self.space();
                const d = self.peek();
                if (d == '}' or d == ']') { self.i += 1; return; }
                if (d == ',' or d == ':') self.i += 1 else try self.value(deep + 1);
            }
        }
        const from = self.i;
        while (self.i < self.text.len
                and !(self.peek() in .{ ',', ':', '}', ']', '{', '[', '"', '/', ' ', '\t', '\r', '\n' }))
            self.i += 1;
        if (self.i == from) return error.syntax;
    }
};

// ---------------------------------------------------------------- 照着它的样子写

const Style = struct {
    unit: []const u8 = "  ", // 缩进一层：文件里头一行缩进的那么多
    colon: []const u8 = ": ",
    gap: []const u8 = " ", // 一行里的 { "a": 1 } 括号里面空不空
    newline: []const u8 = "\n",
    one_line: bool = false,

    fn of(source: []const u8) Style {
        var s = Style{ .one_line = !source.trim().contains("\n") };
        if (source.contains("\r\n")) s.newline = "\r\n";
        if (source.contains(":") and !source.contains(": ")) { s.colon = ":"; s.gap = ""; }
        for line in source.lines() {
            const n = line.len - line.trim_start().len;
            if (n == 0 or n == line.len or line.trim_start().starts_with("*")) continue; // 块注释里的不算
            s.unit = line[0..n];
            break;
        }
        return s;
    }

    // value 是紧凑的一段 JSON；pad 是它开头那一行的缩进
    fn show(self: *const Style, @arena a: mem.Allocator, value: []const u8, pad: []const u8) []const u8 {
        if (self.colon.len == 1) return value;
        const short = spaced(a, value);
        if (self.one_line or short.len <= 72) return short;
        var w = List(u8).init(a);
        json.indent(w.writer(), value, 2) catch return short;
        var out = List(u8).init(a);
        for line in w.items.lines() {
            const inner = line.trim_start();
            if (out.items.len != 0) { out.append_slice(self.newline); out.append_slice(pad); }
            for _ in [0 .. (line.len - inner.len) / 2) { out.append_slice(self.unit); }
            out.append_slice(inner);
        }
        return out.items;
    }
};

// 紧凑的加上空：{"a":1,"b":[1,2]} → { "a": 1, "b": [1, 2] }
fn spaced(@arena a: mem.Allocator, value: []const u8) []const u8 {
    var out = List(u8).init(a);
    var quoted = false;
    for c, i in value, [0..) {
        if (quoted) {
            out.push(c);
            if (c == '"' and !escaped(value, i)) quoted = false;
            continue;
        }
        if (c == '}' and value[i - 1] != '{') out.push(' ');
        out.push(c);
        if (c == '"') quoted = true;
        if (c == ':' or c == ',' or c == '{' and value[i + 1] != '}') out.push(' ');
    }
    return out.items;
}

// i 处的引号前面有单数个反斜杠
fn escaped(s: []const u8, i: usize) bool {
    var n: usize = 0;
    while (n < i and s[i - 1 - n] == '\\') n += 1;
    return n % 2 == 1;
}

// i 所在那一行开头的空白
fn pad_at(source: []const u8, i: usize) []const u8 {
    const from = if (source[0..i].last_index_of("\n")) |k| k + 1 else 0;
    const line = source[from..i];
    return line[0 .. line.len - line.trim_start().len];
}

// 从 i 起这一行剩下的只有空白和注释：到行尾（换行的前面）为止；还有别的是 null
fn rest_of_line(source: []const u8, from: usize) ?usize {
    var i = from;
    while (i < source.len) {
        const rest = source[i..];
        if (rest[0] == '\n' or rest.starts_with("\r\n")) return i;
        if (rest[0] in .{ ' ', '\t', '\r' }) i += 1
        else if (rest.starts_with("//")) {
            const end = source.line_end(i);
            return if (end > i and source[end - 1] == '\r') end - 1 else end;
        } else if (rest.starts_with("/*")) {
            const n = rest.index_of("*/") ?? return null;
            if (rest[0..n].contains("\n")) return null;
            i += n + 2;
        } else return null;
    }
    return i;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.random.{Random};

test "json.edit：换掉、加上、补上缺的对象，注释和排版照旧" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const src = "// 头\n{\n    \"name\": \"app\", // 名字\n    \"deps\": {},\n    \"tags\": [\n        \"x\", // 一\n        \"y\"  // 二\n    ] /* 完 */\n}\n";
    try #expect((try edit(a, src, "name", "b")).eql(src.replace(a, "\"app\"", "\"b\"")));
    try #expect((try edit(
        a,
        src,
        "deps.std",
        .{ .path = "../std" }
    )).contains("\"deps\": {\n        \"std\": { \"path\": \"../std\" }\n    },"));
    try #expect((try edit(a, src, "tags.2", "z")).contains("\"y\",  // 二\n        \"z\"\n    ] /* 完 */"));
    try #expect((try edit(a, src, "a.b.c", true)).ends_with("], /* 完 */\n    \"a\": { \"b\": { \"c\": true } }\n}\n"));
    try #expect((try edit(a, "{\"a\":1}", "b", "x")) == "{\"a\":1,\"b\":\"x\"}"); // 紧凑的照样紧凑
    try #expect((try edit(a, "{ \"a\": 1 }", "b", "x")) == "{ \"a\": 1, \"b\": \"x\" }");
    try #expect((try edit(a, "{\r\n\t\"a\": 1,\r\n}\r\n", "b", "x")) == "{\r\n\t\"a\": 1,\r\n\t\"b\": \"x\",\r\n}\r\n"); // 制表符、CRLF、末尾的逗号
    try #expect((try edit(a, "{\n  // 还没有\n}", "b", "x")) == "{\n  // 还没有\n  \"b\": \"x\"\n}");
    try #expect((try edit(a, "{\n  \"k\": null\n}", "k.b", "x")) == "{\n  \"k\": { \"b\": \"x\" }\n}");
    const dotted = try change_at(a, src, &.{ "deps", "ui.kit" }, "{\"path\":\"../kit\"}"); // 键自己带点的
    try #expect(dotted.apply(a, src).contains("\"deps\": {\n        \"ui.kit\": { \"path\": \"../kit\" }\n    },"));
    for bad in [_].{ []const u8, []const u8 }{
        .{ "{\"a\": 1}", "a.b" }, .{ "[1]", "3" }, .{ "[1]", "x" }, .{ "[1]", "1.a" }
    } { try #expect_error(error.no_such_path, edit(a, bad.0, bad.1, "v")); }
    for bad in [_][]const u8{ "", "{", "{\"a\" 1}", "{\"a\": 1 \"b\": 2}", "{\"a\": \"x}", "/* " } {
        try #expect_error(error.syntax, edit(a, bad, "q", "v"));
    }
}

test "json.erase：连同逗号和自己占的行；只剩它的变成空的；没有的原样" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const src = "{\n  \"a\": 1, // 一\n  \"b\": { \"x\": 1, \"y\": 2 },\n  \"c\": 3 // 三\n}";
    try #expect((try erase(a, src, "a")) == "{\n  \"b\": { \"x\": 1, \"y\": 2 },\n  \"c\": 3 // 三\n}");
    try #expect((try erase(a, src, "c")) == "{\n  \"a\": 1, // 一\n  \"b\": { \"x\": 1, \"y\": 2 }\n}");
    try #expect((try erase(a, src, "b.x")).contains("\"b\": { \"y\": 2 },"));
    try #expect((try erase(a, src, "b.y")).contains("\"b\": { \"x\": 1 },"));
    try #expect((try erase(a, src, "b.z")) == src and (try erase(a, src, "a.z")) == src);
    try #expect((try erase(a, "{\n  \"a\": 1\n}", "a")) == "{}");
    try #expect((try erase(a, "{\"a\":1,\"a\":2,\"b\":3}", "a")) == "{\"b\":3}"); // 写了两遍的都去掉
}

const keys = [_][]const u8{ "k", "name", "a b", "q\"t", "中" };

// 随便造一棵（键不重复）
fn grow(@arena a: mem.Allocator, r: *Random, deep: u32) json.Value {
    return switch (r.below(if (deep == 0) 4 else 7)) {
        0 => .nil,
        1 => .{ .integer = r.range(i64, -5, 100) },
        2 => .{ .string = ([_][]const u8{ "", "a // b", "c, {", "d\\\"]" })[r.range(usize, 0, 4)] },
        3 => .{ .boolean = r.chance(0.5) },
        4, 5 => {
            var o = json.Value{ .object = &.{} };
            for _ in [0..r.below(4)) { o = o.with(a, keys[r.range(usize, 0, keys.len)], grow(a, r, deep - 1)); }
            return o;
        },
        else => {
            const xs = mem.alloc(a, json.Value, r.range(usize, 0, 4));
            for *x in xs { x.* = grow(a, r, deep - 1); }
            return .{ .array = xs };
        }
    };
}

// 随便排版地写出来：换行、缩进、注释、末尾的逗号
const Scribe = struct {
    @arena a: mem.Allocator,
    r: *Random,
    out: List(u8),
    notes: u32 = 0,
    lines: bool,
    newline: []const u8,

    fn gap(self: *Scribe, deep: u32, may_break: bool) void {
        if (self.r.chance(0.12)) { self.notes += 1; self.out.append_slice(" /* {n, */ "); }
        if (!may_break or !self.lines) { if (self.r.chance(0.5)) self.out.push(' '); return; }
        if (self.r.chance(0.2)) { self.notes += 1; self.out.append_slice(" // [n, \""); }
        self.out.append_slice(self.newline);
        for _ in [0..deep) { self.out.append_slice("   "); }
    }

    fn value(self: *Scribe, v: json.Value, deep: u32) !void {
        const n = switch (v) {
            .object => |ms| ms.len,
            .array => |xs| xs.len,
            else => { self.out.append_slice(try json.to_text(self.a, v)); return; }
        };
        const is_list = v == .array;
        self.out.push(if (is_list) '[' else '{');
        for i in [0..n) {
            self.gap(deep + 1, true);
            if (v is .object ms) {
                self.out.append_slice(try json.quote(self.a, ms[i].key));
                self.gap(deep + 1, false);
                self.out.push(':');
                self.gap(deep + 1, false);
                try self.value(ms[i].value, deep + 1);
            } else try self.value(v.array[i], deep + 1);
            if (self.r.chance(0.15)) self.gap(deep + 1, false);
            if (i + 1 < n or self.r.chance(0.3)) self.out.push(',');
        }
        if (n != 0 or self.r.chance(0.3)) self.gap(deep, true);
        self.out.push(if (is_list) ']' else '}');
    }
};

test "随便排版的：改完读出来和 with_at、without_at 算的一样，加一项时注释一条不少" {
    for seed in [0 as u64 .. 1500) {
        var arena = mem.Arena.init(testing.allocator());
        defer arena.deinit();
        const a = arena.allocator();
        var r = Random.init(seed);
        const v = grow(a, &r, 3);
        var w = Scribe{
            .a,
            .r = &r,
            .out = .init(a),
            .lines = r.chance(0.7),
            .newline = if (r.chance(0.2)) "\r\n" else "\n"
        };
        w.gap(0, true);
        try w.value(v, 0);
        w.gap(0, true);
        const src = w.out.items;
        try #expect(try json.parse(json.Value, a, src, .{ .jsonc = true }) == v);
        // 随便一条路径：多半顺着树往下走，有时走偏
        var path = List(u8).init(a);
        var at = v;
        for d in [0..r.range(u32, 1, 4)) {
            if (d != 0) path.push('.');
            if (at is .array xs) {
                const i = r.range(usize, 0, xs.len + 2);
                path.append_slice(fmt.alloc_print(a, $"{i}"));
                at = if (i < xs.len) xs[i] else .nil;
            } else {
                const k = if (at is .object ms and ms.len != 0 and r.chance(0.7)) ms[r.range(usize, 0, ms.len)].key
                    else keys[r.range(usize, 0, keys.len)];
                path.append_slice(k);
                at = at.get(k) ?? .nil;
            }
        }
        const x = grow(a, &r, 2);
        const p = path.items;
        const shown = fmt.alloc_print(a, $"seed {seed}, {p}:\n{src}");
        if (v.with_at(a, p, x)) |want| {
            const got = edit(a, src, p, x) catch |e| { #panic($"{e} at {shown}"); };
            const back = json.parse(json.Value, a, got, .{ .jsonc = true }) catch { #panic($"{shown}\n=>\n{got}"); };
            if (back != want) #panic($"{shown}\n=>\n{got}");
            if (v.at(p) == null)
                if (got.count("/* {n, */")
                    + got.count("// [n, \"") != w.notes) #panic($"lost a comment: {shown}\n=>\n{got}");
        } else |_| try #expect_error(error.no_such_path, edit(a, src, p, x));
        const gone = try erase(a, src, p);
        const left = json.parse(json.Value, a, gone, .{ .jsonc = true }) catch { #panic($"{shown}\n=>\n{gone}"); };
        if (left != v.without_at(a, p)) #panic($"{shown}\n=>\n{gone}");
    }
}

test "去掉一项：键自己带点的按一串键给；没有的是 null" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const text = "{\n  \"deps\": {\n    \"ui.kit\": { \"path\": \"../kit\" }, // 组件\n    \"ui.dom\": { \"path\": \"../dom\" }\n  }\n}\n";
    const c = (try erasing_at(a, text, &.{ "deps", "ui.dom" })).!;
    try #expect(c.apply(a, text) == "{\n  \"deps\": {\n    \"ui.kit\": { \"path\": \"../kit\" } // 组件\n  }\n}\n");
    try #expect(try erasing_at(a, text, &.{ "deps", "ui.style" }) == null);
}

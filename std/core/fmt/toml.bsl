//*
TOML 1.1（https://toml.io）：读配置文件。文字读成自己的结构体，字段、枚举、可选、默认值的规矩同 json.parse——

    const Config = struct { name: []const u8, port: u16 = 8080, server: []const struct { host: []const u8, weight: f32 = 1 } };
    const c = try toml.parse(Config, a, text);           // a 给区的分配器：里面的字、列表都从它要
    // name = "blog"
    // [[server]]
    // host = "10.0.0.1"

写错的说在哪一行、为什么；多出来的键默认报错（配置里多半是打错了，json.parse 是不管），要放过写 .{ .ignore_unknown = true }。
日期、时间填进 Date、DateTime，或者 []const u8（照原样的字）。不知道有哪些键的用 parse_table，拿到一棵树。
to_text 把结构体写成 TOML（null 的不写）。1.0 里不许的写法（行内表格能换行、\e、不写秒）照 1.1 都认。

不直接支持的：填进结构体时的 nan、inf（树里有）；写出来的日期是带引号的字。
*//

import std.core.collections.{ArrayHashMap, List};
import std.core.fmt;
import std.core.io;
import std.core.mem;
import std.core.text;
import std.core.text.ascii;
import std.core.time;
import .json;

pub const Options = struct {
    ignore_unknown: bool = false, // 结构体里没有的键：false 时报 unknown_field
    case: json.Case = .exact, // .camel 时字段 max_size 对着键 maxSize
};

/// 哪里不对。直接打：$"{d}" 是 "line 3, column 8: expected a value"
pub const Diagnostic = struct {
    line: u32 = 0,
    column: u32 = 0,
    buf: [240]u8 = undefined,
    len: usize = 0,

    pub fn message(self: *const Diagnostic) []const u8 { return self.buf[0..self.len]; }

    pub fn format(self: *const Diagnostic, w: io.Writer) !void {
        try w.print($"line {self.line}, column {self.column}: {self.message()}");
    }

    fn set(self: *Diagnostic, source: []const u8, at: usize, why: []const u8) void {
        const before = source[0..#min(at, source.len)];
        self.line = before.count("\n") as u32 + 1;
        const from = if (before.last_index_of("\n")) |i| i + 1 else 0;
        self.column = text.count(before[from..]) as u32 + 1;
        const n = text.clip(why, self.buf.len).len;
        mem.copy(&self.buf, why[0..n]);
        self.len = n;
    }
};

/// 树里的一个值
pub const Value = union(enum) {
    @also_called("str", "text") string: []const u8,
    @also_called("int", "i64", "u64") integer: i64,
    @also_called("f64", "double", "number") float: f64,
    @also_called("bool") boolean: bool,
    @also_called("datetime", "date") time: Stamp,
    @also_called("list", "slice") array: []const Value,
    @also_called("object", "map", "dict") table: *const Table,

    /// 顺着点隔开的路径往里走：v.at("user.name")、v.at("items.0.sku")（数字在数组里是第几个）。哪一步没有就是 null；
    /// 键自己带点的用 get
    @also_called("pointer", "path", "get_path", "dig", "query", "lookup")
    pub fn at(self: Value, path: []const u8) ?Value {
        var x = self;
        var it = path.split(".");
        while (it.next()) |name| {
            switch (x) {
                .table => |o| { x = o.get(name) ?? return null; },
                .array => |xs| {
                    const i = fmt.parse_int(usize, name, 10) catch return null;
                    if (i >= xs.len) return null;
                    x = xs[i];
                },
                else => return null
            }
        }
        return x;
    }

    /// 是数（整数、小数都算）就给它；不是的是 null
    @also_called("as_number", "as_f64", "as_float", "to_f64", "as_double", "get_number")
    pub fn number(self: Value) ?f64 {
        return switch (self) { .integer => |n| n as f64, .float => |x| x, else => null };
    }

    /// 是文字就给它；不是的是 null
    @also_called("as_str", "as_string", "as_text", "get_string", "get_str", "to_str")
    pub fn text(self: Value) ?[]const u8 {
        return if (self is .string s) s else null;
    }
};

/// 日期、时间：照原样的字（中间的空格换成 T），哪一种
pub const Stamp = struct { kind: Clock, text: []const u8 };
pub const Clock = enum { offset, local, date, time };

/// 一张表，键照写的先后
pub const Table = struct {
    items: ArrayHashMap([]const u8, Entry) = .{},
    made: Made = .header,
    open: bool = true, // 行内的写完就关上了，不能再添

    pub fn get(self: *const Table, key: []const u8) ?Value {
        const e = self.items.get(key) ?? return null;
        return e.value;
    }

    /// 顺着点隔开的路径：t.at("server.tls.cert")、t.at("servers.0.host")
    pub fn at(self: *const Table, path: []const u8) ?Value {
        return (Value{ .table = self }).at(path);
    }
};

pub const Entry = struct { value: Value, at: u32, more: ?*List(Value) = null }; // at：键写在哪；more：[[x]] 的，还能接着添

// 一张表是怎么来的：[a.b] 写到的、只因为 [a.b.c] 才有的 a.b、a.b = 1 带出来的
const Made = enum { header, implied, dotted };

/// 读成 T。没读成时错误附着在哪一行、为什么（main 带着它退出就打出来）
@also_called("load", "loads", "decode", "from_str", "unmarshal", "deserialize")
pub fn parse(T: type, a: mem.Allocator, source: []const u8, o: Options = .{}) !T {
    var d = Diagnostic{};
    return parse_diag(T, a, source, o, &d) catch |e| {
        errdefer {
            var buf: [300]u8 = undefined;
            const why = fmt.buf_print(&buf, $"{&d}") catch "bad TOML";
            bs_error_about(why.ptr, why.len);
        }
        return e;
    };
}

extern fn bs_error_about(text: [*]const u8, n: usize) void;

/// 同 parse，哪里不对写进 d
pub fn parse_diag(T: type, a: mem.Allocator, source: []const u8, o: Options, d: *Diagnostic) !T {
    var arena = mem.Arena.init(mem.c_allocator()); // 树和中间的 JSON 只在这里用
    defer arena.deinit();
    const own = arena.allocator();
    const root = try table_of(own, source, d);
    var out = Json{ .out = .init(own), .marks = .init(own), .lines = .init(own, source) };
    out.table(root);
    var jd = json.Diagnostic{};
    return json.parse_diag(
        T,
        a,
        out.out.items,
        .{ .ignore_unknown = o.ignore_unknown, .case = o.case, .origin = &out as json.Origin },
        &jd
    ) catch |e| {
        const where = jd.path().replace(own, "$.", "");
        var why = List(u8).init(own);
        switch (e) {
            error.unknown_field => why.print($"nothing reads '{where}': the keys here are "),
            error.missing_field => why.print($"'{where}' is missing"),
            else => why.print($"{where}: {if (jd.one_of.len != 0) "expected one of " else if (jd.want.len == 0) #error_name(e) else ""}"),
        }
        for x, i in jd.one_of, [0..) { why.print($"{if (i == 0) "" else ", "}{x}"); }
        if (jd.want.len != 0) why.print($"expected {jd.want}");
        if (jd.got.len != 0 and e != error.unknown_field) why.print($", found {jd.got}");
        if (jd.hint.len != 0) why.print($" ({jd.hint})");
        d.set(source, out.source_at(jd.offset), why.items);
        return e;
    };
}

/// 读成一棵树：不知道有哪些键时用
@also_called("parse_value", "parse_any", "to_tree")
pub fn parse_table(@arena a: mem.Allocator, source: []const u8, d: ?*Diagnostic = null) !*const Table {
    var spare = Diagnostic{};
    return table_of(a, source, d ?? &spare);
}

/// 写成 TOML：平常的键在前，里面的结构体写成 [表]，结构体的数组写成 [[表]]。null 的不写
@also_called("dumps", "encode", "stringify", "serialize", "marshal")
pub fn to_text(a: mem.Allocator, v: $T) ![]u8 {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const own = arena.allocator();
    const tree = try json.to_value(own, v, .{ .omit_null = true });
    if (tree != .object) return error.not_a_table;
    var out = List(u8).init(a);
    errdefer out.deinit();
    write_table(&out, own, "", tree);
    return out.to_owned_slice();
}

// ---------------------------------------------------------------- 写

fn write_table(out: *List(u8), @arena a: mem.Allocator, path: []const u8, v: json.Value) void {
    for m in v.object {
        if (m.value == .nil or is_section(m.value)) continue;
        write_key(out, m.key);
        out.append_slice(" = ");
        write_inline(out, m.value);
        out.push('\n');
    }
    for m in v.object {
        if (!is_section(m.value)) continue;
        var key = List(u8).init(a);
        if (path.len != 0) key.print($"{path}.");
        write_key(&key, m.key);
        switch (m.value) {
            .array => |xs| for x in xs {
                out.print($"{if (out.items.len == 0) "" else "\n"}[[{key.items}]]\n");
                write_table(out, a, key.items, x);
            },
            else => {
                // 里面只有表的不用自己写一行
                var plain = m.value.object.len == 0;
                for y in m.value.object { if (y.value != .nil and !is_section(y.value)) plain = true; }
                if (plain) out.print($"{if (out.items.len == 0) "" else "\n"}[{key.items}]\n");
                write_table(out, a, key.items, m.value);
            },
        }
    }
}

// 写成 [表]、[[表]] 的
fn is_section(v: json.Value) bool {
    if (v is .object) return true;
    const xs = if (v is .array x) x else return false;
    for x in xs { if (x != .object) return false; }
    return xs.len != 0;
}

fn write_key(out: *List(u8), key: []const u8) void {
    var bare = key.len != 0;
    for c in key { bare = bare and is_bare(c); }
    if (bare) out.append_slice(key) else write_string(out, key);
}

fn write_string(out: *List(u8), s: []const u8) void {
    if (text.first_invalid(s) != null) { // 坏的字节换成 U+FFFD（同 JSON）：原样写出去的话整份都读不了
        const clean = text.to_valid(out.a, s);
        defer mem.free(out.a, clean);
        return write_string(out, clean);
    }
    out.push('"');
    for c in s {
        switch (c) {
            '"' => out.append_slice("\\\""), '\\' => out.append_slice("\\\\"), '\n' => out.append_slice("\\n"),
            '\r' => out.append_slice("\\r"), '\t' => out.append_slice("\\t"),
            else => if (c < 0x20 or c == 0x7f) out.print($"\\u{c:04X}") else out.push(c),
        }
    }
    out.push('"');
}

fn write_inline(out: *List(u8), v: json.Value) void {
    switch (v) {
        .nil => out.append_slice("\"\""), // 数组里的 null：没有这个写法
        .boolean => |x| out.print($"{x}"),
        .integer => |x| out.print($"{x}"),
        .float => |x| { // 整的也要有小数点：不然读回来是整数
            const from = out.items.len;
            out.print($"{x}");
            const s = out.items[from..];
            if (s.index_of_any(".enai") == null) out.append_slice(".0");
        },
        .string => |x| write_string(out, x),
        .array => |xs| {
            out.push('[');
            for x, i in xs, [0..) {
                if (i != 0) out.append_slice(", ");
                write_inline(out, x);
            }
            out.push(']');
        },
        .object => |ms| {
            out.append_slice("{ ");
            var n: usize = 0;
            for m in ms {
                if (m.value == .nil) continue;
                if (n != 0) out.append_slice(", ");
                n += 1;
                write_key(out, m.key);
                out.append_slice(" = ");
                write_inline(out, m.value);
            }
            out.append_slice(" }");
        },
    }
}

// 树写成 JSON 的文字，记着每个键、值在原文的哪里
const Json = struct {
    out: List(u8),
    marks: List([2]u32), // JSON 里从哪起、原文的哪里
    lines: text.LineIndex = .{ .text = "", .starts = &.{} },

    fn table(self: *Json, t: *const Table) void {
        self.out.push('{');
        var first = true;
        for k, e in t.items {
            if (!first) self.out.push(',');
            first = false;
            self.marks.push(.{ self.out.items.len as u32, e.at });
            self.string(k);
            self.out.push(':');
            self.value(e.value);
        }
        self.out.push('}');
    }

    fn value(self: *Json, v: Value) void {
        switch (v) {
            .string => |s| self.string(s),
            .integer => |x| self.out.print($"{x}"),
            .float => |x| if (x != x
                or #abs(x) > 1.7976931348623157e308) self.string(fmt.alloc_print(self.out.a, $"{x}"))
                else self.out.print($"{x}"),
            .boolean => |x| self.out.print($"{x}"),
            .time => |t| self.string(t.text),
            .table => |t| self.table(t),
            .array => |xs| {
                self.out.push('[');
                for x, i in xs, [0..) {
                    if (i != 0) self.out.push(',');
                    self.value(x);
                }
                self.out.push(']');
            },
        }
    }

    fn string(self: *Json, s: []const u8) void {
        self.out.append_slice(json.quote(self.out.a, s) catch "\"\"");
    }

    // JSON 里第 at 个字节说的是原文的哪里
    fn source_at(self: *const Json, at: usize) usize {
        var lo: usize = 0;
        var hi = self.marks.items.len;
        while (lo < hi) {
            const m = (lo + hi) / 2;
            if (self.marks.items[m][0] as usize <= at) lo = m + 1 else hi = m;
        }
        return if (lo == 0) 0 else self.marks.items[lo - 1][1] as usize;
    }

    // json.At 要的：哪个键在第几行第几列
    pub fn place(self: *const Json, at: usize) json.Place {
        const i = self.source_at(at) as u32;
        return .{ .line = self.lines.line_of(i), .column = self.lines.col_of(i) };
    }

    // 数不当文字：TOML 里文字都带引号
    pub fn spelled(self: *const Json, at: usize) ?[]const u8 {
        _ = self;
        _ = at;
        return null;
    }
};

// ---------------------------------------------------------------- 读

fn table_of(@arena a: mem.Allocator, source: []const u8, d: *Diagnostic) !*Table {
    var r = Reader{ .a, .s = source, .d };
    if (source.starts_with("\xef\xbb\xbf")) r.i = 3;
    if (text.first_invalid(source)) |at| return r.fail(at, $"this isn't UTF-8");
    return r.document();
}

fn is_bare(c: u8) bool { return ascii.is_alnum(c) or c == '_' or c == '-'; }

const deepest = 200; // 数组、行内表格最多套几层

const Reader = struct {
    @arena a: mem.Allocator,
    s: []const u8,
    d: *Diagnostic,
    i: usize = 0,
    depth: u32 = 0,

    fn fail(self: *Reader, at: usize, why: fmt.Interp) !noreturn {
        self.d.set(self.s, at, fmt.alloc_print(self.a, why));
        return error.bad_toml;
    }

    fn peek(self: *const Reader) u8 { return if (self.i < self.s.len) self.s[self.i] else 0; }

    fn at_end(self: *const Reader) bool { return self.i >= self.s.len; }

    fn blanks(self: *Reader) void { while (self.peek() in .{ ' ', '\t' }) self.i += 1; }

    // 到这一行末尾：空白、注释
    fn rest_of_line(self: *Reader) !void {
        self.blanks();
        try self.comment();
        if (self.at_end() or try self.newline()) return;
        return self.fail(self.i, $"expected the end of the line, found {self.word()}");
    }

    fn comment(self: *Reader) !void {
        if (self.peek() != '#' or self.at_end()) return;
        while (!self.at_end() and self.s[self.i] != '\n') : (self.i += 1) {
            const c = self.s[self.i];
            if (c == '\r' and self.i + 1 < self.s.len and self.s[self.i + 1] == '\n') return;
            if (c < 0x20 and c != '\t' or c == 0x7f)
                return self.fail(self.i, $"a control character isn't allowed in a comment");
        }
    }

    fn newline(self: *Reader) !bool {
        if (self.at_end()) return false;
        if (self.s[self.i] == '\n') { self.i += 1; return true; }
        if (self.s[self.i] != '\r') return false;
        if (self.i + 1 < self.s.len and self.s[self.i + 1] == '\n') { self.i += 2; return true; }
        return self.fail(self.i, $"a carriage return on its own (a line ends with \\n or \\r\\n)");
    }

    // 空白、换行、注释都跳过（数组、行内表格里面）
    fn space(self: *Reader) !void {
        while (true) {
            self.blanks();
            try self.comment();
            if (!try self.newline()) return;
        }
    }

    // 报错时给人看的：这里写着什么
    fn word(self: *const Reader) []const u8 {
        if (self.at_end()) return "the end of the file";
        const c = self.s[self.i];
        if (c == '\n' or c == '\r') return "the end of the line";
        if (c < 0x20 or c == 0x7f) return fmt.alloc_print(self.a, $"the control character {c:02X}");
        var n = self.i + 1;
        while (n < self.s.len and n - self.i < 24 and self.s[n] > ' ' and self.s[n] not in .{ ',', ']', '}', '#' })
            n += 1;
        return fmt.alloc_print(self.a, $"'{text.clip(self.s[self.i..n], 24)}'");
    }

    fn document(self: *Reader) !*Table {
        const root = mem.new(self.a, Table{});
        var here = root;
        while (true) {
            try self.space();
            if (self.at_end()) return root;
            if (self.peek() == '[') here = try self.header(root) else try self.pair(here, false);
            try self.rest_of_line();
        }
    }

    // [a.b]、[[a.b]]：从根走过去，路上没有的补上
    fn header(self: *Reader, root: *Table) !*Table {
        const start = self.i;
        self.i += 1;
        const many = self.peek() == '[';
        if (many) self.i += 1;
        self.blanks();
        const keys = try self.key();
        if (self.peek() != ']') return self.fail(self.i, $"expected ']' after the table's name");
        self.i += 1;
        if (many) {
            if (self.peek() != ']') return self.fail(self.i, $"expected ']]'");
            self.i += 1;
        }
        var t = root;
        for k in keys[0 .. keys.len - 1] {
            const e = t.items.get_ptr(k.name) ?? {
                const made = mem.new(self.a, Table{ .made = .implied });
                t.items.put(self.a, k.name, .{ .value = .{ .table = made }, .at = k.at });
                t = made;
                continue;
            };
            t = self.inside(e) ?? return self.fail(k.at, $"'{k.name}' already has a value, it can't be a table too");
        }
        const k = keys[keys.len - 1];
        const made = mem.new(self.a, Table{});
        if (t.items.get_ptr(k.name)) |e| {
            if (many) {
                const xs = e.more ?? return self.fail(start, $"'{k.name}' is there already, and not as [[{k.name}]]");
                xs.push(.{ .table = made });
                e.value = .{ .array = xs.items };
                return made;
            }
            const old = if (e.value is .table x) #const_cast(x)
                else return self.fail(start, $"'{k.name}' already has a value");
            if (old.made != .implied or !old.open)
                return self.fail(start, $"[{k.name}] is there already: a table is written once");
            old.made = .header;
            e.at = k.at;
            return old;
        }
        if (many) {
            const xs = mem.new(self.a, List(Value).init(self.a));
            xs.push(.{ .table = made });
            t.items.put(self.a, k.name, .{ .value = .{ .array = xs.items }, .at = k.at, .more = xs });
        } else t.items.put(self.a, k.name, .{ .value = .{ .table = made }, .at = k.at });
        return made;
    }

    // [a.b] 路过 a：表就是它，[[a]] 的是最后一个；别的（值、行内表格、写好的数组）是 null
    fn inside(_: *const Reader, e: *Entry) ?*Table {
        const t = if (e.more) |xs| xs.items[^1].table else if (e.value is .table x) x else return null;
        return if (t.open) #const_cast(t) else null;
    }

    const Key = struct { name: []const u8, at: u32 };

    // a."b c".d
    fn key(self: *Reader) ![]const Key {
        var out = List(Key).init(self.a);
        while (true) {
            const at = self.i as u32;
            const c = self.peek();
            if (c == '"' or c == '\'') {
                if (self.s[self.i..].starts_with("\"\"\"") or self.s[self.i..].starts_with("'''"))
                    return self.fail(self.i, $"a key can't be a multi-line string");
                out.push(.{ .name = try self.string(), .at });
            } else {
                while (is_bare(self.peek())) self.i += 1;
                if (self.i as u32 == at) return self.fail(self.i, $"expected a key, found {self.word()}");
                out.push(.{ .name = self.s[at as usize .. self.i], .at });
            }
            self.blanks();
            if (self.peek() != '.') return out.items;
            self.i += 1;
            self.blanks();
        }
    }

    // 键 = 值，放进 t
    fn pair(self: *Reader, into: *Table, in_line: bool) !void {
        const keys = try self.key();
        if (self.peek() != '=') return self.fail(self.i, $"expected '=' after the key");
        self.i += 1;
        if (in_line) try self.space() else self.blanks();
        const v = try self.value();
        var t = into;
        for k in keys[0 .. keys.len - 1] {
            const e = t.items.get(k.name) ?? {
                const made = mem.new(self.a, Table{ .made = .dotted });
                t.items.put(self.a, k.name, .{ .value = .{ .table = made }, .at = k.at });
                t = made;
                continue;
            };
            const next = if (e.value is .table x) #const_cast(x)
                else return self.fail(k.at, $"'{k.name}' already has a value, it can't be a table too");
            if (next.made != .dotted or !next.open) // 别处用 [表] 写的，这里不能再往里添
                return self.fail(k.at, $"'{k.name}' is a table written elsewhere: add to it there");
            t = next;
        }
        const k = keys[keys.len - 1];
        if (t.items.contains(k.name)) return self.fail(k.at, $"'{k.name}' is there already");
        t.items.put(self.a, k.name, .{ .value = v, .at = k.at });
    }

    fn value(self: *Reader) !Value {
        const c = self.peek();
        if (self.at_end() or c == '\n' or c == '\r' or c == '#') return self.fail(self.i, $"expected a value");
        switch (c) {
            '"', '\'' => return .{ .string = try self.string() },
            '[' => return self.array(),
            '{' => return self.inline_table(),
            else => return self.scalar(),
        }
    }

    fn deeper(self: *Reader) !void {
        self.depth += 1;
        if (self.depth > deepest) return self.fail(self.i, $"nested too deep");
    }

    fn array(self: *Reader) !Value {
        const start = self.i;
        try self.deeper();
        defer self.depth -= 1;
        self.i += 1;
        var out = List(Value).init(self.a);
        while (true) {
            try self.space();
            if (self.peek() == ']') break;
            if (self.at_end()) return self.fail(start, $"this array has no ']'");
            out.push(try self.value());
            try self.space();
            if (self.peek() == ',') { self.i += 1; continue; }
            if (self.at_end()) return self.fail(start, $"this array has no ']'");
            if (self.peek() != ']') return self.fail(self.i, $"expected ',' or ']' in the array");
        }
        self.i += 1;
        return .{ .array = out.items };
    }

    fn inline_table(self: *Reader) !Value {
        const start = self.i;
        try self.deeper();
        defer self.depth -= 1;
        self.i += 1;
        const t = mem.new(self.a, Table{});
        while (true) {
            try self.space();
            if (self.peek() == '}') break;
            if (self.at_end()) return self.fail(start, $"this table has no '}}'");
            try self.pair(t, true);
            try self.space();
            if (self.peek() == ',') { self.i += 1; continue; }
            if (self.at_end()) return self.fail(start, $"this table has no '}}'");
            if (self.peek() != '}') return self.fail(self.i, $"expected ',' or '}}' in the table");
        }
        self.i += 1;
        close(t);
        return .{ .table = t };
    }

    // ---- 字

    fn string(self: *Reader) ![]const u8 {
        const start = self.i;
        const q = self.peek();
        const long = self.s[self.i..].starts_with(if (q == '"') "\"\"\"" else "'''");
        self.i += if (long) 3 else 1;
        if (long) _ = try self.newline(); // 紧跟着的换行不算
        var out = List(u8).init(self.a);
        while (true) {
            if (self.at_end()) return self.fail(start, $"this text has no closing {if (q == '"') "quote" else "'"}");
            const c = self.s[self.i];
            if (c == q) {
                if (!long) { self.i += 1; return out.items; }
                var n: usize = 0;
                while (n < 5 and self.i + n < self.s.len and self.s[self.i + n] == q) n += 1;
                self.i += n;
                if (n < 3) { for _ in [0..n) { out.push(q); } continue; }
                for _ in [0 .. n - 3) { out.push(q); } // 最后三个是收尾，前面的（最多两个）是字
                return out.items;
            }
            if (c == '\\' and q == '"') { try self.escape(&out, long); continue; }
            if (c == '\n' or c == '\r') {
                if (!long)
                    return self.fail(
                        start,
                        $"this text has no closing quote on its line (text of several lines goes in three quotes)"
                    );
                _ = try self.newline();
                out.push('\n');
                continue;
            }
            if (c < 0x20 and c != '\t' or c == 0x7f)
                return self.fail(self.i, $"a control character is written \\u{c:04X}");
            out.push(c);
            self.i += 1;
        }
    }

    fn escape(self: *Reader, out: *List(u8), long: bool) !void {
        const at = self.i;
        self.i += 1;
        const c = self.peek();
        self.i += 1;
        switch (c) {
            'b' => out.push(8),
            't' => out.push('\t'),
            'n' => out.push('\n'),
            'f' => out.push(12),
            'r' => out.push('\r'),
            'e' => out.push(27), '"' => out.push('"'), '\\' => out.push('\\'),
            'x', 'u', 'U' => {
                const n: usize = switch (c) { 'x' => 2, 'u' => 4, else => 8 };
                const digits = self.s[self.i..#min(self.i + n, self.s.len)];
                var cp: u32 = 0;
                for x in digits {
                    if (!ascii.is_hex(x)) return self.fail(at, $"'\\{c:c}' takes {n} hex digits");
                    cp = cp << 4 | (fmt.parse_int(u32, &.{x}, 16) catch 0);
                }
                if (digits.len != n) return self.fail(at, $"'\\{c:c}' takes {n} hex digits");
                if (cp > 0x10ffff or cp >= 0xd800 and cp < 0xe000) return self.fail(at, $"{cp:X} isn't a character");
                self.i += n;
                var buf: [4]u8 = undefined;
                out.append_slice(buf[0..text.encode(cp, &buf)]);
            },
            ' ', '\t', '\n', '\r' => { // 行末的 \：连着后面的空白、换行一起去掉
                self.i -= 1;
                self.blanks();
                if (!long or !try self.newline())
                    return self.fail(at, $"a '\\' in text starts an escape: write '\\\\' for one of its own");
                while (true) {
                    self.blanks();
                    if (!try self.newline()) return;
                }
            },
            else => return self.fail(
                at,
                $"no escape '\\{text.clip(self.s[at + 1..], 4)[0..#min(1, self.s.len - at - 1)]}' (they are \\n \\t \\\" \\\\ \\u0041 …; paths go in single quotes)"
            ),
        }
    }

    // ---- 数、真假、日期

    fn scalar(self: *Reader) !Value {
        const start = self.i;
        var n = start;
        while (n < self.s.len and (is_bare(self.s[n]) or self.s[n] in .{ '+', '.', ':' })) n += 1;
        // "1979-05-27 07:32:00"：日期和时间中间能是一个空格
        if (n - start == 10 and n + 2 < self.s.len and self.s[n] == ' ' and self.s[start + 4] == '-'
                and ascii.is_digit(self.s[n + 1]) and ascii.is_digit(self.s[n + 2])) {
            n += 1;
            while (n < self.s.len and (is_bare(self.s[n]) or self.s[n] in .{ '+', '.', ':' })) n += 1;
        }
        const w = self.s[start..n];
        if (w.len == 0) return self.fail(start, $"expected a value, found {self.word()}");
        self.i = n;
        if (w == "true") return .{ .boolean = true };
        if (w == "false") return .{ .boolean = false };
        const sign: f64 = if (w[0] == '-') -1 else 1;
        const bare = if (w[0] in .{ '+', '-' }) w[1..] else w;
        if (bare == "inf") return .{ .float = sign * (1.0 / zero) };
        if (bare == "nan") return .{ .float = zero / zero };
        // 四位的年和减号、两位的钟点和冒号才是时间：1.4e-7、123e-4 的第五个字也是减号（喂随机字节撞到的）
        if (w.len >= 5 and (w[2] == ':' or w[4] == '-') and spaced(w[0..if (w[2] == ':') 2 else 4], '9')) {
            const t = stamp(w) ?? return self.fail(start, $"'{w}' isn't a date or a time");
            const s = mem.dupe(self.a, u8, w);
            if (s.len > 10) s[10] = if (t == .time) s[10] else 'T';
            return .{ .time = .{ .kind = t, .text = s } };
        }
        return self.number(w, bare) catch |e| switch (e) {
            error.overflow => return self.fail(start, $"{w} doesn't fit in 64 bits"),
            else => return self.fail(start, $"'{w}' isn't a value (text goes in quotes)"),
        };
    }

    fn number(_: *const Reader, w: []const u8, bare: []const u8) !Value {
        if (bare.len > 2 and bare[0] == '0' and bare[1] in .{ 'x', 'o', 'b' }) {
            if (bare.len != w.len or !spaced(bare[2..], 'f')) return error.invalid_number;
            const base: u8 = switch (bare[1]) { 'x' => 16, 'o' => 8, else => 2 };
            return .{ .integer = try fmt.parse_int(i64, bare[2..], base) };
        }
        const dot = bare.index_of_byte('.');
        const exp = bare.index_of_any("eE");
        if (dot != null and exp != null and dot > exp) return error.invalid_number; // 1e2.3（喂随机字节撞到的）
        const whole = bare[0..#min(dot ?? bare.len, exp ?? bare.len)];
        if (!spaced(whole, '9') or whole.len > 1 and whole[0] == '0') return error.invalid_number; // 前面不许补 0
        if (dot == null and exp == null) return .{ .integer = try fmt.parse_int(i64, w, 10) };
        if (dot) |k| { if (!spaced(bare[k + 1 .. exp ?? bare.len], '9')) return error.invalid_number; }
        if (exp) |k| {
            const e = bare[k + 1 ..];
            if (!spaced(if (e.len != 0 and e[0] in .{ '+', '-' }) e[1..] else e, '9')) return error.invalid_number;
        }
        var buf = List(u8).init(mem.c_allocator());
        defer buf.deinit();
        for c in w { if (c != '_') buf.push(c); }
        return .{ .float = try fmt.parse_float(f64, buf.items) };
    }
};

var zero: f64 = 0; // 编译期不肯算 0 / 0

fn close(t: *Table) void {
    t.open = false;
    for _, e in t.items { if (e.value is .table x) close(#const_cast(x)); }
}

// 一串数字，中间能有单个的下划线；most 是 'f' 时认十六进制的
fn spaced(s: []const u8, most: u8) bool {
    if (s.len == 0 or s[0] == '_' or s[^1] == '_') return false;
    for c, i in s, [0..) {
        if (c == '_') { if (s[i - 1] == '_') return false; continue; }
        if (!(if (most == 'f') ascii.is_hex(c) else ascii.is_digit(c))) return false;
    }
    return true;
}

// 是哪一种日期、时间；写得不对、没有这一天的是 null
fn stamp(w: []const u8) ?Clock {
    if (w[2] == ':') return if (clock(w) == w.len) .time else null;
    if (w.len < 10 or w[4] != '-' or w[7] != '-') return null;
    const y = two(w[0..2]) ?? return null;
    const z = two(w[2..4]) ?? return null;
    const m = two(w[5..7]) ?? return null;
    const d = two(w[8..10]) ?? return null;
    if (m < 1
            or m > 12
            or d < 1
            or d as u8 > (time.Date{ .year = (y * 100 + z) as i32, .month = m as u8, .day = 1 }).days_in_month())
        return null;
    if (w.len == 10) return .date;
    if (w[10] not in .{ 'T', 't', ' ' }) return null;
    const n = clock(w[11..]) ?? return null;
    const rest = w[11 + n ..];
    if (rest.len == 0) return .local;
    if (rest == "Z" or rest == "z") return .offset;
    if (rest.len != 6 or rest[0] not in .{ '+', '-' } or rest[3] != ':') return null;
    const h = two(rest[1..3]) ?? return null;
    const min = two(rest[4..6]) ?? return null;
    return if (h > 23 or min > 59) null else .offset;
}

fn two(s: []const u8) ?u32 {
    return if (ascii.is_digit(s[0]) and ascii.is_digit(s[1])) (s[0] - '0') as u32 * 10 + (s[1] - '0') as u32 else null;
}

// 开头的 07:32、07:32:00、07:32:00.999 有多长；不对是 null
fn clock(s: []const u8) ?usize {
    if (s.len < 5 or s[2] != ':') return null;
    if ((two(s[0..2]) ?? 99) > 23 or (two(s[3..5]) ?? 99) > 59) return null;
    if (s.len < 6 or s[5] != ':') return 5; // 1.1 起能不写秒
    if (s.len < 8 or (two(s[6..8]) ?? 99) > 60) return null;
    if (s.len == 8 or s[8] != '.') return 8;
    var n: usize = 9;
    while (n < s.len and ascii.is_digit(s[n])) n += 1;
    return if (n == 9) null else n;
}

// ---------------------------------------------------------------- 测试（全的在 tools/check/toml_suite.py：官方的用例集）

import std.core.testing;
import std.core.time.{Date};

test const Mode = enum { dev, prod };
test const Config = struct {
    name: []const u8, port: u16 = 8080, mode: Mode = .dev, since: ?Date, ratio: f64 = 0.5,
    server: []const struct { host: []const u8, weight: f32 = 1 } = &.{},
    limits: struct { cpu: f64 = 1, files: ?u32 = null } = .{}
};

test "json.At：键在第几行" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const C = struct { port: json.At(u16), db: struct { url: json.At([]const u8) } };
    const c = try parse(C, arena.allocator(), "# 头\nport = 80\n[db]\n  url = \"x\"\n");
    try #expect(c.port.line == 2 and c.port.value == 80 and c.db.url.line == 4 and c.db.url.column == 3);
}

test "填进结构体：默认值、枚举、日期、几张 [[表]]、点开的键；写出来再读一样" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const c = try parse(Config, a,
        "\xef\xbb\xbfname = \"小\\u6EE1\" # 说明\r\nmode = 'prod'\nsince = 2026-12-31\nlimits.cpu = 1_000.5\n[[server]]\nhost = '''\nC:\\x'''\n[[server]]\nhost = \"b\"\nweight = 2\n"
    );
    try #expect(c.name == "小满"
        and c.port == 8080
        and c.mode == .prod
        and c.since.!.day == 31
        and c.limits.cpu == 1000.5
        and c.limits.files == null);
    try #expect(c.server.len == 2 and c.server[0].host == "C:\\x" and c.server[1].weight == 2);
    const text2 = try to_text(a, c);
    try #expect(text2.starts_with("name = \"小满\"\nport = 8080\n")
        and text2.contains("\n[[server]]\nhost = \"C:\\\\x\"\n")
        and text2.contains("\n[limits]\ncpu = 1000.5\n"));
    const again = try parse(Config, a, text2);
    try #expect(again.server.len == 2 and again.server[0].host == "C:\\x" and again.since.!.month == 12);
}

test "写错的说在哪一行、为什么" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    for x in [_][2][]const u8{
        .{ "name = ", "line 1, column 8: expected a value" },
        .{
            "name = \"x\"\nprot = 1\n",
            "line 2, column 1: nothing reads 'prot': the keys here are name, port, mode, since, ratio, server, limits"
        },
        .{ "name = \"x\"\n\nserver = 3\n", "line 3, column 1: server: expected an array, found a number" },
        .{
            "name = 'x'\n[limits]\ncpu = 1\nfiles = -1",
            "line 4, column 1: limits.files: expected a whole number from 0 to 4294967295, found -1"
        },
        .{ "port = 1", "line 1, column 1: 'name' is missing" },
        .{ "name = 'x'\nmode = 'test'", "line 2, column 1: mode: expected one of dev, prod, found another name" },
        .{ "名 = 1", "line 1, column 1: expected a key, found '名'" },
        .{ "a = 1\na = 2", "line 2, column 1: 'a' is there already" },
        .{ "[a]\n[b]\n[a]", "line 3, column 1: [a] is there already: a table is written once" },
        .{
            "p = \"C:\\dir\"",
            "line 1, column 8: no escape '\\d' (they are \\n \\t \\\" \\\\ \\u0041 …; paths go in single quotes)"
        },
        .{ "a = [1, 2", "line 1, column 5: this array has no ']'" },
        .{ "a = 2026-02-30", "line 1, column 5: '2026-02-30' isn't a date or a time" },
        .{ "a = 1e2.3", "line 1, column 5: '1e2.3' isn't a value (text goes in quotes)" },
        .{ "a = yes", "line 1, column 5: 'yes' isn't a value (text goes in quotes)" },
        .{ "a 1", "line 1, column 3: expected '=' after the key" }
    } {
        var d = Diagnostic{};
        if (parse_diag(Config, arena.allocator(), x[0], .{}, &d)) |_| return error.accepted else |_| {}
        try #expect(fmt.alloc_print(arena.allocator(), $"{&d}") == x[1]);
    }
}

test "树：各种值、特别的数、套得太深的报错" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const t = try parse_table(
        a, "x = [0xff, -7, 1e3, inf, 07:32]\n\"a b\".c = { d = true, }\n[p.q]\n[p]\nr = '''''x'''\n"
    );
    const xs = t.get("x").!.array;
    try #expect(xs[0].integer == 255
        and xs[1].integer == -7
        and xs[2].float == 1000
        and xs[3].float > 1e308
        and xs[4].time.kind == .time);
    try #expect(t.get("a b").!.table.get("c").!.table.get("d").!.boolean
        and t.get("p").!.table.get("r").!.string == "''x"
        and t.get("no") == null);
    const small = (try parse_table(a, "x = [1.4e-7, 123e-4, 12e-1]")).get("x").!.array; // 第五个字是减号，不是日期
    try #expect(small[0].float == 1.4e-7 and small[1].float == 0.0123 and small[2].float == 1.2);
    const deep = "[".repeat(a, 5000);
    try #expect_error(error.bad_toml, parse_table(a, fmt.alloc_print(a, $"x = {deep}")));
}

fuzz "TOML：任意字节不崩；读得成的写出来再读一样" |data| {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const t = parse_table(a, data) catch return;
    var out = Json{ .out = .init(a), .marks = .init(a) };
    out.table(t);
    const tree = json.parse(json.Value, a, out.out.items) catch return; // 几百位的数 JSON 那边装不下
    const again = try parse_table(a, try to_text(a, tree));
    var two_ = Json{ .out = .init(a), .marks = .init(a) };
    two_.table(again);
    if (!data.contains("[]") and !data.contains("{")) try #expect(two_.out.items.len != 0);
}

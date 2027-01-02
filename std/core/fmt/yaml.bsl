//*
YAML 1.2（https://yaml.org/spec/1.2.2）：CI、docker-compose、OpenAPI 这些文件。读成自己的结构体，字段、枚举、可选、默认值的规矩同 json.parse——

    const Job = struct { image: []const u8, env: ArrayHashMap([]const u8, []const u8) = .{}, steps: []const []const u8 };
    const c = try yaml.parse(Job, a, text);              // a 给区的分配器：里面的字、列表都从它要
    // image: debian:13
    // env: { TZ: Asia/Shanghai, VERSION: 1.10 }
    // steps:
    //   - make
    //   - make test

- 写错的说在哪一行、为什么；多出来的键默认报错（配置里多半是打错了），要放过写 .{ .ignore_unknown = true }；同一个键写两遍是错。
- 字段是文字时照写的字给：version: 1.10 是 "1.10"，不会变成 1.1；zip: 01234 前面的 0 也在。
- 要说得出写在第几行的字段写成 json.At(T)（.value、.line、.column）；不知道有哪些键的读成 yaml.Value。
- 一个文件里 --- 隔开的几份用 parse_all；to_text 把结构体、json.Value 写成 YAML。
- 认得的值照 1.2 的核心规矩：null、~、true / false、数（0x1f、0o17 也是）、.inf、.nan。yes、no、on、off 是文字（1.1 里是真假，挪威的
  NO 就是这样变成 false 的）。
- 锚点和别名（&x、*x）、合并（<<: *base，1.1 的写法，大家都在用）、标签 !!str 这几个都认；自己定的标签（!Ref）当没写，里面照文字读。

不支持的：拿列表、映射当键（报错）；指着自己的别名（报错）；填进结构体时的 .nan、.inf（json.Value 里是文字）。
别名套别名、展开以后大得离谱的（billion laughs）是 error.too_big，不会把内存吃光。
*//

import std.core.collections.{HashMap, List};
import std.core.fmt;
import std.core.io;
import std.core.mem;
import std.core.text;
import std.core.text.ascii;
import .json;

/// 不知道有哪些键的：一棵树（就是 json.Value，`v.at("jobs.build.steps.0.run")` 这样取）
pub const Value = json.Value;

pub const Options = struct {
    ignore_unknown: bool = false, // 结构体里没有的键：false 时报 unknown_field
    case: json.Case = .exact, // .camel 时字段 max_size 对着键 maxSize
    merge: bool = true, // <<: *base 是把那边的键并进来；false 时 << 就是一个键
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

/// 读成 T。没读成时错误附着在哪一行、为什么（main 带着它退出就打出来）。空的文件当 null；有几份的是错，用 parse_all
@also_called("load", "loads", "safe_load", "decode", "from_str", "unmarshal", "deserialize", "parse_value")
pub fn parse(T: type, a: mem.Allocator, source: []const u8, o: Options = .{}) !T {
    var d = Diagnostic{};
    return parse_diag(T, a, source, o, &d) catch |e| { errdefer said(&d); return e; };
}

/// --- 隔开的几份，一份一个 T
@also_called("load_all", "safe_load_all", "parse_many", "documents")
pub fn parse_all(T: type, a: mem.Allocator, source: []const u8, o: Options = .{}) ![]T {
    var d = Diagnostic{};
    return all_of(T, a, source, o, &d) catch |e| { errdefer said(&d); return e; };
}

/// 同 parse，哪里不对写进 d
pub fn parse_diag(T: type, a: mem.Allocator, source: []const u8, o: Options, d: *Diagnostic) !T {
    var arena = mem.Arena.init(mem.c_allocator()); // 树和中间的 JSON 只在这里用
    defer arena.deinit();
    var r = try Reader.open(arena.allocator(), source, d);
    const docs = try r.stream();
    if (docs.len > 1)
        return r.fail(
            docs[1].at, error.more_than_one, $"a second document starts here: read them with 'yaml.parse_all'"
        );
    return fill(T, a, &r, if (docs.len == 0) &nothing else docs[0], o);
}

fn all_of(T: type, a: mem.Allocator, source: []const u8, o: Options, d: *Diagnostic) ![]T {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var r = try Reader.open(arena.allocator(), source, d);
    const docs = try r.stream();
    var out = List(T).init(a);
    errdefer { for x in out.items { json.free(T, a, x); } out.deinit(); }
    for n in docs { out.push(try fill(T, a, &r, n, o)); }
    return out.to_owned_slice();
}

const nothing = Node{ .at = 0, .data = .{ .scalar = .{ .text = "", .plain = true } } };

extern fn bs_error_about(text: [*]const u8, n: usize) void;

fn said(d: *const Diagnostic) void {
    var buf: [300]u8 = undefined;
    const why = fmt.buf_print(&buf, $"{d}") catch "bad YAML";
    bs_error_about(why.ptr, why.len);
}

fn fill(T: type, a: mem.Allocator, r: *Reader, root: *const Node, o: Options) !T {
    const own = r.a;
    var out = Json{ .r = r, .out = .init(own), .marks = .init(own), .merge = o.merge, .lines = .init(own, r.s) };
    try out.value(root);
    var jd = json.Diagnostic{};
    return json.parse_diag(T, a, out.out.items, .{
        .ignore_unknown = o.ignore_unknown, .case = o.case, .origin = &out as json.Origin
    }, &jd) catch |e| {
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
        // 没人读的键：它停在值上，要说的是键
        r.d.set(r.s, out.node_at(if (e == error.unknown_field) jd.offset -| 1 else jd.offset).at, why.items);
        return e;
    };
}

// ---------------------------------------------------------------- 树

const Node = struct { at: usize, data: Data, tag: []const u8 = "", anchor: []const u8 = "", done: bool = true };
const Data = union(enum) { scalar: Scalar, list: []const *const Node, map: []const Pair };
const Scalar = struct { text: []const u8, plain: bool }; // plain：没有引号，可能是数、真假
const Pair = struct { key: *const Node, value: *const Node };

// 没有引号的字是什么
const Kind = enum { word, nil, truth, whole, real, wild };

fn kind_of(s: []const u8) Kind {
    if (s in .{ "", "~", "null", "Null", "NULL" }) return .nil;
    if (s in .{ "true", "True", "TRUE", "false", "False", "FALSE" }) return .truth;
    if (s.len > 2 and s[0] == '0' and s[1] in .{ 'x', 'o' }) {
        const digits = s[2..];
        return if (digits.all(|c| => if (s[1] == 'x') ascii.is_hex(c) else c >= '0' and c <= '7')) .whole else .word;
    }
    const sign = s[0] in .{ '+', '-' };
    const t = if (sign) s[1..] else s;
    if (t in .{ ".inf", ".Inf", ".INF" } or !sign and t in .{ ".nan", ".NaN", ".NAN" }) return .wild;
    if (t.len == 0) return .word;
    var i: usize = 0;
    while (i < t.len and ascii.is_digit(t[i])) i += 1;
    const whole = i;
    if (i == t.len) return .whole;
    var part: usize = 0;
    if (t[i] == '.') {
        i += 1;
        while (i < t.len and ascii.is_digit(t[i])) { i += 1; part += 1; }
    }
    if (whole + part == 0) return .word;
    if (i < t.len and t[i] in .{ 'e', 'E' }) {
        i += 1;
        if (i < t.len and t[i] in .{ '+', '-' }) i += 1;
        const from = i;
        while (i < t.len and ascii.is_digit(t[i])) i += 1;
        if (i == from) return .word;
    }
    return if (i == t.len) .real else .word;
}

// 树写成 JSON 的文字，记着每个键、值是哪个节点：报错说得出在哪一行，文字的字段拿得到原来怎么写的
const Json = struct {
    r: *Reader,
    out: List(u8),
    marks: List(Mark),
    merge: bool,
    lines: text.LineIndex,

    const Mark = struct { to: u32, node: *const Node };

    fn value(self: *Json, n: *const Node) !void {
        if (self.out.items.len > most)
            return self.r.fail(n.at, error.too_big, $"the aliases here unfold into too much");
        self.marks.push(.{ .to = self.out.items.len as u32, .node = n });
        switch (n.data) {
            .scalar => |s| try self.scalar(n, s),
            .list => |xs| {
                self.out.push('[');
                for x, i in xs, [0..) {
                    if (i != 0) self.out.push(',');
                    try self.value(x);
                }
                self.close(n, ']');
            },
            .map => |ps| {
                self.out.push('{');
                var first = true;
                for p in ps {
                    if (self.merge and is_merge(p.key)) continue;
                    try self.pair(&p, &first);
                }
                if (self.merge) for p in ps { if (is_merge(p.key)) (try self.merged(ps, p.value, &first)); }
                self.close(n, '}');
            },
        }
    }

    // 右括号也算这个节点的：少了的键在这里才知道
    fn close(self: *Json, n: *const Node, c: u8) void {
        self.marks.push(.{ .to = self.out.items.len as u32, .node = n });
        self.out.push(c);
    }

    fn pair(self: *Json, p: *const Pair, first: *bool) !void {
        if (!first.*) self.out.push(',');
        first.* = false;
        if (p.key.data != .scalar)
            return self.r.fail(p.key.at, error.unsupported_key, $"a list or a mapping can't be a key here");
        self.marks.push(.{ .to = self.out.items.len as u32, .node = p.key });
        self.string(p.key.data.scalar.text);
        self.out.push(':');
        try self.value(p.value);
    }

    // <<: 后面的一份、几份映射并进来：自己写了的、前面并过的不动
    fn merged(self: *Json, own: []const Pair, from: *const Node, first: *bool) !void {
        const one = [_]*const Node{from};
        const all: []const *const Node = if (from.data is .list xs) xs else &one;
        for m, i in all, [0..) {
            if (m.data != .map) return self.r.fail(m.at, error.syntax, $"'<<' merges a mapping, or a list of them");
            for p in m.data.map {
                if (is_merge(p.key)) { try self.merged(own, p.value, first); continue; }
                if (p.key.data != .scalar) continue;
                const key = p.key.data.scalar.text;
                if (has_key(own, key)) continue;
                if (all[0..i].any(|y| => has_key(y.data.map, key))) continue;
                try self.pair(&p, first);
            }
        }
    }

    fn scalar(self: *Json, n: *const Node, s: Scalar) !void {
        var kind: Kind = if (s.plain and n.tag.len == 0) kind_of(s.text) else .word;
        if (n.tag.len != 0) {
            const was = kind_of(s.text);
            switch (n.tag) {
                "tag:yaml.org,2002:int" => kind = if (was == .whole) was
                    else return self.r.fail(
                        n.at, error.syntax, $"'{s.text}' isn't a whole number, as '!!int' says it is"
                    ),
                "tag:yaml.org,2002:float" => kind = if (was in .{ .whole, .real, .wild }) was
                    else return self.r.fail(n.at, error.syntax, $"'{s.text}' isn't a number, as '!!float' says it is"),
                "tag:yaml.org,2002:bool" => kind = if (was == .truth) was
                    else return self.r.fail(
                        n.at, error.syntax, $"'{s.text}' isn't true or false, as '!!bool' says it is"
                    ),
                "tag:yaml.org,2002:null" => kind = .nil,
                else => {},
            }
        }
        const t = s.text;
        switch (kind) {
            .word, .wild => self.string(t),
            .nil => self.out.append_slice("null"),
            .truth => self.out.append_slice(if (t[0] in .{ 't', 'T' }) "true" else "false"),
            .whole => {
                if (t.len > 2 and t[1] in .{ 'x', 'o' }) {
                    const x = fmt.parse_int(u64, t[2..], if (t[1] == 'x') 16 else 8) catch return self.string(t);
                    self.out.print($"{x}");
                    return;
                }
                const neg = t[0] == '-';
                const digits = t.trim_start("+-").trim_start("0");
                if (digits.len > 308) return self.string(t); // 大得装不下（同下面）
                if (neg and digits.len != 0) self.out.push('-');
                self.out.append_slice(if (digits.len == 0) "0" else digits);
            },
            .real => { // .5、1.、+1e3：补成 JSON 认的样子
                const x = fmt.parse_float(f64, t) catch return self.string(t);
                if (!(x - x == 0)) return self.string(t); // 大得装不下的：多半是没加引号的哈希（12e345678…），照写的字给
                if (t[0] == '-') self.out.push('-');
                const u = t.trim_start("+-");
                const e = u.index_of_any("eE") ?? u.len;
                const dot = u[0..e].index_of(".") ?? e;
                const head = u[0..dot].trim_start("0");
                self.out.append_slice(if (head.len == 0) "0" else head);
                if (dot + 1 < e) self.out.append_slice(u[dot..e]);
                self.out.append_slice(u[e..]);
            },
        }
    }

    fn string(self: *Json, s: []const u8) void {
        self.out.append_slice(json.quote(self.out.a, s) catch "\"\"");
    }

    // JSON 里第 at 个字节是哪个节点的
    fn node_at(self: *const Json, at: usize) *const Node {
        const all = self.marks.items;
        var lo: usize = 0;
        var hi = all.len;
        while (lo < hi) {
            const m = (lo + hi) / 2;
            if (all[m].to as usize <= at) lo = m + 1 else hi = m;
        }
        return if (lo == 0) &nothing else all[lo - 1].node;
    }

    pub fn place(self: *const Json, at: usize) json.Place {
        const i = self.node_at(at).at as u32;
        return .{ .line = self.lines.line_of(i), .column = self.lines.col_of(i) };
    }

    // 填进文字的字段的数、真假：照写的字
    pub fn spelled(self: *const Json, at: usize) ?[]const u8 {
        const n = self.node_at(at);
        return if (n.data is .scalar s) s.text else "";
    }
};

const most = 64 << 20;

fn is_merge(k: *const Node) bool { return k.data is .scalar s and s.plain and s.text == "<<" and k.tag.len == 0; }

fn has_key(ps: []const Pair, key: []const u8) bool {
    return ps.any(|p| => p.key.data is .scalar s and s.text == key);
}

// ---------------------------------------------------------------- 读

// 锚点、标签；at 是头一个写在哪
const Props = struct { tag: []const u8 = "", anchor: []const u8 = "", at: ?usize = null };
// 节点写在哪：compact 是“- ”“? ”后面，同一行里能接着开一层；value 是“键: ”后面，要开一层得换行；top 是一份的最外面
// explicit 是写明的“? ”“: ”后面：同 compact，列表还能和它对齐
const Spot = enum { top, compact, explicit, value };
const Gap = struct { lines: u32 = 0, tab: bool = false }; // 跳过了几个换行；记号前面（同一行里）有没有制表符

const deepest = 200;

const Reader = struct {
    @arena a: mem.Allocator,
    s: []const u8,
    d: *Diagnostic,
    i: usize = 0,
    bol: usize = 0, // 现在这一行从哪起
    depth: u32 = 0,
    anchors: HashMap([]const u8, *Node) = .{},
    handles: HashMap([]const u8, []const u8) = .{}, // %TAG 定的
    ended: bool = true, // 上一份用 ... 收了尾，或者还没开始：后面能直接写指令

    fn open(@arena a: mem.Allocator, source: []const u8, d: *Diagnostic) !Reader {
        var s = source;
        if (s.contains("\r")) { // 换行都算 \n；行号不变
            var out = List(u8).init(a);
            for c, i in s, [0..) {
                if (c != '\r') out.push(c) else if (i + 1 == s.len or s[i + 1] != '\n') out.push('\n');
            }
            s = out.items;
        }
        var r = Reader{ .a, .s, .d };
        if (text.first_invalid(s)) |at| return r.fail(at, error.syntax, $"this isn't UTF-8");
        for c, i in s, [0..) {
            if (c < 0x20 and c not in .{ '\n', '\t' } or c == 0x7f)
                return r.fail(i, error.syntax, $"a control character: write it in double quotes, '\"\\x{c:02x}\"'");
        }
        r.skip_bom();
        return r;
    }

    fn skip_bom(self: *Reader) void {
        if (self.s[self.i..].starts_with("\xef\xbb\xbf")) { self.i += 3; self.bol = self.i; }
    }

    @cold
    fn fail(self: *Reader, at: usize, e: anyerror, why: fmt.Interp) anyerror {
        self.d.set(self.s, at, fmt.alloc_print(self.a, why));
        return e;
    }

    fn bad(self: *Reader, why: fmt.Interp) anyerror { return self.fail(self.i, error.syntax, why); }

    fn more(self: *const Reader) bool { return self.i < self.s.len; }
    fn now(self: *const Reader) u8 { return if (self.i < self.s.len) self.s[self.i] else 0; }

    // 第 i 个是空白、换行，或者到头了
    fn blank(self: *const Reader, i: usize) bool { return i >= self.s.len or self.s[i] in .{ ' ', '\t', '\n' }; }

    fn column(self: *const Reader) isize { return (self.i - self.bol) as isize; }

    // 这一行开头有几个空格（缩进只认空格）
    fn indent(self: *const Reader) isize {
        var k = self.bol;
        while (k < self.s.len and self.s[k] == ' ') k += 1;
        return (k - self.bol) as isize;
    }

    // --- 或者 ... 在行首
    fn marker(self: *const Reader, i: usize) bool {
        if (i + 3 > self.s.len or i != 0 and self.s[i - 1] != '\n') return false;
        const t = self.s[i .. i + 3];
        return (t == "---" or t == "...") and self.blank(i + 3);
    }

    // 空白、注释、换行都跳过
    fn skip(self: *Reader) Gap {
        var g = Gap{};
        while (self.more()) {
            const c = self.s[self.i];
            if (c == '\n') { g.lines += 1; g.tab = false; self.i += 1; self.bol = self.i; }
            else if (c == ' ') self.i += 1
            else if (c == '\t') { g.tab = true; self.i += 1; }
            else if (c == '#' and (self.i == self.bol or self.s[self.i - 1] in .{ ' ', '\t' })) {
                while (self.more() and self.s[self.i] != '\n') self.i += 1;
            } else break;
        }
        return g;
    }

    // 一个值写完了：这一行后面只能是注释
    fn line_done(self: *Reader) !void {
        while (self.more() and self.s[self.i] in .{ ' ', '\t' }) self.i += 1;
        if (!self.more() or self.s[self.i] == '\n') return;
        if (self.s[self.i] == '#' and self.s[self.i - 1] in .{ ' ', '\t' }) return;
        if (self.s[self.i] == ':' and self.blank(self.i + 1))
            return self.bad($"a mapping can't start here: put it on the next line, indented, or quote the text with the ':'");
        if (self.s[self.i] == '#') return self.bad($"a comment needs a space before the '#'");
        return self.bad($"this is left over after the value: one value to a line, or quotes around the whole of it");
    }

    // ------------------------------------------------------------ 一份一份

    fn stream(self: *Reader) ![]const *const Node {
        var out = List(*const Node).init(self.a);
        while (true) {
            const began = try self.directives();
            if (!began) {
                _ = self.skip();
                if (!self.more()) return out.items;
                if (self.s[self.i..].starts_with("...") and self.marker(self.i)) { try self.finish(); continue; }
            }
            self.anchors = .{};
            self.ended = false;
            const n = try self.node(-1, .top);
            out.push(n);
            _ = self.skip();
            if (!self.more()) return out.items;
            if (!self.marker(self.i)) {
                if (self.column() == 0 and n.data == .map) return self.bad($"expected 'key: value' here");
                return self.bad($"this doesn't belong to anything above it: check its indentation");
            }
            if (self.now() == '.') (try self.finish());
        }
    }

    // ... 收尾
    fn finish(self: *Reader) !void {
        self.i += 3;
        try self.line_done();
        _ = self.skip();
        self.skip_bom();
        self.ended = true;
    }

    // %YAML、%TAG 和 ---；有 --- 是 true
    fn directives(self: *Reader) !bool {
        self.handles = .{};
        var any = false;
        var version = false;
        while (true) {
            _ = self.skip();
            if (self.ended and self.now() == '%' and self.i == self.bol) {
                const from = self.i;
                while (self.more() and self.s[self.i] != '\n') self.i += 1;
                const line = self.s[from..self.i].before(" #").trim();
                var words = line.split_whitespace();
                const name = words.next() ?? "";
                any = true;
                if (name == "%YAML") {
                    const v = words.next() ?? "";
                    if (version
                            or words.next() != null
                            or !v.starts_with("1.")
                            or v[2..].len == 0
                            or !v[2..].all(|c| => ascii.is_digit(c)))
                        return self.fail(from, error.syntax, $"expected one '%YAML 1.2'");
                    version = true;
                } else if (name == "%TAG") {
                    const handle = words.next() ?? "";
                    const prefix = words.next() ?? return self.fail(
                        from, error.syntax, $"expected '%TAG !name! prefix'"
                    );
                    self.handles.put(self.a, handle, prefix);
                }
                continue;
            }
            if (self.more() and self.marker(self.i) and self.now() == '-') { self.i += 3; return true; }
            if (any) return self.bad($"a '---' line has to follow the directives ('%…')");
            return false;
        }
    }

    // ------------------------------------------------------------ 块

    fn make(self: *Reader, at: usize, p: Props, data: Data) *Node {
        const n = mem.create(self.a, Node);
        n.* = .{ .at, .data, .tag = p.tag, .anchor = p.anchor };
        if (p.anchor.len != 0) self.anchors.put(self.a, p.anchor, n);
        return n;
    }

    fn empty(self: *Reader, p: Props) *Node {
        return self.make(p.at ?? self.i, p, .{ .scalar = .{ .text = "", .plain = true } });
    }

    // 锚点先登记着：里面又指回来的（&a [*a]）认得出
    fn announce(self: *Reader, p: Props, at: usize) *Node {
        const n = mem.create(self.a, Node);
        n.* = .{ .at, .data = nothing.data, .tag = p.tag, .anchor = p.anchor, .done = false };
        if (p.anchor.len != 0) self.anchors.put(self.a, p.anchor, n);
        return n;
    }

    // 在缩进 n 里面的一个值（外面那层在第 n 列）
    fn node(self: *Reader, n: isize, spot: Spot) !*Node {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > deepest) return self.bad($"nested too deep");
        const first = self.skip();
        var gap = first;
        var fresh = gap.lines != 0 or spot == .top and self.i == self.bol + self.indent() as usize; // 记号在它那一行的头上
        var outer = Props{}; // 自己占一行的：是整个值的
        var own = Props{}; // 和值在一行的：值是映射的话，是头一个键的
        while (self.now() in .{ '&', '!' } and !(fresh and self.indent() <= n)) {
            try self.property(&own);
            gap = self.skip();
            if (gap.lines != 0) {
                outer = try self.both(outer, own);
                own = .{};
                fresh = true;
            }
        }
        const at = if (fresh) self.indent() else self.column();
        const c = self.now();
        const dash = c == '-' and self.blank(self.i + 1);
        // 列表能和外面那个键对齐
        const inside = !fresh or at > n or dash and spot in .{ .value, .explicit } and at == n;
        if (!self.more() or self.marker(self.i) or !inside) return self.empty(try self.both(outer, own));
        const opens = fresh or spot in .{ .compact, .explicit }; // 这里能开一层块
        if (dash) {
            if (!opens or own.at != null) return self.bad($"a list can't start here: put '- ' on the next line");
            if (gap.tab) return self.bad($"a tab can't indent a list: use spaces");
            return self.sequence(at, outer);
        }
        if (c == '?' and self.blank(self.i + 1)) {
            if (!opens or own.at != null) return self.bad($"a mapping can't start here: put it on the next line");
            if (gap.tab) return self.bad($"a tab can't indent a mapping: use spaces");
            return self.mapping(at, outer, null);
        }
        if (c in .{ '|', '>' }) return self.block_text(n, try self.both(outer, own));
        // 一行里后面跟着“: ”的是键
        const start = self.i;
        const key = try self.key(n, own);
        if (key) |k| {
            if (!opens)
                return self.fail(
                    start, error.syntax,
                    $"a mapping can't start here: put it on the next line, indented, or quote the text with the ':'"
                );
            if (gap.tab) return self.fail(start, error.syntax, $"a tab can't indent a mapping: use spaces");
            return self.mapping(if (own.at != null and !fresh) (own.at - self.bol) as isize else at, outer, k);
        }
        const p = try self.both(outer, own);
        if (fresh and self.indent() <= n) return self.bad($"this has to be indented more than the key above it");
        const v = try self.flow(n, p, false);
        try self.line_done();
        return v;
    }

    fn both(self: *Reader, x: Props, y: Props) !Props {
        if (x.tag.len != 0 and y.tag.len != 0)
            return self.fail(y.at ?? self.i, error.syntax, $"one value has two tags");
        if (x.anchor.len != 0 and y.anchor.len != 0)
            return self.fail(y.at ?? self.i, error.syntax, $"one value has two anchors");
        return .{
            .tag = if (x.tag.len != 0) x.tag else y.tag, .anchor = if (x.anchor.len != 0) x.anchor else y.anchor,
            .at = x.at ?? y.at
        };
    }

    // 现在这里是不是一个写在一行里的键：是的话读了它、停在冒号后面；不是的话什么也没动
    fn key(self: *Reader, n: isize, p: Props) !?*Node {
        const i = self.i;
        const bol = self.bol;
        if (self.now() == ':' and self.blank(self.i + 1)) { self.i += 1; return self.empty(p); }
        if (!self.key_ahead()) return null;
        const k = try self.flow(n, p, true);
        while (self.now() in .{ ' ', '\t' }) self.i += 1;
        if (self.bol == bol and self.now() == ':' and self.blank(self.i + 1) and self.i - i <= 1024) {
            self.i += 1;
            return k;
        }
        self.i = i;
        self.bol = bol;
        return null;
    }

    // 不真的读，先看这一行里有没有当得了键的冒号：没有的就不用读两遍
    fn key_ahead(self: *const Reader) bool {
        var k = self.i;
        while (k < self.s.len and self.s[k] != '\n') : (k += 1) {
            if (self.s[k] == ':' and self.blank(k + 1)) return true;
        }
        return false;
    }

    fn sequence(self: *Reader, col: isize, p: Props) !*Node {
        const out = self.announce(p, self.i);
        var items = List(*const Node).init(self.a);
        while (true) {
            self.i += 1;
            items.push(try self.node(col, .compact));
            if (!try self.again(col)) break;
            if (!(self.now() == '-' and self.blank(self.i + 1))) break;
        }
        out.data = .{ .list = items.items };
        out.done = true;
        return out;
    }

    // 读完一项：下一项在不在同一列（缩进不对的在这里报）
    fn again(self: *Reader, col: isize) !bool {
        const g = self.skip();
        if (!self.more() or self.marker(self.i)) return false;
        if (g.lines == 0 and self.i != self.bol + self.indent() as usize)
            return self.bad($"this is left over after the value");
        const at = self.indent();
        if (at == col and g.tab) return self.bad($"a tab can't indent here: use spaces");
        if (at > col)
            return self.bad(if (g.tab) $"a tab can't indent here: use spaces"
                else $"this is indented by {at}, and what it belongs with by {col}");
        return at == col;
    }

    fn mapping(self: *Reader, col: isize, p: Props, first: ?*Node) !*Node {
        const out = self.announce(p, if (first) |k| k.at else self.i);
        var pairs = List(Pair).init(self.a);
        var seen: HashMap([]const u8, void) = .{};
        var ready = first;
        while (true) {
            var k: *Node = undefined;
            var v: *Node = undefined;
            if (ready) |x| {
                k = x;
                ready = null;
                v = try self.node(col, .value);
            } else if (self.now() == '?' and self.blank(self.i + 1)) {
                self.i += 1;
                k = try self.node(col, .explicit);
                const on = try self.again(col);
                if (on and self.now() == ':' and self.blank(self.i + 1)) {
                    self.i += 1;
                    v = try self.node(col, .explicit);
                } else v = self.empty(.{});
            } else {
                var own = Props{};
                while (self.now() in .{ '&', '!' }) {
                    try self.property(&own);
                    if (self.skip().lines != 0) return self.bad($"expected a key after the anchor or tag");
                }
                const start = self.i;
                k = (try self.key(col, own)) ?? {
                    self.i = start;
                    return self.bad($"expected 'key: value' here");
                };
                v = try self.node(col, .value);
            }
            if (k.data is .scalar s and !is_merge(k)) {
                if (seen.contains(s.text))
                    return self.fail(k.at, error.duplicate_key, $"'{s.text}' is already set above");
                seen.put(self.a, s.text, .{});
            }
            pairs.push(.{ .key = k, .value = v });
            if (!try self.again(col)) break;
            if (self.now() == '-' and self.blank(self.i + 1))
                return self.bad($"a list item in the middle of a mapping: indent it under its key");
        }
        out.data = .{ .map = pairs.items };
        out.done = true;
        return out;
    }

    // ------------------------------------------------------------ 一行里的：锚点、标签、别名

    fn property(self: *Reader, p: *Props) !void {
        const at = self.i;
        if (p.at == null) p.at = at;
        if (self.now() == '&') {
            if (p.anchor.len != 0) return self.bad($"one value has two anchors");
            self.i += 1;
            p.anchor = self.name();
            if (p.anchor.len == 0) return self.fail(at, error.syntax, $"expected a name after '&'");
        } else {
            if (p.tag.len != 0) return self.bad($"one value has two tags");
            p.tag = try self.tag();
        }
        if (!self.blank(self.i) and self.now() not in .{ ',', ']', '}' })
            return self.bad($"a space has to follow an anchor or a tag");
    }

    fn name(self: *Reader) []const u8 {
        const from = self.i;
        while (!self.blank(self.i) and self.s[self.i] not in .{ ',', '[', ']', '{', '}' }) self.i += 1;
        return self.s[from..self.i];
    }

    fn tag(self: *Reader) ![]const u8 {
        const at = self.i;
        self.i += 1;
        if (self.now() == '<') {
            const end = self.s[self.i..].index_of(">") ?? return self.bad($"this '!<' has no '>'");
            const out = self.s[self.i + 1 .. self.i + end];
            self.i += end + 1;
            if (out.len == 0 or out.index_of_any(" \n") != null) return self.fail(at, error.syntax, $"not a tag");
            return out;
        }
        const word = self.name();
        // !!x、!e!x：感叹号中间是前缀的名字
        const cut = word.index_of("!");
        const handle = if (cut) |k| fmt.alloc_print(self.a, $"!{word[0 .. k + 1]}") else "!";
        const rest = if (cut) |k| word[k + 1 ..] else word;
        const prefix = self.handles.get(handle)
            ?? (if (handle == "!") "!" else if (handle == "!!") "tag:yaml.org,2002:"
                else return self.fail(at, error.syntax, $"no '%TAG {handle} …' says what '{handle}' stands for"));
        if (cut != null and rest.len == 0) return self.fail(at, error.syntax, $"expected a name after '{handle}'");
        const full = fmt.alloc_print(self.a, $"{prefix}{rest}");
        return if (full.contains("%")) self.unescaped(full) else full;
    }

    // %21 → !
    fn unescaped(self: *Reader, s: []const u8) []const u8 {
        var out = List(u8).init(self.a);
        var k: usize = 0;
        while (k < s.len) : (k += 1) {
            const x = if (s[k] == '%' and k + 2 < s.len + 0) fmt.parse_int(
                u8, s[k + 1 .. #min(k + 3, s.len)], 16
            ) catch null
                else null;
            out.push(x ?? s[k]);
            if (x != null) k += 2;
        }
        return out.items;
    }

    // ------------------------------------------------------------ 一个值：别名、引号、[ ]、{ }、没有引号的字
    // key：只读一行，用来看它是不是键

    fn flow(self: *Reader, n: isize, p: Props, only_key: bool) !*Node {
        const at = self.i;
        switch (self.now()) {
            '*' => {
                if (p.at != null) return self.bad($"an alias takes no anchor and no tag of its own");
                self.i += 1;
                const word = self.name();
                const to = self.anchors.get(word) ?? return self.fail(
                    at, error.syntax, $"nothing above is called '&{word}'"
                );
                if (!to.done)
                    return self.fail(
                        at, error.unsupported_alias, $"'*{word}' is inside what '&{word}' names: it would never end"
                    );
                return to;
            },
            '[' => return self.flow_list(n, p),
            '{' => return self.flow_map(n, p),
            '"' => return self.make(at, p, .{ .scalar = .{ .text = try self.double(n), .plain = false } }),
            '\'' => return self.make(at, p, .{ .scalar = .{ .text = try self.single(n), .plain = false } }),
            else => return self.make(at, p, .{ .scalar = .{
                .text = try self.plain(n, false, only_key),
                .plain = true
            } }),
        }
    }

    // [ ]、{ } 里面的空白：换了行的要比外面缩进得多；收尾的括号能和外面那个键对齐（规范不许，人人都这么写，别的实现也都认）
    fn flow_gap(self: *Reader, n: isize) !Gap {
        const g = self.skip();
        if (!self.more()) return self.bad($"the file ends inside '[' or '{{'");
        if (g.lines != 0) {
            if (self.marker(self.i)) return self.bad($"a document ends inside '[' or '{{'");
            if (self.indent() < (if (self.now() in .{ ']', '}' }) n else n + 1))
                return self.bad($"this is inside '[' or '{{': indent it more than the key it belongs to");
        }
        return g;
    }

    // [ ]、{ } 里的一个值；什么也没写的是空的
    fn flow_item(self: *Reader, n: isize) !*Node {
        var p = Props{};
        while (self.now() in .{ '&', '!' }) { try self.property(&p); _ = try self.flow_gap(n); }
        if (self.now() in .{ ',', ']', '}' } or self.colon(false)) return self.empty(p);
        if (self.now() in .{ '*', '[', '{', '"', '\'' }) {
            self.depth += 1;
            defer self.depth -= 1;
            if (self.depth > deepest) return self.bad($"nested too deep");
            return self.flow(n, p, false);
        }
        const at = self.i;
        return self.make(at, p, .{ .scalar = .{ .text = try self.plain(n, true, false), .plain = true } });
    }

    // 现在是不是分开键和值的冒号；quoted：前面是引号、] 或 }，冒号后面不用空格
    fn colon(self: *const Reader, quoted: bool) bool {
        if (self.now() != ':') return false;
        return quoted or self.blank(self.i + 1) or self.s[self.i + 1] in .{ ',', '[', ']', '{', '}' };
    }

    fn jsonish(self: *const Reader) bool { return self.i > 0 and self.s[self.i - 1] in .{ '"', '\'', ']', '}' }; }

    fn flow_list(self: *Reader, n: isize, p: Props) !*Node {
        const out = self.announce(p, self.i);
        var items = List(*const Node).init(self.a);
        self.i += 1;
        while (true) {
            _ = try self.flow_gap(n);
            if (self.now() == ']') break;
            if (self.now() == ',') return self.bad($"nothing before this ','");
            const at = self.i;
            const line = self.bol;
            var item: *Node = undefined;
            if (self.now() == '?' and self.blank(self.i + 1)) {
                self.i += 1;
                _ = try self.flow_gap(n);
                const k = try self.flow_item(n);
                _ = try self.flow_gap(n);
                item = try self.one_pair(at, k, n);
            } else {
                item = try self.flow_item(n);
                const quoted = self.jsonish();
                const end = self.i;
                _ = try self.flow_gap(n);
                if (self.colon(quoted and end == self.i or quoted)) {
                    if (self.bol != line) return self.bad($"a key in a list has to be on one line with its ':'");
                    if (self.i - at > 1024) return self.bad($"a key can't be longer than 1024 characters");
                    item = try self.one_pair(at, item, n);
                }
            }
            items.push(item);
            _ = try self.flow_gap(n);
            if (self.now() == ',') { self.i += 1; continue; }
            if (self.now() != ']') return self.bad($"expected ',' or ']'");
            break;
        }
        self.i += 1;
        out.data = .{ .list = items.items };
        out.done = true;
        return out;
    }

    // [a: b] 里的 a: b：只有一对的映射
    fn one_pair(self: *Reader, at: usize, k: *const Node, n: isize) !*Node {
        const v = if (self.now() == ':') try self.flow_value(n) else self.empty(.{});
        const ps = mem.alloc(self.a, Pair, 1);
        ps[0] = .{ .key = k, .value = v };
        return self.make(at, .{}, .{ .map = ps });
    }

    fn flow_value(self: *Reader, n: isize) !*Node {
        self.i += 1;
        _ = try self.flow_gap(n);
        return self.flow_item(n);
    }

    fn flow_map(self: *Reader, n: isize, p: Props) !*Node {
        const out = self.announce(p, self.i);
        var pairs = List(Pair).init(self.a);
        var seen: HashMap([]const u8, void) = .{};
        self.i += 1;
        while (true) {
            _ = try self.flow_gap(n);
            if (self.now() == '}') break;
            if (self.now() == ',') return self.bad($"nothing before this ','");
            if (self.now() == '?' and self.blank(self.i + 1)) { self.i += 1; _ = try self.flow_gap(n); }
            const k = try self.flow_item(n);
            const quoted = self.jsonish();
            _ = try self.flow_gap(n);
            const v = if (self.colon(quoted)) try self.flow_value(n) else self.empty(.{});
            if (k.data is .scalar s and !is_merge(k)) {
                if (seen.contains(s.text))
                    return self.fail(k.at, error.duplicate_key, $"'{s.text}' is already set in this mapping");
                seen.put(self.a, s.text, .{});
            }
            pairs.push(.{ .key = k, .value = v });
            _ = try self.flow_gap(n);
            if (self.now() == ',') { self.i += 1; continue; }
            if (self.now() != '}') return self.bad($"expected ',' or '}}'");
            break;
        }
        self.i += 1;
        out.data = .{ .map = pairs.items };
        out.done = true;
        return out;
    }

    // ------------------------------------------------------------ 字

    // 一行写完、后面还有：换一行是空格，空几行是几个换行。给下一行的字从哪起；接不下去（缩进不够、到头、注释）是 null
    fn fold(self: *Reader, n: isize, out: *List(u8)) ?usize {
        var k = self.i;
        var bol = self.bol;
        var lines: usize = 0;
        while (k < self.s.len and self.s[k] in .{ ' ', '\t', '\n' }) : (k += 1) {
            if (self.s[k] == '\n') { lines += 1; bol = k + 1; }
        }
        if (k >= self.s.len or self.marker(bol)) return null;
        var spaces: usize = 0;
        while (self.s[bol + spaces] == ' ') spaces += 1;
        if (spaces as isize <= n) return null;
        if (lines == 1) out.push(' ') else out.push_n('\n', lines - 1);
        self.bol = bol;
        return k;
    }

    // 没有引号的字。flow：在 [ ]、{ } 里；only_key：只要这一行的
    fn plain(self: *Reader, n: isize, in_flow: bool, only_key: bool) ![]const u8 {
        const c = self.now();
        const next = self.i + 1;
        const starts = if (c in .{ '-', '?', ':' }) !self.blank(next)
            and !(in_flow and self.s[next] in .{ ',', '[', ']', '{', '}' })
            else c not in .{ ',', '[', ']', '{', '}', '#', '&', '*', '!', '|', '>', '\'', '"', '%', '@', '`', 0 };
        if (!starts) return self.bad($"'{c:c}' can't start a value: put it in quotes");
        var out = List(u8).init(self.a);
        while (true) {
            const from = self.i;
            var end = from; // 不算行尾的空白
            var stop = false;
            while (self.more() and self.s[self.i] != '\n') {
                const x = self.s[self.i];
                if (x == ':'
                        and (self.blank(self.i + 1) or in_flow and self.s[self.i + 1] in .{
                            ',', '[', ']', '{', '}'
                        })) {
                    stop = true;
                    break;
                }
                if (x == '#' and self.i > 0 and self.s[self.i - 1] in .{ ' ', '\t' }) { stop = true; break; }
                if (in_flow and x in .{ ',', '[', ']', '{', '}' }) { stop = true; break; }
                self.i += 1;
                if (x not in .{ ' ', '\t' }) end = self.i;
            }
            out.append_slice(self.s[from..end]);
            self.i = end;
            if (stop or only_key or !self.more()) return out.items;
            const had = out.items.len;
            const i = self.i;
            const bol = self.bol;
            const to = self.fold(n, &out) ?? return out.items;
            const x = self.s[to];
            // 下一行是注释、收尾的括号、冒号：这个值到此为止
            if (x == '#'
                    or in_flow
                    and (x in .{ ',', '[', ']', '{', '}' }
                        or x == ':' and (self.blank(to + 1) or self.s[to + 1] in .{ ',', '[', ']', '{', '}' }))) {
                out.truncate(had);
                self.i = i;
                self.bol = bol;
                return out.items;
            }
            self.i = to;
        }
    }

    fn single(self: *Reader, n: isize) ![]const u8 {
        const at = self.i;
        var out = List(u8).init(self.a);
        self.i += 1;
        while (self.more()) {
            const c = self.s[self.i];
            if (c == '\'') {
                self.i += 1;
                if (self.now() != '\'') return out.items;
                out.push('\'');
                self.i += 1;
            } else if (!try self.wrapped(c, n, &out, at)) { out.push(c); self.i += 1; }
        }
        return self.fail(at, error.syntax, $"this quote isn't closed");
    }

    // 引号里换了行：行尾、行首的空白不要。c 不是要换行的是 false
    fn wrapped(self: *Reader, c: u8, n: isize, out: *List(u8), at: usize) !bool {
        if (c not in .{ ' ', '\t', '\n' }) return false;
        var k = self.i;
        while (k < self.s.len and self.s[k] in .{ ' ', '\t' }) k += 1;
        if (k < self.s.len and self.s[k] != '\n') return false;
        if (k >= self.s.len) return self.fail(at, error.syntax, $"this quote isn't closed");
        self.i = self.fold(n, out) ?? return self.fail(
            at, error.syntax,
            $"this quote isn't closed, or its next line isn't indented more than the key it belongs to"
        );
        return true;
    }

    fn double(self: *Reader, n: isize) ![]const u8 {
        const at = self.i;
        var out = List(u8).init(self.a);
        self.i += 1;
        while (self.more()) {
            const c = self.s[self.i];
            if (c == '"') { self.i += 1; return out.items; }
            if (c != '\\') {
                if (!try self.wrapped(c, n, &out, at)) { out.push(c); self.i += 1; }
                continue;
            }
            self.i += 1;
            const e = self.now();
            self.i += 1;
            const wide: usize = switch (e) { 'x' => 2, 'u' => 4, 'U' => 8, else => 0 };
            if (wide != 0) {
                const hex = self.s[self.i..#min(self.i + wide, self.s.len)];
                const x = if (hex.len == wide
                    and hex.all(|h| => ascii.is_hex(h))) fmt.parse_int(u32, hex, 16) catch 0xffff_ffff
                    else 0xffff_ffff;
                var code = x;
                self.i += wide;
                if (e == 'u' and x >= 0xd800 and x < 0xdc00 and self.s[self.i..].starts_with("\\u")) { // 两半拼一个，JSON 的写法
                    const low = fmt.parse_int(u32, self.s[self.i + 2 .. #min(self.i + 6, self.s.len)], 16) catch 0;
                    if (low >= 0xdc00 and low < 0xe000) {
                        code = 0x10000 + ((x - 0xd800) << 10) + (low - 0xdc00);
                        self.i += 6;
                    }
                }
                if (code > 0x10ffff or code >= 0xd800 and code < 0xe000)
                    return self.fail(
                        self.i -| wide + 0, error.syntax, $"'\\{e:c}' needs {wide} hex digits that make a character"
                    );
                out.print($"{code:c}");
                continue;
            }
            switch (e) {
                '0' => out.push(0),
                'a' => out.push(7),
                'b' => out.push(8),
                't', '\t' => out.push('\t'),
                'n' => out.push('\n'),
                'v' => out.push(11),
                'f' => out.push(12),
                'r' => out.push('\r'),
                'e' => out.push(27),
                ' ' => out.push(' '),
                '"' => out.push('"'), '/' => out.push('/'), '\\' => out.push('\\'),
                'N' => out.append_slice("\u{85}"),
                '_' => out.append_slice("\u{a0}"),
                'L' => out.append_slice("\u{2028}"),
                'P' => out.append_slice("\u{2029}"),
                '\n' => { // 接着下一行，中间什么也没有
                    self.i -= 1;
                    const had = out.items.len;
                    const to = self.fold(n, &out) ?? return self.fail(at, error.syntax, $"this quote isn't closed");
                    const breaks = out.items.len - had;
                    out.truncate(had);
                    if (self.s[self.i..to].count("\n") > 1) out.push_n('\n', breaks);
                    self.i = to;
                },
                else => return self.fail(
                    self.i - 2, error.syntax,
                    $"'\\{e:c}' isn't an escape: a backslash itself is '\\\\', or use single quotes"
                ),
            }
        }
        return self.fail(at, error.syntax, $"this quote isn't closed");
    }

    // | 原样、> 折行的一段
    fn block_text(self: *Reader, n: isize, p: Props) !*Node {
        const at = self.i;
        const folded = self.now() == '>';
        self.i += 1;
        var keep: u8 = 0; // + 末尾的空行留着，- 一个换行也不留
        var deep: isize = -1;
        while (self.now() in .{ '+', '-' } or ascii.is_digit(self.now())) {
            const c = self.now();
            if (ascii.is_digit(c)) {
                if (deep >= 0 or c == '0') return self.bad($"the indentation after '|' or '>' is one digit, 1 to 9");
                deep = #max(n, 0) + (c - '0') as isize;
            } else {
                if (keep != 0) return self.bad($"'+' or '-', only one of them");
                keep = c;
            }
            self.i += 1;
        }
        if (!self.blank(self.i))
            return self.bad($"only a digit, '+' or '-' can follow '|' or '>': the text starts on the next line");
        try self.line_done();
        while (self.more() and self.s[self.i] != '\n') self.i += 1;
        if (self.more()) self.i += 1;
        // 没写缩进的照头一行有字的
        if (deep < 0) {
            var k = self.i;
            var most_blank: isize = 0;
            while (true) {
                var j = k;
                while (j < self.s.len and self.s[j] == ' ') j += 1;
                const spaces = (j - k) as isize;
                if (j < self.s.len and self.s[j] == '\n') {
                    most_blank = #max(most_blank, spaces);
                    k = j + 1;
                    continue;
                }
                deep = if (j >= self.s.len) #max(#max(n + 1, most_blank), spaces)
                    else if (spaces <= n) #max(n + 1, most_blank)
                    else spaces;
                if (j < self.s.len and spaces > n and most_blank > spaces)
                    return self.fail(self.i, error.syntax, $"a blank line here has more spaces than the text below it");
                break;
            }
        }
        var out = List(u8).init(self.a);
        var ending: []const u8 = ""; // 上一行的换行，还没写
        var blanks: usize = 0; // 它后面的空行
        var was_deep = false; // 上一行比别的缩进得多：不折
        var any = false;
        while (self.more()) {
            self.bol = self.i;
            var j = self.i;
            while (j < self.s.len and self.s[j] == ' ' and (j - self.i) as isize < deep) j += 1;
            const end = self.s.line_end(j);
            if (j == end) { // 空行
                if (end > self.i or end < self.s.len) blanks += 1;
                if (end >= self.s.len) { self.i = end; break; }
                self.i = end + 1;
                continue;
            }
            if ((j - self.i) as isize < deep and self.s[j] == '\t')
                return self.fail(j, error.syntax, $"a tab can't indent the text after '|' or '>': use spaces");
            if ((j - self.i) as isize < deep or self.marker(self.i)) break;
            const is_deep = self.s[j] in .{ ' ', '\t' };
            if (folded and ending.len != 0 and !was_deep and !is_deep) { if (blanks == 0) out.push(' '); }
            else out.append_slice(ending);
            out.push_n('\n', blanks);
            out.append_slice(self.s[j..end]);
            blanks = 0;
            was_deep = is_deep;
            any = true;
            ending = "\n"; // 文件末尾没有换行也算有
            self.i = #min(end + 1, self.s.len);
        }
        self.bol = if (self.more()) self.i else self.bol;
        if (keep != '-' and any) out.append_slice(ending);
        if (keep == '+') out.push_n('\n', blanks);
        // 停在上一行的末尾：外面的人自己数换行
        if (self.i > 0 and self.more()) {
            self.i -= 1;
            self.bol = if (self.s[0..self.i].last_index_of("\n")) |x| x + 1 else 0;
        }
        return self.make(at, p, .{ .scalar = .{ .text = out.items, .plain = false } });
    }
};

// ---------------------------------------------------------------- 写

/// 写成 YAML：结构体、表一行一个键，列表一行一个 "- "；几行的字写成 |，会被认成别的（"true"、"1.0"、"a: b"）的加引号。null 的可选字段不写
@also_called("dumps", "dump", "encode", "stringify", "serialize", "marshal")
pub fn to_text(a: mem.Allocator, v: $T) ![]u8 {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const tree = try json.to_value(arena.allocator(), v, .{ .omit_null = true });
    var out = List(u8).init(a);
    errdefer out.deinit();
    write(&out, tree, 0, false);
    if (out.items.len == 0 or out.items[^1] != '\n') out.push('\n');
    return out.to_owned_slice();
}

// inline：接在 "- " 后面，头一项不用再缩进
fn write(out: *List(u8), v: json.Value, deep: usize, in_line: bool) void {
    switch (v) {
        .object => |ms| {
            if (ms.len == 0) return out.append_slice("{}");
            for m, i in ms, [0..) {
                if (i != 0 or !in_line) out.push_n(' ', deep);
                write_word(out, m.key, null);
                out.push(':');
                write_under(out, m.value, deep);
            }
        },
        .array => |xs| {
            if (xs.len == 0) return out.append_slice("[]");
            for x, i in xs, [0..) {
                if (i != 0 or !in_line) out.push_n(' ', deep);
                out.append_slice("- ");
                write(out, x, deep + 2, true);
                if (out.items[^1] != '\n') out.push('\n');
            }
        },
        .nil => out.append_slice("null"),
        .boolean => |x| out.print($"{x}"),
        .integer => |x| out.print($"{x}"),
        .float => |x| out.print($"{x}"),
        .string => |s| write_word(out, s, #max(deep, 2)), // 整份就是几行字：也缩进，里面的 --- 不会当成下一份
    }
}

// 键后面的
fn write_under(out: *List(u8), v: json.Value, deep: usize) void {
    const block = v is .object ms and ms.len != 0 or v is .array xs and xs.len != 0;
    if (block) { out.push('\n'); write(out, v, deep + 2, false); return; }
    out.push(' ');
    write(out, v, deep + 2, false);
    if (out.items[^1] != '\n') out.push('\n');
}

// deep 是 null 的是键：只能写在一行里
fn write_word(out: *List(u8), s: []const u8, deep: ?usize) void {
    if (text.first_invalid(s) != null) { // 坏的字节换成 U+FFFD（同 JSON）：原样写出去的话整份都读不了
        const clean = text.to_valid(out.a, s);
        defer mem.free(out.a, clean);
        return write_word(out, clean, deep);
    }
    const lines = s.contains("\n") and s.all(|c| => c >= 0x20 or c == '\n') and s[0] not in .{ ' ', '\n' };
    if (deep != null and lines) {
        const body = s.trim_end("\n");
        out.append_slice(if (body.len == s.len) "|-\n" else if (body.len + 1 == s.len) "|\n" else "|+\n");
        for x in (if (body.len + 1 >= s.len) body else s[0..^1]).split("\n") {
            if (x.len != 0) { out.push_n(' ', deep); out.append_slice(x); }
            out.push('\n');
        }
        return;
    }
    if (bare(s)) return out.append_slice(s);
    out.push('"');
    for c in s {
        switch (c) {
            '"' => out.append_slice("\\\""), '\\' => out.append_slice("\\\\"), '\n' => out.append_slice("\\n"),
            '\r' => out.append_slice("\\r"), '\t' => out.append_slice("\\t"),
            else => if (c < 0x20 or c == 0x7f) out.print($"\\x{c:02x}") else out.push(c),
        }
    }
    out.push('"');
}

// 不加引号也读得回来的字
fn bare(s: []const u8) bool {
    if (s.len == 0
            or s.starts_with("\u{feff}")
            or s.starts_with("...")
            or kind_of(s) != .word
            or s[0] == ' '
            or s[^1] in .{ ' ', ':' })
        return false;
    if (s in .{
        "yes", "no", "on", "off", "Yes", "No", "On", "Off", "YES", "NO", "ON", "OFF", "<<"
    })
        return false; // 读 1.1 的当真假
    if (s[0] in .{ '-', '?', ':', ',', '[', ']', '{', '}', '#', '&', '*', '!', '|', '>', '\'', '"', '%', '@', '`' })
        return false;
    return !s.contains(": ")
        and !s.contains(" #")
        and s.index_of_any("\n\t\r") == null
        and s.all(|c| => c >= 0x20 and c != 0x7f);
}

// ---------------------------------------------------------------- 测试

import std.core.collections.{ArrayHashMap};
import std.core.testing;
import std.core.time.{Date};

test const Service = struct {
    image: []const u8,
    ports: []const []const u8 = &.{},
    environment: ArrayHashMap([]const u8, []const u8) = .{},
    restart: enum { no, always, `on-failure` } = .no,
    replicas: u32 = 1,
    since: ?Date = null
};

test "docker-compose 那样的：锚点、合并、行内的列表和表、折行的字、注释；文字照写的字给" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\# 两个服务
        \\x-base: &base
        \\  restart: on-failure
        \\  environment: { TZ: Asia/Shanghai, VERSION: 1.10, DEBUG: true, ZIP: 01234 }
        \\services:
        \\  web:
        \\    <<: *base
        \\    image: "nginx:1.27"   # 前面的
        \\    ports:
        \\    - 80:80
        \\    - '443:443'
        \\    replicas: 0x2
        \\    since: 2026-12-31
        \\  db: { <<: *base, image: postgres, restart: always }
        \\
    ;
    const File = struct { `x-base`: json.Value, services: ArrayHashMap([]const u8, Service) };
    const f = try parse(File, a, source);
    const web = f.services.get("web").!;
    try #expect(web.image == "nginx:1.27" and web.ports.len == 2 and web.ports[0] == "80:80" and web.replicas == 2);
    try #expect(web.restart == .`on-failure` and web.since == Date{ .year = 2026, .month = 12, .day = 31 });
    try #expect(web.environment.get("VERSION").! == "1.10" and web.environment.get("DEBUG").! == "true");
    try #expect(web.environment.get("ZIP").! == "01234" and f.services.get("db").!.restart == .always);
    try #expect(f.`x-base`.at("environment.VERSION").!.number() == 1.1
        and f.`x-base`.at("environment.DEBUG").! == json.Value{ .boolean = true });
}

test "字：几种引号、| 原样、> 折行、末尾的换行留多少；yes、no 是文字" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const source = "a: |\n  一行\n    缩进\n\n  三行\nb: >-\n  折\n  行\n\n  新段\n\nc: |+\n  留着\n\nd: 'it''s'\ne: \"\\u4e2d\\t\\\\\"\nf: no\ng: ~\nh: .5\ni: 1e3\nj: 6e99999\n";
    const v = try parse(json.Value, a, source);
    try #expect(v.at("a").!.string == "一行\n  缩进\n\n三行\n"
        and v.at("b").!.string == "折 行\n新段"
        and v.at("c").!.string == "留着\n\n");
    try #expect(v.at("d").!.string == "it's" and v.at("e").!.string == "中\t\\" and v.at("f").!.string == "no");
    try #expect(v.at("g").! is .nil and v.at("h").!.number() == 0.5 and v.at("i").!.number() == 1000
        and v.at("j").!.string == "6e99999");
    try #expect((try parse(json.Value, a, "9".repeat(a, 400))).string.len == 400);
    try #expect((try parse_all(u32, a, "1\n---\n2\n...\n--- 3 # 三\n")).eql(&.{ 1, 2, 3 }));
    try #expect(try parse(?u32, a, "# 什么也没有\n") == null);
}

test "json.At：值在第几行第几列；别名说的是它指的那里" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const Job = struct {
        needs: ?json.At([]const u8 | []const []const u8) = null,
        version: json.At([]const u8) = .{ .value = "" }
    };
    const text2 = "build:\n  needs: [test, lint]\n  version: &v 1.10\ntest:\n  # 空行\n\n  needs: build\n  version: *v\n";
    const jobs = try parse(ArrayHashMap([]const u8, json.At(Job)), arena.allocator(), text2);
    const b = jobs.get("build").!;
    const t = jobs.get("test").!;
    try #expect(b.line == 2 and b.column == 3 and b.value.needs.!.line == 2 and b.value.needs.!.column == 10);
    try #expect(b.value.version.value == "1.10"
        and b.value.version.line == 3
        and t.line == 7
        and t.value.needs.!.column == 10);
    try #expect(t.value.version.value == "1.10");
}

test "写错的说在哪、为什么" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const Conf = struct { name: []const u8, port: u16 = 80, hosts: []const []const u8 = &.{} };
    const wrong = [_][2][]const u8{
        .{ "name: x\nport: many\n", "line 2, column 7: port: expected a number, found a string" },
        .{ "name: x\nprot: 1\n", "line 2, column 1: nothing reads 'prot': the keys here are name, port, hosts" },
        .{ "port: 1\n", "line 1, column 1: 'name' is missing" },
        .{ "name: a: b\n", "line 1, column 7: a mapping can't start here" },
        .{ "name: x\n port: 1\n", "line 2, column 6: a mapping can't start here" },
        .{ "name: x\nhosts:\n\t- a\n", "line 3, column 2: a tab can't indent a list: use spaces" },
        .{ "name: \"x\nport: 1\n", "line 1, column 7: this quote isn't closed" },
        .{ "name: x\nname: y\n", "line 2, column 1: 'name' is already set above" },
        .{ "name: x\nhosts: [a, b\nport: 1\n", "line 3, column 1: this is inside '[' or '{'" },
        .{ "name: *who\n", "line 1, column 7: nothing above is called '&who'" },
        .{ "name: @x\n", "line 1, column 7: '@' can't start a value: put it in quotes" },
        .{ "name: x\n---\nname: y\n", "line 3, column 1: a second document starts here" },
    };
    for w in wrong {
        var d = Diagnostic{};
        _ = parse_diag(Conf, a, w[0], .{}, &d) catch {};
        const said2 = fmt.alloc_print(a, $"{&d}");
        try #expect(said2[0..#min(said2.len, w[1].len)] == w[1]);
    }
    try #expect_error(error.unsupported_alias, parse(json.Value, a, "a: &x [1, *x]\n"));
    try #expect_error(error.unsupported_key, parse(json.Value, a, "[a]: 1\n"));
    // 别名套别名：十层就是十亿份
    var bomb = List(u8).init(a);
    bomb.print($"a0: &a0 [x, x, x, x, x, x, x, x, x, x]\n");
    for i in [1 as u32 .. 10) {
        bomb.print($"a{i}: &a{i} [*a{i - 1}, *a{i - 1}, *a{i - 1}, *a{i - 1}, *a{i - 1}, *a{i - 1}, *a{i - 1}, *a{i - 1}]\n");
    }
    try #expect_error(error.too_big, parse(json.Value, a, bomb.items));
}

test "写出去再读回来一样；会被认成别的字加引号，几行的字写成 |" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const s = Service{ .image = "a", .ports = &.{ "80:80", "true" }, .restart = .always };
    try #expect(try to_text(a, s) == "image: a\nports:\n  - 80:80\n  - \"true\"\nenvironment: {}\nrestart: always\nreplicas: 1\n");
    const words = [_][]const u8{
        "", " ", "a", "a ", " a", "1.0", "0x1", "null", "~", "no", "y", "- a", "-a", "a: b", "a:b", "a:", "a #b", "a#b",
        "#", "&a", "*", "!x", "%", "@", "`", "[", "]", "{a", ",",
        "a\nb", "a\nb\n", "a\n\n\n", "\n", "\na", " a\nb", "a\n b\n\nc", "a\n  ", "\t", "a\tb", "a\r\nb", "中文",
        "\x00\x1b", "---", "...", "--- a", "|", ">", "'", "\"", "\\", "<<", "1_000", "2026-12-31",
        "a\n---\nb", "a\n\tb", "= x", "\u{feff}", "\u{feff}a\nb", "?", "? a", ".inf", "0o7", "+1", "1e5", "a\n#b"
    };
    for w in words {
        const source = try to_text(a, .{ .k = w, .in = .{ w, .{ .deep = w } } });
        const v = try parse(json.Value, a, source);
        try #expect((try parse(json.Value, a, try to_text(a, w))).string == w);
        try #expect(v.at("k").!.string == w and v.at("in.0").!.string == w and v.at("in.1.deep").!.string == w);
        var map: ArrayHashMap([]const u8, u32) = .{};
        map.put(a, w, 1);
        const back = try parse(ArrayHashMap([]const u8, u32), a, try to_text(a, map));
        try #expect(back.get(w) == 1);
    }
}

fuzz "yaml：读什么都不崩；读得成的写出去再读一样" |bytes| {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const v = parse(json.Value, a, bytes) catch return;
    const again = try parse(json.Value, a, try to_text(a, v));
    try #expect(again == v);
}

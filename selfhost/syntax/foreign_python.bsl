//*
整份照 Python 写的文件：块靠缩进、一行的头是 def / class、没有分号，按这里的语法一个记号都接不下去。
照缩进整个换成花括号的样子（一条改法换整个文件）：def、class（__init__ 变成字段和 init）、if / elif / for / while / with、
第一次赋值变成声明、f 字符串、not / is None / // / #。看不出的类型照用法猜（猜错了检查器会接着说）；
range、print、len、列表推导这些单个的写法留给别的规则下一遍接着改。
*//

import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.core.text.ascii;
import .ast.{Module, Span};
import .lexer.{Diags};

const said = "blocks are written in braces here, not by indentation: 'fn half(n: i32) i32 { return n / 2; }'";

/// text 整份是 Python 的就报一条、带换掉整个文件的改法，给一个空的模块；不是的给 null
pub fn python_file(@arena a: mem.Allocator, text: []const u8, diags: *Diags) ?Module {
    const at = python_head(text) ?? return null;
    var py = Py{
        .a,
        .lines = lines_of(a, text),
        .out = List(u8).init(a),
        .classes = List([]const u8).init(a),
        .files = List([]const u8).init(a)
    };
    py.file();
    const end = (at + (text[at..].index_of("\n") ?? text.len - at)) as u32;
    diags.list.push(a, .{
        .code = "P001",
        .begin = at as u32,
        .end,
        .message = mem.dupe(a, u8, said),
        .fix = .{ .title = "write it with braces", .begin = 0, .end = text.len as u32, .text = py.out.to_owned_slice() }
    });
    return .{
        .decls = &.{},
        .keywords = &.{},
        .broken = mem.dupe(a, Span, &.{.{ .begin = 0, .end = text.len as u32 }})
    };
}

// 头一个 def …: / class …: 在哪；有这里的写法（fn、分号、花括号收尾的行）的不算
fn python_head(text: []const u8) ?usize {
    var first: ?usize = null;
    var at: usize = 0;
    var it = text.split("\n");
    while (it.next()) |raw| : (at += raw.len + 1) {
        const line = raw.trim_end();
        const body = line.trim_start();
        if (body.starts_with("fn ") or body.starts_with("pub ") or body.starts_with("const ") or line.ends_with("{")
                or line.ends_with(";") or body.starts_with("func ") or body.starts_with("//"))
            return null;
        if (first == null
                and (body.starts_with("def ") or body.starts_with("class "))
                and cut_note(line).head.ends_with(":"))
            first = at + (line.len - body.len);
    }
    return first;
}

// ---------------------------------------------------------------- 行

// 一条逻辑行：括号没收完的几行接成一行；note 是 # 后面的话
const Line = struct { indent: usize, text: []const u8, note: []const u8 = "", blank: bool = false };

fn lines_of(@arena a: mem.Allocator, text: []const u8) []const Line {
    var out = List(Line).init(a);
    var it = text.split("\n");
    while (it.next()) |raw| {
        const line = raw.trim_end();
        const body = line.trim_start();
        const indent = line.len - body.len;
        if (body.len == 0) {
            out.push(.{ .indent, .text = "", .blank = true });
            continue;
        }
        if (body.starts_with("\"\"\"") or body.starts_with("'''")) { // 说明文字：一行行变成注释
            const quote = body[0..3];
            var rest = body[3..];
            while (true) {
                const done = rest.index_of(quote);
                const words = rest[0 .. done ?? rest.len].trim();
                if (words.len != 0) out.push(.{ .indent, .text = "", .note = words });
                if (done != null) break;
                rest = it.next() ?? break;
            }
            continue;
        }
        const x = cut_note(body);
        var whole = x.head;
        while (open_depth(whole) > 0 or whole.ends_with("\\")) {
            const more = it.next() ?? break;
            whole = fmt.alloc_print(
                a,
                $"{if (whole.ends_with("\\")) whole[0 .. whole.len - 1].trim_end() else whole} {cut_note(more.trim()).head}"
            );
        }
        out.push(.{ .indent, .text = whole, .note = x.note });
    }
    return out.to_owned_slice();
}

// 把一行后面的 # 注释分出来；字符串里的不算
fn cut_note(line: []const u8) struct { head: []const u8, note: []const u8 } {
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] in .{ '"', '\'' }) { i = after_string(line, i); continue; }
        if (line[i] == '#') return .{ .head = line[0..i].trim_end(), .note = line[i + 1 ..].trim() };
        i += 1;
    }
    return .{ .head = line, .note = "" };
}

// 引号在 at 上：收尾的引号后面是第几个字
fn after_string(s: []const u8, at: usize) usize {
    var i = at + 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\') i += 1 else if (s[i] == s[at]) return i + 1;
    }
    return s.len;
}

fn open_depth(s: []const u8) i32 {
    var depth: i32 = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] in .{ '"', '\'' }) { i = after_string(s, i); continue; }
        if (s[i] in .{ '(', '[', '{' }) depth += 1;
        if (s[i] in .{ ')', ']', '}' }) depth -= 1;
        i += 1;
    }
    return depth;
}

// 最外面一层第一个 what 在哪（括号、字符串里的不算）；词前后得断开
fn top_index(s: []const u8, what: []const u8) ?usize {
    var depth: i32 = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] in .{ '"', '\'' }) { i = after_string(s, i); continue; }
        if (depth == 0 and s[i..].starts_with(what)) return i;
        if (s[i] in .{ '(', '[', '{' }) depth += 1;
        if (s[i] in .{ ')', ']', '}' }) depth -= 1;
        i += 1;
    }
    return null;
}

fn split_top(@arena a: mem.Allocator, s: []const u8, comma: []const u8) [][]const u8 {
    var out = List([]const u8).init(a);
    var rest = s;
    while (top_index(rest, comma)) |i| {
        out.push(rest[0..i].trim());
        rest = rest[i + comma.len ..];
    }
    if (rest.trim().len != 0) out.push(rest.trim());
    return out.to_owned_slice();
}

// 赋值的 = 在哪：不是 == <= >= != += 里的
fn assign_at(s: []const u8) ?usize {
    var from: usize = 0;
    while (top_index(s[from..], "=")) |k| {
        const i = from + k;
        const before = if (i > 0) s[i - 1] else ' ';
        if (i + 1 < s.len and s[i + 1] == '=') { from = i + 2; continue; }
        if (before not in .{ '=', '<', '>', '!', '+', '-', '*', '/', '%', '&', '|', '^', ':' }) return i;
        from = i + 1;
    }
    return null;
}

// s 里头一个在 chars 里的字
fn first_of(s: []const u8, chars: []const u8) ?usize {
    for ch, i in s, [0..) { if (chars.index_of_byte(ch) != null) return i; }
    return null;
}

fn is_name(s: []const u8) bool {
    if (s.len == 0 or ascii.is_digit(s[0])) return false;
    for ch in s { if (!ascii.is_ident(ch)) return false; }
    return true;
}

// ---------------------------------------------------------------- 换

const Param = struct { name: []const u8, ty: []const u8 };

// 正在换的函数：参数、已经声明过的名字、它占第几行到第几行
const Scope = struct {
    from: usize = 0,
    to: usize = 0,
    params: []const Param = &.{},
    known: List([]const u8),
    fails: bool = false,
    writes: bool = false
};

const Py = struct {
    @arena a: mem.Allocator, // 解析用的区：下面的 List 都不单独放
    lines: []const Line, out: List(u8), classes: List([]const u8),
    files: List([]const u8), // with open(…) as f 的 f：for line in f 是一行行走

    fn file(self: *Py) void {
        for *l in self.lines {
            if (l.text.strip_prefix("class ")) |rest|
                self.classes.push(rest[0 .. first_of(rest, "(:") ?? rest.len].trim());
        }
        var loose = List(usize).init(self.a); // 直接写在文件里的几句：放进 main
        var has_main = false;
        var i: usize = 0;
        while (i < self.lines.len) {
            const l = &self.lines[i];
            const end = self.after_block(i);
            if (l.text.starts_with("import ") or l.text.starts_with("from ") or l.text.starts_with("@")) {
                i += 1; // import 由“不认识的名字”那条补；装饰器没有
            } else if (l.text.starts_with("def ") or l.text.starts_with("async def ")) {
                has_main = has_main or l.text.contains("def main(");
                self.function(i, end, 0, "");
                i = end;
            } else if (l.text.starts_with("class ")) {
                self.class(i, end);
                i = end;
            } else if (l.text.starts_with("if __name__")) {
                for k in [i + 1 .. end) {
                    if (self.lines[k].text.len != 0 and !(has_main and self.lines[k].text == "main()")) loose.push(k);
                }
                i = end;
            } else {
                if (l.text.len == 0) self.plain(l, 0) else for k in [i..end) { loose.push(k); }
                i = end;
            }
        }
        if (loose.items.len == 0) return;
        // 挪进 main 的几句：照它们自己的缩进接着换
        var body = List(Line).init(self.a);
        for k in loose.items { body.push(self.lines[k]); }
        const whole = self.lines;
        self.lines = body.items;
        var scope = Scope{ .to = body.items.len, .known = List([]const u8).init(self.a) };
        self.out.append_slice(if (has_main) "\nfn run() void {\n" else "\npub fn main() void {\n");
        self.block(0, body.items.len, 1, &scope);
        self.out.append_slice("}\n");
        self.lines = whole;
    }

    // 第 i 行带着它的块（缩进更深的、中间的空行）到第几行为止
    fn after_block(self: *const Py, i: usize) usize {
        if (self.lines[i].text.len == 0) return i + 1; // 空行、注释自己一行
        var end = i + 1;
        var k = i + 1;
        while (k < self.lines.len) : (k += 1) {
            const l = &self.lines[k];
            if (l.blank) continue;
            if (l.indent <= self.lines[i].indent) break;
            end = k + 1;
        }
        return end;
    }

    fn put(self: *Py, pad: usize, text: []const u8, note: []const u8) void {
        for _ in [0..pad) { self.out.append_slice("    "); }
        self.out.append_slice(text);
        if (note.len != 0) self.out.print($"{if (text.len == 0) "" else " "}// {note}");
        self.out.push('\n');
    }

    fn plain(self: *Py, l: *const Line, pad: usize) void {
        if (l.blank) self.out.push('\n') else self.put(pad, "", l.note);
    }

    // def name(params) -> ret:
    fn function(self: *Py, i: usize, end: usize, pad: usize, owner: []const u8) void {
        const l = &self.lines[i];
        const open = l.text.index_of("(") ?? return;
        const name = l.text[l.text.index_of("def ").! + 4 .. open].trim();
        const close = open + 1 + (top_index(l.text[open + 1 ..], ")") ?? return);
        var scope = Scope{ .from = i + 1, .to = end, .known = List([]const u8).init(self.a) };
        for k in [i + 1 .. end) {
            const t = self.lines[k].text;
            scope.fails = scope.fails or t.starts_with("raise") or t.starts_with("with open(");
        }
        var params = List(Param).init(self.a);
        var shown = List(u8).init(self.a);
        for one in split_top(self.a, l.text[open + 1 .. close], ",") {
            if (one in .{ "self", "cls", "*", "/" }) continue;
            const eq = assign_at(one);
            const head = one[0 .. eq ?? one.len].trim();
            const colon = head.index_of(":");
            const own = head[0 .. colon ?? head.len].trim().trim_chars("*");
            const value = if (eq) |k| one[k + 1 ..].trim() else "";
            const ty = if (colon) |k| self.type_of(head[k + 1 ..].trim())
                else if (value.len != 0) self.guess(value, &scope, 0) else self.used_as(own, &scope);
            params.push(.{ .name = own, .ty });
            scope.known.push(own);
            shown.print($"{if (shown.items.len == 0) "" else ", "}{own}: {ty}{if (value.len == 0) "" else " = "}{self.expr(value)}");
        }
        scope.params = params.items;
        const arrow = l.text[close..].index_of("->");
        const ret = if (arrow) |k| self.type_of(l.text[close + k + 2 .. l.text.len - 1].trim())
            else self.result(&scope);
        const body = if (scope.fails) fmt.alloc_print(self.a, $"!{ret}") else ret;
        const own = if (owner.len == 0) "" else if (self.writes_self(&scope)) "self: *Self" else "self: *const Self";
        const both = fmt.alloc_print(
            self.a, $"{own}{if (own.len != 0 and shown.items.len != 0) ", " else ""}{shown.items}"
        );
        const head = switch (name) {
            "__str__", "__repr__" => "pub fn format(self: *const Self, w: io.Writer) !void",
            "__len__" => "pub fn len(self: *const Self) usize",
            "__eq__" => fmt.alloc_print(
                self.a,
                $"pub fn operator==(self: Self, {if (params.items.len == 0) "other" else params.items[0].name}: Self) bool"
            ),
            "__add__", "__sub__", "__mul__" => fmt.alloc_print(
                self.a,
                $"pub fn operator{switch (name) { "__add__" => "+", "__sub__" => "-", else => "*" }}(self: Self, {shown.items}) {body}"
            ),
            "main" => if (owner.len == 0) (if (scope.fails) "pub fn main() !void" else "pub fn main() void")
                else fmt.alloc_print(self.a, $"pub fn main({both}) {body}"),
            else => fmt.alloc_print(self.a, $"{if (owner.len == 0) "" else "pub "}fn {name}({both}) {body}")
        };
        scope.writes = name in .{ "__str__", "__repr__" };
        self.put(pad, fmt.alloc_print(self.a, $"{head} {{"), l.note);
        self.block(i + 1, end, pad + 1, &scope);
        self.put(pad, "}", "");
    }

    // 方法改不改自己：self.x = …、self.x[k] = …、self.x += …、往它的列表里加
    fn writes_self(self: *const Py, scope: *const Scope) bool {
        for k in [scope.from..scope.to) {
            const t = self.lines[k].text;
            if (!t.starts_with("self.")) continue;
            if (assign_at(t) != null) return true;
            for w in [_][]const u8{
                " += ", " -= ", " *= ", " /= ", ".append(", ".pop(", ".add(", ".insert(", ".remove(", ".clear(",
                ".sort("
            } {
                if (t.contains(w)) return true;
            }
        }
        return false;
    }

    // class Name(Base):
    fn class(self: *Py, i: usize, end: usize) void {
        const l = &self.lines[i];
        const rest = l.text["class ".len..];
        const name = rest[0 .. first_of(rest, "(:") ?? rest.len].trim();
        const base = if (rest.index_of("(")) |k| rest[k + 1 .. rest.index_of(")") ?? rest.len].trim() else "";
        const from = if (base in .{ "", "object", "ABC", "Exception" }) ""
            else fmt.alloc_print(self.a, $"was a {base}: what several types share is an interface");
        self.put(0, fmt.alloc_print(self.a, $"const {name} = struct {{"), if (from.len != 0) from else l.note);
        var k = i + 1;
        while (k < end) : (k = self.after_block(k)) { // 字段在前
            const x = &self.lines[k];
            if (x.text.starts_with("def __init__(")) self.fields(k, self.after_block(k))
            else if (x.text.len != 0 and x.text.index_of(":") != null and !x.text.ends_with(":")) self.field(x);
        }
        k = i + 1;
        while (k < end) : (k = self.after_block(k)) {
            const x = &self.lines[k];
            const to = self.after_block(k);
            if (x.text.starts_with("def ") and !self.out.items.ends_with("\n\n") and !self.out.items.ends_with("{\n"))
                self.out.push('\n');
            if (x.text.len == 0) {
                self.plain(x, 1);
            } else if (x.text.starts_with("def __init__(")) {
                self.init(k, to);
            } else if (x.text.starts_with("def ")) {
                const still = k > 0 and self.lines[k - 1].text == "@staticmethod";
                self.function(k, to, 1, if (still) "" else name);
            } else if (assign_at(x.text) != null and x.text.index_of(":") == null) {
                self.put(1, fmt.alloc_print(self.a, $"const {self.expr(x.text)};"), x.note);
            }
        }
        self.put(0, "};", "");
    }

    // name: str = "x"（dataclass 的字段）
    fn field(self: *Py, l: *const Line) void {
        const k = l.text.index_of(":") ?? return;
        const eq = assign_at(l.text);
        const ty = self.type_of(l.text[k + 1 .. eq ?? l.text.len].trim());
        const value = if (eq) |e| fmt.alloc_print(self.a, $" = {self.expr(l.text[e + 1 ..].trim())}") else "";
        self.put(1, fmt.alloc_print(self.a, $"{l.text[0..k].trim()}: {ty}{value},"), l.note);
    }

    // __init__ 里的 self.x = …：一个个是字段
    fn fields(self: *Py, i: usize, end: usize) void {
        const scope = self.init_scope(i, end);
        var seen = List([]const u8).init(self.a);
        for k in [i + 1 .. end) {
            const l = &self.lines[k];
            const eq = assign_at(l.text) ?? continue;
            const target = l.text[0..eq].trim().strip_prefix("self.") ?? continue;
            const colon = target.index_of(":");
            const name = target[0 .. colon ?? target.len].trim();
            if (!is_name(name) or seen.items.contains(name)) continue;
            seen.push(name);
            const value = l.text[eq + 1 ..].trim();
            const ty = if (colon) |c| self.type_of(target[c + 1 ..].trim()) else self.guess(value, &scope, 0);
            self.put(
                1,
                fmt.alloc_print(
                    self.a, $"{name}: {ty}{if (value in .{ "{}", "[]", "set()", "dict()" }) " = .{}" else ""},"
                ),
                l.note
            );
        }
    }

    fn init_scope(self: *Py, i: usize, end: usize) Scope {
        var params = List(Param).init(self.a);
        var scope = Scope{ .from = i + 1, .to = end, .known = List([]const u8).init(self.a) };
        const text = self.lines[i].text;
        const open = text.index_of("(").!;
        for one in split_top(self.a, text[open + 1 .. text.last_index_of(")") ?? text.len], ",") {
            if (one == "self") continue;
            const eq = assign_at(one);
            const head = one[0 .. eq ?? one.len].trim();
            const colon = head.index_of(":");
            const own = head[0 .. colon ?? head.len].trim();
            const ty = if (colon) |k| self.type_of(head[k + 1 ..].trim())
                else if (eq) |k| self.guess(one[k + 1 ..].trim(), &scope, 0) else self.used_as(own, &scope);
            params.push(.{ .name = own, .ty });
            scope.known.push(own);
        }
        scope.params = params.items;
        return scope;
    }

    // __init__：只有 self.x = … 的直接给一个值，写着别的先造出来再改
    fn init(self: *Py, i: usize, end: usize) void {
        var scope = self.init_scope(i, end);
        var shown = List(u8).init(self.a);
        const text = self.lines[i].text;
        for one in split_top(self.a, text[text.index_of("(").! + 1 .. text.last_index_of(")") ?? text.len], ",") {
            if (one == "self") continue;
            const eq = assign_at(one);
            const name = one[0 .. first_of(one, ":=") ?? one.len].trim();
            var ty: []const u8 = "i32";
            for p in scope.params { if (p.name == name) ty = p.ty; }
            shown.print($"{if (shown.items.len == 0) "" else ", "}{name}: {ty}{if (eq) |k| fmt.alloc_print(self.a, $" = {self.expr(one[k + 1 ..].trim())}") else ""}");
        }
        self.put(1, fmt.alloc_print(self.a, $"pub fn init({shown.items}) Self {{"), "");
        var simple = true;
        var values = List(u8).init(self.a);
        for k in [i + 1 .. end) {
            const l = &self.lines[k];
            if (l.text.len == 0 or l.text == "pass") continue;
            const eq = assign_at(l.text);
            const target = if (eq) |e| l.text[0..e].trim() else "";
            const name = if (target.strip_prefix("self.")) |t| t[0 .. t.index_of(":") ?? t.len].trim() else "";
            if (!is_name(name) or eq == null) { simple = false; continue; }
            const value = l.text[eq + 1 ..].trim();
            if (value in .{ "{}", "[]", "set()", "dict()" }) continue; // 字段自己有默认值
            const own = self.expr(value);
            values.print($"{if (values.items.len == 0) "" else ", "}.{name}{if (own == name) "" else " = "}{if (own == name) "" else own}");
        }
        if (simple) self.put(2, fmt.alloc_print(self.a, $"return .{{ {values.items} }};"), "")
        else {
            self.put(2, "var self: Self = undefined;", "");
            self.block(i + 1, end, 2, &scope);
            self.put(2, "return self;", "");
        }
        self.put(1, "}", "");
    }

    // 第 [i, end) 行：一句句换
    fn block(self: *Py, i0: usize, end: usize, pad: usize, scope: *Scope) void {
        var i = i0;
        while (i < end) {
            const l = &self.lines[i];
            if (l.text.len == 0) {
                self.plain(l, pad);
                i += 1;
                continue;
            }
            const to = #min(self.after_block(i), end);
            const colon = head_colon(l.text) ?? {
                self.simple(l.text, l.note, pad, scope);
                i += 1;
                continue;
            };
            const head = l.text[0..colon].trim();
            const tail = l.text[colon + 1 ..].trim(); // if x: return 1
            if (head.strip_prefix("with ")) |w| { // with open(p) as f:
                const as_at = w.index_of(" as ");
                if (as_at) |k| {
                    const f = w[k + 4 ..].trim();
                    const made = w[0..k].trim();
                    scope.known.push(f);
                    if (made.starts_with("open(")
                            and !made.contains("\"w\"")
                            and !made.contains("'w'")
                            and !made.contains("'a'")) {
                        // 读一个文件：整个读进来，一行行走
                        const path = self.expr(split_top(self.a, made["open(".len .. made.len - 1], ",")[0]);
                        self.put(pad, "const a = mem.c_allocator();", "");
                        self.put(
                            pad, fmt.alloc_print(self.a, $"const {f} = try io.read_file(io.blocking(), a, {path});"), ""
                        );
                        self.put(pad, fmt.alloc_print(self.a, $"defer mem.free(a, {f});"), "");
                        self.files.push(f);
                    } else {
                        self.put(pad, fmt.alloc_print(self.a, $"var {f} = {self.expr(made)};"), "");
                        self.put(pad, fmt.alloc_print(self.a, $"defer {f}.close();"), "");
                    }
                }
                self.block(i + 1, to, pad, scope);
                i = to;
                continue;
            }
            if (head in .{ "try", "finally" } or head.starts_with("except")) { // 错误在这里跟着返回值走
                self.put(pad, "", fmt.alloc_print(self.a, $"{head}:"));
                if (head == "try" or head == "finally") self.block(i + 1, to, pad, scope)
                else for k in [i + 1 .. to) { self.put(pad, "", self.lines[k].text); }
                i = to;
                continue;
            }
            const more = head.starts_with("elif ") or head == "else";
            const each = if (head.strip_prefix("for ")) |c| self.rewritten(c, i + 1, to) else "";
            const words = if (head.strip_prefix("elif ")) |c| fmt.alloc_print(self.a, $"else if ({self.expr(c)}) {{")
                else if (head == "else") "else {"
                else if (head.strip_prefix("if ")) |c| fmt.alloc_print(self.a, $"if ({self.expr(c)}) {{")
                else if (head.strip_prefix("while ")) |c| fmt.alloc_print(self.a, $"while ({self.expr(c)}) {{")
                else if (head.strip_prefix("for ")) |c| self.loop(c, scope)
                else fmt.alloc_print(self.a, $"{self.expr(head)} {{");
            if (more and self.out.items.ends_with("}\n")) { // } else {
                _ = self.out.pop();
                self.out.print($" {words}{if (l.note.len == 0) "" else " // "}{l.note}\n");
            } else self.put(
                pad,
                if (each.len != 0) fmt.alloc_print(self.a, $"for one in{words[words.index_of(" in").! + 3 ..]}")
                    else words,
                l.note
            );
            if (each.len != 0) self.put(pad + 1, fmt.alloc_print(self.a, $"var {each} = one;"), "");
            if (tail.len != 0) self.simple(tail, "", pad + 1, scope) else self.block(i + 1, to, pad + 1, scope);
            self.put(pad, "}", "");
            i = to;
        }
    }

    // for line in f: line = line.strip()：循环的变量在体里又被赋值——这里它不能改，先放进一个变量。给它的名字，不用的是空的
    fn rewritten(self: *Py, text: []const u8, from: usize, to: usize) []const u8 {
        const k = top_index(text, " in ") ?? return "";
        const name = text[0..k].trim();
        if (!is_name(name)) return "";
        for l in self.lines[from..to] {
            const eq = assign_at(l.text) ?? continue;
            if (l.text[0..eq].trim() == name) return name;
        }
        return "";
    }

    // for 后面的：x in xs、i in range(n)、i, x in enumerate(xs)、a, b in zip(xs, ys)、k, v in d.items()
    fn loop(self: *Py, text: []const u8, scope: *Scope) []const u8 {
        const k = top_index(text, " in ") ?? return fmt.alloc_print(self.a, $"for {self.expr(text)} {{");
        const names = split_top(self.a, text[0..k].trim_chars("() "), ",");
        for n in names { scope.known.push(n); }
        const over = text[k + 4 ..].trim();
        const called = over.index_of("(");
        const name = over[0 .. called ?? 0];
        const args = if (called != null and over.ends_with(")")) split_top(
            self.a, over[called + 1 .. over.len - 1], ","
        )
            else &.{};
        if (name == "range" and args.len in .{ 1, 2 } and names.len == 1) {
            const from = if (args.len == 2) self.expr(args[0]) else "0";
            return fmt.alloc_print(self.a, $"for {names[0]} in [{from}..{self.expr(args[args.len - 1])}) {{");
        }
        if (name == "enumerate" and args.len == 1 and names.len == 2)
            return fmt.alloc_print(self.a, $"for {names[1]}, {names[0]} in {self.expr(args[0])}, [0..) {{");
        if (name == "zip" and args.len == 2 and names.len == 2)
            return fmt.alloc_print(
                self.a, $"for {names[0]}, {names[1]} in {self.expr(args[0])}, {self.expr(args[1])} {{"
            );
        if (names.len == 1 and self.files.items.contains(over))
            return fmt.alloc_print(self.a, $"for {names[0]} in {over}.lines() {{");
        const own = over.strip_suffix(".items()") ?? over;
        return fmt.alloc_print(
            self.a,
            $"for {names[0]}{if (names.len == 2) ", " else ""}{if (names.len == 2) names[1] else ""} in {self.expr(own)} {{"
        );
    }

    fn simple(self: *Py, text: []const u8, note: []const u8, pad: usize, scope: *Scope) void {
        const a = self.a;
        if (text == "pass") {
            if (note.len != 0) self.put(pad, "", note);
            return;
        }
        if (text.starts_with("global ")
                or text.starts_with("nonlocal ")
                or text.starts_with("import ")
                or text.starts_with("from "))
            return self.put(pad, "", text);
        if (text in .{ "return", "break", "continue" }) return self.put(pad, fmt.alloc_print(a, $"{text};"), note);
        if (text.strip_prefix("return ")) |x| {
            const value = self.expr(x);
            if (scope.writes) return self.put(pad, fmt.alloc_print(a, $"try w.print({value});"), note);
            return self.put(pad, fmt.alloc_print(a, $"return {value};"), note);
        }
        if (text.strip_prefix("raise")) |x| { // raise ValueError("bad")
            const kind = x.trim();
            return self.put(
                pad, fmt.alloc_print(a, $"return error.{snake(a, kind[0 .. kind.index_of("(") ?? kind.len])};"), note
            );
        }
        if (text.strip_prefix("assert ")) |x| {
            const parts = split_top(a, x, ",");
            return self.put(
                pad, fmt.alloc_print(a, $"if (!({self.expr(parts[0])})) #panic(\"assertion failed\");"), note
            );
        }
        const eq = assign_at(text) ?? return self.put(pad, fmt.alloc_print(a, $"{self.expr(text)};"), note); // f(x)、x += 1
        const targets = split_top(a, text[0..eq].trim(), ",");
        const value = text[eq + 1 ..].trim();
        if (targets.len == 1) {
            const colon = targets[0].index_of(":");
            const name = targets[0][0 .. colon ?? targets[0].len].trim();
            if (!is_name(name) or scope.known.items.contains(name))
                return self.put(pad, fmt.alloc_print(a, $"{name} = {self.expr(value)};"), note);
            return self.put(
                pad,
                self.declared(name, if (colon) |k| self.type_of(targets[0][k + 1 ..].trim()) else "", value, scope),
                note
            );
        }
        const values = split_top(a, value, ",");
        var fresh = values.len == targets.len; // a, b = 0, 1：都是头一次见的一个个声明
        for t in targets { fresh = fresh and is_name(t) and !scope.known.items.contains(t); }
        if (fresh) {
            for t, v in targets, values { self.put(pad, self.declared(t, "", v, scope), note); }
            return;
        }
        var left = List(u8).init(a);
        for t in targets { left.print($"{if (left.items.len == 0) "" else ", "}{self.expr(t)}"); }
        const right = if (values.len == 1) self.expr(value) else fmt.alloc_print(a, $".{{ {self.expr(value)} }}");
        self.put(pad, fmt.alloc_print(a, $".{{ {left.items} }} = {right};"), note);
    }

    // 头一次赋值：声明出来。后面还改的是 var，只是个数的写上类型
    fn declared(self: *Py, name: []const u8, ty: []const u8, value: []const u8, scope: *Scope) []const u8 {
        scope.known.push(name);
        const again = self.changed(name, scope) > 1;
        const kind = if (value == "None") fmt.alloc_print(self.a, $"?{self.later(name, scope)}")
            else self.guess(value, scope, 0);
        const empty = value in .{ "[]", "{}", "set()", "dict()" };
        const literal = value.len != 0
            and (ascii.is_digit(value[0])
                or (value[0] == '-' and value.len > 1 and ascii.is_digit(value[1]))
                or value == "None");
        const text = again and value[0] in .{ '"', '\'' };
        const shown = if (ty.len != 0) ty else if (empty or text or (literal and again)) kind else "";
        const word = if (again or empty) "var" else "const";
        return fmt.alloc_print(
            self.a,
            $"{word} {name}{if (shown.len == 0) "" else ": "}{shown} = {if (empty) ".{}" else self.expr(value)};"
        );
    }

    // x = None 以后又给了它什么：那个值的类型
    fn later(self: *Py, name: []const u8, scope: *const Scope) []const u8 {
        for k in [scope.from..scope.to) {
            const t = self.lines[k].text;
            const eq = assign_at(t) ?? continue;
            const values = split_top(self.a, t[eq + 1 ..], ",");
            for x, i in split_top(self.a, t[0..eq].trim(), ","), [0..) {
                if (x == name and i < values.len and values[i] != "None") return self.guess(values[i], scope, 1);
            }
        }
        return "i32";
    }

    // 函数里给 name 赋了几次值（+=、a, name = …、往里加东西也算）
    fn changed(self: *const Py, name: []const u8, scope: *const Scope) usize {
        var n: usize = 0;
        for k in [scope.from..scope.to) {
            const t = self.lines[k].text;
            if (!t.starts_with(name)) {
                n += (t.contains("=") and t[0..t.index_of("=").!].contains(name) and t.contains(",")) as usize;
                continue;
            }
            const rest = t[name.len..].trim_start();
            if (rest.starts_with("=") and !rest.starts_with("==") or rest.starts_with(":") or rest.starts_with(","))
                n += 1;
            if (rest.len > 1 and rest[0] in .{ '+', '-', '*', '/' } and (rest.index_of("=") ?? 9) in [1..2]) n += 1;
            for m in [_][]const u8{ ".append(", ".add(", ".pop(", ".insert(", "[" } { if (rest.starts_with(m)) n += 1; }
        }
        return n;
    }

    // ------------------------------------------------------------ 类型

    // int、str、list[int]、dict[str, int]、Optional[X]、X | None
    fn type_of(self: *Py, text: []const u8) []const u8 {
        const t = text.trim_chars("\"' ");
        if (t.strip_suffix("| None")) |x| return fmt.alloc_print(self.a, $"?{self.type_of(x)}");
        if (t.index_of("[")) |k| {
            const args = split_top(self.a, t[k + 1 .. t.len - 1], ",");
            const one = if (args.len > 0) self.type_of(args[0]) else "i32";
            return switch (t[0..k]) {
                "list", "List", "Sequence", "Iterable" => fmt.alloc_print(self.a, $"[]const {one}"),
                "Optional" => fmt.alloc_print(self.a, $"?{one}"),
                "set", "Set" => fmt.alloc_print(self.a, $"Set({one})"),
                "dict", "Dict" => fmt.alloc_print(
                    self.a, $"HashMap({one}, {if (args.len > 1) self.type_of(args[1]) else "i32"})"
                ),
                "tuple", "Tuple" => fmt.alloc_print(
                    self.a,
                    $".{{ {one}{if (args.len > 1) ", " else ""}{if (args.len > 1) self.type_of(args[1]) else ""} }}"
                ),
                else => t
            };
        }
        return switch (t) {
            "int" => "i32",
            "float" => "f64",
            "str" => "[]const u8",
            "bool" => "bool",
            "None" => "void",
            "bytes" => "[]const u8",
            "list" => "[]const i32", "dict" => "HashMap([]const u8, i32)", else => t
        };
    }

    // 函数给什么：看 return 后面的
    fn result(self: *Py, scope: *const Scope) []const u8 {
        for k in [scope.from..scope.to) {
            if (self.lines[k].text.strip_prefix("return ")) |x| {
                const t = self.guess(x.trim(), scope, 0);
                if (t.len != 0) return t;
            }
        }
        return "void";
    }

    // 一个式子多半是什么类型；看不出是 i32
    fn guess(self: *Py, text: []const u8, scope: *const Scope, depth: u32) []const u8 {
        const t = text.trim();
        if (t.len == 0 or depth > 4) return "i32";
        if (t[0] in .{ '"', '\'' } or (t.len > 1 and t[0] in .{ 'f', 'r' } and t[1] in .{ '"', '\'' }))
            return "[]const u8";
        for w in [_][]const u8{ " == ", " != ", " < ", " > ", " <= ", " >= ", " in ", " and ", " or ", " is " } {
            if (top_index(t, w) != null) return "bool";
        }
        if (t in .{ "True", "False" } or t.starts_with("not ")) return "bool";
        if (t in .{ "{}", "dict()" }) return "HashMap([]const u8, i32)";
        if (t == "set()") return "Set([]const u8)";
        if (t == "[]") return fmt.alloc_print(self.a, $"RawList({self.added(scope, depth)})");
        if (t[0] == '[') {
            const items = split_top(self.a, t[1 .. t.len - 1], ",");
            return fmt.alloc_print(
                self.a, $"[]const {self.guess(if (items.len == 0) "" else items[0], scope, depth + 1)}"
            );
        }
        if (ascii.is_digit(t[0]) and t.index_of(".") != null) return "f64";
        for w in [_][]const u8{ " + ", " - ", " * ", " / ", " ** " } { // 有一边看得出就照它
            const k = top_index(t, w) ?? continue;
            const left = self.guess(t[0..k], scope, depth + 1);
            return if (left != "i32") left else self.guess(t[k + w.len ..], scope, depth + 1);
        }
        if (t.starts_with("str(")) return "[]const u8";
        for w in [_][]const u8{ ".strip(", ".lower(", ".upper(", ".replace(", ".join(", ".format(" } {
            if (t.contains(w)) return "[]const u8";
        }
        if (t.starts_with("len(")) return "usize";
        if (t.starts_with("float(") or t.starts_with("math.")) return "f64";
        for c in self.classes.items { if (t.starts_with(c) and t[c.len..].starts_with("(")) return c; }
        if (t.index_of("[")) |k| { // xs[0]：一项
            const of = self.guess(t[0..k], scope, depth + 1);
            return of.strip_prefix("[]const ") ?? of;
        }
        for p in scope.params { if (p.name == t) return p.ty; }
        if (is_name(t)) for k in [scope.from..scope.to) { // 局部变量：头一次给它的值；循环的变量看走的是什么
            const line = self.lines[k].text;
            if (line.strip_prefix("for ")) |x|
                if (x.starts_with(t) and x.contains(".items()") and x[t.len..].starts_with(",")) return "[]const u8";
            const eq = assign_at(line) ?? continue;
            const targets = split_top(self.a, line[0..eq].trim(), ",");
            const values = split_top(self.a, line[eq + 1 ..], ",");
            for name, i in targets, [0..) {
                if (name != t or i >= values.len) continue;
                if (values[i] == "None") return fmt.alloc_print(self.a, $"?{self.later(t, scope)}");
                return self.guess(values[i], scope, depth + 1);
            }
        };
        return "i32";
    }

    // 往空的列表里加的是什么
    fn added(self: *Py, scope: *const Scope, depth: u32) []const u8 {
        for k in [scope.from..scope.to) {
            const line = self.lines[k].text;
            const at = line.index_of(".append(") ?? continue;
            return self.guess(line[at + 8 .. line.len - 1], scope, depth + 1);
        }
        return "i32";
    }

    // 没写类型的参数：照用法猜——拿来循环、取下标的是切片，拿来切、拼文字的是文字
    fn used_as(self: *const Py, name: []const u8, scope: *const Scope) []const u8 {
        for k in [scope.from..scope.to) {
            const t = self.lines[k].text;
            for w in [_][]const u8{
                ".strip(", ".split(", ".lower(", ".upper(", ".startswith(", ".endswith(", ".replace(", ".encode("
            } {
                if (t.contains(fmt.alloc_print(self.a, $"{name}{w}"))) return "[]const u8";
            }
            if (t.contains(fmt.alloc_print(self.a, $"open({name}"))) return "[]const u8";
            if (t.starts_with("for ") and t.contains(fmt.alloc_print(self.a, $" in {name}:"))
                    or t.contains(fmt.alloc_print(self.a, $"len({name})"))
                    or t.contains(fmt.alloc_print(self.a, $"{name}[")))
                return "[]const i32";
        }
        return if (name in .{
            "name", "text", "s", "path", "title", "line", "word", "key", "msg", "message", "item"
        }) "[]const u8"
            else "i32";
    }

    // ------------------------------------------------------------ 式子

    fn expr(self: *Py, text0: []const u8) []const u8 {
        const text = text0.trim();
        if (top_index(text, " if ")) |k| if (top_index(text[k..], " else ")) |e| { // a if c else b
            const c = text[k + 4 .. k + e];
            return fmt.alloc_print(
                self.a, $"if ({self.expr(c)}) {self.expr(text[0..k])} else {self.expr(text[k + e + 6 ..])}"
            );
        };
        var out = List(u8).init(self.a);
        var i: usize = 0;
        while (i < text.len) {
            const ch = text[i];
            if (ch in .{ '"', '\'' }) {
                const end = after_string(text, i);
                self.quoted(&out, text[i..end], false);
                i = end;
                continue;
            }
            if (ascii.is_alpha(ch) or ch == '_') {
                var end = i;
                while (end < text.len and ascii.is_ident(text[end])) end += 1;
                const word = text[i..end];
                if (end < text.len and text[end] in .{ '"', '\'' } and word in .{ "f", "r", "b", "F" }) {
                    const stop = after_string(text, end);
                    self.quoted(&out, text[end..stop], word in .{ "f", "F" });
                    i = stop;
                    continue;
                }
                i = end;
                const rest = text[end..];
                if (word == "not" and rest.starts_with(" ")) { // not a == b → !(a == b)
                    var stop = rest.len;
                    for w in [_][]const u8{ " and ", " or ", ")", "," } {
                        if (top_index(rest[1..], w)) |k| stop = #min(stop, k + 1);
                    }
                    const inner = self.expr(rest[0..stop]);
                    out.print($"!{if (inner.contains(" ")) "(" else ""}{inner}{if (inner.contains(" ")) ")" else ""}");
                    i = end + stop;
                    continue;
                }
                if (word == "is") {
                    const no = rest.starts_with(" not ");
                    out.append_slice(if (no) "!=" else "==");
                    if (no) i += 4;
                    continue;
                }
                if (word == "lambda") {
                    if (top_index(rest, ":")) |k| {
                        out.print($"|{rest[0..k].trim()}| =>");
                        i = end + k + 1;
                        continue;
                    }
                }
                out.append_slice(switch (word) {
                    "True" => "true",
                    "False" => "false",
                    "None" => "null",
                    else => word
                });
                if (rest.starts_with("(") and self.classes.items.contains(word)) out.append_slice(".init"); // Circle(2)
                continue;
            }
            if (ch == '/' and i + 1 < text.len and text[i + 1] == '/') { // 整除；// 在这里是注释
                out.push('/');
                i += 2;
                continue;
            }
            if (ch == '[' and i + 2 < text.len and text[i + 1] == '-' and ascii.is_digit(text[i + 2])) { // xs[-1]
                out.append_slice("[^");
                i += 2;
                continue;
            }
            out.push(ch);
            i += 1;
        }
        return out.to_owned_slice();
    }

    // 'a'、"a"、f"{x:.2f}"：都是双引号，带值的前面一个 $
    fn quoted(self: *Py, out: *List(u8), s: []const u8, values: bool) void {
        const inner = s[1 .. #max(s.len, 2) - 1];
        if (values) out.push('$');
        out.push('"');
        for ch, i in inner, [0..) {
            if (ch == '"') out.push('\\');
            if (values
                    and ch == 'f'
                    and i + 1 < inner.len
                    and inner[i + 1] == '}'
                    and i > 0
                    and ascii.is_digit(inner[i - 1]))
                continue; // .2f}
            out.push(ch);
        }
        out.push('"');
        _ = self;
    }
};

// 一行的头到哪个冒号：if x: 、def 这些；字典、切片、lambda 里的不算，赋值的冒号（x: int = 1）也不算
fn head_colon(s: []const u8) ?usize {
    for w in [_][]const u8{
        "if ", "elif ", "else", "while ", "for ", "with ", "try", "except", "finally", "match ", "case "
    } {
        if (!s.starts_with(w)) continue;
        if (!w.ends_with(" ") and s.len > w.len and ascii.is_ident(s[w.len])) continue;
        return top_index(s, ":");
    }
    return null;
}

// ValueError → value_error
fn snake(@arena a: mem.Allocator, name: []const u8) []const u8 {
    if (name.len == 0) return "failed";
    var out = List(u8).init(a);
    for ch, i in name, [0..) {
        if (ascii.is_upper(ch) and i > 0 and !ascii.is_upper(name[i - 1])) out.push('_');
        out.push(ascii.to_lower(ch));
    }
    return out.to_owned_slice();
}

import std.core.testing;
import std.io;

test fn turned(@arena a: mem.Allocator, text: []const u8) []const u8 {
    var diags = Diags{ .a };
    if (python_file(a, text, &diags) == null) return "";
    return diags.list.items[0].fix.!.text;
}

test "照 Python 写的一份：类的字段和 init、方法、if / for / with、读文件、f 字符串、第一次赋值" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const got = turned(arena.allocator(),
        \\"""Totals."""
        \\import sys
        \\
        \\class Shelf(Box):
        \\    def __init__(self, title, size=3):
        \\        self.title = title
        \\        self.items = {}
        \\        self.size = size
        \\
        \\    def full(self) -> bool:  # how full
        \\        return len(self.items) == self.size and not self.size is None
        \\
        \\    def __str__(self):
        \\        return f'{self.title}: {self.size:.2f}'
        \\
        \\def mean(xs):
        \\    total = 0
        \\    a, b = 0, 1
        \\    for i, x in enumerate(xs):
        \\        total += x
        \\        a, b = b, a + b
        \\    if total > 3: return 0
        \\    elif total < 0:
        \\        raise ValueError("bad")
        \\    else:
        \\        pass
        \\    return total // len(xs)
        \\
        \\def load(path: str) -> list[str]:
        \\    out = []
        \\    with open(path) as f:
        \\        for line in f:
        \\            out.append(line.strip())
        \\    return out
        \\
        \\s = Shelf('books')
        \\print("yes" if s.full() else "no", [1, 2][-1])
        \\
    );
    const want = [_][]const u8{
        "// Totals.\n", "const Shelf = struct { // was a Box: what several types share is an interface\n",
        "    title: []const u8,\n    items: HashMap([]const u8, i32) = .{},\n    size: i32,\n",
        "\n    pub fn init(title: []const u8, size: i32 = 3) Self {\n        return .{ .title, .size };\n    }\n",
        "    pub fn full(self: *const Self) bool { // how full\n        return len(self.items) == self.size and !(self.size == null);\n    }\n",
        "    pub fn format(self: *const Self, w: io.Writer) !void {\n        try w.print($\"{self.title}: {self.size:.2}\");\n    }\n};\n",
        "fn mean(xs: []const i32) !i32 {\n    var total: i32 = 0;\n    var a: i32 = 0;\n    var b: i32 = 1;\n",
        "    for x, i in xs, [0..) {\n        total += x;\n        .{ a, b } = .{ b, a + b };\n    }\n",
        "    if (total > 3) {\n        return 0;\n    } else if (total < 0) {\n        return error.value_error;\n    } else {\n    }\n",
        "    return total / len(xs);\n",
        "fn load(path: []const u8) ![]const []const u8 {\n    var out: RawList([]const u8) = .{};\n",
        "    const f = try io.read_file(io.blocking(), a, path);\n    defer mem.free(a, f);\n    for line in f.lines() {\n",
        "pub fn main() void {\n    const s = Shelf.init(\"books\");\n    print(\"yes\" if s.full() else \"no\", [1, 2][^1]);\n}\n"
    };
    for w in want {
        if (!got.contains(w)) io.println($"missing: {w}\n--- got ---\n{got}");
        try #expect(got.contains(w));
    }
}

test "这里的写法、别的语言的不当成 Python" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    for text in [_][]const u8{
        "fn f() void {\n}\n", "const x = 1;\n", "class A:\n    x = 1;\n", "def f(x)\n  x\nend\n", "",
        "class Point {\n  x: number;\n}\n"
    } { try #expect(turned(arena.allocator(), text) == ""); }
}

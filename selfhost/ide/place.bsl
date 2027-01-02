//*
光标在什么位置：补全先看它，再决定要不要查、给什么。整个文件只切一遍词（两万八千行的文件上一遍就要十几毫秒，以前切三遍），
光标以前的括号一层层记着：类型的体、函数的参数、带标签的循环……字符串和注释里、正在起名字的地方不补。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{HashMap, RawList};
import basalt.syntax.lexer;
import basalt.syntax.lexer.{Diags, Tok, Token};
import basalt.front.checker.{warning_kinds};
import .options;
import .import_paths;

/// opening：文件最外层、类型的体里一项的开头（写声明的地方）；param：函数的参数正在起名字；label：break :、continue : 后面
pub const Place = union(enum) {
    none, attr, options: []const options.Option, builtin, member, names, opening, param, label,
    import_path: import_paths.ImportAt, member_text: MemberText,
    file: u32 // #embed_file("打到一半的路径"：引号里面从哪起
};

/// #field(x, "打到一半"、#has_field(T, "…：写成字符串的成员名。整个调用是 [begin, end)，头一个参数是 [from, to)
pub const MemberText = struct {
    begin: u32, end: u32, from: u32, to: u32,
    of_type: bool, // 头一个参数是类型：要的是这个类型的值有的成员
    wants: enum { any, field, method, constant }
};

const LevelKind = enum { container, errors, params, block, other };

// 一层没关上的括号：左括号是第几个记号，循环、switch 的标签
const Level = struct { open: usize, kind: LevelKind, label: usize = 0 };

/// 切好的词，和 start（打了一半的名字从这里开始）以前的样子
pub const Spot = struct {
    text: []const u8,
    start: u32,
    toks: []const Token,
    n: usize = 0, // start 以前有几个记号
    levels: RawList(Level) = .{},
    place: Place = .none,

    fn at(self: *const Spot, back: usize) Tok {
        return if (back <= self.n and back != 0) self.toks[self.n - back].kind else .eof;
    }

    fn word(self: *const Spot, i: usize) []const u8 { return self.text[self.toks[i].begin..self.toks[i].end]; }

    /// 在最里面那层括号里
    pub fn inside(self: *const Spot, kind: LevelKind) bool {
        return self.levels.items.len != 0 and self.levels.items[^1].kind == kind;
    }

    /// 光标前的词在一句的开头（能写 for、if 这些）
    pub fn starts_statement(self: *const Spot) bool {
        return self.levels.items.len != 0 and self.at(1) in .{ .semicolon, .l_brace, .r_brace };
    }

    /// 前面写了 pub
    pub fn after_pub(self: *const Spot) bool { return self.at(1) == .kw_pub; }

    /// 光标外面那几层循环、switch 的标签，里面的在前；detail 是它那一行
    pub fn labels(self: *const Spot, @arena a: mem.Allocator) []const [2][]const u8 {
        var out: RawList([2][]const u8) = .{};
        var k = self.levels.items.len;
        while (k > 0) {
            k -= 1;
            const i = self.levels.items[k].label;
            if (i == 0) continue;
            const line = self.text[self.toks[i].begin..];
            out.push(a, .{ self.word(i - 1), line[0 .. line.index_of("\n") ?? line.len].trim() });
        }
        return out.items;
    }

    /// 参数、字段的整个写法：方法的头一个参数是 self（指着外面那个类型），别的照这个文件里写过的 名字: 类型，写得多的在前
    pub fn declared(self: *const Spot, @arena a: mem.Allocator, prefix: []const u8) []const []const u8 {
        var out: RawList([]const u8) = .{};
        const deep = self.levels.items.len;
        if (self.place == .param and self.at(1) == .l_paren and deep > 1
                and self.levels.items[deep - 2].kind == .container) {
            const owner = self.owner(self.levels.items[deep - 2].open);
            out.push(a, fmt.alloc_print(a, $"self: *const {owner}"));
            out.push(a, fmt.alloc_print(a, $"self: *{owner}"));
        }
        var seen: HashMap([]const u8, u32) = .{};
        for i in [1 .. self.toks.len -| 2) {
            if (self.toks[i].kind != .colon or self.toks[i - 1].kind != .identifier) continue;
            const name = self.word(i - 1);
            if (name == "self" or !name.starts_with(prefix) or self.toks[i - 1].begin == self.start) continue;
            if (i > 1 and !(self.toks[i - 2].kind in .{ .l_paren, .comma, .l_brace, .semicolon, .r_brace })) continue;
            const end = self.type_end(i + 1) ?? continue;
            const written = self.text[self.toks[i - 1].begin..end];
            if (written.index_of("\n") != null or self.listed(name)) continue;
            seen.get_or_put(a, written, 0).* += 1;
        }
        const keys = seen.keys(a);
        keys.sort_by(|x, y| => {
            const p = seen.get(x.*).!;
            const q = seen.get(y.*).!;
            return p > q or (p == q and x.*.compare(y.*) < 0);
        });
        out.append_slice(a, keys[0..#min(keys.len, 50)]);
        return out.items;
    }

    // 这张参数表里已经有这个名字了
    fn listed(self: *const Spot, name: []const u8) bool {
        if (self.place != .param) return false;
        for i in [self.levels.items[^1].open..self.n) {
            if (self.toks[i].kind == .identifier and self.toks[i + 1].kind == .colon and self.word(i) == name)
                return true;
        }
        return false;
    }

    // 从第 i 个记号起的类型到哪儿完（字节）：, ) } = ; 为止；标签后面的循环不是类型
    fn type_end(self: *const Spot, i: usize) ?u32 {
        if (self.toks[i].kind in .{ .kw_while, .kw_for, .kw_switch }) return null;
        var deep: u32 = 0;
        for k in [i..self.toks.len) {
            switch (self.toks[k].kind) {
                .l_paren, .l_bracket, .l_brace, .dot_brace => deep += 1,
                .comma, .eq, .semicolon => if (deep == 0) return if (k == i) null else self.toks[k - 1].end,
                .r_paren, .r_bracket, .r_brace => {
                    if (deep == 0) return if (k == i) null else self.toks[k - 1].end;
                    deep -= 1;
                },
                .eof => return null,
                else => {},
            }
        }
        return null;
    }

    // const Name = struct { 的 Name；没有名字的（函数返回的那种）是 Self
    fn owner(self: *const Spot, open: usize) []const u8 {
        var i = open;
        while (i > 1 and open - i < 8) {
            i -= 1;
            if (self.toks[i].kind == .eq and self.toks[i - 1].kind == .identifier) return self.word(i - 1);
            if (self.toks[i].kind in .{ .semicolon, .l_brace, .r_brace }) break;
        }
        return "Self";
    }

    // 光标以前的括号
    fn nest(self: *Spot, @arena a: mem.Allocator) void {
        var label: usize = 0; // 等着它的 { 的标签：冒号是第几个记号
        var under: usize = 0; // 标签写在第几层
        var closed: usize = 0; // 刚关上的那对括号从第几个记号开始
        for t, i in self.toks[0..self.n], [0..) {
            switch (t.kind) {
                .l_brace, .dot_brace, .l_paren, .l_bracket => {
                    const mine = t.kind == .l_brace and label != 0 and self.levels.items.len == under;
                    self.levels.push(a, .{
                        .open = i,
                        .kind = self.kind_of(i, closed),
                        .label = if (mine) label else 0
                    });
                    if (mine) label = 0;
                },
                .r_brace => while (self.levels.pop()) |l| { // 里面没关的一起出去
                    closed = l.open;
                    if (self.toks[l.open].kind in .{ .l_brace, .dot_brace }) break;
                },
                .r_paren, .r_bracket => if (self.levels.items.len != 0
                        and !(self.toks[self.levels.items[^1].open].kind in .{ .l_brace, .dot_brace })) {
                    closed = self.levels.pop().!.open;
                },
                .kw_while, .kw_for, .kw_switch => if (i > 1
                        and self.toks[i - 1].kind == .colon
                        and self.toks[i - 2].kind == .identifier) {
                    label = i - 1;
                    under = self.levels.items.len;
                },
                // 顶格写的声明在最外层：上面写了一半的函数括号没关全，到这里重新数
                .kw_pub, .kw_fn, .kw_const, .kw_var, .kw_import, .kw_extern, .kw_export => if (t.begin == 0
                        or self.text[t.begin - 1] == '\n') {
                    self.levels.clear();
                },
                else => {},
            }
        }
    }

    fn kind_of(self: *const Spot, i: usize, closed: usize) LevelKind {
        if (i == 0) return .other;
        var before = self.toks[i - 1].kind;
        if (self.toks[i].kind == .l_paren)
            return if (before == .identifier and i > 1 and self.toks[i - 2].kind == .kw_fn) .params else .other;
        if (self.toks[i].kind != .l_brace) return .other;
        if (before == .r_paren and closed != 0) before = self.toks[closed - 1].kind; // union(enum) {、enum(u8) {
        return switch (before) {
            .kw_struct, .kw_union, .kw_enum, .kw_interface => .container,
            .kw_error => .errors,
            else => .block,
        };
    }

    fn what(self: *const Spot, @arena a: mem.Allocator) Place {
        const text = self.text;
        const start = self.start;
        if (self.n != 0) {
            const t = self.toks[self.n - 1];
            const unclosed = self.is_unclosed(t); // 引号还没关上的：到行尾都是它
            const quoted = unclosed
                or t.kind in .{ .string_lit, .char_lit, .ml_string_line, .istring_text, .istring_begin };
            if (quoted and start < t.end + (if (t.kind == .ml_string_line or unclosed) 1 else 0)) // 字符串行：停在行尾也算在里面
                return if (self.member_text()) |x| .{ .member_text = x }
                    else if ((unclosed or t.kind == .string_lit)
                        and self.at(2) == .l_paren
                        and self.is_embed()) .{ .file = t.begin + 1 }
                    else .none;
        }
        if (self.in_comment()) return .none;
        const p = self.at(1);
        // 正在起名字；*const、[]const 的 const 后面是类型
        if (p in .{ .kw_const, .kw_var, .kw_fn } and !(p == .kw_const and self.at(2) in .{ .star, .r_bracket }))
            return .none;
        var k = start;
        while (k > 0 and (text[k - 1] == ' ' or text[k - 1] == '\t')) k -= 1;
        if (k > 0 and text[k - 1] == '@') return .attr;
        if (k > 0 and text[k - 1] == '#') return .builtin;
        if (k > 0 and text[k - 1] == '.' and !(k > 1 and text[k - 2] == '.')) {
            if (options.at(a, text, self.toks, start, warning_kinds[0..])) |xs| return .{ .options = xs };
            return if (import_paths.import_at(a, text, self.toks, start)) |x| .{ .import_path = x } else .member;
        }
        if (import_paths.import_at(a, text, self.toks, start)) |x| return .{ .import_path = x };
        if (p == .colon and self.at(2) in .{ .kw_break, .kw_continue }) return .label;
        if (self.names_loop_value() or self.names_capture()) return .none;
        if (self.inside(.params) and p in .{ .l_paren, .comma }) return .param;
        if (self.inside(.errors)) return .none;
        const first = p in .{ .eof, .semicolon, .r_brace, .kw_pub };
        if (self.inside(.container) and (first or p in .{ .l_brace, .comma })) return .opening;
        return if (self.levels.items.len == 0 and first) .opening else .names;
    }

    fn is_unclosed(self: *const Spot, t: Token) bool {
        return t.kind == .invalid
            and self.text[t.begin] == '"'
            and (t.end - t.begin == 1 or self.text[t.end - 1] != '"');
    }

    fn is_embed(self: *const Spot) bool { return self.n > 2 and self.word(self.n - 3) == "#embed_file"; }

    // 光标在 #field(x, "…" 这几个内建、FieldType(T, "…" 的第二个参数里
    fn member_text(self: *const Spot) ?MemberText {
        const n = self.n;
        const top = if (self.levels.items.len == 0) return null else self.levels.items[^1];
        const open = top.open;
        if (n < open + 4 or open == 0 or self.at(2) != .comma) return null;
        if (self.at(1) != .string_lit and !self.is_unclosed(self.toks[n - 1])) return null;
        if (self.toks[open].kind != .l_paren or self.text[self.toks[n - 1].begin + 1 .. self.start].contains(" "))
            return null;
        var deep: u32 = 0;
        for t in self.toks[open + 1 .. n - 2] { // 前面只有一个参数
            if (t.kind in .{ .l_paren, .l_bracket, .l_brace, .dot_brace }) deep += 1
            else if (t.kind in .{ .r_paren, .r_bracket, .r_brace }) deep -|= 1
            else if (t.kind == .comma and deep == 0) return null;
        }
        const name = self.word(open - 1);
        const quote = self.toks[n - 1];
        var first = open - 1; // types.FieldType：连前面的路径
        while (first >= 2 and self.toks[first - 1].kind == .dot and self.toks[first - 2].kind == .identifier)
            first -= 2;
        const closed = quote.end - quote.begin > 1 and self.text[quote.end - 1] == '"';
        return .{
            .begin = self.toks[first].begin,
            .end = if (closed and n < self.toks.len and self.toks[n].kind == .r_paren) self.toks[n].end else quote.end,
            .from = self.toks[open + 1].begin, .to = self.toks[n - 3].end,
            .of_type = name != "#field",
            .wants = switch (name) {
                "#field" => .any,
                "#has_field", "#offset_of", "#union_init", "FieldType" => .field,
                "#has_method" => .method,
                "#has_decl" => .constant,
                else => return null,
            }
        };
    }

    // for x|、for x, i|
    fn names_loop_value(self: *const Spot) bool {
        var back: usize = 1;
        while (self.at(back) in .{ .comma, .identifier, .star } and back < 12) back += 1;
        return self.at(back) == .kw_for and (back == 1 or self.at(1) in .{ .comma, .star });
    }

    // if (x) |v|、catch |e|、f(|x|：竖线是按位或时前面是个值
    fn names_capture(self: *const Spot) bool {
        var back: usize = 1;
        while (self.at(back) in .{ .comma, .identifier, .star } and back < 12) back += 1;
        if (self.at(back) != .pipe or (back != 1 and !(self.at(1) in .{ .comma, .star }))) return false;
        const before = self.at(back + 1);
        if (before != .r_paren)
            return before in .{ .kw_catch, .kw_errdefer, .kw_else, .fat_arrow, .l_paren, .comma, .eq };
        var deep: u32 = 0;
        var i = self.n - back;
        while (i > 1) { // 那对括号前面是 if、while、switch
            i -= 1;
            if (self.toks[i].kind == .r_paren) deep += 1;
            if (self.toks[i].kind != .l_paren) continue;
            deep -= 1;
            if (deep == 0) return self.toks[i - 1].kind in .{ .kw_if, .kw_while, .kw_switch };
        }
        return false;
    }

    // 注释不出记号：光标前最后一个记号到光标所在的行之间有没关上的 //* 块（按整行的 //*、*// 数），或者这一行前面有 //
    fn in_comment(self: *const Spot) bool {
        const text = self.text;
        const start = self.start;
        const gap = if (self.n != 0) #min(self.toks[self.n - 1].end, start) else 0; // 光标前最后一个记号的末尾
        var bol = start;
        while (bol > 0 and text[bol - 1] != '\n') bol -= 1;
        var depth: u32 = 0;
        var line: u32 = 0;
        if (gap != 0) { // gap 那一行前面是代码：从下一行起
            line = if (text[gap..].index_of("\n")) |nl| gap + nl as u32 + 1 else bol;
        }
        while (line < bol) {
            const m = lexer.block_mark(text, line);
            if (m == .open) depth += 1 else if (m == .close and depth > 0) depth -= 1;
            line += (text[line..].index_of("\n") ?? break) as u32 + 1;
        }
        if (depth > 0) return true;
        var c = #max(gap, bol);
        while (c + 1 < start) : (c += 1) { if (text[c] == '/' and text[c + 1] == '/') return true; }
        return false;
    }
};

/// 光标前打了一半的名字从 start 开始：切词、认位置
pub fn find(@arena a: mem.Allocator, text: []const u8, start: u32) Spot {
    var diags = Diags{ .a };
    var s = Spot{ .text, .start, .toks = lexer.lex(a, text, &diags) };
    while (s.n < s.toks.len and s.toks[s.n].kind != .eof and s.toks[s.n].begin < start) s.n += 1;
    s.nest(a);
    s.place = s.what(a);
    return s;
}

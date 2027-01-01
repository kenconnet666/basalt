//*
词法：把源文件切成记号。
出错时记诊断、出一个 invalid 记号接着切，不停。插值字符串 $"…" 和 $\\ 行里的洞按代码切：一个模式栈记“现在在字符串里还是在洞里”、
洞里括号的深度。

    var diags = lexer.Diags{ .a = a };
    defer diags.deinit();
    const toks = try lexer.lex(a, text, &diags);
    defer mem.free(a, toks);
    // 使用 toks 和诊断
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.text.{decode, first_invalid};
import std.core.fmt;
import std.core.collections.{List, RawList};

// 记号的种类：转储用标签的名字（#tag_name）
pub const Tok = enum(u8) {
    eof, invalid, identifier, builtin, annotation, infer, int_lit, float_lit, char_lit, string_lit, ml_string_line,
    istring_begin, istring_text, istring_end, hole_begin, hole_end, format_spec,
    l_paren, r_paren, l_bracket, r_bracket, l_brace, r_brace, comma, semicolon, colon, fat_arrow,
    dot, dot2, dot2_eq, dot3, dot_star, dot_bang, question_dot, question2, dot_brace,
    plus, minus, star, slash, percent, plus_percent, minus_percent, star_percent, plus_pipe, minus_pipe, star_pipe,
    shl, shr, shl_pipe, amp, pipe, caret, tilde, bang, eq_eq, bang_eq, lt, gt, lt_eq, gt_eq, plus_plus,
    eq, plus_eq, minus_eq, star_eq, slash_eq, percent_eq, plus_percent_eq, minus_percent_eq, star_percent_eq,
    plus_pipe_eq, minus_pipe_eq, star_pipe_eq, shl_eq, shr_eq, shl_pipe_eq, amp_eq, pipe_eq, caret_eq, question, pipe2,
    // 自定义中缀运算符（syntax.md 第 6.4 节，用户 2026-12-14 定）：固定的一组，词法就认，不随声明变
    pipe_gt, lt_pipe, lt_pipe_gt, lt_gt, lt_plus_gt, lt_star_gt, tilde_gt, star_star,
    u_compose, u_otimes, u_oplus, u_odot, u_times, u_cdot, u_cup, u_cap,
    u_in, u_notin, u_subset, u_subseteq, u_supset, u_supseteq, u_approx, u_equiv,
    kw_and, kw_as, kw_break, kw_catch, kw_comptime, kw_const, kw_continue, kw_defer, kw_distinct,
    kw_else, kw_enum, kw_errdefer, kw_error, kw_export, kw_extern, kw_false, kw_fn, kw_for, kw_if, kw_import,
    kw_interface, kw_null, kw_opaque, kw_or, kw_pub, kw_return, kw_self_type, kw_struct, kw_switch,
    kw_threadlocal, kw_true, kw_try, kw_undefined, kw_union, kw_unreachable, kw_var, kw_volatile, kw_while,
    kw_is, // 只在比较位置由解析器识别
};

pub const Token = struct {
    kind: Tok = .eof,
    newline_before: bool = false, // 和前一个记号之间有换行（回调要同行、下一行开头的 ( [ 不接上一行）
    begin: u32 = 0,
    end: u32 = 0,
};

// 一条诊断（词法、语法报的都是错误）：编号（L001、P001……）、字节范围、说法，可能带一个改法
// 别的语言里数字后面的类型后缀（1.5f、10L、10UL）
// u32、_u64、f32 这样的后缀是哪个类型；不是是 null
pub fn type_suffix(after: []const u8) ?[]const u8 {
    var n: usize = 0;
    while (n < after.len and is_ident_char(after[n])) n += 1;
    const tail = after[0..n];
    const t = tail.strip_prefix("_") ?? tail;
    const known = [_][]const u8{
        "u8", "u16", "u32", "u64", "u128", "usize", "i8", "i16", "i32", "i64", "i128", "isize", "f16", "f32", "f64"
    };
    for w in known { if (w == t) return t; }
    return null;
}

// 100ms、2s：这个单位的时长是哪个函数造的；不是是 null
pub fn duration(tail: []const u8) ?[]const u8 {
    return switch (tail) {
        "ns" => "from_ns", "ms" => "from_ms", "s", "sec", "secs" => "from_secs", "min", "mins" => "from_minutes",
        "h", "hr", "hours" => "from_hours",
        else => null
    };
}

const number_suffixes = [_][]const u8{ "f", "F", "l", "L", "u", "U", "ul", "UL", "ll", "LL", "d", "D" };

// ${ok ? 'yes' : 'no'}：冒号在 $"…" 里是格式，照这里的写法写成 if
fn chosen(a: mem.Allocator, code: []const u8) []const u8 {
    const cond = code.split_once(" ? ") ?? return code;
    const sides = cond.tail.split_once(" : ") ?? return code;
    return fmt.alloc_print(a, $"if ({cond.head}) {sides.head} else {sides.tail}");
}

// JS 模板串（反引号里面的）写成 $"…"：${x} 是 {x}，字面的花括号写两个，双引号要转义
// raw：给 $\\ 的一行用（不带引号，字里的引号不用转义）
fn template(a: mem.Allocator, inner: []const u8, raw: bool = false) []const u8 {
    var out = List(u8).init(a);
    if (!raw) out.append_slice("$\"");
    var depth: usize = 0; // 在几层 ${ … } 里
    var from: usize = 0; // 里面的代码从哪起
    var i: usize = 0;
    while (i < inner.len) : (i += 1) {
        const c = inner[i];
        if (depth != 0) { // 里面是代码
            if (c == '{') depth += 1 else if (c == '}') depth -= 1;
            if (depth != 0) continue;
            out.append_slice(chosen(a, inner[from..i]));
            out.push('}');
        } else if (c == '$' and i + 1 < inner.len and inner[i + 1] == '{') {
            depth = 1;
            out.push('{');
            i += 1;
            from = i + 1;
        } else if (c == '\\' and i + 1 < inner.len) {
            if (inner[i + 1] not in .{ '`', '$' }) out.push(c);
            out.push(inner[i + 1]);
            i += 1;
        } else switch (c) {
            '{' => out.append_slice("{{"),
            '}' => out.append_slice("}}"),
            '"' => out.append_slice(if (raw) "\"" else "\\\""),
            else => out.push(c)
        }
    }
    if (!raw) out.push('"');
    return out.to_owned_slice();
}

pub const Diag = struct {
    code: []const u8,
    begin: u32,
    end: u32,
    message: []u8, // 从诊断表的分配器分配
    fix: ?Fix = null,
};

// 改法：标题和一处替换（[begin, end) 换成 text；前端现在的改法都只有一处）
pub const Fix = struct {
    title: []const u8,
    begin: u32,
    end: u32,
    text: []const u8,
    file: []const u8 = "", // 改的不是报错的那个文件（没写依赖的改 package.jsonc）：它的路径，begin、end 是它里面的
    guess: bool = false, // 猜的（漏的括号补在哪）：编辑器里给人挑，basalt fix 要 --guesses 才套
};

// 诊断表：前端各步往里记，deinit 连说法一起放
pub const Diags = struct {
    a: mem.Allocator,
    list: RawList(Diag) = .{},

    @arena // 只有内存：分配器是区的就不必放
    pub fn deinit(self: *Diags) void {
        for d in self.list.items { mem.free(self.a, d.message); }
        self.list.deinit(self.a);
    }

    // 记一条；message 是从 self.a 新分配的，交给它（记不下时也放掉）
    pub fn add(self: *Diags, code: []const u8, begin: u32, end: u32, message: []u8) void {
        self.list.push(self.a, .{ .code, .begin, .end, .message });
    }

    /// 这个文件报得够多了（不是 basalt 源码、括号全乱了）：再读下去只是更多同样的话。词法和语法在这里各问一次、
    /// 是就说一句、不往下读——交来一个几兆的别的文件时，诊断不能有几百万条（2026-12-23：把 .exe 给了 check，内存涨到 29 GB）
    pub fn enough(self: *Diags, code: []const u8, at: u32) bool {
        if (self.list.items.len < most) return false;
        if (self.list.items.len == most)
            self.add(code, at, at, mem.dupe(self.a, u8, "too many errors in this file; not reading the rest of it"));
        return true;
    }

    pub const most = 100;
};

// 切 text；诊断记到 diags；记号归调用方 mem.free
pub fn lex(a: mem.Allocator, text: []const u8, diags: *Diags) []Token {
    var l = Lexer{ .a, .s = text, .diags };
    l.run();
    l.modes.deinit(a);
    return l.out.to_owned_slice(a);
}

// 关键字：文字 → 种类（上下文关键字 scope、test、where、from…… 词法上是 identifier，由语法层按位置认）
pub const Keyword = struct {
    text: []const u8,
    kind: Tok,
};

// 按字节排（keyword_kind 二分找；大写的 Self 排在最前面）
pub const keywords = [_]Keyword{
    .{ .text = "Self", .kind = .kw_self_type },
    .{ .text = "and", .kind = .kw_and },             .{ .text = "as", .kind = .kw_as },
    .{ .text = "break", .kind = .kw_break },         .{ .text = "catch", .kind = .kw_catch },
    .{ .text = "comptime", .kind = .kw_comptime },   .{ .text = "const", .kind = .kw_const },
    .{ .text = "continue", .kind = .kw_continue },   .{ .text = "defer", .kind = .kw_defer },
    .{ .text = "distinct", .kind = .kw_distinct },   .{ .text = "else", .kind = .kw_else },
    .{ .text = "enum", .kind = .kw_enum },           .{ .text = "errdefer", .kind = .kw_errdefer },
    .{ .text = "error", .kind = .kw_error },         .{ .text = "export", .kind = .kw_export },
    .{ .text = "extern", .kind = .kw_extern },       .{ .text = "false", .kind = .kw_false },
    .{ .text = "fn", .kind = .kw_fn },               .{ .text = "for", .kind = .kw_for },
    .{ .text = "if", .kind = .kw_if },               .{ .text = "import", .kind = .kw_import },
    .{ .text = "interface", .kind = .kw_interface },
    .{ .text = "null", .kind = .kw_null },           .{ .text = "opaque", .kind = .kw_opaque },
    .{ .text = "or", .kind = .kw_or },
    .{ .text = "pub", .kind = .kw_pub },             .{ .text = "return", .kind = .kw_return },
    .{ .text = "struct", .kind = .kw_struct },
    .{ .text = "switch", .kind = .kw_switch },       .{ .text = "threadlocal", .kind = .kw_threadlocal },
    .{ .text = "true", .kind = .kw_true },  .{ .text = "try", .kind = .kw_try },
    .{ .text = "undefined", .kind = .kw_undefined }, .{ .text = "union", .kind = .kw_union },
    .{ .text = "unreachable", .kind = .kw_unreachable }, .{ .text = "var", .kind = .kw_var },
    .{ .text = "volatile", .kind = .kw_volatile },   .{ .text = "while", .kind = .kw_while },
};

// 记号的显示文字（报错里用）：如 "("、"identifier"、"fn"
pub fn tok_text(k: Tok) []const u8 {
    for kw in keywords {
        if (kw.kind == k) return kw.text;
    }
    return switch (k) {
        .kw_is => "is",
        .eof => "end of file",
        .invalid => "invalid token",
        .identifier => "identifier",
        .builtin => "builtin",
        .annotation => "annotation",
        .infer => "$name",
        .int_lit => "integer",
        .float_lit => "float",
        .char_lit => "character",
        .string_lit => "string",
        .ml_string_line => "multiline string",
        .istring_begin => "interpolated string",
        .istring_text => "string text",
        .istring_end => "end of string",
        .hole_begin => "'{' in string",
        .hole_end => "'}' in string",
        .format_spec => "format spec",
        .l_paren => "(",
        .r_paren => ")",
        .l_bracket => "[",
        .r_bracket => "]",
        .l_brace => "{",
        .r_brace => "}",
        .comma => ",",
        .semicolon => ";",
        .colon => ":",
        .fat_arrow => "=>",
        .dot => ".",
        .dot2 => "..",
        .dot2_eq => "..=",
        .dot3 => "...",
        .dot_star => ".*",
        .question2 => "??",
        .dot_bang => ".!",
        .plus_plus => "++",
        .pipe_gt => "|>",
        .lt_pipe => "<|",
        .lt_pipe_gt => "<|>",
        .lt_gt => "<>",
        .lt_plus_gt => "<+>",
        .lt_star_gt => "<*>",
        .tilde_gt => "~>",
        .star_star => "**",
        .u_compose => "∘",
        .u_otimes => "⊗",
        .u_oplus => "⊕",
        .u_odot => "⊙",
        .u_times => "×",
        .u_cdot => "⋅",
        .u_cup => "∪",
        .u_cap => "∩",
        .u_in => "∈",
        .u_notin => "∉",
        .u_subset => "⊂",
        .u_subseteq => "⊆",
        .u_supset => "⊃",
        .u_supseteq => "⊇",
        .u_approx => "≈",
        .u_equiv => "≡",
        .question_dot => "?.",
        .dot_brace => ".{",
        .plus => "+",
        .minus => "-",
        .star => "*",
        .slash => "/",
        .percent => "%",
        .plus_percent => "+%",
        .minus_percent => "-%",
        .star_percent => "*%",
        .plus_pipe => "+|",
        .minus_pipe => "-|",
        .star_pipe => "*|",
        .shl => "<<",
        .shr => ">>",
        .shl_pipe => "<<|",
        .amp => "&",
        .pipe => "|",
        .caret => "^",
        .tilde => "~",
        .bang => "!",
        .eq_eq => "==",
        .bang_eq => "!=",
        .lt => "<",
        .gt => ">",
        .lt_eq => "<=",
        .gt_eq => ">=",
        .eq => "=",
        .plus_eq => "+=",
        .minus_eq => "-=",
        .star_eq => "*=",
        .slash_eq => "/=",
        .percent_eq => "%=",
        .plus_percent_eq => "+%=",
        .minus_percent_eq => "-%=",
        .star_percent_eq => "*%=",
        .plus_pipe_eq => "+|=",
        .minus_pipe_eq => "-|=",
        .star_pipe_eq => "*|=",
        .shl_eq => "<<=",
        .shr_eq => ">>=",
        .shl_pipe_eq => "<<|=",
        .amp_eq => "&=",
        .pipe_eq => "|=",
        .caret_eq => "^=",
        .question => "?",
        .pipe2 => "||",
        else => "keyword",
    };
}

// 首字节是 c 的关键字在 keywords[keyword_from[c] .. keyword_from[c + 1]]（表按字节排好，有测试看着）：先按首字节分、
// 再比长度和内容，一个首字节下至多五六个。以前整表二分、每步 memcmp：perf 量过词法里这块最热
const keyword_from = comptime keyword_starts();

fn keyword_starts() [257]u8 {
    var out: [257]u8 = undefined;
    var k: usize = 0;
    for c in [0..257) {
        while (k < keywords.len and (keywords[k].text[0] as usize) < c) k += 1;
        out[c] = k as u8;
    }
    return out;
}

pub fn keyword_kind(word: []const u8) Tok {
    if (word.len == 0) return .identifier;
    const c = word[0] as usize;
    for kw in keywords[keyword_from[c]..keyword_from[c + 1]] {
        if (kw.text.len == word.len and kw.text == word) return kw.kind;
    }
    return .identifier;
}

import std.core.testing;

test "不是源码的文件：开头有 0 字节的只说一句、不切；报够 100 条就不往下读" {
    const a = testing.allocator();
    var diags = Diags{ .a };
    defer diags.deinit();
    const bin = [_]u8{ 'M', 'Z', 0x90, 0, 3, 0, 0, 0, 'c', 'o', 'n', 's', 't' };
    const none = lex(a, bin[0..], &diags);
    defer mem.free(a, none);
    try #expect(none.len == 1 and none[0].kind == .eof and diags.list.items.len == 1);
    try #expect(diags.list.items[0].begin == 3 and diags.list.items[0].message.contains("isn't text"));

    var many = Diags{ .a };
    defer many.deinit();
    var text = RawList(u8){};
    defer text.deinit(a);
    for _ in [0..500) { text.append_slice(a, "const x = @;\n"); }
    const toks = lex(a, text.items, &many);
    defer mem.free(a, toks);
    try #expect(many.list.items.len == Diags.most + 1 and toks[^1].kind == .eof);
    try #expect(many.list.items[^1].message.contains("too many errors"));
    try #expect(toks.len < 500 * 5 / 2); // 后面的没切
}

test "关键字表按字节排好（keyword_kind 按首字节分段找），每个都找得到" {
    for k, i in keywords, [0..) {
        if (i > 0) try #expect(mem.less(keywords[i - 1].text, k.text));
        try #expect(keyword_kind(k.text) == k.kind);
    }
    try #expect(keyword_kind("iff") == .identifier
        and keyword_kind("a") == .identifier
        and keyword_kind("zzz") == .identifier);
}

const Mode = enum(u8) {
    code, // 普通代码
    istring, // $"…" 里的文字
    istring_ml, // $\\ 那一行里的文字
    hole, // 插值的洞里（按代码切，depth 记括号深度）
};

const ModeEntry = struct {
    mode: Mode,
    depth: u32 = 0,
    in_spec: bool = false, // 洞里已经过了 ':'，在格式里（格式里还能有洞：{s:<{w}}）
};

/// text 里从 from 起第一处单独的一个词 name（前后不是名字里的字符）在哪
pub fn find_word(text: []const u8, name: []const u8, from: usize) ?usize {
    if (name.len == 0) return null;
    var at = from;
    while (at + name.len <= text.len) {
        const i = at + (text[at..].index_of(name) ?? return null);
        const before_ok = i == 0 or !is_ident_char(text[i - 1]);
        const after_ok = i + name.len == text.len or !is_ident_char(text[i + name.len]);
        if (before_ok and after_ok) return i;
        at = i + 1;
    }
    return null;
}

pub fn has_word(text: []const u8, name: []const u8) bool {
    return find_word(text, name, 0) != null;
}

fn is_ident_char(c: u8) bool {
    return ascii.is_ident(c);
}

fn is_digit(c: u8, base: u32) bool {
    if (base == 16) return ascii.is_hex(c);
    if (base == 8) return c >= '0' and c <= '7';
    if (base == 2) return c == '0' or c == '1';
    return ascii.is_digit(c);
}

// 一个 UTF-8 码点的字节数；坏的（不完整、过长的编码、代理区、大于 U+10FFFF）是 0
fn utf8_len(s: []const u8) u32 {
    if (s.len != 0 and s[0] < 0x80) return 1; // ASCII：不用解
    const d = decode(s);
    return if (d.ok) d.len as u32 else 0;
}

/// 代码里有制表符时的说法（格式化认这一条：换成空格接着排）
pub const tabs_not_here = "tab characters are only allowed in comments and strings: indent with four spaces ('basalt fmt' changes them all)";

const Lexer = struct {
    a: mem.Allocator,
    s: []const u8,
    diags: *Diags,
    pos: u32 = 0,
    out: RawList(Token) = .{},
    newline_before: bool = false,
    modes: RawList(ModeEntry) = .{},
    skip_from: u32 = 0, // 合并冲突里不要的那一段（||||||| 或者 ======= 起）；0 是没有
    skip_to: u32 = 0, // 到 >>>>>>> 那行后面
    tabs: RawList(u32) = .{}, // 代码里的制表符（注释、字符串里的不算）
    tab_diag: usize = 0, // 说制表符的那条是第几条

    fn run(self: *Lexer) void {
        self.modes.push(self.a, .{ .mode = .code });
        const len = self.s.len as u32;
        // 开头有 0 字节的不是文字（可执行文件、图片）：只说这一句，一个记号也不切
        for ch, i in self.s[0..#min(self.s.len, 8192)], [0..) {
            if (ch != 0) continue;
            self.error_text(
                "L001", i as u32, i as u32 + 1, "this file isn't text (it has a 0 byte); basalt source is UTF-8 text"
            );
            self.newline_before = true;
            self.emit(.eof, len, len);
            return;
        }
        // 整个文件先查一遍 UTF-8
        if (first_invalid(self.s)) |bad| {
            const i = bad as u32;
            self.error_at("L001", i, i + 1, fmt.alloc_print(self.diags.a, $"invalid UTF-8 byte 0x{self.s[i]:X}"));
        }
        if (len >= 3 and self.s[0] == 0xEF and self.s[1] == 0xBB and self.s[2] == 0xBF) self.pos = 3; // BOM
        var gave_up = false;
        while (self.pos < len) {
            if (self.diags.enough("L001", self.pos)) {
                gave_up = true;
                break;
            }
            const before = self.pos;
            const mode = self.top().mode;
            if (mode == .istring or mode == .istring_ml) (self.istring_text(mode == .istring_ml))
            else self.code_token();
            if (self.pos == before and self.top().mode == mode and self.pos < len) {
                self.error_text("L001", self.pos, self.pos + 1, "lexer made no progress"); // 词法器的 bug：保底前进
                self.pos += 1;
            }
        }
        if (self.modes.items.len > 1 and !gave_up) {
            if (self.top().mode == .istring_ml) (self.emit(.istring_end, self.pos, self.pos))
            else self.error_text("L004", self.pos, self.pos, "unterminated interpolated string at end of file");
        }
        self.newline_before = true;
        self.emit(.eof, self.pos, self.pos);
        self.tab_fix();
    }

    // 说制表符的那条挂上改法：头一个到最后一个之间，代码里的制表符各换成四个空格
    fn tab_fix(self: *Lexer) void {
        const at = self.tabs.items;
        if (at.len == 0) return;
        var out = RawList(u8){};
        var from = at[0];
        for t in at {
            out.append_slice(self.a, self.s[from..t]);
            out.append_slice(self.a, "    ");
            from = t + 1;
        }
        self.diags.list.items[self.tab_diag].fix = Fix{
            .title = "write four spaces for each tab", .begin = at[0], .end = from, .text = out.to_owned_slice(self.a)
        };
        self.tabs.deinit(self.a);
    }

    fn top(self: *Lexer) *ModeEntry {
        const ms = self.modes.items;
        return &ms[^1];
    }

    fn len(self: *const Lexer) u32 {
        return self.s.len as u32;
    }

    fn peek(self: *const Lexer, ahead: u32) u8 {
        return if (self.pos + ahead < self.len()) self.s[self.pos + ahead] else 0;
    }

    // 说法是从诊断表的分配器新分配的（交给它）
    fn error_at(self: *Lexer, code: []const u8, begin: u32, end: u32, message: []u8) void {
        self.diags.add(code, begin, end, message);
        return;
    }

    fn error_text(self: *Lexer, code: []const u8, begin: u32, end: u32, message: []const u8) void {
        self.diags.add(code, begin, end, mem.dupe(self.diags.a, u8, message));
        return;
    }

    // 报一条，带一处改法（没有就是 null）。同一个位置的第二条不记，改法跟着记下的那条走
    fn error_fix(self: *Lexer, code: []const u8, begin: u32, end: u32, message: []const u8, fix: ?Fix) void {
        const at = self.diags.list.items.len;
        self.error_text(code, begin, end, message);
        if (self.diags.list.items.len > at) self.diags.list.items[at].fix = fix;
    }

    fn emit(self: *Lexer, kind: Tok, begin: u32, end: u32) void {
        self.out.push(self.a, .{ .kind, .newline_before = self.newline_before, .begin, .end });
        self.newline_before = false;
    }

    fn push_mode(self: *Lexer, m: Mode) void {
        if (self.modes.items.len >= 64) {
            self.error_text("L010", self.pos -| 2, self.pos, "interpolated strings nested too deeply");
            return;
        }
        self.modes.push(self.a, .{ .mode = m });
    }

    fn pop_mode(self: *Lexer) void {
        if (self.modes.items.len > 1) _ = self.modes.pop();
    }

    fn reset_to_code(self: *Lexer) void {
        self.modes.items = self.modes.items[0..1];
    }

    // 转义，pos 指着反斜杠；成功时前进到转义之后
    fn escape(self: *Lexer) bool {
        const start = self.pos;
        const c = self.peek(1);
        switch (c) {
            'n', 'r', 't', '\\', '\'', '"', '0' => {
                self.pos += 2;
                return true;
            },
            'x' => {
                if (is_digit(self.peek(2), 16) and is_digit(self.peek(3), 16)) {
                    self.pos += 4;
                    return true;
                }
                self.error_text("L005", start, start + 2, "\\x needs exactly two hex digits");
                self.pos += 2;
                return false;
            },
            'u' => {
                if (self.peek(2) != '{') {
                    self.error_text("L005", start, start + 2, "\\u needs braces: \\u{1F600}");
                    self.pos += 2;
                    return false;
                }
                var i: u32 = 3;
                var digits: u32 = 0;
                var cp: u32 = 0;
                while (is_digit(self.peek(i), 16)) {
                    const d = self.peek(i);
                    cp = cp *% 16 +% (if (d <= '9') (d - '0') as u32 else ((d | 0x20) - 'a' + 10) as u32);
                    i += 1;
                    digits += 1;
                }
                const closed: u32 = if (self.peek(i) == '}') 1 else 0;
                if (closed == 0 or digits == 0 or digits > 6 or cp > 0x10FFFF or (cp >= 0xD800 and cp < 0xE000)) {
                    self.error_text(
                        "L005", start, self.pos + i + closed,
                        "invalid \\u{...} escape: 1-6 hex digits, a valid code point"
                    );
                    self.pos += i + closed;
                    return false;
                }
                self.pos += i + 1;
                return true;
            },
            else => {
                const shown: u8 = if (c != 0) c else ' ';
                const one = [_]u8{shown};
                self.error_at(
                    "L005", start, start + 2,
                    if (c == '(') mem.dupe(
                        self.diags.a, u8,
                        "a value inside text goes in braces, in a string that starts with '$': '$\"n = {n}\"'"
                    )
                    else if (c == '{' or c == '}') mem.dupe(
                        self.diags.a, u8,
                        "a brace itself is written twice in a string that starts with '$', '{{' and '}}'; in a plain string it's just a brace"
                    )
                    else if (c in .{ 'a', 'b', 'e', 'f', 'v' }) fmt.alloc_print(
                        self.diags.a,
                        $"there's no '\\{one[0..]}': write the byte, '\\x{switch (c) { 'a' => "07", 'b' => "08", 'e' => "1b", 'f' => "0c", else => "0b" }}'"
                    )
                    else fmt.alloc_print(
                        self.diags.a,
                        $"unknown escape sequence '\\{one[0..]}' (they are \\n \\r \\t \\0 \\\\ \\\" \\' \\x1b \\u{{2026}})"
                    )
                );
                self.pos += if (c != 0) 2 else 1;
                return false;
            },
        }
    }

    fn number(self: *Lexer) void {
        const start = self.pos;
        var base: u32 = 10;
        var ok = true;
        const s = self.s;
        const n = self.len();
        if (self.peek(0) == '0' and (self.peek(1) == 'x' or self.peek(1) == 'o' or self.peek(1) == 'b')) {
            base = if (self.peek(1) == 'x') 16 else if (self.peek(1) == 'o') 8 else 2;
            self.pos += 2;
        }
        // 一串数字，_ 只能夹在两个数字中间
        var any = false;
        var last_underscore = false;
        while (self.pos < n) {
            const c = s[self.pos];
            if (c == '_') {
                if (!any or last_underscore) ok = false;
                last_underscore = true;
            } else if (is_digit(c, base)) {
                any = true;
                last_underscore = false;
            } else {
                break;
            }
            self.pos += 1;
        }
        if (!any or last_underscore) ok = false;
        var is_float = false;
        // 小数部分：. 后面紧跟数字才算（1..n 是区间，1.foo 是成员）；t.0.1 是元素的元素（同 Rust），不是 t 的 0.1
        const element = start > 0 and s[start - 1] == '.' and (start == 1 or s[start - 2] != '.');
        if (!element and self.peek(0) == '.' and is_digit(self.peek(1), base) and (base == 10 or base == 16)) {
            is_float = true;
            self.pos += 1;
            last_underscore = false;
            while (self.pos < n and (is_digit(s[self.pos], base) or s[self.pos] == '_')) {
                if (s[self.pos] == '_' and (last_underscore or !is_digit(s[self.pos - 1], base))) ok = false;
                last_underscore = s[self.pos] == '_';
                self.pos += 1;
            }
            if (last_underscore) ok = false;
        }
        // 指数：十进制 e、十六进制 p
        const e = self.peek(0) | 0x20;
        if (!element and ((base == 10 and e == 'e') or (base == 16 and e == 'p'))) {
            const save = self.pos;
            self.pos += 1;
            if (self.peek(0) == '+' or self.peek(0) == '-') self.pos += 1;
            if (is_digit(self.peek(0), 10)) {
                is_float = true;
                while (is_digit(self.peek(0), 10)) self.pos += 1;
            } else if (base == 10) {
                self.pos = save; // 1e 不是数字的一部分，后面报“数字后面紧跟字母”
            } else {
                ok = false;
            }
        }
        if (base != 10 and base != 16 and is_float) ok = false;
        // 数字后面紧跟字母或数字：16px、0b102
        if (self.pos < n and is_ident_char(s[self.pos])) {
            const bad = self.pos;
            while (self.pos < n and is_ident_char(s[self.pos])) self.pos += 1;
            // 1.5f、10L、10u（C、Java 的类型后缀）：说这里不写，带去掉它的改法
            const tail = s[bad..self.pos];
            var suffix = false;
            for w in number_suffixes { suffix = suffix or tail == w; }
            if (suffix) {
                self.error_fix(
                    "L003", bad, self.pos,
                    "a number takes no type suffix: write it bare ('1.5', '10'); its type comes from where it lands, or from 'x as f32'",
                    .{ .title = "remove the suffix", .begin = bad, .end = self.pos, .text = "" }
                );
            } else if (type_suffix(tail)) |ty| { // 0u32、1_000_u64、1.5f32（Rust）
                self.error_fix(
                    "L003", bad, self.pos,
                    "a number takes no type suffix: write '1 as u32', or give the name a type ('var n: u32 = 1')",
                    .{
                        .title = fmt.alloc_print(self.a, $"write ' as {ty}'"), .begin = bad, .end = self.pos,
                        .text = fmt.alloc_print(self.a, $" as {ty}")
                    }
                );
                self.emit(if (ty[0] == 'f' or is_float) .float_lit else .int_lit, start, bad); // 数是对的，后面照常分析
                return;
            } else if (duration(tail)) |own| { // 100ms、2s、5min（C++、Kotlin 的时长）
                const text = fmt.alloc_print(self.a, $".{own}({s[start..bad]})");
                self.error_fix(
                    "L003", start, self.pos,
                    "a number has no unit after it: a length of time is made with '.from_ms(100)', '.from_secs(2)' (a 'time.Duration')",
                    .{ .title = fmt.alloc_print(self.a, $"write '{text}'"), .begin = start, .end = self.pos, .text }
                );
            } else {
                self.error_text(
                    "L003", bad, self.pos,
                    "invalid character in number literal (no unit suffixes like 16px; write 16 or .em(1))"
                );
            }
            self.emit(.invalid, start, self.pos);
            return;
        }
        if (!ok) {
            self.error_text(
                "L003", start, self.pos, "malformed number literal ('_' only between digits, digits after the prefix)"
            );
            self.emit(.invalid, start, self.pos);
            return;
        }
        self.emit(if (is_float) .float_lit else .int_lit, start, self.pos);
    }

    fn char_lit(self: *Lexer) void {
        const start = self.pos;
        self.pos += 1;
        var count: u32 = 0;
        var ok = true;
        while (self.pos < self.len() and self.s[self.pos] != '\'' and self.s[self.pos] != '\n') {
            if (self.s[self.pos] == '\\') {
                if (!(self.escape())) ok = false;
            } else {
                const n = utf8_len(self.s[self.pos..]);
                self.pos += if (n != 0) n else 1;
            }
            count += 1;
        }
        if (self.peek(0) != '\'') {
            self.error_text("L004", start, self.pos, "unterminated character literal");
            self.emit(.invalid, start, self.pos);
            return;
        }
        self.pos += 1;
        if (count != 1) { // 'hello'：当文字，后面照常分析
            const inner = self.s[start + 1 .. self.pos - 1];
            const text = inner.replace(self.diags.a, "\\'", "'").replace(self.diags.a, "\"", "\\\"");
            self.error_fix(
                "L004", start, self.pos, "a character literal holds exactly one code point; use \"...\" for strings", .{
                    .title = "write it with double quotes", .begin = start, .end = self.pos,
                    .text = fmt.alloc_print(self.diags.a, $"\"{text}\"")
                }
            );
            self.emit(if (ok and !inner.contains("\"")) .string_lit else .invalid, start, self.pos);
            return;
        }
        self.emit(if (ok) .char_lit else .invalid, start, self.pos);
    }

    fn string_lit(self: *Lexer) void {
        const start = self.pos;
        if (self.s[start..].starts_with("\"\"\"")) return self.text_block(.plain);
        self.pos += 1;
        var ok = true;
        while (self.pos < self.len() and self.s[self.pos] != '"' and self.s[self.pos] != '\n') {
            if (self.s[self.pos] == '\\') {
                if (!(self.escape())) ok = false;
            } else {
                self.pos += 1;
            }
        }
        if (self.peek(0) != '"') {
            self.error_text(
                "L004", start, self.pos,
                "unterminated string literal (it can't span lines: text over several lines has '\\\\' in front of each one, no quotes)"
            );
            self.emit(.invalid, start, self.pos);
            return;
        }
        self.pos += 1;
        self.emit(if (ok) .string_lit else .invalid, start, self.pos);
    }

    const Block = enum { plain, holes, js }; // """（Python、Swift、Kotlin、Java）、$"""（C#，里面的 {x} 是洞）、`…`（JS，洞是 ${x}）

    // 别处的多行文本：这里一行一个 \\，有洞的行是 $\\。改法照那几种语言去掉公共的缩进（JS 的不去）；
    // 里面有反斜杠的是猜的（\\ 后面的照原样，不认转义）
    fn text_block(self: *Lexer, kind: Block) void {
        const start = self.pos;
        const open: usize = switch (kind) { .plain => 3, .holes => 4, .js => 1 };
        const close: []const u8 = if (kind == .js) "`" else "\"\"\"";
        const rest = self.s[start + open ..];
        const inside = if (rest.index_of(close)) |n| rest[0..n] else rest;
        self.pos = #min(start as usize + open + close.len + inside.len, self.s.len) as u32;
        const line = if (self.s[0..start].last_index_of("\n")) |i| i + 1 else 0;
        var pad: usize = 0;
        while (line + pad < start and self.s[line + pad] == ' ') pad += 1;
        const body = if (kind == .js) inside else inside.strip_prefix("\r\n") ?? inside.strip_prefix("\n") ?? inside;
        var common: usize = if (kind == .js) 0 else 1000;
        var lines = body.lines();
        while (lines.next()) |x| if (x.trim().len != 0) {
            common = #min(common, x.len - x.trim_start().len);
        };
        var out = List(u8).init(self.a);
        lines = body.lines();
        var blank: usize = 0; // 收尾的引号前面只有空白的那一行不算
        while (lines.next()) |x| {
            if (x.trim().len == 0) {
                blank += 1;
                continue;
            }
            for i in [0 .. blank + 1) {
                out.push('\n');
                for _ in [0 .. pad + 4) { out.push(' '); }
                const text = if (i == blank) x[common..].trim_end() else "";
                const holes = kind != .plain and text.contains(if (kind == .js) "${" else "{");
                out.append_slice(if (holes) "$\\\\" else "\\\\");
                out.append_slice(if (holes and kind == .js) template(self.a, text, true) else text);
            }
            blank = 0;
        }
        out.push('\n');
        for _ in [0..pad) { out.push(' '); }
        self.error_fix(
            "L004", start, start + open as u32,
            "text over several lines is written with '\\\\' in front of each one (no quotes), '$\\\\' on a line with a {value} in it",
            .{
                .title = "write each line with '\\\\'", .begin = start, .end = self.pos, .text = out.to_owned_slice(),
                .guess = inside.index_of("\\") != null
            }
        );
        self.emit(.invalid, start, self.pos);
    }

    // 插值字符串里的一段文字，直到引号、洞、换行（单行的到行尾是错误，多行的到行尾就结束）
    fn istring_text(self: *Lexer, multiline: bool) void {
        const start = self.pos;
        while (true) {
            const c = self.peek(0);
            if (self.pos >= self.len() or c == '\n' or (c == '\r' and self.peek(1) == '\n')) {
                if (self.pos > start) (self.emit(.istring_text, start, self.pos));
                if (!multiline) (self.error_text(
                    "L004", start, self.pos,
                    "unterminated interpolated string (it can't span lines: text over several lines has '$\\\\' in front of each one, no quotes)"
                ));
                self.emit(.istring_end, self.pos, self.pos);
                self.pop_mode();
                return;
            }
            if (c == '"' and !multiline) {
                if (self.pos > start) (self.emit(.istring_text, start, self.pos));
                self.emit(.istring_end, self.pos, self.pos + 1);
                self.pos += 1;
                self.pop_mode();
                return;
            }
            if (c == '\\' and !multiline) {
                _ = self.escape();
                continue;
            }
            if (c == '{' or c == '}') {
                if (self.peek(1) == c) { // {{ }}：字面的花括号
                    self.pos += 2;
                    continue;
                }
                if (c == '}') {
                    self.error_text(
                        "L006", self.pos, self.pos + 1,
                        "unmatched '}' in interpolated string; write '}}' for a literal brace"
                    );
                    self.pos += 1;
                    continue;
                }
                if (self.pos > start) (self.emit(.istring_text, start, self.pos));
                self.emit(.hole_begin, self.pos, self.pos + 1);
                self.pos += 1;
                self.push_mode(.hole);
                return;
            }
            const n = utf8_len(self.s[self.pos..]);
            self.pos += if (n != 0) n else 1;
        }
    }

    fn identifier(self: *Lexer) void {
        const start = self.pos;
        while (self.pos < self.len() and is_ident_char(self.s[self.pos])) self.pos += 1;
        var kind = keyword_kind(self.s[start..self.pos]);
        // x.error、.{ .error = … }、.null：紧跟在点后面的只能是名字，关键字也当名字
        if (kind != .identifier and kind != .kw_self_type and self.out.items.len != 0) {
            const last = &self.out.items[^1];
            if (last.end == start and (last.kind == .dot or last.kind == .question_dot)) kind = .identifier;
        }
        self.emit(kind, start, self.pos);
    }

    // 带前缀的名字 @x、#x、$x：前缀后面必须紧跟名字
    fn prefixed(self: *Lexer, kind: Tok, prefix: u8) void {
        const start = self.pos;
        self.pos += 1;
        if (prefix == '#' and self.peek(0) == '[') { // #[derive(Debug)]（Rust）：不要
            const line = self.s[self.pos..self.s.line_end(self.pos)];
            var depth: i32 = 0;
            var n: u32 = 0; // 到配上的 ] 为止
            for ch in line {
                n += 1;
                if (ch == '[') depth += 1 else if (ch == ']') depth -= 1;
                if (depth == 0) break;
            }
            if (depth == 0) {
                self.pos += n;
                self.error_fix(
                    "L002", start, self.pos,
                    "there's no '#[…]' here: values print, compare and copy without being told to; what there is goes in front as '@name'",
                    .{ .title = "remove it", .begin = start, .end = self.pos, .text = "" }
                );
                return;
            }
        }
        if (prefix == '@' and self.peek(0) == '"') return self.at_quoted(start);
        if (!ascii.is_ident_start(self.peek(0))) {
            const p = [_]u8{prefix};
            self.error_at(
                "L002", start, start + 1,
                if (prefix == '$' and ascii.is_digit(self.peek(0))) // $0、$1（Swift 的闭包）
                    mem.dupe(self.diags.a, u8, "a lambda names its parameters: '|x| => x + 1'")
                else fmt.alloc_print(self.diags.a, $"'{p[0..]}' must be followed directly by a name")
            );
            self.emit(.invalid, start, self.pos);
            return;
        }
        while (self.pos < self.len() and is_ident_char(self.s[self.pos])) self.pos += 1;
        self.emit(kind, start, self.pos);
    }

    // @"error"（Zig 的名字）、@"C:\dir"（C# 的字符串）：说这里怎么写，当成写对了接着往下
    fn at_quoted(self: *Lexer, start: u32) void {
        const line = self.s[self.pos + 1 .. self.s.line_end(self.pos)];
        const n = line.index_of_byte('"') ?? {
            self.error_text("L002", start, start + 1, "'@' must be followed directly by a name");
            return self.emit(.invalid, start, self.pos);
        };
        const inner = line[0..n];
        self.pos += n as u32 + 2;
        const last = self.out.last();
        const dotted = last != null and last.end == start and last.kind == .dot;
        if (!dotted and (n == 0 or inner.contains("\\") or inner.contains(" "))) {
            self.error_text(
                "L002", start, self.pos,
                "a string has no '@' in front: a backslash in it is written twice ('\\\\'), a line taken as it is starts with '\\\\'"
            );
            return self.emit(.string_lit, start + 1, self.pos);
        }
        const word = keyword_kind(inner) != .identifier;
        const bare = dotted or !word;
        self.error_fix(
            "L002", start, self.pos,
            if (dotted) "a name isn't quoted with '@\"…\"' here: after a '.' a keyword is an ordinary name, '.error'"
            else "a name isn't quoted with '@\"…\"' here: a keyword used as a name goes in backticks, '`error`'",
            .{
                .title = "write the name the basalt way", .begin = start, .end = self.pos,
                .text = if (bare) mem.dupe(self.diags.a, u8, inner) else fmt.alloc_print(self.diags.a, $"`{inner}`")
            }
        );
        self.emit(.identifier, start + 2, self.pos - 1);
    }

    // 这一行在当前位置之前只有空白
    fn line_starts_here(self: *const Lexer) bool {
        var i = self.pos;
        while (i > 0 and (self.s[i - 1] == ' ' or self.s[i - 1] == '\t')) i -= 1;
        return i == 0 or self.s[i - 1] == '\n';
    }

    // /* … */（C 的块注释）：报一条，整段当注释跳过
    fn c_comment(self: *Lexer) void {
        const start = self.pos;
        const close = self.s[start + 2 ..].index_of("*/");
        const end: u32 = if (close) |k| start + 2 + k as u32 + 2 else self.len() as u32;
        self.error_fix(
            "L002", start, start + 2,
            "a comment starts with '//' and runs to the end of the line (a block of them: a line with only '//*', the text, then a line with only '*//')",
            if (close != null) self.as_line_comments(start, end) else null
        );
        self.pos = end;
    }

    // 块注释 [start, end) 换成一行行的 // …（/** … */ 换成 ///）。后面还跟着代码的、注释前面有代码又跨了行的不给
    fn as_line_comments(self: *Lexer, start: u32, end: u32) ?Fix {
        const saved = self.pos;
        self.pos = start;
        const alone = self.line_starts_here();
        self.pos = saved;
        if (self.s[end..self.s.line_end(end)].trim().len != 0) return null;
        const inner = self.s[start + 2 .. end - 2];
        if (!alone and inner.index_of_byte('\n') != null) return null;
        var bol = start;
        while (bol > 0 and self.s[bol - 1] != '\n') bol -= 1;
        const indent = if (alone) self.s[bol..start] else "";
        const mark = if (alone and inner.starts_with("*")) "///" else "//"; // /** … */ 是文档注释
        var text: []const u8 = "";
        var from: usize = 0;
        var first = true;
        while (from <= inner.len) {
            const k = inner[from..].index_of_byte('\n') ?? inner.len - from;
            var line = inner[from .. from + k].trim();
            from += k + 1;
            if (line.starts_with("*")) line = line[1..].trim(); // 每行开头的 *
            if (line.len == 0 and (first or from > inner.len)) continue; // 头尾的空行
            const lead = if (first) "" else fmt.alloc_print(self.diags.a, $"\n{indent}");
            text = if (line.len == 0) fmt.alloc_print(self.diags.a, $"{text}{lead}{mark}")
                else fmt.alloc_print(self.diags.a, $"{text}{lead}{mark} {line}");
            first = false;
        }
        if (first) text = mark;
        return .{ .title = "write it with '//'", .begin = start, .end, .text };
    }

    // 跳过空白和注释。洞里遇到换行是错误（洞不能跨行）
    fn skip_trivia(self: *Lexer, in_hole: bool) void {
        while (self.pos < self.len()) {
            const c = self.s[self.pos];
            if (c == ' ') {
                self.pos += 1;
            } else if (c == '\n' or (c == '\r' and self.peek(1) == '\n')) {
                if (in_hole) {
                    self.error_text(
                        "L006", self.pos, self.pos, "unterminated '{' in interpolated string (holes cannot span lines)"
                    );
                    self.reset_to_code();
                    return;
                }
                self.pos += if (c == '\r') 2 else 1;
                self.newline_before = true;
            } else if (c == '\r') {
                self.error_text("L001", self.pos, self.pos + 1, "lone carriage return; use LF or CRLF line endings");
                self.pos += 1;
            } else if (c == '\t') { // 一个文件只说一次，改法一次换掉全部（tab_fix）
                if (self.tabs.items.len == 0) {
                    self.tab_diag = self.diags.list.items.len;
                    self.error_text("L001", self.pos, self.pos + 1, tabs_not_here);
                }
                self.tabs.push(self.a, self.pos);
                self.pos += 1;
            } else if (c == '/' and self.peek(1) == '/') {
                // 注释不出记号。单独一行的 //* 开一个块注释，到配对的单独一行的 *// 为止（能嵌套）；别的 // 到行尾
                const start = self.pos;
                var bol = start;
                while (bol > 0 and self.s[bol - 1] != '\n') bol -= 1;
                if (run_on_block(self.s, start)) |end| { // //* 说明 … *//：开头、收尾那一行带着字
                    const text = self.s[start + 3 .. end - 3].trim();
                    self.error_fix(
                        "L011", start, start + 3,
                        "a block comment opens with '//*' and closes with '*//', each alone on its line",
                        .{
                            .title = "put them on their own lines", .begin = start, .end,
                            .text = fmt.alloc_print(self.a, $"//*\n{text}\n*//")
                        }
                    );
                    self.pos = end;
                    continue;
                }
                if (block_mark(self.s, bol) == .open) {
                    const end = block_comment_end(self.s, bol);
                    if (end == null)
                        (self.error_text(
                            "L011", start, start + 3,
                            "unterminated block comment: '//*' without a matching '*//' line (block comments nest)"
                        ));
                    self.pos = end ?? self.len();
                    if (in_hole) {
                        self.error_text(
                            "L006", start, start + 3,
                            "unterminated '{' in interpolated string (holes cannot span lines)"
                        );
                        self.reset_to_code();
                        return;
                    }
                    self.newline_before = true;
                } else { // 到行尾（按向量找换行）
                    self.pos = self.s.line_end(self.pos) as u32;
                }
            } else if (c == '/' and self.peek(1) == '*' and !in_hole) {
                self.c_comment();
            } else if (c == '#'
                    and (self.peek(1) == ' ' or self.peek(1) == '!')
                    and !in_hole
                    and self.line_starts_here()) {
                // # 注释（Python、shell）：报一条，这一行当注释跳过
                self.error_fix(
                    "L002", self.pos, self.pos + 1,
                    "a comment starts with '//' here ('#' marks a builtin, as in '#size_of(T)')",
                    if (self.peek(1) == ' ') .{
                        .title = "write '//'",
                        .begin = self.pos,
                        .end = self.pos + 1,
                        .text = "//"
                    }
                        else null
                );
                self.pos = self.s.line_end(self.pos) as u32;
            } else {
                return;
            }
        }
    }

    // 运算符和标点，按最长匹配；不是运算符是 null
    fn op(self: *const Lexer) ?Op {
        const c1 = self.peek(1);
        const c2 = self.peek(2);
        const c3 = self.peek(3);
        return switch (self.peek(0)) {
            '(' => Op.of(1, .l_paren),
            ')' => Op.of(1, .r_paren),
            '[' => Op.of(1, .l_bracket),
            ']' => Op.of(1, .r_bracket),
            '{' => Op.of(1, .l_brace),
            '}' => Op.of(1, .r_brace),
            ',' => Op.of(1, .comma),
            ';' => Op.of(1, .semicolon),
            ':' => Op.of(1, .colon),
            '~' => if (c1 == '>') Op.of(2, .tilde_gt) else Op.of(1, .tilde),
            '.' => if (c1 == '.' and c2 == '.') Op.of(3, .dot3)
                else if (c1 == '.' and c2 == '=') Op.of(3, .dot2_eq)
                else if (c1 == '.') Op.of(2, .dot2)
                else if (c1 == '*') Op.of(2, .dot_star)
                else if (c1 == '!') Op.of(2, .dot_bang)
                else if (c1 == '{') Op.of(2, .dot_brace)
                else Op.of(1, .dot),
            '?' => if (c1 == '.' and c2 != '.' and c2 != '{') Op.of(2, .question_dot) // ?.{ A, B }：可选的元组类型
                else if (c1 == '?') Op.of(2, .question2)
                else Op.of(1, .question), // ??：没有值时（表达式里）、两层可空（类型里）
            '=' => if (c1 == '=') Op.of(2, .eq_eq) else if (c1 == '>') Op.of(2, .fat_arrow) else Op.of(1, .eq),
            '!' => if (c1 == '=') Op.of(2, .bang_eq) else Op.of(1, .bang),
            '<' => if (c1 == '<' and c2 == '|' and c3 == '=') Op.of(4, .shl_pipe_eq)
                else if (c1 == '<' and c2 == '|') Op.of(3, .shl_pipe)
                else if (c1 == '<' and c2 == '=') Op.of(3, .shl_eq)
                else if (c1 == '<') Op.of(2, .shl)
                else if (c1 == '=') Op.of(2, .lt_eq)
                else if (c1 == '|' and c2 == '>') Op.of(3, .lt_pipe_gt)
                else if (c1 == '|') Op.of(2, .lt_pipe)
                else if (c1 == '>') Op.of(2, .lt_gt)
                else if (c1 == '+' and c2 == '>') Op.of(3, .lt_plus_gt)
                else if (c1 == '*' and c2 == '>') Op.of(3, .lt_star_gt)
                else Op.of(1, .lt),
            '>' => if (c1 == '>' and c2 == '=') Op.of(3, .shr_eq)
                else if (c1 == '>') Op.of(2, .shr)
                else if (c1 == '=') Op.of(2, .gt_eq)
                else Op.of(1, .gt),
            '+' => if (c1 == '+') Op.of(2, .plus_plus)
                else arith(c1, c2, .plus, .plus_percent, .plus_pipe, .plus_eq, .plus_percent_eq, .plus_pipe_eq),
            '-' => arith(c1, c2, .minus, .minus_percent, .minus_pipe, .minus_eq, .minus_percent_eq, .minus_pipe_eq),
            '*' => if (c1 == '*') Op.of(2, .star_star)
                else arith(c1, c2, .star, .star_percent, .star_pipe, .star_eq, .star_percent_eq, .star_pipe_eq), // **：幂；类型里的 **T 解析时拆成两层
            '/' => if (c1 == '=') Op.of(2, .slash_eq) else Op.of(1, .slash),
            '%' => if (c1 == '=') Op.of(2, .percent_eq) else Op.of(1, .percent),
            '&' => if (c1 == '=') Op.of(2, .amp_eq) else Op.of(1, .amp),
            '|' => if (c1 == '=' and c2 != '>') Op.of(2, .pipe_eq)
                else if (c1 == '|') Op.of(2, .pipe2)
                else if (c1 == '>') Op.of(2, .pipe_gt)
                else Op.of(1, .pipe),
            '^' => if (c1 == '=') Op.of(2, .caret_eq) else Op.of(1, .caret),
            else => self.unicode_op(),
        };
    }

    // 数学符号的中缀运算符（syntax.md 第 6.4 节）：按码点认；别的非 ASCII 字符照旧报 L001（标识符只认 ASCII，不会和它们混）
    fn unicode_op(self: *const Lexer) ?Op {
        if (self.peek(0) < 0x80) return null;
        const d = decode(self.s[self.pos..]);
        if (!d.ok) return null;
        const k: Tok = switch (d.cp) {
            0x2218 => .u_compose,
            0x2297 => .u_otimes,
            0x2295 => .u_oplus,
            0x2299 => .u_odot,
            0x00D7 => .u_times,
            0x22C5 => .u_cdot,
            0x222A => .u_cup,
            0x2229 => .u_cap,
            0x2208 => .u_in,
            0x2209 => .u_notin,
            0x2282 => .u_subset,
            0x2286 => .u_subseteq,
            0x2283 => .u_supset,
            0x2287 => .u_supseteq,
            0x2248 => .u_approx,
            0x2261 => .u_equiv,
            else => return null,
        };
        return Op.of(d.len as u32, k);
    }

    // 代码里（含洞里）的一个记号
    // 行首的 <<<<<<<、后面配得上 ======= 和 >>>>>>>：git 留下的没解决的合并冲突。只说这一句，照这边的（上面那一半）接着切，
    // 原来那份（diff3 的 |||||||）和那边的都跳过——不然两边的代码搅在一起，一处冲突报出七八条不相干的错
    fn conflict(self: *Lexer) bool {
        const at = self.pos;
        if (!self.marker(at, "<<<<<<<")) return false;
        const mid = self.marker_after(at, "=======") ?? return false;
        const end = self.marker_after(mid, ">>>>>>>") ?? return false;
        const base = self.marker_after(at, "|||||||") ?? mid;
        const line = self.line_end(at);
        self.error_text(
            "L012", at, line,
            "a merge conflict that isn't settled: keep one of the two sides and delete the lines with <<<<<<<, ======= and >>>>>>>"
        );
        self.pos = line;
        self.skip_from = #min(base, mid);
        self.skip_to = self.line_end(end);
        return true;
    }

    // at 是行首、那里写着这个标记（后面是空格，或者这一行就到头了）
    fn marker(self: *const Lexer, at: u32, mark: []const u8) bool {
        if ((at != 0 and self.s[at - 1] != '\n') or !self.s[at..].starts_with(mark)) return false;
        const next = at + mark.len as u32;
        return next >= self.len() or self.s[next] in .{ ' ', '\r', '\n' };
    }

    // at 那行后面头一个这种标记的开头
    fn marker_after(self: *const Lexer, at: u32, mark: []const u8) ?u32 {
        var i = self.line_end(at);
        while (i < self.len()) {
            i += 1;
            if (i < self.len() and self.marker(i, mark)) return i;
            i = self.line_end(i);
        }
        return null;
    }

    // at 所在行的换行符在哪（没有就是末尾）
    fn line_end(self: *const Lexer, at: u32) u32 {
        const rest = self.s[at..];
        return if (rest.index_of_byte('\n')) |n| at + n as u32 else self.len();
    }

    // 格式的一段文字，到洞结束或者格式里的洞（{s:<{w}}）为止；first：紧跟着 ':' 的
    fn format_spec(self: *Lexer, first: bool) void {
        const start = self.pos;
        while (self.pos < self.len()) : (self.pos += 1) {
            const c = self.s[self.pos];
            if (c == '}' or c == '\n') break;
            if (c == '{' and !(first and self.pos == start and self.peek(1) in .{ '<', '>', '^' })) { // {s:{<9} 拿 '{' 当填的
                if (self.pos > start) self.emit(.format_spec, start, self.pos);
                self.emit(.hole_begin, self.pos, self.pos + 1);
                self.pos += 1;
                self.push_mode(.hole);
                return;
            }
        }
        if (first or self.pos > start) self.emit(.format_spec, start, self.pos);
        self.top().in_spec = false;
    }

    fn code_token(self: *Lexer) void {
        const in_hole = self.top().mode == .hole;
        if (in_hole and self.top().in_spec) { // 格式里的洞刚结束：后面还有就接着切，紧跟着 '}' 的往下走
            const before = self.pos;
            self.format_spec(false);
            if (self.pos != before) return;
        }
        self.skip_trivia(in_hole);
        if (self.pos >= self.len()) return;
        if (in_hole and self.top().mode != .hole) return; // 洞没配上，已经回到代码
        if (self.skip_from != 0 and self.pos >= self.skip_from) {
            self.pos = #max(self.pos, self.skip_to);
            self.skip_from = 0;
            self.newline_before = true;
            return;
        }
        const start = self.pos;
        const c = self.s[self.pos];
        if (c == '<' and !in_hole and self.conflict()) return;
        if (in_hole) {
            const t = self.top();
            if (c == '}' and t.depth == 0) {
                self.emit(.hole_end, start, start + 1);
                self.pos += 1;
                self.pop_mode();
                return;
            }
            if (c == ':' and t.depth == 0) { // 格式：到洞结束都原样交给格式化
                self.pos += 1;
                t.in_spec = true;
                return self.format_spec(true);
            }
            if (c == '(' or c == '[' or c == '{' or (c == '.' and self.peek(1) == '{')) {
                t.depth += 1; // .{ 是一个记号（结构体字面量），也开一层
            } else if ((c == ')' or c == ']' or c == '}') and t.depth > 0) {
                t.depth -= 1;
            }
        }
        if (ascii.is_ident_start(c)) { self.identifier(); return; }
        if (c >= '0' and c <= '9') { self.number(); return; }
        if (c == '"') { self.string_lit(); return; }
        if (c == '\'') { self.char_lit(); return; }
        if (c == '@') { self.prefixed(.annotation, '@'); return; }
        if (c == '#') { self.prefixed(.builtin, '#'); return; }
        if (c == '$') {
            if (self.s[start + 1 ..].starts_with("\"\"\"")) return self.text_block(.holes);
            if (self.peek(1) == '"') {
                self.emit(.istring_begin, start, start + 2);
                self.pos += 2;
                self.push_mode(.istring);
                return;
            }
            if (self.peek(1) == '\\' and self.peek(2) == '\\') {
                self.emit(.istring_begin, start, start + 3);
                self.pos += 3;
                self.push_mode(.istring_ml);
                return;
            }
            self.prefixed(.infer, '$');
            return;
        }
        if (c == '\\' and self.peek(1) == '\\') {
            self.pos = self.s.line_end(self.pos) as u32;
            const end = if (self.pos > start and self.s[self.pos - 1] == '\r') self.pos - 1 else self.pos;
            self.emit(.ml_string_line, start, end);
            return;
        }
        if (c == '`') {
            self.pos += 1;
            while (self.pos < self.len() and self.s[self.pos] != '`' and self.s[self.pos] != '\n') self.pos += 1;
            if (self.peek(0) == '\n' and self.s[self.pos..].index_of("`") != null) { // 占几行的 `…`：JS 的模板串
                self.pos = start;
                return self.text_block(.js);
            }
            if (self.peek(0) != '`' or self.pos == start + 1) {
                self.error_text("L002", start, self.pos, "unterminated or empty `quoted` identifier");
                self.emit(.invalid, start, self.pos);
                return;
            }
            self.pos += 1;
            // `x ${s}`（JS 的模板串）：这里是 $"x {s}"；反引号只用来给名字加引号
            const inner = self.s[start + 1 .. self.pos - 1];
            if (inner.index_of("${") != null) {
                const fix = Fix{
                    .title = "write it as $\"…\"", .begin = start, .end = self.pos,
                    .text = template(self.diags.a, inner)
                };
                self.error_fix(
                    "L002", start, self.pos,
                    "text with values in it is written with '$' and double quotes: '$\"x = {x}\"' (backticks only quote a name)",
                    fix
                );
                self.emit(.invalid, start, self.pos);
                return;
            }
            self.emit(.identifier, start, self.pos);
            return;
        }
        if (self.op()) |o| {
            self.pos += o.len;
            self.emit(o.kind, start, self.pos);
            return;
        }
        // $"{ages.get(\"ada\")}"：洞里是普通的代码，引号照写。整段文字合成一条，两个反斜杠一起去掉
        if (c == '\\' and self.peek(1) == '"' and in_hole) {
            const line = self.s[start + 2 .. self.s.line_end(start)];
            const inner = line[0 .. line.index_of("\\\"") ?? 0];
            const end = if (inner.len != 0) start + 4 + (inner.len as u32) else start + 2;
            self.error_fix(
                "L001", start, end,
                "a quote inside '{…}' is written plainly, without the '\\': the hole is ordinary code",
                .{
                    .title = "remove the '\\'", .begin = start, .end,
                    .text = if (inner.len != 0) fmt.alloc_print(self.diags.a, $"\"{inner}\"") else "\""
                }
            );
            self.pos = end;
            self.emit(.invalid, start, end);
            return;
        }
        // 别的字符：多半是全角标点或者写在代码里的中文；连着的非 ASCII 字符合成一条错误
        const n = utf8_len(self.s[self.pos..]);
        if (n > 1) {
            const first = decode(self.s[self.pos..]).cp;
            var end = start + n;
            while (end < self.len() and self.s[end] >= 0x80) {
                const m = utf8_len(self.s[end..]);
                if (m == 0) break;
                end += m;
            }
            self.error_at(
                "L001", start, end,
                fmt.alloc_print(
                    self.diags.a,
                    $"unexpected character U+{first:04X} '{self.s[start..end]}' (identifiers are ASCII; Chinese goes in comments and strings, a name given from outside, a CSV column or a JSON key, between backticks: '`{self.s[start..end]}`')"
                )
            );
            self.pos = end;
            self.emit(.invalid, start, end);
            return;
        }
        const shown = [_]u8{if (c >= 0x20 and c < 0x7F) c else '?'};
        self.error_at("L001", start, start + 1, fmt.alloc_print(self.diags.a, $"unexpected character '{shown[0..]}'"));
        self.pos += if (n != 0) n else 1;
        self.emit(.invalid, start, self.pos);
    }
};

const Op = struct {
    len: u32,
    kind: Tok,

    fn of(n: u32, k: Tok) Op {
        return .{ .len = n, .kind = k };
    }
};

// + - * 这一组：x、x%、x|、x=、x%=、x|=
fn arith(c1: u8, c2: u8, one: Tok, wrap: Tok, sat: Tok, assign: Tok, wrap_assign: Tok, sat_assign: Tok) Op {
    if (c1 == '%' and c2 == '=') return Op.of(3, wrap_assign);
    if (c1 == '|' and c2 == '=') return Op.of(3, sat_assign);
    if (c1 == '%') return Op.of(2, wrap);
    if (c1 == '|') return Op.of(2, sat);
    if (c1 == '=') return Op.of(2, assign);
    return Op.of(1, one);
}

// 注释（syntax.md 第 1 节）：块注释是单独一行的 //* 到单独一行的 *//（前后只有空白），能嵌套
pub const BlockMark = enum { none, open, close };

// text 里从 line_begin 起那一行是不是块注释的开头 / 结尾那一行
pub fn block_mark(text: []const u8, line_begin: u32) BlockMark {
    var e = text.line_end(line_begin) as u32;
    var b = line_begin;
    while (b < e and (text[b] == ' ' or text[b] == '\t' or text[b] == '\r')) b += 1;
    while (e > b and (text[e - 1] == ' ' or text[e - 1] == '\t' or text[e - 1] == '\r')) e -= 1;
    const t = text[b..e];
    return if (t == "//*") .open else if (t == "*//") .close else .none;
}

// at 是 //*、后面跟着字，下一行又不是注释，再往后有 *//：是想写一段块注释、没让两头各占一行。给 *// 后面的位置；不是的给 null
fn run_on_block(s: []const u8, at: u32) ?u32 {
    if (!s[at..].starts_with("//* ")) return null;
    const first = s.line_end(at);
    if (first >= s.len or s[at..first].contains("*//")) return null; // 一行里就收了的是普通的行注释
    const next = s[first + 1 .. s.line_end(first + 1)].trim();
    if (next.len == 0 or next.starts_with("//")) return null;
    const rest = s[first..];
    const end = rest.index_of("*//") ?? return null;
    if (rest.index_of("//*")) |open| { if (open < end) return null; }
    return (first + end + 3) as u32;
}

// 开头那一行从 open_line 起：配对的 *// 那一行里 *// 后面的位置；没关上是 null
pub fn block_comment_end(text: []const u8, open_line: u32) ?u32 {
    var depth: u32 = 0;
    var ls = open_line;
    while (ls < text.len) {
        const le = text.line_end(ls) as u32;
        const m = block_mark(text, ls);
        if (m == .open) {
            depth += 1;
        } else if (m == .close) {
            depth -= 1;
            if (depth == 0) {
                var k = ls;
                while (!(text[k] == '*' and text[k + 1] == '/' and text[k + 2] == '/')) k += 1;
                return k + 3;
            }
        }
        ls = le + 1;
    }
    return null;
}

// ---------------------------------------------------------------- 测试

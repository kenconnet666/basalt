//*
语法：记号 → 语法树（ast.bsl）。
递归下降，表达式按优先级爬升；出错时报 P001、跳到这条语句 / 这个声明的结尾接着分析；别的语言里有、basalt 里没有的写法
认出来、出 Unsupported 节点（语义层报 S005）。

树和字符串都从给的分配器分配（用 Arena，整块扔）；分配失败直接停（编译器的前端没有能接着做的办法）。

    var arena = mem.Arena.init(a);
    var diags = lexer.Diags{ .a = a };
    const m = parser.parse(arena.allocator(), text, &diags);
    // 使用 m 和诊断
    diags.deinit();
    arena.deinit();
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList};
import .balance;
import .zig;
import .lexer.{Tok, Token, Diags, Fix, tok_text};
import .ast.{
    Span, Node, Data, Module, Attr, IStringPart, InitItem, PatField, Capture, LambdaParam, Prong,
    FieldDecl, Param, WhereItem, NameSpan, VarDecl, FnDecl, TestDecl, Import, While, For, ContainerKind,
};
import .lexer;
import .ast;

// 类型和无括号的条件之后，左花括号属于语句体。
const no_init: u32 = 1;
// 和 no_init 一起给（for 的头）：不会是循环体的字面量还是接——写明类型的数组（同 Go 的 range []int{ … }）、T{ .名字 = … }、T{}
const array_init: u32 = 2;
// 和 array_init 一起给：后面还有别的来源，T{} 后面的逗号不是循环体后面的
const more_sources: u32 = 4;

fn hex_digit(d: u8) u32 {
    // 词法查过是十六进制；写错的按无符号回绕算
    return if (d <= '9') (d as u32) -% ('0' as u32) else ((d | 0x20) as u32) -% ('a' as u32) +% 10;
}

// 一个码点写成 UTF-8；不是合法的码点（代理、超过 0x10FFFF）什么都不写（同 LLVM 的 ConvertCodePointToUTF8）
fn put_utf8(a: mem.Allocator, out: *RawList(u8), cp: u32) void {
    if (cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff)) return;
    if (cp < 0x80) {
        out.push(a, #trunc(u8, cp));
    } else if (cp < 0x800) {
        out.push(a, #trunc(u8, 0xc0 | (cp >> 6)));
        out.push(a, #trunc(u8, 0x80 | (cp & 0x3f)));
    } else if (cp < 0x10000) {
        out.push(a, #trunc(u8, 0xe0 | (cp >> 12)));
        out.push(a, #trunc(u8, 0x80 | ((cp >> 6) & 0x3f)));
        out.push(a, #trunc(u8, 0x80 | (cp & 0x3f)));
    } else {
        out.push(a, #trunc(u8, 0xf0 | (cp >> 18)));
        out.push(a, #trunc(u8, 0x80 | ((cp >> 12) & 0x3f)));
        out.push(a, #trunc(u8, 0x80 | ((cp >> 6) & 0x3f)));
        out.push(a, #trunc(u8, 0x80 | (cp & 0x3f)));
    }
}

// 字符串字面量、插值字符串的文字：解转义（词法查过转义是对的）；istring 时 {{ }} 变成一个
// $\\ 行里的字：不认转义，只有 {{、}} 是字面的花括号
fn braces_only(a: mem.Allocator, raw: []const u8) []u8 {
    var out: RawList(u8) = .{};
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        out.push(a, raw[i]);
        if ((raw[i] == '{' or raw[i] == '}') and i + 1 < raw.len and raw[i + 1] == raw[i]) i += 1;
    }
    return out.to_owned_slice(a);
}

fn unescape(a: mem.Allocator, raw: []const u8, istring: bool) []u8 {
    var out: RawList(u8) = .{};
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (istring and (c == '{' or c == '}') and i + 1 < raw.len and raw[i + 1] == c) {
            out.push(a, c);
            i += 1;
            continue;
        }
        if (c != '\\' or i + 1 >= raw.len) {
            out.push(a, c);
            continue;
        }
        i += 1;
        const e = raw[i];
        switch (e) {
            'n' => out.push(a, '\n'),
            'r' => out.push(a, '\r'),
            't' => out.push(a, '\t'),
            '0' => out.push(a, 0),
            'x' => {
                var v: u32 = 0;
                var k: u32 = 0;
                while (k < 2 and i + 1 < raw.len) : (k += 1) {
                    i += 1;
                    v = v *% 16 +% hex_digit(raw[i]);
                }
                out.push(a, #trunc(u8, v));
            },
            'u' => {
                var cp: u32 = 0;
                i += 1; // {
                while (i + 1 < raw.len and raw[i + 1] != '}') {
                    i += 1;
                    cp = cp *% 16 +% hex_digit(raw[i]);
                }
                i += 1; // }
                put_utf8(a, &out, cp);
            },
            else => out.push(a, e), // \\ \' \"
        }
    }
    return out.to_owned_slice(a);
}

// 字符字面量的码点：解转义后的第一个码点（坏的 UTF-8 当 U+FFFD，空的是 0）
fn decode_char(a: mem.Allocator, raw: []const u8) u32 {
    const s = unescape(a, raw[1..^1], false);
    if (s.len == 0) return 0;
    const c = s[0];
    const n: usize = if (c < 0x80) 1
        else if (c & 0xe0 == 0xc0) 2
        else if (c & 0xf0 == 0xe0) 3
        else if (c & 0xf8 == 0xf0) 4
        else 0;
    if (n == 0 or n > s.len) return 0xfffd;
    if (n == 1) return c;
    var cp: u32 = (c as u32) & (0xff >> ((n + 1) as u5));
    for i in [1..n) {
        if (s[i] & 0xc0 != 0x80) return 0xfffd;
        cp = (cp << 6) | ((s[i] & 0x3f) as u32);
    }
    return cp;
}

pub fn bracket_delta(k: Tok) i32 {
    return switch (k) {
        .l_paren, .l_bracket, .l_brace, .dot_brace, .hole_begin => 1,
        .r_paren, .r_bracket, .r_brace, .hole_end => -1,
        else => 0,
    };
}

fn is_assign_op(k: Tok) bool {
    return switch (k) {
        .eq, .plus_eq, .minus_eq, .star_eq, .slash_eq, .percent_eq, .plus_percent_eq, .minus_percent_eq,
        .star_percent_eq,
        .plus_pipe_eq, .minus_pipe_eq, .star_pipe_eq, .shl_eq, .shr_eq, .shl_pipe_eq, .amp_eq, .pipe_eq, .caret_eq => true,
        else => false,
    };
}

// 二元运算的优先级，从松到紧（新符号的几级见 syntax.md 第 6.4 节）；0 不是二元运算
const prec_pipe: i32 = 1; // |> <|
const prec_or: i32 = 2;
const prec_and: i32 = 3;
pub const prec_cmp: i32 = 4; // 比较和 in、≈ ∈ ⊂ …：不能连写
const prec_else: i32 = 5; // ?? catch，和 <|> ~>
const prec_bit_or: i32 = 6; // 位运算之间照 C、Rust：& 比 ^ 紧，^ 比 | 紧
const prec_bit_xor: i32 = 7;
const prec_bit_and: i32 = 8;
const prec_shift: i32 = 9;
const prec_add: i32 = 10;
const prec_mul: i32 = 11;
const prec_pow: i32 = 12; // **
const prec_compose: i32 = 13; // ∘

pub fn binary_prec(k: Tok) i32 {
    return switch (k) {
        .pipe_gt, .lt_pipe => prec_pipe,
        .kw_or => prec_or,
        .kw_and => prec_and,
        .eq_eq, .bang_eq, .lt, .gt, .lt_eq, .gt_eq, .u_approx, .u_equiv, .u_in, .u_notin, .u_subset, .u_subseteq,
        .u_supset, .u_supseteq => prec_cmp,
        .question2, .kw_catch, .lt_pipe_gt, .tilde_gt => prec_else,
        .pipe => prec_bit_or,
        .caret => prec_bit_xor,
        .amp => prec_bit_and,
        .shl, .shr, .shl_pipe => prec_shift,
        .plus, .minus, .plus_percent, .minus_percent, .plus_pipe, .minus_pipe, .plus_plus, .lt_gt, .lt_plus_gt,
        .u_oplus, .u_cup => prec_add,
        .star, .slash, .percent, .star_percent, .star_pipe, .lt_star_gt, .u_otimes, .u_odot, .u_times, .u_cdot,
        .u_cap => prec_mul,
        .star_star => prec_pow,
        .u_compose => prec_compose,
        else => 0,
    };
}

// 右结合的：a <| b <| c 是 a <| (b <| c)，2 ** 3 ** 2 是 2 ** (3 ** 2)
fn right_assoc(k: Tok) bool {
    return k == .lt_pipe or k == .star_star;
}

// 以块结尾的写法后面不要 ;
// 只是算出一个值、单独成句什么也没做的（漏了分号的调用不算）
fn just_a_value(e: *const Node) bool {
    return e.data in .{
        .ident, .int_lit, .float_lit, .string_lit, .istring, .char_lit, .bool_lit, .null_lit, .binary, .field, .index,
        .enum_lit, .error_lit, .anon_init
    };
}

fn ends_with_block(n: *const Node) bool {
    return switch (n.data) {
        .block, .while_loop, .for_loop, .switch_expr => true,
        .if_expr => |i| ends_with_block(i.otherwise ?? i.then),
        .unsupported => true, // 跳过的写法自己处理过了结尾
        .builtin_call => |b| b.name == "where" and b.args.len > 0 and b.args[^1].data == .block, // #where (m) { … } else { … }
        else => false,
    };
}

// #Vector(4, f32) / #Matrix(4, 4, f32)：编译器认的类型，后面能接 { 1, 2, 3, 4 }
fn is_vector_type(n: *const Node) bool {
    return switch (n.data) {
        .builtin_call => |b| b.name == "Vector" or b.name == "Matrix",
        else => false,
    };
}

// 一个 Rust 写法的 [x; n]：从哪开始、照这里写是什么类型、值怎么写、报在第几条诊断
const Repeat = struct {
    at: ?u32 = null, ty: []const u8 = "", value: []const u8 = "", node: ?*Node = null, diag: usize = 0
};

// 只认一个的属性：写第二个的话有一个悄悄不算（一个方法上两个 @also_called，后面那个的名字全丢了）。
// @derive、@allow、@tag、@instead、库自己的（ORM 的 @Index）可以分开写几个
const only_once = [_][]const u8{
    "also_called", "inline", "align", "deprecated", "layout", "export", "section", "float_mode", "wasm_import",
    "discardable", "vectorize", "unroll", "flags", "target", "group", "binding"
};

pub const Parser = struct {
    a: mem.Allocator, // 树的（Arena）
    src: []const u8,
    t: []Token,
    diags: *Diags,
    pos: usize = 0,
    field_value: bool = false, // 正在读字面量里一个字段的值
    listing: bool = false, // 下一个 .{ … } 是 in 右边列出的：里面能写区间（in [5..9]）
    lambda_body: bool = false, // 正在读 lambda 的一句体：可能是赋值（.f = |s| => s.n = 1）
    unbalanced: bool = false, // 括号配不上，也补不好
    silenced: bool = false, // 这条语句已经报过语法错，别再接着报
    misnamed: RawList(Tok) = .{}, // 拿来当名字、报过了的关键字（const distinct = …）：后面用它的地方照名字读，不再报一遍
    blocks: u32 = 0, // 现在套在几层花括号里（函数体是 1）
    in_type: bool = false, // 正在解析一个类型：后面的 ? 留给 foreign_suffix 说（T? 是别的语言的可空类型，不是 f()?）
    in_interface: bool = false, // 在 interface { … } 里
    in_bars: bool = false, // 在 lambda 的 |参数| 里
    stmt_from: usize = 0, // 正在解析的语句 / 顶层声明从哪个记号起
    broken: RawList(Span) = .{}, // 同 Module.broken
    keywords: RawList(Span) = .{},
    members: RawList(Span) = .{}, // 同 Module.members
    init_names: RawList(Span) = .{},
    keeps_param: bool = false, // 见 ast.Module
    bare_at: ?u32 = null, // 没写类型的 const / var，值从哪开始（[0; 8] 要把类型写全，见 repeated）
    repeat: Repeat = .{}, // 刚读完的 [0; 8]
    needs: ast.ModuleNeeds = .{},
    test_context: bool = false,

    fn run(self: *Parser) Module {
        var decls = List(*Node).init(self.a);
        while (self.cur() != .eof) {
            if (self.diags.enough("P001", self.cur_span().begin)) break;
            const before = self.pos;
            if (script_decl(self, &decls)) continue; // use std::fmt;、直接写在文件里的语句
            if (self.top_decl()) |n| decls.push(n);
            if (self.pos == before) _ = self.advance(); // 保底前进
        }
        return .{
            .decls = decls.to_owned_slice(),
            .needs = self.needs,
            .keywords = self.keywords.to_owned_slice(self.a),
            .broken = self.broken.to_owned_slice(self.a),
            .members = self.members.to_owned_slice(self.a),
            .init_names = self.init_names.to_owned_slice(self.a),
            .keeps_param = self.keeps_param,
        };
    }

    // 这条语句解析不下去了（silenced 刚立起来）：从它的开头到这里记成坏的；跳到接得上的地方以后 mend 把结尾挪过去
    pub fn mark_broken(self: *Parser) void {
        const from = #min(self.stmt_from, self.pos);
        self.broken.push(self.a, .{ .begin = self.t[from].begin, .end = self.cur_span().end });
    }

    pub fn mend(self: *Parser) void {
        if (self.broken.items.len == 0 or self.pos == 0) return;
        const last = &self.broken.items[self.broken.items.len - 1];
        last.end = #max(last.end, self.t[self.pos - 1].end);
    }

    // ------------------------------------------------------------ 分配

    pub fn make(self: *Parser, span: Span, data: Data) *Node {
        const n = mem.create(self.a, Node);
        n.* = .{ .span, .data };
        return n;
    }

    // 上下文关键字（写法是名字，在这个位置上当关键字）：记下位置再跳过
    fn keyword(self: *Parser) void {
        self.keywords.push(self.a, self.cur_span());
        _ = self.advance();
    }

    // ------------------------------------------------------------ 记号

    pub fn cur(self: *const Parser) Tok {
        return self.t[self.pos].kind;
    }

    pub fn peek(self: *const Parser, n: usize) Tok {
        return if (self.pos + n < self.t.len) self.kind_at(self.pos + n) else .eof;
    }

    // 跳到第 i 个记号；过了末尾的（括号没合上，跳到配它的那个后面）停在文件末尾
    pub fn go(self: *Parser, i: usize) void {
        self.pos = #min(i, self.t.len - 1);
    }

    // 第 i 个记号是什么；过了末尾（往后看的、括号没配上的）当是文件末尾
    pub fn kind_at(self: *const Parser, i: usize) Tok {
        return if (i < self.t.len) self.t[i].kind else .eof;
    }

    pub fn text(self: *const Parser, i: usize) []const u8 {
        const t = self.t[i];
        if (t.begin == t.end and t.kind != .eof) return tok_text(t.kind); // 补进去的括号
        return self.cut(t.begin, t.end);
    }

    pub fn cur_text(self: *const Parser) []const u8 {
        return self.text(self.pos);
    }

    pub fn span_of(self: *const Parser, i: usize) Span {
        const t = &self.t[#min(i, self.t.len - 1)]; // 过了末尾的（括号没配上）是文件末尾那个
        return .{ .begin = t.begin, .end = t.end };
    }

    pub fn cur_span(self: *const Parser) Span {
        return self.span_of(self.pos);
    }

    // 原文的 [begin, end)；倒着的（正写到一半：区间还没写上界）是空的
    pub fn cut(self: *const Parser, begin: usize, end: usize) []const u8 {
        return if (begin < end) self.src[begin..end] else "";
    }

    // 记号 [from, to) 的文字；一个也没有（正写到一半：? 前后空着）是空的
    pub fn text_of(self: *const Parser, from: usize, to: usize) []const u8 {
        return if (from < to) self.cut(self.t[from].begin, self.t[to - 1].end) else "";
    }

    // 从记号 start 到刚吃掉的那个记号
    pub fn since(self: *const Parser, start: usize) Span {
        return .{
            .begin = self.t[start].begin,
            .end = if (self.pos > start) self.t[self.pos - 1].end else self.t[start].end
        };
    }

    pub fn newline_before(self: *const Parser) bool {
        return self.t[self.pos].newline_before;
    }

    pub fn is_ident(self: *const Parser, word: []const u8) bool {
        return self.cur() == .identifier and self.cur_text() == word;
    }

    pub fn is_ident_at(self: *const Parser, n: usize, word: []const u8) bool {
        return self.peek(n) == .identifier and self.text(self.pos + n) == word;
    }

    pub fn advance(self: *Parser) usize {
        const i = self.pos;
        if (self.cur() != .eof) self.pos += 1;
        return i;
    }

    pub fn accept(self: *Parser, k: Tok) bool {
        if (self.cur() != k) return false;
        _ = self.advance();
        return true;
    }

    // 吃掉一个 k；不是的话报 P001（一条语句只报第一次）；what 是空的时说 'k 的文字'
    fn expect_what(self: *Parser, k: Tok, what: []const u8) bool {
        if (self.accept(k)) return true;
        const expected = if (what.len > 0) what else fmt.alloc_print(self.a, $"'{tok_text(k)}'");
        // 缺的是语句末尾的 ';'（下一个记号另起一行、是块的 '}' 或文件完了）：改法是补在上一个记号后面
        const missing_end = k == .semicolon
            and self.pos > 0
            and (self.newline_before() or self.cur() == .r_brace or self.cur() == .eof)
            and !self.comment_ends_line();
        if (missing_end and foreign_way(self, expected) == null) {
            self.missing(";");
            return true;
        }
        _ = self.error_expected(expected);
        return false;
    }

    // 上一个记号后面漏了一个 ';' ','：报一句（带改法），当它有、接着解析——后面的照常查，不把下一句也当坏的
    fn missing(self: *Parser, mark: []const u8) void {
        const at = if (self.pos > 0) self.t[self.pos - 1].end else 0;
        const text_line = self.after_text_line();
        if (text_line == .unterminated) return; // $"… 没收尾：词法报过了，补在行尾只会补进字里
        if (text_line == .lines) { // \\ 的行：到行尾都是字，标点另起一行
            var from = at as usize;
            while (from > 0 and self.src[from - 1] != '\n') from -= 1;
            const line = self.src[from..at];
            const pad = line[0 .. (line.len - line.trim_start().len) -| 4];
            return self.remark(
                Span{ .begin = at - 1, .end = at },
                fmt.alloc_print(self.a, $"expected '{mark}' on a line of its own after the text"),
                .{
                    .title = fmt.alloc_print(self.a, $"add the missing '{mark}'"), .begin = at, .end = at,
                    .text = fmt.alloc_print(self.a, $"\n{pad}{mark}")
                }
            );
        }
        // 漏在一行的末尾：指着那一行的最后一个字，不指下一行的开头
        const line_end = at > 0 and (self.newline_before() or self.cur() == .eof);
        const msg = if (line_end) fmt.alloc_print(self.a, $"expected '{mark}' at the end of this line")
            else fmt.alloc_print(self.a, $"expected '{mark}', found '{self.cur_text()}'");
        self.remark(
            if (line_end) Span{ .begin = at - 1, .end = at } else self.cur_span(), msg,
            .{
                .title = fmt.alloc_print(self.a, $"add the missing '{mark}'"), .begin = at, .end = at, .text = mark,
                .guess = mark == "," and !self.newline_before() and self.cur() != .dot // f(a b)：漏的也可能是别的
            }
        );
    }

    // 上一个记号是不是到行尾都算字的：\\、$\\ 的一行，还是没收尾的 $"…
    fn after_text_line(self: *const Parser) enum { no, lines, unterminated } {
        if (self.pos == 0) return .no;
        var i = self.pos - 1;
        if (self.t[i].kind == .ml_string_line) return .lines;
        if (self.t[i].kind != .istring_end or self.t[i].end != self.t[i].begin) return .no;
        var depth: usize = 0;
        while (i > 0) : (i -= 1) {
            if (self.t[i].kind == .istring_end) depth += 1;
            if (self.t[i].kind != .istring_begin) continue;
            depth -= 1;
            if (depth == 0) break;
        }
        return if (self.text(i) == "$\\\\") .lines else .unterminated;
    }

    // 列表的一项读完：有逗号就吃掉、接着下一项。漏了逗号、可后面明明是下一项的（next）：报一句，当它有
    fn another(self: *Parser, next: bool) bool {
        if (self.accept(.comma)) return true;
        if (!next or self.silenced or foreign_way(self, "','") != null) return false; // 别的语言的写法另有说法
        self.missing(",");
        return true;
    }

    // 上一个值读完了，这里又是一个值的开头：两个值中间漏了逗号
    fn value_ahead(self: *const Parser) bool {
        return switch (self.cur()) {
            .identifier, .int_lit, .float_lit, .string_lit, .char_lit, .kw_true, .kw_false, .kw_null => true,
            .dot_brace => self.pos > 0 and self.t[self.pos - 1].end != self.cur_span().begin, // f.{ … } 漏的是 '('
            .dot => self.peek(1) == .identifier and self.peek(2) == .eq, // 下一个字段
            else => false,
        };
    }

    // xs[0..n) 的 ')'：是把 ']' 写成了区间的样子，还是漏了 ']'（它收的是外面的括号）——外面没有没收的 '('，或者后面还多出一个 ')' 的是前一种
    fn half_open(self: *const Parser) bool {
        var deep: u32 = 0;
        var i = self.pos;
        while (true) {
            if (i == 0) return true;
            i -= 1;
            switch (self.t[i].kind) {
                .r_paren => deep += 1,
                .l_paren => { if (deep == 0) break; deep -= 1; },
                .semicolon, .l_brace, .r_brace => return true,
                else => {},
            }
        }
        deep = 0;
        i = self.pos + 1;
        while (i < self.t.len) : (i += 1) {
            if (self.t[i].begin == self.t[i].end) continue; // 配括号那步补上的，不是写着的
            switch (self.t[i].kind) {
                .l_paren => deep += 1,
                .r_paren => { if (deep == 0) return true; deep -= 1; },
                .semicolon, .l_brace => return false,
                else => {},
            }
        }
        return false;
    }

    // xs[lo..hi)：切片本来就不含末尾；reversed [lo..hi)：倒着数。报一条、带改法，当写对了接着解析
    fn not_a_range(self: *Parser, base: *const Node, lo: *const Node, hi: *const Node) void {
        const at = self.cur_span();
        if (base.data is .ident name and name in .{ "reversed", "reverse", "rev", "downto" }) {
            const new = fmt.alloc_print(
                self.a,
                $"seq.range_down({self.cut(lo.span.begin, lo.span.end)}, {self.cut(hi.span.begin, hi.span.end)})"
            );
            self.remark(
                at, fmt.alloc_print(self.a, $"to count down, '{new}' (import std.core.seq)"),
                self.written(.{ .begin = base.span.begin, .end = at.end }, new)
            );
            self.mark_broken(); // reversed 不是这里的名字：不再另报一条
        } else self.remark(
            at,
            "a slice leaves its end out by itself, and closes with ']': 'xs[lo..hi]' ('[lo..hi)' is what a 'for' goes over)",
            self.written(at, "]")
        );
        _ = self.advance();
    }

    pub fn expect(self: *Parser, k: Tok) bool {
        return self.expect_what(k, "");
    }

    // 报够了（Diags.most）就说一句、跳到文件尾：各层的循环看到 eof 自己收；之后收尾时再报的不记
    // 给记下的那条的下标（没记是 null）
    fn report(self: *Parser, s: Span, msg: []u8) ?usize {
        if (self.diags.list.items.len > Diags.most) {
            mem.free(self.diags.a, msg);
            return null;
        }
        const at = self.diags.list.items.len;
        self.diags.add("P001", s.begin, #max(s.begin, s.end), msg);
        if (self.diags.enough("P001", s.end)) self.pos = self.t.len - 1;
        return at;
    }

    // 报“expected …, found …”；记下的诊断的下标（这条语句报过了是 null）
    fn error_expected(self: *Parser, what: []const u8) ?usize {
        if (self.silenced) return null;
        if (self.cur() == .invalid) { // 词法已经报过这个记号：不再报一句 expected，只把这条语句记成坏的
            self.silenced = true;
            self.mark_broken();
            return null;
        }
        const da = self.diags.a;
        // 要名字的地方写了关键字（字段叫 error、变量叫 type）：带上反引号就是名字
        const keyword = (what == "a name" or what.starts_with("a field") or what.starts_with("a member"))
            and #tag_name(self.cur()).starts_with("kw_");
        const msg = if (foreign_way(self, what)) |way| mem.dupe(da, u8, way)
            else if (self.cur() == .eof) fmt.alloc_print(da, $"expected {what}, found end of file")
            else if (self.cur() == .kw_self_type and keyword) mem.dupe(
                da, u8,
                "'Self' can't be declared: it always means the type whose braces it's written in; give this another name"
            )
            else if (keyword) fmt.alloc_print(
                da,
                $"expected {what}, found the keyword '{self.cur_text()}': as a name it's written in backticks, '`{self.cur_text()}`'"
            )
            else fmt.alloc_print(da, $"expected {what}, found '{self.cur_text()}'");
        self.silenced = true;
        self.mark_broken();
        if (keyword and !self.misnamed.items.contains(self.cur())) self.misnamed.push(self.a, self.cur());
        const d = self.report(self.cur_span(), msg) ?? return null;
        if (foreign_fix(self, what)) |fix| self.diags.list.items[d].fix = fix
        else if (self.cur() == .kw_self_type and keyword) self.diags.list.items[d].fix = drop_self(self)
        else if (keyword and self.cur() != .kw_self_type) self.diags.list.items[d].fix = self.written(
            self.cur_span(), fmt.alloc_print(self.a, $"`{self.cur_text()}`")
        );
        return d;
    }

    // 两个记号挨着写（中间没有空白）：&&、--、->、:= 这些在这里是两个记号
    pub fn glued(self: *const Parser, i: usize) bool {
        return i + 1 < self.t.len and self.t[i].end == self.t[i + 1].begin;
    }

    // a // 2;：上一个记号后面、这一行剩下的是个以 ; 结尾的注释——多半 // 想写的是除法（也可能只是少了 ;，所以不带改法）
    pub fn comment_ends_line(self: *const Parser) bool {
        if (self.pos == 0 or !self.newline_before()) return false;
        const from = self.t[self.pos - 1].end as usize;
        var to = from;
        while (to < self.src.len and self.src[to] != '\n') to += 1;
        const rest = self.src[from..to].trim();
        return rest.len > 3 and rest.starts_with("//") and rest.ends_with(";");
    }

    pub fn error_at(self: *Parser, s: Span, msg: []const u8) void {
        self.error_with(s, msg, null);
    }

    // 同 error_at，带一处改法（这条语句算坏的：照对的写法接不下去，但换成什么是清楚的）
    pub fn error_with(self: *Parser, s: Span, msg: []const u8, fix: ?Fix) void {
        if (self.silenced) return;
        if (self.report(s, mem.dupe(self.diags.a, u8, msg))) |d| self.diags.list.items[d].fix = fix;
        self.silenced = true;
        self.mark_broken();
    }

    // 报一条，但解析照着对的写法接着走（别的语言的 &&、elif、let……）：这条语句不算坏的，后面的照常报、照常查
    // fix：把这种写法换成这里的（basalt fix 直接套用：换完意思不变）
    pub fn remark(self: *Parser, s: Span, msg: []const u8, fix: ?Fix) void {
        if (self.silenced) return;
        const d = self.report(s, mem.dupe(self.diags.a, u8, msg)) ?? return;
        self.diags.list.items[d].fix = fix;
    }

    // 改法：s 这一段换成 text
    pub fn written(self: *Parser, s: Span, text: []const u8) Fix {
        const shown = if (text.len != 0 and text[0] == ' ') text[1..] else text;
        return .{ .title = fmt.alloc_print(self.a, $"write '{shown}'"), .begin = s.begin, .end = s.end, .text };
    }

    // [*:0] / [:0] 里的 :0（结束符只认 0）；没写是 false
    fn zero_terminator(self: *Parser) bool {
        if (!self.accept(.colon)) return false;
        if (self.cur() != .int_lit or !(self.cur_text() == "0")) {
            self.error_at(self.cur_span(), "only 0 can end a pointer or slice ('[*:0]T', '[:0]T')");
            return false;
        }
        _ = self.advance();
        return true;
    }

    pub fn expect_ident(self: *Parser, span: ?*Span) []const u8 {
        if (self.cur() == .identifier) {
            if (span != null) span.* = self.cur_span();
            var name = self.cur_text();
            _ = self.advance();
            if (name.len >= 2 and name[0] == '`') name = name[1..^1]; // `error` 这种带反引号的名字
            return name;
        }
        // 没写的名字是一个空的位置，挨着前一个记号：声明的结尾不会在它前面（照这两个位置切文字的地方很多）
        const end = if (self.pos > 0) self.t[self.pos - 1].end else self.t[self.pos].begin;
        if (span != null) span.* = .{ .begin = end, .end = end };
        _ = self.error_expected("a name");
        return "";
    }

    // . 后面的名字，和 . 在一行上（换行接着写的链，. 在下一行开头）：行尾单剩一个 . 是还没写完的一句——正打着字，
    // 下一行是另一句，不拿它的头一个词当名字
    fn name_after_dot(self: *Parser, span: *Span) []const u8 {
        if (!self.newline_before()) return self.expect_ident(span);
        const dot = self.span_of(self.pos - 1);
        span.* = .{ .begin = dot.end, .end = dot.end };
        self.error_at(
            dot, "expected a name after this '.' (a chain that goes on on the next line starts that line with the '.')"
        );
        return "";
    }

    // 停在一行的开头，看着是另一条语句：前面那条没写完（行尾的 .、=、+），从这里接着分析，不跳掉这一行
    fn at_new_stmt(self: *const Parser) bool {
        if (!self.newline_before()) return false;
        return switch (self.cur()) {
            .identifier, .builtin, .kw_const, .kw_var, .kw_if, .kw_for, .kw_while, .kw_switch, .kw_return,
            .kw_defer, .kw_errdefer, .kw_break, .kw_continue, .kw_try => true,
            else => false,
        };
    }

    // 跳到这一层的 ; 之后（或者这一层的 } 之前）：语句出错以后接着分析下一条
    // from 是这一句从哪开始：报错以后还是读到了自己的分号（写法不对但看得懂的），就停在这，不把下一句也跳掉
    fn recover_stmt(self: *Parser, from: usize) void {
        self.recover_past(from, false);
    }

    // 类型的成员、switch 的分支出错以后：这一层的逗号也算一项的结尾——后面的成员、分支照常分析
    // （不然一个字段写错，它后面的字段连同整个方法都被跳过去）
    fn recover_item(self: *Parser, from: usize) void {
        self.recover_past(from, true);
    }

    fn recover_past(self: *Parser, from: usize, commas: bool) void {
        defer self.mend();
        var depth = self.depth_since(from);
        if (self.pos > from) {
            const last = self.t[self.pos - 1].kind;
            const ended = last == .semicolon or (commas and last == .comma)
                or (last == .r_brace and depth == 0 and !self.unbalanced and self.newline_before()); // 以块结尾的一句
            if (ended) {
                self.silenced = false;
                return;
            }
            if (depth == 0 and !commas and self.at_new_stmt()) {
                self.silenced = false;
                return;
            }
        }
        while (self.cur() != .eof) {
            const k = self.cur();
            if (depth == 0 and (k == .semicolon or (commas and k == .comma))) {
                _ = self.advance();
                break;
            }
            // 行尾没写 ;（Go、JavaScript、Python）：下一行明摆着是另一句的，不跟着跳掉
            if (depth == 0 and !commas and self.pos > from and self.newline_before()
                    and k in .{ .kw_const, .kw_var, .kw_for, .kw_while, .kw_defer, .kw_errdefer })
                break;
            if (depth == 0 and k == .r_brace) break;
            depth += bracket_delta(k);
            if (depth < 0) {
                if (k == .hole_end) break;
                depth = 0; // 多出来的 ) ]：跳过
            }
            _ = self.advance();
            if (depth == 0 and k == .r_brace) break; // 刚跳过一个块：块后面不要 ;
        }
        self.silenced = false;
    }

    // 从第 from 个记号到这里开了几层括号还没合上：错在套着的里面时，要跳到这一句自己的末尾，不停在里层的 '}' 上。
    // 括号配不上（balance 也没补上）的文件数不准，当是 0
    fn depth_since(self: *const Parser, from: usize) i32 {
        if (self.unbalanced) return 0;
        var depth: i32 = 0;
        for t in self.t[#min(from, self.pos)..self.pos] { depth += bracket_delta(t.kind); }
        return #max(depth, 0);
    }

    // 顶层：跳到下一个声明的开头；from 是这一个从哪开始
    fn recover_top(self: *Parser, from: usize) void {
        defer self.mend();
        var depth = self.depth_since(from);
        while (self.cur() != .eof) {
            const k = self.cur();
            if (depth == 0
                    and (k == .kw_const or k == .kw_var or k == .kw_fn or k == .kw_pub or k == .kw_import)
                    and self.newline_before())
                break;
            depth += bracket_delta(k);
            if (depth < 0) depth = 0;
            _ = self.advance();
            if (depth == 0 and k == .semicolon) break;
        }
        self.silenced = false;
    }

    // basalt 里没有的写法：跳过它的记号（到这一层的 ; , ) ] } 为止，不吃掉），出 Unsupported（what 是报错的整句话）
    pub fn unsupported(self: *Parser, start: usize, what: []const u8) *Node {
        var depth: i32 = 0;
        while (self.cur() != .eof) {
            const k = self.cur();
            if (depth == 0
                    and (k == .semicolon
                        or k == .comma
                        or k == .r_paren
                        or k == .r_bracket
                        or k == .r_brace
                        or k == .hole_end))
                break;
            depth += bracket_delta(k);
            _ = self.advance();
            if (depth == 0 and k == .r_brace) break; // 块形式的写法：合上的 } 就是结尾
        }
        return self.make(self.since(start), .{ .unsupported = what });
    }

    // 当前记号是开括号：跳过到配对的闭括号之后
    pub fn skip_group(self: *Parser) void {
        var depth: i32 = 0;
        while (self.cur() != .eof) {
            depth += bracket_delta(self.cur());
            _ = self.advance();
            if (depth <= 0) break;
        }
    }

    // ------------------------------------------------------------ 声明

    fn attrs(self: *Parser) []Attr {
        var out = List(Attr).init(self.a);
        while (self.cur() == .annotation) {
            const start = self.pos;
            _ = self.advance();
            // @ui.Range：库定义的属性（一个结构体类型）的名字可以带路径——紧跟着的 .名字 接进名字里
            while (self.cur() == .dot
                    and self.peek(1) == .identifier
                    and self.t[self.pos].begin == self.t[self.pos - 1].end) {
                _ = self.advance();
                _ = self.advance();
            }
            const sp = self.since(start);
            var at = Attr{ .name = self.cut(sp.begin + 1, sp.end), .span = sp };
            if (self.cur() == .l_paren and !self.newline_before()) at.args = self.args();
            for x in at.args {
                if (x.data != .enum_lit) continue;
                if (at.name == "derive" and x.data.enum_lit == "hash") self.needs.hash = true;
            }
            if (at.name in only_once and out.items.any(|x| => x.name == at.name))
                self.error_at(
                    at.span,
                    fmt.alloc_print(
                        self.a, $"'@{at.name}' is written twice here and only one counts: put it all in one"
                    )
                );
            out.push(at);
        }
        return out.to_owned_slice();
    }

    // test const / test var / test fn：只在测试构建里有的声明
    fn test_only_ahead(self: *const Parser) bool {
        const k = self.peek(1);
        return self.is_ident("test")
            and (k == .kw_const or k == .kw_var or k == .kw_threadlocal or k == .kw_fn or k == .kw_pub);
    }

    fn top_decl(self: *Parser) ?*Node {
        const start = self.pos;
        self.stmt_from = start;
        const at = self.attrs();
        if (self.test_only_ahead()) {
            self.test_context = true;
            defer self.test_context = false;
            _ = self.advance(); // test
            if (self.cur() == .kw_pub) {
                self.error_at(
                    self.cur_span(), "a 'test' declaration is only for the tests in this file: it can't be 'pub'"
                );
                _ = self.advance();
            }
            const d = if (self.cur() == .kw_fn) self.fn_decl(start, false, at)
                else self.var_decl(start, false, at, true);
            if (d != null) {
                switch (d.data) {
                    .var_decl => |v| v.is_test = true,
                    .fn_decl => |f| f.is_test = true,
                    else => {},
                }
            }
            if (self.silenced) self.recover_top(start);
            return d;
        }
        foreign_modifiers(self, false);
        foreign_export(self);
        const is_pub = self.accept(.kw_pub);
        foreign_modifiers(self, false); // pub static const …
        if (preprocessor(self) or oo_decl(self)) return null; // #define、template <typename T>、record Point(int x)
        const mut = self.is_ident("let") and self.is_ident_at(1, "mut") and self.peek(2) == .identifier;
        if (mut or self.peek(1) == .identifier and self.peek(2) == .eq and self.cur_text() in .{
            "auto", "let", "val", "final", "global"
        }) {
            const changes = mut or self.is_ident("global");
            const words = if (mut) self.cur_span().to(self.span_of(self.pos + 1)) else self.cur_span();
            self.remark(
                words, "a name is declared with 'const NAME = …' ('var' when it changes)",
                self.written(words, if (changes) "var" else "const")
            );
            if (mut) _ = self.advance();
            self.t[self.pos].kind = if (changes) .kw_var else .kw_const;
        }
        if (named_type(self, start, is_pub, at)) |d| return d;
        if (c_typedef(self) or c_function(self) or c_decl(self, start) != null) return null; // int add(int a, int b) {
        // type Id = i32;：别名就是常量
        if (self.is_ident("type") and self.peek(1) == .identifier and self.peek(2) == .eq) {
            self.remark(
                self.cur_span(), "a type alias is a constant: 'const Id = i32;'", self.written(self.cur_span(), "const")
            );
            self.t[self.pos].kind = .kw_const;
        }
        var n: ?*Node = null;
        // 别的语言的 function / func / def / fun 名字(…)：说这里怎么写，照 fn 接着解析（后面调它不再连带报 unknown function）
        if (self.cur() == .identifier and self.peek(1) == .identifier and self.peek(2) == .l_paren) {
            for w in ([_][]const u8{ "function", "func", "def", "fun" }) {
                if (self.cur_text() != w) continue;
                self.remark(
                    self.cur_span(),
                    "a function is declared with 'fn': 'fn name(a: i32) i32 { … }'",
                    self.written(self.cur_span(), "fn")
                );
                self.t[self.pos].kind = .kw_fn;
            }
        }
        switch (self.cur()) {
            .kw_import => n = self.import_decl(start, is_pub, false),
            .kw_const, .kw_var, .kw_threadlocal => n = self.var_decl(start, is_pub, at, true),
            .kw_extern => {
                const k1 = self.peek(1);
                if (k1 == .kw_var or k1 == .kw_const or k1 == .kw_threadlocal) { // extern var x: T;：C 里定义的全局变量
                    _ = self.advance();
                    n = self.var_decl(start, is_pub, at, true);
                    if (n) |x| {
                        switch (x.data) {
                            .var_decl => |v| v.is_extern = true,
                            else => {},
                        }
                    }
                } else {
                    n = self.fn_decl(start, is_pub, at);
                }
            },
            .kw_fn, .kw_export => n = self.fn_decl(start, is_pub, at),
            .kw_comptime => if (self.peek(1) in .{ .kw_fn, .kw_export, .kw_extern }) { // comptime fn f(…)
                n = self.fn_decl(start, is_pub, at);
            } else { // comptime { … }：编译期跑一次的块
                _ = self.advance();
                if (self.cur() != .l_brace) {
                    _ = self.error_expected("'{' after 'comptime' (a 'comptime { … }' block)");
                    self.recover_top(start);
                    return null;
                }
                const b = self.block();
                n = self.make(self.since(start), .{ .comptime_expr = b });
            },
            else => {
                if (self.cur() == .identifier
                        and (self.is_ident("test") or self.is_ident("bench") or self.is_ident("fuzz"))
                        and self.peek(1) == .string_lit) {
                    n = self.test_decl(start);
                } else if (self.cur() == .identifier and self.is_ident("auto") and self.peek(1) == .kw_import) { // auto import …;
                    self.keyword();
                    n = self.import_decl(start, is_pub, true);
                } else if (self.is_ident("test") and self.peek(1) == .kw_import) { // test import std.core.testing;
                    self.remark(
                        self.cur_span(), "tests use the file's own imports: just 'import …;' at the top (no 'test')",
                        .{
                            .title = "remove 'test'",
                            .begin = self.cur_span().begin,
                            .end = self.t[self.pos + 1].begin,
                            .text = ""
                        }
                    );
                    _ = self.advance();
                    n = self.import_decl(start, is_pub, false);
                } else if (self.names_a_test()) { // test parse { … }：Zig 里拿声明的名字当测试的名字
                    const at_name = self.t[self.pos + 1];
                    self.remark(
                        .{ .begin = at_name.begin, .end = at_name.end }, "a test's name is a string, in quotes",
                        .{
                            .title = "put the name in quotes",
                            .begin = at_name.begin,
                            .end = at_name.end,
                            .text = fmt.alloc_print(self.a, $"\"{self.text(self.pos + 1)}\"")
                        }
                    );
                    n = self.test_decl(start);
                } else if (self.is_ident("test") and self.peek(1) == .l_brace) { // test { … }
                    self.error_at(
                        self.cur_span(),
                        "a test has a name, what it checks: 'test \"an empty list has no last one\" { … }'"
                    );
                    self.recover_top(start);
                    return null;
                } else {
                    _ = self.error_expected("a declaration (const, var, fn, import)");
                    self.recover_top(start);
                    return null;
                }
            },
        }
        // 属性挂到声明上（var / fn 在各自的分析里挂过了）；comptime 块不收属性
        if (n) |x| {
            switch (x.data) {
                .import_decl => |imp| imp.attrs = at,
                .test_decl => |t| t.attrs = at,
                .comptime_expr => {
                    if (at.len > 0)
                        self.error_at(at[0].span, "attributes go on declarations and loops, not on a 'comptime' block");
                },
                else => {},
            }
        }
        if (self.silenced) self.recover_top(start);
        return n;
    }

    // 区分普通函数中的断言和只在根包的测试构建中使用的断言。
    fn note_assertion(self: *Parser) void {
        if (self.test_context) self.needs.test_assertions = true else self.needs.assertions = true;
    }

    // test 名字 { … }、fuzz 名字 |x| { … }：名字没加引号
    fn names_a_test(self: *const Parser) bool {
        if (!(self.is_ident("test") or self.is_ident("bench") or self.is_ident("fuzz")) or self.peek(1) != .identifier)
            return false;
        return self.peek(2) == (if (self.is_ident("fuzz")) .pipe else .l_brace);
    }

    fn test_decl(self: *Parser, start: usize) ?*Node {
        self.test_context = true;
        const is_bench = self.is_ident("bench");
        const is_fuzz = self.is_ident("fuzz");
        if (is_fuzz) self.needs.fuzz_input = true;
        self.keyword(); // test / bench / fuzz
        const ns = self.pos;
        _ = self.advance();
        const raw = self.text(ns);
        const t = mem.create(self.a, TestDecl);
        const quoted = self.t[ns].kind == .string_lit;
        t.* = .{
            .name = if (quoted) unescape(self.a, raw[1..^1], false) else raw,
            .name_span = self.since(ns),
            .is_bench
        };
        if (is_fuzz) { // fuzz "名字" |data| { … } / 带类型的输入 |n: u16, s: []const u8| { … }
            if (self.cur() != .pipe) {
                _ = self.error_expected("'|data|' after the fuzz block's name");
                self.recover_top(start);
                self.test_context = false;
                return null;
            }
            t.is_fuzz = true;
            t.fuzz = self.lambda_params();
            if (self.cur() != .l_brace) {
                _ = self.error_expected("'{' after '|data|'");
                self.recover_top(start);
                self.test_context = false;
                return null;
            }
            t.body = self.block();
        } else if (self.cur() == .kw_for and !is_bench) {
            const loop = self.for_loop(self.pos, "");
            switch (loop.data) {
                .for_loop => |f| {
                    t.table = loop;
                    t.body = f.body;
                },
                else => { const outcome: ?*Node = loop; self.test_context = false; return outcome; }, // for … else 这类还不做的写法
            }
        } else if (self.cur() == .l_brace) {
            t.body = self.block();
        } else {
            _ = self.error_expected(if (is_bench) "'{' after the bench's name"
                else "'{' or 'for' after the test's name");
            self.recover_top(start);
            self.test_context = false;
            return null;
        }
        const outcome: ?*Node = self.make(self.since(start), .{ .test_decl = t });
        self.test_context = false;
        return outcome;
    }

    fn import_decl(self: *Parser, start: usize, is_pub: bool, is_auto: bool) ?*Node {
        _ = self.advance(); // import
        // import { a, b } from "m";、import a from "m";、import * as a from "m";（JS）：整条跳过，不照残缺的路径去找包
        const named = self.cur() == .identifier and self.peek(1) == .identifier and self.text(self.pos + 1) == "from";
        if (self.cur() == .l_brace or self.cur() == .star or named) {
            self.error_at(
                self.cur_span(),
                "a module is named by its path, after 'import': 'import std.io;' (names from it: 'import std.io.{println};')"
            );
            self.recover_top(start);
            return null;
        }
        const d = mem.create(self.a, Import);
        d.* = .{ .path = &.{}, .is_pub, .is_auto };
        const path_start = self.pos;
        var path = List([]const u8).init(self.a);
        if (self.accept(.dot)) {
            d.dots = 1; // import .lexer;
        } else if (self.accept(.dot2)) {
            d.dots = 2; // import ..util;
        } else if (self.cur() == .dot3) {
            self.error_at(
                self.cur_span(),
                "an import goes up one folder at most ('import ..util;'); for a module farther away write its full name, starting with the package's name from package.jsonc: 'import app.shapes.box;'"
            );
            self.recover_top(start);
            return null;
        }
        const c_header = "a C header is named in package.jsonc ('\"c\": { \"modules\": { \"m\": { \"headers\": [\"m.h\"] } } }') and imported like any module, 'import m;'; for one or two functions declare them: 'extern fn strlen(s: [*:0]const u8) usize;'";
        const quoted = self.cur() == .string_lit or self.cur() == .identifier and self.peek(1) == .string_lit; // import "m.h"、import c "m.h"
        if (quoted and self.text(self.pos + (self.cur() == .identifier) as usize).ends_with(".h\"")) {
            self.error_at(self.cur_span(), c_header);
            self.recover_top(start);
            return null;
        }
        path.push(self.expect_ident(null));
        while (true) {
            if (self.accept(.dot_star)) { // import .geo.*;
                d.glob = true;
                break;
            }
            if (self.accept(.dot_brace)) { // import .geo.{Vec2, dot};
                var items = List(NameSpan).init(self.a);
                while (self.cur() != .r_brace and self.cur() != .eof) {
                    var sp: Span = .{};
                    var name: []const u8 = "";
                    if (self.is_ident("operator") and binary_prec(self.peek(1)) != 0) { // import sets.{operator∪}：模块里写的运算符（syntax.md 第 6.4 节）
                        const s = self.pos;
                        _ = self.advance();
                        name = fmt.alloc_print(self.a, $"operator{self.cur_text()}");
                        _ = self.advance();
                        sp = self.since(s);
                    } else {
                        name = self.expect_ident(&sp);
                    }
                    var one = NameSpan{ .name, .span = sp };
                    if (self.accept(.kw_as)) { // import .geo.{dot as geo_dot}：只在这个文件里换个名字（两个模块的名字撞了、和自己的撞了）
                        one.alias = self.expect_ident(&one.alias_span);
                        if (name.starts_with("operator"))
                            self.error_at(one.alias_span, "an operator keeps its symbol: it can't be renamed");
                    }
                    items.push(one);
                    if (!self.another(self.cur() == .identifier)) break;
                }
                _ = self.expect(.r_brace);
                d.items = items.to_owned_slice();
                break;
            }
            if (!self.accept(.dot)) break;
            path.push(self.expect_ident(null));
        }
        d.path = path.to_owned_slice();
        d.path_span = self.since(path_start);
        if (self.accept(.kw_as)) { // import std.core.fmt as f;
            d.alias = self.expect_ident(&d.alias_span);
            if (d.glob or d.items.len > 0)
                self.error_at(d.alias_span, "'as' renames one module or name; it doesn't go after '.*' or '.{ … }'");
        }
        _ = self.expect(.semicolon);
        return self.make(self.since(start), .{ .import_decl = d });
    }

    // @derive(.eq / .hash / .order) 的结构体有切片的字段：要逐个元素比、算哈希（std.core.collections.slice）；字节的切片按字符串比，不用
    pub fn derives_slices(at: []Attr, value: *const Node) bool {
        if (value.data != .container_type) return false;
        var derives = false;
        var orders = false; // 文字比先后也走那份
        for x in at {
            if (x.name != "derive") continue;
            for a in x.args {
                orders = orders or (a.data == .enum_lit and a.data.enum_lit == "order");
                derives = derives or orders or (a.data == .enum_lit and a.data.enum_lit in .{ "eq", "hash" });
            }
        }
        if (!derives) return false;
        for f in value.data.container_type.fields {
            var t = f.ty ?? continue;
            while (t.data == .optional_type) t = t.data.optional_type;
            if (t.data != .slice_type) continue;
            const e = t.data.slice_type.elem;
            if (orders or e.data != .ident or e.data.ident != "u8") return true;
        }
        return false;
    }

    fn var_decl(self: *Parser, start: usize, is_pub: bool, at: []Attr, top: bool) ?*Node {
        const is_threadlocal = self.accept(.kw_threadlocal);
        const is_const = self.cur() == .kw_const;
        if (!self.accept(.kw_const) and !self.expect_what(.kw_var, "'const' or 'var'")) return null;
        const foreign = foreign_pattern(self) ?? bare_pattern(self);
        if (self.cur() == .dot_brace or foreign != null) { // const .{ .x, .y } = p;：解构
            const pat = foreign ?? mem.create(self.a, Capture);
            if (foreign == null) {
                pat.* = .{};
                self.capture_item(pat);
            }
            const d = mem.create(self.a, VarDecl);
            d.* = .{ .name = "", .name_span = pat.span, .pattern = pat, .is_const, .is_pub, .attrs = at };
            if (self.accept(.colon)) d.ty = self.declared_type(); // 检查报：类型从值来
            if (self.expect(.eq)) d.value = self.expr(0);
            _ = self.expect(.semicolon);
            return self.make(self.since(start), .{ .var_decl = d });
        }
        var name_span: Span = .{};
        const name = self.expect_ident(&name_span);
        const d = mem.create(self.a, VarDecl);
        d.* = .{ .name, .name_span };
        if (top and self.cur() == .l_paren) { // 类型构造器 const RawList(T: type) = struct { … }
            d.params = self.params(null);
            d.is_ctor = true;
        }
        d.is_const = is_const;
        d.is_pub = is_pub;
        d.is_threadlocal = is_threadlocal;
        d.attrs = at;
        if (self.accept(.colon)) d.ty = self.declared_type();
        if (zig_align(self, start)) |x| {
            var both = List(Attr).init(self.a);
            both.append_slice(at);
            both.push(x);
            d.attrs = both.to_owned_slice();
        }
        if (self.accept(.eq)) {
            if (top and self.cur_text() == "@import") return zig_import(self, start, name);
            if (self.cur_text() in .{ "@derive", "@layout", "@flags" }) { // const F = @flags enum(u8) { … }：挪到前面，照挪过的接着查
                const from = self.cur_span();
                const late = self.attrs();
                const all = self.span_of(start).to(self.span_of(self.pos - 1));
                const text = self.cut(from.begin, all.end);
                self.remark(
                    from,
                    fmt.alloc_print(
                        self.diags.a,
                        $"'{self.cut(from.begin, from.end)}(…)' goes in front of the declaration: '{self.cut(from.begin, from.end)}(…) const Name = struct {{ … }};'"
                    ),
                    self.written(all, fmt.alloc_print(self.a, $"{text} {self.cut(all.begin, from.begin).trim()}"))
                );
                var both = List(Attr).init(self.a);
                both.append_slice(at);
                both.append_slice(late);
                d.attrs = both.to_owned_slice();
            }
            if (d.ty == null) self.bare_at = self.cur_span().begin;
            d.value = self.expr(0);
        }
        if (d.value) |v| self.needs.slices = self.needs.slices or derives_slices(at, v);
        _ = self.expect(.semicolon);
        return self.make(self.since(start), .{ .var_decl = d });
    }

    // Rust 的 [false; 8]：每个元素都一样的数组，照 #splat 接着解析。套着的合成一条改法；const / var 没写类型的，长度和元素的类型写出来
    fn repeated(self: *Parser, whole: Span, elem: *Node, count: *Node) *Node {
        const text: Fn(*const Node) []const u8 = |n| => self.cut(n.span.begin, n.span.end);
        const kind: []const u8 = switch (elem.data) {
            .bool_lit => "bool", .string_lit => "[]const u8", .char_lit => "u8",
            else => lexer.type_suffix(self.src[elem.span.end..]) ?? (if (elem.data == .float_lit) "f64" else "i32") // [0u8; 256]
        };
        const inner = self.repeat;
        const nested = elem.data == .builtin_call and inner.at == elem.span.begin;
        const r = Repeat{
            .at = whole.begin,
            .ty = fmt.alloc_print(self.a, $"[{text(count)}]{if (nested) inner.ty else kind}"),
            .value = if (nested) fmt.alloc_print(self.a, $"#splat({inner.value})") else text(elem),
            .node = self.make(whole, .{ .array_type = .{
                .len = count,
                .elem = if (nested) inner.node.! else if (elem.data == .string_lit) self.make(whole, .{
                    .slice_type = .{ .elem = self.make(whole, .{ .ident = "u8" }), .is_const = true, .zero_end = false }
                }) else self.make(whole, .{ .ident = kind })
            } }),
            .diag = self.diags.list.items.len
        };
        if (nested and inner.diag + 1 == r.diag) { // 里面那条并进来
            mem.free(self.diags.a, self.diags.list.items[inner.diag].message);
            self.diags.list.truncate(inner.diag);
        }
        self.repeat = r;
        self.repeat.diag = self.diags.list.items.len;
        const bare = elem.data != .anon_init
            and (self.bare_at == whole.begin or lexer.type_suffix(self.src[elem.span.end..]) != null);
        self.remark(
            whole,
            "an array with every element the same is '#splat(x)', or '#splat([8]T, x)' where nothing else says its type",
            self.written(whole, if (bare) fmt.alloc_print(self.a, $"#splat({r.ty}, {r.value})")
                else fmt.alloc_print(self.a, $"#splat({r.value})"))
        );
        const args = if (bare) mem.dupe(self.a, *Node, &.{ r.node.!, elem }) else mem.dupe(self.a, *Node, &.{elem});
        return self.make(whole, .{ .builtin_call = .{ .name = "splat", .args } });
    }

    // 写的就是 type（T: type、返回 type 的函数）
    fn is_type_name(n: ?*Node) bool {
        const t = n ?? return false;
        return t.data == .ident and t.data.ident == "type";
    }

    // (a: T, comptime n: usize, b: T = 1)：函数和类型构造器的参数
    fn params(self: *Parser, variadic: ?*bool) []Param {
        var out = List(Param).init(self.a);
        _ = self.expect(.l_paren);
        while (self.cur() != .r_paren and self.cur() != .eof) {
            var p = Param{};
            if (self.accept(.kw_comptime)) p.is_comptime = true;
            if (self.is_ident("noalias") and self.peek(1) == .identifier) {
                self.keyword();
                p.is_noalias = true;
            }
            if (self.cur() == .dot3) { // 变参：调用方报不支持
                while (self.cur() != .r_paren and self.cur() != .eof) _ = self.advance();
                if (variadic != null) variadic.* = true;
                break;
            }
            if ((self.cur() == .star or self.cur() == .star_star) and self.peek(1) == .identifier) // *args、**kwargs
                self.error_at(self.cur_span(), no_variadics);
            p.attrs = self.attrs();
            if (self.accept(.kw_comptime)) p.is_comptime = true; // @checked(f) comptime s: S，先后都行
            for x in p.attrs { if (x.name == "keeps") self.keeps_param = true; }
            if ((self.is_ident("mut") or self.cur() == .kw_const)
                    and self.peek(1) == .identifier
                    and self.peek(2) == .colon) {
                self.remark(
                    self.cur_span(),
                    fmt.alloc_print(
                        self.a,
                        $"a parameter takes no '{self.cur_text()}': it's never reassigned (to change it, copy it into a 'var')"
                    ),
                    .{
                        .title = "remove it",
                        .begin = self.cur_span().begin,
                        .end = self.span_of(self.pos + 1).begin,
                        .text = ""
                    }
                );
                _ = self.advance();
            }
            if (receiver(self, &p)) {
                out.push(p);
                if (!self.another(self.param_ahead())) break;
                continue;
            }
            if (go_chan(self)) |t| { // jobs <-chan int（Go）
                p.name = self.expect_ident(&p.span);
                p.ty = t;
            } else if (self.cur() == .identifier and self.peek(1) in .{ .star, .l_bracket }) { // p *Point、xs []int（Go）
                const at = self.cur_span();
                self.remark(
                    at, "a parameter is written 'NAME: TYPE'", self.written(.{ .begin = at.end, .end = at.end }, ":")
                );
                p.name = self.expect_ident(&p.span);
                p.ty = self.declared_type();
            } else if (self.cur() == .identifier and self.peek(1) == .identifier) { // int a（C）、a i32（Go）：说这里怎么写，接着解析
                const first = self.cur_span();
                const second = self.span_of(self.pos + 1);
                const type_first = type_word(self.cur_text());
                const name = if (type_first) self.text(self.pos + 1) else self.cur_text();
                const ty = if (type_first) self.cur_text() else self.text(self.pos + 1);
                self.remark(
                    first.to(second),
                    "a parameter is written 'NAME: TYPE'",
                    self.written(first.to(second), fmt.alloc_print(self.a, $"{name}: {ty}"))
                );
                if (type_first) {
                    p.ty = self.declared_type();
                    p.name = self.expect_ident(&p.span);
                } else {
                    p.name = self.expect_ident(&p.span);
                    p.ty = self.declared_type();
                }
            } else {
                p.name = self.expect_ident(&p.span);
                const maybe = optional_mark(self, "a parameter");
                if (self.cur() == .eq) p.ty = type_from_default(self, p.name, p.span) // greeting = "Hello"（TS、Python）
                else {
                    _ = self.expect(.colon);
                    if (self.cur() == .dot3) self.error_at(self.cur_span(), no_variadics); // xs: ...i32
                    p.ty = self.declared_type();
                }
                if (maybe) if (p.ty) |t| { p.ty = self.make(t.span, .{ .optional_type = t }); }
            }
            if (self.accept(.eq)) p.value = self.expr(0);
            if (p.ty) |t| {
                if (t.data == .ident and t.data.ident == "void") { // fn less(_: void, a: u32, b: u32)（Zig 的比较函数）
                    const comma = self.cur() == .comma;
                    const end = if (comma) self.span_of(self.pos + 1).begin else t.span.end;
                    self.remark(
                        p.span.to(t.span), "a parameter of type 'void' carries nothing: leave it out",
                        .{ .title = "remove it", .begin = p.span.begin, .end, .text = "" }
                    );
                    if (comma) _ = self.advance();
                    continue;
                }
            }
            out.push(p);
            if (!self.another(self.param_ahead())) break;
        }
        _ = self.expect(.r_paren);
        return out.to_owned_slice();
    }

    // 参数、字段：名字后面跟着冒号
    fn param_ahead(self: *const Parser) bool {
        return self.cur() == .identifier and self.peek(1) == .colon;
    }

    const no_variadics =
        "a function takes a fixed number of parameters: for any number of values take a slice, 'xs: []const T' (the caller writes 'f(&.{ 1, 2, 3 })')";

    fn fn_decl(self: *Parser, start: usize, is_pub: bool, at: []Attr) ?*Node {
        var is_export = false;
        var is_extern = false;
        var is_comptime = false;
        while (true) {
            if (self.cur() == .kw_comptime and self.peek(1) in .{ .kw_fn, .kw_export, .kw_extern }) {
                is_comptime = true;
                if (self.peek(1) != .kw_fn or is_export or is_extern) self.error_at(
                    self.cur_span(),
                    "a 'comptime fn' runs only while compiling: there's nothing of it to export or link to"
                );
                _ = self.advance();
            } else if (self.accept(.kw_export)) {
                is_export = true;
            } else if (self.accept(.kw_extern)) {
                is_extern = true;
                _ = self.accept(.string_lit); // extern "user32"
            } else {
                break;
            }
        }
        if (!self.expect(.kw_fn)) return null;
        var name_span = self.cur_span();
        var name: []const u8 = "";
        // operator+、operator==、operator[]、operator+=；operator() 认出来交给检查报
        if (self.is_ident("operator")
                and (self.peek(1) != .l_paren or (self.peek(2) == .r_paren and self.peek(3) == .l_paren))) {
            const s = self.pos;
            _ = self.advance();
            var op = self.cur_text();
            _ = self.advance();
            if (op == "[" and self.accept(.r_bracket)) {
                op = "[]";
            } else if (op == "[" and self.accept(.dot2) and self.expect(.r_bracket)) {
                op = "[..]";
            } else if (op == "(" and self.accept(.r_paren)) {
                op = "()";
            }
            name = fmt.alloc_print(self.a, $"operator{op}");
            name_span = self.since(s);
            if (op == "[]" and self.cur() == .eq) { // operator[]=(self, i, v)（C#、Swift、D 分开写的那种）
                self.error_at(
                    name_span.to(self.cur_span()),
                    "there's no 'operator[]=': let 'operator[]' give a pointer, 'fn operator[](self: *Self, i: usize) *T { return &…; }', and both 'a[i]' and 'a[i] = v' work"
                );
                _ = self.advance();
            }
        } else {
            name = self.expect_ident(&name_span);
        }
        if (is_extern and (name == "bs_expect" or name.starts_with("bs_expect_"))) self.note_assertion();
        const f = mem.create(self.a, FnDecl);
        f.* = .{ .name, .name_span, .is_pub, .is_export, .is_extern, .is_comptime, .attrs = at };
        var variadic = false;
        const angle = self.pos;
        const angle_fix = if (self.cur() == .lt) generic_header(self) else null;
        const names = angle_names(self);
        f.params = self.params(&variadic);
        if (names.len != 0) settle_angles(self, angle, names, f.params, angle_fix);
        self.no_callconv();
        if (variadic and is_extern) {
            f.is_variadic = true; // 变参只用来调 C（printf）
        } else if (variadic) {
            var dots = self.pos; // 只说这一处：返回类型、体照常读
            while (dots > start and self.text(dots) != "...") dots -= 1;
            self.remark(
                self.span_of(dots),
                "only an 'extern fn' (a C function) takes '...': here it's a slice ('xs: []const i32') or a tuple of any types ('args: $A')",
                null
            );
        }
        // 返回类型不能省（没有值写 void）：报一条，体照常解析
        if (self.cur() == .l_brace or self.cur() == .semicolon or self.cur() == .fat_arrow) {
            const after = self.t[self.pos - 1].end;
            const d = self.error_expected("the return type ('void' if it returns nothing)");
            if (d != null and self.cur() == .l_brace and !returns_value(self)) // 体里没有 return 值;：补 void
                self.diags.list.items[d].fix = Fix{
                    .title = "add 'void'",
                    .begin = after,
                    .end = after,
                    .text = " void"
                };
        } else {
            if (self.cur() == .minus and self.peek(1) == .gt and self.glued(self.pos)) { // fn f() -> T：别的语言的写法
                const arrow = self.pos;
                _ = self.advance();
                _ = self.advance();
                // 改法：箭头连它后面的空白去掉
                const gone = Span{ .begin = self.t[arrow].begin, .end = self.cur_span().begin };
                self.remark(
                    self.since(arrow),
                    "the return type follows the ')' directly, without '->': 'fn f(a: i32) i32'",
                    .{ .title = "remove the '->'", .begin = gone.begin, .end = gone.end, .text = "" }
                );
            } else if (self.cur() == .colon) { // fn f(): T
                const colon = self.cur_span();
                self.remark(
                    colon, "the return type follows the ')' directly, without ':': 'fn f(a: i32) i32'",
                    .{ .title = "remove the ':'", .begin = self.t[self.pos - 1].end, .end = colon.end, .text = "" }
                );
                _ = self.advance();
            }
            f.ret = go_result(self) ?? self.declared_type(); // (T, error)
            // 类型函数只在编译期跑：参数都是编译期的，不用每个写 comptime（2026-12-26 自己定的）
            if (f.ret) |r| if (is_type_name(r)) {
                for *p in f.params { p.is_comptime = p.is_comptime or !is_type_name(p.ty); } // T: type 自己就是
            }
        }
        if (self.is_ident("where")) { // where T: Shape, W: io.Writer；where T: Hash + Eq 拆成同一个 T 的几项
            self.keyword();
            var items = List(WhereItem).init(self.a);
            while (true) {
                const s = self.pos;
                const subject = self.postfix(self.primary(no_init), no_init);
                if (self.cur() == .l_brace and self.t[s].kind == .l_paren) { // where (R == C)：值之间的条件
                    self.remark(
                        subject.span,
                        "'where' says what a type must have ('where T: Shape'); a condition between values goes first in the body: 'if (R != C) #compile_error(\"…\");'",
                        null
                    );
                    break;
                }
                _ = self.expect(.colon);
                while (true) {
                    const iface = self.type_expr();
                    items.push(.{ .subject, .iface, .span = self.since(s) });
                    if (!self.accept(.plus)) break;
                }
                if (!self.accept(.comma)) break;
            }
            f.where = items.to_owned_slice();
        }
        if (self.cur() == .fat_arrow) {
            const arrow = self.cur_span();
            _ = self.advance();
            _ = self.expr(0);
            const end = self.cur_span();
            if (self.expect(.semicolon)) {
                var fix: ?Fix = null;
                if (f.ret) |ret| {
                    const body = self.cut(arrow.end, end.end);
                    const prefix = if (ret.data == .ident and ret.data.ident == "void") "{ " else "{ return ";
                    const text = fmt.alloc_print(self.diags.a, $"{prefix}{body.trim_start()} }}");
                    fix = .{
                        .title = "write the function body explicitly",
                        .begin = arrow.begin,
                        .end = end.end,
                        .text
                    };
                }
                self.remark(arrow, "a named function needs a body; use '{ return value; }'", fix);
            }
        } else if (self.cur() == .l_brace) {
            f.body = self.block();
        } else {
            _ = self.expect_what(.semicolon, "a function body or ';'");
        }
        return self.make(self.since(start), .{ .fn_decl = f });
    }

    // ------------------------------------------------------------ 语句

    // { var g = self.lock.lock(); defer g.deinit(); … }：括一块是为了早点放锁，说只锁一段怎么写。不是这种的是 null
    fn locked_part(self: *const Parser) ?[]const u8 {
        const rest = self.src[self.cur_span().begin as usize ..];
        const first = rest[0 .. rest.index_of(";") ?? return null];
        const from = first.index_of("= ") ?? return null;
        const lock = first[from + 2 ..].strip_suffix(".lock()") ?? return null;
        return fmt.alloc_print(
            self.a,
            $"standalone blocks are not supported; to hold a lock for a few statements only: '{lock}.with_lock(|| => {{ … }})'"
        );
    }

    // 一次跳过整个旧写法，避免内部的 break 再次报错。
    fn reject_block(self: *Parser, start: usize, message: []const u8) *Node {
        self.error_at(self.cur_span(), message);
        self.recover_stmt(self.pos);
        self.silenced = true; // 这一句是坏的：后面接不上的不再报
        return self.make(self.since(start), .{ .block = .{ .stmts = &.{} } });
    }

    pub fn block(self: *Parser) *Node {
        const start = self.pos;
        const opened = self.expect(.l_brace); // 漏了的：后面的不当里面的读，跳过整句
        self.blocks += 1;
        defer self.blocks -= 1;
        var stmts = List(*Node).init(self.a);
        while (opened and self.cur() != .r_brace and self.cur() != .eof) {
            const before = self.pos;
            if (self.stmt()) |s| stmts.push(s);
            if (self.silenced) self.recover_stmt(before);
            if (self.pos == before) _ = self.advance();
        }
        _ = self.expect(.r_brace);
        return self.make(self.since(start), .{ .block = .{ .stmts = stmts.to_owned_slice() } });
    }

    fn assign_expr(self: *Parser) *Node {
        const start = self.pos;
        const outer = self.field_value;
        self.field_value = false; // 这里的 a.b = 1 是赋值
        defer self.field_value = outer;
        const lhs = self.expr(0);
        if (is_assign_op(self.cur())) {
            const op = self.cur();
            _ = self.advance();
            const rhs = self.expr(0);
            return self.make(self.since(start), .{ .assign = .{ .op, .lhs, .rhs } });
        }
        return lhs;
    }

    // 语句的体（if / while / for 的分支）：块，或者一条赋值 / 表达式
    pub fn branch(self: *Parser) *Node {
        if (self.cur() == .kw_return) if (go_return(self, self.pos)) |x| return x; // if (c) return 0, ErrEmpty
        return if (self.cur() == .l_brace) self.block() else self.assign_expr();
    }

    // Rust、Kotlin 的 if c { a } else { b }：块里只有一个值、后面没有分号。这里块没有值：是这种写法时给右花括号的下标。
    // 里面有分号、赋值的，以调用、块结尾的（多半只是漏了分号）不算
    fn value_block_end(self: *const Parser) ?usize {
        if (self.cur() != .l_brace) return null;
        switch (self.kind_at(self.pos + 1)) {
            .r_brace, .kw_return, .kw_break, .kw_continue, .kw_const, .kw_var, .kw_defer, .kw_errdefer, .kw_if,
            .kw_while, .kw_for, .kw_switch => return null,
            else => {},
        }
        var depth: usize = 0;
        var i = self.pos + 1;
        while (i < self.t.len) : (i += 1) {
            const k = self.t[i].kind;
            if (k == .eof or k == .semicolon or is_assign_op(k)) return null;
            if (k == .l_brace or k == .dot_brace or k == .l_paren or k == .l_bracket) depth += 1;
            if (k == .r_paren or k == .r_bracket) {
                if (depth == 0) return null;
                depth -= 1;
            }
            if (k == .r_brace) {
                if (depth == 0) break;
                depth -= 1;
            }
        }
        if (i >= self.t.len) return null;
        const last = self.t[i - 1].kind;
        if (last == .r_paren or last == .r_brace) return null;
        return i;
    }

    // if 的分支：同 branch；别的语言里当值用的块（{ a }）说这里怎么写、带改法，照里面那个值接着解析（后面不再连带报错）
    fn if_branch(self: *Parser) *Node {
        const end = self.value_block_end() ?? return self.branch();
        const whole = self.span_of(self.pos).to(self.span_of(end));
        self.remark(
            whole,
            "a block has no value here (its last line isn't its result): write the value without the braces, 'if (cond) a else b'",
            self.written(whole, self.text_of(self.pos + 1, end))
        );
        _ = self.advance();
        const value = self.expr(0);
        _ = self.expect(.r_brace);
        return value;
    }

    pub fn stmt(self: *Parser) ?*Node {
        const start = self.pos;
        const outer = self.stmt_from;
        self.stmt_from = start;
        defer self.stmt_from = outer;
        if (self.is_ident("inline") and self.peek(1) == .kw_for) { // Zig 的 inline for
            const word = self.cur_span();
            _ = self.advance();
            self.remark(
                word,
                "leave 'inline' out: a 'for' over a tuple, over types or over what '#fields' gives is written out once for each of them by itself",
                self.written(.{ .begin = word.begin, .end = self.cur_span().begin }, "")
            );
            return self.stmt();
        }
        if (foreign_stmt(self, start)) |x| return x;
        if (oo_stmt(self, start) ?? go_stmt(self) ?? c_decl(self, start) ?? go_error(self, start)) |x| return x; // std::vector<int> v;、int *p = &x;、x, err := f()
        if (self.cur() == .kw_return) if (go_return(self, start)) |x| return x; // return x, nil
        switch (self.cur()) {
            .kw_const, .kw_var => return self.var_decl(start, false, &.{}, false),
            .kw_defer, .kw_errdefer => {
                const on_error = self.cur() == .kw_errdefer;
                _ = self.advance();
                const at = self.cur_span();
                const capture = if (self.cur() == .pipe) self.capture() else null;
                if (capture != null and !on_error)
                    _ = self.report(
                        at,
                        fmt.alloc_print(
                            self.diags.a,
                            $"a 'defer' has nothing to capture: 'errdefer |e| …' gets the error the function leaves with"
                        )
                    );
                const body = deferred_func(self) ?? self.branch();
                if (!ends_with_block(body)) _ = self.expect(.semicolon);
                return self.make(self.since(start), .{ .defer_stmt = .{
                    .body,
                    .on_error = on_error or capture != null,
                    .capture
                } });
            },
            .semicolon => {
                _ = self.advance();
                return null;
            },
            .kw_comptime => {
                const k1 = self.peek(1);
                if (k1 == .kw_var or k1 == .kw_const) { // comptime var / comptime const
                    _ = self.advance();
                    const d = self.var_decl(start, false, &.{}, false);
                    if (d != null) {
                        switch (d.data) {
                            .var_decl => |v| v.is_comptime = true,
                            else => {},
                        }
                    }
                    return d;
                }
                if (k1 == .kw_for or k1 == .kw_while) { // comptime for f in #fields(T)（D、C++ 的 template for、Zig 的 inline for）
                    const word = self.cur_span();
                    _ = self.advance();
                    self.remark(
                        word,
                        "a loop takes no 'comptime': one over reflection ('for f in #fields(T)') is unrolled anyway; work done only while compiling goes in 'comptime { … }'",
                        self.written(.{ .begin = word.begin, .end = self.cur_span().begin }, "")
                    );
                    return self.stmt();
                }
                if (k1 == .kw_if) { // comptime if (…) …;（C++ 的 if constexpr、Zig 的 comptime if）
                    const word = self.cur_span();
                    _ = self.advance();
                    self.remark(
                        word,
                        "an 'if' takes no 'comptime': when its condition is known while compiling only the branch it picks is compiled anyway",
                        self.written(.{ .begin = word.begin, .end = self.cur_span().begin }, "")
                    );
                    return self.stmt();
                }
                if (k1 == .l_brace) { // comptime { … }
                    _ = self.advance();
                    const b = self.block();
                    return self.make(self.since(start), .{ .comptime_expr = b });
                }
            },
            .annotation => { // 局部变量、循环的属性：@align(64) var buf、@unroll(4) for (…)
                if (zig.builtin(self.cur_text()) != null) { // @memcpy(a, b);
                    const e = self.assign_expr();
                    _ = self.expect(.semicolon);
                    return e;
                }
                const at = self.attrs();
                if (self.cur() == .kw_const or self.cur() == .kw_var) return self.var_decl(start, false, at, false);
                const e = self.assign_expr();
                switch (e.data) {
                    .while_loop => |w| w.attrs = at,
                    .for_loop => |f| f.attrs = at,
                    else => {
                        if (at.len > 0) self.error_at(at[0].span, "attributes go on declarations and loops");
                    },
                }
                if (!ends_with_block(e)) _ = self.expect(.semicolon);
                return e;
            },
            else => {},
        }
        if (self.cur() == .kw_fn and self.peek(1) == .identifier) { // 函数里面声明函数：整个读过去，说放哪
            const at = self.span_of(self.pos + 1);
            const name = self.cut(at.begin, at.end);
            _ = self.fn_decl(start, false, &.{});
            self.remark(
                at,
                fmt.alloc_print(
                    self.a,
                    $"a function isn't declared inside another one: put '{name}' outside, or make it a lambda, 'const {name} = |x: T| => …;'"
                ),
                null
            );
            return self.make(self.since(start), .{ .block = .{ .stmts = &.{} } });
        }
        if (self.is_ident("static") and (self.peek(1) == .kw_var or self.peek(1) == .kw_const)) {
            const word = self.cur_span();
            self.remark(
                word,
                "there's no 'static' inside a function: a variable that outlives the call is declared outside it, at the top of the file",
                .{
                    .title = "remove 'static'",
                    .begin = word.begin,
                    .end = self.span_of(self.pos + 1).begin,
                    .text = ""
                }
            );
            _ = self.advance();
            return self.stmt();
        }
        if (foreign_decl(self, start)) |d| return d;
        const e = self.assign_expr();
        if (self.cur() == .r_brace and self.blocks > 1 and just_a_value(e)) { // catch |e| { log(e); 0 }（Rust、Kotlin）：最后一行当结果
            self.error_with(
                e.span,
                "a block has no value of its own (its last line isn't its result): in a function or a lambda write 'return', anywhere else set a 'var' before the block and assign it here",
                null
            );
            return e;
        }
        if (!ends_with_block(e)) _ = self.expect(.semicolon);
        return e;
    }

    // ------------------------------------------------------------ 表达式

    pub fn expr(self: *Parser, flags: u32) *Node {
        const start = self.pos;
        const e = self.binary(1, flags);
        return if (self.cur() == .question
            and self.peek(1) != .colon
            and !passes_up(self)) ternary(self, start, e, flags)
            else e;
    }

    // not 只在同一行的 not in 里当关键字。查询的 from … in 仍由 query 处理。
    pub fn at_membership(self: *const Parser) bool {
        return self.is_ident("in")
            or (self.is_ident("not")
                and !self.newline_before()
                and self.is_ident_at(1, "in")
                and !self.t[self.pos + 1].newline_before);
    }

    fn binary(self: *Parser, min_prec: i32, flags: u32) *Node {
        const start = self.pos;
        if (self.is_ident("await") and self.peek(1) == .identifier and !self.t[self.pos + 1].newline_before) {
            const word = self.cur_span();
            self.remark(word, "there's no 'await' here: a call already waits for its result", .{
                .title = "remove 'await'", .begin = word.begin, .end = self.t[self.pos + 1].begin, .text = ""
            });
            _ = self.advance();
        }
        if (go_make(self)) |x| return self.binary_rest(x, start, min_prec, flags); // make(map[string]int)
        if (self.is_ident("new") and self.peek(1) == .identifier) // new Point(1, 2)
            if (made_new(self, start)) |x| return self.binary_rest(x, start, min_prec, flags);
        // comptime a == b：管到比较为止（and / or 另一边不管）；在更紧的运算符右边时照那边的优先级停
        if (self.cur() == .kw_comptime) {
            _ = self.advance();
            const e = self.binary(#max(min_prec, prec_cmp), flags);
            const whole = self.make(self.since(start), .{ .comptime_expr = e });
            return self.binary_rest(whole, start, min_prec, flags);
        }
        // Fn(A) R 当值（const Task = Fn() !void;、List(Fn() !void)）：按类型解析，不然 Fn() 成了调用、后面的 !R 成了错误集
        var lhs = if (self.is_ident("Fn") and self.peek(1) == .l_paren) self.fn_type(true) else self.as_expr(flags);
        if (macro_call(self)) |how| {
            const name = self.text(self.pos - 1);
            if (name in .{ "println", "print", "eprintln", "eprint" }) { // println!("{}", x)：换了名字，格式串由检查器接着改
                const at = self.span_of(self.pos - 1).to(self.cur_span());
                self.remark(at, how, self.written(at, fmt.alloc_print(self.a, $"io.{name}")));
                self.silenced = true;
                const n = self.unsupported(start, how);
                self.silenced = false;
                return self.make(n.span, .error_node);
            }
            return self.unsupported(start, how);
        }
        if (self.cur() == .bang and !self.newline_before() and !bang_word(self)) lhs = no_error_set(self, start); // !T 当值
        return self.binary_rest(lhs, start, min_prec, flags);
    }

    // 左边有了，接着看后面的运算符
    fn binary_rest(self: *Parser, first: *Node, start: usize, min_prec: i32, flags: u32) *Node {
        var lhs = first;
        while (true) {
            // 以块结尾的后面换了行：下一行是新的语句，不接成二元运算
            if (ends_with_block(lhs) and self.newline_before()) return lhs;
            const k = self.cur();
            if (min_prec <= prec_cmp and self.is_ident("is")) {
                const op_span = self.cur_span();
                self.keyword();
                const not = self.is_ident("not") and !self.newline_before();
                if (not) self.keyword();
                const rhs = self.type_expr();
                if (self.cur() == .question and self.glued(self.pos - 1)) { // x is v?：Swift 的 case let v?
                    self.error_at(
                        self.cur_span(),
                        "what's in an optional is named with 'if (x) |v| …' ('while (x) |v| …'); among other conditions 'is' wants its type: 'if (ready and x is T v) …'"
                    );
                    _ = self.advance();
                }
                lhs = self.make(self.since(start), .{ .binary = .{ .op = .kw_is, .op_span, .lhs, .rhs } });
                if (not) {
                    if (self.cur() == .identifier and self.peek(1) in .{ .r_paren, .kw_or } and !self.newline_before())
                        self.error_at(
                            self.cur_span(),
                            "'is not' has nothing to give a name to; the value is taken out with 'if (x is T name) { … }', or 'const name = if (x is T v) v else return;'"
                        );
                    lhs = self.make(self.since(start), .{ .unary = .{ .op = .bang, .operand = lhs } }); // x is not T 就是 !(x is T)
                } else if (self.cur() == .identifier
                        and !self.newline_before()
                        and !self.at_membership()
                        and !self.is_ident("is")) {
                    const name = mem.create(self.a, Capture); // x is T 名字
                    name.* = .{ .name = self.text(self.pos), .span = self.cur_span() };
                    _ = self.advance();
                    lhs = self.make(self.since(start), .{ .is_bind = .{ .is = lhs, .name } });
                } else if (barred_name(self)) |name| {
                    lhs = self.make(self.since(start), .{ .is_bind = .{ .is = lhs, .name } });
                }
                reject_chained_comparison(self);
                continue;
            }
            if (k == .pipe and self.capture_ahead() != null) return lhs; // .px |v| => …：不是按位或
            // n++ 后面换了行（Go 不写分号）：是自增，不是和下一行接起来
            if (k == .plus_plus and self.glued(self.pos - 1) and self.t[self.pos + 1].newline_before) {
                self.error_with(
                    self.cur_span(), "there's no 'i++' here: write 'i += 1'", self.written(self.cur_span(), " += 1;")
                );
                _ = self.advance();
                return lhs;
            }
            const symbolic = k == .u_in or k == .u_notin;
            if (min_prec <= prec_cmp and (symbolic or self.at_membership())) {
                const op_start = self.pos;
                const negated = k == .u_notin or self.is_ident("not");
                if (symbolic) {
                    _ = self.advance();
                } else {
                    if (negated) self.keyword();
                    self.keyword();
                }
                const op_span = self.since(op_start);
                self.listing = self.cur() == .dot_brace; // x in .{ 1, in [5..9] }：列出的里面能有区间
                const set = if (self.interval_ahead()) self.interval(false) else self.binary(prec_cmp + 1, flags);
                self.check_interval_end();
                if (set.data != .range) self.needs.contains = true;
                if (symbolic and set.data != .range) {
                    // 既有类型和模块仍可重载数学符号。区间不是普通值，直接走成员判断。
                    lhs = self.make(self.since(start), .{ .binary = .{ .op = k, .op_span, .lhs, .rhs = set } });
                } else {
                    lhs = self.make(self.since(start), .{ .in_expr = .{ .value = lhs, .set, .op_span, .negated } });
                }
                reject_chained_comparison(self);
                continue;
            }
            var glyphs: usize = 0;
            if (logic_word(self, &glyphs)) |word| { // a && b、a || b、a orelse b：说这里怎么写，照 and / or / ?? 接着解析
                const p = binary_prec(word);
                if (p < min_prec) return lhs;
                const op_start = self.pos;
                for _ in [0..glyphs) { _ = self.advance(); }
                const op_span = self.since(op_start);
                const here = if (word == .kw_and) "and" else if (word == .kw_or) "or" else "??";
                self.remark(
                    op_span,
                    fmt.alloc_print(self.a, $"'{self.cut(op_span.begin, op_span.end)}' is written '{here}' here"),
                    self.written(op_span, here)
                );
                const rhs = if (word == .question2 and self.cur() == .l_brace) self.block()
                    else self.binary(p + 1, flags);
                lhs = self.make(self.since(start), .{ .binary = .{ .op = word, .op_span, .lhs, .rhs } });
                continue;
            }
            const prec = binary_prec(k);
            if (prec == 0 or prec < min_prec) return lhs;
            if (k == .u_otimes or k == .u_times or k == .u_cdot or k == .u_approx) self.needs.math_ops = true;
            if (k == .kw_catch) { // e catch b / e catch |err| b
                const op_span = self.cur_span();
                _ = self.advance();
                const cap: ?*Capture = if (self.starts_capture()) self.capture() else null;
                const rhs = if (self.cur() == .l_brace) self.block() else self.binary(prec + 1, flags);
                lhs = self.make(self.since(start), .{ .catch_expr = .{ .lhs, .rhs, .capture = cap, .op_span } });
                continue;
            }
            const op_span = self.cur_span();
            // -x ** 2：数学上是 -(x²)，这里前缀先结合会成 (-x)²，两种都可能是想要的，要写括号（同 JavaScript）
            if (k == .star_star
                    and lhs.data == .unary
                    and (self.t[start].kind == .minus or self.t[start].kind == .minus_percent)) {
                self.error_at(
                    lhs.span, "write '(-x) ** n' or '-(x ** n)': a minus sign right before '**' is ambiguous"
                );
            }
            _ = self.advance();
            if ((k == .eq_eq or k == .bang_eq) and self.cur() == .eq and self.glued(self.pos - 1)) { // a === b、a !== b
                const both = op_span.to(self.cur_span());
                self.remark(
                    both,
                    if (k == .eq_eq) "'===' is written '==' here" else "'!==' is written '!=' here",
                    self.written(both, if (k == .eq_eq) "==" else "!=")
                );
                _ = self.advance();
            }
            const rhs = if (k == .question2 and self.cur() == .l_brace) self.block()
                else self.binary(if (right_assoc(k)) prec else prec + 1, flags);
            if (k in .{ .eq_eq, .bang_eq } and (lhs.data == .istring or rhs.data == .istring))
                self.needs.panic_text = true; // $"{x}" == s
            lhs = self.make(self.since(start), .{ .binary = .{ .op = k, .op_span, .lhs, .rhs } });
            if (prec == prec_cmp) reject_chained_comparison(self);
        }
    }

    fn as_expr(self: *Parser, flags: u32) *Node {
        const start = self.pos;
        var e = self.prefix(flags);
        while (self.cur() == .kw_as) {
            _ = self.advance();
            const t = self.type_expr();
            e = self.make(self.since(start), .{ .as_expr = .{ .value = e, .ty = t } });
        }
        return e;
    }

    pub fn prefix(self: *Parser, flags: u32) *Node {
        const start = self.pos;
        switch (self.cur()) {
            .minus, .minus_percent, .bang, .tilde, .amp, .caret => { // ^n：从末尾数（只在下标里，语义层查）
                const op = self.cur();
                _ = self.advance();
                if (op == .amp and self.is_ident("mut") and !self.newline_before()) { // &mut x（Rust）：去掉 mut 接着解析
                    const next = self.peek(1);
                    if (next == .identifier or next == .l_bracket or next == .kw_self_type) {
                        const at = self.cur_span();
                        self.remark(
                            at, "'&mut x' is written '&x' here: the pointer can write when 'x' is a 'var'",
                            .{
                                .title = "remove 'mut'",
                                .begin = at.begin,
                                .end = self.span_of(self.pos + 1).begin,
                                .text = ""
                            }
                        );
                        _ = self.advance();
                    }
                }
                const e = self.prefix(flags);
                return self.make(self.since(start), .{ .unary = .{ .op, .operand = e } });
            },
            .kw_comptime => { // comptime f(…)：编译期算
                _ = self.advance();
                const e = self.prefix(flags);
                return self.make(self.since(start), .{ .comptime_expr = e });
            },
            .kw_try => { // try x
                if (self.peek(1) == .l_brace) return try_block(self, start);
                _ = self.advance();
                const e = self.prefix(flags);
                return self.make(self.since(start), .{ .try_expr = e });
            },
            .star, .star_star, .question, .question2 => return self.type_prefix(),
            .l_bracket => {
                if (self.peek(1) == .r_bracket and self.peek(2) in .{
                    Tok.comma, Tok.semicolon, Tok.r_paren, Tok.r_brace, Tok.eof
                }) { // = []：别的语言的空列表
                    const amp = self.pos > 0 and self.kind_at(self.pos - 1) == .amp; // &[]：前面的 & 已经有了
                    const whole = self.cur_span().to(self.span_of(self.pos + 1));
                    self.remark(
                        whole, "an empty array or slice is '&.{}' here (a List that grows is 'List(T).init(a)')",
                        self.written(whole, if (amp) ".{}" else "&.{}")
                    );
                    self.pos += 2;
                    const none = self.make(whole, .{ .anon_init = &.{} });
                    if (amp) return none;
                    return self.make(whole, .{ .unary = .{ .op = .amp, .operand = none } });
                }
                if (comprehension(self, self.pos)) |n| return n;
                if (range_alone(self, self.pos)) |n| return n;
                if (list_in_brackets(self)) |close| { // [1, 2, 3]（别的语言的数组）：报一条、带改法，照 .{ 1, 2, 3 } 接着解析
                    const whole = self.cur_span().to(self.span_of(close));
                    const inner = self.cut(self.cur_span().end, self.t[close].begin);
                    // 元素都是同一种字面量的，改法带上类型（[_]i32{ … }）；别的写 .{ … }
                    var first = same_kind(null, self.peek(1));
                    var i = self.pos + 1;
                    while (i < close and first != null) : (i += 1) {
                        if (i % 2 != self.pos % 2) first = same_kind(first, self.t[i].kind)
                        else if (self.t[i].kind != .comma) first = null;
                    }
                    const same = first != null;
                    const elem = if (first == .int_lit) "i32" else if (first == .float_lit) "f64" else "[]const u8";
                    const rows = rows_in_brackets(self, close);
                    if (rows != null) for *t in self.t[self.pos + 1 .. close] { // 里面的一行行也照 .{ … } 读，不再各报一条
                        if (t.kind == .l_paren or t.kind == .l_bracket) t.kind = .dot_brace
                        else if (t.kind == .r_paren or t.kind == .r_bracket) t.kind = .r_brace;
                    };
                    const text = if (rows) |r| r
                        else if (same) fmt.alloc_print(self.a, $"[_]{elem}{{ {inner.trim()} }}")
                        else fmt.alloc_print(self.a, $".{{ {inner.trim()} }}");
                    self.remark(
                        whole,
                        "an array is written with its type in front, '[_]i32{ 1, 2, 3 }' (just '.{ 1, 2, 3 }' where the type is known)",
                        self.written(whole, text)
                    );
                    self.mark_broken(); // 照 .{ … } 接着解析，类型多半落不上：这条语句里连带的不报
                    self.t[self.pos].kind = .dot_brace;
                    self.t[close].kind = .r_brace;
                    const list = self.postfix(self.primary(flags), flags);
                    self.mend();
                    return list;
                }
                return self.postfix(counted_literal(self, self.type_prefix(), flags), flags); // [3]u8{ … }、[]int{ … }
            },
            else => return self.postfix(self.primary(flags), flags),
        }
    }

    pub fn declared_type(self: *Parser) *Node {
        const start = self.pos;
        if (self.cur() == .l_brace and self.peek(1) == .identifier and self.peek(2) == .colon) { // pos: { x: f32 }（TypeScript）
            const at = self.cur_span();
            self.remark(at, "a type made of fields is written 'struct { … }'", self.written(at, "struct {"));
            self.pos -= 1; // container_type 从 struct 这个词算起，{ 前面那个记号代替它
            return self.container_type(.struct_, false);
        }
        var lhs = foreign_suffix(self, start, self.type_expr());
        while (self.cur() == .pipe) {
            const op_span = self.cur_span();
            _ = self.advance();
            const rhs = self.type_expr();
            lhs = self.make(self.since(start), .{ .binary = .{ .op = .pipe, .op_span, .lhs, .rhs } });
        }
        return lhs;
    }

    // 类型：*T、[*]T、[]T、[N]T、?T，或者名字 / 成员路径
    pub fn type_expr(self: *Parser) *Node {
        if (self.is_ident("Fn") and self.peek(1) == .l_paren) return self.fn_type(true); // Fn(A, B) R
        switch (self.cur()) {
            .star, .star_star, .l_bracket, .question, .question2, .bang, .kw_fn => return self.type_prefix(),
            .amp => return foreign_reference(self),
            .kw_const => return foreign_const(self),
            else => {
                const start = self.pos;
                const outer = self.in_type;
                self.in_type = true;
                const t = angle_arguments(self, start, self.postfix(self.primary(no_init), no_init)); // Map<string, User>
                self.in_type = outer;
                if (self.cur() == .bang and !self.newline_before()) return no_error_set(self, start); // !T
                return t;
            },
        }
    }

    // Fn(A, B) R / fn (A, B) R
    // fn cmp(…) callconv(.C) c_int（Zig 的）：这里 extern、export、*fn 本来就照 C 的约定调，说一句、跳过去
    fn no_callconv(self: *Parser) void {
        if (!self.is_ident("callconv") or self.peek(1) != .l_paren) return;
        const from = self.pos;
        self.go(closes_at(self, self.pos + 1) + 1);
        self.remark(
            self.since(from),
            "leave the calling convention out: what C calls or is called from C ('extern fn', 'export fn', a '*fn') already follows C's",
            .{ .title = "remove 'callconv(…)'", .begin = self.t[from].begin, .end = self.cur_span().begin, .text = "" }
        );
    }

    fn fn_type(self: *Parser, closure: bool) *Node {
        const start = self.pos;
        const bars = self.in_bars;
        _ = self.advance(); // Fn / fn
        self.in_bars = false; // 括号里的 | 照旧是“几种之一”
        var ps = List(*Node).init(self.a);
        var names = List(Span).init(self.a);
        _ = self.expect(.l_paren);
        var variadic = false;
        while (self.cur() != .r_paren and self.cur() != .eof) {
            if (self.cur() == .dot3) { // *fn (i32, ...) i32：指着 C 的变参函数
                if (closure)
                    self.error_at(
                        self.cur_span(),
                        "an 'Fn' takes a fixed number of arguments; '...' goes in a pointer to a C function, '*fn (i32, ...) i32'"
                    );
                _ = self.advance();
                variadic = !closure;
                break;
            }
            if (self.cur() == .identifier and self.peek(1) == .colon) { // Fn(line: u32) bool
                while (names.items.len < ps.items.len) names.push(.{});
                names.push(self.cur_span());
                self.go(self.pos + 2);
            } else if (names.items.len > 0) names.push(.{});
            ps.push(self.declared_type());
            if (!self.accept(.comma)) break;
        }
        _ = self.expect(.r_paren);
        self.in_bars = bars;
        const ptypes = ps.to_owned_slice();
        self.no_callconv();
        if (self.cur() == .minus and self.peek(1) == .gt and self.glued(self.pos)) { // Fn(i32) -> i32
            const arrow = self.pos;
            _ = self.advance();
            _ = self.advance();
            self.remark(
                self.since(arrow),
                "the result type follows the ')' directly, without '->': 'Fn(i32) i32'",
                .{ .title = "remove the '->'", .begin = self.t[arrow].begin, .end = self.cur_span().begin, .text = "" }
            );
        }
        const ret = if (self.in_bars) self.type_expr() else self.declared_type(); // |f: *fn (A) R| 的 | 是参数写完了，不是 R | …
        return self.make(self.since(start), .{ .fn_type = .{
            .params = ptypes,
            .ret,
            .closure,
            .variadic,
            .names = names.to_owned_slice()
        } });
    }

    // 分支开头既可捕获也可直接给一个回调。只看同一层的结束竖线，不吃掉任何记号。
    fn starts_capture(self: *const Parser) bool {
        if (self.cur() != .pipe) return false;
        var depth: i32 = 0;
        var i = self.pos + 1;
        while (i < self.t.len) : (i += 1) {
            const k = self.t[i].kind;
            if (depth == 0) {
                if (k == .pipe) return i + 1 >= self.t.len or self.kind_at(i + 1) != .fat_arrow;
                if (k == .semicolon or k == .eof or k == .fat_arrow) break;
            }
            depth += bracket_delta(k);
            if (depth < 0) break;
        }
        return true;
    }

    // |x| !void => …、|x| -> i32 { … }、|x| i32 { … }，或者箭头后面的（|| => !void { … }，after_arrow）：
    // 别的语言里 lambda 能写返回类型。说一句、跳过去
    fn result_written(self: *Parser, after_arrow: bool) void {
        if (self.cur() in .{ .fat_arrow, .l_brace, .eof }) return;
        const rust = self.cur() == .minus and self.peek(1) == .gt;
        if (after_arrow and self.cur() != .bang) return; // => T{ … } 是给一个 T 的值
        var i = self.pos;
        var depth: i32 = 0;
        while (i < self.t.len and i < self.pos + 24) : (i += 1) {
            const k = self.t[i].kind;
            const body = k == .l_brace and i > self.pos and self.kind_at(i + 1) not in .{ .dot, .r_brace }; // T{ .x = 1 }、T{} 是值
            if (depth == 0 and (k == .fat_arrow or k == .l_brace and (rust or body))) break;
            if (k in .{ .semicolon, .eof, .l_brace }) return;
            depth += bracket_delta(k);
            if (depth < 0 or (depth == 0 and k == .comma)) return;
        }
        if (i >= self.t.len or i >= self.pos + 24) return;
        const whole = self.cur_span().to(self.span_of(i - 1));
        self.remark(
            whole, "a lambda's result type isn't written: it comes from its body, or from what takes the lambda",
            self.written(
                .{ .begin = whole.begin, .end = self.t[i].begin },
                if (!after_arrow and self.t[i].kind == .l_brace) "=> " else ""
            )
        );
        self.pos = i;
        if (!after_arrow and self.t[i].kind == .l_brace) { // 接着是体：当写了箭头
            self.pos = i - 1;
            self.t[self.pos].kind = .fat_arrow;
        }
    }

    // lambda 在参数后统一写箭头，循环和条件里的捕获没有箭头。
    fn lambda(self: *Parser) *Node {
        const start = self.pos;
        const lparams = self.lambda_params();
        self.result_written(false);
        if (self.accept(.fat_arrow)) (self.result_written(true)) else {
            // 在参数末尾补上箭头，继续分析原函数体，供编辑器和 basalt fix 批量迁移。
            const at = self.t[self.pos - 1].end;
            const text = if (at == self.cur_span().begin) " => " else " =>";
            self.remark(
                self.cur_span(), if (self.cur() == .l_brace) "a lambda's body comes after '=>': '|x| => { … }'"
                    else "expected '=>' after lambda parameters",
                .{ .title = "add '=>' after lambda parameters", .begin = at, .end = at, .text }
            );
        }
        const body = if (self.cur() == .l_brace) self.block() else self.lambda_line();
        return self.make(self.since(start), .{ .lambda = .{ .params = lparams, .body } });
    }

    // lambda 不带花括号的体：一个值，或者一句赋值（|s, _| => s.page = .list，同 switch 的一支）
    fn lambda_line(self: *Parser) *Node {
        const start = self.pos;
        const outer = self.lambda_body;
        self.lambda_body = true;
        const lhs = self.expr(0);
        self.lambda_body = outer;
        if (!is_assign_op(self.cur())) return lhs;
        const op = self.cur();
        _ = self.advance();
        const rhs = self.expr(0);
        return self.make(self.since(start), .{ .assign = .{ .op, .lhs, .rhs } });
    }

    // |a, b: i32, .{ .x, .y }| / ||：lambda 和模糊测试块的参数
    fn lambda_params(self: *Parser) []LambdaParam {
        var ps = List(LambdaParam).init(self.a);
        if (self.accept(.pipe2)) return &.{};
        const outer = self.in_bars;
        self.in_bars = true;
        defer self.in_bars = outer;
        _ = self.expect(.pipe);
        while (self.cur() != .pipe and self.cur() != .eof) {
            const c = mem.create(self.a, Capture);
            c.* = .{};
            self.capture_item(c);
            var p = LambdaParam{ .pattern = c };
            if (self.accept(.colon)) p.ty = self.type_expr();
            ps.push(p);
            if (!self.accept(.comma)) break;
        }
        _ = self.expect(.pipe);
        return ps.to_owned_slice();
    }

    fn type_prefix(self: *Parser) *Node {
        const start = self.pos;
        switch (self.cur()) {
            .star => {
                _ = self.advance();
                if (self.is_ident("mut") and (self.peek(1) == .identifier or self.peek(1) == .l_bracket)) { // Rust 的 *mut T
                    self.remark(
                        self.cur_span(),
                        "a pointer you can write through is just '*T' ('*const T' is the read-only one)",
                        .{
                            .title = "remove it",
                            .begin = self.cur_span().begin,
                            .end = self.span_of(self.pos + 1).begin,
                            .text = ""
                        }
                    );
                    _ = self.advance();
                }
                pointer_align(self);
                const is_const = self.accept(.kw_const);
                const is_volatile = self.accept(.kw_volatile); // *const volatile T：照 Zig 的顺序
                const elem = self.type_expr();
                return self.make(self.since(start), .{ .ptr_type = .{
                    .elem,
                    .is_const,
                    .many = false,
                    .is_volatile
                } });
            },
            .star_star => { // **T：词法按幂切成一个记号，在类型里是两层指针 *(*T)
                const sp = self.cur_span();
                _ = self.advance();
                const is_const = self.accept(.kw_const);
                const is_volatile = self.accept(.kw_volatile);
                const elem = self.type_expr();
                const inner = self.make(.{ .begin = sp.begin + 1, .end = self.since(start).end }, .{ .ptr_type = .{
                    .elem,
                    .is_const,
                    .many = false,
                    .is_volatile
                } });
                return self.make(self.since(start), .{ .ptr_type = .{
                    .elem = inner,
                    .is_const = false,
                    .many = false
                } });
            },
            .question => {
                _ = self.advance();
                if (self.cur() == .bang)
                    self.error_at(
                        self.since(start), "write '!?T' (it may fail; on success there may be no value), not '?!T'"
                    );
                const elem = self.type_expr();
                return self.make(self.since(start), .{ .optional_type = elem });
            },
            .question2 => { // ??T：词法把两个问号切成了一个记号，在类型里是两层可空
                _ = self.advance();
                const elem = self.type_expr();
                const inner = self.make(self.since(start), .{ .optional_type = elem });
                return self.make(self.since(start), .{ .optional_type = inner });
            },
            .bang => { // !T：可能出错的 T
                _ = self.advance();
                const elem = self.type_expr();
                return self.make(self.since(start), .{ .error_union_type = elem });
            },
            .kw_fn => return self.fn_type(false), // fn (A) R：只在 *fn 里
            .l_bracket => {
                _ = self.advance();
                if (self.accept(.star)) { // [*]T、[*:0]T
                    const zero_end = self.zero_terminator();
                    _ = self.expect(.r_bracket);
                    pointer_align(self);
                    const is_const = self.accept(.kw_const);
                    const is_volatile = self.accept(.kw_volatile);
                    const elem = self.type_expr();
                    return self.make(self.since(start), .{ .ptr_type = .{
                        .elem,
                        .is_const,
                        .many = true,
                        .zero_end,
                        .is_volatile
                    } });
                }
                if (self.cur() == .colon or self.cur() == .r_bracket) { // []T、[:0]T
                    const zero_end = self.zero_terminator();
                    _ = self.expect(.r_bracket);
                    pointer_align(self);
                    const is_const = self.accept(.kw_const);
                    const elem = self.type_expr();
                    return self.make(self.since(start), .{ .slice_type = .{ .elem, .is_const, .zero_end } });
                }
                const len = self.expr(0);
                if (self.cur() == .semicolon and self.peek(2) == .r_bracket) { // Rust 的 [T; 3]
                    _ = self.advance();
                    const count = self.expr(0);
                    _ = self.expect(.r_bracket);
                    const whole = self.since(start);
                    if (is_literal(len) or len.data == .anon_init or self.repeat.at == len.span.begin)
                        return self.repeated(whole, len, count); // 当值用的 [0; 3]
                    const elem_text = self.cut(len.span.begin, len.span.end);
                    const count_text = self.cut(count.span.begin, count.span.end);
                    self.remark(
                        whole,
                        "an array type is written '[3]T': the length in the brackets, the element type after",
                        self.written(whole, fmt.alloc_print(self.a, $"[{count_text}]{elem_text}"))
                    );
                    return self.make(whole, .{ .array_type = .{ .len = count, .elem = len } });
                }
                _ = self.expect(.r_bracket);
                const elem = self.type_expr();
                return self.make(self.since(start), .{ .array_type = .{ .len, .elem } });
            },
            else => return self.primary(no_init),
        }
    }

    // #fn_box(分配器, [x, y] |e| => …)：第二个实参前面是捕获的列表
    fn fn_box_call(self: *Parser, start: usize, name: []const u8) *Node {
        _ = self.advance(); // (
        var call_args = List(*Node).init(self.a);
        var keep = List(NameSpan).init(self.a);
        var kept: ?*Keep = null;
        if (self.cur() != .r_paren) call_args.push(self.expr(0));
        if (self.accept(.comma)) {
            if (self.accept(.l_bracket)) {
                while (self.cur() != .r_bracket and self.cur() != .eof) {
                    var sp: Span = .{};
                    const k = self.expect_ident(&sp);
                    keep.push(.{ .name = k, .span = sp });
                    if (!self.accept(.comma)) break;
                }
                const names = mem.create(self.a, Keep);
                names.* = .{ .names = keep.to_owned_slice() };
                kept = names;
                _ = self.expect(.r_bracket);
            }
            call_args.push(self.expr(0));
        }
        _ = self.expect(.r_paren);
        const arg_list = call_args.to_owned_slice();
        return self.make(self.since(start), .{ .builtin_call = .{ .name, .args = arg_list, .keep = kept } });
    }

    pub fn args(self: *Parser) []*Node {
        var out = List(*Node).init(self.a);
        _ = self.expect(.l_paren);
        while (self.cur() != .r_paren and self.cur() != .eof) {
            named_argument(self);
            out.push((if (out.items.len == 0) comprehension(self, self.pos - 1) else null) ?? self.expr(0)); // sum(r.paid for r in rows)
            if (!self.another(self.value_ahead())) break;
        }
        _ = self.expect(.r_paren);
        return out.to_owned_slice();
    }

    // break outer;、continue outer;（Java、Rust 去掉引号的样子）：标签前面要有冒号。报一条带改法，给出标签
    fn bare_label(self: *Parser) []const u8 {
        if (self.cur() != .identifier or self.peek(1) != .semicolon) return "";
        const name = self.cur_text();
        self.remark(
            self.cur_span(),
            fmt.alloc_print(self.a, $"a label is written with a colon in front: ':{name}'"),
            self.written(self.cur_span(), fmt.alloc_print(self.a, $":{name}"))
        );
        _ = self.advance();
        return name;
    }

    // { .a = 1, .b = 2 } 或者 { 1, 2, 3 }；{ 已经吃掉。list：写明是数组的，里头的 ...xs 留给检查器说
    fn init_items(self: *Parser, list: bool = false) []InitItem {
        const listing = self.listing;
        self.listing = false;
        var out = List(InitItem).init(self.a);
        while (self.cur() != .r_brace and self.cur() != .eof) {
            var name: []const u8 = "";
            var name_span = Span{};
            var spread = false;
            if (self.cur() == .dot and self.peek(1) == .identifier and self.peek(2) == .eq) {
                _ = self.advance();
                name = self.expect_ident(&name_span);
                self.init_names.push(self.a, name_span);
                _ = self.advance(); // =
            } else if (foreign_field(self, 0)) { // x: 1、x = 1：说这里怎么写，照 .x = 1 接着解析
                const whole = self.cur_span().to(self.span_of(self.pos + 1));
                self.remark(
                    whole,
                    "a field in a literal is written '.NAME = value'",
                    self.written(whole, fmt.alloc_print(self.a, $".{self.cur_text()} ="))
                );
                name = self.expect_ident(&name_span);
                _ = self.advance(); // : 或 =
            } else if (self.cur() == .dot2 or self.cur() == .dot3) { // ..x：没写的字段照 x 的
                name_span = self.cur_span();
                if (self.cur() == .dot3 and !list)
                    self.remark(
                        name_span,
                        "the fields that aren't written come from another value with two dots: '.{ ..x, .a = 1 }'",
                        self.written(name_span, "..")
                    );
                _ = self.advance();
                spread = true;
            }
            const outer = self.field_value;
            const in_lambda = self.lambda_body;
            self.field_value = name.len != 0;
            self.lambda_body = false;
            const value = if (listing and name.len == 0 and !spread and self.cur() != .dot_brace)
                self.prong_item("this list") else self.expr(0);
            out.push(.{ .name, .name_span, .value, .spread });
            self.field_value = outer;
            self.lambda_body = in_lambda;
            if (!self.another(self.value_ahead())) break;
        }
        _ = self.expect(.r_brace);
        return out.to_owned_slice();
    }

    // { .名字 = …、{ .名字,、{ .名字 }（同名字段的简写）、{ ..别的, 或者 {}：结构体字面量（块不会这样开头）
    fn init_brace_ahead(self: *const Parser) bool {
        const named = self.peek(1) == .dot
            and self.peek(2) == .identifier
            and (self.peek(3) == .eq or self.peek(3) == .comma or self.peek(3) == .r_brace);
        return self.cur() == .l_brace and (named or self.peek(1) == .dot2 or self.peek(1) == .r_brace);
    }

    fn postfix(self: *Parser, first: *Node, flags: u32) *Node {
        var e = first;
        while (true) {
            const start = self.pos;
            const from = e.span;
            switch (self.cur()) {
                .lt => { // HashMap(u32, List<u8>)、List<u8>.init(a)：不是比大小
                    if (!angles_ahead(self)) return e;
                    e = angle_arguments(self, start - 1, e);
                },
                .dot => {
                    // .x = f(a) 后面漏了逗号，接着 .y = b：不是取 f(a) 的 y
                    if (self.field_value and self.peek(1) == .identifier and self.peek(2) == .eq
                        and !(self.lambda_body and self.glued(self.pos - 1))) return e;
                    // 上一个分支后面漏了逗号，下一行的 .y => 不是取它的 y
                    if (self.newline_before() and self.peek(1) == .identifier and self.peek(2) == .fat_arrow) return e;
                    // p.?、p.?.n（Zig）：报一条、带改法，照 p.! 接着解析（.?. 是 . 和 ?. 两个记号，后一个当成 .）
                    if (self.peek(1) == .question or self.peek(1) == .question_dot) {
                        const more = self.peek(1) == .question_dot;
                        const whole = self.cur_span().to(self.span_of(self.pos + 1));
                        self.remark(
                            whole,
                            "taking the value out of an optional is written '.!' ('x.!' panics when it's null; 'x ?? other' gives another value instead)",
                            self.written(whole, if (more) ".!." else ".!")
                        );
                        _ = self.advance();
                        if (more) self.t[self.pos].kind = .dot else _ = self.advance();
                        e = self.make(from.to(self.span_of(start)), .{ .unwrap_error = e });
                        continue;
                    }
                    _ = self.advance();
                    var ns = self.cur_span();
                    var name: []const u8 = "";
                    if (self.cur() == .int_lit) {
                        name = self.cur_text();
                        _ = self.advance();
                    } else {
                        name = self.name_after_dot(&ns);
                    }
                    e = self.make(from.to(ns), .{ .field = .{ .base = e, .name, .name_span = ns } });
                },
                .dot_star => {
                    _ = self.advance();
                    e = self.make(from.to(self.span_of(start)), .{ .deref = e });
                },
                .dot_bang => {
                    _ = self.advance();
                    e = self.make(from.to(self.span_of(start)), .{ .unwrap_error = e });
                },
                .bang => {
                    // x!（TS、Swift）、x!!（Kotlin）：报一条、带改法，照 x.! 接着解析
                    const two = self.peek(1) == .bang and self.glued(self.pos);
                    const next = self.peek(if (two) 2 else 1);
                    const ends = switch (next) {
                        .semicolon, .r_paren, .comma, .r_bracket, .dot, .r_brace, .plus, .minus, .star, .slash,
                        .percent, .eq_eq, .bang_eq, .lt, .gt, .lt_eq, .gt_eq, .kw_and, .kw_or, .question2 => true,
                        else => false,
                    };
                    if (self.newline_before() or !ends) return e;
                    if (next == .star and self.glued(self.pos) and self.glued(self.pos + 1)) return e; // E!*T：错误集的写法
                    const whole = if (two) self.cur_span().to(self.span_of(self.pos + 1)) else self.cur_span();
                    self.remark(
                        whole,
                        "taking the value out of an optional is written '.!' ('x.!' panics when it's null; 'x ?? other' gives another value instead)",
                        self.written(whole, ".!")
                    );
                    _ = self.advance();
                    if (two) _ = self.advance();
                    e = self.make(from.to(self.span_of(start)), .{ .unwrap_error = e });
                },
                .question => {
                    // f(x)?（Rust）：报一条、带改法，照 try f(x) 接着解析（后面用到这个值时类型是对的）
                    if (self.in_type or !passes_up(self)) return e;
                    var fix = self.written(
                        from.to(self.cur_span()), fmt.alloc_print(self.a, $"try {self.cut(from.begin, from.end)}")
                    );
                    fix.title = "write 'try' in front";
                    self.remark(
                        self.cur_span(),
                        "there's no postfix '?': an error is passed up with 'try' in front ('try f()')", fix
                    );
                    _ = self.advance();
                    e = self.make(from.to(self.span_of(start)), .{ .try_expr = e });
                },
                .question_dot => {
                    _ = self.advance();
                    var ns = self.cur_span();
                    const name = self.name_after_dot(&ns);
                    e = self.make(from.to(ns), .{ .field = .{ .base = e, .name, .name_span = ns, .opt = true } });
                },
                .l_bracket => {
                    if (self.newline_before()) return e; // 下一行开头的 [ 不是下标
                    _ = self.advance();
                    const at = self.cur_span();
                    const bare = self.cur() == .dot2 or self.cur() == .colon;
                    if (bare) { // s[..3]（Rust）、s[:3]（Python、Go）：照 s[0..3] 接着解析
                        self.remark(at, "a slice says where it starts: 's[0..hi]'", self.written(at, "0.."));
                        self.t[self.pos].kind = .dot2;
                    }
                    const idx = if (bare) self.make(.{ .begin = at.begin, .end = at.begin }, .{ .int_lit = "0" })
                        else self.expr(0);
                    if (self.cur() == .colon) { // s[1:3]（Python、Go）：报一条、带改法，照 s[1..3] 接着解析
                        self.remark(
                            self.cur_span(), "a slice is written with '..': 's[lo..hi]' (hi left out)",
                            self.written(self.cur_span(), "..")
                        );
                        self.t[self.pos].kind = .dot2;
                    }
                    if (self.cur() == .dot2 or self.cur() == .dot2_eq) {
                        if (self.cur() == .dot2_eq)
                            self.error_at(
                                self.cur_span(), "slices take lo..hi (hi excluded): write lo..hi + 1 to take hi"
                            );
                        _ = self.advance();
                        const hi: ?*Node = if (self.cur() != .r_bracket) self.expr(0) else null;
                        if (self.cur() == .r_paren and hi != null and self.half_open()) self.not_a_range(e, idx, hi)
                        else _ = self.expect(.r_bracket);
                        e = self.make(from.to(self.span_of(self.pos - 1)), .{ .slice = .{
                            .base = e,
                            .lo = idx,
                            .hi
                        } });
                    } else {
                        var more = List(*Node).init(self.a); // g[x, y]：多个下标（只给 operator[]）
                        while (self.accept(.comma) and self.cur() != .r_bracket) more.push(self.expr(0));
                        _ = self.expect(.r_bracket);
                        const m = more.to_owned_slice();
                        e = self.make(from.to(self.span_of(self.pos - 1)), .{ .index = .{
                            .base = e,
                            .index = idx,
                            .more = m
                        } });
                    }
                },
                .l_paren => {
                    if (self.newline_before()) return e;
                    const call_list = self.args();
                    e = self.make(from.to(self.span_of(self.pos - 1)), .{ .call = .{
                        .callee = e,
                        .args = call_list
                    } });
                    if (flags & no_init == 0 and !self.newline_before() and
                            (self.is_ident("do") or (self.cur() == .l_brace and !self.init_brace_ahead()))) {
                        self.error_at(
                            self.cur_span(),
                            "pass the callback inside parentheses, e.g. 'f(|x| => { ... })'; a lambda returns to its caller"
                        );
                    }
                },
                .l_brace => {
                    // T{ … }：只接在名字、Self、成员路径、数组类型、#Vector / #Matrix 后面、同一行；调用后面只接 { .名字 = … }
                    if (self.newline_before()) return e;
                    if (e.data is .field) if (trailing_closure(self)) continue; // xs.map { it * 2 }
                    // for 的头里：数组类型后面的、{ .名字 = 开头的是字面量（循环体开头写不出这两种）；{} 后面还有 { 或者紧挨着点的也是
                    //（for x in Count{} { … }：循环体后面接不了这两样）。别的 { 是循环体
                    const empty = self.peek(1) == .r_brace
                        and (self.peek(2) == .l_brace or self.peek(2) == .dot and self.glued(self.pos + 1)
                            or self.peek(2) == .comma and flags & more_sources != 0);
                    const own = flags & array_init != 0
                        and (e.data == .array_type or empty or self.init_brace_ahead() and self.peek(1) == .dot);
                    if (flags & no_init != 0 and !own) return e;
                    const is_call = e.data == .call;
                    if (!(e.data == .ident or e.data == .self_type or e.data == .field or e.data == .array_type)
                            and !is_vector_type(e)
                            and !(is_call and self.init_brace_ahead()))
                        return e;
                    if (!is_call
                            and !self.init_brace_ahead()
                            and !foreign_field(self, 1)
                            and !(self.peek(1) != .r_brace and self.looks_like_positional_init()))
                        return e;
                    _ = self.advance();
                    const its = self.init_items(e.data == .array_type);
                    e = self.make(from.to(self.span_of(self.pos - 1)), .{ .typed_init = .{ .ty = e, .items = its } });
                },
                .colon => {
                    // Color::red、io::println（C++ / Rust）：照 . 接着解析
                    if (self.peek(1) != .colon or !self.glued(self.pos) or self.peek(2) != .identifier) return e;
                    const both = self.cur_span().to(self.span_of(self.pos + 1));
                    self.remark(both, "'::' is written '.' here ('Color.red', 'io.println')", self.written(both, "."));
                    _ = self.advance();
                    self.t[self.pos].kind = .dot;
                },
                else => return e,
            }
        }
    }

    // T{ 1, 2 }：花括号里第一个东西后面跟着逗号或 }（按位置的初始化）。块 { f(); } 第一个后面是 ; 或者别的
    fn looks_like_positional_init(self: *const Parser) bool {
        var depth: i32 = 0;
        var i = self.pos + 1;
        while (i < self.t.len) : (i += 1) {
            const k = self.t[i].kind;
            if (depth == 0 and (k == .comma or k == .r_brace)) return true;
            if (depth == 0 and (k == .semicolon or is_assign_op(k))) return false;
            depth += bracket_delta(k);
            if (depth < 0) return false;
        }
        return false;
    }

    fn condition(self: *Parser) *Node {
        const cond = self.condition_value();
        // if x > 0:（Python）——冒号后面换行：块要写在花括号里
        if (self.cur() == .colon and self.t[self.pos + 1].newline_before)
            self.error_at(
                self.cur_span(), "a block goes in braces: 'if (cond) { … }' (a colon and indentation don't make one)"
            );
        return cond;
    }

    fn condition_value(self: *Parser) *Node {
        if (declares_in_condition(self)) return self.make(self.cur_span(), .error_node);
        if (self.accept(.l_paren)) {
            const cond = self.expr(0);
            if (self.cur() == .comma and self.pos >= 2) { // switch (s, e)
                self.error_at(
                    self.cur_span(),
                    "several values are matched together as a tuple: 'switch (.{ a, b }) { .{ .x, .y } => …, .{ .x, _ } => … }'"
                );
                while (self.cur() != .r_paren and self.cur() != .l_brace and self.cur() != .eof) _ = self.advance();
            }
            _ = self.expect(.r_paren);
            return cond;
        }
        const start = self.pos;
        const cond = self.expr(no_init);
        if (!self.silenced) {
            const span = self.since(start);
            const text = fmt.alloc_print(self.diags.a, $"({self.cut(span.begin, span.end)})");
            self.remark(
                span, "enclose the condition in parentheses",
                .{ .title = "add parentheses around the condition", .begin = span.begin, .end = span.end, .text }
            );
        }
        return cond;
    }

    // 条件后面的 |v|；整个条件就是 x is T 名字 时同它
    fn cond_binding(self: *Parser, cond: **Node) ?*Capture {
        if (cond.*.data is .is_bind x) {
            cond.* = x.is;
            return x.name;
        }
        return if (self.starts_capture()) self.capture() else null;
    }

    // flags：在 for、switch 的头里（no_init）时，else 那一支后面的 { 是循环体，不接成 T{ … }、回调
    fn if_expr(self: *Parser, flags: u32) *Node {
        const start = self.pos;
        _ = self.advance(); // if
        var cond = self.condition();
        const cap = self.cond_binding(&cond);
        // if c then a else b：去掉 then（连它后面的空白）。后面不是一个值的开头，它就是个叫 then 的变量（if (c) then else 0）
        if (self.is_ident("then") and self.peek(1) in .{
            .identifier, .builtin, .int_lit, .float_lit, .char_lit, .string_lit, .istring_begin, .l_brace, .dot_brace,
            .kw_return, .kw_break, .kw_continue, .kw_if, .kw_try, .kw_true, .kw_false, .kw_null, .bang
        }) {
            self.remark(
                self.cur_span(), "there's no 'then' here: 'if (cond) a else b'",
                .{
                    .title = "remove 'then'",
                    .begin = self.cur_span().begin,
                    .end = self.t[self.pos + 1].begin,
                    .text = ""
                }
            );
            _ = self.advance();
        }
        const then = self.if_branch();
        if (self.cur() == .semicolon and self.peek(1) == .kw_else and self.peek(2) != .fat_arrow) { // C 的 if (c) f(); else g();
            const at = self.cur_span();
            self.remark(
                at, "no ';' goes before 'else' here: 'if (cond) a else b;'",
                .{ .title = "remove the ';'", .begin = at.begin, .end = at.end, .text = "" }
            );
            _ = self.advance();
        }
        var otherwise: ?*Node = null;
        var else_cap: ?*Capture = null;
        if (self.accept(.kw_else)) {
            if (self.starts_capture()) else_cap = self.capture();
            otherwise = if (self.cur() == .kw_if) self.if_expr(flags)
                else if (flags & no_init != 0) self.expr(flags)
                else self.if_branch();
        } else if (self.peek(1) == .l_paren
                and (self.is_ident("elif") or self.is_ident("elsif") or self.is_ident("elseif"))) {
            // 别的语言的 elif：说这里怎么写，照 else if 接着解析
            self.remark(
                self.cur_span(),
                fmt.alloc_print(self.a, $"'{self.cur_text()}' is written 'else if' here"),
                self.written(self.cur_span(), "else if")
            );
            otherwise = self.if_expr(flags);
        }
        return self.make(self.since(start), .{ .if_expr = .{
            .cond,
            .then,
            .otherwise,
            .capture = cap,
            .else_capture = else_cap
        } });
    }

    fn while_loop(self: *Parser, start: usize, label: []const u8) *Node {
        if (count_down(self, start)) |x| return x; // while (n--) {
        _ = self.advance(); // while
        var cond = self.condition();
        const cap = self.cond_binding(&cond);
        var cont: ?*Node = null;
        if (self.accept(.colon)) {
            _ = self.expect(.l_paren);
            if (self.cur() == .l_brace) { // Zig 的 : ({ a; b; })
                self.error_at(
                    self.cur_span(),
                    "the step of a 'while' is one statement ('i += 1'): with more to do, write them at the end of the body (a 'continue' skips them there)"
                );
                self.skip_group();
            } else cont = self.assign_expr();
            _ = self.expect(.r_paren);
        }
        const body = self.branch();
        if (self.cur() == .kw_else) {
            return self.unsupported(
                start,
                "'while … else' isn't part of basalt: use a function and return the result after the loop (an 'else' meant for the 'if' in front needs the loop in braces: 'if (c) { while … } else …')"
            );
        }
        const w = mem.create(self.a, While);
        w.* = .{ .cond, .cont, .body, .label, .capture = cap };
        return self.make(self.since(start), .{ .while_loop = w });
    }

    // |x|（if、while、catch 的捕获）
    fn capture(self: *Parser) *Capture {
        _ = self.expect(.pipe);
        const c = mem.create(self.a, Capture);
        c.* = .{};
        self.capture_item(c);
        _ = self.expect(.pipe);
        return c;
    }

    // 一个捕获（不含两边的 |）：*x、x、_、.{ .a, .b = c }（按字段）、.{ a, b }（按位置）
    fn capture_item(self: *Parser, c: *Capture) void {
        if (self.accept(.star)) c.by_ref = true;
        if (self.cur() != .dot_brace) {
            c.name = self.expect_ident(&c.span);
            return;
        }
        const ds = self.pos;
        _ = self.advance(); // .{
        c.destructure = true;
        var fields = List(PatField).init(self.a);
        while (self.cur() != .r_brace and self.cur() != .eof) {
            var f = PatField{};
            if (self.accept(.dot)) {
                f.name = self.expect_ident(&f.span);
                if (self.accept(.eq)) {
                    const sub = mem.create(self.a, Capture);
                    sub.* = .{};
                    self.capture_item(sub);
                    f.sub = sub;
                }
            } else {
                c.positional = true;
                const sub = mem.create(self.a, Capture);
                sub.* = .{};
                self.capture_item(sub);
                f.sub = sub;
                f.span = sub.span;
            }
            fields.push(f);
            if (!self.accept(.comma)) break;
        }
        _ = self.expect(.r_brace);
        c.fields = fields.to_owned_slice();
        c.span = self.since(ds);
    }

    // 仅在等待区间的语法位置探测这一层的 ..，跳过嵌套调用、下标和普通分组。
    fn interval_ahead(self: *const Parser) bool {
        if (self.cur() != .l_paren and self.cur() != .l_bracket) return false;
        var depth: i32 = 0;
        var i = self.pos + 1;
        while (i < self.t.len) : (i += 1) {
            const k = self.t[i].kind;
            if (depth == 0) {
                if (k == .dot2 or k == .dot2_eq) return true; // ..=：别的语言的写法，在 interval 里报
                if (k == .semicolon or k == .comma or k == .eof) return false;
            }
            depth += bracket_delta(k);
            if (depth < 0) return false;
        }
        return false;
    }

    fn interval(self: *Parser, pattern: bool) *Node {
        const start = self.pos;
        var left = self.cur() == .l_paren;
        _ = self.advance();
        const lo: ?*Node = if (self.cur() == .dot2 or self.cur() == .dot2_eq) null else self.expr(0);
        if (self.cur() == .dot2_eq) {
            const eq = self.cur_span();
            _ = self.advance();
            self.remark(
                eq,
                "write '..': the closing bracket says whether the end counts, '[lo..hi]' takes it and '[lo..hi)' leaves it out",
                self.written(eq, "..")
            );
        } else {
            _ = self.expect(.dot2);
        }
        const hi: ?*Node = if (self.cur() == .r_paren or self.cur() == .r_bracket) null else self.expr(0);
        var right = self.accept(.r_bracket);
        if (!right) _ = self.expect(.r_paren);
        if (lo == null and hi == null) self.error_at(self.since(start), "an interval needs at least one endpoint");
        const all = self.since(start);
        if (hi == null and right) {
            const end = Span{ .begin = all.end - 1, .end = all.end };
            self.remark(
                all, "nothing is written where it ends, so there's no last one to take: write '[lo..)'",
                self.written(end, ")")
            );
            right = false; // 照改好的接着查
        } else if (lo == null and !left) {
            const at = Span{ .begin = all.begin, .end = all.begin + 1 };
            self.remark(
                all,
                "nothing is written where it starts, so there's no first one to take: write '(..hi]', or '[0..hi)' to count from 0",
                self.written(at, "(")
            );
            left = true;
        }
        const range = ast.Range{ .lo, .hi, .open_left = left, .inclusive = right };
        return self.make(self.since(start), if (pattern) .{ .switch_range = range } else .{ .range = range });
    }

    fn check_interval_end(self: *Parser) void {
        if (self.cur() == .dot2 or self.cur() == .dot2_eq) {
            self.error_at(self.cur_span(), "write an interval with explicit endpoints, e.g. '[lo..hi)' or '[lo..hi]'");
        }
    }

    // for 的数据源：区间只能写明两端的括号（[lo..hi]、[lo..hi)、[lo..)），用户 2026-12-17 定；不带括号的 lo..hi 只是切片的下标
    fn loop_range(self: *Parser, flags: u32) *Node {
        if (self.interval_ahead()) {
            const range = self.interval(false);
            if (self.cur() == .dot) self.range_method(range)
            else if ((self.is_ident("step") or self.is_ident("by") or self.is_ident("stride"))
                    and self.peek(1) != .l_brace)
                self.range_step(range);
            return range;
        }
        const from = self.pos;
        const lo = self.expr(flags);
        if (self.cur() != .dot2 and self.cur() != .dot2_eq) return lo;
        // 0..3、0..=3（别的语言的写法）：报一条、带改法，照 [0..3) / [0..3] 接着解析，循环体照常查
        const dots = self.cur_span();
        const takes_end = self.cur() == .dot2_eq;
        _ = self.advance();
        var hi: ?*Node = null;
        const to = self.pos;
        if (self.cur() != .comma and self.cur() != .l_brace and self.cur() != .r_paren) hi = self.expr(flags);
        const inclusive = takes_end and hi != null;
        // 照记号取：套着括号的（0..(n - 1)）节点的位置不带括号
        const whole = Span{ .begin = self.t[from].begin, .end = self.t[self.pos - 1].end };
        const hi_text = if (hi != null) self.cut(self.t[to].begin, whole.end) else "";
        const close = if (inclusive) "]" else ")";
        self.remark(
            dots, "write the range with brackets: '[lo..hi)' leaves hi out, '[lo..hi]' takes it, '[lo..)' has no end",
            self.written(
                whole, fmt.alloc_print(self.a, $"[{self.cut(whole.begin, dots.begin).trim()}..{hi_text}{close}")
            )
        );
        return self.make(whole, .{ .range = .{ .lo, .hi, .open_left = false, .inclusive } });
    }

    // for i in [0..n).reversed()、.step_by(2)（Rust 的写法）：区间不是值，没有方法；说序列那边怎么写，后面的方法跳过去接着解析
    fn range_method(self: *Parser, range: *Node) void {
        const r = range.data.range;
        const first = self.pos;
        const name = self.t[first + 1];
        const word = self.cut(name.begin, name.end);
        const down = word in .{ "reversed", "rev", "reverse", "backwards", "down" };
        while (self.accept(.dot)) {
            if (self.cur() == .identifier) _ = self.advance();
            if (self.cur() == .l_paren) _ = self.args();
        }
        const lo = if (r.lo) |x| self.cut(x.span.begin, x.span.end) else "0";
        const hi = if (r.hi) |x| self.cut(x.span.begin, x.span.end) else "hi";
        const end = if (r.inclusive) fmt.alloc_print(self.a, $"{hi} + 1") else hi;
        // .step(2)：序列那边叫 step_by
        const other: []const u8 = if (word in .{ "step", "by", "stride", "stepped" }) "step_by" else word;
        const rest = fmt.alloc_print(self.a, $".{other}{self.cut(name.end, self.t[self.pos - 1].end)}");
        const new = if (down) fmt.alloc_print(self.a, $"seq.range_down({lo}, {end})")
            else fmt.alloc_print(self.a, $"seq.range({lo}, {end}){rest}");
        const whole = Span{ .begin = range.span.begin, .end = self.t[self.pos - 1].end };
        const exact = r.hi != null and !r.open_left;
        self.remark(
            whole,
            if (down) fmt.alloc_print(
                self.a, $"a range isn't a value and has no methods; to count down, '{new}' ('import std.core.seq')"
            )
            else fmt.alloc_print(
                self.a, $"a range isn't a value and has no methods; the sequence is '{new}' ('import std.core.seq')"
            ),
            if (exact) self.written(whole, new) else null
        );
    }

    // for i in [0..n) step k（Kotlin、Python 的 range(0, n, k)）：隔几个走是序列的事
    fn range_step(self: *Parser, range: *Node) void {
        const r = range.data.range;
        _ = self.advance(); // step
        const by = self.expr(no_init);
        const lo = if (r.lo) |x| self.cut(x.span.begin, x.span.end) else "0";
        const hi = if (r.hi) |x| self.cut(x.span.begin, x.span.end) else "hi";
        const end = if (r.inclusive) fmt.alloc_print(self.a, $"{hi} + 1") else hi;
        const new = fmt.alloc_print(self.a, $"seq.range({lo}, {end}).step_by({self.cut(by.span.begin, by.span.end)})");
        const whole = Span{ .begin = range.span.begin, .end = self.t[self.pos - 1].end };
        self.remark(
            whole,
            fmt.alloc_print(
                self.a, $"a range goes one by one; every few is a sequence: '{new}' ('import std.core.seq')"
            ),
            if (r.hi != null and !r.open_left) self.written(whole, new) else null
        );
    }

    // switch 的分支项包括常量、.名字、区间和元组模式。区间写在 in 后面（in [1..5] =>，同成员测试；用户 2026-12-17 定）。
    // x in .{ 1, in [5..9] } 列出的也是这样写。place：在哪（报错里说）
    pub fn prong_item(self: *Parser, place: []const u8) *Node {
        if (self.is_ident("in") or self.cur() == .u_in) {
            if (self.cur() == .u_in) _ = self.advance() else self.keyword();
            if (self.interval_ahead()) return self.interval(true);
            self.error_at(
                self.cur_span(),
                fmt.alloc_print(self.a, $"'in' in {place} takes an interval: 'in [lo..hi]', 'in [lo..hi)', 'in (..hi)'")
            );
        } else if (self.interval_ahead()) {
            self.error_at(
                self.cur_span(), fmt.alloc_print(self.a, $"write 'in' before an interval in {place}: 'in [lo..hi]'")
            );
            return self.interval(true);
        }
        const is = self.pos;
        if (self.cur() == .dot_brace) {
            _ = self.advance();
            var elems = List(InitItem).init(self.a);
            while (self.cur() != .r_brace and self.cur() != .eof) {
                if (self.cur() == .dot2) { // .{ "scan", .. }：切片剩下的几个；..rest 的名字由检查器说该写在捕获里
                    const from = self.pos;
                    _ = self.advance();
                    const name = if (self.cur() == .identifier) self.cur_text() else "_";
                    if (self.cur() == .identifier) _ = self.advance();
                    elems.push(.{ .value = self.make(self.since(from), .{ .ident = name }), .spread = true });
                } else elems.push(.{ .value = self.prong_item(place) });
                if (!self.accept(.comma)) break;
            }
            _ = self.expect(.r_brace);
            return self.make(self.since(is), .{ .anon_init = elems.to_owned_slice() });
        }
        const item = self.expr(0);
        const k = self.cur();
        if (k != .dot3 and k != .dot2_eq and k != .dot2) return item;
        // 1...5 =>（Zig、GNU C）、1..=5 =>（Rust）、1..5 =>：说怎么写、带改法，照区间接着解析
        const at = self.cur_span();
        _ = self.advance();
        const hi = self.expr(0);
        const lo_text = self.cut(item.span.begin, item.span.end);
        // '0'..'9'、'a'..'z'：一段字写出来的末尾总是要算上的（少了 9、z 编得过、悄悄错）
        const chars = item.data == .char_lit and hi.data == .char_lit;
        const closed = k != .dot2 or chars;
        const close = if (closed) "]" else ")";
        const text = fmt.alloc_print(self.a, $"in [{lo_text}..{self.cut(hi.span.begin, hi.span.end)}{close}");
        self.remark(
            at,
            if (!closed) fmt.alloc_print(
                self.a, $"a range in {place} is 'in [lo..hi)', or 'in [lo..hi]' to take hi too"
            )
                else "write a closed interval as 'in [lo..hi]'",
            .{
                .title = fmt.alloc_print(self.a, $"write '{text}'"),
                .begin = item.span.begin,
                .end = hi.span.end,
                .text
            }
        );
        return self.make(self.since(is), .{
            .switch_range = .{ .lo = item, .hi, .open_left = false, .inclusive = closed }
        });
    }

    fn for_loop(self: *Parser, start: usize, label: []const u8) *Node {
        if (go_for(self, start)) |x| return x; // for i := 0; i < n; i++ {
        _ = self.advance(); // for
        var caps = List(Capture).init(self.a);
        var operands = List(*Node).init(self.a);
        var comptime_source = false;
        if (self.cur() == .amp and self.peek(1) == .identifier) { // for &x in xs（Rust）
            self.remark(self.cur_span(),
                "the loop's name holds the item itself: 'for x in xs' ('*x' is a pointer to it)",
                .{
                    .title = "remove '&'", .begin = self.cur_span().begin, .end = self.cur_span().end, .text = ""
                });
            _ = self.advance();
        }
        if (self.cur() == .l_paren) {
            if (items_for(self)) |it| { // for (x in xs)、for (const x of xs)、for (auto x : xs)
                const whole = self.cur_span().to(self.span_of(it.close));
                const items = self.text_of(it.sep + 1, it.close);
                self.remark(
                    whole, "a loop over items is written 'for item in items { … }' (no parentheses)",
                    self.written(whole, fmt.alloc_print(self.a, $"{self.text(it.name)} in {items}"))
                );
                caps.push(.{ .name = self.text(it.name), .span = self.span_of(it.name) });
                self.go(it.sep + 1);
                operands.push(self.loop_range(0));
                self.go(it.close + 1);
                return self.for_body(start, label, caps.to_owned_slice(), operands.to_owned_slice(), false);
            }
            // for (i, x) in xs.enumerate()（Rust、Python 的写法）：下标是并排的第二个序列
            if (self.peek(1) == .identifier
                    and self.peek(2) == .comma
                    and self.peek(3) == .identifier
                    and self.peek(4) == .r_paren
                    and self.is_ident_at(5, "in")) {
                // 后面写了 enumerate 的是要下标；别的多半是映射的键和值（for (k, v) in m）：两种都说
                var counted = false;
                var k: usize = 6;
                while (self.peek(k) != .eof and !self.t[self.pos + k].newline_before and k < 64) : (k += 1) {
                    counted = counted or self.is_ident_at(k, "enumerate"); // 看到这一行的末尾
                }
                if (counted) {
                    const said = "the index comes from a second sequence, side by side with the items: 'for x, i in xs, [0..) { … }'";
                    const call = self.enumerated() ?? return self.reject_block(start, said);
                    const at = Span{ .begin = self.t[self.pos].begin, .end = self.t[call.end].end };
                    const new = fmt.alloc_print(
                        self.a, $"{self.text(self.pos + 3)}, {self.text(self.pos + 1)} in {call.items}, [0..)"
                    );
                    self.error_with(self.cur_span().to(self.span_of(self.pos + 4)), said, self.written(at, new));
                    self.recover_stmt(self.pos);
                    self.silenced = true;
                    return self.make(self.since(start), .{ .block = .{ .stmts = &.{} } });
                }
                // 去掉括号接着读：是映射还是别的、该怎么拆，检查时知道类型再说（for_loops.captures_mismatch）
                const whole = Span{ .begin = self.t[self.pos].begin, .end = self.t[self.pos + 4].end };
                const names = self.cut(self.t[self.pos + 1].begin, self.t[self.pos + 3].end);
                // for (y, x) in [(1, 2), (2, 3)]：一项自己就是一对，拆开它
                if (self.peek(6) == .l_bracket and self.peek(7) in .{ Tok.l_paren, Tok.l_bracket }) self.error_with(
                    whole,
                    fmt.alloc_print(self.a, $"an item is taken apart with '.{{ … }}': 'for .{{ {names} }} in …'"),
                    self.written(whole, fmt.alloc_print(self.a, $".{{ {names} }}"))
                )
                else self.error_with(
                    whole, fmt.alloc_print(self.a, $"a loop's names go without parentheses: 'for {names} in …'"),
                    self.written(whole, names)
                );
                self.recover_stmt(self.pos);
                self.silenced = true;
                return self.make(self.since(start), .{ .block = .{ .stmts = &.{} } });
            }
            if (zig_for(self)) |z| {
                const old = self.silenced;
                self.silenced = true; // 里面的 0..n 一起改掉了，不另报
                for x in z.items {
                    self.pos = x.from;
                    operands.push(self.loop_range(0));
                }
                self.silenced = old;
                self.go(z.bar + 1);
                while (self.cur() != .pipe) {
                    var cap = Capture{};
                    self.capture_item(&cap);
                    caps.push(cap);
                    if (!self.accept(.comma)) break;
                }
                const whole = self.span_of(start + 1).to(self.cur_span());
                _ = self.advance();
                self.remark(
                    whole, "a loop is written 'for x in xs { … }', with an index 'for x, i in xs, [0..) { … }'",
                    self.written(whole, zig_for_text(self, z))
                );
                return self.for_body(start, label, caps.to_owned_slice(), operands.to_owned_slice(), false);
            }
            const c = counting_for(self)
                ?? return stepping_for(self, start) ?? self.reject_block(
                    start,
                    "write 'for item in items { ... }' or 'for i in [lo..hi) { ... }'; a loop that counts another way is a 'while'"
                );
            const whole = self.cur_span().to(self.span_of(c.close));
            const lo_text = self.cut(self.span_of(c.lo).begin, self.span_of(c.lo_end - 1).end);
            const hi_text = self.cut(self.span_of(c.hi).begin, self.span_of(c.hi_end - 1).end);
            const close = if (c.inclusive) "]" else ")";
            // hi 是名字、数、取字段时循环里多半不变，改法直接给；别的（调函数……）每圈都重算，换成区间只算一次，不带改法
            const fix: ?Fix = if (c.steady)
                self.written(whole, fmt.alloc_print(self.a, $"{self.text(c.name)} in [{lo_text}..{hi_text}{close}"))
            else null;
            self.remark(whole, "a counting loop is written 'for i in [lo..hi) { … }' ('[lo..hi]' takes hi)", fix);
            self.pos = c.lo;
            const lo = self.expr(0);
            self.pos = c.hi;
            const hi = self.expr(0);
            self.go(c.close + 1);
            caps.push(.{ .name = self.text(c.name), .span = self.span_of(c.name), .quiet = !c.steady });
            operands.push(
                self.make(lo.span.to(hi.span), .{ .range = .{
                    .lo,
                    .hi,
                    .open_left = false,
                    .inclusive = c.inclusive
                } })
            );
        } else {
            const head = self.pos; // 名字从哪开始
            while (true) {
                var cap = Capture{};
                self.capture_item(&cap);
                caps.push(cap);
                if (!self.accept(.comma)) break;
            }
            const names = self.pos;
            if (self.is_ident("in")) {
                self.keyword();
            } else if (self.is_ident("of")) { // for x of xs（JavaScript）
                self.remark(
                    self.cur_span(), "a loop goes 'for item in items' ('in', not 'of')",
                    self.written(self.cur_span(), "in")
                );
                _ = self.advance();
            } else {
                _ = self.error_expected("'in' after the loop variable");
            }
            comptime_source = self.accept(.kw_comptime);
            // for a in xs, b in ys（一个名字跟着一个序列）：说名字写在一起，照改好的接着解析
            var more_names: []const u8 = "";
            while (true) {
                const more = if (caps.items.len > operands.items.len + 1) more_sources else 0;
                const item = self.loop_range(no_init | array_init | more);
                operands.push(item);
                if (!self.accept(.comma)) break;
                if (!self.is_ident_at(1, "in") and !(self.cur() == .star and self.is_ident_at(2, "in"))) continue;
                const at = self.pos;
                var cap = Capture{};
                self.capture_item(&cap);
                caps.push(cap);
                more_names = fmt.alloc_print(
                    self.a, $"{more_names}, {self.cut(self.span_of(at).begin, self.span_of(self.pos - 1).end)}"
                );
                _ = self.advance(); // in
            }
            if (more_names.len != 0) {
                const whole = self.span_of(head).to(self.span_of(self.pos - 1));
                const first = self.cut(self.span_of(head).begin, self.span_of(names - 1).end);
                var texts: []const u8 = "";
                for x, i in operands.items, [0..) {
                    texts = fmt.alloc_print(
                        self.a, $"{texts}{if (i != 0) ", " else ""}{self.cut(x.span.begin, x.span.end)}"
                    );
                }
                self.remark(
                    whole, "the names come first, then a sequence for each: 'for a, b in xs, ys { … }'",
                    self.written(whole, fmt.alloc_print(self.a, $"{first}{more_names} in {texts}"))
                );
            }
        }
        return self.for_body(start, label, caps.to_owned_slice(), operands.to_owned_slice(), comptime_source);
    }

    // "total {f("x")}"：没写 $，里头的引号把文本截断了，后面贴着一串不相干的
    fn unmarked_text(self: *Parser, start: usize, raw: []const u8) void {
        const open = raw.last_index_of("{") ?? return;
        if (raw[open..].contains("}") or self.cur() != .identifier or !self.glued(self.pos - 1)) return;
        const at = self.t[start].begin;
        self.error_with(
            self.span_of(start), "text with values in it starts with a '$': '$\"{name(\"x\")}\"'",
            .{ .title = "put a '$' in front", .begin = at, .end = at, .text = "$" }
        );
    }

    // for x in xs f(x);（C、Zig 里一句的循环体不用花括号）：照一句的块接着解析，改法是加上花括号。后面不像一句话的是 null
    fn bare_body(self: *Parser) ?*Node {
        const from = self.pos;
        const python = self.cur() == .colon and !self.t[#min(from + 1, self.t.len - 1)].newline_before; // for x in xs: f(x)
        if (python) _ = self.advance();
        if (self.silenced or self.cur() in .{ .eof, .semicolon, .r_brace, .r_paren, .fat_arrow, .colon }) return null;
        const before = self.diags.list.items.len;
        const in_prong = self.comma_first(); // "a" => for x in xs f(x),：逗号是分支的
        const one = if (in_prong) self.assign_expr() else self.stmt() ?? return null;
        const at = self.since(from);
        if (self.silenced) return null;
        if (self.diags.list.items.len != before) { // 这句自己有错：那个说过了；一层套一层的 for 每层都说
            if (one.data == .for_loop)
                self.error_at(
                    .{ .begin = at.begin, .end = self.t[from].end },
                    "the body of a 'for' is in braces: 'for x in xs { … }'"
                );
            return self.make(at, .{ .block = .{ .stmts = mem.dupe(self.a, *Node, &.{one}) } });
        }
        const text = fmt.alloc_print(self.a, $"{self.cut(at.begin, at.end)}{if (in_prong) ";" else ""}");
        self.remark(
            .{ .begin = at.begin, .end = self.t[from].end }, "the body of a 'for' is in braces: 'for x in xs { … }'",
            .{ .title = "put braces around it", .begin = at.begin, .end = at.end,
                .text = if (python) fmt.alloc_print(self.a, $" {{ {text[1..].trim()} }}")
                    else fmt.alloc_print(self.a, $"{{ {text} }}") }
        );
        const stmts = mem.dupe(self.a, *Node, &.{one});
        return self.make(at, .{ .block = .{ .stmts } });
    }

    // 从这里到这句话结束，先碰到的是括号外面的逗号，不是分号
    fn comma_first(self: *const Parser) bool {
        var depth: usize = 0;
        for x in self.t[self.pos..] {
            switch (x.kind) {
                .l_paren, .l_bracket, .l_brace, .dot_brace => depth += 1,
                .r_paren, .r_bracket, .r_brace => {
                    if (depth == 0) return false;
                    depth -= 1;
                },
                .comma => if (depth == 0) return true,
                .semicolon, .fat_arrow => if (depth == 0) return false,
                .eof => return false,
                else => {},
            }
        }
        return false;
    }

    // for (i, x) in xs.enumerate() {、for (i, x) in xs.iter().enumerate() {、for (i, x) in enumerate(xs) {：xs 的字、那个 ) 的下标
    fn enumerated(self: *const Parser) ?struct { items: []const u8, end: usize } {
        const from = self.pos + 6;
        var i = from;
        while (i < self.t.len and self.t[i].kind != .l_brace and self.t[i].kind != .eof) i += 1;
        if (i < from + 4 or i >= self.t.len or self.t[i].kind != .l_brace or self.t[i - 1].kind != .r_paren)
            return null;
        const end = i - 1;
        if (self.t[from].kind == .identifier and self.text(from) == "enumerate" and self.t[from + 1].kind == .l_paren)
            return .{ .items = self.cut(self.t[from + 2].begin, self.t[end].begin), .end };
        if (self.t[end - 1].kind != .l_paren or self.text(end - 2) != "enumerate") return null;
        var items = self.cut(self.t[from].begin, self.t[end - 3].begin);
        for tail in [_][]const u8{ ".iter()", ".iter_mut()", ".into_iter()" } {
            items = items.strip_suffix(tail) ?? items;
        }
        return .{ .items, .end };
    }

    // for 的头解析完以后：循环体
    fn for_body(
        self: *Parser, start: usize, label: []const u8, captures: []Capture, operands: []*Node, comptime_source: bool
    ) *Node {
        const body = if (self.cur() == .l_brace) self.block() else self.bare_body() ?? {
            _ = self.error_expected("a braced loop body");
            return self.make(self.since(start), .error_node);
        };
        if (self.cur() == .kw_else) {
            return self.unsupported(
                start,
                "'for … else' isn't part of basalt: use a function and return the result after the loop (an 'else' meant for the 'if' in front needs the loop in braces: 'if (c) { for … } else …')"
            );
        }
        const f = mem.create(self.a, For);
        f.* = .{ .operands, .captures, .body, .label, .comptime_source };
        return self.make(self.since(start), .{ .for_loop = f });
    }

    // {x:…} 的格式：文字，中间能夹算出来的宽度、精度（{s:<{w}}、{x:.{n}}）
    fn format_spec(self: *Parser, p: *IStringPart) void {
        if (self.cur() != .format_spec and self.cur() != .hole_begin) return;
        if (self.cur() == .format_spec and self.peek(1) != .hole_begin) {
            p.spec = self.cur_text();
            _ = self.advance();
            return;
        }
        var text = List(u8).init(self.a);
        while (true) {
            if (self.cur() == .format_spec) {
                text.append_slice(self.cur_text());
                _ = self.advance();
            } else if (self.accept(.hole_begin)) {
                const e = self.expr(0);
                if (text.items.len != 0 and text.items[^1] == '.') p.digits = e else p.wide = e;
                text.append_slice("{}");
                if (!self.expect(.hole_end)) break;
            } else break;
        }
        p.spec = text.to_owned_slice();
    }

    fn istring(self: *Parser) *Node {
        const start = self.pos;
        var parts = List(IStringPart).init(self.a);
        self.istring_parts(&parts, false);
        return self.make(self.since(start), .{ .istring = parts.to_owned_slice() });
    }

    // 多行字符串：\\ 的行原样、$\\ 的行带洞，能混着写（写模板时没有洞的行照抄，花括号不用写两遍）；有 $\\ 的整个是插值字符串
    fn multiline(self: *Parser) *Node {
        const start = self.pos;
        var parts = List(IStringPart).init(self.a);
        var value = List(u8).init(self.a); // 一直是 \\ 的行时的整个值
        var holes = false;
        while (true) {
            const line = self.cur_span();
            if (self.cur() == .ml_string_line) {
                const end: []const u8 = if (self.pos != start) "\n" else "";
                const text = self.cur_text()[2..];
                value.append_slice(end);
                value.append_slice(text);
                if (end.len + text.len != 0)
                    parts.push(.{ .span = line, .text = fmt.alloc_print(self.a, $"{end}{text}") });
                _ = self.advance();
            } else if (self.cur() == .istring_begin and self.cur_text() == "$\\\\") {
                holes = true;
                if (self.pos != start) parts.push(.{ .span = line, .text = "\n" });
                self.istring_parts(&parts, true);
            } else break;
        }
        return self.make(
            self.since(start),
            if (holes) .{ .istring = parts.to_owned_slice() } else .{ .string_lit = value.to_owned_slice() }
        );
    }

    // 一段插值字符串（$"…"，或者 $\\ 的一行）：开头的记号到 istring_end
    fn istring_parts(self: *Parser, parts: *List(IStringPart), raw: bool) void {
        _ = self.advance(); // $"、$\\
        while (self.cur() != .istring_end and self.cur() != .eof) {
            if (self.cur() == .istring_text) {
                const text = self.cur_text();
                parts.push(.{
                    .span = self.cur_span(),
                    .text = if (raw) braces_only(self.a, text) else unescape(self.a, text, true)
                });
                _ = self.advance();
            } else if (self.accept(.hole_begin)) {
                const s = self.pos;
                var p = IStringPart{ .expr = self.expr(0) };
                self.format_spec(&p);
                p.span = self.since(s);
                _ = self.expect(.hole_end);
                parts.push(p);
            } else {
                _ = self.error_expected("text or '{' in the interpolated string");
                break;
            }
        }
        _ = self.accept(.istring_end);
    }

    pub fn primary(self: *Parser, flags: u32) *Node {
        const start = self.pos;
        const s = self.cur_span();
        if (self.misnamed.items.contains(self.cur()) and self.peek(1) in .{
            .comma, .semicolon, .r_paren, .r_bracket, .r_brace, .dot
        } and !(self.cur() == .kw_error and self.peek(1) == .dot)) {
            const name = self.cur_text();
            _ = self.advance();
            return self.make(s, .{ .ident = name });
        }
        switch (self.cur()) {
            .identifier => {
                if (self.is_ident("foreach") and (self.peek(1) == .identifier
                    or self.peek(1) == .l_paren and self.kind_at(closes_at(self, self.pos + 1) + 1) == .l_brace)) { // foreach(3) 是调自己的函数
                    self.remark(
                        self.cur_span(), "'foreach' is written 'for' here", self.written(self.cur_span(), "for")
                    );
                    return self.for_loop(start, "");
                }
                // 别的语言里后面带着 { 的词。for、switch 的头里那个 { 是循环体，词就是个名字（for p in loop { … }）
                const block_word = self.peek(1) == .l_brace and flags & no_init == 0;
                if (self.is_ident("do") and block_word) return do_while(self, start);
                if (c_count(self, start)) |x| return x; // sizeof(xs) / sizeof(xs[0])
                if (self.is_ident("unsafe") and block_word) { // Rust、C#：这里没有这一层，里面的照常解析
                    const open = self.span_of(self.pos + 1);
                    self.remark(
                        s, "there's no 'unsafe' block here: the code is written as it is",
                        .{ .title = "remove 'unsafe'", .begin = s.begin, .end = open.begin, .text = "" }
                    );
                    _ = self.advance();
                    return self.block();
                }
                if (self.is_ident("class") and block_word) { // const P = class { … }
                    self.remark(
                        s,
                        "there's no 'class' here: a type with fields is a 'struct' (its functions go inside the braces too)",
                        self.written(s, "struct")
                    );
                    self.t[self.pos].kind = .kw_struct;
                    return self.primary(flags);
                }
                if ((self.is_ident("func") or self.is_ident("function"))
                        and self.peek(1) == .l_paren
                        and bodied(self)) {
                    // func(x int) int { … }、function (x) { … } 当值
                    self.error_at(
                        s,
                        "a function value is a lambda, with its parameters between bars: '|a: i32| => a + 1' (a longer body goes in braces: '|a: i32| => { … }')"
                    );
                    _ = self.advance();
                    self.skip_group(); // (…)
                    while (self.cur() != .l_brace and self.cur() != .semicolon and self.cur() != .eof)
                        _ = self.advance();
                    if (self.cur() == .l_brace) self.skip_group();
                    self.mend();
                    return self.make(self.since(start), .{ .block = .{ .stmts = &.{} } });
                }
                if (self.is_ident("inline") and self.peek(1) == .kw_while)
                    return self.unsupported(start, "'inline while' isn't part of basalt: use 'while'");
                if (self.is_ident("inline") and self.peek(1) == .kw_for)
                    return self.unsupported(start, "'inline for' isn't part of basalt, and a loop isn't a value");
                if (self.is_ident("loop") and block_word) { // Rust 的 loop { … }
                    self.remark(
                        s, "there's no 'loop' here: write 'while (true) { … }'", self.written(s, "while (true)")
                    );
                    _ = self.advance();
                    const w = mem.create(self.a, While);
                    w.* = .{
                        .cond = self.make(s, .{ .bool_lit = true }), .cont = null, .body = self.branch(), .label = "",
                        .capture = null
                    };
                    return self.make(self.since(start), .{ .while_loop = w });
                }
                if (self.is_ident("match") and match_ahead(self)) { // 值没套括号的由 switch 的条件说
                    self.remark(s, "'match' is written 'switch' here", self.written(s, "switch")); // 照 switch 接着解析
                    self.t[self.pos].kind = .kw_switch;
                    return self.switch_expr(start, "");
                }
                if (self.is_ident("f16")) self.needs.half_float = true;
                // 标签只用于循环和 switch。
                const k2 = self.peek(2);
                if (self.peek(1) == .colon
                        and (k2 == .l_brace or k2 == .kw_while or k2 == .kw_for or k2 == .kw_switch)) {
                    const label = self.cur_text();
                    _ = self.advance();
                    _ = self.advance();
                    if (self.cur() == .kw_while) return self.while_loop(start, label);
                    if (self.cur() == .kw_for) return self.for_loop(start, label);
                    if (self.cur() == .kw_switch) return self.switch_expr(start, label);
                    return self.reject_block(start, "labeled blocks are not supported; use a function and 'return'");
                }
                if (self.is_ident("packed") and self.peek(1) == .kw_struct) { // packed struct(u8) { … }
                    self.keyword();
                    return self.container_type(.struct_, true);
                }
                var name = self.cur_text();
                _ = self.advance();
                if (name.len >= 2 and name[0] == '`') name = name[1..^1];
                return self.make(s, .{ .ident = name });
            },
            .int_lit => {
                _ = self.advance();
                return self.make(s, .{ .int_lit = self.text(start) });
            },
            .float_lit => {
                _ = self.advance();
                return self.make(s, .{ .float_lit = self.text(start) });
            },
            .char_lit => {
                _ = self.advance();
                return self.make(s, .{ .char_lit = decode_char(self.a, self.text(start)) });
            },
            .string_lit => {
                _ = self.advance();
                const raw = self.text(start);
                self.unmarked_text(start, raw);
                return self.make(s, .{ .string_lit = unescape(self.a, raw[1..^1], false) });
            },
            .ml_string_line => return self.multiline(),
            .istring_begin => return if (self.cur_text() == "$\\\\") self.multiline() else self.istring(),
            .kw_true, .kw_false => {
                _ = self.advance();
                return self.make(s, .{ .bool_lit = self.text(start) == "true" });
            },
            .kw_null => {
                _ = self.advance();
                return self.make(s, .null_lit);
            },
            .kw_undefined => {
                _ = self.advance();
                return self.make(s, .undefined_lit);
            },
            .kw_unreachable => {
                _ = self.advance();
                return self.make(s, .unreachable_lit);
            },
            .kw_self_type => {
                _ = self.advance();
                return self.make(s, .self_type);
            },
            .l_paren => {
                if (c_cast(self, start, flags)) |x| return x; // (double)total
                _ = self.advance();
                const e = self.expr(0);
                if (self.cur() != .comma) {
                    _ = self.expect(.r_paren);
                    // (a / b).toFixed(1)：后面还接着的，从左括号算起——不然整个式子的原文少半个括号
                    if (self.cur() in .{ .dot, .l_bracket, .question_dot } and !self.newline_before())
                        e.span = self.since(start);
                    return e;
                }
                var all = List(InitItem).init(self.a); // (1, 2)
                all.push(.{ .value = e });
                while (self.accept(.comma) and self.cur() != .r_paren) all.push(.{ .value = self.expr(0) });
                _ = self.expect(.r_paren);
                const whole = self.since(start);
                if (self.cur() == .fat_arrow) return self.make(whole, .error_node); // (a, b) => a + b：参数，不是元组
                const inside = self.cut(whole.begin + 1, whole.end - 1).trim();
                self.remark(
                    whole, "a tuple is written '.{ a, b }' here (parentheses only group)",
                    self.written(whole, fmt.alloc_print(self.a, $".{{ {inside} }}"))
                );
                self.mark_broken(); // 元素的类型多半落不上：这条语句里连带的不报
                return self.make(whole, .{ .anon_init = all.to_owned_slice() });
            },
            .dot_brace => {
                _ = self.advance();
                const its = self.init_items();
                return self.make(self.since(start), .{ .anon_init = its });
            },
            .dot => {
                _ = self.advance();
                var ns: Span = .{};
                const name = self.name_after_dot(&ns);
                if (name.len != 0) self.members.push(self.a, ns);
                // .walking{ .speed = 2 }、.hit{ 3 }：带负载的变体整个写在 .{ … } 里
                if (flags & no_init == 0
                        and self.cur() == .l_brace
                        and !self.newline_before()
                        and self.cur_span().begin == ns.end) {
                    const from = self.cur_span().begin;
                    _ = self.advance();
                    const inside = self.make(self.since(start), .{ .anon_init = self.init_items() });
                    const whole = self.since(start);
                    self.remark(
                        whole, "a variant with a payload is written '.{ .NAME = PAYLOAD }'",
                        self.written(whole, fmt.alloc_print(self.a, $".{{ .{name} = .{self.cut(from, whole.end)} }}"))
                    );
                    const items = mem.alloc(self.a, InitItem, 1);
                    items[0] = .{ .name, .name_span = ns, .value = inside };
                    return self.make(self.since(start), .{ .anon_init = items });
                }
                return self.make(self.since(start), .{ .enum_lit = name });
            },
            .annotation => {
                if (from_zig(self, start)) |n| return n;
            },
            .builtin => {
                const name = self.cur_text()[1..];
                _ = self.advance();
                if (name == "hash") self.needs.hash = true;
                if (name == "fn_box" and self.cur() == .l_paren) return self.fn_box_call(start, name);
                if (name == "tail" and self.cur() != .l_paren) { // return #tail f(x);
                    const one = mem.alloc(self.a, *Node, 1);
                    one[0] = self.postfix(self.primary(flags), flags);
                    return self.make(self.since(start), .{ .builtin_call = .{ .name, .args = one } });
                }
                const bargs: []*Node = if (self.cur() == .l_paren) self.args() else &.{};
                if ((name == "expect" and bargs.len == 1) or name == "expect_error") self.note_assertion();
                if (self.test_context and name == "expect_snapshot") self.needs.test_snapshots = true;
                if (name == "panic" and bargs.len == 1 and bargs[0].data == .istring)
                    for part in bargs[0].data.istring { if (part.expr != null) self.needs.panic_text = true; }
                if (name == "where" and self.cur() == .l_brace and !self.newline_before()) {
                    // #where (m) { … } else { … }：向量掩码上的分支，两个块接在实参后面
                    var all = List(*Node).init(self.a);
                    all.append_slice(bargs);
                    all.push(self.block());
                    if (self.accept(.kw_else)) all.push(self.block());
                    return self.make(self.since(start), .{ .builtin_call = .{ .name, .args = all.to_owned_slice() } });
                }
                return self.make(self.since(start), .{ .builtin_call = .{ .name, .args = bargs } });
            },
            .kw_extern => if (self.peek(1) == .kw_struct or self.peek(1) == .kw_union) { // extern struct { … }（Zig）
                self.remark(
                    self.cur_span(), "a struct is laid out the way C does it already: leave 'extern' out",
                    self.written(.{ .begin = self.cur_span().begin, .end = self.span_of(self.pos + 1).begin }, "")
                );
                _ = self.advance();
                return self.primary(flags);
            },
            .kw_struct => return self.container_type(.struct_, false),
            .kw_enum => return data_enum(self) ?? self.container_type(.enum_, false),
            .kw_union => return self.container_type(.union_, false),
            .kw_interface => return self.interface_type(),
            .kw_opaque => return self.unsupported(
                start,
                "'opaque' types aren't part of basalt: a C handle is '*anyopaque' (or the type C headers bring in); your own type is a struct"
            ),
            .kw_error => {
                _ = self.advance();
                if (self.accept(.dot)) { // error.name
                    var ns: Span = .{};
                    const name = self.expect_ident(&ns);
                    return self.make(self.since(start), .{ .error_lit = name });
                }
                return lone_error(self, start);
            },
            .kw_distinct => {
                _ = self.advance();
                const base = self.type_expr();
                return self.make(self.since(start), .{ .distinct_type = base });
            },
            .kw_switch => return self.switch_expr(self.pos, ""),
            .kw_fn => return self.fn_type(false),
            .pipe, .pipe2 => return self.lambda(),
            .infer => { // $T
                const name = self.cur_text()[1..];
                _ = self.advance();
                return self.make(self.since(start), .{ .infer_type = name });
            },
            .kw_if => return self.if_expr(flags),
            .kw_while => return self.while_loop(start, ""),
            .kw_for => return self.for_loop(start, ""),
            .l_brace => {
                if (braces_as_value(self)) {
                    // {"a": 1}：没有这样的字面量
                    if (self.peek(1) == .string_lit and self.peek(2) == .colon)
                        return self.reject_block(
                            start,
                            "there's no map literal here: a struct value is '.{ .name = value }'; keys known only at run time go in a HashMap ('m.put(a, key, value)')"
                        );
                    // {1, 2, 3}、{ .x = 1 }（C 的初始化）、{ x: 1 }（JS）：报一条、带改法，照 .{ … } 接着解析（x: 1 在里面另说）
                    const empty = self.peek(1) == .r_brace;
                    const fields = self.peek(1) == .dot or (self.peek(1) == .identifier and self.peek(2) == .colon);
                    self.remark(
                        self.cur_span(),
                        if (empty) "nothing in braces is written with a dot in front: '.{}'"
                            else if (fields) "a struct value in braces is written with a dot in front: '.{ .x = 1 }'"
                            else "a list of values in braces is written with a dot in front: '.{ 1, 2, 3 }'",
                        self.written(self.cur_span(), ".{")
                    );
                    self.mark_broken(); // 要的是切片时还差一个 &：这条语句里连带的不报
                    self.t[self.pos].kind = .dot_brace;
                    const list = self.primary(flags);
                    self.mend();
                    return list;
                }
                return self.reject_block(
                    start,
                    self.locked_part()
                        ?? if (self.pos > 0 and self.kind_at(self.pos - 1) == .kw_comptime)
                        "a block gives no value: put the work in a function, and call it when compiling, 'const table = comptime make();'"
                        else "standalone blocks are not supported; move the statements into the enclosing body or a function"
                );
            },
            .kw_return => {
                _ = self.advance();
                if (self.cur() == .l_brace and !self.newline_before()) {
                    if (self.peek(1) == .r_brace) { // Zig 的 return {};
                        const at = self.cur_span().to(self.span_of(self.pos + 1));
                        const from = self.t[self.pos - 1].end;
                        self.remark(
                            at, "there's nothing to return: just 'return;'",
                            .{ .title = "remove the '{}'", .begin = from, .end = at.end, .text = "" }
                        );
                        self.skip_group();
                        return self.make(self.since(start), .{ .return_expr = null });
                    }
                    return self.reject_block(
                        start,
                        "a block isn't a value to return; if this is the body of the loop ('for x in f() catch return { … }'), put what comes before it in a variable first"
                    );
                }
                const v: ?*Node = if (self.can_start_expr()) self.expr(flags) else null;
                return self.make(self.since(start), .{ .return_expr = v });
            },
            .kw_break => {
                _ = self.advance();
                var label: []const u8 = "";
                if (self.accept(.colon)) label = self.expect_ident(null) else label = self.bare_label();
                if (self.can_start_expr()) {
                    self.error_at(
                        self.cur_span(),
                        "'break' cannot carry a value: assign to a variable declared above, then break. A '{ … }' branch of a switch, an if or a catch gives no value either: make it one expression, or a function that returns it"
                    );
                    _ = self.expr(flags);
                }
                return self.make(self.since(start), .{ .break_expr = label });
            },
            .kw_continue => {
                _ = self.advance();
                var label: []const u8 = "";
                var v: ?*Node = null;
                if (self.accept(.colon)) {
                    label = self.expect_ident(null);
                    if (self.can_start_expr()) v = self.expr(flags); // continue :sw 下一个值
                } else {
                    label = self.bare_label();
                }
                return self.make(self.since(start), .{ .continue_expr = .{ .label, .value = v } });
            },
            else => {},
        }
        if (self.cur() == .invalid) { // 词法报过的一个记号（写坏的数、没收尾的字）：当一个值，后面的照常解析
            self.mark_broken();
            _ = self.advance();
            return self.make(s, .error_node);
        }
        _ = self.error_expected("an expression");
        return self.make(s, .error_node);
    }

    fn can_start_expr(self: *const Parser) bool {
        return switch (self.cur()) {
            .semicolon, .r_paren, .r_brace, .r_bracket, .comma, .eof, .kw_else, .hole_end => false,
            else => true,
        };
    }

    // interface { 方法（带体的是默认实现）、use Other;、const Item: type; }
    fn interface_type(self: *Parser) *Node {
        const outer = self.in_interface;
        self.in_interface = true;
        defer self.in_interface = outer;
        const start = self.pos;
        _ = self.advance(); // interface
        const opened = self.expect(.l_brace);
        var methods = List(*Node).init(self.a);
        var uses = List(*Node).init(self.a);
        var assoc = List(FieldDecl).init(self.a);
        while (opened and self.cur() != .r_brace and self.cur() != .eof) {
            const s = self.pos;
            self.stmt_from = s; // 成员里的语法错只算这个成员是坏的
            const at = self.attrs();
            const is_pub = self.accept(.kw_pub);
            if (self.cur() == .kw_fn) {
                if (self.fn_decl(s, is_pub, at)) |f| methods.push(f);
            } else if (self.is_ident("use")) {
                self.keyword();
                uses.push(self.type_expr());
                _ = self.expect(.semicolon);
            } else if (self.accept(.kw_const)) {
                var f = FieldDecl{};
                f.name = self.expect_ident(&f.span);
                _ = self.expect(.colon);
                f.ty = self.declared_type();
                _ = self.expect(.semicolon);
                assoc.push(f);
            } else {
                _ = self.error_expected(
                    if (self.cur() == .identifier and self.peek(1) == .l_paren) "'fn' in front of the method's name"
                        else "a method, 'use' or 'const' in the interface"
                );
            }
            if (self.silenced) self.recover_item(s);
            if (self.pos == s) _ = self.advance();
        }
        _ = self.expect(.r_brace);
        const m = methods.to_owned_slice();
        const u = uses.to_owned_slice();
        const asc = assoc.to_owned_slice();
        const it = mem.create(self.a, Interface);
        it.* = .{ .methods = m, .uses = u, .assoc = asc };
        return self.make(self.since(start), .{ .interface_type = it });
    }

    // 上一个成员读完了，这里又是一个成员的开头：中间漏了逗号
    fn member_ahead(self: *const Parser, kind: ContainerKind) bool {
        if (self.param_ahead()) return true;
        return switch (self.cur()) {
            .kw_pub, .kw_fn, .kw_const, .kw_var => self.newline_before(),
            .identifier => kind != .struct_ and switch (self.peek(1)) { .comma, .r_brace, .eq => true, else => false },
            else => false,
        };
    }

    // struct { 字段 } / enum(u8) { 成员 } / union(enum) { 变体 }；成员和方法、常量可以混着写
    // 到合上的 } 为止只有用逗号隔开的类型：不是声明开头的，也没有冒号、分号、等号
    fn types_only(self: *const Parser) bool {
        if (self.cur() not in .{ .identifier, .l_bracket, .star, .question, .bang, .dot_brace }) return false;
        var depth: i32 = 0;
        if (self.cur() == .identifier and self.peek(1) in .{ .kw_fn, .kw_pub, .kw_const, .kw_var }) return false; // static fn …
        for x in self.t[self.pos..] {
            if (depth == 0) switch (x.kind) {
                .r_brace => return true,
                .colon, .semicolon, .eq, .eof => return false,
                else => {},
            };
            depth += bracket_delta(x.kind);
        }
        return false;
    }

    fn container_type(self: *Parser, kind: ContainerKind, packed: bool) *Node {
        const start = self.pos;
        _ = self.advance(); // struct / enum / union
        var tag: ?*Node = null;
        var tag_enum = false;
        if (packed and self.cur() != .l_paren) packed_width(self, start);
        if (self.cur() == .l_paren) {
            if (kind == .struct_ and !packed) {
                // struct(T) { … }（想写带类型参数的结构体）：括号里是大写开头的名字、带冒号 / 逗号的不是位宽
                const inside = self.text(self.pos + 1);
                const generic = self.peek(1) == .identifier
                    and (self.peek(2) != .r_paren or (inside.len != 0 and inside[0] >= 'A' and inside[0] <= 'Z'));
                self.error_at(
                    self.cur_span(),
                    if (generic) "a struct takes no parameters: a type with type parameters is declared like a function, 'const Stack(T: type) = struct { … };'"
                    else "only a 'packed struct(u8)' takes a backing integer"
                );
            }
            _ = self.advance();
            if (kind == .union_ and self.accept(.kw_enum)) {
                tag_enum = true;
            } else {
                tag = self.type_expr();
            }
            _ = self.expect(.r_paren);
        }
        _ = inheritance(self, self.pos);
        const opened = self.expect(.l_brace);
        if (opened and kind == .struct_ and !packed and self.types_only()) { // struct { i32, bool }（Zig、Rust 的 struct P(i32, bool)）
            const from = self.cur_span().begin;
            const its = self.init_items();
            const inner = self.cut(from, self.span_of(self.pos - 1).begin).trim_end(); // init_items 连 } 一起吃掉了
            const whole = self.since(start);
            self.remark(
                whole, "a tuple's type is written '.{ A, B }'",
                self.written(whole, fmt.alloc_print(self.a, $".{{ {inner} }}"))
            );
            return self.make(whole, .{ .anon_init = its });
        }
        var fields = List(FieldDecl).init(self.a);
        var decls = List(*Node).init(self.a);
        while (opened and self.cur() != .r_brace and self.cur() != .eof) {
            const s = self.pos;
            self.stmt_from = s; // 成员里的语法错只算这个成员是坏的
            const at = self.attrs();
            if (self.test_only_ahead()) { // 只在文件顶层：报了以后当普通的声明分析
                self.error_at(self.cur_span(), "'test' declarations go at the top level of a file");
                _ = self.advance();
            }
            if (access_section(self)) continue; // public:（C++）
            const still = self.is_ident("static");
            foreign_modifiers(self, true);
            const is_pub = self.accept(.kw_pub);
            foreign_modifiers(self, true);
            if (kind == .struct_ and class_member(self, still)) continue; // int size() const { … }、Matrix(int r) : rows(r) {}
            if (kind == .struct_ and script_member(self, still)) continue; // add(x: number): boolean { … }、count = 1;
            if (kind == .struct_ and !self.silenced and c_field(self)) continue; // char name[16];
            if (self.peek(1) == .identifier and self.peek(2) == .l_paren
                    and self.cur() == .identifier and self.cur_text() in .{ "func", "fun", "function", "def" }) {
                self.remark(
                    self.cur_span(), "a function is declared with 'fn': 'fn name(a: i32) i32 { … }'",
                    self.written(self.cur_span(), "fn")
                );
                self.t[self.pos].kind = .kw_fn;
            }
            // enum { a, b, _ }（Zig 的“别的值也算”）：没有这种
            if (kind == .enum_ and self.is_ident("_") and self.peek(1) in .{ .comma, .r_brace }) {
                self.remark(
                    self.cur_span(),
                    "an enum lists all of its members, there's no '_' for the rest: a number that may be none of them goes through 'num.checked_cast(n, Kind)' (std.core.num), null when it is",
                    .{
                        .title = "remove it",
                        .begin = self.cur_span().begin,
                        .end = self.span_of(self.pos + 1).begin,
                        .text = ""
                    }
                );
                _ = self.advance();
                _ = self.accept(.comma);
                continue;
            }
            // error: []const u8、enum { defer, other }：成员的位置上，后面跟着冒号（枚举、联合还有逗号、等号）的关键字是名字
            const after = self.peek(1);
            if (self.cur() != .kw_self_type and #tag_name(self.cur()).starts_with("kw_")
                    and (after == .colon or (kind != .struct_ and after in .{ .comma, .r_brace, .eq })))
                self.t[self.pos].kind = .identifier;
            const k = self.cur();
            if (k == .kw_fn or k == .kw_export or k == .kw_extern or (k == .kw_comptime and self.peek(1) == .kw_fn)) {
                if (self.fn_decl(s, is_pub, at)) |f| decls.push(f);
            } else if (k == .kw_const or k == .kw_var) {
                if (self.var_decl(s, is_pub, at, true)) |d| decls.push(d);
            } else if (k == .kw_comptime and self.peek(1) == .l_brace) { // comptime { … }：类型（泛型的每个实例）解析完以后编译期跑一次
                if (at.len > 0)
                    self.error_at(at[0].span, "attributes go on declarations and loops, not on a 'comptime' block");
                if (is_pub) self.error_at(self.cur_span(), "a 'comptime' block isn't a declaration: it takes no 'pub'");
                _ = self.advance();
                const b = self.block();
                decls.push(self.make(self.since(s), .{ .comptime_expr = b }));
            } else if (self.is_ident("use") and self.peek(1) == .identifier and self.peek(2) != .colon) { // 只在接口里，检查报
                self.keyword();
                const target = self.type_expr();
                _ = self.expect(.semicolon);
                decls.push(self.make(self.since(s), .{ .use_decl = target }));
            } else if (k == .identifier and (self.peek(1) == .colon
                or (self.peek(1) == .question and self.peek(2) == .colon)
                or kind != .struct_ or foreign_member(self))) {
                // 字段 / 变体：名字 [: 类型] [= 值]；结构体的字段一定有类型，枚举的成员没有
                var f = FieldDecl{};
                if (kind == .struct_ and self.peek(1) == .identifier) { // int x;（C）、x i32（Go）：说这里怎么写，接着解析
                    const first = self.cur_span();
                    const second = self.span_of(self.pos + 1);
                    const type_first = type_word(self.cur_text());
                    const name = if (type_first) self.text(self.pos + 1) else self.cur_text();
                    const ty = if (type_first) self.cur_text() else self.text(self.pos + 1);
                    self.remark(
                        first.to(second),
                        "a field is written 'NAME: TYPE'",
                        self.written(first.to(second), fmt.alloc_print(self.a, $"{name}: {ty}"))
                    );
                    if (type_first) {
                        f.ty = self.declared_type();
                        f.name = self.expect_ident(&f.span);
                    } else {
                        f.name = self.expect_ident(&f.span);
                        f.ty = self.declared_type();
                    }
                } else {
                    f.name = self.expect_ident(&f.span);
                    const maybe = optional_mark(self, "a field");
                    if (self.accept(.colon)) f.ty = self.declared_type();
                    if (maybe) if (f.ty) |t| { f.ty = self.make(t.span, .{ .optional_type = t }); }
                }
                var fat = List(Attr).init(self.a);
                fat.append_slice(at);
                if (self.cur() == .annotation) fat.append_slice(self.attrs()); // 字段的属性写在类型后面
                if (zig_align(self, s)) |x| fat.push(x);
                f.attrs = fat.to_owned_slice();
                if (self.accept(.eq)) f.value = self.expr(0);
                fields.push(f);
                if (self.cur() == .semicolon) { // 别的语言的字段以 ; 结尾
                    self.remark(
                        self.cur_span(), "a field ends with ',' (not ';')", self.written(self.cur_span(), ",")
                    );
                    _ = self.advance();
                } else if (self.cur() != .r_brace and !self.another(self.member_ahead(kind))) {
                    _ = self.expect(.comma);
                }
            } else {
                _ = self.error_expected(if (kind == .struct_) "a field, method or constant"
                    else "a member, method or constant");
            }
            if (self.silenced) self.recover_item(s);
            if (self.pos == s) _ = self.advance(); // 一个记号都没吃：跳过它
        }
        _ = self.expect(.r_brace);
        const fs = fields.to_owned_slice();
        const ds = decls.to_owned_slice();
        const ct = mem.create(self.a, Container);
        ct.* = .{ .kind, .tag, .tag_enum, .fields = fs, .decls = ds, .packed };
        return self.make(self.since(start), .{ .container_type = ct });
    }

    // 第 i 个记号所在那一行开头的空白
    pub fn indent_at(self: *const Parser, i: usize) []const u8 {
        var from = self.t[i].begin as usize;
        while (from > 0 and self.src[from - 1] != '\n') from -= 1;
        var to = from;
        while (to < self.src.len and (self.src[to] == ' ' or self.src[to] == '\t')) to += 1;
        return self.src[from..to];
    }

    // 接下来是这里的写法的分支头（值, 值 => 、else =>）：这一层里先碰到 =>，前面没有 ; = { }
    pub fn prong_ahead(self: *const Parser) bool {
        if (self.cur() == .kw_else) return true;
        if (self.cur() == .kw_const or self.cur() == .kw_var) return false;
        var depth: i32 = 0;
        var i = self.pos;
        while (i < self.t.len) {
            const k = self.t[i].kind;
            if (depth == 0 and k == .fat_arrow) return true;
            if (k == .eof or k == .semicolon or k == .eq or k == .l_brace or k == .r_brace or k == .pipe) return false;
            depth += bracket_delta(k);
            if (depth < 0) return false;
            i += 1;
        }
        return false;
    }

    // Rust / Swift 的 .circle(r) =>：这里取里面的值写在箭头后面，.circle => |r|；里面是个字面量的（.op('+') =>）是取出来再比。
    // 报一条、带改法，照这里的写法接着解析
    fn payload_pattern(self: *Parser, pr: *Prong) void {
        if (pr.items.len != 1) return;
        if (self.cur() == .kw_if) return self.guard_before_arrow(pr);
        if (self.cur() != .fat_arrow or pr.items[0].data != .call) return;
        const call = pr.items[0].data.call;
        if (call.callee.data != .enum_lit or call.args.len != 1) return;
        const variant = call.callee.data.enum_lit;
        const inner = call.args[0];
        if (is_literal(inner)) {
            const value = self.cut(inner.span.begin, inner.span.end);
            const text = fmt.alloc_print(self.a, $".{variant} => |v| where (v == {value})");
            self.remark(
                pr.items[0].span,
                fmt.alloc_print(
                    self.a, $"a prong names the variant; what's inside it is compared after the arrow: '{text} …'"
                ),
                self.written(pr.items[0].span.to(self.cur_span()), text)
            );
            const cap = mem.alloc(self.a, Capture, 1);
            cap[0] = .{ .name = "v", .span = inner.span };
            const v = self.make(inner.span, .{ .ident = "v" });
            pr.items[0] = call.callee;
            pr.captures = cap;
            pr.guard = self.make(
                inner.span, .{ .binary = .{ .op = .eq_eq, .op_span = inner.span, .lhs = v, .rhs = inner } }
            );
            return;
        }
        if (inner.data != .ident) return;
        const text = fmt.alloc_print(self.a, $".{variant} => |{inner.data.ident}|");
        self.remark(
            pr.items[0].span,
            fmt.alloc_print(self.a, $"a variant's value is captured after the arrow: '{text} …'"),
            self.written(pr.items[0].span.to(self.cur_span()), text)
        );
        const cap = mem.alloc(self.a, Capture, 1);
        cap[0] = .{ .name = inner.data.ident, .span = inner.span };
        pr.items[0] = call.callee;
        pr.captures = cap;
    }

    // 分支里能直接拿来比的：数、字符、文字、真假、.名字、前面带负号的数
    fn is_literal(n: *const Node) bool {
        return switch (n.data) {
            .int_lit, .float_lit, .char_lit, .string_lit, .bool_lit, .enum_lit => true,
            .unary => |u| u.op == .minus and is_literal(u.operand),
            else => false,
        };
    }

    pub fn is_word(self: *const Parser, i: usize, word: []const u8) bool {
        return self.kind_at(i) == .identifier and self.text(i) == word;
    }

    // 停在 | 上：后面是不是 |v| =>、|*v, i| =>（捕获写到箭头前面去了）；是就给 => 在第几个记号
    fn capture_ahead(self: *const Parser) ?usize {
        var i = self.pos + 1;
        while (true) : (i += 1) {
            if (self.kind_at(i) == .star) i += 1;
            if (self.kind_at(i) != .identifier) return null;
            i += 1;
            if (self.kind_at(i) != .comma) break;
        }
        return if (self.kind_at(i) == .pipe and self.kind_at(i + 1) == .fat_arrow) i + 1 else null;
    }

    // 停在 | 上：把 |v, i| 收进 pr
    fn captures(self: *Parser, pr: *Prong) void {
        _ = self.advance();
        var caps = List(Capture).init(self.a);
        while (self.cur() != .pipe and self.cur() != .eof) {
            var c = Capture{};
            self.capture_item(&c);
            caps.push(c);
            if (!self.accept(.comma)) break;
        }
        _ = self.expect(.pipe);
        pr.captures = caps.to_owned_slice();
    }

    // Rust 的 .circle if big =>：条件写在箭头后面，.circle => where (big)
    fn guard_before_arrow(self: *Parser, pr: *Prong) void {
        const at = self.cur_span();
        _ = self.advance();
        const cond = self.expr(0);
        if (self.cur() != .fat_arrow or self.silenced) return;
        const raw = self.cut(cond.span.begin, cond.span.end);
        const text = if (raw.starts_with("(") and raw.ends_with(")")) fmt.alloc_print(self.a, $"=> where {raw}")
            else fmt.alloc_print(self.a, $"=> where ({raw})");
        self.remark(
            at, fmt.alloc_print(self.a, $"a prong's condition goes after the arrow: '{text} …'"),
            self.written(at.to(self.cur_span()), text)
        );
        pr.guard = cond;
    }

    // 又是一个分支的开头：上一个后面漏了逗号
    fn next_prong(self: *const Parser) bool {
        if (!self.newline_before()) return false;
        return switch (self.cur()) {
            .kw_else, .int_lit, .char_lit, .string_lit, .identifier => true,
            .dot => self.peek(1) == .identifier,
            else => false,
        };
    }

    fn switch_expr(self: *Parser, start: usize, label: []const u8) *Node {
        _ = self.advance(); // switch
        if (self.cur() == .l_brace) { // Go 的 switch { case x > 5: … }
            self.error_at(
                self.cur_span(),
                "a switch takes a value to look at; a row of conditions is 'if (a) { … } else if (b) { … } else { … }'"
            );
            self.go(closes_at(self, self.pos) + 1);
            self.mend();
            self.silenced = false;
            return self.make(self.since(start), .{ .block = .{ .stmts = &.{} } });
        }
        const operand = self.condition();
        const opened = self.expect(.l_brace);
        var prongs = List(Prong).init(self.a);
        const outer = self.stmt_from;
        defer self.stmt_from = outer;
        while (opened and self.cur() != .r_brace and self.cur() != .eof) {
            const ps = self.pos;
            self.stmt_from = ps; // 一个分支里的语法错只算这个分支是坏的
            var pr = Prong{};
            if (c_prong_ahead(self)) { // C 的 case 值: … break; 和 default:
                pr = c_prong(self, ps);
                prongs.push(pr);
                if (self.silenced) self.recover_item(ps);
                continue;
            }
            if (self.is_ident("inline") and self.peek(1) in .{ .dot, .kw_else, .int_lit, .string_lit, .identifier }) { // Zig 的 inline 分支
                self.remark(
                    self.cur_span(),
                    if (self.peek(1) == .kw_else)
                        "there's no 'inline' on a prong: 'else => |x| …' is worked out for each alternative on its own as it is"
                    else "prongs aren't written 'inline': inside one, the value switched on is still there, look at it again",
                    self.written(
                        self.cur_span().to(self.span_of(self.pos + 1)),
                        self.cut(self.t[self.pos + 1].begin, self.t[self.pos + 1].end)
                    )
                );
                _ = self.advance();
            }
            if (self.accept(.kw_else)) {
                pr.is_else = true;
            } else if ((self.is_ident("_") or self.is_ident("default")) and self.peek(1) == .fat_arrow) {
                // Rust 的 _ =>、Java / C# 的 default =>
                self.remark(
                    self.cur_span(), "the prong for everything else is 'else => …' here",
                    self.written(self.cur_span(), "else")
                );
                _ = self.advance();
                pr.is_else = true;
            } else {
                var items = List(*Node).init(self.a);
                while (true) {
                    items.push(self.prong_item("a switch prong"));
                    if (self.cur() != .comma or self.peek(1) == .fat_arrow) break;
                    _ = self.advance();
                }
                pr.items = items.to_owned_slice();
                self.payload_pattern(&pr);
            }
            if (self.cur() == .pipe) if (self.capture_ahead()) |arrow| { // .px |v| => v
                const names = self.text_of(self.pos, arrow);
                const at = self.cur_span().to(self.span_of(arrow));
                self.remark(
                    at, fmt.alloc_print(self.a, $"a prong's names go after the arrow: '=> {names} …'"),
                    self.written(at, fmt.alloc_print(self.a, $"=> {names}"))
                );
                self.captures(&pr);
            };
            if (pr.items.len == 1 and self.cur() == .identifier and self.peek(1) == .fat_arrow) {
                const cap = mem.alloc(self.a, Capture, 1);
                cap[0] = .{};
                self.capture_item(&cap[0]);
                pr.captures = cap;
            }
            if (!self.expect(.fat_arrow)) {
                self.recover_item(self.pos);
                continue;
            }
            if (pr.captures.len == 0 and self.starts_capture() and self.cur() == .pipe) self.captures(&pr);
            if (self.is_ident("where") and self.peek(1) == .l_paren) { // 守卫
                self.keyword();
                _ = self.expect(.l_paren);
                pr.guard = self.expr(0);
                _ = self.expect(.r_paren);
            }
            pr.body = self.branch();
            pr.span = self.since(ps);
            prongs.push(pr);
            if (self.silenced) { // 跳到这个分支的逗号之后（或 } 之前）：后面的分支接着分析
                self.recover_item(ps);
                continue;
            }
            if (self.cur() == .semicolon) { // .a => x;：分支之间是逗号
                self.remark(
                    self.cur_span(), "a switch prong ends with ',' (not ';')", self.written(self.cur_span(), ",")
                );
                _ = self.advance();
                continue;
            }
            if (!self.another(self.next_prong())) break;
        }
        _ = self.expect(.r_brace);
        return self.make(self.since(start), .{ .switch_expr = .{
            .operand,
            .prongs = prongs.to_owned_slice(),
            .label
        } });
    }
};

// 分析 text：先切记号（词法的诊断也记进 diags），再出语法树。树从 a（用 Arena）分配；诊断的说法从 diags.a 分配
pub fn parse(a: mem.Allocator, text: []const u8, diags: *Diags) Module {
    return parse_part(a, text, 0, text.len as u32, diags);
}

/// 只解析 text 的 [from, to) 这一段（几个完整的顶层声明）；位置都是在整篇 text 里的
pub fn parse_part(a: mem.Allocator, text: []const u8, from: u32, to: u32, diags: *Diags) Module {
    if (from == 0 and to as usize == text.len) if (python_file(a, text, diags)) |m| return m; // 整份照 Python 写的
    const before = diags.list.items.len;
    const toks = lexer.lex(a, text[from..to], diags);
    if (from != 0) {
        for *t in toks { t.begin += from; t.end += from; }
        for *d in diags.list.items[before..] { d.begin += from; d.end += from; }
    }
    // 记号都切得对才看括号（少一个引号的，后面的括号都在字符串里）
    if (diags.list.items.len != before) return parse_from(a, text, toks, diags, true);
    var b = balance.Balancer{ .a, .src = text, .toks };
    const whole = b.balanced();
    var m = parse_from(a, text, whole, diags, b.gave_up);
    b.report(diags, before);
    m.broken = b.broken(m.broken);
    return m;
}

// 已经切好的记号（格式化要记号和树两样）
pub fn parse_tokens(a: mem.Allocator, text: []const u8, toks: []Token, diags: *Diags) Module {
    return parse_from(a, text, toks, diags, false);
}

fn parse_from(a: mem.Allocator, text: []const u8, toks: []Token, diags: *Diags, unbalanced: bool) Module {
    var p = Parser{ .a, .src = text, .t = toks, .diags, .unbalanced };
    return p.run();
}

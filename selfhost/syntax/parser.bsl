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
// 和 no_init 一起给：写明类型的数组字面量还是接（for 的头：数组类型后面的 { 不会是循环体，同 Go 的 range []int{ … }）
const array_init: u32 = 2;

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

fn bracket_delta(k: Tok) i32 {
    return switch (k) {
        .l_paren, .l_bracket, .l_brace, .dot_brace, .hole_begin => 1,
        .r_paren, .r_bracket, .r_brace, .hole_end => -1,
        else => 0,
    };
}

// 带括号的逐项循环各段的记号下标
const ItemsFor = struct { name: usize, sep: usize, close: usize };

// C 式数数的 for 各段的记号下标：名字；lo、hi 的头一个记号和结束的分号；右括号
// 一串记号 [from, to)
const TokenRange = struct { from: usize, to: usize };

// Zig 的 for (xs, 0..) |x, i|：各个序列、两个 | 的下标
const ZigFor = struct { items: []const TokenRange, bar: usize, end: usize };

const CountingFor = struct {
    name: usize,
    lo: usize,
    lo_end: usize,
    hi: usize,
    hi_end: usize,
    close: usize,
    inclusive: bool, // i <= hi
    steady: bool, // hi 只是名字、数、取字段
};

// 看着像类型的名字（认别的语言的写法时用：int a 还是 a i32）：内建的、别的语言常见的、大写开头的
fn type_word(word: []const u8) bool {
    if (word.len == 0) return false;
    if (word[0] >= 'A' and word[0] <= 'Z') return true;
    if (word.len >= 2 and (word[0] == 'i' or word[0] == 'u' or word[0] == 'f')) {
        var digits = true;
        for c in word[1..] { digits = digits and c >= '0' and c <= '9'; }
        if (digits) return true;
    }
    for w in ([_][]const u8{
        "bool", "usize", "isize", "void", "int", "uint", "long", "short", "float", "double", "char", "byte", "string",
        "str", "boolean", "size_t", "unsigned", "auto"
    }) {
        if (word == w) return true;
    }
    return false;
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
const prec_cmp: i32 = 4; // 比较和 in、≈ ∈ ⊂ …：不能连写
const prec_else: i32 = 5; // ?? catch，和 <|> ~>
const prec_bit_or: i32 = 6; // 位运算之间照 C、Rust：& 比 ^ 紧，^ 比 | 紧
const prec_bit_xor: i32 = 7;
const prec_bit_and: i32 = 8;
const prec_shift: i32 = 9;
const prec_add: i32 = 10;
const prec_mul: i32 = 11;
const prec_pow: i32 = 12; // **
const prec_compose: i32 = 13; // ∘

fn binary_prec(k: Tok) i32 {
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

const Parser = struct {
    a: mem.Allocator, // 树的（Arena）
    src: []const u8,
    t: []Token,
    diags: *Diags,
    pos: usize = 0,
    field_value: bool = false, // 正在读字面量里一个字段的值
    unbalanced: bool = false, // 括号配不上，也补不好
    silenced: bool = false, // 这条语句已经报过语法错，别再接着报
    in_type: bool = false, // 正在解析一个类型：后面的 ? 留给 foreign_suffix 说（T? 是别的语言的可空类型，不是 f()?）
    in_interface: bool = false, // 在 interface { … } 里
    in_bars: bool = false, // 在 lambda 的 |参数| 里
    stmt_from: usize = 0, // 正在解析的语句 / 顶层声明从哪个记号起
    broken: RawList(Span) = .{}, // 同 Module.broken
    keywords: RawList(Span) = .{},
    members: RawList(Span) = .{}, // 同 Module.members
    init_names: RawList(Span) = .{},
    needs: ast.ModuleNeeds = .{},
    test_context: bool = false,

    fn run(self: *Parser) Module {
        var decls = List(*Node).init(self.a);
        while (self.cur() != .eof) {
            if (self.diags.enough("P001", self.cur_span().begin)) break;
            const before = self.pos;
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
        };
    }

    // 这条语句解析不下去了（silenced 刚立起来）：从它的开头到这里记成坏的；跳到接得上的地方以后 mend 把结尾挪过去
    fn mark_broken(self: *Parser) void {
        const from = #min(self.stmt_from, self.pos);
        self.broken.push(self.a, .{ .begin = self.t[from].begin, .end = self.cur_span().end });
    }

    fn mend(self: *Parser) void {
        if (self.broken.items.len == 0 or self.pos == 0) return;
        const last = &self.broken.items[self.broken.items.len - 1];
        last.end = #max(last.end, self.t[self.pos - 1].end);
    }

    // ------------------------------------------------------------ 分配

    fn make(self: *Parser, span: Span, data: Data) *Node {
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

    fn cur(self: *const Parser) Tok {
        return self.t[self.pos].kind;
    }

    fn peek(self: *const Parser, n: usize) Tok {
        return if (self.pos + n < self.t.len) self.t[self.pos + n].kind else .eof;
    }

    fn text(self: *const Parser, i: usize) []const u8 {
        const t = self.t[i];
        if (t.begin == t.end and t.kind != .eof) return tok_text(t.kind); // 补进去的括号
        return self.src[t.begin..t.end];
    }

    fn cur_text(self: *const Parser) []const u8 {
        return self.text(self.pos);
    }

    fn span_of(self: *const Parser, i: usize) Span {
        return .{ .begin = self.t[i].begin, .end = self.t[i].end };
    }

    fn cur_span(self: *const Parser) Span {
        return self.span_of(self.pos);
    }

    // 从记号 start 到刚吃掉的那个记号
    fn since(self: *const Parser, start: usize) Span {
        return .{
            .begin = self.t[start].begin,
            .end = if (self.pos > start) self.t[self.pos - 1].end else self.t[start].end
        };
    }

    fn newline_before(self: *const Parser) bool {
        return self.t[self.pos].newline_before;
    }

    fn is_ident(self: *const Parser, word: []const u8) bool {
        return self.cur() == .identifier and self.cur_text() == word;
    }

    fn is_ident_at(self: *const Parser, n: usize, word: []const u8) bool {
        return self.peek(n) == .identifier and self.text(self.pos + n) == word;
    }

    fn advance(self: *Parser) usize {
        const i = self.pos;
        if (self.cur() != .eof) self.pos += 1;
        return i;
    }

    fn accept(self: *Parser, k: Tok) bool {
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
        if (missing_end and self.foreign(expected) == null) {
            self.missing(";");
            return true;
        }
        _ = self.error_expected(expected);
        return false;
    }

    // 上一个记号后面漏了一个 ';' ','：报一句（带改法），当它有、接着解析——后面的照常查，不把下一句也当坏的
    fn missing(self: *Parser, mark: []const u8) void {
        const at = if (self.pos > 0) self.t[self.pos - 1].end else 0;
        const found = if (self.cur() == .eof) "end of file" else fmt.alloc_print(self.a, $"'{self.cur_text()}'");
        self.remark(
            self.cur_span(), fmt.alloc_print(self.a, $"expected '{mark}', found {found}"),
            .{
                .title = fmt.alloc_print(self.a, $"add the missing '{mark}'"), .begin = at, .end = at, .text = mark,
                .guess = mark == "," and !self.newline_before() and self.cur() != .dot // f(a b)：漏的也可能是别的
            }
        );
    }

    // 列表的一项读完：有逗号就吃掉、接着下一项。漏了逗号、可后面明明是下一项的（next）：报一句，当它有
    fn another(self: *Parser, next: bool) bool {
        if (self.accept(.comma)) return true;
        if (!next or self.silenced or self.foreign("','") != null) return false; // 别的语言的写法另有说法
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

    fn expect(self: *Parser, k: Tok) bool {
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
        self.diags.add("P001", s.begin, s.end, msg);
        if (self.diags.enough("P001", s.end)) self.pos = self.t.len - 1;
        return at;
    }

    // 报“expected …, found …”；记下的诊断的下标（这条语句报过了是 null）
    fn error_expected(self: *Parser, what: []const u8) ?usize {
        if (self.silenced) return null;
        if (self.cur() == .invalid) { // 词法已经报过这个记号：不再报一句 expected，只把这条语句记成坏的
            self.silenced = true;
            self.mark_broken();
            self.quote_fix();
            return null;
        }
        const da = self.diags.a;
        // 要名字的地方写了关键字（字段叫 error、变量叫 type）：带上反引号就是名字
        const keyword = (what == "a name" or what.starts_with("a field") or what.starts_with("a member"))
            and #tag_name(self.cur()).starts_with("kw_");
        const msg = if (self.foreign(what)) |way| mem.dupe(da, u8, way)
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
        const d = self.report(self.cur_span(), msg) ?? return null;
        if (self.foreign_fix(what)) |fix| self.diags.list.items[d].fix = fix
        else if (self.cur() == .kw_self_type and keyword) self.diags.list.items[d].fix = self.drop_self()
        else if (keyword and self.cur() != .kw_self_type) self.diags.list.items[d].fix = self.written(
            self.cur_span(), fmt.alloc_print(self.a, $"`{self.cur_text()}`")
        );
        return d;
    }

    // 'hello'：单引号里不止一个字，词法报过了（L004）；里面没有要转义的就给它挂上换成双引号的改法
    fn quote_fix(self: *Parser) void {
        const tok = self.t[self.pos];
        const word = self.cur_text();
        if (word.len < 4 or word[0] != '\'' or word[word.len - 1] != '\'') return;
        for ch in word[1 .. word.len - 1] { if (ch == '"' or ch == '\\' or ch == '\'') return; }
        for *d in self.diags.list.items {
            if (d.begin != tok.begin or d.end != tok.end or d.fix != null) continue;
            d.fix = self.written(self.cur_span(), fmt.alloc_print(self.a, $"\"{word[1 .. word.len - 1]}\""));
        }
    }

    /// 第 i 个记号是开括号：和它配对的闭括号后面紧跟着 {（match (x) { … }）
    fn brace_after_group(self: *const Parser, i: usize) bool {
        var depth: i32 = 0;
        var k = i;
        while (k < self.t.len and self.t[k].kind != .eof) {
            depth += bracket_delta(self.t[k].kind);
            k += 1;
            if (depth <= 0) break;
        }
        return depth == 0 and k < self.t.len and self.t[k].kind == .l_brace;
    }

    // match 值 { 模式 => … }（Rust），现在在 match 上：同一行里有 {，后面不远有 =>
    fn match_ahead(self: *const Parser) bool {
        var depth: i32 = 0;
        var i = self.pos + 1;
        while (self.t[i].kind not in .{ .eof, .semicolon }) : (i += 1) {
            if (depth == 0 and self.t[i].kind == .l_brace) break;
            if (self.t[i].newline_before) return false;
            depth += bracket_delta(self.t[i].kind);
        }
        if (self.t[i].kind != .l_brace or i == self.pos + 1) return false;
        // 花括号里头一个分支：一个模式，接着就是 =>（for x in match(s) { … } 里的 match 是函数）
        depth = 0;
        for k in [i + 1 .. #min(i + 16, self.t.len)) {
            const kind = self.t[k].kind;
            if (depth == 0 and kind == .fat_arrow) return true;
            if (depth < 0 or kind in .{ .semicolon, .eq, .kw_const, .kw_var, .kw_return, .eof }) return false;
            depth += bracket_delta(kind);
        }
        return false;
    }

    // Rust 的 f(x)?（现在在 ? 上）：这条语句往后、这一层里没有配它的 ':'，就不是 ?: 的中间
    fn passes_up(self: *const Parser) bool {
        var depth: i32 = 0;
        var i = self.pos + 1;
        while (i < self.t.len) {
            const k = self.t[i].kind;
            if (k == .eof or (depth == 0 and (k == .semicolon or k == .l_brace))) return true;
            depth += bracket_delta(k);
            if (depth < 0) return true;
            if (depth == 0 and k == .colon) return false;
            i += 1;
        }
        return true;
    }

    // 现在在 < 上、前面是个大写开头的名字：配它的 > 的下标（中间只有类型的记号）；不像类型参数是 0
    fn angle_close(self: *const Parser) usize {
        if (self.pos == 0 or self.t[self.pos - 1].kind != .identifier) return 0;
        const first = self.text(self.pos - 1)[0];
        if (first < 'A' or first > 'Z') return 0;
        var depth: i32 = 0;
        var i = self.pos;
        while (i < self.t.len) {
            switch (self.t[i].kind) {
                .lt => depth += 1,
                .gt => depth -= 1,
                .shr => depth -= 2,
                .identifier, .comma, .dot, .star, .question, .l_bracket, .r_bracket, .kw_const => {},
                else => return 0,
            }
            if (depth <= 0) return if (depth == 0 and i > self.pos + 1) i else 0;
            i += 1;
        }
        return 0;
    }

    // 现在在 => 上：前面是别的语言的 lambda 的参数（x 或者 (x, y)，括号里只有名字、逗号、冒号和类型）时，参数开头的记号下标；
    // 不是就是 self.pos
    fn bare_lambda(self: *const Parser) usize {
        if (self.pos == 0) return self.pos;
        const before = self.t[self.pos - 1].kind;
        if (before == .identifier) {
            // 名字前面得是一个值开始的地方（= ( , return）：a.b => 这些不算
            if (self.pos < 2) return self.pos;
            const lead = self.t[self.pos - 2].kind;
            return if (lead == .eq or lead == .l_paren or lead == .comma or lead == .kw_return) self.pos - 1
                else self.pos;
        }
        if (before != .r_paren) return self.pos;
        var i = self.pos - 1;
        while (i > 0) {
            i -= 1;
            switch (self.t[i].kind) {
                .l_paren => return i,
                .identifier, .comma, .colon, .star, .question, .l_bracket, .r_bracket, .kw_const, .dot => {},
                else => return self.pos,
            }
        }
        return self.pos;
    }

    // if (x = 1)、while (x = next())：等着 ) 时碰上 =，而且这层括号是 if / while 的条件
    fn assign_in_condition(self: *const Parser, what: []const u8) bool {
        if (what != "')'" or self.cur() != .eq) return false;
        var depth: i32 = 0;
        var i = self.pos;
        while (i > 0) {
            i -= 1;
            depth += bracket_delta(self.t[i].kind);
            if (depth > 0) return i > 0 and (self.t[i - 1].kind == .kw_if or self.t[i - 1].kind == .kw_while);
        }
        return false;
    }

    // foreign 认出来的里面，换一下记号就对的几种的改法：i++ / i--、not x、throw / raise
    fn foreign_fix(self: *Parser, what: []const u8) ?Fix {
        if (self.pos == 0) return null;
        const before = self.t[self.pos - 1];
        if (self.cur() == .colon and self.peek(1) == .colon and self.glued(self.pos))
            return self.written(self.cur_span().to(self.span_of(self.pos + 1)), ".");
        if (self.typeless_var(what)) return self.written(.{ .begin = before.end, .end = before.end }, ":");
        if (self.cur() == .lt and what != "'('" and self.angle_close() != 0) {
            // List<i32>、Map<K, List<V>>：尖括号都换成圆括号（里面只有类型的记号）
            const close = self.angle_close();
            const text = mem.dupe(self.a, u8, self.src[self.cur_span().begin..self.t[close].end]);
            for *ch in text {
                if (ch.* == '<') ch.* = '(';
                if (ch.* == '>') ch.* = ')';
            }
            return self.written(self.cur_span().to(self.span_of(close)), text);
        }
        if (self.cur() == .fat_arrow and self.bare_lambda() != self.pos) {
            // x => …、(x, y) => …：参数放进两条竖线里
            const from = self.bare_lambda();
            const inner = if (self.t[from].kind == .l_paren) self.src[self.t[from].end..before.begin]
                else self.src[self.t[from].begin..before.end];
            return self.written(
                self.span_of(from).to(self.span_of(self.pos - 1)), fmt.alloc_print(self.a, $"|{inner}|")
            );
        }
        if (self.assign_in_condition(what)) return self.written(self.cur_span(), "==");
        if (what == "an expression" and self.brackets_after_type()) { // i32[] → []i32
            const name = self.span_of(self.pos - 2);
            return self.written(name.to(self.cur_span()), fmt.alloc_print(self.a, $"[]{self.text(self.pos - 2)}"));
        }
        if (what == "an expression") {
            if (before.kind == .plus_plus) return self.written(self.span_of(self.pos - 1), " += 1");
            if (before.kind == .minus and self.cur() == .gt and self.glued(self.pos - 1))
                return self.written(self.span_of(self.pos - 1).to(self.cur_span()), ".");
            if (before.kind == .minus
                    and self.pos >= 2
                    and self.t[self.pos - 2].kind == .minus
                    and self.glued(self.pos - 2))
                return self.written(self.span_of(self.pos - 2).to(self.span_of(self.pos - 1)), " -= 1");
            return null;
        }
        if (before.kind != .identifier or what == "'=>'") return null;
        const word = self.text(self.pos - 1);
        // not x：连后面的空白换成 !
        if (word == "not") return self.written(.{ .begin = before.begin, .end = self.cur_span().begin }, "!");
        if (word == "throw" or word == "raise") return self.written(self.span_of(self.pos - 1), "return");
        return null;
    }

    // 两个记号挨着写（中间没有空白）：&&、--、->、:= 这些在这里是两个记号
    fn glued(self: *const Parser, i: usize) bool {
        return i + 1 < self.t.len and self.t[i].end == self.t[i + 1].begin;
    }

    // 别的语言的写法：解析不下去时（要报“expected what”了）认得出来的，说这里怎么写，代替那句泛泛的。
    // 只看当前记号和它前面一两个；别处顺着解析下去的几种（&&、||、elif、->、case）在各自的地方（logic_word、if_expr、fn_decl、switch_expr）
    fn foreign(self: *const Parser, what: []const u8) ?[]const u8 {
        const k = self.cur();
        if (k == .question and self.peek(1) == .colon and self.glued(self.pos)) // a ?: b（Kotlin、C 的扩展）
            return "a value to use when it's null is written with '??': 'x ?? other'";
        if (k == .question and self.pos > 0 and self.t[self.pos - 1].kind == .dot and self.glued(self.pos - 1)) // a.?（Zig）
            return "taking the value out of an optional is written '.!' ('x.!' panics when it's null; 'x ?? other' gives another value instead)";
        if (k == .question) return "there's no '?:' here: write 'if (cond) a else b'";
        if (k == .colon and self.peek(1) == .eq and self.glued(self.pos))
            return "there's no ':=' here: declare a name with 'const NAME = …' ('var' when it changes)";
        if (k == .colon and self.peek(1) == .colon and self.glued(self.pos))
            return "'::' is written '.' here ('Color.red', 'io.println')";
        if (k == .kw_if and what == "';'" and !self.newline_before())
            return "a conditional value puts the condition first: 'if (cond) a else b'";
        if (self.typeless_var(what)) return "the type follows a colon: 'var NAME: TYPE = …'";
        if (k == .lt and what == "'('")
            return "type parameters are ordinary parameters here: 'fn first(T: type, xs: []const T) T'; or name one where it's first used, with a '$' ('xs: []const $T')";
        if (k == .lt and self.pos > 0) { // const Box<T> = …、struct<T> { … }：带类型参数的类型
            const prev = self.t[self.pos - 1].kind;
            const after_const = prev == .identifier and self.pos >= 2 and self.t[self.pos - 2].kind == .kw_const;
            if (after_const or prev == .kw_struct or prev == .kw_enum or prev == .kw_union or prev == .kw_interface)
                return "a type with type parameters takes them in parentheses after its name, like a function: 'const Box(T: type) = struct { v: T };'";
        }
        if (k == .lt and self.angle_close() != 0) {
            const name = self.text(self.pos - 1);
            if (name == "Result" or name == "Expected")
                return "a result that may be an error is written '!T' (the function returns the error: 'return error.name;')";
            if (name == "Option" or name == "Optional" or name == "Maybe")
                return "a value that may be missing has the type '?T' ('null' when there is none)";
            return "type arguments go in parentheses: 'List(i32)'";
        }
        if (k == .fat_arrow and self.bare_lambda() != self.pos)
            return "a lambda's parameters go between bars: '|x| => x + 1'";
        if (self.assign_in_condition(what)) return "'=' assigns: to compare write '==' (a condition can't assign)";
        if (what.starts_with("a field") and k == .identifier) { // 类型体里
            const word = self.cur_text();
            if (word == "constructor" or word == "__init__" or word == "destructor")
                return "there's no constructor: a value is made with 'T{ .field = … }', or by a function of the type that returns one ('pub fn init(x: i32) Self { return .{ .x = x }; }')";
        }
        if (what.starts_with("a declaration")) {
            const word = self.cur_text();
            if (word == "using"
                    or word == "include"
                    or word == "require"
                    or word == "from"
                    or word == "use"
                    or word == "#include")
                return "a module is brought in with 'import': 'import std.io;' (names from it: 'import std.io.{println};')";
            if (word == "package" or word == "module" or word == "namespace")
                return fmt.alloc_print(
                    self.a,
                    $"there's no '{word}' line here: a file is a module by where it sits (the file util.bsl in the folder app is 'import app.util;')"
                );
            if (k == .identifier and self.peek(1) == .identifier and self.peek(2) == .l_paren)
                return "a function is declared 'fn NAME(a: TYPE) RETURN_TYPE { … }': 'fn' first, the return type after the ')'";
            for w in ([_][]const u8{ "function", "func", "def", "fun" }) {
                if (word == w) return "a function is declared with 'fn': 'fn name(a: i32) i32 { … }'";
            }
            if (word == "typedef") return "a type alias is a constant: 'const Count = i32;'";
            if (word == "impl") return "there's no 'impl' here: a type's methods are written inside its braces";
            for w in ([_][]const u8{ "class", "struct", "enum", "union", "interface", "type" }) {
                if (word == w)
                    return "a type is declared as a value: 'const Name = struct { … };' (also enum, union, interface)";
            }
            return null;
        }
        if (self.pos == 0) return null;
        const before = self.t[self.pos - 1].kind;
        if (what == "a name" and before == .kw_import and k == .string_lit)
            return "'import' takes a module path, not a file name in quotes: 'import std.io;'";
        // (a: i32) => …：别的语言的 lambda
        if (what == "')'"
                and k == .colon
                and before == .identifier
                and self.pos >= 2
                and self.t[self.pos - 2].kind == .l_paren)
            return "a lambda's parameters go between bars: '|a: i32| => a + 1'";
        // (i32)x：C 的转换
        if (what == "';'"
                and before == .r_paren
                and self.pos >= 3
                and self.t[self.pos - 3].kind == .l_paren
                and self.t[self.pos - 2].kind == .identifier
                and type_word(self.text(self.pos - 2))
                and (k == .identifier or k == .int_lit or k == .float_lit or k == .l_paren))
            return "a conversion is written after the value: 'x as i32'";
        if (what == "';'" and self.comment_ends_line())
            return "expected ';' before the comment: '//' starts a comment here (dividing whole numbers is '/')";
        if (what == "';'" and k == .comma) { // a, b = b, a;、const a = 1, b = 2;
            const first = self.t[self.stmt_from].kind;
            if (first == .kw_const or first == .kw_var)
                return "each name gets its own declaration: 'const a = 1; const b = 2;'";
            if (first == .identifier)
                return "one assignment sets one name: there's no 'a, b = b, a' (swap through a third, 'const t = a; a = b; b = t;')";
        }
        if (what == "an expression") {
            if (k == .gt and before == .shr and self.glued(self.pos - 1))
                return "there's no '>>>' here: '>>' on an unsigned integer already shifts zeros in (convert first, '(x as u32) >> 1')";
            if (k == .gt and before == .lt_eq and self.glued(self.pos - 1))
                return "there's no '<=>' here: compare with '<', '==' and '>'";
            if (k == .eq and (before == .star_star or before == .question2) and self.glued(self.pos - 1)) {
                const op = self.text(self.pos - 1);
                return fmt.alloc_print(self.a, $"there's no '{op}=' here: write it out, 'x = x {op} …'");
            }
            if (k == .plus and before == .eq and self.glued(self.pos - 1))
                return "'=+' isn't an operator: adding to a name is 'x += 1'";
            if (k == .plus) return "there's no unary '+' here: write the number as it is";
            if (self.brackets_after_type()) return "a slice type has the brackets in front: '[]i32'";
            if (before == .r_bracket
                    and self.pos >= 3
                    and self.t[self.pos - 3].kind == .l_bracket
                    and self.t[self.pos - 2].kind == .identifier
                    and type_word(self.text(self.pos - 2))) // xs: [i32]
                return "a slice type has empty brackets in front: '[]i32' (an array says how many: '[3]i32')";
            if (self.cur_text() == "@import")
                return "a module is brought in with 'import' at the top of the file: 'import std.io;' (names from it: 'import std.io.{println};')";
            if (k == .plus_plus) return "there's no '++i' here: write 'i += 1' as its own statement";
            if (before == .plus_plus) return "there's no 'i++' here: write 'i += 1'";
            if (before == .minus and self.pos >= 2 and self.t[self.pos - 2].kind == .minus and self.glued(self.pos - 2))
                return "there's no 'i--' here: write 'i -= 1'";
            if (before == .minus and k == .gt and self.glued(self.pos - 1))
                return "there's no '->' here: a pointer's fields are reached with '.' ('p.x')";
            return null;
        }
        if (what == "';'" and self.is_ident("with") and self.peek(1) == .l_brace)
            return "there's no 'with' here: copy the value and change the copy ('var q = p; q.x = 2;')";
        if (before != .identifier) return null;
        const word = self.text(self.pos - 1);
        if (word == "throws")
            return "there's no 'throws' here: a function that can fail has '!' in front of its return type ('fn f() !void')";
        if (what == "'=>'") {
            if (word == "case" or word == "default")
                return "a switch prong is 'VALUE => …' (no 'case', several values with commas); the one for everything else is 'else => …'";
            return null;
        }
        if (word == "not") return "'not' is written '!' here ('!done'); only 'not in' and 'is not' use the word";
        if (word == "lambda") return "a lambda is written with its parameters between bars: '|x| => x + 1'";
        if (what == "';'") {
            if (word == "goto")
                return "there's no 'goto' here: a loop takes a label ('outer: while (…) { … break :outer; }'), and cleanup runs with 'defer'";
            if (word == "await") return "there's no 'await' here: a call already waits for its result";
            if (word == "assert")
                return "there's no 'assert' here: write 'if (!cond) #panic(\"…\")' (in a test, 'try #expect(cond)')";
            if (word == "del" or word == "delete")
                return "nothing is deleted by hand here: a local lasts until its block ends; memory from an allocator goes back with 'mem.free(a, s)' / 'mem.destroy(a, p)', a map's entry with 'm.remove(key)'";
            if (word == "go" or word == "spawn")
                return "a call runs to its end here: to run it alongside, start a thread, 'thread.spawn(a, .{}, f, .{ args })' (import std.thread)";
        }
        if (k == .identifier
                and what != "';'"
                and (word == "unsigned" or word == "signed" or word == "long" or word == "short"))
            return "C's 'unsigned int', 'long long' and the like are sized types here: u8, u16, u32, u64, i8, i16, i32, i64 (usize for a size)";
        if (k == .dot3)
            return "there are no variadic parameters here: take a slice ('xs: []const T'; the caller passes '&.{ a, b }')";
        if (word == "throw" or word == "raise")
            return "there's no 'throw' here: an error is returned, 'return error.name;'";
        if (word == "new")
            return "there's no 'new' here: write 'T{ .field = … }', or call the type's own function ('T.init(…)')";
        if (word == "loop" and k == .l_brace) return "there's no 'loop' here: write 'while (true) { … }'";
        if (word == "match" and what == "';'")
            return "'match' is written 'switch' here, with the value in parentheses: 'switch (value) { … }'";
        if (word == "f" and k == .string_lit and self.glued(self.pos - 1))
            return "text with values in it is written with a '$' in front: '$\"n = {n}\"'";
        if (k != .identifier) return null;
        for w in ([_][]const u8{ "let", "val", "auto", "final", "mut", "local", "dim" }) {
            if (word == w) return "a name is declared with 'const NAME = …' ('var' when it changes)";
        }
        // 类型 名字 = …;（C 的声明）：前面那个名字是一条语句的开头，后面跟着名字再跟 = 或 ;
        const starts = self.pos < 2 or switch (self.t[self.pos - 2].kind) {
            .semicolon, .l_brace, .r_brace => true,
            else => false,
        };
        if (starts and what == "';'" and (self.peek(1) == .eq or self.peek(1) == .semicolon))
            return "a declaration puts the name first: 'var NAME: TYPE = …;' ('const' when it doesn't change)";
        return null;
    }

    // i32[]（现在在 ] 上）：类型的名字后面跟一对空的方括号
    fn brackets_after_type(self: *const Parser) bool {
        return self.cur() == .r_bracket
            and self.pos >= 2
            and self.t[self.pos - 1].kind == .l_bracket
            and self.t[self.pos - 2].kind == .identifier
            and type_word(self.text(self.pos - 2));
    }

    // a // 2;：上一个记号后面、这一行剩下的是个以 ; 结尾的注释——多半 // 想写的是除法（也可能只是少了 ;，所以不带改法）
    fn comment_ends_line(self: *const Parser) bool {
        if (self.pos == 0 or !self.newline_before()) return false;
        const from = self.t[self.pos - 1].end as usize;
        var to = from;
        while (to < self.src.len and self.src[to] != '\n') to += 1;
        const rest = self.src[from..to].trim();
        return rest.len > 3 and rest.starts_with("//") and rest.ends_with(";");
    }

    // var x i32 = 1：var / const、名字、后面直接跟着类型（少了冒号）；正要报“expected ';'”
    fn typeless_var(self: *const Parser, what: []const u8) bool {
        if (what != "';'" or self.pos < 2 or self.newline_before()) return false;
        const lead = self.t[self.pos - 2].kind;
        if ((lead != .kw_var and lead != .kw_const) or self.t[self.pos - 1].kind != .identifier) return false;
        return switch (self.cur()) {
            .identifier, .star, .question, .l_bracket => true,
            else => false,
        };
    }

    // 别的语言的 &&、||、orelse（在一个值的后面）：是这里的哪个词；占几个记号
    fn logic_word(self: *const Parser, count: *usize) ?Tok {
        if (self.is_ident("orelse")) {
            count.* = 1;
            return .question2;
        }
        if (self.cur() == .pipe2) {
            count.* = 1;
            return .kw_or;
        }
        if (self.cur() == .amp and self.peek(1) == .amp and self.glued(self.pos)) {
            count.* = 2;
            return .kw_and;
        }
        return null;
    }

    // println!("…")、vec![1, 2]（Rust 的宏；现在在 ! 上，前面是小写开头的名字、后面紧跟着括号）：这里怎么写
    fn macro_call(self: *const Parser) ?[]const u8 {
        if (self.cur() != .bang or self.pos == 0 or self.t[self.pos - 1].kind != .identifier) return null;
        if (!self.glued(self.pos - 1) or !self.glued(self.pos)) return null;
        if (self.peek(1) != .l_paren and self.peek(1) != .l_bracket) return null;
        const name = self.text(self.pos - 1);
        if (name[0] < 'a' or name[0] > 'z') return null;
        const how = if (name == "println" or name == "print" or name == "eprintln" or name == "eprint" or name == "dbg")
            "printing is 'io.println($\"n = {n}\")' (import std.io)"
        else if (name == "format" or name == "write" or name == "writeln")
            "text with values in it is built with 'fmt.alloc_print(a, $\"n = {n}\")' (import std.core.fmt)"
        else if (name == "vec")
            "a list that grows is 'List(T).init(a)' (std.core.collections); a fixed set of values is an array, '[_]i32{ 1, 2, 3 }'"
        else if (name == "assert" or name == "assert_eq" or name == "assert_ne" or name == "debug_assert")
            "a check is 'if (!cond) #panic(\"…\")' (in a test, 'try #expect(cond)')"
        else if (name == "panic" or name == "todo" or name == "unimplemented" or name == "unreachable")
            "stopping the program is '#panic(\"…\")'"
        else "what it does is written as an ordinary call";
        return fmt.alloc_print(self.a, $"there are no macros here ('{name}!'): {how}");
    }

    // x !in …、x !is T（Kotlin 的写法）：说这里怎么写，跳过那个 !、当没有它接着解析
    fn bang_word(self: *Parser) bool {
        const word = if (self.is_ident_at(1, "in")) "not in"
            else if (self.is_ident_at(1, "is")) "is not"
            else return false;
        const at = self.cur_span().to(self.span_of(self.pos + 1));
        const space = if (self.glued(self.pos - 1)) " " else "";
        self.remark(
            at, fmt.alloc_print(self.a, $"it's written with words: '{word}'"),
            self.written(at, fmt.alloc_print(self.a, $"{space}{word}"))
        );
        _ = self.advance();
        return true;
    }

    // !T：错误集删了；报错以后当 !T 接着解析
    fn no_error_set(self: *Parser, start: usize) *Node {
        _ = self.advance();
        const payload = self.type_expr();
        const set = Span{ .begin = self.t[start].begin, .end = payload.span.begin };
        self.remark(
            self.since(start), "error sets are gone: write '!T' (which errors can come out is inferred)",
            .{ .title = "write '!T'", .begin = set.begin, .end = set.end, .text = "!" }
        );
        return self.make(self.since(start), .{ .error_union_type = payload });
    }

    // const Self = Lru(K, V);（Zig 的泛型里常写；现在在 Self 上）：Self 本来就是这个意思，这一行不要就行
    fn drop_self(self: *const Parser) ?Fix {
        if (self.pos == 0 or self.t[self.pos - 1].kind != .kw_const or self.peek(1) != .eq) return null;
        var begin = self.t[self.pos - 1].begin;
        while (begin > 0 and self.src[begin - 1] == ' ') begin -= 1;
        if (begin > 0 and self.src[begin - 1] != '\n') return null;
        const line = self.src[begin..];
        const end = line.index_of("\n") ?? return null;
        if (!line[0..end].trim_end().ends_with(";")) return null; // 写了几行的不动
        return .{
            .title = "remove it ('Self' already means this type)", .begin, .end = begin + end as u32 + 1, .text = ""
        };
    }

    // const Name = 后面（start 起）到 ; 的这条声明整个不要了：正好占着整行的才给改法
    fn drop_declaration(self: *Parser, start: usize) ?Fix {
        if (start < 3 or self.cur() != .semicolon or self.t[start - 1].kind != .eq) return null;
        if (self.t[start - 2].kind != .identifier or self.t[start - 3].kind != .kw_const) return null;
        var first = start - 3;
        if (first > 0 and self.t[first - 1].kind == .kw_pub) first -= 1;
        var begin = self.t[first].begin;
        while (begin > 0 and self.src[begin - 1] == ' ') begin -= 1;
        var end = self.cur_span().end;
        if (begin > 0 and self.src[begin - 1] != '\n') return null;
        if (end as usize < self.src.len and self.src[end] == '\n') end += 1 else return null;
        // 前后都空着一行的：带走一行空行，不留两行
        const blank_before = begin < 2 or self.src[begin - 2] == '\n';
        if (blank_before and end as usize < self.src.len and self.src[end] == '\n') end += 1;
        return .{ .title = "remove the declaration", .begin, .end, .text = "" };
    }

    // const Name = error{ … }; 不要了，文件里写着 Name.a 的地方改成 error.a（Name!T 的由 no_error_set 说）
    fn error_set_uses(self: *Parser, name: []const u8) void {
        for i in [1 .. self.t.len - 2) {
            if (self.t[i].kind != .identifier or self.t[i + 1].kind != .dot or self.t[i + 2].kind != .identifier)
                continue;
            if (self.t[i - 1].kind == .dot or self.text(i) != name) continue;
            self.remark(
                self.span_of(i), "error sets are gone: an error is written 'error.name'",
                self.written(self.span_of(i), "error")
            );
        }
    }

    // error 后面不是 .name（error 已经读过）：当 anyerror 接着解析，后面的照常查
    fn lone_error(self: *Parser, start: usize) *Node {
        const gone = "error sets are gone: just 'return error.name;' and write the return type as '!T'";
        if (self.cur() == .l_paren) return self.unsupported(start, gone); // error("…")
        const word = self.since(start);
        const any = self.make(word, .{ .ident = "anyerror" });
        const names = self.peek(1) == .identifier and (self.peek(2) == .comma or self.peek(2) == .r_brace);
        if (self.cur() == .l_brace and (names or self.glued(self.pos - 1) and self.peek(1) == .r_brace)) {
            self.skip_group(); // error{ a, b }：错误随写随有。后面接着 !T 的由 no_error_set 说
            if (self.cur() != .bang) {
                const drop = self.drop_declaration(start);
                self.remark(self.since(start), gone, drop);
                if (drop != null) self.error_set_uses(self.text(start - 2));
            }
            return any;
        }
        // x is error：检查器说该怎么拆
        const asked = start > 0 and (self.text(start - 1) == "is" or self.text(start - 1) == "not");
        if (!asked)
            self.remark(
                word, "the type of an error value is 'anyerror' (one error is 'error.name')",
                self.written(word, "anyerror")
            );
        return any;
    }

    fn error_at(self: *Parser, s: Span, msg: []const u8) void {
        self.error_with(s, msg, null);
    }

    // 同 error_at，带一处改法（这条语句算坏的：照对的写法接不下去，但换成什么是清楚的）
    fn error_with(self: *Parser, s: Span, msg: []const u8, fix: ?Fix) void {
        if (self.silenced) return;
        if (self.report(s, mem.dupe(self.diags.a, u8, msg))) |d| self.diags.list.items[d].fix = fix;
        self.silenced = true;
        self.mark_broken();
    }

    // 报一条，但解析照着对的写法接着走（别的语言的 &&、elif、let……）：这条语句不算坏的，后面的照常报、照常查
    // fix：把这种写法换成这里的（basalt fix 直接套用：换完意思不变）
    fn remark(self: *Parser, s: Span, msg: []const u8, fix: ?Fix) void {
        if (self.silenced) return;
        const d = self.report(s, mem.dupe(self.diags.a, u8, msg)) ?? return;
        self.diags.list.items[d].fix = fix;
    }

    // 改法：s 这一段换成 text
    fn written(self: *Parser, s: Span, text: []const u8) Fix {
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

    fn expect_ident(self: *Parser, span: ?*Span) []const u8 {
        if (self.cur() == .identifier) {
            if (span != null) span.* = self.cur_span();
            var name = self.cur_text();
            _ = self.advance();
            if (name.len >= 2 and name[0] == '`') name = name[1..^1]; // `error` 这种带反引号的名字
            return name;
        }
        _ = self.error_expected("a name");
        return "";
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
        }
        while (self.cur() != .eof) {
            const k = self.cur();
            if (depth == 0 and (k == .semicolon or (commas and k == .comma))) {
                _ = self.advance();
                break;
            }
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
    fn unsupported(self: *Parser, start: usize, what: []const u8) *Node {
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

    // try { … } catch (e) { … } finally { … }（别的语言的）：整个跳过，检查器报这一句
    fn try_block(self: *Parser, start: usize) *Node {
        const n = self.unsupported(
            start,
            "there's no 'try { … } catch' block here: put 'try' before each call that can fail ('try f();' hands the error to the caller), or handle it right there ('f() catch |e| { … };')"
        );
        while (self.cur() == .kw_catch or self.is_ident("finally") or self.is_ident("except")) {
            _ = self.advance();
            while (self.cur() != .l_brace
                    and self.cur() != .semicolon
                    and self.cur() != .r_brace
                    and self.cur() != .eof) {
                if (self.cur() == .l_paren) self.skip_group() else _ = self.advance(); // catch (e)、except E as e
            }
            if (self.cur() == .l_brace) self.skip_group();
        }
        n.span = self.since(start);
        return n;
    }

    // 当前记号是开括号：跳过到配对的闭括号之后
    fn skip_group(self: *Parser) void {
        var depth: i32 = 0;
        while (self.cur() != .eof) {
            depth += bracket_delta(self.cur());
            _ = self.advance();
            if (depth <= 0) break;
        }
    }

    // ------------------------------------------------------------ 声明

    // Zig 的内建 @sizeOf(T)：说这里怎么写，照着接着解析；不认识的名字是 null（照平常的报）
    fn from_zig(self: *Parser, start: usize) ?*Node {
        const at = self.cur_span();
        const word = self.cur_text();
        const how = zig.builtin(word) ?? return null;
        if (how.cast) { // @intCast(x)、@as(T, x)：换成什么要看目标的类型，检查时报（sema 的 from_zig.bsl）
            _ = self.advance();
            const args: []*Node = if (self.cur() == .l_paren) self.args() else &.{};
            return self.make(self.since(start), .{ .builtin_call = .{ .name = word, .args } });
        }
        const said = fmt.alloc_print(
            self.a,
            $"'{word}({if (word == "@This") "" else "…"})' is written {if (how.said.len != 0) how.said else fmt.alloc_print(self.a, $"'{how.ours}(…)'")} here"
        );
        if (how.ours.len != 0) self.remark(at, said, self.written(at, how.ours));
        _ = self.advance();
        const quiet = self.silenced;
        if (how.write.len != 0) self.silenced = true; // 整个换掉的：里面还套着的下一遍再改
        const args: []*Node = if (self.cur() == .l_paren) self.args() else &.{};
        self.silenced = quiet;
        if (how.ours == "Self") return self.make(self.since(start), .self_type);
        if (how.ours.len != 0 and how.ours[0] == '#')
            return self.make(self.since(start), .{ .builtin_call = .{ .name = how.ours[1..], .args } });
        if (how.ours.len != 0) return self.make(self.since(start), .error_node); // mem.copy：换了名字再查
        const whole = self.since(start);
        const texts = mem.alloc(self.a, []const u8, args.len);
        for x, i in args, [0..) { texts[i] = self.src[x.span.begin..x.span.end]; }
        const new = zig.fill(self.a, how.write, texts);
        if (how.write.len != 0 and new.len != 0) self.remark(whole, said, self.written(whole, new))
        else self.error_at(at, said);
        return self.make(whole, .error_node);
    }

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
            var at = Attr{ .name = self.src[sp.begin + 1 .. sp.end], .span = sp };
            if (self.cur() == .l_paren and !self.newline_before()) at.args = self.args();
            for x in at.args {
                if (x.data != .enum_lit) continue;
                if (at.name == "derive" and x.data.enum_lit == "hash") self.needs.hash = true;
            }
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

    // 别的语言的修饰词：public 是 pub；private / static / internal 不用写（不写 pub 的本来就只在这个文件里用；
    // 类型里不带 self 的函数、const / var 本来就是类型上的）。连着几个的（public static）都认
    fn foreign_modifiers(self: *Parser, in_type: bool) void {
        while (self.cur() == .identifier) {
            const next = self.peek(1);
            if (next != .kw_fn and next != .kw_const and next != .kw_var and next != .kw_pub and next != .identifier)
                return;
            const word = self.cur_text();
            if (word == "public") {
                self.remark(self.cur_span(), "'public' is written 'pub' here", self.written(self.cur_span(), "pub"));
                self.t[self.pos].kind = .kw_pub;
                return;
            }
            if (word != "private" and word != "static" and word != "internal" and word != "async") return;
            const why = if (word == "async")
                "a function just runs and its caller waits (to run things side by side, start threads: std.thread)"
                else if (in_type and word == "static")
                "a function in a type that takes no 'self' is called on the type, and a 'const' or 'var' in it belongs to the type"
                else "a declaration without 'pub' is private to its file";
            self.remark(
                self.cur_span(),
                fmt.alloc_print(self.a, $"there's no '{word}' here: {why}"),
                .{
                    .title = "remove it",
                    .begin = self.cur_span().begin,
                    .end = self.span_of(self.pos + 1).begin,
                    .text = ""
                }
            );
            _ = self.advance();
        }
    }

    // C 的预处理（#define、#include、#ifdef……）：说这里怎么写，跳过这一行（它不以 ; 结尾，照语句恢复会吃掉下一条声明）
    fn preprocessor(self: *Parser) bool {
        if (self.cur() != .builtin) return false;
        const word = self.cur_text();
        var msg: []const u8 = "";
        if (word == "#include" or word == "#import") {
            msg = "a module is brought in with 'import': 'import std.io;' (names from it: 'import std.io.{println};')";
        } else if (word == "#define" or word == "#undef") {
            msg = "there's no preprocessor here: a constant is 'const limit = 10;', and a function does what a macro would";
        } else if (word == "#ifdef" or word == "#ifndef" or word == "#endif" or word == "#pragma") {
            msg = "there's no preprocessor here: code for one target goes in its own file ('name.windows.bsl', 'name.posix.bsl')";
        } else {
            return false;
        }
        self.error_at(self.cur_span(), msg);
        _ = self.advance();
        while (self.cur() != .eof and !self.newline_before()) _ = self.advance();
        self.mend();
        self.silenced = false;
        return true;
    }

    // 别的语言的 struct Name { … }（class、enum、union、interface 同样）：说这里怎么写，照 const Name = struct { … }; 接着解析。
    // 改法把整个声明换一遍（头上换成 const Name = struct、末尾补 ;）：里面别的改法和它碰着，留到下一遍
    // struct extends Base {、class Q : Base {、class Q(Base) {、class Q implements A, B {——from 是名字后面那个记号。
    // 是继承的写法就报一条、跳到 { 上，给 true（体照常解析）
    fn inheritance(self: *Parser, from: usize) bool {
        const open = self.clause_end(from);
        if (open == from) return false;
        self.remark(
            self.span_of(from).to(self.span_of(open - 1)),
            "there's no inheritance: keep the other struct in a field ('base: Base') and call through it; what several types share goes in an interface",
            null
        );
        while (self.pos < open) _ = self.advance();
        return true;
    }

    // 从 from 起的继承子句（extends A、: public A, B、(A)、implements A）后面那个 { 的位置；不是子句就是 from
    fn clause_end(self: *const Parser, from: usize) usize {
        const k = self.t[from].kind;
        const word = k == .identifier and (self.text(from) == "extends" or self.text(from) == "implements");
        const base = (k == .colon or k == .l_paren) and self.t[from + 1].kind == .identifier;
        if (!word and !base) return from;
        var i = from + 1;
        while (i < from + 16) : (i += 1) {
            switch (self.t[i].kind) {
                .identifier, .comma, .dot, .r_paren => {},
                .l_brace => return i,
                else => return from,
            }
        }
        return from;
    }

    fn named_type(self: *Parser, start: usize, is_pub: bool, at: []Attr) ?*Node {
        const k = self.cur();
        const class = self.is_ident("class");
        const face = self.is_ident("trait") or self.is_ident("protocol"); // Rust、Swift 的接口
        if (!class and !face and k != .kw_struct and k != .kw_enum and k != .kw_union and k != .kw_interface)
            return null;
        if (self.peek(1) != .identifier) return null;
        const open = self.clause_end(self.pos + 2); // class Q extends P {：{ 在子句后面
        if (self.t[open].kind != .l_brace) return null;
        const word = if (class) "struct" else if (face) "interface" else self.cur_text();
        const name_span = self.span_of(self.pos + 1);
        const name = self.text(self.pos + 1);
        var close = open;
        var depth: i32 = 0;
        while (self.t[close].kind != .eof) {
            depth += bracket_delta(self.t[close].kind);
            if (depth == 0) break;
            close += 1;
        }
        const head = self.cur_span().to(name_span);
        var fix: ?Fix = null;
        if (self.t[close].kind == .r_brace and open == self.pos + 2) { // 带着继承子句的不给改法：去掉它不是一回事
            const last = if (self.t[close + 1].kind == .semicolon) close + 1 else close; // C 的 struct P { … };
            const body = self.src[self.t[open].begin..self.t[close].end];
            fix = .{
                .title = fmt.alloc_print(self.a, $"write 'const {name} = {word} {{ … }};'"),
                .begin = head.begin,
                .end = self.t[last].end,
                .text = fmt.alloc_print(self.a, $"const {name} = {word} {body};")
            };
        }
        self.remark(
            head, fmt.alloc_print(self.a, $"a type is declared as a value: 'const {name} = {word} {{ … }};'"), fix
        );
        _ = self.advance();
        _ = self.inheritance(self.pos + 1);
        if (self.cur() == .l_brace) self.pos -= 1; // 跳过了子句：停在 { 前面那个记号上
        // { 前面那个记号当 struct（trait 当 interface）：后面照 struct { … } 解析
        self.t[self.pos].kind = if (class) Tok.kw_struct else if (face) Tok.kw_interface else k;
        const d = mem.create(self.a, VarDecl);
        d.* = .{ .name, .name_span };
        d.is_const = true;
        d.is_pub = is_pub;
        d.attrs = at;
        d.value = self.primary(0);
        if (d.value) |v| self.needs.slices = self.needs.slices or derives_slices(at, v);
        _ = self.accept(.semicolon);
        return self.make(self.since(start), .{ .var_decl = d });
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
        self.foreign_modifiers(false);
        const is_pub = self.accept(.kw_pub);
        self.foreign_modifiers(false); // pub static const …
        if (self.preprocessor()) return null;
        if (self.named_type(start, is_pub, at)) |d| return d;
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
        if (self.is_ident("inline") and self.peek(1) == .kw_fn) {
            self.error_at(
                self.cur_span(),
                "'inline fn' isn't part of basalt: declare 'fn' (LLVM inlines small functions; '@inline(.always)' forces it)"
            );
            _ = self.advance();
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
            .kw_comptime => { // comptime { … }：编译期跑一次的块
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
        t.* = .{ .name = unescape(self.a, raw[1..^1], false), .name_span = self.since(ns), .is_bench };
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

    // @derive(.eq / .hash) 的结构体有切片的字段：要逐个元素比、算哈希（std.core.collections.slice）；字节的切片按字符串比，不用
    fn derives_slices(at: []Attr, value: *const Node) bool {
        if (value.data != .container_type) return false;
        var derives = false;
        for x in at {
            if (x.name != "derive") continue;
            for a in x.args {
                derives = derives or (a.data == .enum_lit and (a.data.enum_lit == "eq" or a.data.enum_lit == "hash"));
            }
        }
        if (!derives) return false;
        for f in value.data.container_type.fields {
            var t = f.ty ?? continue;
            while (t.data == .optional_type) t = t.data.optional_type;
            if (t.data != .slice_type) continue;
            const e = t.data.slice_type.elem;
            if (e.data != .ident or e.data.ident != "u8") return true;
        }
        return false;
    }

    fn var_decl(self: *Parser, start: usize, is_pub: bool, at: []Attr, top: bool) ?*Node {
        const is_threadlocal = self.accept(.kw_threadlocal);
        const is_const = self.cur() == .kw_const;
        if (!self.accept(.kw_const) and !self.expect_what(.kw_var, "'const' or 'var'")) return null;
        const foreign = self.foreign_pattern() ?? self.bare_pattern();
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
        if (self.accept(.eq)) {
            if (top and self.cur_text() == "@import") return self.zig_import(start, name);
            d.value = self.expr(0);
        }
        if (d.value) |v| self.needs.slices = self.needs.slices or derives_slices(at, v);
        _ = self.expect(.semicolon);
        return self.make(self.since(start), .{ .var_decl = d });
    }

    // const std = @import("std");、const util = @import("util.zig");、const Point = @import("geo.zig").Point;（Zig）：
    // std 这一行去掉（用到的模块各自 import），别的换成 import
    fn zig_import(self: *Parser, start: usize, name: []const u8) ?*Node {
        const said = "a module is brought in with 'import' at the top of the file: 'import std.io;' (names from it: 'import std.io.{println};')";
        const from = self.pos + 2; // 路径那个字符串
        while (self.cur() not in .{ .semicolon, .eof } and (self.pos < from or !self.newline_before()))
            _ = self.advance();
        _ = self.accept(.semicolon);
        const whole = self.since(start);
        const path = if (from < self.pos and self.t[from].kind == .string_lit) self.text(from).trim_chars("\"") else "";
        const rest = self.src[self.t[#min(from + 2, self.pos)].begin..whole.end].trim_end().strip_suffix(";") ?? ""; // .Point
        const file = path.strip_suffix(".zig") ?? "";
        var new = "";
        if (file.len != 0 and !file.contains("..")) {
            const module = file.replace(self.a, "/", ".");
            const last = module[(if (module.last_index_of(".")) |i| i + 1 else 0)..];
            if (rest.len == 0 and last == name) new = fmt.alloc_print(self.a, $"import .{module};");
            if (rest.len > 1 and rest[1..] == name) new = fmt.alloc_print(self.a, $"import .{module}.{{{name}}};");
        }
        if (new.len != 0 or (path == "std" and rest.len == 0)) self.remark(whole, said, self.written(whole, new))
        else self.error_at(whole, said);
        return self.make(whole, .error_node);
    }

    // const { x, y: w } = p、const [a, b] = v（JS）、const (a, b) = t（Rust、Swift）：说解构在这里怎么写，照它的意思接着解析
    fn foreign_pattern(self: *Parser) ?*Capture {
        const by_name = self.cur() == .l_brace;
        const close: Tok = switch (self.cur()) {
            .l_brace => .r_brace,
            .l_bracket => .r_bracket,
            .l_paren => .r_paren,
            else => return null,
        };
        var end = self.pos + 1;
        while (self.t[end].kind == .identifier or self.t[end].kind == .comma
            or (by_name and self.t[end].kind == .colon)) end += 1;
        if (self.t[end].kind != close or self.t[end + 1].kind != .eq) return null; // 不是一串名字：照旧报
        const start = self.pos;
        const c = mem.create(self.a, Capture);
        c.* = .{ .destructure = true, .positional = !by_name };
        var fields = List(PatField).init(self.a);
        var text: []const u8 = "";
        _ = self.advance();
        while (self.cur() == .identifier) {
            const sub = mem.create(self.a, Capture);
            sub.* = .{};
            var f = PatField{};
            const name = self.expect_ident(&f.span);
            const gap = if (fields.items.len == 0) "" else ", ";
            if (by_name and self.accept(.colon)) { // { x: a }：字段 x 叫成 a
                sub.name = self.expect_ident(&sub.span);
                f.name = name;
                f.sub = sub;
                text = fmt.alloc_print(self.a, $"{text}{gap}.{name} = {sub.name}");
            } else if (by_name) {
                f.name = name;
                text = fmt.alloc_print(self.a, $"{text}{gap}.{name}");
            } else {
                sub.name = name;
                sub.span = f.span;
                f.sub = sub;
                text = fmt.alloc_print(self.a, $"{text}{gap}{name}");
            }
            fields.push(f);
            if (!self.accept(.comma)) break;
        }
        while (self.cur() != close and self.cur() != .eof) _ = self.advance();
        _ = self.advance();
        c.fields = fields.to_owned_slice();
        c.span = self.since(start);
        self.remark(
            c.span,
            if (by_name) "taking a struct apart is written '.{ .x, .y }': a dot in front, and one before each field"
                else "taking a tuple or an array apart is written '.{ a, b }'",
            self.written(c.span, fmt.alloc_print(self.a, $".{{ {text} }}"))
        );
        return c;
    }

    // const a, const b = f()（Zig）、const a, b = f()（Go、Python）：同上，没有括号的。右边也是几个值的（const a, b = 1, 2）
    // 不是拆一个值：照旧说一个名字一句
    fn bare_pattern(self: *Parser) ?*Capture {
        if (self.cur() != .identifier or self.peek(1) != .comma) return null;
        var end = self.pos + 1;
        while (self.t[end].kind == .comma) {
            end += 1;
            if (self.t[end].kind == .kw_const or self.t[end].kind == .kw_var) end += 1;
            if (self.t[end].kind != .identifier) return null;
            end += 1;
        }
        if (self.t[end].kind != .eq) return null;
        var depth: i32 = 0;
        for x in self.t[end + 1 ..] {
            if (depth == 0 and x.kind == .comma) return null;
            if (x.kind == .semicolon or x.kind == .eof) break;
            depth += bracket_delta(x.kind);
        }
        const start = self.pos;
        const c = mem.create(self.a, Capture);
        c.* = .{ .destructure = true, .positional = true };
        var fields = List(PatField).init(self.a);
        var text: []const u8 = "";
        while (self.pos < end) {
            if (self.cur() != .identifier) { _ = self.advance(); continue; }
            const sub = mem.create(self.a, Capture);
            sub.* = .{};
            sub.name = self.expect_ident(&sub.span);
            fields.push(.{ .span = sub.span, .sub });
            text = fmt.alloc_print(self.a, $"{text}{if (text.len == 0) "" else ", "}{sub.name}");
        }
        c.fields = fields.to_owned_slice();
        c.span = self.since(start);
        self.remark(
            c.span, "taking a tuple or an array apart is written '.{ a, b }'",
            self.written(c.span, fmt.alloc_print(self.a, $".{{ {text} }}"))
        );
        return c;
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
            if (self.receiver(&p)) {
                out.push(p);
                if (!self.another(self.param_ahead())) break;
                continue;
            }
            if (self.cur() == .identifier and self.peek(1) == .identifier) { // int a（C）、a i32（Go）：说这里怎么写，接着解析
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
                _ = self.expect(.colon);
                if (self.cur() == .dot3) self.error_at(self.cur_span(), no_variadics); // xs: ...i32
                p.ty = self.declared_type();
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

    // 现在在函数体的 { 上：体里（这一层和里面的块）有没有 return 值;
    fn returns_value(self: *const Parser) bool {
        var depth: i32 = 0;
        var i = self.pos;
        while (self.t[i].kind != .eof) : (i += 1) {
            depth += bracket_delta(self.t[i].kind);
            if (depth == 0) break;
            if (self.t[i].kind == .kw_return and self.t[i + 1].kind != .semicolon) return true;
        }
        return false;
    }

    // 别的语言的接收者：self（Rust 按值、Python）、&self、&mut self：说这里怎么写，照 self: Self / *const Self / *Self 接着解析
    fn receiver(self: *Parser, p: *Param) bool {
        const start = self.pos;
        var i = self.pos;
        const amp = self.t[i].kind == .amp;
        if (amp) i += 1;
        const mutable = amp and self.t[i].kind == .identifier and self.text(i) == "mut";
        if (mutable) i += 1;
        if (self.t[i].kind != .identifier or self.text(i) != "self") return false;
        const after = self.t[i + 1].kind;
        if (after != .comma and after != .r_paren) return false;
        const by_pointer = amp or self.in_interface; // 接口的方法多半经指针实现（self: *const Self），照它接着查不连带报“对不上”
        const ty = if (mutable) "*Self" else if (by_pointer) "*const Self" else "Self";
        const whole = self.span_of(start).to(self.span_of(i));
        self.remark(
            whole,
            "the receiver has its type written out: 'self: Self' (a copy), 'self: *const Self', or 'self: *Self' to change it",
            self.written(whole, fmt.alloc_print(self.a, $"self: {ty}"))
        );
        self.pos = i;
        p.name = self.expect_ident(&p.span);
        const me = self.make(p.span, .self_type);
        p.ty = if (by_pointer) self.make(whole, .{ .ptr_type = .{ .elem = me, .is_const = !mutable, .many = false } })
            else me;
        return true;
    }

    fn fn_decl(self: *Parser, start: usize, is_pub: bool, at: []Attr) ?*Node {
        var is_export = false;
        var is_extern = false;
        while (true) {
            if (self.accept(.kw_export)) {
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
        } else {
            name = self.expect_ident(&name_span);
        }
        if (is_extern and (name == "bs_expect" or name.starts_with("bs_expect_"))) self.note_assertion();
        const f = mem.create(self.a, FnDecl);
        f.* = .{ .name, .name_span, .is_pub, .is_export, .is_extern, .attrs = at };
        var variadic = false;
        f.params = self.params(&variadic);
        if (variadic and is_extern) {
            f.is_variadic = true; // 变参只用来调 C（printf）
        } else if (variadic) {
            f.body = self.unsupported(
                start, "only an 'extern fn' (a C function) takes '...'; a basalt function takes a slice or a tuple"
            );
        }
        // 返回类型不能省（没有值写 void）：报一条，体照常解析
        if (self.cur() == .l_brace or self.cur() == .semicolon or self.cur() == .fat_arrow) {
            const after = self.t[self.pos - 1].end;
            const d = self.error_expected("the return type ('void' if it returns nothing)");
            if (d != null and self.cur() == .l_brace and !self.returns_value()) // 体里没有 return 值;：补 void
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
            f.ret = self.declared_type();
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
                    const body = self.src[arrow.end..end.end];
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

    // 一次跳过整个旧写法，避免内部的 break 再次报错。
    fn reject_block(self: *Parser, start: usize, message: []const u8) *Node {
        self.error_at(self.cur_span(), message);
        self.recover_stmt(self.pos);
        self.silenced = true; // 这一句是坏的：后面接不上的不再报
        return self.make(self.since(start), .{ .block = .{ .stmts = &.{} } });
    }

    fn block(self: *Parser) *Node {
        const start = self.pos;
        const opened = self.expect(.l_brace); // 漏了的：后面的不当里面的读，跳过整句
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
    fn branch(self: *Parser) *Node {
        return if (self.cur() == .l_brace) self.block() else self.assign_expr();
    }

    // Rust、Kotlin 的 if c { a } else { b }：块里只有一个值、后面没有分号。这里块没有值：是这种写法时给右花括号的下标。
    // 里面有分号、赋值的，以调用、块结尾的（多半只是漏了分号）不算
    fn value_block_end(self: *const Parser) ?usize {
        if (self.cur() != .l_brace) return null;
        switch (self.t[self.pos + 1].kind) {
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
            self.written(whole, self.src[self.t[self.pos + 1].begin..self.t[end - 1].end])
        );
        _ = self.advance();
        const value = self.expr(0);
        _ = self.expect(.r_brace);
        return value;
    }

    // 语句开头的别的语言的写法：++i; / --i;、pass;、unless (…) { … } / until (…) { … }、delete p;。
    // 都说这里怎么写（能换的带改法），这条语句跳过去，给一个空块
    fn foreign_stmt(self: *Parser, start: usize) ?*Node {
        const k = self.cur();
        const inc = k == .plus_plus;
        const dec = k == .minus and self.peek(1) == .minus and self.glued(self.pos);
        if (inc or dec) {
            var name = self.pos + 1;
            if (dec) name += 1;
            if (self.t[name].kind != .identifier) return null;
            var end = name + 1; // 名字后面一路 .字段，然后是 ;
            while (self.t[end].kind == .dot and self.t[end + 1].kind == .identifier) end += 2;
            if (self.t[end].kind != .semicolon) return null;
            const target = self.src[self.t[name].begin..self.t[end - 1].end];
            const whole = self.cur_span().to(self.span_of(end - 1));
            const op = if (inc) "+=" else "-=";
            const sign = if (inc) "++" else "--";
            self.error_with(
                whole,
                fmt.alloc_print(self.a, $"there's no '{sign}i' here: write 'i {op} 1'"),
                self.written(whole, fmt.alloc_print(self.a, $"{target} {op} 1"))
            );
            return self.make(self.since(start), .{ .block = .{ .stmts = &.{} } });
        }
        if (k != .identifier) return null;
        const word = self.cur_text();
        if (word == "pass" and self.peek(1) == .semicolon) {
            // 改法：去掉它；独占一行的连这一行一起去掉
            var from = self.cur_span().begin as usize;
            var to = self.span_of(self.pos + 1).end as usize;
            var line = from;
            while (line > 0 and (self.src[line - 1] == ' ' or self.src[line - 1] == '\t')) line -= 1;
            var after = to;
            while (after < self.src.len and (self.src[after] == ' ' or self.src[after] == '\r')) after += 1;
            if ((line == 0 or self.src[line - 1] == '\n') and after < self.src.len and self.src[after] == '\n') {
                from = line;
                to = after + 1;
            }
            self.remark(
                self.cur_span(),
                "there's no 'pass' here: a body with nothing in it is just '{}'",
                .{ .title = "remove it", .begin = from as u32, .end = to as u32, .text = "" }
            );
            _ = self.advance();
            _ = self.advance();
            return self.make(self.since(start), .{ .block = .{ .stmts = &.{} } });
        }
        if ((word == "unless" or word == "until")
                and self.peek(1) == .l_paren
                and self.brace_after_group(self.pos + 1)) {
            var close = self.pos + 1;
            var depth: i32 = 0;
            while (self.t[close].kind != .eof) {
                depth += bracket_delta(self.t[close].kind);
                if (depth == 0) break;
                close += 1;
            }
            const here = if (word == "unless") "if" else "while";
            const cond = self.src[self.t[self.pos + 1].end..self.t[close].begin];
            const whole = self.cur_span().to(self.span_of(close));
            self.error_with(
                whole,
                fmt.alloc_print(self.a, $"there's no '{word}' here: write '{here} (!(cond)) {{ … }}'"),
                self.written(whole, fmt.alloc_print(self.a, $"{here} (!({cond}))"))
            );
            _ = self.advance();
            self.skip_group(); // (…)
            self.skip_group(); // { … }
            self.mend();
            self.silenced = false;
            return self.make(self.since(start), .{ .block = .{ .stmts = &.{} } });
        }
        if (word == "delete" and self.peek(1) == .identifier) {
            self.error_at(
                self.cur_span(),
                "there's no 'delete' here: what was allocated goes back through its allocator ('mem.destroy(a, p)', 'mem.free(a, xs)'), or the value's own 'deinit()'"
            );
            return self.make(self.since(start), .{ .block = .{ .stmts = &.{} } });
        }
        return null;
    }

    fn stmt(self: *Parser) ?*Node {
        const start = self.pos;
        const outer = self.stmt_from;
        self.stmt_from = start;
        defer self.stmt_from = outer;
        if (self.foreign_stmt(start)) |x| return x;
        switch (self.cur()) {
            .kw_const, .kw_var => return self.var_decl(start, false, &.{}, false),
            .kw_defer, .kw_errdefer => {
                const on_error = self.cur() == .kw_errdefer;
                _ = self.advance();
                const body = self.branch();
                if (!ends_with_block(body)) _ = self.expect(.semicolon);
                return self.make(self.since(start), .{ .defer_stmt = .{ .body, .on_error } });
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
        if (self.foreign_decl(start)) |d| return d;
        const e = self.assign_expr();
        if (!ends_with_block(e)) _ = self.expect(.semicolon);
        return e;
    }

    // 别的语言的局部变量声明——let x = 1;、int x = 1;、Point p;、x := 1;：说这里怎么写，照 var 接着解析
    // （名字照样声明出来，后面用到它时不再连带报 unknown name）
    fn foreign_decl(self: *Parser, start: usize) ?*Node {
        if (self.cur() != .identifier) return null;
        for w in ([_][]const u8{ "goto", "await", "go", "spawn", "del", "delete", "assert" }) {
            if (self.is_ident(w)) return null; // 别的语言的语句：照表达式语句解析，缺 ; 的那条说这里怎么写
        }
        const d = mem.create(self.a, VarDecl);
        // let mut x = …（Rust）：两个词一起换成 var，照 mut x = … 接着解析（下面不再报一遍）
        var said = false;
        if (self.is_ident("let") and self.is_ident_at(1, "mut") and self.peek(2) == .identifier) {
            const both = self.cur_span().to(self.span_of(self.pos + 1));
            self.remark(
                both, "a name is declared with 'const NAME = …' ('var' when it changes)", self.written(both, "var")
            );
            _ = self.advance();
            said = true;
        }
        if (self.peek(1) == .identifier
                and (self.peek(2) == .eq or self.peek(2) == .colon or self.peek(2) == .semicolon)) {
            const word = self.cur_text();
            var keyword = false;
            for w in ([_][]const u8{ "let", "val", "auto", "final", "mut", "local", "dim" }) {
                keyword = keyword or word == w;
            }
            if (!keyword and self.peek(2) == .colon) return null;
            const second = self.text(self.pos + 1);
            if (second == "in" or second == "is") return null; // x in xs、x is T
            // 改法：let x → const x（mut 是 var）；int x → var x: int（类型名不认识的，检查器接着说它在这里叫什么）
            const both = self.span_of(self.pos).to(self.span_of(self.pos + 1));
            const fix = if (keyword) self.written(self.cur_span(), if (word == "mut") "var" else "const")
                else self.written(both, fmt.alloc_print(self.a, $"var {second}: {word}"));
            if (!said) self.remark(
                both,
                if (keyword) "a name is declared with 'const NAME = …' ('var' when it changes)"
                else "a declaration puts the name first: 'var NAME: TYPE = …;' ('const' when it doesn't change)",
                if (keyword or self.peek(2) != .colon) fix else null
            );
            var ty: ?*Node = null;
            if (keyword) _ = self.advance() else ty = self.declared_type();
            // 不知道它后面改不改：没写类型的当 const（值是字面量也行；后面真去改它，报的是“要用 var”，正是该知道的）
            d.* = .{ .name = self.cur_text(), .name_span = self.cur_span(), .is_const = keyword and word != "mut" };
            _ = self.advance();
            d.ty = ty;
            if (self.accept(.colon)) d.ty = self.declared_type();
        } else if (self.peek(1) == .colon and self.peek(2) == .eq and self.glued(self.pos + 1)) {
            self.remark(
                self.span_of(self.pos + 1).to(self.span_of(self.pos + 2)),
                "there's no ':=' here: declare a name with 'const NAME = …' ('var' when it changes)",
                self.written(
                    self.cur_span().to(self.span_of(self.pos + 2)),
                    fmt.alloc_print(self.a, $"const {self.cur_text()} =")
                )
            );
            d.* = .{ .name = self.cur_text(), .name_span = self.cur_span(), .is_const = true };
            _ = self.advance();
            _ = self.advance(); // :，后面的 = 照常
        } else {
            return null;
        }
        if (self.accept(.eq)) d.value = self.expr(0);
        _ = self.expect(.semicolon);
        // 类型 名字;（没给值）：名字照样声明出来，“局部变量要有初值”这一条不再跟着报
        if (d.value == null) self.broken.push(self.a, self.since(start));
        return self.make(self.since(start), .{ .var_decl = d });
    }

    // ------------------------------------------------------------ 表达式

    fn expr(self: *Parser, flags: u32) *Node {
        const start = self.pos;
        const e = self.binary(1, flags);
        return if (self.cur() == .question
            and self.peek(1) != .colon
            and !self.passes_up()) self.ternary(start, e, flags)
            else e;
    }

    // c ? a : b（C、JavaScript 的写法），现在在 ? 上：报一条、带改法，照 if (c) a else b 接着解析
    fn ternary(self: *Parser, start: usize, cond: *Node, flags: u32) *Node {
        const test = self.src[self.t[start].begin..self.t[self.pos - 1].end];
        const quiet = self.silenced;
        _ = self.advance();
        const from = self.pos;
        self.silenced = true; // 里面还套着的一起改
        const then = self.expr(flags);
        const then_text = self.ternary_text(from, self.pos);
        if (self.cur() != .colon) {
            self.silenced = quiet;
            self.error_at(self.span_of(from - 1), "there's no '?:' here: write 'if (cond) a else b'");
            return cond;
        }
        _ = self.advance();
        const to = self.pos;
        const otherwise = self.expr(flags);
        self.silenced = quiet;
        const whole = Span{ .begin = self.t[start].begin, .end = self.t[self.pos - 1].end };
        const wrapped = self.t[start].kind == .l_paren and self.closes_at(start) == from - 2;
        const text = fmt.alloc_print(
            self.a,
            $"if {if (wrapped) "" else "("}{test}{if (wrapped) "" else ")"} {then_text} else {self.ternary_text(to, self.pos)}"
        );
        self.remark(whole, "there's no '?:' here: write 'if (cond) a else b'", self.written(whole, text));
        return self.make(whole, .{ .if_expr = .{
            .cond, .then, .otherwise, .capture = null, .else_capture = null
        } });
    }

    // 记号 [from, to) 的文字；里面最外层还有 ?: 的也改过来
    fn ternary_text(self: *const Parser, from: usize, to: usize) []const u8 {
        const text = self.src[self.t[from].begin..self.t[to - 1].end];
        var depth: i32 = 0;
        var ask: usize = 0;
        var open: usize = 0;
        for i in [from..to) {
            depth += bracket_delta(self.t[i].kind);
            if (depth != 0) continue;
            if (self.t[i].kind == .question) {
                if (ask == 0) ask = i;
                open += 1;
            } else if (self.t[i].kind == .colon and ask != 0) {
                open -= 1;
                if (open == 0)
                    return fmt.alloc_print(
                        self.a,
                        $"if ({self.src[self.t[from].begin..self.t[ask - 1].end]}) {self.ternary_text(ask + 1, i)} else {self.ternary_text(i + 1, to)}"
                    );
            }
        }
        return text;
    }

    // 第 i 个记号是左括号：配它的在第几个
    fn closes_at(self: *const Parser, i: usize) usize {
        var depth: i32 = 0;
        var k = i;
        while (self.t[k].kind != .eof) : (k += 1) {
            depth += bracket_delta(self.t[k].kind);
            if (depth == 0) return k;
        }
        return k;
    }

    // not 只在同一行的 not in 里当关键字。查询的 from … in 仍由 query 处理。
    fn at_membership(self: *const Parser) bool {
        return self.is_ident("in")
            or (self.is_ident("not")
                and !self.newline_before()
                and self.is_ident_at(1, "in")
                and !self.t[self.pos + 1].newline_before);
    }

    fn reject_chained_comparison(self: *Parser) void {
        // List<i32>.init(…)、Box<T>{ … }：读成了 List < i32 > …，现在在 > 上
        if (!self.silenced
                and self.cur() == .gt
                and self.pos >= 3
                and self.t[self.pos - 2].kind == .lt
                and self.t[self.pos - 3].kind == .identifier
                and (self.peek(1) == .dot or self.peek(1) == .l_paren or self.peek(1) == .l_brace)) {
            const first = self.text(self.pos - 3)[0];
            if (first >= 'A' and first <= 'Z') {
                const whole = self.span_of(self.pos - 2).to(self.cur_span());
                const inner = self.src[self.t[self.pos - 2].end..self.cur_span().begin];
                self.error_with(
                    whole,
                    "type arguments go in parentheses: 'List(i32)'",
                    self.written(whole, fmt.alloc_print(self.a, $"({inner})"))
                );
                return;
            }
        }
        // id<i32>(1)：读成了 id < i32 > (1)，现在在 > 上
        if (!self.silenced
                and self.cur() == .gt
                and self.pos >= 3
                and self.t[self.pos - 2].kind == .lt
                and self.t[self.pos - 3].kind == .identifier
                and self.t[self.pos - 1].kind == .identifier
                and type_word(self.text(self.pos - 1))
                and self.peek(1) == .l_paren) {
            const whole = self.span_of(self.pos - 2).to(self.span_of(self.pos + 1));
            const t = self.text(self.pos - 1);
            const lone = self.peek(2) == .r_paren;
            self.error_with(
                whole,
                fmt.alloc_print(
                    self.a,
                    $"a type argument is an ordinary argument here: '{self.text(self.pos - 3)}({t}, …)' (a parameter written '$T' takes its type from the value, with nothing to pass)"
                ),
                self.written(whole, if (lone) fmt.alloc_print(self.a, $"({t}") else fmt.alloc_print(self.a, $"({t}, "))
            );
            return;
        }
        if (binary_prec(self.cur()) == prec_cmp or self.at_membership() or self.is_ident("is")) {
            self.error_at(self.cur_span(), "comparison operators cannot be chained; use 'and'");
        }
    }

    fn binary(self: *Parser, min_prec: i32, flags: u32) *Node {
        const start = self.pos;
        // comptime a == b：管到比较为止（and / or 另一边不管）；在更紧的运算符右边时照那边的优先级停
        if (self.cur() == .kw_comptime) {
            _ = self.advance();
            const e = self.binary(#max(min_prec, prec_cmp), flags);
            const whole = self.make(self.since(start), .{ .comptime_expr = e });
            return self.binary_rest(whole, start, min_prec, flags);
        }
        // Fn(A) R 当值（const Task = Fn() !void;、List(Fn() !void)）：按类型解析，不然 Fn() 成了调用、后面的 !R 成了错误集
        var lhs = if (self.is_ident("Fn") and self.peek(1) == .l_paren) self.fn_type(true) else self.as_expr(flags);
        if (self.macro_call()) |how| {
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
        if (self.cur() == .bang and !self.newline_before() and !self.bang_word()) lhs = self.no_error_set(start); // !T 当值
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
                lhs = self.make(self.since(start), .{ .binary = .{ .op = .kw_is, .op_span, .lhs, .rhs } });
                if (not) lhs = self.make(self.since(start), .{ .unary = .{ .op = .bang, .operand = lhs } }) // x is not T 就是 !(x is T)
                else if (self.cur() == .identifier
                        and !self.newline_before()
                        and !self.at_membership()
                        and !self.is_ident("is")) {
                    const name = mem.create(self.a, Capture); // x is T 名字
                    name.* = .{ .name = self.text(self.pos), .span = self.cur_span() };
                    _ = self.advance();
                    lhs = self.make(self.since(start), .{ .is_bind = .{ .is = lhs, .name } });
                }
                self.reject_chained_comparison();
                continue;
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
                const set = if (self.interval_ahead()) self.interval(false) else self.binary(prec_cmp + 1, flags);
                self.check_interval_end();
                if (set.data != .range) self.needs.contains = true;
                if (symbolic and set.data != .range) {
                    // 既有类型和模块仍可重载数学符号。区间不是普通值，直接走成员判断。
                    lhs = self.make(self.since(start), .{ .binary = .{ .op = k, .op_span, .lhs, .rhs = set } });
                } else {
                    lhs = self.make(self.since(start), .{ .in_expr = .{ .value = lhs, .set, .op_span, .negated } });
                }
                self.reject_chained_comparison();
                continue;
            }
            var glyphs: usize = 0;
            if (self.logic_word(&glyphs)) |word| { // a && b、a || b、a orelse b：说这里怎么写，照 and / or / ?? 接着解析
                const p = binary_prec(word);
                if (p < min_prec) return lhs;
                const op_start = self.pos;
                for _ in [0..glyphs) { _ = self.advance(); }
                const op_span = self.since(op_start);
                const here = if (word == .kw_and) "and" else if (word == .kw_or) "or" else "??";
                self.remark(
                    op_span,
                    fmt.alloc_print(self.a, $"'{self.src[op_span.begin..op_span.end]}' is written '{here}' here"),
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
            lhs = self.make(self.since(start), .{ .binary = .{ .op = k, .op_span, .lhs, .rhs } });
            if (prec == prec_cmp) self.reject_chained_comparison();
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

    fn prefix(self: *Parser, flags: u32) *Node {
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
                if (self.peek(1) == .l_brace) return self.try_block(start);
                _ = self.advance();
                const e = self.prefix(flags);
                return self.make(self.since(start), .{ .try_expr = e });
            },
            .star, .star_star, .question, .question2 => return self.type_prefix(),
            .l_bracket => {
                if (self.list_in_brackets()) |close| { // [1, 2, 3]（别的语言的数组）：报一条、带改法，照 .{ 1, 2, 3 } 接着解析
                    const whole = self.cur_span().to(self.span_of(close));
                    const inner = self.src[self.cur_span().end..self.t[close].begin];
                    // 元素都是同一种字面量的，改法带上类型（[_]i32{ … }）；别的写 .{ … }
                    const first = self.peek(1);
                    var same = first == .int_lit or first == .float_lit or first == .string_lit;
                    var i = self.pos + 1;
                    while (i < close) {
                        same = same and self.t[i].kind == (if (i % 2 == self.pos % 2) Tok.comma else first);
                        i += 1;
                    }
                    const elem = if (!same) ""
                        else if (first == .int_lit) "i32"
                        else if (first == .float_lit) "f64"
                        else "[]const u8";
                    const text = if (same) fmt.alloc_print(self.a, $"[_]{elem}{{ {inner.trim()} }}")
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
                return self.postfix(self.type_prefix(), flags); // [3]u8{ … }
            },
            else => return self.postfix(self.primary(flags), flags),
        }
    }

    // 现在在 [ 上：是别的语言的数组字面量（这一层里有逗号，[N]T 里没有）时，配它的 ] 的下标
    fn list_in_brackets(self: *const Parser) ?usize {
        var depth: i32 = 0;
        var commas = false;
        var i = self.pos;
        while (i < self.t.len and self.t[i].kind != .eof) {
            const k = self.t[i].kind;
            if (k == .semicolon) return null;
            depth += bracket_delta(k);
            if (depth == 0) return if (commas) i else null;
            if (depth == 1 and k == .comma) commas = true;
            i += 1;
        }
        return null;
    }

    // 现在在 { 上、是一个值的位置（= ( , return 后面）：C 的 {1, 2, 3}、别的语言的 {"a": 1}。里面有分号的是块，不算
    fn braces_as_value(self: *const Parser) bool {
        if (self.pos == 0) return false;
        const lead = self.t[self.pos - 1].kind;
        if (lead != .eq and lead != .l_paren and lead != .comma and lead != .kw_return) return false;
        var depth: i32 = 0;
        var i = self.pos;
        while (i < self.t.len and self.t[i].kind != .eof) {
            const k = self.t[i].kind;
            if (k == .semicolon) return false;
            depth += bracket_delta(k);
            if (depth == 0) return true;
            i += 1;
        }
        return false;
    }

    // 只在声明的类型位置吃掉 |。值里的 a as u32 | b 仍然是按位或。
    // 别的语言里写在类型后面的：T[5]（C、Java）、T*（C）、T?（Kotlin、Swift、C#）、T&（C++）——这里都写在前面。
    // 报一条、带改法，照这里的类型接着解析（T& 没有对应的，只说）
    fn foreign_suffix(self: *Parser, start: usize, t0: *Node) *Node {
        var t = t0;
        if (t.data == .index and t.data.index.more.len == 0) {
            const ix = t.data.index;
            if (ix.base.data == .ident and ix.base.data.ident == "map") { // Go 的 map[K]V
                self.error_at(
                    self.since(start), "a map type is written 'HashMap(K, V)' (import std.core.collections.{HashMap})"
                );
                return t;
            }
            const whole = self.since(start);
            const elem = self.src[ix.base.span.begin..ix.base.span.end];
            const len = self.src[ix.index.span.begin..ix.index.span.end];
            self.remark(
                whole,
                "an array type has its length in front: '[5]i32'",
                self.written(whole, fmt.alloc_print(self.a, $"[{len}]{elem}"))
            );
            t = self.make(whole, .{ .array_type = .{ .len = ix.index, .elem = ix.base } });
        }
        while (!self.newline_before()) {
            const k = self.cur();
            const before = self.since(start);
            const text = self.src[before.begin..before.end];
            if (k == .star) {
                const whole = before.to(self.cur_span());
                // void*：不知道指着什么的指针是 *anyopaque
                const here = if (text == "void") "*anyopaque" else fmt.alloc_print(self.a, $"*{text}");
                self.remark(
                    whole,
                    if (text == "void") "a pointer to anything is written '*anyopaque'"
                        else "a pointer type has the '*' in front: '*T'",
                    self.written(whole, here)
                );
                _ = self.advance();
                t = self.make(whole, .{ .ptr_type = .{ .elem = t, .is_const = false, .many = false } });
            } else if (k == .question) {
                const whole = before.to(self.cur_span());
                self.remark(
                    whole,
                    "an optional type has the '?' in front: '?T'",
                    self.written(whole, fmt.alloc_print(self.a, $"?{text}"))
                );
                _ = self.advance();
                t = self.make(whole, .{ .optional_type = t });
            } else if (k == .amp) {
                self.error_at(
                    self.cur_span(),
                    "there are no references here: take a pointer ('p: *T', the caller passes '&x'), or the value itself"
                );
                break;
            } else {
                break;
            }
        }
        return t;
    }

    // Rust 的 &T、&mut T、&str、&[T]、&mut [T]（现在在 & 上）：说这里怎么写，认得出的带改法；这条声明算坏的
    fn foreign_reference(self: *Parser) *Node {
        const start = self.pos;
        var i = self.pos + 1;
        const mutable = self.t[i].kind == .identifier and self.text(i) == "mut";
        if (mutable) i += 1;
        const c = if (mutable) "" else "const ";
        var fix: ?Fix = null;
        if (self.t[i].kind == .identifier) {
            const after = self.t[i + 1].kind;
            if (after == .comma or after == .r_paren or after == .eq or after == .semicolon or after == .l_brace) {
                const name = self.text(i);
                const text = if (name == "str") fmt.alloc_print(self.a, $"[]{c}u8")
                    else fmt.alloc_print(self.a, $"*{c}{name}");
                fix = self.written(self.cur_span().to(self.span_of(i)), text);
            }
        } else if (self.t[i].kind == .l_bracket
                and self.t[i + 1].kind == .identifier
                and self.t[i + 2].kind == .r_bracket) {
            fix = self.written(
                self.cur_span().to(self.span_of(i + 2)), fmt.alloc_print(self.a, $"[]{c}{self.text(i + 1)}")
            );
        }
        self.error_with(
            self.cur_span(),
            "there are no references here: a pointer type is '*T' ('*const T' to only read through it), a run of values is a slice '[]const T', text is '[]const u8'",
            fix
        );
        return self.make(self.since(start), .error_node);
    }

    // C 的 const T、const T*（现在在 const 上）：说这里怎么写，认得出的带改法；这条声明算坏的
    fn foreign_const(self: *Parser) *Node {
        const start = self.pos;
        var fix: ?Fix = null;
        if (self.peek(1) == .identifier) {
            const name = self.text(self.pos + 1);
            if (self.peek(2) == .star) {
                fix = self.written(
                    self.cur_span().to(self.span_of(self.pos + 2)), fmt.alloc_print(self.a, $"*const {name}")
                );
            } else {
                fix = self.written(self.cur_span().to(self.span_of(self.pos + 1)), name);
            }
        }
        self.error_with(
            self.cur_span(),
            "'const' isn't written in front of a type: a pointer you only read through is '*const T'; a value is constant when its name is declared with 'const' (parameters always are)",
            fix
        );
        return self.make(self.since(start), .error_node);
    }

    fn declared_type(self: *Parser) *Node {
        const start = self.pos;
        var lhs = self.foreign_suffix(start, self.type_expr());
        while (self.cur() == .pipe) {
            const op_span = self.cur_span();
            _ = self.advance();
            const rhs = self.type_expr();
            lhs = self.make(self.since(start), .{ .binary = .{ .op = .pipe, .op_span, .lhs, .rhs } });
        }
        return lhs;
    }

    // 类型：*T、[*]T、[]T、[N]T、?T，或者名字 / 成员路径
    fn type_expr(self: *Parser) *Node {
        if (self.is_ident("Fn") and self.peek(1) == .l_paren) return self.fn_type(true); // Fn(A, B) R
        switch (self.cur()) {
            .star, .star_star, .l_bracket, .question, .question2, .bang, .kw_fn => return self.type_prefix(),
            .amp => return self.foreign_reference(),
            .kw_const => return self.foreign_const(),
            else => {
                const start = self.pos;
                const outer = self.in_type;
                self.in_type = true;
                const t = self.postfix(self.primary(no_init), no_init);
                self.in_type = outer;
                if (self.cur() == .bang and !self.newline_before()) return self.no_error_set(start); // !T
                return t;
            },
        }
    }

    // Fn(A, B) R / fn (A, B) R
    fn fn_type(self: *Parser, closure: bool) *Node {
        const start = self.pos;
        const bars = self.in_bars;
        _ = self.advance(); // Fn / fn
        self.in_bars = false; // 括号里的 | 照旧是“几种之一”
        var ps = List(*Node).init(self.a);
        _ = self.expect(.l_paren);
        while (self.cur() != .r_paren and self.cur() != .eof) {
            ps.push(self.declared_type());
            if (!self.accept(.comma)) break;
        }
        _ = self.expect(.r_paren);
        self.in_bars = bars;
        const ptypes = ps.to_owned_slice();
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
        return self.make(self.since(start), .{ .fn_type = .{ .params = ptypes, .ret, .closure } });
    }

    // 分支开头既可捕获也可直接给一个回调。只看同一层的结束竖线，不吃掉任何记号。
    fn starts_capture(self: *const Parser) bool {
        if (self.cur() != .pipe) return false;
        var depth: i32 = 0;
        var i = self.pos + 1;
        while (i < self.t.len) : (i += 1) {
            const k = self.t[i].kind;
            if (depth == 0) {
                if (k == .pipe) return i + 1 >= self.t.len or self.t[i + 1].kind != .fat_arrow;
                if (k == .semicolon or k == .eof or k == .fat_arrow) break;
            }
            depth += bracket_delta(k);
            if (depth < 0) break;
        }
        return true;
    }

    // lambda 在参数后统一写箭头，循环和条件里的捕获没有箭头。
    fn lambda(self: *Parser) *Node {
        const start = self.pos;
        const lparams = self.lambda_params();
        if (!self.accept(.fat_arrow)) {
            // 在参数末尾补上箭头，继续分析原函数体，供编辑器和 basalt fix 批量迁移。
            const at = self.t[self.pos - 1].end;
            const text = if (at == self.cur_span().begin) " => " else " =>";
            self.remark(
                self.cur_span(), "expected '=>' after lambda parameters",
                .{ .title = "add '=>' after lambda parameters", .begin = at, .end = at, .text }
            );
        }
        const body = if (self.cur() == .l_brace) self.block() else self.expr(0);
        return self.make(self.since(start), .{ .lambda = .{ .params = lparams, .body } });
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
                    const elem_text = self.src[len.span.begin..len.span.end];
                    const count_text = self.src[count.span.begin..count.span.end];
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

    fn args(self: *Parser) []*Node {
        var out = List(*Node).init(self.a);
        _ = self.expect(.l_paren);
        while (self.cur() != .r_paren and self.cur() != .eof) {
            self.named_argument();
            out.push(self.expr(0));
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

    // f(y = 2)、f(y: 2)、f(.y = 2)：别的语言的命名参数。报一条，名字跳过、值照常解析
    fn named_argument(self: *Parser) void {
        const dotted = self.cur() == .dot and self.peek(1) == .identifier and self.peek(2) == .eq;
        const plain = self.cur() == .identifier and (self.peek(1) == .eq or self.peek(1) == .colon);
        if (!dotted and !plain) return;
        const name = self.text(if (dotted) self.pos + 1 else self.pos);
        const upto = if (dotted) self.pos + 2 else self.pos + 1;
        self.error_at(
            self.cur_span().to(self.span_of(upto)),
            fmt.alloc_print(
                self.a,
                $"arguments go by position: there are no named arguments (options by name go in a struct: 'f(.{{ .{name} = … }})')"
            )
        );
        while (self.pos <= upto) _ = self.advance();
    }

    // { .a = 1, .b = 2 } 或者 { 1, 2, 3 }；{ 已经吃掉
    fn init_items(self: *Parser) []InitItem {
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
            } else if (self.foreign_field(0)) { // x: 1、x = 1：说这里怎么写，照 .x = 1 接着解析
                const whole = self.cur_span().to(self.span_of(self.pos + 1));
                self.remark(
                    whole,
                    "a field in a literal is written '.NAME = value'",
                    self.written(whole, fmt.alloc_print(self.a, $".{self.cur_text()} ="))
                );
                name = self.expect_ident(&name_span);
                _ = self.advance(); // : 或 =
            } else if (self.cur() == .dot2) { // ..x：没写的字段照 x 的
                name_span = self.cur_span();
                _ = self.advance();
                spread = true;
            }
            const outer = self.field_value;
            self.field_value = name.len != 0;
            out.push(.{ .name, .name_span, .value = self.expr(0), .spread });
            self.field_value = outer;
            if (!self.another(self.value_ahead())) break;
        }
        _ = self.expect(.r_brace);
        return out.to_owned_slice();
    }

    // 别的语言的字面量里的一项——名字: 值（Rust、Go、TS）、名字 = 值（C#）；n 是从当前记号数第几个
    fn foreign_field(self: *const Parser, n: usize) bool {
        if (self.peek(n) != .identifier) return false;
        return self.peek(n + 1) == .colon or (self.peek(n + 1) == .eq and self.peek(n + 2) != .eq);
    }

    // { .名字 = …、{ .名字,、{ .名字 }（同名字段的简写）或者 {}：结构体字面量（块不会这样开头）
    fn init_brace_ahead(self: *const Parser) bool {
        const named = self.peek(1) == .dot
            and self.peek(2) == .identifier
            and (self.peek(3) == .eq or self.peek(3) == .comma or self.peek(3) == .r_brace);
        return self.cur() == .l_brace and (named or self.peek(1) == .r_brace);
    }

    fn postfix(self: *Parser, first: *Node, flags: u32) *Node {
        var e = first;
        while (true) {
            const start = self.pos;
            const from = e.span;
            switch (self.cur()) {
                .dot => {
                    // .x = f(a) 后面漏了逗号，接着 .y = b：不是取 f(a) 的 y
                    if (self.field_value and self.peek(1) == .identifier and self.peek(2) == .eq) return e;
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
                    } else if (self.cur() == .float_lit) { // t.0.1：词法把 0.1 认成了浮点数
                        self.error_at(self.cur_span(), "write '(t.0).1' for an element of an element");
                        _ = self.advance();
                        continue;
                    } else {
                        name = self.expect_ident(&ns);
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
                    if (self.in_type or !self.passes_up()) return e;
                    var fix = self.written(
                        from.to(self.cur_span()), fmt.alloc_print(self.a, $"try {self.src[from.begin..from.end]}")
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
                    const name = self.expect_ident(&ns);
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
                        _ = self.expect(.r_bracket);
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
                    if (flags & no_init != 0 and !(flags & array_init != 0 and e.data == .array_type)) return e;
                    const is_call = e.data == .call;
                    if (!(e.data == .ident or e.data == .self_type or e.data == .field or e.data == .array_type)
                            and !is_vector_type(e)
                            and !(is_call and self.init_brace_ahead()))
                        return e;
                    if (!is_call
                            and !self.init_brace_ahead()
                            and !self.foreign_field(1)
                            and !(self.peek(1) != .r_brace and self.looks_like_positional_init()))
                        return e;
                    _ = self.advance();
                    const its = self.init_items();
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

    // if、while 和 switch 的条件统一用圆括号，缺失时给一次完整的修复。
    // if let Some(v) = f() { … }（Rust）、if let v = f() { … }（Swift）、if (const v = f()) { … }（C++）——现在在条件的开头。
    // 是的话报一条（认得出形状的带改法，换成 (f()) |v|），这条语句算坏的
    fn declares_in_condition(self: *Parser) bool {
        const paren = self.cur() == .l_paren;
        var i = self.pos;
        if (paren) i += 1;
        const k = self.t[i].kind;
        const word = k == .identifier and (self.text(i) == "let" or self.text(i) == "auto");
        if (k != .kw_const and k != .kw_var and !word) return false;
        // 形状：关键字 (Some ( NAME ) | NAME) = 值，后面是 {（没括号的）或配对的 )
        var fix: ?Fix = null;
        var j = i + 1;
        var name: []const u8 = "";
        if (self.t[j].kind == .identifier and self.t[j + 1].kind == .eq) {
            name = self.text(j);
            j += 2;
        } else if (self.t[j].kind == .identifier
                and self.t[j + 1].kind == .l_paren
                and self.t[j + 2].kind == .identifier
                and self.t[j + 3].kind == .r_paren
                and self.t[j + 4].kind == .eq) {
            name = self.text(j + 2);
            j += 5;
        }
        if (name.len != 0) {
            var end = j;
            var depth: i32 = 0;
            while (self.t[end].kind != .eof) : (end += 1) {
                const e = self.t[end].kind;
                if (depth == 0 and (e == .l_brace or e == .r_paren or e == .semicolon)) break;
                depth += bracket_delta(e);
            }
            const closes = if (paren) self.t[end].kind == .r_paren else self.t[end].kind == .l_brace;
            if (closes and end > j) {
                const value = self.src[self.t[j].begin..self.t[end - 1].end];
                const last = if (paren) end else end - 1;
                fix = self.written(
                    self.cur_span().to(self.span_of(last)), fmt.alloc_print(self.a, $"({value}) |{name}|")
                );
            }
        }
        self.error_with(
            self.span_of(i),
            "a condition can't declare a name: taking the value out of an optional is 'if (f()) |v| { … }' ('while (it.next()) |v| { … }')",
            fix
        );
        return true;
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
        if (self.declares_in_condition()) return self.make(self.cur_span(), .error_node);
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
            const text = fmt.alloc_print(self.diags.a, $"({self.src[span.begin..span.end]})");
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

    fn if_expr(self: *Parser) *Node {
        const start = self.pos;
        _ = self.advance(); // if
        var cond = self.condition();
        const cap = self.cond_binding(&cond);
        if (self.is_ident("then")) { // if c then a else b：去掉 then（连它后面的空白）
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
        var otherwise: ?*Node = null;
        var else_cap: ?*Capture = null;
        if (self.accept(.kw_else)) {
            if (self.starts_capture()) else_cap = self.capture();
            otherwise = if (self.cur() == .kw_if) self.if_expr() else self.if_branch();
        } else if (self.peek(1) == .l_paren
                and (self.is_ident("elif") or self.is_ident("elsif") or self.is_ident("elseif"))) {
            // 别的语言的 elif：说这里怎么写，照 else if 接着解析
            self.remark(
                self.cur_span(),
                fmt.alloc_print(self.a, $"'{self.cur_text()}' is written 'else if' here"),
                self.written(self.cur_span(), "else if")
            );
            otherwise = self.if_expr();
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
                start, "'while … else' isn't part of basalt: use a function and return the result after the loop"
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
        const left = self.cur() == .l_paren;
        _ = self.advance();
        const lo: ?*Node = if (self.cur() == .dot2 or self.cur() == .dot2_eq) null else self.expr(0);
        if (self.cur() == .dot2_eq) {
            self.error_at(
                self.cur_span(),
                "write '..': the closing bracket says whether the end counts, '[lo..hi]' takes it and '[lo..hi)' leaves it out"
            );
            _ = self.advance();
        } else {
            _ = self.expect(.dot2);
        }
        const hi: ?*Node = if (self.cur() == .r_paren or self.cur() == .r_bracket) null else self.expr(0);
        const right = self.accept(.r_bracket);
        if (!right) _ = self.expect(.r_paren);
        if (lo == null and hi == null) self.error_at(self.since(start), "an interval needs at least one endpoint");
        if ((lo == null and !left) or (hi == null and right))
            self.error_at(self.since(start), "an unbounded endpoint must be open");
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
        if (self.interval_ahead()) return self.interval(false);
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
        const hi_text = if (hi != null) self.src[self.t[to].begin..whole.end] else "";
        const close = if (inclusive) "]" else ")";
        self.remark(
            dots, "write the range with brackets: '[lo..hi)' leaves hi out, '[lo..hi]' takes it, '[lo..)' has no end",
            self.written(
                whole, fmt.alloc_print(self.a, $"[{self.src[whole.begin..dots.begin].trim()}..{hi_text}{close}")
            )
        );
        return self.make(whole, .{ .range = .{ .lo, .hi, .open_left = false, .inclusive } });
    }

    // switch 的分支项包括常量、.名字、区间和元组模式。区间写在 in 后面（in [1..5] =>，同成员测试；用户 2026-12-17 定）
    fn prong_item(self: *Parser) *Node {
        if (self.is_ident("in") or self.cur() == .u_in) {
            if (self.cur() == .u_in) _ = self.advance() else self.keyword();
            if (self.interval_ahead()) return self.interval(true);
            self.error_at(
                self.cur_span(), "'in' in a switch prong takes an interval: 'in [lo..hi]', 'in [lo..hi)', 'in (..hi)'"
            );
        } else if (self.interval_ahead()) {
            self.error_at(self.cur_span(), "write 'in' before an interval in a switch prong: 'in [lo..hi] =>'");
            return self.interval(true);
        }
        const is = self.pos;
        if (self.cur() == .dot_brace) {
            _ = self.advance();
            var elems = List(InitItem).init(self.a);
            while (self.cur() != .r_brace and self.cur() != .eof) {
                elems.push(.{ .value = self.prong_item() });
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
        const lo_text = self.src[item.span.begin..item.span.end];
        const close = if (k == .dot2) ")" else "]";
        const text = fmt.alloc_print(self.a, $"in [{lo_text}..{self.src[hi.span.begin..hi.span.end]}{close}");
        self.remark(
            at, if (k == .dot2) "a range in a switch prong is 'in [lo..hi)', or 'in [lo..hi]' to take hi too"
                else "write a closed interval as 'in [lo..hi]'",
            .{
                .title = fmt.alloc_print(self.a, $"write '{text}'"),
                .begin = item.span.begin,
                .end = hi.span.end,
                .text
            }
        );
        return self.make(self.since(is), .{
            .switch_range = .{ .lo = item, .hi, .open_left = false, .inclusive = k != .dot2 }
        });
    }
    // C 式的数数：for (var i = lo; i < hi; i += 1)，现在在 ( 上。认得出就给各段的记号下标；别的样子（两个变量、倒着数、步长不是 1）是 null
    fn counting_for(self: *const Parser) ?CountingFor {
        const open = self.pos;
        var semis = [_]usize{ 0, 0 };
        var found: usize = 0;
        var close: usize = 0;
        var depth: i32 = 0;
        var i = open;
        while (i < self.t.len and self.t[i].kind != .eof) {
            const k = self.t[i].kind;
            if (k == .l_brace or k == .r_brace) return null;
            depth += bracket_delta(k);
            if (depth == 0) {
                close = i;
                break;
            }
            if (depth == 1 and k == .semicolon) {
                if (found == 2) return null;
                semis[found] = i;
                found += 1;
            }
            i += 1;
        }
        if (close == 0 or found != 2) return null;
        // 头一段：[var / let / int] 名字 [: 类型] = lo
        var eq = open + 1;
        while (eq < semis[0] and self.t[eq].kind != .eq) eq += 1;
        if (eq + 1 >= semis[0]) return null;
        var name = eq - 1;
        var j = open + 1;
        while (j < eq) {
            if (self.t[j].kind == .colon) {
                name = j - 1;
                break;
            }
            j += 1;
        }
        if (name <= open or self.t[name].kind != .identifier or name - open > 3) return null;
        // 第二段：名字 < hi 或者 名字 <= hi
        const cond = semis[0] + 1;
        if (cond + 2 >= semis[1] or !self.same_name(cond, name)) return null;
        const cmp = self.t[cond + 1].kind;
        if (cmp != .lt and cmp != .lt_eq) return null;
        // 第三段：i++、++i、i += 1、i = i + 1
        const step = semis[1] + 1;
        const stepped = switch (close - step) {
            2 => (self.same_name(step, name) and self.t[step + 1].kind == .plus_plus)
                or (self.t[step].kind == .plus_plus and self.same_name(step + 1, name)),
            3 => self.same_name(step, name) and self.t[step + 1].kind == .plus_eq and self.is_one(step + 2),
            5 => self.same_name(step, name)
                and self.t[step + 1].kind == .eq
                and self.same_name(step + 2, name)
                and self.t[step + 3].kind == .plus
                and self.is_one(step + 4),
            else => false,
        };
        if (!stepped) return null;
        var steady = true;
        var h = cond + 2;
        while (h < semis[1]) {
            const k = self.t[h].kind;
            if (k != .identifier and k != .int_lit and k != .dot) steady = false;
            h += 1;
        }
        return .{
            .name,
            .lo = eq + 1,
            .lo_end = semis[0],
            .hi = cond + 2,
            .hi_end = semis[1],
            .close,
            .inclusive = cmp == .lt_eq,
            .steady
        };
    }

    // Zig 的 for (xs, 0..) |x, i|，现在在 ( 上：各个序列、后面的 | 在哪。序列和名字个数对不上的是 null
    fn zig_for(self: *Parser) ?ZigFor {
        @allow(.deinit) // 从 self.a（区）分配
        var items = List(TokenRange).init(self.a);
        var depth: i32 = 0;
        var from = self.pos + 1;
        var i = self.pos;
        while (self.t[i].kind != .eof) : (i += 1) {
            const k = self.t[i].kind;
            if (k == .semicolon) return null;
            depth += bracket_delta(k);
            if (depth == 0 or (depth == 1 and k == .comma)) {
                if (i > from) items.push(.{ .from, .to = i });
                from = i + 1;
            }
            if (depth == 0) break;
        }
        const bar = i + 1;
        if (items.items.len == 0 or bar >= self.t.len or self.t[bar].kind != .pipe) return null;
        var names: usize = 1;
        var end = bar + 1;
        while (self.t[end].kind in .{ .identifier, .star, .comma }) : (end += 1) {
            if (self.t[end].kind == .comma) names += 1;
        }
        if (self.t[end].kind != .pipe or end == bar + 1 or names != items.items.len) return null;
        return .{ .items = items.items, .bar, .end };
    }

    // for (xs, 0..n) |x, i| 改成 x, i in xs, [0..n)
    fn zig_for_text(self: *const Parser, z: ZigFor) []const u8 {
        @allow(.deinit) // 同上
        var out = List(u8).init(self.a);
        out.append_slice(self.src[self.t[z.bar].end..self.t[z.end].begin].trim());
        out.append_slice(" in ");
        for x, n in z.items, [0..) {
            if (n != 0) out.append_slice(", ");
            const text = self.src[self.t[x.from].begin..self.t[x.to - 1].end];
            var depth: i32 = 0;
            var dots: usize = 0;
            for i in [x.from..x.to) {
                depth += bracket_delta(self.t[i].kind);
                if (depth == 0 and self.t[i].kind == .dot2) dots = i;
            }
            if (dots == 0) { out.append_slice(text); continue; }
            const hi = if (dots + 1 < x.to) self.src[self.t[dots + 1].begin..self.t[x.to - 1].end] else "";
            out.append_slice(fmt.alloc_print(
                self.a, $"[{self.src[self.t[x.from].begin..self.t[dots].begin].trim()}..{hi})"
            ));
        }
        return out.items;
    }

    fn is_one(self: *const Parser, at: usize) bool {
        return self.t[at].kind == .int_lit and self.text(at) == "1";
    }

    fn same_name(self: *const Parser, at: usize, name: usize) bool {
        return self.t[at].kind == .identifier and self.text(at) == self.text(name);
    }

    fn for_loop(self: *Parser, start: usize, label: []const u8) *Node {
        _ = self.advance(); // for
        var caps = List(Capture).init(self.a);
        var operands = List(*Node).init(self.a);
        var comptime_source = false;
        if (self.cur() == .l_paren) {
            if (self.items_for()) |it| { // for (x in xs)、for (const x of xs)、for (auto x : xs)
                const whole = self.cur_span().to(self.span_of(it.close));
                const items = self.src[self.t[it.sep + 1].begin..self.t[it.close - 1].end];
                self.remark(
                    whole, "a loop over items is written 'for item in items { … }' (no parentheses)",
                    self.written(whole, fmt.alloc_print(self.a, $"{self.text(it.name)} in {items}"))
                );
                caps.push(.{ .name = self.text(it.name), .span = self.span_of(it.name) });
                self.pos = it.sep + 1;
                operands.push(self.loop_range(0));
                self.pos = it.close + 1;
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
                return self.reject_block(
                    start,
                    if (counted) "the index comes from a second sequence, side by side with the items: 'for x, i in xs, [0..) { … }'"
                    else "a loop takes one name per sequence, not a pair: a map gives one item holding both, 'for e in m { … e.key … e.value … }'; an index comes from a second sequence, 'for x, i in xs, [0..) { … }'"
                );
            }
            if (self.zig_for()) |z| {
                const old = self.silenced;
                self.silenced = true; // 里面的 0..n 一起改掉了，不另报
                for x in z.items {
                    self.pos = x.from;
                    operands.push(self.loop_range(0));
                }
                self.silenced = old;
                self.pos = z.bar + 1;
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
                    self.written(whole, self.zig_for_text(z))
                );
                return self.for_body(start, label, caps.to_owned_slice(), operands.to_owned_slice(), false);
            }
            const c = self.counting_for()
                ?? return self.reject_block(
                    start,
                    "write 'for item in items { ... }' or 'for i in [lo..hi) { ... }'; a loop that counts another way is a 'while'"
                );
            const whole = self.cur_span().to(self.span_of(c.close));
            const lo_text = self.src[self.span_of(c.lo).begin..self.span_of(c.lo_end - 1).end];
            const hi_text = self.src[self.span_of(c.hi).begin..self.span_of(c.hi_end - 1).end];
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
            self.pos = c.close + 1;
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
            while (true) {
                var cap = Capture{};
                self.capture_item(&cap);
                caps.push(cap);
                if (!self.accept(.comma)) break;
            }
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
            while (true) {
                const item = self.loop_range(no_init | array_init);
                operands.push(item);
                if (!self.accept(.comma)) break;
            }
        }
        return self.for_body(start, label, caps.to_owned_slice(), operands.to_owned_slice(), comptime_source);
    }

    // for x in xs f(x);（C、Zig 里一句的循环体不用花括号）：照一句的块接着解析，改法是加上花括号。后面不像一句话的是 null
    fn bare_body(self: *Parser) ?*Node {
        if (self.silenced or self.cur() in .{ .eof, .semicolon, .r_brace, .r_paren, .fat_arrow, .colon }) return null;
        const from = self.pos;
        const before = self.diags.list.items.len;
        const one = self.stmt() ?? return null;
        if (self.silenced or self.diags.list.items.len != before) return null; // 这句自己有错：先说那个
        const at = self.since(from);
        const text = self.src[at.begin..at.end];
        self.remark(
            .{ .begin = at.begin, .end = self.t[from].end }, "the body of a 'for' is in braces: 'for x in xs { … }'",
            .{ .title = "put braces around it", .begin = at.begin, .end = at.end,
                .text = fmt.alloc_print(self.a, $"{{ {text} }}") }
        );
        const stmts = mem.dupe(self.a, *Node, &.{one});
        return self.make(at, .{ .block = .{ .stmts } });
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
                start, "'for … else' isn't part of basalt: use a function and return the result after the loop"
            );
        }
        const f = mem.create(self.a, For);
        f.* = .{ .operands, .captures, .body, .label, .comptime_source };
        return self.make(self.since(start), .{ .for_loop = f });
    }

    // 带括号的逐项循环（现在在 ( 上）：for (x in xs)、for (const x of xs)、for (auto x : xs)、for (T x : xs)。
    // 认得出给名字、分隔（in / of / :）、右括号的记号下标
    fn items_for(self: *const Parser) ?ItemsFor {
        var depth: i32 = 0;
        var sep: usize = 0;
        var i = self.pos;
        while (i < self.t.len and self.t[i].kind != .eof) {
            const k = self.t[i].kind;
            if (k == .semicolon or k == .l_brace or k == .r_brace) return null;
            depth += bracket_delta(k);
            if (depth == 0) break;
            const word = k == .identifier and (self.text(i) == "in" or self.text(i) == "of");
            if (depth == 1 and sep == 0 and i > self.pos and (word or k == .colon)) sep = i;
            i += 1;
        }
        const name = sep -| 1;
        if (sep == 0 or i >= self.t.len or sep + 1 >= i or name <= self.pos or self.t[name].kind != .identifier)
            return null;
        if (name - self.pos > 3) return null; // 名字前面最多两个词（const、类型）
        return .{ .name, .sep, .close = i };
    }

    fn istring(self: *Parser) *Node {
        const start = self.pos;
        _ = self.advance(); // $"
        var parts = List(IStringPart).init(self.a);
        while (self.cur() != .istring_end and self.cur() != .eof) {
            if (self.cur() == .istring_text) {
                parts.push(.{ .span = self.cur_span(), .text = unescape(self.a, self.cur_text(), true) });
                _ = self.advance();
            } else if (self.accept(.hole_begin)) {
                const s = self.pos;
                var p = IStringPart{ .expr = self.expr(0) };
                if (self.cur() == .format_spec) {
                    p.spec = self.cur_text();
                    _ = self.advance();
                }
                p.span = self.since(s);
                _ = self.expect(.hole_end);
                parts.push(p);
            } else {
                _ = self.error_expected("text or '{' in the interpolated string");
                break;
            }
        }
        _ = self.accept(.istring_end);
        return self.make(self.since(start), .{ .istring = parts.to_owned_slice() });
    }

    fn primary(self: *Parser, flags: u32) *Node {
        const start = self.pos;
        const s = self.cur_span();
        switch (self.cur()) {
            .identifier => {
                if (self.is_ident("foreach") and (self.peek(1) == .l_paren or self.peek(1) == .identifier)) {
                    self.remark(
                        self.cur_span(), "'foreach' is written 'for' here", self.written(self.cur_span(), "for")
                    );
                    return self.for_loop(start, "");
                }
                if (self.is_ident("do") and self.peek(1) == .l_brace) {
                    self.error_at(
                        self.cur_span(), "there's no 'do … while' here: write 'while (true) { …; if (!cond) break; }'"
                    );
                    _ = self.advance();
                    self.skip_group(); // { … }
                    if (self.accept(.kw_while)) self.skip_group(); // while (…)
                    self.mend();
                    return self.make(self.since(start), .{ .block = .{ .stmts = &.{} } });
                }
                if (self.is_ident("unsafe") and self.peek(1) == .l_brace) { // Rust、C#：这里没有这一层，里面的照常解析
                    const open = self.span_of(self.pos + 1);
                    self.remark(
                        s, "there's no 'unsafe' block here: the code is written as it is",
                        .{ .title = "remove 'unsafe'", .begin = s.begin, .end = open.begin, .text = "" }
                    );
                    _ = self.advance();
                    return self.block();
                }
                if (self.is_ident("class") and self.peek(1) == .l_brace) { // const P = class { … }
                    self.remark(
                        s,
                        "there's no 'class' here: a type with fields is a 'struct' (its functions go inside the braces too)",
                        self.written(s, "struct")
                    );
                    self.t[self.pos].kind = .kw_struct;
                    return self.primary(flags);
                }
                if ((self.is_ident("func") or self.is_ident("function")) and self.peek(1) == .l_paren) {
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
                    return self.unsupported(
                        start, "'inline for' isn't part of basalt: iterate over the reflection result directly"
                    );
                if (self.is_ident("match") and self.match_ahead()) { // 值没套括号的由 switch 的条件说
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
                return self.make(s, .{ .string_lit = unescape(self.a, raw[1..^1], false) });
            },
            .ml_string_line => {
                var value = List(u8).init(self.a);
                var first = true;
                while (self.cur() == .ml_string_line) {
                    if (!first) value.push('\n');
                    value.append_slice(self.cur_text()[2..]);
                    first = false;
                    _ = self.advance();
                }
                return self.make(self.since(start), .{ .string_lit = value.to_owned_slice() });
            },
            .istring_begin => return self.istring(),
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
                _ = self.advance();
                const e = self.expr(0);
                if (self.cur() == .comma)
                    self.error_at(self.cur_span(), "a tuple is written '.{ a, b }' here (parentheses only group)");
                _ = self.expect(.r_paren);
                return e;
            },
            .dot_brace => {
                _ = self.advance();
                const its = self.init_items();
                return self.make(self.since(start), .{ .anon_init = its });
            },
            .dot => {
                _ = self.advance();
                var ns: Span = .{};
                const name = self.expect_ident(&ns);
                if (name.len != 0) self.members.push(self.a, ns);
                return self.make(self.since(start), .{ .enum_lit = name });
            },
            .annotation => {
                if (self.from_zig(start)) |n| return n;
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
            .kw_struct => return self.container_type(.struct_, false),
            .kw_enum => return self.container_type(.enum_, false),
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
                return self.lone_error(start);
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
            .kw_if => return self.if_expr(),
            .kw_while => return self.while_loop(start, ""),
            .kw_for => return self.for_loop(start, ""),
            .l_brace => {
                if (self.braces_as_value()) {
                    // {"a": 1}：没有这样的字面量
                    if (self.peek(1) == .string_lit and self.peek(2) == .colon)
                        return self.reject_block(
                            start,
                            "there's no map literal here: a struct value is '.{ .name = value }'; keys known only at run time go in a HashMap ('m.put(a, key, value)')"
                        );
                    // {1, 2, 3}、{ .x = 1 }（C 的初始化）、{ x: 1 }（JS）：报一条、带改法，照 .{ … } 接着解析（x: 1 在里面另说）
                    const fields = self.peek(1) == .dot or (self.peek(1) == .identifier and self.peek(2) == .colon);
                    self.remark(
                        self.cur_span(),
                        if (fields) "a struct value in braces is written with a dot in front: '.{ .x = 1 }'"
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
                    "standalone blocks are not supported; move the statements into the enclosing body or a function"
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
                        "'break' cannot carry a value; assign before leaving the loop or use 'return' in a function"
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
                _ = self.error_expected("a method, 'use' or 'const' in the interface");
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

    // 现在在名字上：是别的语言的字段（int x;、x i32,）——两个名字连着，后面是 ; , } =
    fn foreign_member(self: *const Parser) bool {
        const after = self.peek(2);
        return self.peek(1) == .identifier
            and (after == .semicolon or after == .comma or after == .r_brace or after == .eq);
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
        if (packed and self.cur() != .l_paren)
            self.error_at(self.cur_span(), "a packed struct names its backing integer: 'packed struct(u8)'");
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
        _ = self.inheritance(self.pos);
        const opened = self.expect(.l_brace);
        if (opened and kind == .struct_ and !packed and self.types_only()) { // struct { i32, bool }（Zig、Rust 的 struct P(i32, bool)）
            const from = self.cur_span().begin;
            const its = self.init_items();
            const inner = self.src[from..self.span_of(self.pos - 1).begin].trim_end(); // init_items 连 } 一起吃掉了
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
            self.foreign_modifiers(true);
            const is_pub = self.accept(.kw_pub);
            self.foreign_modifiers(true);
            const k = self.cur();
            if (k == .kw_fn or k == .kw_export or k == .kw_extern) {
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
            } else if (k == .identifier and (self.peek(1) == .colon or kind != .struct_ or self.foreign_member())) {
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
                    if (self.accept(.colon)) f.ty = self.declared_type();
                }
                var fat = List(Attr).init(self.a);
                fat.append_slice(at);
                if (self.cur() == .annotation) fat.append_slice(self.attrs()); // 字段的属性写在类型后面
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

    // switch (x) { 值, in [a..b] => |捕获| where (守卫) 体, else => 体 }
    fn c_prong_ahead(self: *const Parser) bool {
        if (self.is_ident("default")) return self.peek(1) == .colon;
        return self.is_ident("case")
            and self.peek(1) != .fat_arrow
            and self.peek(1) != .comma
            and self.peek(1) != .colon;
    }

    // 第 i 个记号所在那一行开头的空白
    fn indent_at(self: *const Parser, i: usize) []const u8 {
        var from = self.t[i].begin as usize;
        while (from > 0 and self.src[from - 1] != '\n') from -= 1;
        var to = from;
        while (to < self.src.len and (self.src[to] == ' ' or self.src[to] == '\t')) to += 1;
        return self.src[from..to];
    }

    // 接下来是这里的写法的分支头（值, 值 => 、else =>）：这一层里先碰到 =>，前面没有 ; = { }
    fn prong_ahead(self: *const Parser) bool {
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

    // C 的分支：case 值: 语句… break;（几个 case 叠着是几个值共用一个分支；default: 是 else）。报一条、整个分支带一处改法，
    // 照这里的分支接着解析。体是表达式后面跟逗号的（default: x = 3,）也认
    fn c_prong(self: *Parser, ps: usize) Prong {
        var pr = Prong{};
        const errors = self.diags.list.items.len;
        var items = List(*Node).init(self.a);
        var head: []const u8 = ""; // 改法里的分支头
        var only_default = true;
        while (self.c_prong_ahead()) {
            if (self.is_ident("default")) {
                pr.is_else = true;
                _ = self.advance();
            } else {
                only_default = false;
                _ = self.advance();
                const from = self.pos;
                while (true) {
                    items.push(self.prong_item());
                    if (!self.accept(.comma)) break;
                }
                if (self.pos > from) {
                    const values = self.src[self.t[from].begin..self.t[self.pos - 1].end];
                    head = if (head.len == 0) values else fmt.alloc_print(self.a, $"{head}, {values}");
                }
            }
            if (!self.expect(.colon)) return pr;
        }
        if (!pr.is_else) pr.items = items.to_owned_slice();
        var stmts = List(*Node).init(self.a);
        const body_from = self.pos;
        var body_end = self.pos; // 最后一条留下的语句之后（末尾的 break; 不算）
        while (self.cur() != .r_brace and self.cur() != .eof and !self.c_prong_ahead() and !self.prong_ahead()) {
            if (self.cur() == .kw_break and self.peek(1) == .semicolon) {
                _ = self.advance();
                _ = self.advance();
                continue;
            }
            const before = self.pos;
            switch (self.cur()) {
                .kw_const, .kw_var, .kw_defer, .kw_errdefer, .kw_while, .kw_for => {
                    if (self.stmt()) |s| stmts.push(s);
                },
                else => {
                    stmts.push(self.branch());
                    _ = self.accept(.semicolon);
                },
            }
            if (self.silenced) return pr;
            if (self.pos == before) _ = self.advance();
            body_end = self.pos;
            if (self.accept(.comma)) break;
        }
        pr.body = if (stmts.items.len == 1) stmts.items[0]
            else self.make(self.since(body_from), .{ .block = .{ .stmts = stmts.to_owned_slice() } });
        pr.span = self.since(ps);
        // 改法：值, 值 => 语句,（几条语句的套上 { }）
        var last = body_end;
        while (last > body_from and (self.t[last - 1].kind == .semicolon or self.t[last - 1].kind == .comma)) last -= 1;
        const one = stmts.items.len == 1;
        const body = if (last == body_from) "{}"
            else if (one) self.src[self.t[body_from].begin..self.t[last - 1].end]
            else fmt.alloc_print(
                self.a,
                $"{{\n{self.indent_at(ps)}    {self.src[self.t[body_from].begin..self.t[body_end - 1].end]}\n{self.indent_at(ps)}}}"
            );
        const whole = self.span_of(ps).to(self.span_of(self.pos - 1));
        const fix: ?Fix = if (self.diags.list.items.len != errors) null
            else self.written(whole, fmt.alloc_print(self.a, $"{if (pr.is_else) "else" else head} => {body},"));
        self.remark(
            self.span_of(ps),
            if (only_default) "the prong for everything else is 'else => …' here"
            else "a switch prong is 'VALUE => …' (no 'case', several values with commas); the one for everything else is 'else => …'",
            fix
        );
        return pr;
    }

    // Rust / Swift 的 .circle(r) =>：这里取里面的值写在箭头后面，.circle => |r|。报一条、带改法，照这里的写法接着解析
    fn payload_pattern(self: *Parser, pr: *Prong) void {
        if (pr.items.len != 1 or self.cur() != .fat_arrow or pr.items[0].data != .call) return;
        const call = pr.items[0].data.call;
        if (call.callee.data != .enum_lit or call.args.len != 1 or call.args[0].data != .ident) return;
        const variant = call.callee.data.enum_lit;
        const inner = call.args[0];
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
        const operand = self.condition();
        const opened = self.expect(.l_brace);
        var prongs = List(Prong).init(self.a);
        const outer = self.stmt_from;
        defer self.stmt_from = outer;
        while (opened and self.cur() != .r_brace and self.cur() != .eof) {
            const ps = self.pos;
            self.stmt_from = ps; // 一个分支里的语法错只算这个分支是坏的
            var pr = Prong{};
            if (self.c_prong_ahead()) { // C 的 case 值: … break; 和 default:
                pr = self.c_prong(ps);
                prongs.push(pr);
                if (self.silenced) self.recover_item(ps);
                continue;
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
                    items.push(self.prong_item());
                    if (self.cur() != .comma or self.peek(1) == .fat_arrow) break;
                    _ = self.advance();
                }
                pr.items = items.to_owned_slice();
                self.payload_pattern(&pr);
            }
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
            if (pr.captures.len == 0 and self.starts_capture() and self.accept(.pipe)) {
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

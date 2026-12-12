//*
语法（第十三批“自举”的 ③ 的第二步）：记号 → 语法树（ast.bsl）。照 C++ 版的 compiler/syntax/parser.cpp 一个函数一个函数改写：
递归下降，表达式按优先级爬升；出错时报 P001、跳到这条语句 / 这个声明的结尾接着分析；别的语言里有、basalt 里没有的写法
认出来、出 Unsupported 节点（语义层报 S005）。报错的编号、说法、改法和 C++ 版一样，包里的测试把仓库里每个 .bsl 两边都分析一遍、
语法树和诊断的转储逐行比到全一样（C 接口的 bs_parse 给 C++ 版的）。

树和字符串都从给的分配器分配（用 Arena，整块扔）；分配失败直接停（编译器的前端没有能接着做的办法）。

    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var diags = lexer.Diags{ .a = a };
    defer diags.deinit();
    const m = parser.parse(arena.allocator(), text, &diags);
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import .lexer.{Tok, Token, Diags, Fix, tok_text};
import .ast.{
    Span, Node, Data, Module, Attr, IStringPart, InitItem, PatField, Capture, LambdaParam, Prong, OrderKey, QueryClause, Query,
    FieldDecl, Param, WhereItem, NameSpan, VarDecl, FnDecl, TestDecl, Import, While, For, ContainerKind, Into,
};
import .lexer;
import .ast;

fn oom() noreturn {
    #panic("out of memory");
}

// 表达式的位置：类型的位置后面的 { 不是 T{ … }（fn f() Vec2 { 的函数体）；后面的 { 不是尾随块
const no_init: u32 = 1;
const no_trailing: u32 = 2;

fn hex_digit(d: u8) u32 {
    // 词法查过是十六进制；写错的照 C++ 一样按无符号回绕算
    return if (d <= '9') (d as u32) -% ('0' as u32) else ((d | 0x20) as u32) -% ('a' as u32) +% 10;
}

// 一个码点写成 UTF-8；不是合法的码点（代理、超过 0x10FFFF）什么都不写（同 LLVM 的 ConvertCodePointToUTF8）
fn put_utf8(a: mem.Allocator, out: *List(u8), cp: u32) void {
    if (cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff)) return;
    if (cp < 0x80) {
        out.push(a, #trunc(u8, cp)) catch oom();
    } else if (cp < 0x800) {
        out.push(a, #trunc(u8, 0xc0 | (cp >> 6))) catch oom();
        out.push(a, #trunc(u8, 0x80 | (cp & 0x3f))) catch oom();
    } else if (cp < 0x10000) {
        out.push(a, #trunc(u8, 0xe0 | (cp >> 12))) catch oom();
        out.push(a, #trunc(u8, 0x80 | ((cp >> 6) & 0x3f))) catch oom();
        out.push(a, #trunc(u8, 0x80 | (cp & 0x3f))) catch oom();
    } else {
        out.push(a, #trunc(u8, 0xf0 | (cp >> 18))) catch oom();
        out.push(a, #trunc(u8, 0x80 | ((cp >> 12) & 0x3f))) catch oom();
        out.push(a, #trunc(u8, 0x80 | ((cp >> 6) & 0x3f))) catch oom();
        out.push(a, #trunc(u8, 0x80 | (cp & 0x3f))) catch oom();
    }
}

// 字符串字面量、插值字符串的文字：解转义（词法查过转义是对的）；istring 时 {{ }} 变成一个
fn unescape(a: mem.Allocator, raw: []const u8, istring: bool) []u8 {
    var out: List(u8) = .{};
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (istring and (c == '{' or c == '}') and i + 1 < raw.len and raw[i + 1] == c) {
            out.push(a, c) catch oom();
            i += 1;
            continue;
        }
        if (c != '\\' or i + 1 >= raw.len) {
            out.push(a, c) catch oom();
            continue;
        }
        i += 1;
        const e = raw[i];
        switch (e) {
            'n' => out.push(a, '\n') catch oom(),
            'r' => out.push(a, '\r') catch oom(),
            't' => out.push(a, '\t') catch oom(),
            '0' => out.push(a, 0) catch oom(),
            'x' => {
                var v: u32 = 0;
                var k: u32 = 0;
                while (k < 2 and i + 1 < raw.len) : (k += 1) {
                    i += 1;
                    v = v *% 16 +% hex_digit(raw[i]);
                }
                out.push(a, #trunc(u8, v)) catch oom();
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
            else => out.push(a, e) catch oom(), // \\ \' \"
        }
    }
    return out.to_owned_slice(a) catch oom();
}

// 字符字面量的码点：解转义后的第一个码点（坏的 UTF-8 当 U+FFFD，空的是 0）
fn decode_char(a: mem.Allocator, raw: []const u8) u32 {
    const s = unescape(a, raw[1 .. raw.len - 1], false);
    if (s.len == 0) return 0;
    const c = s[0];
    const n: usize = if (c < 0x80) 1 else if (c & 0xe0 == 0xc0) 2 else if (c & 0xf0 == 0xe0) 3 else if (c & 0xf8 == 0xf0) 4 else 0;
    if (n == 0 or n > s.len) return 0xfffd;
    if (n == 1) return c;
    var cp: u32 = (c as u32) & (0xff >> ((n + 1) as u5));
    for (1..n) |i| {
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

fn is_assign_op(k: Tok) bool {
    return switch (k) {
        .eq, .plus_eq, .minus_eq, .star_eq, .slash_eq, .percent_eq, .plus_percent_eq, .minus_percent_eq, .star_percent_eq,
        .plus_pipe_eq, .minus_pipe_eq, .star_pipe_eq, .shl_eq, .shr_eq, .shl_pipe_eq, .amp_eq, .pipe_eq, .caret_eq => true,
        else => false,
    };
}

fn binary_prec(k: Tok) i32 {
    return switch (k) {
        .kw_or => 1,
        .kw_and => 2,
        .eq_eq, .bang_eq, .lt, .gt, .lt_eq, .gt_eq => 3,
        .amp, .caret, .pipe, .kw_orelse, .kw_catch => 4,
        .shl, .shr, .shl_pipe => 5,
        .plus, .minus, .plus_percent, .minus_percent, .plus_pipe, .minus_pipe => 6,
        .star, .slash, .percent, .star_percent, .star_pipe => 7,
        else => 0,
    };
}

// 以块结尾的写法后面不要 ;
fn ends_with_block(n: *const Node) bool {
    return switch (n.data) {
        .block, .while_loop, .for_loop, .switch_expr => true,
        .if_expr => |i| ends_with_block(i.otherwise orelse i.then),
        .unsupported => true, // 跳过的写法自己处理过了结尾
        .call => |c| c.trailing != null, // window("t") { … }
        .try_expr => |v| ends_with_block(v), // try transaction(c) |tx| { … }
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
    silenced: bool = false, // 这条语句已经报过语法错，别再接着报
    keywords: List(Span) = .{},

    fn run(self: *Parser) Module {
        var decls: List(*Node) = .{};
        while (self.cur() != .eof) {
            const before = self.pos;
            if (self.top_decl()) |n| decls.push(self.a, n) catch oom();
            if (self.pos == before) _ = self.advance(); // 保底前进
        }
        return .{
            .decls = decls.to_owned_slice(self.a) catch oom(),
            .keywords = self.keywords.to_owned_slice(self.a) catch oom(),
        };
    }

    // ------------------------------------------------------------ 分配

    fn make(self: *Parser, span: Span, data: Data) *Node {
        const n = mem.create(self.a, Node) catch oom();
        n.* = .{ .span = span, .data = data };
        return n;
    }

    // 上下文关键字（写法是名字，在这个位置上当关键字）：记下位置再跳过
    fn keyword(self: *Parser) void {
        self.keywords.push(self.a, self.cur_span()) catch oom();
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
        return self.src[self.t[i].begin..self.t[i].end];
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
        return .{ .begin = self.t[start].begin, .end = if (self.pos > start) self.t[self.pos - 1].end else self.t[start].end };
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
        const d = if (what.len > 0) self.error_expected(what) else blk: {
            const q = fmt.alloc_print(self.a, $"'{tok_text(k)}'") catch oom();
            break :blk self.error_expected(q);
        };
        // 缺的是语句末尾的 ';'（下一个记号另起一行、是块的 '}' 或文件完了）：改法是补在上一个记号后面
        if (d) |i| {
            if (k == .semicolon and self.pos > 0 and (self.newline_before() or self.cur() == .r_brace or self.cur() == .eof)) {
                const at = self.t[self.pos - 1].end;
                self.diags.list.items[i].fix = Fix{ .title = "add the missing ';'", .begin = at, .end = at, .text = ";" };
            }
        }
        return false;
    }

    fn expect(self: *Parser, k: Tok) bool {
        return self.expect_what(k, "");
    }

    fn report(self: *Parser, s: Span, msg: []u8) void {
        self.diags.add("P001", s.begin, s.end, msg) catch oom();
    }

    // 报“expected …, found …”；记下的诊断的下标（这条语句报过了是 null）
    fn error_expected(self: *Parser, what: []const u8) ?usize {
        if (self.silenced) return null;
        const da = self.diags.a;
        const msg = if (self.cur() == .eof) fmt.alloc_print(da, $"expected {what}, found end of file") catch oom()
            else fmt.alloc_print(da, $"expected {what}, found '{self.cur_text()}'") catch oom();
        self.report(self.cur_span(), msg);
        self.silenced = true;
        return self.diags.list.items.len - 1;
    }

    fn error_at(self: *Parser, s: Span, msg: []const u8) void {
        if (self.silenced) return;
        self.report(s, mem.dupe(self.diags.a, u8, msg) catch oom());
        self.silenced = true;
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
            if (span) |s| s.* = self.cur_span();
            var name = self.cur_text();
            _ = self.advance();
            if (name.len >= 2 and name[0] == '`') name = name[1 .. name.len - 1]; // `error` 这种带反引号的名字
            return name;
        }
        _ = self.error_expected("a name");
        return "";
    }

    // 跳到这一层的 ; 之后（或者这一层的 } 之前）：语句出错以后接着分析下一条
    fn recover_stmt(self: *Parser) void {
        var depth: i32 = 0;
        while (self.cur() != .eof) {
            const k = self.cur();
            if (depth == 0 and k == .semicolon) {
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

    // 顶层：跳到下一个声明的开头
    fn recover_top(self: *Parser) void {
        var depth: i32 = 0;
        while (self.cur() != .eof) {
            const k = self.cur();
            if (depth == 0 and (k == .kw_const or k == .kw_var or k == .kw_fn or k == .kw_pub or k == .kw_import) and self.newline_before()) break;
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
            if (depth == 0 and (k == .semicolon or k == .comma or k == .r_paren or k == .r_bracket or k == .r_brace or k == .hole_end)) break;
            depth += bracket_delta(k);
            _ = self.advance();
            if (depth == 0 and k == .r_brace) break; // 块形式的写法：合上的 } 就是结尾
        }
        return self.make(self.since(start), .{ .unsupported = what });
    }

    // ------------------------------------------------------------ 声明

    fn attrs(self: *Parser) []Attr {
        var out: List(Attr) = .{};
        while (self.cur() == .annotation) {
            var at = Attr{ .name = self.cur_text()[1..], .span = self.cur_span() };
            _ = self.advance();
            if (self.cur() == .l_paren and !self.newline_before()) at.args = self.args();
            out.push(self.a, at) catch oom();
        }
        return out.to_owned_slice(self.a) catch oom();
    }

    // test const / test var / test fn：只在测试构建里有的声明
    fn test_only_ahead(self: *const Parser) bool {
        const k = self.peek(1);
        return self.is_ident("test") and (k == .kw_const or k == .kw_var or k == .kw_fn or k == .kw_pub);
    }

    fn top_decl(self: *Parser) ?*Node {
        const start = self.pos;
        const at = self.attrs();
        if (self.test_only_ahead()) {
            _ = self.advance(); // test
            if (self.cur() == .kw_pub) {
                self.error_at(self.cur_span(), "a 'test' declaration is only for the tests in this file: it can't be 'pub'");
                _ = self.advance();
            }
            const d = if (self.cur() == .kw_fn) self.fn_decl(start, false, at) else self.var_decl(start, false, at, true);
            if (d) |n| {
                switch (n.data) {
                    .var_decl => |v| v.is_test = true,
                    .fn_decl => |f| f.is_test = true,
                    else => {},
                }
            }
            if (self.silenced) self.recover_top();
            return d;
        }
        const is_pub = self.accept(.kw_pub);
        var n: ?*Node = null;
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
            .kw_fn, .kw_export, .kw_inline, .kw_async => n = self.fn_decl(start, is_pub, at),
            .kw_comptime => { // comptime { … }：编译期跑一次的块
                _ = self.advance();
                if (self.cur() != .l_brace) {
                    _ = self.error_expected("'{' after 'comptime' (a 'comptime { … }' block)");
                    self.recover_top();
                    return null;
                }
                const b = self.block("");
                n = self.make(self.since(start), .{ .comptime_expr = b });
            },
            else => {
                if (self.cur() == .identifier and (self.is_ident("test") or self.is_ident("bench") or self.is_ident("fuzz")) and self.peek(1) == .string_lit) {
                    n = self.test_decl(start);
                } else if (self.cur() == .identifier and self.is_ident("auto") and self.peek(1) == .kw_import) { // auto import …;
                    self.keyword();
                    n = self.import_decl(start, is_pub, true);
                } else {
                    _ = self.error_expected("a declaration (const, var, fn, import)");
                    self.recover_top();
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
                    if (at.len > 0) self.error_at(at[0].span, "attributes go on declarations and loops, not on a 'comptime' block");
                },
                else => {},
            }
        }
        if (self.silenced) self.recover_top();
        return n;
    }

    fn test_decl(self: *Parser, start: usize) ?*Node {
        const is_bench = self.is_ident("bench");
        const is_fuzz = self.is_ident("fuzz");
        self.keyword(); // test / bench / fuzz
        const ns = self.pos;
        _ = self.advance();
        const raw = self.text(ns);
        const t = mem.create(self.a, TestDecl) catch oom();
        t.* = .{ .name = unescape(self.a, raw[1 .. raw.len - 1], false), .name_span = self.since(ns), .is_bench = is_bench };
        if (is_fuzz) { // fuzz "名字" |data| { … }
            if (self.cur() != .pipe) {
                _ = self.error_expected("'|data|' after the fuzz block's name");
                self.recover_top();
                return null;
            }
            t.fuzz = self.capture();
            if (self.cur() != .l_brace) {
                _ = self.error_expected("'{' after '|data|'");
                self.recover_top();
                return null;
            }
            t.body = self.block("");
        } else if (self.cur() == .kw_for and !is_bench) {
            const loop = self.for_loop(self.pos, "");
            switch (loop.data) {
                .for_loop => |f| {
                    t.table = loop;
                    t.body = f.body;
                },
                else => return loop, // for … else 这类还不做的写法
            }
        } else if (self.cur() == .l_brace) {
            t.body = self.block("");
        } else {
            _ = self.error_expected(if (is_bench) "'{' after the bench's name" else "'{' or 'for' after the test's name");
            self.recover_top();
            return null;
        }
        return self.make(self.since(start), .{ .test_decl = t });
    }

    fn import_decl(self: *Parser, start: usize, is_pub: bool, is_auto: bool) *Node {
        _ = self.advance(); // import
        const d = mem.create(self.a, Import) catch oom();
        d.* = .{ .path = &.{}, .is_pub = is_pub, .is_auto = is_auto };
        const path_start = self.pos;
        var path: List([]const u8) = .{};
        if (self.accept(.dot)) {
            d.dots = 1; // import .lexer;
        } else if (self.accept(.dot2)) {
            d.dots = 2; // import ..util;
        }
        path.push(self.a, self.expect_ident(null)) catch oom();
        while (true) {
            if (self.accept(.dot_star)) { // import .geo.*;
                d.glob = true;
                break;
            }
            if (self.accept(.dot_brace)) { // import .geo.{Vec2, dot};
                var items: List(NameSpan) = .{};
                while (self.cur() != .r_brace and self.cur() != .eof) {
                    var sp: Span = .{};
                    const name = self.expect_ident(&sp);
                    items.push(self.a, .{ .name = name, .span = sp }) catch oom();
                    if (!self.accept(.comma)) break;
                }
                _ = self.expect(.r_brace);
                d.items = items.to_owned_slice(self.a) catch oom();
                break;
            }
            if (!self.accept(.dot)) break;
            path.push(self.a, self.expect_ident(null)) catch oom();
        }
        d.path = path.to_owned_slice(self.a) catch oom();
        d.path_span = self.since(path_start);
        if (self.accept(.kw_as)) { // import std.core.fmt as f;
            d.alias = self.expect_ident(&d.alias_span);
            if (d.glob or d.items.len > 0) self.error_at(d.alias_span, "'as' renames one module or name; it doesn't go after '.*' or '.{ … }'");
        }
        _ = self.expect(.semicolon);
        return self.make(self.since(start), .{ .import_decl = d });
    }

    fn var_decl(self: *Parser, start: usize, is_pub: bool, at: []Attr, top: bool) ?*Node {
        const is_threadlocal = self.accept(.kw_threadlocal);
        const is_const = self.cur() == .kw_const;
        if (!self.accept(.kw_const) and !self.expect_what(.kw_var, "'const' or 'var'")) return null;
        if (self.cur() == .dot_brace) { // const .{ .x, .y } = p;：解构
            const pat = mem.create(self.a, Capture) catch oom();
            pat.* = .{};
            self.capture_item(pat);
            const d = mem.create(self.a, VarDecl) catch oom();
            d.* = .{ .name = "", .name_span = pat.span, .pattern = pat, .is_const = is_const, .is_pub = is_pub, .attrs = at };
            if (self.accept(.colon)) d.ty = self.type_expr(); // 检查报：类型从值来
            if (self.expect(.eq)) d.value = self.expr(0);
            _ = self.expect(.semicolon);
            return self.make(self.since(start), .{ .var_decl = d });
        }
        var name_span: Span = .{};
        const name = self.expect_ident(&name_span);
        const d = mem.create(self.a, VarDecl) catch oom();
        d.* = .{ .name = name, .name_span = name_span };
        if (top and self.cur() == .l_paren) { // 类型构造器 const List(T: type) = struct { … }
            d.params = self.params(null);
            d.is_ctor = true;
        }
        d.is_const = is_const;
        d.is_pub = is_pub;
        d.is_threadlocal = is_threadlocal;
        d.attrs = at;
        if (self.accept(.colon)) d.ty = self.type_expr();
        if (self.accept(.eq)) d.value = self.expr(0);
        _ = self.expect(.semicolon);
        return self.make(self.since(start), .{ .var_decl = d });
    }

    // (a: T, comptime n: usize, b: T = 1)：函数和类型构造器的参数
    fn params(self: *Parser, variadic: ?*bool) []Param {
        var out: List(Param) = .{};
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
                if (variadic) |v| v.* = true;
                break;
            }
            p.attrs = self.attrs();
            p.name = self.expect_ident(&p.span);
            _ = self.expect(.colon);
            p.ty = self.type_expr();
            if (self.accept(.eq)) p.value = self.expr(0);
            out.push(self.a, p) catch oom();
            if (!self.accept(.comma)) break;
        }
        _ = self.expect(.r_paren);
        return out.to_owned_slice(self.a) catch oom();
    }

    fn fn_decl(self: *Parser, start: usize, is_pub: bool, at: []Attr) ?*Node {
        var is_export = false;
        var is_extern = false;
        var is_inline = false;
        var is_async = false;
        while (true) {
            if (self.accept(.kw_export)) {
                is_export = true;
            } else if (self.accept(.kw_extern)) {
                is_extern = true;
                _ = self.accept(.string_lit); // extern "user32"
            } else if (self.accept(.kw_inline)) {
                is_inline = true;
            } else if (self.accept(.kw_async)) {
                is_async = true;
            } else {
                break;
            }
        }
        if (!self.expect(.kw_fn)) return null;
        var name_span = self.cur_span();
        var name: []const u8 = "";
        // operator+、operator==、operator[]、operator+=；operator() 认出来交给检查报
        if (self.is_ident("operator") and (self.peek(1) != .l_paren or (self.peek(2) == .r_paren and self.peek(3) == .l_paren))) {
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
            name = fmt.alloc_print(self.a, $"operator{op}") catch oom();
            name_span = self.since(s);
        } else {
            name = self.expect_ident(&name_span);
        }
        const f = mem.create(self.a, FnDecl) catch oom();
        f.* = .{ .name = name, .name_span = name_span, .is_pub = is_pub, .is_export = is_export, .is_extern = is_extern, .is_inline = is_inline, .is_async = is_async, .attrs = at };
        var variadic = false;
        f.params = self.params(&variadic);
        if (variadic and is_extern) {
            f.is_variadic = true; // 变参只用来调 C（printf）
        } else if (variadic) {
            f.body = self.unsupported(start, "only an 'extern fn' (a C function) takes '...'; a basalt function takes a slice or a tuple");
        }
        // 返回类型不能省（没有值写 void）：报一条，体照常解析
        if (self.cur() == .l_brace or self.cur() == .semicolon or self.cur() == .fat_arrow) {
            _ = self.error_expected("the return type ('void' if it returns nothing)");
        } else {
            f.ret = self.type_expr();
        }
        if (self.is_ident("where")) { // where T: Shape, W: io.Writer
            self.keyword();
            var items: List(WhereItem) = .{};
            while (true) {
                const s = self.pos;
                var w = WhereItem{};
                w.subject = self.postfix(self.primary(no_init), no_init);
                _ = self.expect(.colon);
                w.iface = self.type_expr();
                w.span = self.since(s);
                items.push(self.a, w) catch oom();
                if (!self.accept(.comma)) break;
            }
            f.where = items.to_owned_slice(self.a) catch oom();
        }
        if (self.accept(.fat_arrow)) {
            f.is_arrow = true;
            f.body = self.expr(0);
            _ = self.expect(.semicolon);
        } else if (self.cur() == .l_brace) {
            f.body = self.block("");
        } else {
            _ = self.expect_what(.semicolon, "a function body or ';'");
        }
        return self.make(self.since(start), .{ .fn_decl = f });
    }

    // ------------------------------------------------------------ 语句

    fn block(self: *Parser, label: []const u8) *Node {
        const start = self.pos;
        _ = self.expect(.l_brace);
        var stmts: List(*Node) = .{};
        while (self.cur() != .r_brace and self.cur() != .eof) {
            const before = self.pos;
            if (self.stmt()) |s| stmts.push(self.a, s) catch oom();
            if (self.silenced) self.recover_stmt();
            if (self.pos == before) _ = self.advance();
        }
        _ = self.expect(.r_brace);
        return self.make(self.since(start), .{ .block = .{ .stmts = stmts.to_owned_slice(self.a) catch oom(), .label = label } });
    }

    fn assign_expr(self: *Parser) *Node {
        const start = self.pos;
        const lhs = self.expr(0);
        if (is_assign_op(self.cur())) {
            const op = self.cur();
            _ = self.advance();
            const rhs = self.expr(0);
            return self.make(self.since(start), .{ .assign = .{ .op = op, .lhs = lhs, .rhs = rhs } });
        }
        return lhs;
    }

    // 语句的体（if / while / for 的分支、defer 的体）：块，或者一条赋值 / 表达式
    fn branch(self: *Parser) *Node {
        return if (self.cur() == .l_brace) self.block("") else self.assign_expr();
    }

    fn stmt(self: *Parser) ?*Node {
        const start = self.pos;
        switch (self.cur()) {
            .kw_const, .kw_var => return self.var_decl(start, false, &.{}, false),
            .kw_defer => {
                _ = self.advance();
                const body = self.branch();
                if (!ends_with_block(body)) _ = self.expect(.semicolon);
                return self.make(self.since(start), .{ .defer_stmt = .{ .body = body } });
            },
            .kw_errdefer => {
                _ = self.advance();
                const cap: ?*Capture = if (self.cur() == .pipe) self.capture() else null;
                const body = self.branch();
                if (!ends_with_block(body)) _ = self.expect(.semicolon);
                return self.make(self.since(start), .{ .defer_stmt = .{ .body = body, .on_error = true, .capture = cap } });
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
                    if (d) |n| {
                        switch (n.data) {
                            .var_decl => |v| v.is_comptime = true,
                            else => {},
                        }
                    }
                    return d;
                }
                if (k1 == .l_brace) { // comptime { … }
                    _ = self.advance();
                    const b = self.block("");
                    return self.make(self.since(start), .{ .comptime_expr = b });
                }
            },
            .annotation => { // 局部变量、循环的属性：@align(64) var buf、@unroll(4) for (…)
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
        const e = self.assign_expr();
        if (!ends_with_block(e)) _ = self.expect(.semicolon);
        return e;
    }

    // ------------------------------------------------------------ 表达式

    fn expr(self: *Parser, flags: u32) *Node {
        return self.binary(1, flags);
    }

    fn binary(self: *Parser, min_prec: i32, flags: u32) *Node {
        const start = self.pos;
        var lhs = self.as_expr(flags);
        if (self.cur() == .bang and !self.newline_before()) { // E!T 当值（类型实参 co.Task(E!T)）
            _ = self.advance();
            const payload = self.type_expr();
            lhs = self.make(self.since(start), .{ .error_union_type = .{ .set = lhs, .payload = payload } });
        }
        while (true) {
            // 以块结尾的后面换了行：下一行是新的语句，不接成二元运算
            if (ends_with_block(lhs) and self.newline_before()) return lhs;
            const k = self.cur();
            if (k == .identifier and self.cur_text() == "in" and min_prec <= 3) {
                // x in xs / x in lo..hi：和比较同一级
                const op_span = self.cur_span();
                _ = self.advance();
                const rs = self.pos;
                var set = self.binary(4, flags);
                if (self.cur() == .dot2 or self.cur() == .dot2_eq) {
                    const inclusive = self.cur() == .dot2_eq;
                    _ = self.advance();
                    const nk = self.cur();
                    const open = nk == .semicolon or nk == .r_paren or nk == .comma or nk == .r_bracket or nk == .r_brace;
                    const hi: ?*Node = if (open) null else self.binary(4, flags); // lo..：检查报要两头
                    set = self.make(self.since(rs), .{ .range = .{ .lo = set, .hi = hi, .inclusive = inclusive } });
                }
                lhs = self.make(self.since(start), .{ .in_expr = .{ .value = lhs, .set = set, .op_span = op_span } });
                if (binary_prec(self.cur()) == 3) self.error_at(self.cur_span(), "comparison operators cannot be chained; use 'and'");
                continue;
            }
            const prec = binary_prec(k);
            if (prec == 0 or prec < min_prec) return lhs;
            if (k == .kw_catch) { // e catch b / e catch |err| b
                const op_span = self.cur_span();
                _ = self.advance();
                const cap: ?*Capture = if (self.cur() == .pipe) self.capture() else null;
                const rhs = self.binary(prec + 1, flags);
                lhs = self.make(self.since(start), .{ .catch_expr = .{ .lhs = lhs, .rhs = rhs, .capture = cap, .op_span = op_span } });
                continue;
            }
            const op_span = self.cur_span();
            _ = self.advance();
            const rhs = self.binary(prec + 1, flags);
            lhs = self.make(self.since(start), .{ .binary = .{ .op = k, .op_span = op_span, .lhs = lhs, .rhs = rhs } });
            if (prec == 3 and binary_prec(self.cur()) == 3) self.error_at(self.cur_span(), "comparison operators cannot be chained; use 'and'");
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
                const e = self.prefix(flags);
                return self.make(self.since(start), .{ .unary = .{ .op = op, .operand = e } });
            },
            .kw_try => {
                _ = self.advance();
                const e = self.prefix(flags);
                return self.make(self.since(start), .{ .try_expr = e });
            },
            .kw_comptime => { // comptime f(…)：编译期算
                _ = self.advance();
                const e = self.prefix(flags);
                return self.make(self.since(start), .{ .comptime_expr = e });
            },
            .kw_yield => { // yield x
                _ = self.advance();
                const v = self.expr(flags);
                return self.make(self.since(start), .{ .yield_expr = v });
            },
            .kw_await => { // await t
                _ = self.advance();
                const e = self.prefix(flags);
                return self.make(self.since(start), .{ .await_expr = e });
            },
            .star, .question => return self.type_prefix(),
            .l_bracket => return self.postfix(self.type_prefix(), flags), // [3]u8{ … }
            else => return self.postfix(self.primary(flags), flags),
        }
    }

    // 类型：*T、[*]T、[]T、[N]T、?T、!T，或者名字 / 成员路径
    fn type_expr(self: *Parser) *Node {
        if (self.is_ident("Fn") and self.peek(1) == .l_paren) return self.fn_type(true); // Fn(A, B) R
        switch (self.cur()) {
            .star, .l_bracket, .question, .bang, .kw_fn => return self.type_prefix(),
            else => {
                const start = self.pos;
                const t = self.postfix(self.primary(no_init), no_init);
                if (self.cur() == .bang and !self.newline_before()) { // E!T
                    _ = self.advance();
                    const payload = self.type_expr();
                    return self.make(self.since(start), .{ .error_union_type = .{ .set = t, .payload = payload } });
                }
                return t;
            },
        }
    }

    // Fn(A, B) R / fn (A, B) R
    fn fn_type(self: *Parser, closure: bool) *Node {
        const start = self.pos;
        _ = self.advance(); // Fn / fn
        var ps: List(*Node) = .{};
        _ = self.expect(.l_paren);
        while (self.cur() != .r_paren and self.cur() != .eof) {
            ps.push(self.a, self.type_expr()) catch oom();
            if (!self.accept(.comma)) break;
        }
        _ = self.expect(.r_paren);
        const ptypes = ps.to_owned_slice(self.a) catch oom();
        const ret = self.type_expr();
        return self.make(self.since(start), .{ .fn_type = .{ .params = ptypes, .ret = ret, .closure = closure } });
    }

    // |a, b: i32, .{ .x, .y }| 表达式 / |x| { 语句 } / || …
    fn lambda(self: *Parser) *Node {
        const start = self.pos;
        var ps: List(LambdaParam) = .{};
        if (!self.accept(.pipe2)) {
            _ = self.expect(.pipe);
            while (self.cur() != .pipe and self.cur() != .eof) {
                const c = mem.create(self.a, Capture) catch oom();
                c.* = .{};
                self.capture_item(c);
                var p = LambdaParam{ .pattern = c };
                if (self.accept(.colon)) p.ty = self.type_expr();
                ps.push(self.a, p) catch oom();
                if (!self.accept(.comma)) break;
            }
            _ = self.expect(.pipe);
        }
        const lparams = ps.to_owned_slice(self.a) catch oom();
        const body = if (self.cur() == .l_brace) self.block("") else self.expr(0);
        return self.make(self.since(start), .{ .lambda = .{ .params = lparams, .body = body } });
    }

    fn type_prefix(self: *Parser) *Node {
        const start = self.pos;
        switch (self.cur()) {
            .star => {
                _ = self.advance();
                const is_const = self.accept(.kw_const);
                const elem = self.type_expr();
                return self.make(self.since(start), .{ .ptr_type = .{ .elem = elem, .is_const = is_const, .many = false } });
            },
            .question => {
                _ = self.advance();
                const elem = self.type_expr();
                return self.make(self.since(start), .{ .optional_type = elem });
            },
            .bang => { // !T：任何错误
                _ = self.advance();
                const payload = self.type_expr();
                return self.make(self.since(start), .{ .error_union_type = .{ .set = null, .payload = payload } });
            },
            .kw_fn => return self.fn_type(false), // fn (A) R：只在 *fn 里
            .l_bracket => {
                _ = self.advance();
                if (self.accept(.star)) { // [*]T、[*:0]T
                    const zero_end = self.zero_terminator();
                    _ = self.expect(.r_bracket);
                    const is_const = self.accept(.kw_const);
                    const elem = self.type_expr();
                    return self.make(self.since(start), .{ .ptr_type = .{ .elem = elem, .is_const = is_const, .many = true, .zero_end = zero_end } });
                }
                if (self.cur() == .colon or self.cur() == .r_bracket) { // []T、[:0]T
                    const zero_end = self.zero_terminator();
                    _ = self.expect(.r_bracket);
                    const is_const = self.accept(.kw_const);
                    const elem = self.type_expr();
                    return self.make(self.since(start), .{ .slice_type = .{ .elem = elem, .is_const = is_const, .zero_end = zero_end } });
                }
                const len = self.expr(0);
                _ = self.expect(.r_bracket);
                const elem = self.type_expr();
                return self.make(self.since(start), .{ .array_type = .{ .len = len, .elem = elem } });
            },
            else => return self.primary(no_init),
        }
    }

    // #fn_box(分配器, [x, y] |e| …)：第二个实参前面是捕获的列表
    fn fn_box_call(self: *Parser, start: usize, name: []const u8) *Node {
        _ = self.advance(); // (
        var call_args: List(*Node) = .{};
        var keep: List(NameSpan) = .{};
        var has_keep = false;
        if (self.cur() != .r_paren) call_args.push(self.a, self.expr(0)) catch oom();
        if (self.accept(.comma)) {
            if (self.accept(.l_bracket)) {
                has_keep = true;
                while (self.cur() != .r_bracket and self.cur() != .eof) {
                    var sp: Span = .{};
                    const k = self.expect_ident(&sp);
                    keep.push(self.a, .{ .name = k, .span = sp }) catch oom();
                    if (!self.accept(.comma)) break;
                }
                _ = self.expect(.r_bracket);
            }
            call_args.push(self.a, self.expr(0)) catch oom();
        }
        _ = self.expect(.r_paren);
        const arg_list = call_args.to_owned_slice(self.a) catch oom();
        const keep_list = keep.to_owned_slice(self.a) catch oom();
        return self.make(self.since(start), .{ .builtin_call = .{ .name = name, .args = arg_list, .keep = keep_list, .has_keep = has_keep } });
    }

    fn args(self: *Parser) []*Node {
        var out: List(*Node) = .{};
        _ = self.expect(.l_paren);
        while (self.cur() != .r_paren and self.cur() != .eof) {
            out.push(self.a, self.expr(0)) catch oom();
            if (!self.accept(.comma)) break;
        }
        _ = self.expect(.r_paren);
        return out.to_owned_slice(self.a) catch oom();
    }

    // { .a = 1, .b = 2 } 或者 { 1, 2, 3 }；{ 已经吃掉
    fn init_items(self: *Parser) []InitItem {
        var out: List(InitItem) = .{};
        while (self.cur() != .r_brace and self.cur() != .eof) {
            var it = InitItem{};
            if (self.cur() == .dot and self.peek(1) == .identifier and self.peek(2) == .eq) {
                _ = self.advance();
                it.name = self.expect_ident(&it.name_span);
                _ = self.advance(); // =
            } else if (self.cur() == .dot2) { // ..x：没写的字段照 x 的
                it.name_span = self.cur_span();
                _ = self.advance();
                it.spread = true;
                it.value = self.expr(0);
                out.push(self.a, it) catch oom();
                if (!self.accept(.comma)) break;
                continue;
            }
            it.value = self.expr(0);
            out.push(self.a, it) catch oom();
            if (!self.accept(.comma)) break;
        }
        _ = self.expect(.r_brace);
        return out.to_owned_slice(self.a) catch oom();
    }

    fn init_brace_ahead(self: *const Parser) bool {
        return self.cur() == .l_brace and ((self.peek(1) == .dot and self.peek(2) == .identifier and self.peek(3) == .eq) or self.peek(1) == .r_brace);
    }

    // 调用后面的 |参数| { … } 是尾随块：配对的 | 后面紧跟着 {；否则 | 是按位或
    fn capture_block_ahead(self: *const Parser) bool {
        if (self.cur() == .pipe2) return self.peek(1) == .l_brace;
        var depth: i32 = 0;
        var i: usize = 1;
        while (true) : (i += 1) {
            const k = self.peek(i);
            if (k == .eof or k == .semicolon) return false;
            if (k == .l_paren or k == .l_bracket or k == .l_brace or k == .dot_brace) {
                depth += 1;
            } else if (k == .r_paren or k == .r_bracket or k == .r_brace) {
                depth -= 1;
                if (depth < 0) return false;
            } else if (k == .pipe and depth == 0) {
                return self.peek(i + 1) == .l_brace;
            }
        }
    }

    fn postfix(self: *Parser, first: *Node, flags: u32) *Node {
        var e = first;
        while (true) {
            const start = self.pos;
            const from = e.span;
            switch (self.cur()) {
                .dot => {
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
                    e = self.make(from.to(ns), .{ .field = .{ .base = e, .name = name, .name_span = ns } });
                },
                .dot_star => {
                    _ = self.advance();
                    e = self.make(from.to(self.span_of(start)), .{ .deref = e });
                },
                .dot_question => {
                    _ = self.advance();
                    e = self.make(from.to(self.span_of(start)), .{ .unwrap = e });
                },
                .dot_bang => {
                    _ = self.advance();
                    e = self.make(from.to(self.span_of(start)), .{ .unwrap_error = e });
                },
                .question_dot => {
                    _ = self.advance();
                    var ns = self.cur_span();
                    const name = self.expect_ident(&ns);
                    e = self.make(from.to(ns), .{ .field = .{ .base = e, .name = name, .name_span = ns, .opt = true } });
                },
                .l_bracket => {
                    if (self.newline_before()) return e; // 下一行开头的 [ 不是下标
                    _ = self.advance();
                    const idx = self.expr(0);
                    if (self.cur() == .dot2 or self.cur() == .dot2_eq) {
                        if (self.cur() == .dot2_eq) self.error_at(self.cur_span(), "slices take lo..hi (hi excluded); '..=' is for loops");
                        _ = self.advance();
                        const hi: ?*Node = if (self.cur() != .r_bracket) self.expr(0) else null;
                        _ = self.expect(.r_bracket);
                        e = self.make(from.to(self.span_of(self.pos - 1)), .{ .slice = .{ .base = e, .lo = idx, .hi = hi } });
                    } else {
                        var more: List(*Node) = .{}; // g[x, y]：多个下标（只给 operator[]）
                        while (self.accept(.comma) and self.cur() != .r_bracket) more.push(self.a, self.expr(0)) catch oom();
                        _ = self.expect(.r_bracket);
                        const m = more.to_owned_slice(self.a) catch oom();
                        e = self.make(from.to(self.span_of(self.pos - 1)), .{ .index = .{ .base = e, .index = idx, .more = m } });
                    }
                },
                .l_paren => {
                    if (self.newline_before()) return e;
                    const call_list = self.args();
                    var trailing: ?*Node = null;
                    // 尾随块：调用的 ) 后面同一行的 { … } 或 |参数| { … }；空的 {} 当尾随块
                    const init = self.init_brace_ahead() and self.peek(1) != .r_brace;
                    if (flags & (no_trailing | no_init) == 0 and !self.newline_before() and !init and
                        (self.cur() == .l_brace or ((self.cur() == .pipe or self.cur() == .pipe2) and self.capture_block_ahead())))
                    {
                        const s = self.pos;
                        if (self.cur() == .l_brace) {
                            const body = self.block("");
                            trailing = self.make(self.since(s), .{ .lambda = .{ .body = body } });
                        } else {
                            trailing = self.lambda();
                        }
                    }
                    e = self.make(from.to(self.span_of(self.pos - 1)), .{ .call = .{ .callee = e, .args = call_list, .trailing = trailing } });
                },
                .l_brace => {
                    // T{ … }：只接在名字、Self、成员路径、数组类型、#Vector / #Matrix 后面、同一行；调用后面只接 { .名字 = … }
                    if (flags & no_init != 0 or self.newline_before()) return e;
                    const is_call = e.data == .call;
                    if (!(e.data == .ident or e.data == .self_type or e.data == .field or e.data == .array_type) and !is_vector_type(e) and !(is_call and self.init_brace_ahead())) return e;
                    if (!is_call and !self.init_brace_ahead() and !(self.peek(1) != .r_brace and self.looks_like_positional_init())) return e;
                    _ = self.advance();
                    const its = self.init_items();
                    e = self.make(from.to(self.span_of(self.pos - 1)), .{ .typed_init = .{ .ty = e, .items = its } });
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

    fn if_expr(self: *Parser) *Node {
        const start = self.pos;
        _ = self.advance(); // if
        _ = self.expect(.l_paren);
        const cond = self.expr(0);
        _ = self.expect(.r_paren);
        const cap: ?*Capture = if (self.cur() == .pipe) self.capture() else null;
        const then = self.branch();
        var otherwise: ?*Node = null;
        var else_cap: ?*Capture = null;
        if (self.accept(.kw_else)) {
            if (self.cur() == .pipe) else_cap = self.capture();
            otherwise = if (self.cur() == .kw_if) self.if_expr() else self.branch();
        }
        return self.make(self.since(start), .{ .if_expr = .{ .cond = cond, .then = then, .otherwise = otherwise, .capture = cap, .else_capture = else_cap } });
    }

    fn while_loop(self: *Parser, start: usize, label: []const u8) *Node {
        _ = self.advance(); // while
        _ = self.expect(.l_paren);
        const cond = self.expr(0);
        _ = self.expect(.r_paren);
        const cap: ?*Capture = if (self.cur() == .pipe) self.capture() else null;
        var cont: ?*Node = null;
        if (self.accept(.colon)) {
            _ = self.expect(.l_paren);
            cont = self.assign_expr();
            _ = self.expect(.r_paren);
        }
        const body = self.branch();
        if (self.cur() == .kw_else) {
            return self.unsupported(start, "'while … else' isn't part of basalt: break out of a labeled block with the value ('blk: { while (…) { … break :blk x; } break :blk y; }')");
        }
        const w = mem.create(self.a, While) catch oom();
        w.* = .{ .cond = cond, .cont = cont, .body = body, .label = label, .capture = cap };
        return self.make(self.since(start), .{ .while_loop = w });
    }

    // |x|（if、while、catch、errdefer 的捕获）
    fn capture(self: *Parser) *Capture {
        _ = self.expect(.pipe);
        const c = mem.create(self.a, Capture) catch oom();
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
        var fields: List(PatField) = .{};
        while (self.cur() != .r_brace and self.cur() != .eof) {
            var f = PatField{};
            if (self.accept(.dot)) {
                f.name = self.expect_ident(&f.span);
                if (self.accept(.eq)) {
                    const sub = mem.create(self.a, Capture) catch oom();
                    sub.* = .{};
                    self.capture_item(sub);
                    f.sub = sub;
                }
            } else {
                c.positional = true;
                const sub = mem.create(self.a, Capture) catch oom();
                sub.* = .{};
                self.capture_item(sub);
                f.sub = sub;
                f.span = sub.span;
            }
            fields.push(self.a, f) catch oom();
            if (!self.accept(.comma)) break;
        }
        _ = self.expect(.r_brace);
        c.fields = fields.to_owned_slice(self.a) catch oom();
        c.span = self.since(ds);
    }

    // 数据源：表达式或者 lo..hi / lo..=hi
    fn range_or_expr(self: *Parser) *Node {
        const s = self.pos;
        var e = self.expr(0);
        if (self.cur() == .dot2 or self.cur() == .dot2_eq) {
            const inclusive = self.cur() == .dot2_eq;
            _ = self.advance();
            const hi = self.expr(0);
            e = self.make(self.since(s), .{ .range = .{ .lo = e, .hi = hi, .inclusive = inclusive } });
        }
        return e;
    }

    // switch 的一个分支项：常量、.名字、区间 a...b，或者元组的模式 .{ p0, p1, … }
    fn prong_item(self: *Parser) *Node {
        const is = self.pos;
        if (self.cur() == .dot_brace) {
            _ = self.advance();
            var elems: List(InitItem) = .{};
            while (self.cur() != .r_brace and self.cur() != .eof) {
                elems.push(self.a, .{ .value = self.prong_item() }) catch oom();
                if (!self.accept(.comma)) break;
            }
            _ = self.expect(.r_brace);
            return self.make(self.since(is), .{ .anon_init = elems.to_owned_slice(self.a) catch oom() });
        }
        var item = self.expr(0);
        if (self.accept(.dot3)) {
            const hi = self.expr(0);
            item = self.make(self.since(is), .{ .switch_range = .{ .lo = item, .hi = hi } });
        }
        return item;
    }

    // 下一个词是不是查询的子句（into 后面的名字后面跟着子句时是续接，不是聚合）
    fn clause_next(self: *const Parser) bool {
        for ([_][]const u8{ "from", "let", "where", "join", "orderby", "select", "group" }) |w| {
            if (self.is_ident_at(1, w)) return true;
        }
        return false;
    }

    // into list(a) / map(a) / set(a) / count / sum / …
    fn into_target(self: *Parser, q: *Query) bool {
        q.into_span = self.cur_span();
        const what = self.cur_text();
        if ((what == "list" or what == "map" or what == "set") and self.peek(1) == .l_paren) {
            q.into = if (what == "list") .list else if (what == "map") .map else .set;
            _ = self.advance();
            const alloc_args = self.args();
            q.alloc = if (alloc_args.len == 0) null else alloc_args[0];
            if (alloc_args.len != 1) self.error_at(q.into_span, "'into list(a)' / 'into map(a)' / 'into set(a)' takes the allocator");
            return true;
        }
        const aggs = [_]Into{ .count, .sum, .min, .max, .first, .last, .any, .all, .avg };
        if (self.cur() == .identifier and !self.clause_next()) {
            for (aggs) |k| {
                if (what == #tag_name(k)) {
                    q.into = k;
                    _ = self.advance();
                    return true;
                }
            }
        }
        return false;
    }

    // from x in xs [from … | let v = e | where c | join y in ys on kx equals ky | orderby k [descending], … | select e into y]…
    //   (select e [into list(a)] | group e by k [into map(a)])
    fn query(self: *Parser, start: usize) *Node {
        var clauses: List(QueryClause) = .{};
        const q = mem.create(self.a, Query) catch oom();
        q.* = .{ .clauses = &.{} };
        while (true) {
            const cs = self.pos;
            var c = QueryClause{};
            if (self.is_ident("from") or self.is_ident("join")) {
                const join = self.is_ident("join");
                self.keyword();
                c.kind = if (join) .join else .from;
                c.name = self.expect_ident(&c.name_span);
                if (!self.is_ident("in")) _ = self.error_expected("'in'") else self.keyword();
                c.expr = self.range_or_expr();
                if (join) {
                    if (!self.is_ident("on")) _ = self.error_expected("'on'") else self.keyword();
                    c.key_l = self.expr(0);
                    if (!self.is_ident("equals")) _ = self.error_expected("'equals'") else self.keyword();
                    c.key_r = self.expr(0);
                }
            } else if (self.is_ident("let")) {
                self.keyword();
                c.kind = .let;
                c.name = self.expect_ident(&c.name_span);
                _ = self.expect(.eq);
                c.expr = self.expr(0);
            } else if (self.is_ident("where")) {
                self.keyword();
                c.kind = .where;
                c.expr = self.expr(0);
            } else if (self.is_ident("orderby")) {
                self.keyword();
                c.kind = .orderby;
                var keys: List(OrderKey) = .{};
                while (true) {
                    var k = OrderKey{ .expr = self.expr(0) };
                    if (self.is_ident("descending")) {
                        k.desc = true;
                        self.keyword();
                    } else if (self.is_ident("ascending")) {
                        self.keyword();
                    }
                    keys.push(self.a, k) catch oom();
                    if (!self.accept(.comma)) break;
                }
                c.keys = keys.to_owned_slice(self.a) catch oom();
            } else if (self.is_ident("select")) {
                q.select_span = self.cur_span();
                self.keyword();
                const e = self.expr(0);
                if (self.is_ident("into")) {
                    self.keyword();
                    if (self.into_target(q)) {
                        q.select = e;
                        break;
                    }
                    c.kind = .into; // select e into y …：续接
                    c.expr = e;
                    c.name = self.expect_ident(&c.name_span);
                } else {
                    q.select = e;
                    break;
                }
            } else if (self.is_ident("group")) {
                q.select_span = self.cur_span();
                self.keyword();
                q.select = self.expr(0);
                if (!self.is_ident("by")) _ = self.error_expected("'by'") else self.keyword();
                q.group_key = self.expr(0);
                if (self.is_ident("into")) {
                    self.keyword();
                    if (!self.into_target(q)) _ = self.error_expected("'map(a)'");
                }
                break;
            } else {
                _ = self.error_expected("a query clause (from, let, where, join, orderby, select, group)");
                break;
            }
            c.span = self.since(cs);
            clauses.push(self.a, c) catch oom();
            if (self.pos == cs) break;
        }
        q.clauses = clauses.to_owned_slice(self.a) catch oom();
        return self.make(self.since(start), .{ .query = q });
    }

    fn for_loop(self: *Parser, start: usize, label: []const u8) *Node {
        _ = self.advance(); // for
        const is_await = self.accept(.kw_await); // for await (s) |x|
        _ = self.expect(.l_paren);
        var operands: List(*Node) = .{};
        while (self.cur() != .r_paren and self.cur() != .eof) {
            const s = self.pos;
            if (self.is_ident("from") and self.peek(1) == .identifier and self.is_ident_at(2, "in")) {
                operands.push(self.a, self.query(s)) catch oom();
                break;
            }
            var e = self.expr(0);
            if (self.cur() == .dot2 or self.cur() == .dot2_eq) {
                const inclusive = self.cur() == .dot2_eq;
                _ = self.advance();
                const hi: ?*Node = if (self.cur() != .r_paren and self.cur() != .comma) self.expr(0) else null;
                e = self.make(self.since(s), .{ .range = .{ .lo = e, .hi = hi, .inclusive = inclusive } });
            }
            operands.push(self.a, e) catch oom();
            if (!self.accept(.comma)) break;
        }
        _ = self.expect(.r_paren);
        var caps: List(Capture) = .{};
        if (self.accept(.pipe)) {
            while (self.cur() != .pipe and self.cur() != .eof) {
                var c = Capture{};
                self.capture_item(&c);
                caps.push(self.a, c) catch oom();
                if (!self.accept(.comma)) break;
            }
            _ = self.expect(.pipe);
        }
        const ops = operands.to_owned_slice(self.a) catch oom();
        const cs = caps.to_owned_slice(self.a) catch oom();
        const body = self.branch();
        if (self.cur() == .kw_else) {
            return self.unsupported(start, "'for … else' isn't part of basalt: break out of a labeled block with the value ('blk: { for (…) |x| { … break :blk x; } break :blk y; }')");
        }
        const f = mem.create(self.a, For) catch oom();
        f.* = .{ .operands = ops, .captures = cs, .body = body, .label = label, .is_await = is_await };
        return self.make(self.since(start), .{ .for_loop = f });
    }

    fn istring(self: *Parser) *Node {
        const start = self.pos;
        _ = self.advance(); // $"
        var parts: List(IStringPart) = .{};
        while (self.cur() != .istring_end and self.cur() != .eof) {
            if (self.cur() == .istring_text) {
                parts.push(self.a, .{ .span = self.cur_span(), .text = unescape(self.a, self.cur_text(), true) }) catch oom();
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
                parts.push(self.a, p) catch oom();
            } else {
                _ = self.error_expected("text or '{' in the interpolated string");
                break;
            }
        }
        _ = self.accept(.istring_end);
        return self.make(self.since(start), .{ .istring = parts.to_owned_slice(self.a) catch oom() });
    }

    fn primary(self: *Parser, flags: u32) *Node {
        const start = self.pos;
        const s = self.cur_span();
        switch (self.cur()) {
            .identifier => {
                // 标签：名字: { … } / while / for
                const k2 = self.peek(2);
                if (self.peek(1) == .colon and (k2 == .l_brace or k2 == .kw_while or k2 == .kw_for)) {
                    const label = self.cur_text();
                    _ = self.advance();
                    _ = self.advance();
                    if (self.cur() == .kw_while) return self.while_loop(start, label);
                    if (self.cur() == .kw_for) return self.for_loop(start, label);
                    return self.block(label);
                }
                if (self.is_ident("packed") and self.peek(1) == .kw_struct) { // packed struct(u8) { … }
                    self.keyword();
                    return self.container_type(.struct_, true);
                }
                if (self.is_ident("from") and self.peek(1) == .identifier and self.is_ident_at(2, "in")) return self.query(start);
                var name = self.cur_text();
                _ = self.advance();
                if (name.len >= 2 and name[0] == '`') name = name[1 .. name.len - 1];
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
                return self.make(s, .{ .string_lit = unescape(self.a, raw[1 .. raw.len - 1], false) });
            },
            .ml_string_line => {
                var value: List(u8) = .{};
                var first = true;
                while (self.cur() == .ml_string_line) {
                    if (!first) value.push(self.a, '\n') catch oom();
                    value.append_slice(self.a, self.cur_text()[2..]) catch oom();
                    first = false;
                    _ = self.advance();
                }
                return self.make(self.since(start), .{ .string_lit = value.to_owned_slice(self.a) catch oom() });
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
                return self.make(self.since(start), .{ .enum_lit = name });
            },
            .builtin => {
                const name = self.cur_text()[1..];
                _ = self.advance();
                if (name == "fn_box" and self.cur() == .l_paren) return self.fn_box_call(start, name);
                if (name == "tail" and self.cur() != .l_paren) { // return #tail f(x);
                    const one = mem.alloc(self.a, *Node, 1) catch oom();
                    one[0] = self.postfix(self.primary(flags), flags);
                    return self.make(self.since(start), .{ .builtin_call = .{ .name = name, .args = one } });
                }
                const bargs: []*Node = if (self.cur() == .l_paren) self.args() else &.{};
                return self.make(self.since(start), .{ .builtin_call = .{ .name = name, .args = bargs } });
            },
            .kw_struct => return self.container_type(.struct_, false),
            .kw_enum => return self.container_type(.enum_, false),
            .kw_union => return self.container_type(.union_, false),
            .kw_interface => return self.interface_type(),
            .kw_opaque => return self.unsupported(start, "'opaque' types aren't part of basalt: a C handle is '*anyopaque' (or the type C headers bring in); your own type is a struct"),
            .kw_error => {
                _ = self.advance();
                if (self.accept(.dot)) { // error.name
                    var ns: Span = .{};
                    const name = self.expect_ident(&ns);
                    return self.make(self.since(start), .{ .error_lit = name });
                }
                // error { a, b }
                _ = self.expect(.l_brace);
                var names: List(NameSpan) = .{};
                while (self.cur() != .r_brace and self.cur() != .eof) {
                    var ns: Span = .{};
                    const name = self.expect_ident(&ns);
                    names.push(self.a, .{ .name = name, .span = ns }) catch oom();
                    if (!self.accept(.comma)) break;
                }
                _ = self.expect(.r_brace);
                return self.make(self.since(start), .{ .error_set_type = names.to_owned_slice(self.a) catch oom() });
            },
            .kw_distinct => {
                _ = self.advance();
                const base = self.type_expr();
                return self.make(self.since(start), .{ .distinct_type = base });
            },
            .kw_switch => return self.switch_expr(),
            .kw_inline => {
                if (self.peek(1) == .kw_for) { // inline for (序列) |x| 体
                    _ = self.advance();
                    const f = self.for_loop(start, "");
                    switch (f.data) {
                        .for_loop => |fl| fl.is_inline = true,
                        else => {},
                    }
                    return f;
                }
                return self.unsupported(start, "'inline while' isn't part of basalt: use 'inline for' over a range or a compile-time array");
            },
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
            .l_brace => return self.block(""),
            .kw_return => {
                _ = self.advance();
                const v: ?*Node = if (self.can_start_expr()) self.expr(flags) else null;
                return self.make(self.since(start), .{ .return_expr = v });
            },
            .kw_break => {
                _ = self.advance();
                var label: []const u8 = "";
                if (self.accept(.colon)) label = self.expect_ident(null);
                const v: ?*Node = if (self.can_start_expr()) self.expr(flags) else null;
                return self.make(self.since(start), .{ .break_expr = .{ .label = label, .value = v } });
            },
            .kw_continue => {
                _ = self.advance();
                var label: []const u8 = "";
                if (self.accept(.colon)) label = self.expect_ident(null);
                return self.make(self.since(start), .{ .continue_expr = label });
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
        const start = self.pos;
        _ = self.advance(); // interface
        _ = self.expect(.l_brace);
        var methods: List(*Node) = .{};
        var uses: List(*Node) = .{};
        var assoc: List(FieldDecl) = .{};
        while (self.cur() != .r_brace and self.cur() != .eof) {
            const s = self.pos;
            const at = self.attrs();
            const is_pub = self.accept(.kw_pub);
            if (self.cur() == .kw_fn or self.cur() == .kw_inline) {
                if (self.fn_decl(s, is_pub, at)) |f| methods.push(self.a, f) catch oom();
            } else if (self.is_ident("use")) {
                self.keyword();
                uses.push(self.a, self.type_expr()) catch oom();
                _ = self.expect(.semicolon);
            } else if (self.accept(.kw_const)) {
                var f = FieldDecl{};
                f.name = self.expect_ident(&f.span);
                _ = self.expect(.colon);
                f.ty = self.type_expr();
                _ = self.expect(.semicolon);
                assoc.push(self.a, f) catch oom();
            } else {
                _ = self.error_expected("a method, 'use' or 'const' in the interface");
            }
            if (self.silenced) self.recover_stmt();
            if (self.pos == s) _ = self.advance();
        }
        _ = self.expect(.r_brace);
        const m = methods.to_owned_slice(self.a) catch oom();
        const u = uses.to_owned_slice(self.a) catch oom();
        const asc = assoc.to_owned_slice(self.a) catch oom();
        return self.make(self.since(start), .{ .interface_type = .{ .methods = m, .uses = u, .assoc = asc } });
    }

    // struct { 字段 } / enum(u8) { 成员 } / union(enum) { 变体 }；成员和方法、常量可以混着写
    fn container_type(self: *Parser, kind: ContainerKind, packed: bool) *Node {
        const start = self.pos;
        _ = self.advance(); // struct / enum / union
        var tag: ?*Node = null;
        var tag_enum = false;
        if (packed and self.cur() != .l_paren) self.error_at(self.cur_span(), "a packed struct names its backing integer: 'packed struct(u8)'");
        if (self.cur() == .l_paren) {
            if (kind == .struct_ and !packed) self.error_at(self.cur_span(), "only a 'packed struct(u8)' takes a backing integer");
            _ = self.advance();
            if (kind == .union_ and self.accept(.kw_enum)) {
                tag_enum = true;
            } else {
                tag = self.type_expr();
            }
            _ = self.expect(.r_paren);
        }
        _ = self.expect(.l_brace);
        var fields: List(FieldDecl) = .{};
        var decls: List(*Node) = .{};
        while (self.cur() != .r_brace and self.cur() != .eof) {
            const s = self.pos;
            const at = self.attrs();
            if (self.test_only_ahead()) { // 只在文件顶层：报了以后当普通的声明分析
                self.error_at(self.cur_span(), "'test' declarations go at the top level of a file");
                _ = self.advance();
            }
            const is_pub = self.accept(.kw_pub);
            const k = self.cur();
            if (k == .kw_fn or k == .kw_inline or k == .kw_export or k == .kw_extern or k == .kw_async) {
                if (self.fn_decl(s, is_pub, at)) |f| decls.push(self.a, f) catch oom();
            } else if (k == .kw_const or k == .kw_var) {
                if (self.var_decl(s, is_pub, at, true)) |d| decls.push(self.a, d) catch oom();
            } else if (self.is_ident("use") and self.peek(1) == .identifier and self.peek(2) != .colon) { // 只在接口里，检查报
                self.keyword();
                const target = self.type_expr();
                _ = self.expect(.semicolon);
                decls.push(self.a, self.make(self.since(s), .{ .use_decl = target })) catch oom();
            } else if (k == .identifier and (self.peek(1) == .colon or kind != .struct_)) {
                // 字段 / 变体：名字 [: 类型] [= 值]；结构体的字段一定有类型，枚举的成员没有
                var f = FieldDecl{};
                f.name = self.expect_ident(&f.span);
                if (self.accept(.colon)) f.ty = self.type_expr();
                var fat: List(Attr) = .{};
                fat.append_slice(self.a, at) catch oom();
                if (self.cur() == .annotation) fat.append_slice(self.a, self.attrs()) catch oom(); // 字段的属性写在类型后面
                f.attrs = fat.to_owned_slice(self.a) catch oom();
                if (self.accept(.eq)) f.value = self.expr(0);
                fields.push(self.a, f) catch oom();
                if (!self.accept(.comma) and self.cur() != .r_brace) _ = self.expect(.comma);
            } else {
                _ = self.error_expected(if (kind == .struct_) "a field, method or constant" else "a member, method or constant");
            }
            if (self.silenced) self.recover_stmt();
            if (self.pos == s) _ = self.advance(); // 一个记号都没吃：跳过它
        }
        _ = self.expect(.r_brace);
        const fs = fields.to_owned_slice(self.a) catch oom();
        const ds = decls.to_owned_slice(self.a) catch oom();
        return self.make(self.since(start), .{ .container_type = .{ .kind = kind, .tag = tag, .tag_enum = tag_enum, .fields = fs, .decls = ds, .packed = packed } });
    }

    // switch (x) { 值, a...b => |捕获| where (守卫) 体, else => 体 }
    fn switch_expr(self: *Parser) *Node {
        const start = self.pos;
        _ = self.advance(); // switch
        _ = self.expect(.l_paren);
        const operand = self.expr(0);
        _ = self.expect(.r_paren);
        _ = self.expect(.l_brace);
        var prongs: List(Prong) = .{};
        while (self.cur() != .r_brace and self.cur() != .eof) {
            const ps = self.pos;
            var pr = Prong{};
            if (self.accept(.kw_else)) {
                pr.is_else = true;
            } else {
                var items: List(*Node) = .{};
                while (true) {
                    items.push(self.a, self.prong_item()) catch oom();
                    if (self.cur() != .comma or self.peek(1) == .fat_arrow) break;
                    _ = self.advance();
                }
                pr.items = items.to_owned_slice(self.a) catch oom();
            }
            if (!self.expect(.fat_arrow)) {
                self.recover_stmt();
                continue;
            }
            if (self.accept(.pipe)) {
                var caps: List(Capture) = .{};
                while (self.cur() != .pipe and self.cur() != .eof) {
                    var c = Capture{};
                    self.capture_item(&c);
                    caps.push(self.a, c) catch oom();
                    if (!self.accept(.comma)) break;
                }
                _ = self.expect(.pipe);
                pr.captures = caps.to_owned_slice(self.a) catch oom();
            }
            if (self.is_ident("where") and self.peek(1) == .l_paren) { // 守卫
                self.keyword();
                _ = self.expect(.l_paren);
                pr.guard = self.expr(0);
                _ = self.expect(.r_paren);
            }
            pr.body = self.assign_expr();
            pr.span = self.since(ps);
            prongs.push(self.a, pr) catch oom();
            if (self.silenced) self.recover_stmt();
            if (!self.accept(.comma)) break;
        }
        _ = self.expect(.r_brace);
        return self.make(self.since(start), .{ .switch_expr = .{ .operand = operand, .prongs = prongs.to_owned_slice(self.a) catch oom() } });
    }
};

// 分析 text：先切记号（词法的诊断也记进 diags），再出语法树。树从 a（用 Arena）分配；诊断的说法从 diags.a 分配
pub fn parse(a: mem.Allocator, text: []const u8, diags: *Diags) Module {
    const toks = lexer.lex(a, text, diags) catch oom();
    return parse_tokens(a, text, toks, diags);
}

// 已经切好的记号（格式化要记号和树两样）
pub fn parse_tokens(a: mem.Allocator, text: []const u8, toks: []Token, diags: *Diags) Module {
    var p = Parser{ .a = a, .src = text, .t = toks, .diags = diags };
    return p.run();
}

// 转储：语法树（ast.dump），然后一行一条诊断“! 编号 起 止 说法”、改法“  fix "标题" 起-止 "新文字"”（同 C 接口的 bs_parse）
pub fn dump(a: mem.Allocator, text: []const u8) mem.Error![]u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var diags = Diags{ .a = a };
    defer diags.deinit();
    const m = parse(arena.allocator(), text, &diags);
    var out: List(u8) = .{};
    errdefer out.deinit(a);
    try ast.dump(a, &out, &m);
    for (diags.list.items) |d| {
        const line = try fmt.alloc_print(a, $"! {d.code} {d.begin} {d.end} {d.message}\n");
        defer mem.free(a, line);
        try out.append_slice(a, line);
        if (d.fix) |f| {
            try out.append_slice(a, "  fix ");
            try ast.quote(a, &out, f.title);
            try out.append_slice(a, " ");
            try ast.put_span(a, &out, .{ .begin = f.begin, .end = f.end });
            try out.append_slice(a, " ");
            try ast.quote(a, &out, f.text);
            try out.append_slice(a, "\n");
        }
    }
    return out.to_owned_slice(a);
}

// ---------------------------------------------------------------- 测试

import std.core.io;
import std.core.io.process;
import std.core.testing;
import ..capi;

fn same(a: mem.Allocator, cc: *const capi.Compiler, name: []const u8, text: []const u8) !bool {
    const mine = try dump(a, text);
    defer mem.free(a, mine);
    const theirs = try cc.parse_dump(a, text);
    defer mem.free(a, theirs);
    return lexer.same_dump(name, mine, theirs);
}

test "自举的语法：仓库里的每个 .bsl（整个、截在三分之一和三分之二处）都和 C++ 版分析得一样：语法树、上下文关键字、诊断和改法" {
    const a = testing.allocator();
    const lib = try process.env_var(a, "BASALT_LIB");
    if (lib == null) return; // 不是 basalt test 起的（找不到编译器的库）：跳过
    mem.free(a, lib.?);
    var cc = try capi.Compiler.load(a);
    defer cc.deinit();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var files: List([]const u8) = .{};
    defer files.deinit(al);
    try lexer.repo_files(al, #src().file, &files);
    var bad: u32 = 0;
    for (files.items) |f| {
        const text = try io.read_file(io.blocking(), al, f);
        if (!(try same(al, &cc, f, text))) bad += 1;
        // 截在中间：没写完的声明、块、表达式（出错以后接着分析的路都走一遍）
        if (!(try same(al, &cc, f, text[0 .. text.len / 3]))) bad += 1;
        if (!(try same(al, &cc, f, text[0 .. text.len * 2 / 3]))) bad += 1;
    }
    try #expect(bad == 0);
}

test "自举的语法：各种写错的、少见的写法和 C++ 版一样" {
    const a = testing.allocator();
    const lib = try process.env_var(a, "BASALT_LIB");
    if (lib == null) return;
    mem.free(a, lib.?);
    var cc = try capi.Compiler.load(a);
    defer cc.deinit();
    const cases = [_][]const u8{
        "fn f() { }", "fn f() bool { return 1 < 2 < 3; }", "fn f() void { const = 1; }\nfn g() void { var = 2; }",
        "fn f() void { x = 1 }", "fn f() void {\n    x = 1\n    y = 2;\n}", "const x = a +", "pub", "@inline(.always) comptime { }",
        "test pub fn t() void {}", "fn f() void { while (x) {} else {} }", "fn f() void { for (xs) |x| {} else {} }",
        "const T = opaque {};", "fn f() void { inline while (x) {} }", "fn g(a: i32, ...) void;", "extern fn printf(f: [*]const u8, ...) c_int;",
        "fn operator+(a: V, b: V) V => a;", "fn operator[](self: *S, i: usize) u8 => 0;", "fn operator[..](self: *S) u8 => 0;",
        "fn operator()(self: *S) void {}", "const x = t.0.1;", "const s = a[1..=2];", "const p: [*:1]u8 = x;", "const q: [:0]const u8 = x;",
        "const v = #Vector(4, f32){ 1, 2, 3, 4 };", "const b = #fn_box(a, [x, y] |e| e + x);", "fn f() void { return #tail g(1); }",
        "const S = packed struct { a: u1 };", "const S = struct(u8) { a: u1 };", "const U = union(enum) { a: u32, b };",
        "const E = enum(u8) { a = 1, b, pub fn f() void {} };", "const I = interface { fn area(self: *const Self) f32; use Other; const Item: type; };",
        "const q = from x in xs where x > 1 let y = x * 2 join z in zs on y equals z orderby y descending, x select y into list(a);",
        "const g = from x in xs group x by x.k into map(a);", "const c = from x in xs select x into n from y in n select y into count;",
        "const r = from x in xs select x into list();", "fn f() void { switch (x) { 1...5 => |*v| where (v > 2) g(), .{ 1, 2 } => {}, else => {} } }",
        "fn f() void { s: switch (x) { .a => 1 } }", "const t = $\"a {b:>8} {{c}} {d}\";", "const m = \\\\ line one\n    \\\\ line two\n;",
        "const c = '\\u{1F600}'; const d = '\\x41'; const e = '中';", "const x = a orelse b catch |e| c;", "const y = x in 1..=3;",
        "const z = x in xs and y in lo..;", "fn f() !void { errdefer |e| log(e); defer { g(); } }", "fn f() void { @unroll(4) for (0..n) |i| g(i); }",
        "fn f() void { @align(64) var buf: [64]u8 = undefined; }", "fn f() void { @x g(); }", "const L = |a, b: i32, .{ .x, .y = w }| a + b;",
        "fn f() void { window(\"t\") { g(); } call(x) |a, b| { h(a); } }", "const p = a?.b.?.c.*;", "fn f(comptime n: usize, noalias p: *u8) void {}",
        "fn f(x: $T) T where T: Shape, U: io.Writer { return x; }", "const D = distinct f32;", "fn f() co.Task(E!T) { await t; yield 1; }",
        "test \"t\" for (cases) |c| { g(c); }", "bench \"b\" { g(); }", "fuzz \"z\" |data| { g(data); }", "fuzz \"z\" { }", "bench \"b\" for (x) |y| {}",
        "test const x = 1; test var y = 2; test fn h() void {}", "auto import .geo.*; pub import std.core.fmt as f; import .geo.{Vec2, dot};",
        "import .geo.* as g;", "import ..util.text;", "const .{ .x, .y } = p; const .{ a, b } = pair;", "extern var errno: c_int; extern threadlocal var tls: u8;",
        "comptime var x = 1;", "const S = struct { test fn t() void {} };", "const S = struct { a: u32 @align(8) = 1, use Other; };",
        "const S = struct { x };", "fn f() void { a = b = c; }", "fn f() void { break :blk 1; continue :outer; }", "const x = .{ .a = 1, ..base };",
        "const E = error { a, b }; const e = error.a;", "fn f() E!void {}", "fn f() !void {}", "const x: ?*const [3]u8 = null;",
        "const f: *fn (i32) i32 = g; const h: Fn(i32) i32 = k;", "fn f() void {\n    for (x) |y| {}\n    in.x = 1;\n    -y;\n}",
        "const x = (a", "fn f() void { g(", "const s = struct {", "fn f() void { if (a) |b| c else |e| d; }", "\"", "fn",
        "const x = `error`;", "const p = a or b and c == d | e << f + g * h;", "const q = -a.b().c[d].* as u8 as i16;", "fn f() void { const y = x.?; }", "const a = [_]u8{ 1, 2 }; const b = [3]u8{};", "fn f() void { g()\n{ h(); } }",
    };
    var bad: u32 = 0;
    for (cases) |c| {
        if (!(try same(a, &cc, c, c))) bad += 1;
    }
    try #expect(bad == 0);
}

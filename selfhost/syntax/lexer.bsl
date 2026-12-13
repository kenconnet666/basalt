//*
词法（第十三批“自举”的 ③ 的第一步：前端用 basalt 重写，先从写法变动最少的词法开始）：把源文件切成记号。
照 C++ 版的 compiler/syntax/lexer.cpp 一条条改写（规则、记号的种类和名字、报错的编号和说法都一样）；包里的测试把 std、用例、
selfhost、engine 的每个 .bsl 两边都切一遍，记号（种类、位置、前面有没有换行）和诊断逐个比到全一样（C 接口的 bs_lex 给 C++ 版的）。
出错时记诊断、出一个 invalid 记号接着切，不停。插值字符串 $"…" 和 $\\ 行里的洞按代码切：一个模式栈记“现在在字符串里还是在洞里”、
洞里括号的深度。

    var diags = lexer.Diags{ .a = a };
    defer diags.deinit();
    const toks = try lexer.lex(a, text, &diags);
    defer mem.free(a, toks);
*//

import std.core.mem;
import std.core.fmt;
import std.core.io;
import std.core.collections.{List};

// 记号的种类：名字同 C++ 版的 tok_id（转储、对照用 #tag_name）
pub const Tok = enum(u8) {
    eof, invalid, identifier, builtin, annotation, infer, int_lit, float_lit, char_lit, string_lit, ml_string_line,
    istring_begin, istring_text, istring_end, hole_begin, hole_end, format_spec,
    l_paren, r_paren, l_bracket, r_bracket, l_brace, r_brace, comma, semicolon, colon, fat_arrow,
    dot, dot2, dot2_eq, dot3, dot_star, dot_question, dot_bang, question_dot, dot_brace,
    plus, minus, star, slash, percent, plus_percent, minus_percent, star_percent, plus_pipe, minus_pipe, star_pipe,
    shl, shr, shl_pipe, amp, pipe, caret, tilde, bang, eq_eq, bang_eq, lt, gt, lt_eq, gt_eq, plus_plus,
    eq, plus_eq, minus_eq, star_eq, slash_eq, percent_eq, plus_percent_eq, minus_percent_eq, star_percent_eq,
    plus_pipe_eq, minus_pipe_eq, star_pipe_eq, shl_eq, shr_eq, shl_pipe_eq, amp_eq, pipe_eq, caret_eq, question, pipe2,
    kw_and, kw_as, kw_async, kw_await, kw_break, kw_catch, kw_comptime, kw_const, kw_continue, kw_defer, kw_distinct,
    kw_else, kw_enum, kw_errdefer, kw_error, kw_export, kw_extern, kw_false, kw_fn, kw_for, kw_if, kw_import, kw_inline,
    kw_interface, kw_null, kw_opaque, kw_or, kw_orelse, kw_pub, kw_return, kw_self_type, kw_struct, kw_switch,
    kw_threadlocal, kw_true, kw_try, kw_undefined, kw_union, kw_unreachable, kw_var, kw_while, kw_yield,
};

pub const Token = struct {
    kind: Tok = .eof,
    newline_before: bool = false, // 和前一个记号之间有换行（尾随块要同行、下一行开头的 ( [ 不接上一行）
    begin: u32 = 0,
    end: u32 = 0,
};

// 一条诊断（词法、语法报的都是错误）：编号（L001、P001……）、字节范围、说法，可能带一个改法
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
};

// 诊断表：前端各步往里记，deinit 连说法一起放
pub const Diags = struct {
    a: mem.Allocator,
    list: List(Diag) = .{},

    pub fn deinit(self: *Diags) void {
        for (self.list.items) |d| mem.free(self.a, d.message);
        self.list.deinit(self.a);
    }

    // 记一条；message 是从 self.a 新分配的，交给它（记不下时也放掉）
    pub fn add(self: *Diags, code: []const u8, begin: u32, end: u32, message: []u8) mem.Error!void {
        errdefer mem.free(self.a, message);
        try self.list.push(self.a, .{ .code, .begin, .end, .message });
    }
};

// 切 text；诊断记到 diags；记号归调用方 mem.free
pub fn lex(a: mem.Allocator, text: []const u8, diags: *Diags) mem.Error![]Token {
    var l = Lexer{ .a, .s = text, .diags };
    defer l.modes.deinit(a);
    errdefer l.out.deinit(a);
    try l.run();
    return l.out.to_owned_slice(a);
}

// 关键字：文字 → 种类（上下文关键字 scope、test、where、from…… 词法上是 identifier，由语法层按位置认）
pub const Keyword = struct {
    text: []const u8,
    kind: Tok,
};

pub const keywords = [_]Keyword{
    .{ .text = "and", .kind = .kw_and },             .{ .text = "as", .kind = .kw_as },
    .{ .text = "async", .kind = .kw_async },         .{ .text = "await", .kind = .kw_await },
    .{ .text = "break", .kind = .kw_break },         .{ .text = "catch", .kind = .kw_catch },
    .{ .text = "comptime", .kind = .kw_comptime },   .{ .text = "const", .kind = .kw_const },
    .{ .text = "continue", .kind = .kw_continue },   .{ .text = "defer", .kind = .kw_defer },
    .{ .text = "distinct", .kind = .kw_distinct },   .{ .text = "else", .kind = .kw_else },
    .{ .text = "enum", .kind = .kw_enum },           .{ .text = "errdefer", .kind = .kw_errdefer },
    .{ .text = "error", .kind = .kw_error },         .{ .text = "export", .kind = .kw_export },
    .{ .text = "extern", .kind = .kw_extern },       .{ .text = "false", .kind = .kw_false },
    .{ .text = "fn", .kind = .kw_fn },               .{ .text = "for", .kind = .kw_for },
    .{ .text = "if", .kind = .kw_if },               .{ .text = "import", .kind = .kw_import },
    .{ .text = "inline", .kind = .kw_inline },       .{ .text = "interface", .kind = .kw_interface },
    .{ .text = "null", .kind = .kw_null },           .{ .text = "opaque", .kind = .kw_opaque },
    .{ .text = "or", .kind = .kw_or },               .{ .text = "orelse", .kind = .kw_orelse },
    .{ .text = "pub", .kind = .kw_pub },             .{ .text = "return", .kind = .kw_return },
    .{ .text = "Self", .kind = .kw_self_type },      .{ .text = "struct", .kind = .kw_struct },
    .{ .text = "switch", .kind = .kw_switch },       .{ .text = "threadlocal", .kind = .kw_threadlocal },
    .{ .text = "true", .kind = .kw_true },           .{ .text = "try", .kind = .kw_try },
    .{ .text = "undefined", .kind = .kw_undefined }, .{ .text = "union", .kind = .kw_union },
    .{ .text = "unreachable", .kind = .kw_unreachable }, .{ .text = "var", .kind = .kw_var },
    .{ .text = "while", .kind = .kw_while },         .{ .text = "yield", .kind = .kw_yield },
};

// 记号的显示文字（报错里用）：同 C++ 的 tok_text（"("、"identifier"、"fn"）
pub fn tok_text(k: Tok) []const u8 {
    for (keywords) |kw| {
        if (kw.kind == k) return kw.text;
    }
    return switch (k) {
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
        .dot_question => ".?",
        .dot_bang => ".!",
        .plus_plus => "++",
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

pub fn keyword_kind(word: []const u8) Tok {
    for (keywords) |k| {
        if (k.text.len == word.len and k.text[0] == word[0] and k.text == word) return k.kind;
    }
    return .identifier;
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
    hole_owner: Mode = .code, // 洞属于哪种字符串（单行 / 多行）
};

fn is_ident_start(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

fn is_ident_char(c: u8) bool {
    return is_ident_start(c) or (c >= '0' and c <= '9');
}

fn is_digit(c: u8, base: u32) bool {
    if (base == 16) return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
    if (base == 8) return c >= '0' and c <= '7';
    if (base == 2) return c == '0' or c == '1';
    return c >= '0' and c <= '9';
}

// 一个 UTF-8 码点的字节数；坏的字节是 0
fn utf8_len(s: []const u8) u32 {
    const c = s[0];
    const n: u32 = if (c < 0x80) 1 else if ((c & 0xE0) == 0xC0) 2 else if ((c & 0xF0) == 0xE0) 3 else if ((c & 0xF8) == 0xF0) 4 else 0;
    if (n == 0 or n > s.len) return 0;
    for (1..n) |i| {
        if ((s[i] & 0xC0) != 0x80) return 0;
    }
    return n;
}

fn decode_codepoint(s: []const u8, n: u32) u32 {
    const c = s[0];
    if (n == 1) return c;
    var cp: u32 = (c & (0xFF >> ((n + 1) as u5))) as u32;
    for (1..n) |i| cp = (cp << 6) | ((s[i] & 0x3F) as u32);
    return cp;
}

const Lexer = struct {
    a: mem.Allocator,
    s: []const u8,
    diags: *Diags,
    pos: u32 = 0,
    out: List(Token) = .{},
    newline_before: bool = false,
    modes: List(ModeEntry) = .{},

    fn run(self: *Lexer) mem.Error!void {
        try self.modes.push(self.a, .{ .mode = .code });
        const len = self.s.len as u32;
        // 整个文件先查一遍 UTF-8
        var i: u32 = 0;
        while (i < len) {
            const n = utf8_len(self.s[i..]);
            if (n == 0) {
                try self.error_at("L001", i, i + 1, try fmt.alloc_print(self.diags.a, $"invalid UTF-8 byte 0x{self.s[i]:X}"));
                break;
            }
            i += n;
        }
        if (len >= 3 and self.s[0] == 0xEF and self.s[1] == 0xBB and self.s[2] == 0xBF) self.pos = 3; // BOM
        while (self.pos < len) {
            const before = self.pos;
            const mode = self.top().mode;
            if (mode == .istring or mode == .istring_ml) try self.istring_text(mode == .istring_ml) else try self.code_token();
            if (self.pos == before and self.top().mode == mode and self.pos < len) {
                try self.error_text("L001", self.pos, self.pos + 1, "lexer made no progress"); // 词法器的 bug：保底前进
                self.pos += 1;
            }
        }
        if (self.modes.items.len > 1) {
            if (self.top().mode == .istring_ml) try self.emit(.istring_end, self.pos, self.pos) else try self.error_text("L004", self.pos, self.pos, "unterminated interpolated string at end of file");
        }
        self.newline_before = true;
        try self.emit(.eof, self.pos, self.pos);
    }

    fn top(self: *Lexer) *ModeEntry {
        return &self.modes.items[self.modes.items.len - 1];
    }

    fn len(self: *const Lexer) u32 {
        return self.s.len as u32;
    }

    fn peek(self: *const Lexer, ahead: u32) u8 {
        return if (self.pos + ahead < self.len()) self.s[self.pos + ahead] else 0;
    }

    // 说法是从诊断表的分配器新分配的（交给它）
    fn error_at(self: *Lexer, code: []const u8, begin: u32, end: u32, message: []u8) mem.Error!void {
        return self.diags.add(code, begin, end, message);
    }

    fn error_text(self: *Lexer, code: []const u8, begin: u32, end: u32, message: []const u8) mem.Error!void {
        return self.diags.add(code, begin, end, try mem.dupe(self.diags.a, u8, message));
    }

    fn emit(self: *Lexer, kind: Tok, begin: u32, end: u32) mem.Error!void {
        try self.out.push(self.a, .{ .kind, .newline_before = self.newline_before, .begin, .end });
        self.newline_before = false;
    }

    fn push_mode(self: *Lexer, m: Mode) mem.Error!void {
        if (self.modes.items.len >= 64) return self.error_text("L010", self.pos, self.pos + 1, "interpolated strings nested too deeply");
        try self.modes.push(self.a, .{ .mode = m });
    }

    fn pop_mode(self: *Lexer) void {
        if (self.modes.items.len > 1) _ = self.modes.pop();
    }

    fn reset_to_code(self: *Lexer) void {
        self.modes.items = self.modes.items[0..1];
    }

    // 转义，pos 指着反斜杠；成功时前进到转义之后
    fn escape(self: *Lexer) mem.Error!bool {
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
                try self.error_text("L005", start, start + 2, "\\x needs exactly two hex digits");
                self.pos += 2;
                return false;
            },
            'u' => {
                if (self.peek(2) != '{') {
                    try self.error_text("L005", start, start + 2, "\\u needs braces: \\u{1F600}");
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
                    try self.error_text("L005", start, self.pos + i + closed, "invalid \\u{...} escape: 1-6 hex digits, a valid code point");
                    self.pos += i + closed;
                    return false;
                }
                self.pos += i + 1;
                return true;
            },
            else => {
                const shown: u8 = if (c != 0) c else ' ';
                const one = [_]u8{shown};
                try self.error_at("L005", start, start + 2, try fmt.alloc_print(self.diags.a, $"unknown escape sequence '\\{one[0..]}'"));
                self.pos += if (c != 0) 2 else 1;
                return false;
            },
        }
    }

    fn number(self: *Lexer) mem.Error!void {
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
        // 小数部分：. 后面紧跟数字才算（1..n 是区间，1.foo 是成员）
        if (self.peek(0) == '.' and is_digit(self.peek(1), base) and (base == 10 or base == 16)) {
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
        if ((base == 10 and e == 'e') or (base == 16 and e == 'p')) {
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
            try self.error_text("L003", bad, self.pos, "invalid character in number literal (no unit suffixes like 16px; write 16 or .em(1))");
            return self.emit(.invalid, start, self.pos);
        }
        if (!ok) {
            try self.error_text("L003", start, self.pos, "malformed number literal ('_' only between digits, digits after the prefix)");
            return self.emit(.invalid, start, self.pos);
        }
        try self.emit(if (is_float) .float_lit else .int_lit, start, self.pos);
    }

    fn char_lit(self: *Lexer) mem.Error!void {
        const start = self.pos;
        self.pos += 1;
        var count: u32 = 0;
        var ok = true;
        while (self.pos < self.len() and self.s[self.pos] != '\'' and self.s[self.pos] != '\n') {
            if (self.s[self.pos] == '\\') {
                if (!(try self.escape())) ok = false;
            } else {
                const n = utf8_len(self.s[self.pos..]);
                self.pos += if (n != 0) n else 1;
            }
            count += 1;
        }
        if (self.peek(0) != '\'') {
            try self.error_text("L004", start, self.pos, "unterminated character literal");
            return self.emit(.invalid, start, self.pos);
        }
        self.pos += 1;
        if (count != 1) {
            try self.error_text("L004", start, self.pos, "a character literal holds exactly one code point; use \"...\" for strings");
            return self.emit(.invalid, start, self.pos);
        }
        try self.emit(if (ok) .char_lit else .invalid, start, self.pos);
    }

    fn string_lit(self: *Lexer) mem.Error!void {
        const start = self.pos;
        self.pos += 1;
        var ok = true;
        while (self.pos < self.len() and self.s[self.pos] != '"' and self.s[self.pos] != '\n') {
            if (self.s[self.pos] == '\\') {
                if (!(try self.escape())) ok = false;
            } else {
                self.pos += 1;
            }
        }
        if (self.peek(0) != '"') {
            try self.error_text("L004", start, self.pos, "unterminated string literal (strings cannot span lines; use \\\\ lines)");
            return self.emit(.invalid, start, self.pos);
        }
        self.pos += 1;
        try self.emit(if (ok) .string_lit else .invalid, start, self.pos);
    }

    // 插值字符串里的一段文字，直到引号、洞、换行（单行的到行尾是错误，多行的到行尾就结束）
    fn istring_text(self: *Lexer, multiline: bool) mem.Error!void {
        const start = self.pos;
        while (true) {
            const c = self.peek(0);
            if (self.pos >= self.len() or c == '\n' or (c == '\r' and self.peek(1) == '\n')) {
                if (self.pos > start) try self.emit(.istring_text, start, self.pos);
                if (!multiline) try self.error_text("L004", start, self.pos, "unterminated interpolated string");
                try self.emit(.istring_end, self.pos, self.pos);
                self.pop_mode();
                return;
            }
            if (c == '"' and !multiline) {
                if (self.pos > start) try self.emit(.istring_text, start, self.pos);
                try self.emit(.istring_end, self.pos, self.pos + 1);
                self.pos += 1;
                self.pop_mode();
                return;
            }
            if (c == '\\' and !multiline) {
                _ = try self.escape();
                continue;
            }
            if (c == '{' or c == '}') {
                if (self.peek(1) == c) { // {{ }}：字面的花括号
                    self.pos += 2;
                    continue;
                }
                if (c == '}') {
                    try self.error_text("L006", self.pos, self.pos + 1, "unmatched '}' in interpolated string; write '}}' for a literal brace");
                    self.pos += 1;
                    continue;
                }
                if (self.pos > start) try self.emit(.istring_text, start, self.pos);
                try self.emit(.hole_begin, self.pos, self.pos + 1);
                self.pos += 1;
                try self.push_mode(.hole);
                self.top().hole_owner = if (multiline) .istring_ml else .istring;
                return;
            }
            const n = utf8_len(self.s[self.pos..]);
            self.pos += if (n != 0) n else 1;
        }
    }

    fn identifier(self: *Lexer) mem.Error!void {
        const start = self.pos;
        while (self.pos < self.len() and is_ident_char(self.s[self.pos])) self.pos += 1;
        try self.emit(keyword_kind(self.s[start..self.pos]), start, self.pos);
    }

    // 带前缀的名字 @x、#x、$x：前缀后面必须紧跟名字
    fn prefixed(self: *Lexer, kind: Tok, prefix: u8) mem.Error!void {
        const start = self.pos;
        self.pos += 1;
        if (!is_ident_start(self.peek(0))) {
            const p = [_]u8{prefix};
            try self.error_at("L002", start, start + 1, try fmt.alloc_print(self.diags.a, $"'{p[0..]}' must be followed directly by a name"));
            return self.emit(.invalid, start, self.pos);
        }
        while (self.pos < self.len() and is_ident_char(self.s[self.pos])) self.pos += 1;
        try self.emit(kind, start, self.pos);
    }

    // 跳过空白和注释。洞里遇到换行是错误（洞不能跨行）
    fn skip_trivia(self: *Lexer, in_hole: bool) mem.Error!void {
        while (self.pos < self.len()) {
            const c = self.s[self.pos];
            if (c == ' ') {
                self.pos += 1;
            } else if (c == '\n' or (c == '\r' and self.peek(1) == '\n')) {
                if (in_hole) {
                    try self.error_text("L006", self.pos, self.pos, "unterminated '{' in interpolated string (holes cannot span lines)");
                    self.reset_to_code();
                    return;
                }
                self.pos += if (c == '\r') 2 else 1;
                self.newline_before = true;
            } else if (c == '\r') {
                try self.error_text("L001", self.pos, self.pos + 1, "lone carriage return; use LF or CRLF line endings");
                self.pos += 1;
            } else if (c == '\t') {
                try self.error_text("L001", self.pos, self.pos + 1, "tab characters are only allowed in comments and strings");
                self.pos += 1;
            } else if (c == '/' and self.peek(1) == '/') {
                // 注释不出记号。单独一行的 //* 开一个块注释，到配对的单独一行的 *// 为止（能嵌套）；别的 // 到行尾
                const start = self.pos;
                var bol = start;
                while (bol > 0 and self.s[bol - 1] != '\n') bol -= 1;
                if (block_mark(self.s, bol) == .open) {
                    const end = block_comment_end(self.s, bol);
                    if (end == null) try self.error_text("L011", start, start + 3, "unterminated block comment: '//*' without a matching '*//' line (block comments nest)");
                    self.pos = end orelse self.len();
                    if (in_hole) {
                        try self.error_text("L006", start, start + 3, "unterminated '{' in interpolated string (holes cannot span lines)");
                        self.reset_to_code();
                        return;
                    }
                    self.newline_before = true;
                } else {
                    while (self.pos < self.len() and self.s[self.pos] != '\n') self.pos += 1;
                }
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
            '~' => Op.of(1, .tilde),
            '.' => if (c1 == '.' and c2 == '.') Op.of(3, .dot3) else if (c1 == '.' and c2 == '=') Op.of(3, .dot2_eq) else if (c1 == '.') Op.of(2, .dot2) else if (c1 == '*') Op.of(2, .dot_star) else if (c1 == '?') Op.of(2, .dot_question) else if (c1 == '!') Op.of(2, .dot_bang) else if (c1 == '{') Op.of(2, .dot_brace) else Op.of(1, .dot),
            '?' => if (c1 == '.' and c2 != '.') Op.of(2, .question_dot) else Op.of(1, .question),
            '=' => if (c1 == '=') Op.of(2, .eq_eq) else if (c1 == '>') Op.of(2, .fat_arrow) else Op.of(1, .eq),
            '!' => if (c1 == '=') Op.of(2, .bang_eq) else Op.of(1, .bang),
            '<' => if (c1 == '<' and c2 == '|' and c3 == '=') Op.of(4, .shl_pipe_eq) else if (c1 == '<' and c2 == '|') Op.of(3, .shl_pipe) else if (c1 == '<' and c2 == '=') Op.of(3, .shl_eq) else if (c1 == '<') Op.of(2, .shl) else if (c1 == '=') Op.of(2, .lt_eq) else Op.of(1, .lt),
            '>' => if (c1 == '>' and c2 == '=') Op.of(3, .shr_eq) else if (c1 == '>') Op.of(2, .shr) else if (c1 == '=') Op.of(2, .gt_eq) else Op.of(1, .gt),
            '+' => if (c1 == '+') Op.of(2, .plus_plus) else arith(c1, c2, .plus, .plus_percent, .plus_pipe, .plus_eq, .plus_percent_eq, .plus_pipe_eq),
            '-' => arith(c1, c2, .minus, .minus_percent, .minus_pipe, .minus_eq, .minus_percent_eq, .minus_pipe_eq),
            '*' => arith(c1, c2, .star, .star_percent, .star_pipe, .star_eq, .star_percent_eq, .star_pipe_eq),
            '/' => if (c1 == '=') Op.of(2, .slash_eq) else Op.of(1, .slash),
            '%' => if (c1 == '=') Op.of(2, .percent_eq) else Op.of(1, .percent),
            '&' => if (c1 == '=') Op.of(2, .amp_eq) else Op.of(1, .amp),
            '|' => if (c1 == '=') Op.of(2, .pipe_eq) else if (c1 == '|') Op.of(2, .pipe2) else Op.of(1, .pipe),
            '^' => if (c1 == '=') Op.of(2, .caret_eq) else Op.of(1, .caret),
            else => null,
        };
    }

    // 代码里（含洞里）的一个记号
    fn code_token(self: *Lexer) mem.Error!void {
        const in_hole = self.top().mode == .hole;
        try self.skip_trivia(in_hole);
        if (self.pos >= self.len()) return;
        if (in_hole and self.top().mode != .hole) return; // 洞没配上，已经回到代码
        const start = self.pos;
        const c = self.s[self.pos];
        if (in_hole) {
            const t = self.top();
            if (c == '}' and t.depth == 0) {
                try self.emit(.hole_end, start, start + 1);
                self.pos += 1;
                self.pop_mode();
                return;
            }
            if (c == ':' and t.depth == 0) { // 格式：到洞结束都原样交给格式化
                self.pos += 1;
                const spec = self.pos;
                while (self.pos < self.len() and self.s[self.pos] != '}' and self.s[self.pos] != '\n') self.pos += 1;
                return self.emit(.format_spec, spec, self.pos);
            }
            if (c == '(' or c == '[' or c == '{' or (c == '.' and self.peek(1) == '{')) {
                t.depth += 1; // .{ 是一个记号（结构体字面量），也开一层
            } else if ((c == ')' or c == ']' or c == '}') and t.depth > 0) {
                t.depth -= 1;
            }
        }
        if (is_ident_start(c)) return self.identifier();
        if (c >= '0' and c <= '9') return self.number();
        if (c == '"') return self.string_lit();
        if (c == '\'') return self.char_lit();
        if (c == '@') return self.prefixed(.annotation, '@');
        if (c == '#') return self.prefixed(.builtin, '#');
        if (c == '$') {
            if (self.peek(1) == '"') {
                try self.emit(.istring_begin, start, start + 2);
                self.pos += 2;
                return self.push_mode(.istring);
            }
            if (self.peek(1) == '\\' and self.peek(2) == '\\') {
                try self.emit(.istring_begin, start, start + 3);
                self.pos += 3;
                return self.push_mode(.istring_ml);
            }
            return self.prefixed(.infer, '$');
        }
        if (c == '\\' and self.peek(1) == '\\') {
            while (self.pos < self.len() and self.s[self.pos] != '\n') self.pos += 1;
            const end = if (self.pos > start and self.s[self.pos - 1] == '\r') self.pos - 1 else self.pos;
            return self.emit(.ml_string_line, start, end);
        }
        if (c == '`') {
            self.pos += 1;
            while (self.pos < self.len() and self.s[self.pos] != '`' and self.s[self.pos] != '\n') self.pos += 1;
            if (self.peek(0) != '`' or self.pos == start + 1) {
                try self.error_text("L002", start, self.pos, "unterminated or empty `quoted` identifier");
                return self.emit(.invalid, start, self.pos);
            }
            self.pos += 1;
            return self.emit(.identifier, start, self.pos);
        }
        if (self.op()) |o| {
            self.pos += o.len;
            return self.emit(o.kind, start, self.pos);
        }
        // 别的字符：多半是全角标点或者写在代码里的中文；连着的非 ASCII 字符合成一条错误
        const n = utf8_len(self.s[self.pos..]);
        if (n > 1) {
            const first = decode_codepoint(self.s[self.pos..], n);
            var end = start + n;
            while (end < self.len() and self.s[end] >= 0x80) {
                const m = utf8_len(self.s[end..]);
                if (m == 0) break;
                end += m;
            }
            try self.error_at("L001", start, end, try fmt.alloc_print(self.diags.a, $"unexpected character U+{first:04X} '{self.s[start..end]}' (identifiers are ASCII; Chinese goes in comments and strings)"));
            self.pos = end;
            return self.emit(.invalid, start, end);
        }
        const shown = [_]u8{if (c >= 0x20 and c < 0x7F) c else '?'};
        try self.error_at("L001", start, start + 1, try fmt.alloc_print(self.diags.a, $"unexpected character '{shown[0..]}'"));
        self.pos += if (n != 0) n else 1;
        try self.emit(.invalid, start, self.pos);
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
    var e = line_begin;
    while (e < text.len and text[e] != '\n') e += 1;
    var b = line_begin;
    while (b < e and (text[b] == ' ' or text[b] == '\t' or text[b] == '\r')) b += 1;
    while (e > b and (text[e - 1] == ' ' or text[e - 1] == '\t' or text[e - 1] == '\r')) e -= 1;
    const t = text[b..e];
    return if (t == "//*") .open else if (t == "*//") .close else .none;
}

// 开头那一行从 open_line 起：配对的 *// 那一行里 *// 后面的位置；没关上是 null
pub fn block_comment_end(text: []const u8, open_line: u32) ?u32 {
    var depth: u32 = 0;
    var ls = open_line;
    while (ls < text.len) {
        var le = ls;
        while (le < text.len and text[le] != '\n') le += 1;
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

// 转储：一行一个记号“种类 起 止”（前面有换行的加“ nl”），然后一行一条诊断“! 编号 起 止 说明”（同 C 接口的 bs_lex，对照用）
pub fn dump(a: mem.Allocator, text: []const u8) mem.Error![]u8 {
    var diags = Diags{ .a };
    defer diags.deinit();
    const toks = try lex(a, text, &diags);
    defer mem.free(a, toks);
    var out: List(u8) = .{};
    errdefer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    for (toks) |t| {
        w.writer().print($"{t.kind} {t.begin} {t.end}{if (t.newline_before) " nl" else ""}\n") catch return error.out_of_memory;
    }
    for (diags.list.items) |d| {
        w.writer().print($"! {d.code} {d.begin} {d.end} {d.message}\n") catch return error.out_of_memory;
    }
    return out.to_owned_slice(a);
}

// ---------------------------------------------------------------- 测试

// 对照的测试用：仓库里的 .bsl（std、用例、selfhost、engine、editors）；here 是调用方的 #src().file（在 selfhost/syntax/ 下，
// 相对编译时的当前目录，测试也在那里跑）
pub fn repo_files(a: mem.Allocator, here: []const u8, files: *List([]const u8)) !void {
    var cut: usize = 0;
    for (here, 0..) |ch, i| {
        if (ch == '/' or ch == '\\') cut = i + 1;
    }
    const dir: []const u8 = if (cut > 0) here[0..cut] else "./";
    for ([_][]const u8{ "std", "tests", "selfhost", "engine", "editors" }) |sub| try collect(a, try fmt.alloc_print(a, $"{dir}../../{sub}"), files);
    try #expect(files.items.len > 250); // 2026-12-11 是 306 个：少得多就是没找对地方
}

import std.core.io.process;
import std.core.log;
import std.core.testing;
import ..capi;

// 开头的注释里写了 // #stage0: syntax：用了 C++ 版的第 0 级分析不了的语法（带类型的模糊测试输入……），词法、语法、文档、格式化的对照不拿它比
pub fn stage0_syntax(text: []const u8) bool {
    var it = text.lines();
    while (it.next()) |l| {
        if (!l.starts_with("//")) return false;
        if (l.starts_with("// #stage0: syntax")) return true;
    }
    return false;
}

// 两边的转储一样；不一样时打出第一行不一样的（name 是文件名或者用例的说明）
fn same(a: mem.Allocator, cc: *const capi.Compiler, name: []const u8, text: []const u8) !bool {
    const mine = try dump(a, text);
    defer mem.free(a, mine);
    const theirs = try cc.lex_dump(a, text);
    defer mem.free(a, theirs);
    return same_dump(name, mine, theirs);
}

// 对照的测试用（语法的也用）：两份转储一样；不一样时打出第一行不一样的
pub fn same_dump(name: []const u8, mine: []const u8, theirs: []const u8) bool {
    if (mine == theirs) return true;
    var i: usize = 0;
    var line: usize = 0;
    while (i < mine.len and i < theirs.len and mine[i] == theirs[i]) : (i += 1) {
        if (mine[i] == '\n') line = i + 1;
    }
    var e1 = line;
    while (e1 < mine.len and mine[e1] != '\n') e1 += 1;
    var e2 = line;
    while (e2 < theirs.len and theirs[e2] != '\n') e2 += 1;
    log.err($"{name}: basalt '{mine[line..e1]}', C++ '{theirs[line..e2]}'");
    return false;
}

// 对照的测试用：path 下（递归）的 .bsl，跳过构建的产物、node_modules 和隐藏的目录
pub fn collect(a: mem.Allocator, path: []const u8, out: *List([]const u8)) !void {
    const entries = try io.blocking().read_dir(a, path);
    for (entries) |e| {
        if (e.name[0] == '.' or e.name == "basalt-out" or e.name == "node_modules" or e.name == "build") continue;
        const full = try fmt.alloc_print(a, $"{path}/{e.name}");
        if (e.is_dir) {
            try collect(a, full, out);
        } else if (e.name.len > 4 and e.name[e.name.len - 4 ..] == ".bsl") {
            try out.push(a, full);
        }
    }
}

test "自举的词法：仓库里的每个 .bsl（整个、截在三分之一和三分之二处）都和 C++ 版切得一样：记号、位置、换行、诊断" {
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
    try repo_files(al, #src().file, &files);
    var bad: u32 = 0;
    for (files.items) |f| {
        const text = try io.read_file(io.blocking(), al, f);
        if (stage0_syntax(text)) continue; // C++ 版的第 0 级分析不了的语法
        if (!(try same(al, &cc, f, text))) bad += 1;
        // 截在中间：没关上的字符串、注释、洞，半个 UTF-8 字符
        if (!(try same(al, &cc, f, text[0 .. text.len / 3]))) bad += 1;
        if (!(try same(al, &cc, f, text[0 .. text.len * 2 / 3]))) bad += 1;
    }
    try #expect(bad == 0);
}

test "自举的词法：各种写错的、边上的写法和 C++ 版一样" {
    const a = testing.allocator();
    const lib = try process.env_var(a, "BASALT_LIB");
    if (lib == null) return;
    mem.free(a, lib.?);
    var cc = try capi.Compiler.load(a);
    defer cc.deinit();
    const cases = [_][]const u8{
        "pub const x: u32 = 10_000;", "where from test `error` Self", "a.? b.* c?.d .{ 0..n 1..=n ... <<|= +%= || | ?.. *| -|= +%",
        "0xFF_FF 1.5e3 2e-8 0x1.8p3 1..n 16px 1__0 1_ 0b102 0o7.5 0x1p 1e 0x_1 1._5 0b",
        "$\"按 {Kbd(\"Ctrl N\")} 新建 {n:.2}{{x}}\" $\"a } b\" $\"{f(.{ 1 })}\"",
        "$\"{a\nb}\" $\"open", "$\\\\ x {y} }}\n$\\\\ {z", "$\"{$\"{$\"{1}\"}\"}\"",
        "'a' '' 'ab' '\\u{1F600}' '\\u{D800}' '\\u{110000}' '\\u{}' '\\u1' '\\x4' '\\q' '中' '\n",
        "\"a\\n\\t\\\\\\\"\\0\\x41\" \"\\", "@ann @ # #b $ $x $1", "` ` `a b` ``",
        "a\r\nb\rc\td", "\xEF\xBB\xBFx", "x \xFF y", "x \xC3", "中文 ，。 x", "\x01 ~",
        "a\n  //*\n外\n  //*\n\t里 /* */\n  *//\n还在外\n*//\nb\n//* 只是行注释\nc", "a\n//*\n没关上\n//*\n*//\n",
        "$\"{ //*\n*//\n}\"", "\\\\ line\r\n\\\\", "x // 注释\n/// 文档\ny", "",
    };
    var bad: u32 = 0;
    for (cases) |c| {
        if (!(try same(a, &cc, c, c))) bad += 1;
    }
    try #expect(bad == 0);
}

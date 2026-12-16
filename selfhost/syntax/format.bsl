//*
格式化（第十三批“自举”的 ③ 的第三步）：照 C++ 版的 compiler/syntax/format.cpp 改写，只有一种格式、只动空白——
记号之间的空格按记号的种类和它在语法树里的角色定、缩进 4 个空格（按没关上的括号和续行算）、连续的空行并成一行、
去掉行尾空白、文件结尾一个换行、BOM 去掉、CRLF 换成 LF；换行和注释照原样留。格式化完再切一遍词和原文比：记号、换行的位置、
注释都得一样，不一样（格式化器的错）就不给结果，绝不改坏代码。包里的测试把仓库里每个 .bsl 两边都格式化一遍、逐字节比到全一样
（C 接口的 bs_format 给 C++ 版的）。

    const out = format.format(a, text) catch |err| return err; // 有语法错、格式化器的错是 null；结果归调用方 mem.free
*//

import std.core.mem;
import std.core.collections.{List};
import .lexer.{Tok, Token, Diags, block_mark, block_comment_end};
import .ast.{Node, Capture, InitItem, Module};
import .lexer;
import .ast;
import .parser;

const Role = enum(u8) {
    none,
    prefix, // 前缀运算符：-x、&x、!x、*T、?T、anyerror!T（任何错误）
    tight, // 两边不留空格的二元运算符：E!T
    init_brace, // T{ … }、error{ … } 的 {：前面不留空格
    call_paren, // 调用的 (：前面不留空格
    capture_open, // |x| 的第一个 |
    capture_close, // |x| 的第二个 |
    type_close, // []T、[N]T、[*]T 的 ]：后面紧贴元素类型
    index, // 下标、切片的 [：前面不留空格
    cond_close, // if / while / for / switch 条件的 )：后面是新的表达式
    name_part, // fn operator==( 里名字的一部分：紧贴前面
    membership, // in 后即使跟 (、[ 或 .名字也要空格
    spaced_range, // 两边留空格的 ..：界是中缀表达式时（xs[at .. at + n]）
    import_group, // import std.core.{ … } 的 .{：紧贴前面的路径
    import_rel, // import .helper / ..x 的第一个点：前面空一格
};

// 没关上的括号
const Open = struct {
    kind: Tok,
    indent: u32, // 它所在那一行的缩进
    code_line: u32, // 它所在的代码行（第几行代码，注释行不算）
};

// 两个记号之间的一个注释：原文里的 [begin, end)
const Comment = struct {
    begin: u32,
    end: u32,
    newlines: u32, // 和前一个东西（记号或注释）之间的换行数
    spaces: u32, // 同一行时前面的空格数
};

const npos: usize = ~(0 as usize);

fn trim_right(s: []const u8) []const u8 {
    var e = s.len;
    while (e > 0 and (s[e - 1] == ' ' or s[e - 1] == '\t' or s[e - 1] == '\r')) e -= 1;
    return s[0..e];
}

// 两个记号之间的空白和注释（注释不出记号）；after 是最后一个东西到下一个记号之间的换行数
fn gap_scan(a: mem.Allocator, text: []const u8, from: u32, to: u32, out: *List(Comment), after: *u32) mem.Error!void {
    var newlines: u32 = 0;
    var spaces: u32 = 0;
    var i = from;
    while (i < to) {
        const ch = text[i];
        if (ch == '\n') {
            newlines += 1;
            spaces = 0;
            i += 1;
        } else if (ch == '/' and i + 1 < to and text[i + 1] == '/') {
            var bol = i;
            while (bol > 0 and text[bol - 1] != '\n') bol -= 1;
            if (block_mark(text, bol) == .open) { // //* … *// 的块（能嵌套）：整块是一个，里面的换行不算
                const e = if (block_comment_end(text, bol)) |x| #min(x, to) else to;
                out.push(a, .{ .begin = i, .end = e, .newlines, .spaces }) catch |err| return err;
                newlines = 0;
                spaces = 0;
                i = e;
                continue;
            }
            var end = i;
            while (end < to and text[end] != '\n') end += 1;
            const trimmed = trim_right(text[i..end]);
            out.push(a, .{ .begin = i, .end = i + (trimmed.len as u32), .newlines, .spaces }) catch |err| return err;
            newlines = 0;
            spaces = 0;
            i = end;
        } else {
            if (ch == ' ') spaces += 1;
            i += 1;
        }
    }
    after.* = newlines;
}

// 比较用的注释：各行去掉行尾空白，续行去掉缩进（多行的注释跟着代码重新缩进）
fn comment_key(a: mem.Allocator, text: []const u8, out: *List(u8)) mem.Error!void {
    var first = true;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= text.len) : (i += 1) {
        if (i < text.len and text[i] != '\n') continue;
        var l = text[start..i];
        if (!first) {
            out.push(a, '\n') catch |err| return err;
            var k: usize = 0;
            while (k < l.len and l[k] == ' ') k += 1;
            l = l[k..];
        }
        out.append_slice(a, trim_right(l)) catch |err| return err;
        first = false;
        start = i + 1;
    }
}

// 单独的 .名字（同名字段的简写，或者枚举字面量）
fn is_enum_lit(n: ?*const Node) bool {
    const x = n orelse return false;
    return x.data == .enum_lit;
}

fn is_open(k: Tok) bool {
    return k == .l_paren or k == .l_bracket or k == .l_brace or k == .dot_brace;
}

fn is_close(k: Tok) bool {
    return k == .r_paren or k == .r_bracket or k == .r_brace;
}

fn infix(n: ?*const Node) bool {
    const x = n orelse return false;
    return x.data == .binary or x.data == .as_expr or x.data == .catch_expr or x.data == .in_expr;
}

const Formatter = struct {
    a: mem.Allocator,
    text: []const u8,
    t: []Token,
    role: []Role,
    snug: []bool,
    out: List(u8) = .{},
    stack: List(Open) = .{},
    code_line: u32 = 0, // 已经开始的代码行数
    indent: u32 = 0, // 当前代码行的缩进
    orig_indent: u32 = 0, // 当前代码行在原文里的缩进
    cont: bool = false, // 当前代码行是续行
    last: usize = npos, // 最后输出的记号
    after_open: bool = false,

    fn deinit(self: *Formatter) void {
        self.out.deinit(self.a);
        self.stack.deinit(self.a);
    }

    fn run(self: *Formatter, m: *const Module) mem.Error![]u8 {
        var nodes: List(*Node) = .{};
        const outcome: mem.Error![]u8 = finish: {
            for (m.decls) |d| (ast.walk(self.a, d, &nodes) catch |err| break :finish err);
            for (nodes.items) |n| self.mark(n);
            self.operator_names();
            var from: u32 = if (self.text.starts_with("\xEF\xBB\xBF")) 3 else 0; // BOM 不要
            var i: usize = 0;
            while (i < self.t.len) : (i += 1) {
                const fresh = self.emit_gap(from, i) catch |err| break :finish err;
                if (self.kind(i) == .eof) break;
                if (!fresh and self.last != npos) (self.spaces(self.space_before(i)) catch |err| break :finish err);
                const j = if (self.kind(i) == .istring_begin) self.istring_end(i) else i;
                self.out.append_slice(self.a, self.text[self.t[i].begin..self.t[j].end]) catch |err| break :finish err;
                const k = self.kind(i);
                if (is_open(k)) {
                    self.stack.push(self.a, .{ .kind = k, .indent = self.indent, .code_line = self.code_line }) catch |err| break :finish err;
                } else if (is_close(k) and self.stack.items.len > 0) {
                    self.stack.items = self.stack.items[0..^1];
                }
                self.after_open = is_open(k);
                self.last = j;
                from = self.t[j].end;
                i = j;
            }
            self.out.push(self.a, '\n') catch |err| break :finish err;
            if (self.out.items.len == 1) self.out.clear(); // 空文件还是空的
            break :finish self.out.to_owned_slice(self.a);
        };
        nodes.deinit(self.a);
        return outcome;
    }

    fn kind(self: *const Formatter, i: usize) Tok {
        return self.t[i].kind;
    }

    // 第一个 begin >= offset 的记号
    fn lower_bound(self: *const Formatter, offset: u32) usize {
        var lo: usize = 0;
        var hi = self.t.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.t[mid].begin < offset) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    // 位置正好是记号开头的那个记号；不是的话 npos
    fn at(self: *const Formatter, offset: u32) usize {
        const i = self.lower_bound(offset);
        return if (i < self.t.len and self.t[i].begin == offset) i else npos;
    }

    // offset 以后的第一个记号是 k 时返回它，不然 npos
    fn next_is(self: *const Formatter, offset: u32, k: Tok) usize {
        const i = self.lower_bound(offset);
        return if (i < self.t.len and self.t[i].kind == k) i else npos;
    }

    // 同上，先跳过闭合的 )：加了括号的基址（(p as [*]T)[0..n]）的 span 不含括号
    fn after_parens(self: *const Formatter, offset: u32, k: Tok) usize {
        var i = self.lower_bound(offset);
        while (i < self.t.len and self.t[i].kind == .r_paren) i += 1;
        return if (i < self.t.len and self.t[i].kind == k) i else npos;
    }

    // offset 起第一个 k（关键字前面可能有标签、属性）
    fn first_from(self: *const Formatter, offset: u32, k: Tok) usize {
        var i = self.lower_bound(offset);
        while (i < self.t.len and self.t[i].kind != .eof) : (i += 1) {
            if (self.t[i].kind == k) return i;
        }
        return npos;
    }

    // 配对的闭括号
    fn matching(self: *const Formatter, i: usize) usize {
        var depth: u32 = 0;
        var k = i;
        while (k < self.t.len) : (k += 1) {
            if (is_open(self.kind(k))) {
                depth += 1;
            } else if (is_close(self.kind(k))) {
                depth -%= 1;
                if (depth == 0) return k;
            }
        }
        return self.t.len - 1;
    }

    fn set(self: *Formatter, i: usize, r: Role) void {
        if (i != npos and i < self.t.len) self.role[i] = r;
    }

    // 关键字后面的 ( … )：配对的 ) 不是操作数的结尾；返回它（没有是 npos）
    fn mark_cond(self: *Formatter, open: usize) usize {
        if (open == npos or open >= self.t.len or self.kind(open) != .l_paren) return npos;
        const close = self.matching(open);
        self.role[close] = .cond_close;
        return close;
    }

    // 列表只有一个按位置的元素：括号里不留空格（同 zig fmt；两个及以上的、.x = 的、同名字段的简写 .{ .x } 留）
    fn mark_snug(self: *Formatter, open: usize, items: []InitItem) void {
        if (open == npos or items.len != 1 or items[0].name.len > 0 or items[0].spread or is_enum_lit(items[0].value)) return;
        self.snug[open] = true;
        self.snug[self.matching(open)] = true;
    }

    // 捕获 |x|：open 是第一个 |，配对的 | 是这一层括号里的下一个
    fn mark_capture_from(self: *Formatter, open: usize) void {
        if (open == npos or self.kind(open) != .pipe) return;
        self.role[open] = .capture_open;
        var depth: u32 = 0;
        var k = open + 1;
        while (k < self.t.len) : (k += 1) {
            const x = self.kind(k);
            if (is_open(x)) {
                depth += 1;
            } else if (is_close(x) and depth > 0) {
                depth -= 1;
            } else if (x == .pipe and depth == 0) {
                self.role[k] = .capture_close;
                return;
            }
        }
    }

    // 捕获的 span 只是名字（或 .{ … }）：往前跳过 *，前面就是 |
    fn mark_capture(self: *Formatter, c: ?*const Capture) void {
        const cp = c orelse return;
        const i = self.at(cp.span.begin);
        if (i == npos or i == 0) return;
        var o = i - 1;
        if (self.kind(o) == .star and o > 0) o -= 1;
        self.mark_capture_from(o);
    }

    // 按语法树给记号定角色
    fn mark(self: *Formatter, n: *const Node) void {
        const b = n.span.begin;
        switch (n.data) {
            .if_expr => |x| {
                const i = self.at(b);
                _ = self.mark_cond(if (i == npos) npos else i + 1);
                self.mark_capture(x.capture);
                self.mark_capture(x.else_capture);
            },
            .while_loop => |x| {
                const k = self.first_from(b, .kw_while);
                const close = if (k == npos) npos else self.mark_cond(k + 1);
                if (close != npos and close + 2 < self.t.len and self.kind(close + 1) == .colon) _ = self.mark_cond(close + 2);
                self.mark_capture(x.capture);
            },
            .for_loop => |x| {
                var k = self.first_from(b, .kw_for);
                if (k != npos and k + 1 < self.t.len and self.kind(k + 1) == .kw_await) k += 1;
                if (k != npos and k + 1 < self.t.len and self.kind(k + 1) == .l_paren) {
                    _ = self.mark_cond(k + 1);
                    if (x.captures.len > 0) self.mark_capture(&x.captures[0]);
                } else if (x.operands.len > 0) {
                    const first = self.lower_bound(x.operands[0].span.begin);
                    if (first > 0) self.set(first - 1, .membership);
                }
            },
            .switch_expr => |x| {
                const k = self.first_from(b, .kw_switch);
                if (k != npos) _ = self.mark_cond(k + 1);
                for (x.prongs) |p| {
                    if (p.captures.len > 0) self.mark_capture(&p.captures[0]);
                }
            },
            .catch_expr => |x| self.mark_capture(x.capture),
            .test_decl => |x| if (x.fuzz.len > 0) self.mark_capture(x.fuzz[0].pattern),
            .lambda => self.mark_capture_from(self.at(b)),
            .index => |x| self.set(self.after_parens(x.base.span.end, .l_bracket), .index),
            .slice => |s| {
                const open = self.after_parens(s.base.span.end, .l_bracket);
                self.set(open, .index);
                if (open == npos or !(infix(s.lo) or infix(s.hi))) return;
                const close = self.matching(open);
                var depth: u32 = 0;
                var k = open + 1;
                while (k < close) : (k += 1) { // 这一层的 ..
                    const x = self.kind(k);
                    if (is_open(x)) {
                        depth += 1;
                    } else if (is_close(x)) {
                        depth -%= 1;
                    } else if ((x == .dot2 or x == .dot2_eq) and depth == 0) {
                        self.role[k] = .spaced_range;
                    }
                }
            },
            .in_expr => |x| self.set(self.lower_bound(x.op_span.end) - 1, .membership),
            .range => |r| {
                if (!infix(r.lo) and !infix(r.hi)) return;
                if (r.lo) |lo| self.set(self.next_is(lo.span.end, if (r.inclusive and !r.math) .dot2_eq else .dot2), .spaced_range);
            },
            .anon_init => |its| self.mark_snug(self.at(b), its),
            .typed_init => |x| {
                const brace = self.next_is(x.ty.span.end, .l_brace);
                self.set(brace, .init_brace);
                self.mark_snug(brace, x.items);
            },
            .import_decl => |imp| {
                const k = self.first_from(b, .kw_import);
                if (k == npos) return;
                if (imp.dots > 0 and k + 1 < self.t.len) self.role[k + 1] = .import_rel;
                var j = k + 1;
                while (j < self.t.len and self.kind(j) != .semicolon and self.kind(j) != .eof) : (j += 1) {
                    if (self.kind(j) != .dot_brace) continue;
                    if (j != k + 1) self.role[j] = .import_group; // import .{a, b} 的 .{ 是相对路径的头，前面空一格
                    self.snug[j] = true; // 导入的一组括号里不留空格
                    const close = self.matching(j);
                    self.snug[close] = true;
                    var m = j + 1; // operator∪：符号紧贴 operator
                    while (m + 1 < close) : (m += 1) {
                        if (self.kind(m) == .identifier and self.text[self.t[m].begin..self.t[m].end] == "operator") self.role[m + 1] = .name_part;
                    }
                    break;
                }
            },
            .unary => self.set(self.at(b), .prefix),
            .ptr_type => {
                const i = self.at(b);
                if (i == npos) return;
                if (self.kind(i) == .star or self.kind(i) == .star_star) {
                    self.role[i] = .prefix;
                } else if (self.kind(i) == .l_bracket) {
                    self.role[self.matching(i)] = .type_close; // [*]T
                }
            },
            .optional_type => self.set(self.at(b), .prefix),
            .error_union_type => |e| self.set(self.next_is(e.set.span.end, .bang), .tight),
            .call => |c| self.set(self.after_parens(c.callee.span.end, .l_paren), .call_paren),
            .slice_type, .array_type => {
                const i = self.at(b);
                if (i != npos and self.kind(i) == .l_bracket) self.role[self.matching(i)] = .type_close;
            },
            .error_set_type => |names| {
                const i = self.at(b);
                if (i == npos or i + 1 >= self.t.len or self.kind(i + 1) != .l_brace) return;
                self.role[i + 1] = .init_brace;
                if (names.len == 1) {
                    self.snug[i + 1] = true;
                    self.snug[self.matching(i + 1)] = true;
                }
            },
            else => {},
        }
    }

    // fn operator==( / operator[]( / operator[..]( / operator()( … 的名字紧贴着写
    fn operator_names(self: *Formatter) void {
        var k: usize = 1;
        while (k + 2 < self.t.len) : (k += 1) {
            if (self.kind(k - 1) != .kw_fn or self.kind(k) != .identifier or !(self.text[self.t[k].begin..self.t[k].end] == "operator")) continue;
            var last = k + 1; // 名字的最后一个记号
            if (self.kind(k + 1) == .l_bracket) {
                last = self.matching(k + 1);
            } else if (self.kind(k + 1) == .l_paren and self.kind(k + 2) == .r_paren) {
                last = k + 2;
            }
            var j = k + 1;
            while (j <= last and j < self.t.len) : (j += 1) self.role[j] = .name_part;
            if (last + 1 < self.t.len and self.kind(last + 1) == .l_paren) self.role[last + 1] = .call_paren;
        }
    }

    // 这个记号能结束一个操作数（后面的 - * & 是二元的、. 是成员、[ 是下标）
    fn operand_end(self: *const Formatter, i: usize) bool {
        return switch (self.kind(i)) {
            .identifier, .builtin, .infer, .int_lit, .float_lit, .char_lit, .string_lit, .ml_string_line, .istring_end, .r_brace, .dot_star,
            .dot_question, .dot_bang, .kw_true, .kw_false, .kw_null, .kw_undefined, .kw_unreachable, .kw_self_type, .kw_error => true,
            .r_bracket => self.role[i] != .type_close,
            .r_paren => self.role[i] != .cond_close,
            else => false,
        };
    }

    fn is_prefix(self: *const Formatter, i: usize) bool {
        return switch (self.kind(i)) {
            .minus, .minus_percent, .bang, .tilde, .amp, .star, .star_star, .question, .caret => { // **：类型里的两层指针
                if (self.role[i] == .prefix) return true;
                if (self.role[i] == .tight) return false;
                return i == 0 or !self.operand_end(i - 1); // 语法树没标到的（模式里的 *x）：前面不是操作数就是前缀
            },
            else => false,
        };
    }

    fn innermost_is(self: *const Formatter, k: Tok) bool {
        return self.stack.items.len > 0 and self.stack.items[^1].kind == k;
    }

    // 同一行上 i - 1 和 i 之间放几个空格
    fn space_before(self: *const Formatter, i: usize) u32 {
        const p = self.kind(i - 1);
        const k = self.kind(i);
        const pr = self.role[i - 1];
        const r = self.role[i];
        if (self.is_prefix(i - 1) or pr == .tight or r == .tight or r == .name_part or r == .import_group) return 0;
        if (r == .import_rel or pr == .membership) return 1;
        if (k == .comma or k == .semicolon) return 0;
        // break :blk 值、continue :sw 值：标签后面空一格（标签不是操作数，.done 不接在它上面）；break :outer; 照旧不空
        if (i >= 3 and p == .identifier and self.kind(i - 2) == .colon and (self.kind(i - 3) == .kw_break or self.kind(i - 3) == .kw_continue)) return 1;
        if (p == .comma or p == .semicolon) { // 多行的列表里对齐用的空格照原样（至少一个）
            const n = self.stack.items.len;
            return if (n > 0 and self.stack.items[n - 1].code_line < self.code_line) #max(self.t[i].begin - self.t[i - 1].end, 1) else 1;
        }
        if (r == .capture_close or pr == .capture_open) return 0;
        if (p == .l_paren or p == .l_bracket) return 0;
        if (k == .r_paren or k == .r_bracket) return 0;
        if (k == .r_brace) return if (p == .l_brace or p == .dot_brace or self.snug[i]) 0 else 1; // { … }，空的是 {}
        if (p == .l_brace or p == .dot_brace) return if (self.snug[i - 1]) 0 else 1;
        if (k == .l_brace) return if (r == .init_brace) 0 else 1;
        if (pr == .type_close) return 0; // []u8、[4]u32、[*]const T
        if (r == .spaced_range or pr == .spaced_range) return 1; // xs[at .. at + n]
        if (p == .dot2 or p == .dot2_eq or p == .dot3 or k == .dot2 or k == .dot2_eq or k == .dot3) return 0; // 0..n、1...5
        if (p == .dot or p == .question_dot) return 0;
        if (k == .dot and p == .annotation) return 0; // @orm.primary_key
        if (k == .dot or k == .dot_star or k == .dot_question or k == .dot_bang or k == .question_dot) return if (self.operand_end(i - 1)) 0 else 1; // a.b；= .red
        if (k == .l_paren) {
            if (p == .identifier and self.text[self.t[i - 1].begin..self.t[i - 1].end] == "where" and !(i >= 2 and self.t[i - 2].kind == .kw_fn)) return 1; // switch 分支的守卫 where (…)；fn where(…) 是函数名
            if (r == .call_paren or p == .identifier or p == .builtin or p == .annotation or p == .kw_union or p == .kw_enum or p == .kw_struct or p == .kw_pub) return 0;
            return 1; // if (、fn (、) (
        }
        if (r == .index) return 0; // 下标、切片
        if (k == .colon) {
            if (self.innermost_is(.l_bracket)) return 0; // [*:0]u8、[N:0]T
            // while (…) : (…)、while (it.next()) |x| : (…)、break :blk
            return if (p == .r_paren or pr == .capture_close or p == .kw_break or p == .kw_continue) 1 else 0;
        }
        if (p == .colon) {
            if (self.innermost_is(.l_bracket)) return 0;
            if (i >= 2 and (self.kind(i - 2) == .kw_break or self.kind(i - 2) == .kw_continue)) return 0;
            return 1;
        }
        return 1;
    }

    // 记号 i 结束一行时，下一行不是续行（语句、成员、元素到头了，或者开了括号）
    fn ends_line(self: *const Formatter, i: usize) bool {
        const k = self.kind(i);
        return k == .comma or k == .semicolon or is_open(k) or k == .r_brace;
    }

    // 原文里 offset 所在那一行的缩进
    fn orig_indent_at(self: *const Formatter, offset: u32) u32 {
        var b = offset;
        while (b > 0 and self.text[b - 1] != '\n') b -= 1;
        var n: u32 = 0;
        while (b + n < offset and self.text[b + n] == ' ') n += 1;
        return n;
    }

    // 以记号 i 开头的代码行缩进多少；cont 是它算不算续行
    fn line_indent(self: *const Formatter, i: usize, cont: *bool) u32 {
        cont.* = false;
        const n = self.stack.items.len;
        const top: ?Open = if (n > 0) self.stack.items[n - 1] else null;
        if (is_close(self.kind(i))) return if (top) |t| t.indent else 0;
        const base: u32 = if (top) |t| t.indent + 4 else 0;
        // 续行：上一行没把语句写完、最里面的括号不是上一行开的，并且写的人把它缩进了（或者接着上一个续行）
        const opened_here = if (top) |t| t.code_line == self.code_line else false;
        if (self.last != npos and !self.ends_line(self.last) and !opened_here) {
            const orig = self.orig_indent_at(self.t[i].begin);
            cont.* = orig > self.orig_indent or (self.cont and orig >= self.orig_indent);
        }
        return base + (if (cont.*) 4 else 0);
    }

    fn spaces(self: *Formatter, n: u32) mem.Error!void {
        for (0..n) |_| (self.out.push(self.a, ' ') catch |err| return err);
    }

    // 一个注释（原文里的 [begin, end)）：//* … *// 的块，后面的行跟着 //* 那一行挪了多少列就挪多少（只动开头的空格，
    // 写在最左边的正文不往左挪），各行去掉行尾空白
    fn comment(self: *Formatter, begin: u32, end: u32) mem.Error!void {
        const body = self.text[begin..end];
        if (body.index_of_byte('\n') == null) {
            self.out.append_slice(self.a, trim_right(body)) catch |err| return err;
            return;
        }
        var bol = begin;
        while (bol > 0 and self.text[bol - 1] != '\n') bol -= 1;
        var col = self.out.items.len;
        while (col > 0 and self.out.items[col - 1] != '\n') col -= 1;
        const shift = ((self.out.items.len - col) as i64) - ((begin - bol) as i64);
        var first = true;
        var start: usize = 0;
        var i: usize = 0;
        while (i <= body.len) : (i += 1) {
            if (i < body.len and body[i] != '\n') continue;
            var l = trim_right(body[start..i]);
            if (!first) {
                self.out.push(self.a, '\n') catch |err| return err;
                var lead: usize = 0;
                while (lead < l.len and l[lead] == ' ') lead += 1;
                if (l.len > 0) {
                    self.spaces(#max((lead as i64) + shift, 0) as u32) catch |err| return err;
                    l = l[lead..];
                }
            }
            self.out.append_slice(self.a, l) catch |err| return err;
            first = false;
            start = i + 1;
        }
    }

    // 另起一行（newlines 是原文里的换行数，多的并成一个空行）；next 是这一行之后（或这一行开头）的记号
    fn new_line(self: *Formatter, newlines: u32, next: usize, comment_line: bool) mem.Error!void {
        if (self.out.items.len > 0) { // 括号刚开的下一行、括号要关的上一行不留空行
            const blank = newlines >= 2 and !self.after_open and (comment_line or !is_close(self.kind(next)));
            self.out.append_slice(self.a, if (blank) "\n\n" else "\n") catch |err| return err;
        }
        if (comment_line) self.after_open = false;
        var cont = false;
        var indent = self.line_indent(next, &cont);
        if (comment_line) {
            if (is_close(self.kind(next))) indent += 4; // 块里最后的注释跟着块里的缩进
        } else {
            self.code_line += 1;
            self.indent = indent;
            self.cont = cont;
            self.orig_indent = self.orig_indent_at(self.t[next].begin);
        }
        self.spaces(indent) catch |err| return err;
    }

    // 两个记号之间的注释和换行；返回下一个记号是不是另起一行
    fn emit_gap(self: *Formatter, from: u32, next: usize) mem.Error!bool {
        var after: u32 = 0;
        var cs: List(Comment) = .{};
        const outcome: mem.Error!bool = finish: {
            gap_scan(self.a, self.text, from, self.t[next].begin, &cs, &after) catch |err| break :finish err;
            for (cs.items) |c| {
                if (c.newlines == 0 and self.out.items.len > 0) {
                    self.spaces(#max(c.spaces, 1)) catch |err| break :finish err; // 行尾注释：空格照原样（至少一个）
                } else {
                    self.new_line(c.newlines, next, true) catch |err| break :finish err;
                }
                self.comment(c.begin, c.end) catch |err| break :finish err;
            }
            if ((after == 0 and self.out.items.len > 0) or self.kind(next) == .eof) break :finish false; // 文件尾：最后只补一个换行
            self.new_line(after, next, false) catch |err| break :finish err;
            break :finish true;
        };
        cs.deinit(self.a);
        return outcome;
    }

    // 一个插值字符串从开头到结尾的记号：里面（包括洞里的代码）照原样输出
    fn istring_end(self: *const Formatter, i: usize) usize {
        var depth: u32 = 0;
        var k = i;
        while (k < self.t.len) : (k += 1) {
            if (self.kind(k) == .istring_begin) {
                depth += 1;
            } else if (self.kind(k) == .istring_end) {
                depth -%= 1;
                if (depth == 0) return k;
            }
        }
        return self.t.len - 2;
    }
};

// 两份文本只差在空白：记号（种类、文字、前面有没有换行）和普通注释都一样
fn same_code(a: mem.Allocator, xt: []const u8, tx: []Token, yt: []const u8) mem.Error!bool {
    var d = Diags{ .a };
    const ty = lexer.lex(a, yt, &d) catch |err| { d.deinit(); return err; };
    if (d.list.items.len > 0 or tx.len != ty.len) { mem.free(a, ty); d.deinit(); return false; };
    var cx: List(Comment) = .{};
    var cy: List(Comment) = .{};
    var kx: List(u8) = .{};
    var ky: List(u8) = .{};
    const outcome: mem.Error!bool = finish: {
        for (0..tx.len) |i| {
            if (tx[i].kind != ty[i].kind or tx[i].newline_before != ty[i].newline_before) break :finish false;
            if (!(xt[tx[i].begin..tx[i].end] == yt[ty[i].begin..ty[i].end])) break :finish false;
            cx.clear();
            cy.clear();
            var ax: u32 = 0;
            var ay: u32 = 0;
            gap_scan(a, xt, if (i > 0) tx[i - 1].end else 0, tx[i].begin, &cx, &ax) catch |err| break :finish err;
            gap_scan(a, yt, if (i > 0) ty[i - 1].end else 0, ty[i].begin, &cy, &ay) catch |err| break :finish err;
            if (cx.items.len != cy.items.len) break :finish false;
            for (0..cx.items.len) |k| { // 行尾注释还在行尾、单独一行的还单独（文件开头的总是单独一行）
                const x_trailing = cx.items[k].newlines == 0 and (i > 0 or k > 0);
                const y_trailing = cy.items[k].newlines == 0 and (i > 0 or k > 0);
                kx.clear();
                ky.clear();
                comment_key(a, xt[cx.items[k].begin..cx.items[k].end], &kx) catch |err| break :finish err;
                comment_key(a, yt[cy.items[k].begin..cy.items[k].end], &ky) catch |err| break :finish err;
                if (!(kx.items == ky.items) or x_trailing != y_trailing) break :finish false;
            }
        }
        break :finish true;
    };
    ky.deinit(a);
    kx.deinit(a);
    cy.deinit(a);
    cx.deinit(a);
    mem.free(a, ty);
    d.deinit();
    return outcome;
}

// 格式化 text：有语法错的、格式化完记号或注释对不上原文的（格式化器的错）是 null；结果从 a 分配
pub fn format(a: mem.Allocator, text: []const u8) mem.Error!?[]u8 {
    var arena = mem.Arena.init(a);
    const al = arena.allocator();
    var diags = Diags{ .a };
    const toks = lexer.lex(al, text, &diags) catch |err| { diags.deinit(); arena.deinit(); return err; };
    const m = parser.parse_tokens(al, text, toks, &diags);
    if (diags.list.items.len > 0) { diags.deinit(); arena.deinit(); return null; }; // 语法错的不格式化
    const role = mem.alloc(al, Role, toks.len + 1) catch |err| { diags.deinit(); arena.deinit(); return err; };
    for (role) |*r| r.* = .none;
    const snug = mem.alloc(al, bool, toks.len + 1) catch |err| { diags.deinit(); arena.deinit(); return err; };
    for (snug) |*s| s.* = false;
    var f = Formatter{ .a, .text, .t = toks, .role, .snug };
    const outcome: mem.Error!?[]u8 = finish: {
        const out = f.run(&m) catch |err| break :finish err;
        if (!(same_code(a, text, toks, out) catch |err| break :finish err)) {
            mem.free(a, out);
            break :finish null;
        }
        break :finish out;
    };
    f.deinit();
    diags.deinit();
    arena.deinit();
    return outcome;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

fn fmt_text(a: mem.Allocator, text: []const u8) anyerror![]u8 {
    return (format(a, text) catch |err| return err) orelse (mem.dupe(a, u8, "<format failed>") catch |err| return err);
}

test "自举的格式化：记号之间的空格、缩进、空行、注释、幂等（C++ 版的用例照搬）" {
    const a = testing.allocator();
    const cases = [_][2][]const u8{
        .{ "fn f()void{use(|n|=>n.xx,||=>1,|_|=>{return;});mask|=2;}", "fn f() void { use(|n| => n.xx, || => 1, |_| => { return; }); mask |= 2; }\n" },
        .{ "const   x=1+2*-3;", "const x = 1 + 2 * -3;\n" },
        .{ "fn f( a:u32,b : []const u8 )anyerror!void{return;}", "fn f(a: u32, b: []const u8) anyerror!void { return; }\n" },
        .{ "const p=Point{.x=1,.y=2};const q=.{1,2};const z=.{};const e=error{A,B};const o=.{x};", "const p = Point{ .x = 1, .y = 2 }; const q = .{ 1, 2 }; const z = .{}; const e = error{ A, B }; const o = .{x};\n" },
        .{ "fn h()u32{const v=blk:{break :blk 1;};return switch(c){.red=>v,else=>v-1};}", "fn h() u32 { const v = blk: { break :blk 1; }; return switch (c) { .red => v, else => v - 1 }; }\n" },
        .{ "fn f() void {\n  if (a) {\n        call(\n   1,\n   2,\n );\n  }\n  const total = a +\n      b;\n}\n", "fn f() void {\n    if (a) {\n        call(\n            1,\n            2,\n        );\n    }\n    const total = a +\n        b;\n}\n" },
        .{ "\n\n// 头\nconst a = 1;    // 行尾\n\n\n\nfn f() void {\n\n      // 说明\n  g();\n\n  // 最后\n\n}\n\n", "// 头\nconst a = 1;    // 行尾\n\nfn f() void {\n    // 说明\n    g();\n\n    // 最后\n}\n" },
        .{ "fn where(a:u32)void{}", "fn where(a: u32) void {}\n" }, // 上下文关键字当函数名：不当 switch 分支的守卫
        .{ "fn f(p:**u8,q:?**const T)u32{return 2**3+x|>g()+a∪b;}", "fn f(p: **u8, q: ?**const T) u32 { return 2 ** 3 + x |> g() + a ∪ b; }\n" }, // 类型里的 ** 是前缀，运算符的两边空格
        .{ "import m.{operator∪,  f};", "import m.{operator∪, f};\n" },
        .{ "", "" },
        .{ "const x = ;", "<format failed>" },
    };
    for (cases) |c| {
        const got = fmt_text(a, c[0]) catch |err| return err;
        #expect(got == c[1]) catch |err| { mem.free(a, got); return err; };
        const again = fmt_text(a, got) catch |err| { mem.free(a, got); return err; };
        if (!(c[1] == "<format failed>")) (#expect(again == got) catch |err| { mem.free(a, again); mem.free(a, got); return err; });
        mem.free(a, again);
        mem.free(a, got);
    }
}

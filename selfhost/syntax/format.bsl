//*
格式化：只有一种格式、只动空白——
记号之间的空格按记号的种类和它在语法树里的角色定、缩进 4 个空格（按没关上的括号和续行算）、连续的空行并成一行、
去掉行尾空白、文件结尾一个换行、BOM 去掉、CRLF 换成 LF；写的人换的行和注释照原样留。

超过 max_width 列的行（注释不算，汉字算两列）从最外层往里拆，拆完再排，到放得下为止（用户 2026-12-22 定要有换行的标准，规则自己定的）：
  一行里的几条语句、一行写完的语句块   每条语句一行
  方法链（两个以上的调用）             头和第一个调用留在原行，后面每个 .方法(…) 一行
  if (…) a else b                      else 前面换行（语句的 else 和 if 对齐）
  if / while / for (…) 一句            那一句换到下一行
  and / or、两边都长的比较和 catch     在它前面换行
  参数、字段、元素的列表               一项一行；没有字段名、lambda、{ … } 的排满再换行；最后一项是块或 .{ … } 时括号贴着走，不多缩一层
短的行不合并：写的人特意分开的照旧。拆不动的（长字符串）随它。

格式化完再切一遍词和原文比：记号、注释都得一样，换行只能多在自己拆的地方，不一样（格式化器的错）就不给结果，绝不改坏代码。

    const out = format.format(a, text) catch |err| return err; // 有语法错、格式化器的错是 null；结果归调用方 mem.free
*//

import std.core.mem;
import std.core.collections.{RawList};
import std.core.fmt;
import std.core.text.diff;
import .lexer.{Tok, Token, Diags, block_mark, block_comment_end};
import .ast.{Node, Capture, InitItem, Module};
import .lexer;
import .ast;
import .parser;

const Role = enum(u8) {
    none,
    prefix, // 前缀运算符：-x、&x、!x、*T、?T、!T
    init_brace, // T{ … } 的 {：前面不留空格
    call_paren, // 调用的 (：前面不留空格
    capture_open, // |x| 的第一个 |
    capture_close, // |x| 的第二个 |
    capture_comma, // |a, b| 里的逗号
    pattern_comma, // switch 分支 .a, .b => 里的逗号
    type_close, // []T、[N]T、[*]T 的 ]：后面紧贴元素类型
    index, // 下标、切片的 [：前面不留空格
    cond_open, // if / while 条件的 (
    cond_close, // if / while / for / switch 条件的 )：后面是新的表达式
    stmt_else, // 语句 if 的 else：另起一行时和 if 对齐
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
    pad: u32, // 里面的多缩几列：if (…) { 的条件换行时比语句块深一层，看得出哪里是条件
    item: Item = .{},
};

// 一层括号里（或者最外层）正在写的那一项：语句、元素、成员
const Item = struct {
    from: u32 = none32, // 它（或者 if 的后半句）开头那一行在原文里的缩进：后面的行比它深就是续行；none32 是还没换过行
    body: u32 = 0, // 写到 if (…) 换行后的那一句了：后面的续行跟着多缩一层
    hang: bool = false, // 跟在开括号后面写的（foo(a 换行 and b)）：从第一次换行起都和括号里的内容对齐，不再多缩一层
    broken: bool = false, // 自动拆过：写的人换的行跟着拆出来的对齐
};

// 两个记号之间的一个注释：原文里的 [begin, end)
const Comment = struct {
    begin: u32,
    end: u32,
    newlines: u32, // 和前一个东西（记号或注释）之间的换行数
    spaces: u32, // 同一行时前面的空格数
};

const npos: usize = ~(0 as usize);

/// 一行最多几列
pub const max_width: usize = 120;

const none32: u32 = ~(0 as u32);

fn trim_right(s: []const u8) []const u8 {
    var e = s.len;
    while (e > 0 and (s[e - 1] == ' ' or s[e - 1] == '\t' or s[e - 1] == '\r')) e -= 1;
    return s[0..e];
}

// 两个记号之间的空白和注释（注释不出记号）；after 是最后一个东西到下一个记号之间的换行数
fn gap_scan(a: mem.Allocator, text: []const u8, from: u32, to: u32, out: *RawList(Comment), after: *u32) void {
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
                out.push(a, .{ .begin = i, .end = e, .newlines, .spaces });
                newlines = 0;
                spaces = 0;
                i = e;
                continue;
            }
            var end = i;
            while (end < to and text[end] != '\n') end += 1;
            const trimmed = trim_right(text[i..end]);
            out.push(a, .{ .begin = i, .end = i + (trimmed.len as u32), .newlines, .spaces });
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
fn comment_key(a: mem.Allocator, text: []const u8, out: *RawList(u8)) void {
    var first = true;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= text.len) : (i += 1) {
        if (i < text.len and text[i] != '\n') continue;
        var l = text[start..i];
        if (!first) {
            out.push(a, '\n');
            var k: usize = 0;
            while (k < l.len and l[k] == ' ') k += 1;
            l = l[k..];
        }
        out.append_slice(a, trim_right(l));
        first = false;
        start = i + 1;
    }
}

// 单独的 .名字（同名字段的简写，或者枚举字面量）
fn is_enum_lit(n: ?*const Node) bool {
    const x = n ?? return false;
    return x.data == .enum_lit;
}

fn is_open(k: Tok) bool {
    return k == .l_paren or k == .l_bracket or k == .l_brace or k == .dot_brace;
}

fn is_close(k: Tok) bool {
    return k == .r_paren or k == .r_bracket or k == .r_brace;
}

// 这个记号接着前面的表达式写
fn joins(k: Tok) bool {
    return switch (k) {
        .dot, .question_dot, .kw_and, .kw_or, .kw_catch, .kw_else, .question2, .eq_eq, .bang_eq => true,
        else => false,
    };
}

fn infix(n: ?*const Node) bool {
    const x = n ?? return false;
    return x.data == .binary or x.data == .as_expr or x.data == .catch_expr or x.data == .in_expr;
}

const Formatter = struct {
    a: mem.Allocator,
    text: []const u8,
    t: []Token,
    role: []Role,
    snug: []bool,
    brk: []bool, // 超宽时在这个记号前面换行
    pair: []u32, // 括号配对的另一半
    outer: []u32, // 外面最近的开括号（none32 是没有）
    is_block: []bool, // 语句块的 {
    starts: []bool, // 一条语句的第一个记号
    body: []bool, // if / while / for (…) 后面不带 { } 的那一句的第一个记号
    pos: []u32, // 上一遍排完，每个记号在 out 里的开头、结尾
    stop: []u32,
    out: RawList(u8) = .{},
    stack: RawList(Open) = .{},
    code_line: u32 = 0, // 已经开始的代码行数
    indent: u32 = 0, // 当前代码行的缩进
    top: Item = .{}, // 最外层的
    last: usize = npos, // 最后输出的记号
    after_open: bool = false,

    fn deinit(self: *Formatter) void {
        self.out.deinit(self.a);
        self.stack.deinit(self.a);
    }

    fn run(self: *Formatter, m: *const Module) []u8 {
        var nodes: RawList(*Node) = .{};
        defer nodes.deinit(self.a);
        for d in m.decls { (ast.walk(self.a, d, &nodes)); }
        self.match_brackets();
        for n in nodes.items { self.mark(n); }
        self.operator_names();
        self.print();
        var rounds: usize = 0;
        while (rounds < 64 and self.wrap_long_lines()) : (rounds += 1) self.print(); // 一遍拆一层
        return self.out.to_owned_slice(self.a);
    }

    // 按现在定的换行排一遍，写进 out
    fn print(self: *Formatter) void {
        self.out.clear();
        self.stack.clear();
        self.code_line = 0;
        self.indent = 0;
        self.top = .{};
        self.last = npos;
        self.after_open = false;
        var from: u32 = if (self.text.starts_with("\xEF\xBB\xBF")) 3 else 0; // BOM 不要
        var i: usize = 0;
        while (i < self.t.len) : (i += 1) {
            const fresh = self.emit_gap(from, i);
            if (!fresh and self.after_open and self.stack.items.len > 0) self.stack.items[^1].item.hang = true;
            if (self.kind(i) == .eof) break;
            if (!fresh and self.last != npos) (self.spaces(self.space_before(i)));
            const j = if (self.kind(i) == .istring_begin) self.istring_end(i) else i;
            self.pos[i] = self.out.items.len as u32;
            self.out.append_slice(self.a, self.text[self.t[i].begin..self.t[j].end]);
            self.stop[i] = self.out.items.len as u32;
            const k = self.kind(i);
            if (is_open(k)) {
                self.stack.push(self.a, .{
                    .kind = k,
                    .indent = self.indent,
                    .code_line = self.code_line,
                    .pad = self.cond_pad(i)
                });
            } else if (is_close(k) and self.stack.items.len > 0) {
                self.indent = self.stack.items[^1].indent; // 后面再开的括号跟着这对括号开头的那一行缩进
                self.stack.items = self.stack.items[0..^1];
            }
            self.after_open = is_open(k);
            self.last = j;
            from = self.t[j].end;
            i = j;
        }
        self.out.push(self.a, '\n');
        if (self.out.items.len == 1) self.out.clear(); // 空文件还是空的
    }

    // if (…) 的条件里换行时，后面是 { 或者后半句另起一行的，多缩一层：和语句块、后半句分得开
    fn cond_pad(self: *const Formatter, open: usize) u32 {
        if (self.role[open] != .cond_open) return 0;
        const next = self.after_head(open);
        if (next >= self.t.len) return 0;
        return if (self.kind(next) == .l_brace or self.brk[next] or self.t[next].newline_before) 4 else 0;
    }

    // if / while 的条件（开括号在 open）和后面的捕获、: (…) 都过去以后的第一个记号
    fn after_head(self: *const Formatter, open: usize) usize {
        var i = self.pair[open] as usize + 1;
        while (i + 1 < self.t.len) {
            if (self.kind(i) == .colon and self.kind(i + 1) == .l_paren) {
                i = self.pair[i + 1] as usize + 1;
            } else if (self.kind(i) == .pipe) {
                i += 1;
                while (i + 1 < self.t.len and self.kind(i) != .pipe) i += 1;
                i += 1;
            } else break;
        }
        return i;
    }

    fn match_brackets(self: *Formatter) void {
        var open: RawList(u32) = .{};
        defer open.deinit(self.a);
        for i in [0..self.t.len) {
            self.pair[i] = none32;
            if (is_close(self.kind(i))) {
                if (open.pop()) |o| {
                    self.pair[i] = o;
                    self.pair[o] = i as u32;
                }
            }
            self.outer[i] = open.last() ?? none32;
            if (is_open(self.kind(i))) open.push(self.a, i as u32);
        }
    }

    // ------------------------------------------------------------ 拆超宽的行

    // 每个超宽的行拆一层；一个都没拆是 false
    fn wrap_long_lines(self: *Formatter) bool {
        var changed = false;
        var i: usize = 0;
        while (i < self.t.len and self.kind(i) != .eof) {
            const first = i;
            var last = i;
            var bol = self.pos[i] as usize;
            while (bol > 0 and self.out.items[bol - 1] != '\n') bol -= 1;
            while (true) { // 这一行的最后一个记号
                i = self.after(last);
                if (i >= self.t.len or self.kind(i) == .eof) break;
                if (self.out.items[self.stop[last]..self.pos[i]].index_of_byte('\n') != null) break;
                last = i;
            }
            if (self.out.items[self.pos[last]..self.stop[last]].index_of_byte('\n') != null) continue; // 跨行的字符串
            if (columns(self.out.items[bol..self.stop[last]]) > max_width) changed = self.split(first, last) or changed;
        }
        return changed;
    }

    // 下一个记号（插值字符串整个当一个）
    fn after(self: *const Formatter, i: usize) usize {
        return if (self.kind(i) == .istring_begin) self.istring_end(i) + 1 else i + 1;
    }

    fn break_at(self: *Formatter, i: usize) bool {
        if (self.brk[i]) return false;
        self.brk[i] = true;
        return true;
    }

    // [first, last] 是一行（或者一对括号里、都在这一行上的内容）：拆最外面的一层
    fn split(self: *Formatter, first: usize, last: usize) bool {
        var lo = first;
        while (lo < last and is_close(self.kind(lo))) lo += 1; // 开头关上面几行的
        const home = self.outer[lo];
        var hit = false;
        // 几条语句、一行写完的语句块
        var i = lo;
        while (i <= last) : (i = self.after(i)) {
            if (i > lo and self.starts[i] and self.outer[i] == home) hit = self.break_at(i) or hit;
        }
        if (hit) return true;
        i = lo;
        while (i <= last) : (i = self.after(i)) {
            if (self.outer[i] == home and self.is_block[i] and self.pair[i] <= last as u32)
                hit = self.open_block(i) or hit;
        }
        if (hit) return true;
        if (self.break_else(lo, last, home, true)) return true;
        i = lo + 1;
        while (i <= last) : (i = self.after(i)) {
            if (self.body[i] and self.outer[i] == home) return self.break_at(i);
        }
        // 已经拆开的列表里的一行：一项一行
        if (home != none32 and !self.is_block[home]) {
            if (self.break_items(lo, last, home, false)) return true;
            if (self.break_patterns(lo, last, home)) return true;
        }
        if (self.break_level(lo, last, home)) return true;
        if (self.open_widest(lo, last, home)) return true;
        // 到行尾还没关的括号（写的人在里面换过行）：先拆最里面的
        i = last;
        while (i > lo) {
            i -= 1;
            if (is_open(self.kind(i)) and !self.is_block[i] and self.pair[i] != none32 and self.pair[i] > last as u32) {
                if (self.split(i + 1, last)) return true;
            }
        }
        return self.break_operators(lo, last, home);
    }

    fn open_block(self: *Formatter, open: usize) bool {
        const close = self.pair[open] as usize;
        if (close == open + 1) return false;
        var hit = self.break_at(close);
        var i = open + 1;
        while (i < close) : (i = self.after(i)) {
            if (self.outer[i] == open as u32 and (i == open + 1 or self.starts[i])) hit = self.break_at(i) or hit;
        }
        return hit;
    }

    // 一对括号：几项的拆成几行，一项的往里找
    fn open_group(self: *Formatter, open: usize) bool {
        const close = self.pair[open] as usize;
        if (self.is_block[open]) return self.open_block(open);
        const inner = self.hugged(open, close);
        if (inner != npos and self.open_group(inner)) return true; // foo(a, .{ … })、foo(|x| => { … })：拆里面那对，外面的括号贴着
        if (self.break_items(open + 1, close - 1, open as u32, true)) {
            _ = self.break_at(close);
            return true;
        }
        if (self.break_level(open + 1, close - 1, open as u32)) return true;
        if (self.open_widest(open + 1, close - 1, open as u32)
                or self.break_operators(open + 1, close - 1, open as u32))
            return true;
        if (self.kind(open) == .l_paren or self.stop[close] < self.pos[open] + 40) return false;
        _ = self.break_at(open + 1); // T{ .x = 长的 }：里面拆不动，另起一行
        return self.break_at(close);
    }

    // 这一层的括号从最宽的开始试，拆得动一对就停
    fn open_widest(self: *Formatter, first: usize, last: usize, home: u32) bool {
        var limit: u32 = none32;
        while (true) {
            var best = npos;
            var width: u32 = 12; // 比这还窄的不值得拆
            var i = first;
            while (i <= last) : (i = self.after(i)) {
                if (self.outer[i] != home
                        or !is_open(self.kind(i))
                        or self.pair[i] > last as u32
                        or self.role[i] == .index)
                    continue;
                const end = self.stop[self.pair[i]];
                if (end < self.pos[i]) continue; // 里面已经换过行：两头是不同行上的列，比不了宽度
                const w = end - self.pos[i];
                if (w <= width or w >= limit) continue;
                width = w;
                best = i;
            }
            if (best == npos) return false;
            if (self.pair[best] != best as u32 + 1 and self.open_group(best)) return true;
            limit = width;
        }
    }

    // 最后一项以一对 { … } 结尾、紧挨着外面的闭括号，前面的几项放得下：给它的开括号
    fn hugged(self: *const Formatter, open: usize, close: usize) usize {
        if (self.kind(open) != .l_paren) return npos;
        if (!is_close(self.kind(close - 1))) return npos;
        const inner = self.pair[close - 1] as usize;
        if (inner == none32 as usize or inner <= open or self.outer[inner] != open as u32) return npos;
        if (self.kind(inner) != .l_brace and self.kind(inner) != .dot_brace) {
            var i = open + 1; // f(g(…))、f(try a.g(…))：整个就是一个调用
            while (i < inner) : (i += 1) {
                const k = self.kind(i);
                if (k != .identifier and k != .dot and k != .builtin and k != .kw_try) return npos;
            }
            return inner;
        }
        var bol = self.pos[inner] as usize;
        while (bol > 0 and self.out.items[bol - 1] != '\n') bol -= 1;
        return if (columns(self.out.items[bol..self.stop[inner]]) <= max_width) inner else npos;
    }

    fn items_in(self: *const Formatter, first: usize, last: usize, home: u32) usize {
        var n: usize = 1;
        var i = first;
        while (i <= last) : (i = self.after(i)) { if (self.comma_at(i, home) and i < last) n += 1; }
        return n;
    }

    // 这一层分隔几项的逗号（|a, b| 里的、switch 分支并列的模式之间的不算）
    fn comma_at(self: *const Formatter, i: usize, home: u32) bool {
        return self.outer[i] == home
            and self.kind(i) == .comma
            and self.role[i] != .capture_comma
            and self.role[i] != .pattern_comma;
    }

    // 一项一行；都是简单的（没有字段名、lambda、{ … }）时排满再换行。fresh：刚拆开的括号，第一项也另起一行
    fn break_items(self: *Formatter, first: usize, last: usize, home: u32, fresh: bool) bool {
        if (self.items_in(first, last, home) < 2) return false;
        var fill = true;
        var i = first;
        var from = first;
        while (i <= last) : (i = self.after(i)) {
            const k = self.kind(i);
            if (k == .l_brace or k == .dot_brace or k == .fat_arrow) fill = false;
            if (fresh and i == from and i + 2 <= last and (k == .dot and self.kind(i + 2) == .eq
                or self.kind(i + 1) == .colon and home != none32 and self.kind(home) == .l_brace)) fill = false; // .x = 1、struct 的 x: T
            if (self.comma_at(i, home)) from = self.after(i);
        }
        var hit = fresh and self.break_at(first);
        var bol = self.pos[first] as usize; // 现在这行从哪开始、已经排了多宽
        while (bol > 0 and self.out.items[bol - 1] != '\n') bol -= 1;
        var used = if (fresh) self.indent_of(bol) + 4 else columns(self.out.items[bol..self.pos[first]]);
        const start = if (fresh) used else self.indent_of(bol);
        from = first;
        i = first;
        while (i <= last) : (i = self.after(i)) {
            if (!self.comma_at(i, home) and i != last) continue;
            const w = columns(self.out.items[self.pos[from]..self.stop[i]]);
            if (from != first and (!fill or used + 1 + w > max_width)) {
                hit = self.break_at(from) or hit;
                used = start + w;
            } else {
                used += w + (if (from == first) 0 else 1);
            }
            from = self.after(i);
        }
        return hit;
    }

    // switch 的一个分支：并列的模式排满再换行
    fn break_patterns(self: *Formatter, first: usize, last: usize, home: u32) bool {
        var hit = false;
        var bol = self.pos[first] as usize;
        while (bol > 0 and self.out.items[bol - 1] != '\n') bol -= 1;
        const start = self.indent_of(bol);
        var from = bol + start; // 现在这行的内容从哪开始
        var item = first; // 现在这个模式
        var i = first;
        while (i <= last) : (i = self.after(i)) {
            const ends = self.outer[i] == home and (self.role[i] == .pattern_comma or self.kind(i) == .fat_arrow);
            if (!ends) continue;
            if (item != first and start + columns(self.out.items[from..self.stop[i]]) > max_width) {
                hit = self.break_at(item) or hit;
                from = self.pos[item];
            }
            if (self.kind(i) == .fat_arrow) break;
            item = self.after(i);
        }
        return hit;
    }

    fn indent_of(self: *const Formatter, bol: usize) usize {
        var n: usize = 0;
        while (self.out.items[bol + n] == ' ') n += 1;
        return n;
    }

    // 这一层的表达式：if … else 的 else → or / and → 两边都长的比较、catch、?? → 方法链
    fn break_level(self: *Formatter, first: usize, last: usize, home: u32) bool {
        return self.break_else(first, last, home, false)
            or self.break_logic(first, last, home)
            or self.break_compare(first, last, home)
            or self.break_chain(first, last, home);
    }

    // if (…) a else b：每个 else 前面换行；} else 的不动
    fn break_else(self: *Formatter, first: usize, last: usize, home: u32, stmt: bool) bool {
        var hit = false;
        var i = first;
        while (i <= last) : (i = self.after(i)) {
            if (i == first or self.kind(i) != .kw_else or self.outer[i] != home or (self.role[i] == .stmt_else) != stmt)
                continue;
            if (self.kind(i - 1) == .comma or self.kind(i + 1) == .fat_arrow or self.closes_then(i - 1)) continue;
            hit = self.break_at(i) or hit;
        }
        return hit;
    }

    // if (…) { … } 的 }
    fn closes_then(self: *const Formatter, i: usize) bool {
        if (self.kind(i) != .r_brace or self.pair[i] == none32 or self.pair[i] == 0 or !self.is_block[self.pair[i]])
            return false;
        const before = self.role[self.pair[i] - 1];
        return before == .cond_close or before == .capture_close;
    }

    // a == b、a catch b、a ?? b：两边都不短时在中间换行（一边是短的值时拆长的那边）
    fn break_compare(self: *Formatter, first: usize, last: usize, home: u32) bool {
        var i = first + 1;
        while (i < last) : (i = self.after(i)) {
            if (self.outer[i] != home) continue;
            switch (self.kind(i)) {
                .eq_eq, .bang_eq, .lt, .gt, .lt_eq, .gt_eq, .kw_catch, .question2 => {
                    if (self.pos[i] > self.pos[first] + 40 and self.stop[last] > self.pos[i] + 40)
                        return self.break_at(i);
                },
                else => {},
            }
        }
        return false;
    }

    // 这一层有 or 就在每个 or 前面换行，没有就在 and 前面
    fn break_logic(self: *Formatter, first: usize, last: usize, home: u32) bool {
        return self.break_before(first, last, home, .kw_or) or self.break_before(first, last, home, .kw_and);
    }

    fn break_before(self: *Formatter, first: usize, last: usize, home: u32, k: Tok) bool {
        var hit = false;
        var i = first;
        while (i <= last) : (i = self.after(i)) {
            if (i > first and self.kind(i) == k and self.outer[i] == home and !self.t[i + 1].newline_before)
                hit = self.break_at(i) or hit; // 写的人在 and 后面换了行的不动
        }
        return hit;
    }

    // 方法链：第一个调用以后的每个 .方法( 前面换行
    fn break_chain(self: *Formatter, first: usize, last: usize, home: u32) bool {
        var hit = false;
        var called = false; // 这条链里已经有过调用
        var i = first;
        while (i <= last) : (i = self.after(i)) {
            if (self.outer[i] != home) continue;
            const k = self.kind(i);
            if ((k == .dot or k == .question_dot) and i > first and self.operand_end(i - 1)) {
                if (i + 2 <= last and self.role[i + 2] == .call_paren) {
                    if (called) hit = self.break_at(i) or hit;
                    called = true;
                }
            } else if (self.role[i] == .call_paren) {
                called = true;
            } else if (!is_close(k)
                    and k != .identifier
                    and k != .dot_star
                    and k != .dot_bang
                    and self.role[i] != .index) {
                called = false; // 运算符、逗号……：另一条链
            }
        }
        return hit;
    }

    // 别的都拆不了：在 catch、??、++、+ 这些前面换行
    fn break_operators(self: *Formatter, first: usize, last: usize, home: u32) bool {
        for k in ([_]Tok{ .kw_catch, .question2, .plus_plus, .plus, .minus, .pipe }) {
            var i = first;
            var hit = false;
            while (i <= last) : (i = self.after(i)) {
                if (i > first
                        and self.kind(i) == k
                        and self.outer[i] == home
                        and self.role[i] == .none
                        and !self.is_prefix(i))
                    hit = self.break_at(i) or hit;
            }
            if (hit) return true;
        }
        return false;
    }

    fn kind(self: *const Formatter, i: usize) Tok {
        return self.t[i].kind;
    }

    // 第一个 begin >= offset 的记号
    fn lower_bound(self: *const Formatter, offset: u32) usize {
        return self.t.partition_point(|x| => x.begin < offset);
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
        if (open == npos or items.len != 1 or items[0].name.len > 0 or items[0].spread or is_enum_lit(items[0].value))
            return;
        self.snug[open] = true;
        self.snug[self.matching(open)] = true;
    }

    // 当语句用的 if（else if 一路下去也是）：不带 { } 的后半句、和 if 对齐的 else
    fn mark_stmt_if(self: *Formatter, first: usize, whole: ast.If) void {
        var i = first;
        var x = whole;
        while (true) {
            self.mark_body(self.after_head(i + 1));
            const next = x.otherwise ?? return;
            var k = self.lower_bound(next.span.begin); // else 的那一句：往前找 else，中间只有捕获、左括号
            while (k > i and self.kind(k) != .kw_else) k -= 1;
            if (k == i) return;
            self.role[k] = .stmt_else;
            if (next.data != .if_expr or self.kind(k + 1) != .kw_if) return;
            i = k + 1;
            x = next.data.if_expr;
        }
    }

    // switch 的 { … } 里并列的模式之间的逗号；close 是条件的 )
    fn mark_patterns(self: *Formatter, close: usize) void {
        if (close == npos) return;
        var open = close + 1;
        while (open < self.t.len and self.kind(open) != .l_brace) open += 1;
        if (open >= self.t.len or self.pair[open] == none32) return;
        var pattern = true;
        var i = open + 1;
        while (i < self.pair[open] as usize) : (i = self.after(i)) {
            const k = self.kind(i);
            if (k == .r_brace
                    and self.pair[i] != none32
                    and self.outer[self.pair[i]] == open as u32
                    and self.kind(self.pair[i] - 1) == .fat_arrow)
                pattern = self.kind(i + 1) != .comma; // .a => { … } 后面可以没有逗号
            if (self.outer[i] != open as u32) continue;
            if (k == .fat_arrow) {
                pattern = false;
            } else if (k == .comma) {
                if (pattern) self.role[i] = .pattern_comma else pattern = true;
            }
        }
    }

    fn mark_body(self: *Formatter, i: usize) void {
        if (i < self.t.len and self.kind(i) != .l_brace) self.body[i] = true;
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
            } else if (x == .comma and depth == 0) {
                self.role[k] = .capture_comma;
            }
        }
    }

    // 捕获的 span 只是名字（或 .{ … }）：往前跳过 *，前面就是 |
    fn mark_capture(self: *Formatter, c: ?*const Capture) void {
        const cp = c ?? return;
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
            .block => |x| {
                const open = self.at(b);
                if (open == npos or self.kind(open) != .l_brace) return;
                self.is_block[open] = true;
                for s in x.stmts { // 语句的位置可能不含前面的属性、标签：退到上一条语句后面
                    var i = self.lower_bound(s.span.begin);
                    while (i > open + 1
                            and self.kind(i - 1) != .semicolon
                            and !(self.kind(i - 1) == .r_brace and self.outer[i - 1] == open as u32))
                        i -= 1;
                    if (i < self.t.len) self.starts[i] = true;
                }
            },
            .if_expr => |x| {
                const i = self.at(b);
                const close = self.mark_cond(if (i == npos) npos else i + 1);
                self.mark_capture(x.capture);
                self.mark_capture(x.else_capture);
                if (close == npos) return;
                self.role[i + 1] = .cond_open;
                if (self.starts[i]) self.mark_stmt_if(i, x);
            },
            .while_loop => |x| {
                const k = self.first_from(b, .kw_while);
                const close = if (k == npos) npos else self.mark_cond(k + 1);
                if (close != npos and close + 2 < self.t.len and self.kind(close + 1) == .colon)
                    _ = self.mark_cond(close + 2);
                self.mark_capture(x.capture);
                if (close == npos) return;
                self.role[k + 1] = .cond_open;
                self.mark_body(self.after_head(k + 1));
            },
            .for_loop => |x| {
                var body = self.lower_bound(x.body.span.begin);
                while (body > 0 and self.kind(body - 1) == .l_paren) body -= 1; // 加了括号的 span 不含括号
                self.mark_body(body);
                if (x.captures.len > 0 and x.operands.len > 0) {
                    const after = self.lower_bound(x.captures[^1].span.end);
                    if (after < self.t.len and self.kind(after) == .identifier) self.set(after, .membership);
                }
            },
            .switch_expr => |x| {
                const k = self.first_from(b, .kw_switch);
                if (k != npos) _ = self.mark_cond(k + 1);
                self.mark_patterns(if (k == npos) npos else self.next_is(x.operand.span.end, .r_paren));
                for p in x.prongs {
                    if (p.captures.len > 0) self.mark_capture(&p.captures[0]);
                }
            },
            .catch_expr => |x| self.mark_capture(x.capture),
            .defer_stmt => |x| self.mark_capture(x.capture),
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
            .binary => |x| if (x.op == .kw_is) self.set(self.lower_bound(x.op_span.end) - 1, .membership), // x is .circle r：is 后面的 . 不是取字段
            .range => |r| {
                if (!infix(r.lo) and !infix(r.hi)) return;
                if (r.lo) |lo| self.set(self.next_is(lo.span.end, .dot2), .spaced_range);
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
                        if (self.kind(m) == .identifier and self.text[self.t[m].begin..self.t[m].end] == "operator")
                            self.role[m + 1] = .name_part;
                    }
                    break;
                }
            },
            .unary => |u| {
                const at = self.at(b);
                if (u.op == .bang and at != npos and self.kind(at) != .bang) { // x is not .circle
                    if (u.operand.data is .binary x) return self.set(self.lower_bound(x.op_span.end), .membership);
                }
                self.set(at, .prefix);
            },
            .ptr_type => {
                const i = self.at(b);
                if (i == npos) return;
                if (self.kind(i) == .star or self.kind(i) == .star_star) {
                    self.role[i] = .prefix;
                } else if (self.kind(i) == .l_bracket) {
                    self.role[self.matching(i)] = .type_close; // [*]T
                }
            },
            .optional_type, .error_union_type => self.set(self.at(b), .prefix),
            .call => |c| self.set(self.after_parens(c.callee.span.end, .l_paren), .call_paren),
            .slice_type, .array_type => {
                const i = self.at(b);
                if (i != npos and self.kind(i) == .l_bracket) self.role[self.matching(i)] = .type_close;
            },
            else => {},
        }
    }

    // fn operator==( / operator[]( / operator[..]( / operator()( … 的名字紧贴着写
    fn operator_names(self: *Formatter) void {
        var k: usize = 1;
        while (k + 2 < self.t.len) : (k += 1) {
            if (self.kind(k - 1) != .kw_fn
                    or self.kind(k) != .identifier
                    or !(self.text[self.t[k].begin..self.t[k].end] == "operator"))
                continue;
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
            .identifier, .builtin, .infer, .int_lit, .float_lit, .char_lit, .string_lit, .ml_string_line, .istring_end,
            .r_brace, .dot_star,
            .dot_bang, .kw_true, .kw_false, .kw_null, .kw_undefined, .kw_unreachable, .kw_self_type, .kw_error => true,
            .r_bracket => self.role[i] != .type_close,
            .r_paren => self.role[i] != .cond_close,
            else => false,
        };
    }

    fn is_prefix(self: *const Formatter, i: usize) bool {
        return switch (self.kind(i)) {
            .minus, .minus_percent, .bang, .tilde, .amp, .star, .star_star, .question, .caret => { // **：类型里的两层指针
                if (self.role[i] == .prefix) return true;
                return i == 0 or !self.operand_end(i - 1); // 语法树没标到的（模式里的 *x）：前面不是操作数就是前缀
            },
            .question2 => self.role[i] == .prefix, // ??T：类型里的两层可空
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
        if (self.is_prefix(i - 1) or r == .name_part or r == .import_group) return 0;
        if (r == .import_rel or pr == .membership) return 1;
        if (k == .comma or k == .semicolon) return 0;
        // continue :sw 值，标签后空一格，避免把 .done 当成字段。
        if (i >= 3 and p == .identifier and self.kind(i - 2) == .colon and self.kind(i - 3) == .kw_continue) return 1;
        if (p == .comma or p == .semicolon) { // 多行的列表里对齐用的空格照原样（至少一个）
            const n = self.stack.items.len;
            return if (n > 0
                and self.stack.items[n - 1].code_line < self.code_line) #max(self.t[i].begin - self.t[i - 1].end, 1)
                else 1;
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
        if (k == .dot or k == .dot_star or k == .dot_bang or k == .question_dot)
            return if (self.operand_end(i - 1)) 0 else 1; // a.b；= .red
        if (k == .l_paren) {
            if (p == .identifier
                    and self.text[self.t[i - 1].begin..self.t[i - 1].end] == "where"
                    and !(i >= 2 and (self.t[i - 2].kind == .kw_fn or self.t[i - 2].kind == .dot)))
                return 1; // switch 分支的守卫 where (…)；fn where(…) 是函数名、x.where(…) 是方法（链式查询）
            if (r == .call_paren
                    or p == .identifier
                    or p == .builtin
                    or p == .annotation
                    or p == .kw_union
                    or p == .kw_enum
                    or p == .kw_struct
                    or p == .kw_pub)
                return 0;
            return 1; // if (、fn (、) (
        }
        if (r == .index) return 0; // 下标、切片
        if (k == .colon) {
            if (self.innermost_is(.l_bracket)) return 0; // [*:0]u8、[N:0]T
            // while (…) : (…)、while (it.next()) |x| : (…)、break :outer
            return if (p == .r_paren or pr == .capture_close or p == .kw_break or p == .kw_continue) 1 else 0;
        }
        if (p == .colon) {
            if (self.innermost_is(.l_bracket)) return 0;
            if (i >= 2 and (self.kind(i - 2) == .kw_break or self.kind(i - 2) == .kw_continue)) return 0;
            return 1;
        }
        return 1;
    }

    // 记号 i 开头的行另起一项（上一行把语句、成员、元素写完了，或者开了括号）
    fn starts_item(self: *const Formatter, i: usize) bool {
        if (self.last == npos) return true;
        const k = self.kind(self.last);
        if (k == .r_brace) return !self.brk[i] and !joins(self.kind(i)); // T{ … } 换行 .f()、} 换行 and …
        return k == .comma or k == .semicolon or is_open(k);
    }

    // 正在写的那一项
    fn item(self: *Formatter) *Item {
        return if (self.stack.items.len > 0) &self.stack.items[^1].item else &self.top;
    }

    // 原文里 offset 所在那一行的缩进
    fn orig_indent_at(self: *const Formatter, offset: u32) u32 {
        var b = offset;
        while (b > 0 and self.text[b - 1] != '\n') b -= 1;
        var n: u32 = 0;
        while (b + n < offset and self.text[b + n] == ' ') n += 1;
        return n;
    }

    // 以记号 i 开头的代码行缩进多少
    fn line_indent(self: *Formatter, i: usize) u32 {
        const n = self.stack.items.len;
        const top: ?Open = if (n > 0) self.stack.items[n - 1] else null;
        if (is_close(self.kind(i))) return if (top != null) top.indent else 0;
        const base: u32 = if (top != null) top.indent + 4 + top.pad else 0;
        return if (self.starts_item(i)) base else base + self.hanging(i);
    }

    // 记号 i 接着写这一项，多缩几列。写的人没缩进的照旧不缩
    fn hanging(self: *Formatter, i: usize) u32 {
        const it = self.item();
        if (self.role[i] == .stmt_else) return 0;
        if (self.body[i]) return 4;
        const deeper = if (it.broken or self.brk[i]) !it.hang
            else it.from != none32 and self.orig_indent_at(self.t[i].begin) > it.from;
        return it.body + (if (deeper) 4 else 0);
    }

    // 记号 i 开头的代码行排好了：记下这一项从哪开始、拆过没有
    fn track_item(self: *Formatter, i: usize) void {
        if (is_close(self.kind(i))) return;
        const it = self.item();
        const orig = self.orig_indent_at(self.t[i].begin);
        if (self.starts_item(i) or self.role[i] == .stmt_else) {
            it.* = .{ .from = orig };
        } else if (self.body[i]) {
            it.* = .{ .from = orig, .body = 4 };
        } else {
            if (it.from == none32) it.from = orig;
            if (self.brk[i]) it.broken = true;
        }
    }

    fn spaces(self: *Formatter, n: u32) void {
        for _ in [0..n) { (self.out.push(self.a, ' ')); }
    }

    // 一个注释（原文里的 [begin, end)）：//* … *// 的块，后面的行跟着 //* 那一行挪了多少列就挪多少（只动开头的空格，
    // 写在最左边的正文不往左挪），各行去掉行尾空白
    fn comment(self: *Formatter, begin: u32, end: u32) void {
        const body = self.text[begin..end];
        if (body.index_of_byte('\n') == null) {
            self.out.append_slice(self.a, trim_right(body));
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
                self.out.push(self.a, '\n');
                var lead: usize = 0;
                while (lead < l.len and l[lead] == ' ') lead += 1;
                if (l.len > 0) {
                    self.spaces(#max((lead as i64) + shift, 0) as u32);
                    l = l[lead..];
                }
            }
            self.out.append_slice(self.a, l);
            first = false;
            start = i + 1;
        }
    }

    // 另起一行（newlines 是原文里的换行数，多的并成一个空行）；next 是这一行之后（或这一行开头）的记号
    fn new_line(self: *Formatter, newlines: u32, next: usize, comment_line: bool) void {
        if (self.out.items.len > 0) { // 括号刚开的下一行、括号要关的上一行不留空行
            const blank = newlines >= 2 and !self.after_open and (comment_line or !is_close(self.kind(next)));
            self.out.append_slice(self.a, if (blank) "\n\n" else "\n");
        }
        if (comment_line) self.after_open = false;
        var indent = self.line_indent(next);
        if (comment_line) {
            if (is_close(self.kind(next))) indent += 4; // 块里最后的注释跟着块里的缩进
        } else {
            self.track_item(next);
            self.code_line += 1;
            self.indent = indent;
        }
        self.spaces(indent);
    }

    // 两个记号之间的注释和换行；返回下一个记号是不是另起一行
    fn emit_gap(self: *Formatter, from: u32, next: usize) bool {
        var after: u32 = 0;
        var cs: RawList(Comment) = .{};
        defer cs.deinit(self.a);
        gap_scan(self.a, self.text, from, self.t[next].begin, &cs, &after);
        for c in cs.items {
            if (c.newlines == 0 and self.out.items.len > 0) {
                self.spaces(#max(c.spaces, 1)); // 行尾注释：空格照原样（至少一个）
            } else {
                self.new_line(c.newlines, next, true);
            }
            self.comment(c.begin, c.end);
        }
        if ((after == 0 and !self.brk[next] and self.out.items.len > 0) or self.kind(next) == .eof) return false; // 文件尾：最后只补一个换行
        self.new_line(after, next, false);
        return true;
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

// 占几列：汉字、全角的算两列（同编辑器里的等宽字体）
fn columns(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const ch = s[i];
        const size: usize = if (ch < 0x80) 1 else if (ch < 0xe0) 2 else if (ch < 0xf0) 3 else 4;
        n += if (size >= 3 and !(ch == 0xe2)) 2 else 1; // E2 开头的是标点、箭头、制表符这些，窄的多
        i += size;
    }
    return n;
}

// 两份文本只差在空白：记号（种类、文字、前面有没有换行）和普通注释都一样
fn same_code(a: mem.Allocator, xt: []const u8, tx: []Token, brk: []const bool, yt: []const u8) bool {
    var d = Diags{ .a };
    defer d.deinit();
    const ty = lexer.lex(a, yt, &d);
    defer mem.free(a, ty);
    if (d.list.items.len > 0 or tx.len != ty.len) return false;
    var cx: RawList(Comment) = .{};
    defer cx.deinit(a);
    var cy: RawList(Comment) = .{};
    defer cy.deinit(a);
    var kx: RawList(u8) = .{};
    defer kx.deinit(a);
    var ky: RawList(u8) = .{};
    defer ky.deinit(a);
    for i in [0..tx.len) {
        const word = xt[tx[i].begin..tx[i].end];
        // 当成员名字的关键字（error: i32）：解析器把种类改成了名字，刚切出来的还是关键字
        if (tx[i].kind != ty[i].kind and !(tx[i].kind == .identifier and lexer.keyword_kind(word) == ty[i].kind))
            return false;
        if (tx[i].newline_before != ty[i].newline_before and !brk[i]) return false; // 换行只能多在自己拆的地方
        if (word != yt[ty[i].begin..ty[i].end]) return false;
        cx.clear();
        cy.clear();
        var ax: u32 = 0;
        var ay: u32 = 0;
        gap_scan(a, xt, if (i > 0) tx[i - 1].end else 0, tx[i].begin, &cx, &ax);
        gap_scan(a, yt, if (i > 0) ty[i - 1].end else 0, ty[i].begin, &cy, &ay);
        if (cx.items.len != cy.items.len) return false;
        for k in [0..cx.items.len) { // 行尾注释还在行尾、单独一行的还单独（文件开头的总是单独一行）
            const x_trailing = cx.items[k].newlines == 0 and (i > 0 or k > 0);
            const y_trailing = cy.items[k].newlines == 0 and (i > 0 or k > 0);
            kx.clear();
            ky.clear();
            comment_key(a, xt[cx.items[k].begin..cx.items[k].end], &kx);
            comment_key(a, yt[cy.items[k].begin..cy.items[k].end], &ky);
            if (!(kx.items == ky.items) or x_trailing != y_trailing) return false;
        }
    }
    return true;
}

// 格式化 text：有语法错的、格式化完记号或注释对不上原文的（格式化器的错）是 null；结果从 a 分配
/// 排版的一处改动：[from, to) 个字节换成 text
pub const FormatEdit = struct { from: usize, to: usize, text: []const u8 };

/// 排好以后和原来差在哪：一处一处按行的改动（只动要动的行，编辑器里的光标、折叠、断点留在原处）。rows 给了就只要碰到第
/// [rows[0], rows[1]] 行（从 0 数，含两头）的那几处——编辑器里“排选中的部分”。本来就排好的是空的；有语法错误是 null。从 a 分配、不单独放：a 给一个区。
/// 只套一部分以后再整个排一遍，要和一次整个排的结果一样；不一样（一行字挪了地方，只套了一半）就一处都不给
pub fn format_edits(a: mem.Allocator, text: []const u8, rows: ?[2]usize) ?[]const FormatEdit {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const t = arena.allocator();
    const whole = format(t, text) ?? return null;
    const all = diff.edits(t, text, whole, .histogram) catch return null;
    @allow(.deinit) // 交出去
    var out: RawList(FormatEdit) = .{};
    var part: RawList(u8) = .{}; // 只套挑出来的那几处
    var from: usize = 0;
    var row: usize = 0; // text[0..seen] 有几行
    var seen: usize = 0;
    for x in all {
        row += text[seen..x.old_start].count("\n");
        const last = row + text[x.old_start..x.old_end].count("\n"); // 这一处占 [row, last) 行
        seen = x.old_end;
        const first = row;
        row = last;
        if (rows) |r| { if (first > r[1] or (last <= r[0] and !(first == last and first == r[0]))) continue; }
        part.append_slice(t, text[from..x.old_start]);
        part.append_slice(t, whole[x.new_start..x.new_end]);
        from = x.old_end;
        out.push(a, .{ .from = x.old_start, .to = x.old_end, .text = mem.dupe(a, u8, whole[x.new_start..x.new_end]) });
    }
    if (rows != null and out.items.len != all.len) {
        part.append_slice(t, text[from..]);
        const again = format(t, part.items);
        if (again == null or again != whole) {
            return &.{}; // out 在区里
        }
    }
    return out.items;
}

pub fn format(a: mem.Allocator, text: []const u8) ?[]u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var diags = Diags{ .a };
    defer diags.deinit();
    const toks = lexer.lex(al, text, &diags);
    const m = parser.parse_tokens(al, text, toks, &diags);
    if (diags.list.items.len > 0) { // 语法错的不格式化；用制表符缩进的先换成空格
        for d in diags.list.items {
            if (d.message != lexer.tabs_not_here) continue;
            const x = d.fix ?? return null;
            return format(a, fmt.alloc_print(al, $"{text[0..x.begin]}{x.text}{text[x.end..]}"));
        }
        return null;
    }
    const role = mem.alloc(al, Role, toks.len + 1);
    for *r in role { r.* = .none; }
    const snug = mem.alloc(al, bool, toks.len + 1);
    for *s in snug { s.* = false; }
    var f = Formatter{
        .a,
        .text,
        .t = toks,
        .role,
        .snug,
        .brk = mem.alloc(al, bool, toks.len + 1),
        .pair = mem.alloc(al, u32, toks.len + 1),
        .outer = mem.alloc(al, u32, toks.len + 1),
        .is_block = mem.alloc(al, bool, toks.len + 1),
        .starts = mem.alloc(al, bool, toks.len + 1),
        .body = mem.alloc(al, bool, toks.len + 1),
        .pos = mem.alloc(al, u32, toks.len + 1),
        .stop = mem.alloc(al, u32, toks.len + 1),
    };
    for xs in ([_][]bool{ f.brk, f.is_block, f.starts, f.body }) { for *x in xs { x.* = false; } }
    defer f.deinit();
    const out = f.run(&m);
    if (!(same_code(a, text, toks, f.brk, out))) {
        mem.free(a, out);
        return null;
    }
    return out;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

fn fmt_text(a: mem.Allocator, text: []const u8) []u8 {
    return (format(a, text)) ?? (mem.dupe(a, u8, "<format failed>"));
}

test "格式化：记号之间的空格、缩进、空行、注释、幂等" {
    const a = testing.allocator();
    const cases = [_][2][]const u8{
        .{
            "fn f()void{use(|n|=>n.xx,||=>1,|_|=>{return;});mask|=2;}",
            "fn f() void { use(|n| => n.xx, || => 1, |_| => { return; }); mask |= 2; }\n"
        },
        .{ "const   x=1+2*-3;", "const x = 1 + 2 * -3;\n" },
        .{
            "const R=struct{error:i32=0};const K=enum{defer,null};const x=R{.error=r.error+2};",
            "const R = struct { error: i32 = 0 }; const K = enum { defer, null }; const x = R{ .error = r.error + 2 };\n"
        },
        .{ "fn f( a:u32,b : []const u8 )!void{return;}", "fn f(a: u32, b: []const u8) !void { return; }\n" },
        .{
            "const p=Point{.x=1,.y=2};const q=.{1,2};const z=.{};const o=.{x};",
            "const p = Point{ .x = 1, .y = 2 }; const q = .{ 1, 2 }; const z = .{}; const o = .{x};\n"
        },
        .{
            "fn h()u32{outer:while(c){break :outer;}return switch(c){.red=>1,else=>0};}",
            "fn h() u32 { outer: while (c) { break :outer; } return switch (c) { .red => 1, else => 0 }; }\n"
        },
        .{
            "fn f() void {\n  if (a) {\n        call(\n   1,\n   2,\n );\n  }\n  const total = a +\n      b;\n}\n",
            "fn f() void {\n    if (a) {\n        call(\n            1,\n            2,\n        );\n    }\n    const total = a +\n        b;\n}\n"
        },
        .{
            "\n\n// 头\nconst a = 1;    // 行尾\n\n\n\nfn f() void {\n\n      // 说明\n  g();\n\n  // 最后\n\n}\n\n",
            "// 头\nconst a = 1;    // 行尾\n\nfn f() void {\n    // 说明\n    g();\n\n    // 最后\n}\n"
        },
        .{ "fn where(a:u32)void{}", "fn where(a: u32) void {}\n" },
        .{ "const q=users.where(|u|=>u.age>1);", "const q = users.where(|u| => u.age > 1);\n" }, // 链式查询：. 后面的 where 是方法
        .{ "fn f()void{if(v is not .circle)g();}", "fn f() void { if (v is not .circle) g(); }\n" },
        .{ "fn f()void{if(v is .circle r)g(r);}", "fn f() void { if (v is .circle r) g(r); }\n" }, // is 后面的 .名字：留空格 // 上下文关键字当函数名：不当 switch 分支的守卫
        .{
            "fn f(p:**u8,q:?**const T)u32{return 2**3+x|>g()+a∪b;}",
            "fn f(p: **u8, q: ?**const T) u32 { return 2 ** 3 + x |> g() + a ∪ b; }\n"
        }, // 类型里的 ** 是前缀，运算符的两边空格
        .{ "import m.{operator∪,  f};", "import m.{operator∪, f};\n" },
        .{
            "fn f()!void{errdefer|e|g(e);errdefer |*e|{g(e);}defer g(a|b);}",
            "fn f() !void { errdefer |e| g(e); errdefer |*e| { g(e); } defer g(a | b); }\n"
        },
        .{ "", "" },
        .{ "const x = ;", "<format failed>" },
    };
    for c in cases {
        const got = fmt_text(a, c[0]);
        defer mem.free(a, got);
        try #expect(got == c[1]);
        const again = fmt_text(a, got);
        defer mem.free(a, again);
        if (!(c[1] == "<format failed>")) (try #expect(again == got));
    }
}

test "格式化的一处处改动：只动要动的行；给了行就只要碰到那几行的；排好的是空的，有语法错误是 null" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const t = arena.allocator();
    const text = "fn a() void {\n  x( 1 );\n}\n\nfn b() void {\n    y(2);\n}\n\nfn c() void {\n      z( 3 );\n}\n";
    const all = format_edits(t, text, null).!;
    try #expect(all.len == 2 and text[all[0].from..all[0].to] == "  x( 1 );\n" and all[0].text == "    x(1);\n");
    try #expect(text[all[1].from..all[1].to] == "      z( 3 );\n" and all[1].text == "    z(3);\n");
    const last = format_edits(t, text, .{ 8, 10 }).!; // 只有第三个函数
    try #expect(last.len == 1 and last[0].text == "    z(3);\n");
    try #expect(format_edits(t, text, .{ 4, 6 }).!.len == 0 and format_edits(t, text, .{ 1, 1 }).!.len == 1);
    try #expect(format_edits(t, format(t, text).!, null).!.len == 0 and format_edits(t, "fn (", null) == null);
}

test "格式化：超过 120 列的行从外往里拆，拆完的再排一遍不变" {
    const a = testing.allocator();
    const cases = [_][2][]const u8{
        .{ // 方法链：头和第一个调用留在原行；最后一项是 .{ … } 时括号贴着
            \\fn f() void {
            \\    const rows = try db.from(User).where(|u| => u.age > 18 and u.name != "x").select(|u| => .{ .name = u.name, .posts = u.posts.where(|p| => p.published).count() }).to_list();
            \\}
            \\
            ,
            \\fn f() void {
            \\    const rows = try db.from(User)
            \\        .where(|u| => u.age > 18 and u.name != "x")
            \\        .select(|u| => .{ .name = u.name, .posts = u.posts.where(|p| => p.published).count() })
            \\        .to_list();
            \\}
            \\
        },
        .{ // 普通参数排满再换行；if (…) 一句：那一句换到下一行
            \\fn long_name(first_parameter: *Body, second_parameter: []const u8, third_parameter: ast.Span, fourth_parameter: usize) void {
            \\    if (first_parameter.is_something(second_parameter)) return call_value(first_parameter, second_parameter, third_parameter);
            \\}
            \\
            ,
            \\fn long_name(
            \\    first_parameter: *Body, second_parameter: []const u8, third_parameter: ast.Span, fourth_parameter: usize
            \\) void {
            \\    if (first_parameter.is_something(second_parameter))
            \\        return call_value(first_parameter, second_parameter, third_parameter);
            \\}
            \\
        },
        .{ // 条件换行时比语句块深一层；括号里的续行互相对齐
            \\fn f() void {
            \\    if (first_condition.is_true_for(value_of_it) and second_condition.is_true_for(value_of_it) and third_condition.is_true_for(value)) {
            \\        g();
            \\    }
            \\    try #expect(first_value.len == 4 and first_value[0].note.! == "cheap" and first_value[1].price.cents == 1 and first_value[2].note == null);
            \\}
            \\
            ,
            \\fn f() void {
            \\    if (first_condition.is_true_for(value_of_it)
            \\            and second_condition.is_true_for(value_of_it)
            \\            and third_condition.is_true_for(value)) {
            \\        g();
            \\    }
            \\    try #expect(first_value.len == 4
            \\        and first_value[0].note.! == "cheap"
            \\        and first_value[1].price.cents == 1
            \\        and first_value[2].note == null);
            \\}
            \\
        },
        .{ // else：语句的和 if 对齐，值的多缩一层
            \\fn f() void {
            \\    if (session.from(Document).where(|x| => x.id == 1).set(.{ .title = "c" })) |_| try #expect(false) else |e| try #expect(e == error.failed);
            \\    const made = if (is_clause_method(name) or is_runtime_modifier(name)) chain_to_query(body, node) else if (name == "count") rewrites(body) else null;
            \\}
            \\
            ,
            \\fn f() void {
            \\    if (session.from(Document).where(|x| => x.id == 1).set(.{ .title = "c" })) |_| try #expect(false)
            \\    else |e| try #expect(e == error.failed);
            \\    const made = if (is_clause_method(name) or is_runtime_modifier(name)) chain_to_query(body, node)
            \\        else if (name == "count") rewrites(body)
            \\        else null;
            \\}
            \\
        },
        .{ // switch：一个分支一行，并列的模式排满
            \\fn f(role: Role) bool {
            \\    return switch (role) { .textbox, .searchbox, .combobox, .listbox, .slider, .spinbutton, .progressbar, .scrollbar, .meter, .button, .link => true, else => false };
            \\}
            \\
            ,
            \\fn f(role: Role) bool {
            \\    return switch (role) {
            \\        .textbox, .searchbox, .combobox, .listbox, .slider, .spinbutton, .progressbar, .scrollbar, .meter, .button,
            \\        .link => true,
            \\        else => false
            \\    };
            \\}
            \\
        },
        .{ // 一行写完的语句块、写的人在链里换过行的：跟着拆出来的对齐
            \\fn f() void {
            \\    defer { first_resource.release(allocator); second_resource.release(allocator); third_resource.release(allocator); done = true; }
            \\    try #expect((try db.from(Topic).where(|t| => t.stars >= 1 and t.title.starts_with("a")).order_by(|t| => t.stars_count)
            \\        .count()) == 90);
            \\}
            \\
            ,
            \\fn f() void {
            \\    defer {
            \\        first_resource.release(allocator);
            \\        second_resource.release(allocator);
            \\        third_resource.release(allocator);
            \\        done = true;
            \\    }
            \\    try #expect((try db.from(Topic)
            \\        .where(|t| => t.stars >= 1 and t.title.starts_with("a"))
            \\        .order_by(|t| => t.stars_count)
            \\        .count()) == 90);
            \\}
            \\
        },
    };
    for c in cases {
        const got = fmt_text(a, c[0]);
        defer mem.free(a, got);
        try #expect(got == c[1]);
        const again = fmt_text(a, got);
        defer mem.free(a, again);
        try #expect(again == got);
    }
}

test "格式化：制表符缩进的换成空格，注释和字符串里的不动" {
    const a = testing.allocator();
    const got = format(a, "fn f() void {\n\tif (true) {\n\t\tg(\"a\\tb\"); // x\ty\n\t}\n}\n").!;
    defer mem.free(a, got);
    try #expect(got == "fn f() void {\n    if (true) {\n        g(\"a\\tb\"); // x\ty\n    }\n}\n");
}

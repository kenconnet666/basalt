//*
括号配不上时先补好再解析。漏了一个 '}'，后面的函数全被当成块里的东西、多一个 '}'，类型提前合上——照着错的结构往下读，
一处错会报出十几条不相干的。这里在解析以前把括号对一遍：都配得上的（几乎总是）一遍扫过去就走；配不上的按缩进找漏在哪：

- 一行的开头没有比开括号那一行缩得更深，那个括号在这以前就该合上；
- 小括号、方括号、字面量的 .{ … } 里不会有 ';'；函数、if、for 这些头上的小括号里不会有行末的 '{'；
- 合不上最里面的、能合上外面的：里面的漏了（外面那个在缩进更浅的行上时不算，是这一个多了、它的左括号漏了）；
- 一行开头的 '}' 比它里面那个深，是上面同样缩进的那一行漏了 '{'；写在一句后面的 '}' 不合上前面几行开的块。

区间一头开一头闭（[0..n)、(0..n]）：里面有 '..' 的，方括号能由 ')' 合上，小括号能由 ']' 合上。

补上（多的去掉）以后报一条说清楚是哪个括号，别的照常解析、照常查。缩进乱的（要补好几处才配得上）不猜，照原来的记号解析。
只在出错的文件上用，所以格式化、着色这些按记号走的不经过这里。
*//

import std.core.fmt;
import std.core.mem;
import std.core.num;
import std.core.collections.{RawList};
import .ast;
import .lexer;
import .lexer.{Tok, Token, Diags, tok_text};

// 最多补几处：再多就是缩进靠不住，不是漏了一个
const most_repairs = 3;

// 一处要补的：在第 at 个记号前面放一个 kind（drop：去掉第 at 个记号）
const Repair = struct {
    at: usize,
    kind: Tok,
    drop: bool = false,
    opener: usize = none, // 补右括号的：它合上的那个左括号
    inside: usize = 0, // 去掉的：在哪个左括号里面
};

const none = comptime num.max_of(usize);

const Open = struct {
    kind: Tok,
    at: usize = 0, // 第几个记号
    indent: usize = 0, // 它里面的比这个深：那一行缩了多少（find 里的 own）
    line: usize = 0, // 第几行（从 0 数，只用来比是不是同一行）
    range: bool = false, // 里面有 '..'：可能是区间

    fn closed_by(self: *const Open, k: Tok) bool {
        if (closer(self.kind) == k) return true;
        if (!self.range) return false;
        return (self.kind == .l_bracket and k == .r_paren) or (self.kind == .l_paren and k == .r_bracket);
    }
};

// 只看种类配不配：不看缩进，一遍过
fn matches(a: mem.Allocator, toks: []const Token) bool {
    var stack: RawList(Open) = .{};
    defer stack.deinit(a);
    for t in toks {
        if (is_opener(t.kind)) {
            stack.push(a, .{ .kind = t.kind });
        } else if (is_closer(t.kind)) {
            if (stack.items.len == 0 or !stack.items[^1].closed_by(t.kind)) return false;
            stack.pop();
        } else if (t.kind == .dot2 and stack.items.len != 0) {
            stack.items[^1].range = true;
        }
    }
    return stack.items.len == 0;
}

pub const Balancer = struct {
    a: mem.Allocator, // 用 Arena
    src: []const u8,
    toks: []Token,
    repairs: RawList(Repair) = .{},
    gave_up: bool = false, // 配不上，也猜不出漏在哪

    /// 配得上的原样给回来；补过的是新的一份。补了什么等解析完用 report 报
    pub fn balanced(self: *Balancer) []Token {
        if (matches(self.a, self.toks)) return self.toks;
        while (self.find()) |r| {
            var stuck = self.repairs.items.len == most_repairs;
            for x in self.repairs.items {
                if (x.at == r.at and x.opener == r.opener and x.drop == r.drop) stuck = true;
            }
            if (stuck) { // 补过这里了还是配不上、补得太多：缩进靠不住
                self.repairs.clear();
                self.gave_up = true;
                return self.toks;
            }
            var i = self.repairs.items.len; // 按位置排着
            self.repairs.push(self.a, r);
            while (i > 0 and self.repairs.items[i - 1].at > r.at) : (i -= 1)
                self.repairs.items[i] = self.repairs.items[i - 1];
            self.repairs.items[i] = r;
        }
        return self.applied();
    }

    /// 解析完了：补的每一处报一条。解析在那一段里已经说了的不再说（漏了 ')' 的 if 条件，解析指得更准）；
    /// 多出来的 ')' 和解析报的在同一行时反过来：解析说的是它前面的字（“一次声明一个名字”），不如这一条
    pub fn report(self: *Balancer, diags: *Diags, first: usize) void {
        var last = diags.list.items.len;
        for r in self.repairs.items {
            const t = self.toks[r.at];
            const from = self.stretch(r).begin;
            const line = self.line_start(t.begin as usize);
            const line_end = line + (self.src[line..].index_of("\n") ?? self.src.len - line);
            const extra = r.drop and r.kind != .r_brace;
            var told = false;
            var i = first;
            while (i < last) {
                const d = diags.list.items[i];
                if (d.begin >= from and (d.begin <= t.begin or (extra and d.begin as usize < line_end))) {
                    if (extra and d.begin as usize >= line) {
                        mem.free(diags.a, d.message);
                        diags.list.remove(i);
                        last -= 1;
                        continue;
                    }
                    told = true;
                }
                i += 1;
            }
            if (!told) self.say(r, diags);
        }
    }

    /// 补的地方所在的那几句：猜的不一定准（参数可能算到了别的调用里），检查器不再报里面的
    pub fn broken(self: *Balancer, already: []ast.Span) []ast.Span {
        if (self.repairs.items.len == 0) return already;
        @allow(.deinit) // 在区里
        var out: RawList(ast.Span) = .{};
        out.append_slice(self.a, already);
        for r in self.repairs.items {
            var x = self.stretch(r);
            x.begin = self.line_start(x.begin as usize) as u32; // 从那一行的开头：调用的报错指着被调的
            out.push(self.a, x);
        }
        return out.items;
    }

    // 一处补的管着哪一段：小括号这类从它的左括号起；花括号隔着好多行的只有那一个地方
    fn stretch(self: *const Balancer, r: Repair) ast.Span {
        const t = self.toks[r.at];
        var from = t.begin;
        if (r.drop) { // 多出来的 '}'：它那一行，在一行开头的是上一行
            from = if (r.kind == .r_brace) self.line_start(self.end_before(r.at) as usize) as u32
                else self.toks[r.inside].begin;
        } else if (r.opener != none) {
            const o = self.toks[r.opener];
            if (o.kind != .l_brace
                    or self.line_start(o.begin as usize) == self.line_start(self.end_before(r.at) as usize))
                from = o.begin;
        }
        return .{ .begin = from, .end = t.end };
    }

    // '.' 后面能接的：同一行的名字（带反引号的、关键字也算）、第几个
    fn names(self: *const Balancer, i: usize) bool {
        const k = self.toks[i].kind;
        if (self.toks[i].newline_before) return false;
        return k == .identifier or k == .int_lit or k == .float_lit or k == .invalid or #tag_name(k).starts_with("kw_");
    }

    // 补进去的是哪一种：上一个记号是 '.' 的，合起来是 '.{'
    fn added(self: *const Balancer, r: Repair) Tok {
        return if (r.kind == .l_brace and r.at > 0 and self.toks[r.at - 1].kind == .dot) .dot_brace else r.kind;
    }

    fn end_before(self: *const Balancer, i: usize) u32 {
        return if (i == 0) 0 else self.toks[i - 1].end;
    }

    // 带着已经补的走一遍，给出下一处配不上的；都配得上是 null
    fn find(self: *Balancer) ?Repair {
        const a = self.a;
        var stack: RawList(Open) = .{};
        defer stack.deinit(a);
        var indent: usize = 0;
        var line: usize = 0;
        // 这一行上再开的括号按哪个缩进算：先合上了前面几行开的（条件折了几行的 if (… {、挂着的参数后面的 }), .{），就照那个括号的
        var own: usize = 0;
        var head: usize = 0; // 这一行的头一个记号
        var next: usize = 0; // 补到第几处了
        for t, i in self.toks, [0..) {
            const starts = i == 0 or t.newline_before;
            if (starts) {
                indent = self.indent_of(i);
                line += 1;
                own = indent;
                head = i;
            }
            var dropped = false;
            while (next < self.repairs.items.len and self.repairs.items[next].at == i) : (next += 1) {
                const r = self.repairs.items[next];
                if (r.drop) dropped = true
                else if (is_closer(r.kind)) _ = stack.pop()
                else stack.push(a, .{ .at = i, .kind = self.added(r), .indent = self.line_indent(i - 1) }); // 补在上一行末尾
            }
            if (dropped) continue;
            // 单独一个 '.'，后面不是名字：'.{' 漏了花括号
            if (t.kind == .dot and i + 1 < self.toks.len and !self.names(i + 1)) {
                const fixed = next < self.repairs.items.len and self.repairs.items[next].at == i + 1;
                if (!fixed) return .{ .at = i + 1, .kind = .l_brace };
            }
            const o = if (stack.items.len == 0) null else &stack.items[^1];
            if (!is_closer(t.kind)) {
                if (o) |top| {
                    const early = switch (t.kind) {
                        .eof => true,
                        .semicolon => top.kind != .l_brace and top.kind != .hole_begin,
                        .l_brace => self.header(top) and !self.closed_later(i - 1, .l_paren),
                        else => false,
                    };
                    if (t.kind == .semicolon and early and head > 0 and self.toks[head - 1].kind == .fat_arrow)
                        return .{ .at = head, .kind = .l_brace }; // 上一行以 => 结尾、这一行是一句：漏的是 '{'
                    if (early or (starts and indent <= top.indent)) return self.close(top, i, line);
                    if (t.kind == .dot2) top.range = true;
                }
                if (is_opener(t.kind)) {
                    stack.push(a, .{ .kind = t.kind, .at = i, .indent = own, .line });
                }
                continue;
            }
            const top = o ?? return if (t.kind == .r_brace) self.opener_above(i, indent, 0)
                else .{ .at = i, .kind = t.kind, .drop = true };
            if (starts and indent < top.indent) return self.close(top, i, line);
            const same = top.closed_by(t.kind);
            if (t.kind == .r_brace and same) {
                if (starts and indent > top.indent) return self.opener_above(i, indent, top.at);
                if (!is_closer(self.toks[head].kind) and top.kind == .l_brace and top.line != line)
                    return .{ .at = i, .kind = .r_brace, .drop = true, .inside = top.at };
            }
            if (same) {
                if (top.line != line) own = #min(own, top.indent);
                stack.pop();
                continue;
            }
            if (outer(stack.items, t.kind, indent, line)) |deep| {
                // 里面的漏了，还是这一个多了：看哪一种让这一行剩下的配得更好
                if (self.cost(stack.items[0..deep], i + 1, line) <= self.cost(stack.items, i + 1, line))
                    return self.close(top, i, line);
            }
            if (t.kind == .r_brace) return self.opener_above(i, indent, top.at);
            return .{ .at = i, .kind = t.kind, .drop = true, .inside = top.at }; // 多一个 ) ]
        }
        return null;
    }

    // 在第 i 个记号前面合上 o。o 就在上一行、那一行以逗号结尾：逗号是外面那个列表的，补在它前面
    fn close(self: *const Balancer, o: *const Open, i: usize, line: usize) Repair {
        const comma = i > 0 and self.toks[i].newline_before and self.toks[i - 1].kind == .comma and o.line + 1 == line;
        return .{ .at = if (comma) i - 1 else i, .kind = closer(o.kind), .opener = o.at };
    }

    // 函数、if、while、for、switch 头上的小括号
    fn header(self: *const Balancer, o: *const Open) bool {
        if (o.kind != .l_paren or o.at == 0) return false;
        return switch (self.toks[o.at - 1].kind) {
            .kw_if, .kw_while, .kw_for, .kw_switch => true,
            .identifier => o.at >= 2 and self.toks[o.at - 2].kind == .kw_fn,
            else => false,
        };
    }

    // 从第 from 个记号到这一行末尾，照开着的这些往下配：配不上的、合到前面几行去的、这一行开了没合的各算一处
    fn cost(self: *const Balancer, open: []const Open, from: usize, line: usize) usize {
        var stack: RawList(Open) = .{};
        defer stack.deinit(self.a);
        stack.append_slice(self.a, open);
        var n: usize = 0;
        var j = from;
        while (j < self.toks.len and !self.toks[j].newline_before) : (j += 1) {
            const k = self.toks[j].kind;
            if (is_opener(k)) stack.push(self.a, .{ .kind = k, .line });
            if (!is_closer(k)) continue;
            const o = stack.pop() ?? return n + 1;
            if (!o.closed_by(k) or o.line != line) n += 1;
        }
        for o in stack.items { if (o.line == line) n += 1; }
        return n;
    }

    // 这一行后面还有合上 k 的：里面的没漏，是第 i 个多了
    fn closed_later(self: *const Balancer, i: usize, k: Tok) bool {
        var depth: i32 = 0;
        var j = i + 1;
        while (j < self.toks.len and !self.toks[j].newline_before) : (j += 1) {
            const t = self.toks[j].kind;
            if (is_opener(t)) depth += 1;
            if (!is_closer(t)) continue;
            if (depth == 0) return t == closer(k);
            depth -= 1;
        }
        return false;
    }

    // 一行开头的 '}' 没有它的 '{'：往上找同样缩进、后面缩进去了的那一行，漏在它末尾；没有就是多了一个
    fn opener_above(self: *const Balancer, at: usize, indent: usize, inside: usize) Repair {
        const extra = Repair{ .at, .kind = .r_brace, .drop = true, .inside };
        var body: usize = at; // 块里的第一行从哪个记号起
        var i = at;
        while (i > 0) {
            i -= 1;
            if (i != 0 and !self.toks[i].newline_before) continue;
            const w = self.indent_of(i);
            if (w > indent) {
                body = i;
                continue;
            }
            if (w < indent or body == at) return extra;
            const last = self.toks[body - 1].kind;
            // 上面那一行自己是完整的一句：不是漏了 '{'
            if (last == .semicolon or last == .l_brace or last == .dot_brace or last == .comma) return extra;
            return .{ .at = body, .kind = .l_brace };
        }
        return extra;
    }

    fn say(self: *Balancer, r: Repair, diags: *Diags) void {
        const da = diags.a;
        const t = self.toks[r.at];
        const found = if (t.kind == .eof) "end of file" else fmt.alloc_print(self.a, $"'{self.src[t.begin..t.end]}'");
        const want = tok_text(r.kind);
        const at = diags.list.items.len;
        if (r.drop) {
            diags.add(
                "P001", t.begin, t.end,
                fmt.alloc_print(
                    da, $"this {found} closes nothing: one too many, or a '{tok_text(opener(r.kind))}' is missing above"
                )
            );
            diags.list.items[at].fix = .{ .guess = true,
                .title = fmt.alloc_print(self.a, $"remove this {found}"),
                .begin = t.begin,
                .end = t.end,
                .text = ""
            };
            return;
        }
        const end = self.end_before(r.at); // 补在上一个记号后面
        const title = fmt.alloc_print(self.a, $"add the missing '{want}'");
        if (r.opener == none) { // 漏了 '{'
            diags.add("P001", t.begin, t.end, fmt.alloc_print(da, $"expected '{{', found {found}"));
            diags.list.items[at].fix = .{ .guess = true, .title, .begin = end, .end, .text = " {" };
            return;
        }
        const o = self.toks[r.opener];
        const line = self.line_of(o.begin);
        const own_line = t.newline_before and r.kind == .r_brace;
        const why = if (line == self.line_of(end)) ""
            else fmt.alloc_print(self.a, $": the '{tok_text(opener(r.kind))}' on line {line} isn't closed");
        diags.add("P001", t.begin, t.end, fmt.alloc_print(da, $"expected '{want}', found {found}{why}"));
        diags.list.items[at].fix = .{ .guess = true,
            .title, .begin = end, .end,
            .text = if (own_line) fmt.alloc_print(self.a, $"\n{self.margin(r.opener)}{want}") else want
        };
    }

    // 补好的记号：补进去的不占源码（开头和结尾都在上一个记号的末尾）
    fn applied(self: *Balancer) []Token {
        const out = mem.alloc(self.a, Token, self.toks.len + self.repairs.items.len);
        var n: usize = 0;
        var next: usize = 0;
        for t, i in self.toks, [0..) {
            var dropped = false;
            while (next < self.repairs.items.len and self.repairs.items[next].at == i) : (next += 1) {
                const r = self.repairs.items[next];
                if (r.drop) {
                    dropped = true;
                    continue;
                }
                const end = self.end_before(i);
                if (self.added(r) == .dot_brace) {
                    out[n - 1].kind = .dot_brace;
                    continue;
                }
                out[n] = .{ .kind = r.kind, .begin = end, .end, .newline_before = r.kind == .r_brace };
                n += 1;
            }
            if (dropped) continue;
            out[n] = t;
            n += 1;
        }
        return out[0..n];
    }

    // 第 i 个记号所在的那一行缩了多少
    fn line_indent(self: *const Balancer, i: usize) usize {
        var k = i;
        while (k > 0 and !self.toks[k].newline_before) k -= 1;
        return self.indent_of(k);
    }

    // 一行开头的记号离行首多远
    fn indent_of(self: *const Balancer, i: usize) usize {
        const at = self.toks[i].begin as usize;
        return at - self.line_start(at);
    }

    fn line_start(self: *const Balancer, at: usize) usize {
        var k = at;
        while (k > 0 and self.src[k - 1] != '\n') k -= 1;
        return k;
    }

    // 第 i 个记号那一行开头的空白
    fn margin(self: *const Balancer, i: usize) []const u8 {
        const from = self.line_start(self.toks[i].begin as usize);
        return self.src[from .. from + self.line_indent(i)];
    }

    fn line_of(self: *const Balancer, at: u32) usize {
        return self.src[0..at].count("\n") + 1;
    }
};

// 外面它的那个左括号是第几个：跨过的都算漏了右括号。跨不过缩进更浅的行上开的；')' ']' 也不跨出一个块（写在这一行里的除外）
fn outer(stack: []const Open, close: Tok, indent: usize, line: usize) ?usize {
    var i = stack.len;
    while (i > 0) {
        i -= 1;
        const o = &stack[i];
        if (o.closed_by(close)) return i;
        if (o.kind == .hole_begin or o.indent < indent) return null;
        if (close != .r_brace and o.kind == .l_brace and o.line != line) return null;
    }
    return null;
}

fn closer(k: Tok) Tok {
    return switch (k) {
        .l_paren => .r_paren,
        .l_bracket => .r_bracket,
        .l_brace, .dot_brace => .r_brace,
        .hole_begin => .hole_end,
        else => .eof,
    };
}

fn opener(k: Tok) Tok {
    return switch (k) { .r_paren => .l_paren, .r_bracket => .l_bracket, else => .l_brace };
}

fn is_opener(k: Tok) bool {
    return closer(k) != .eof;
}

fn is_closer(k: Tok) bool {
    return switch (k) { .r_paren, .r_bracket, .r_brace, .hole_end => true, else => false };
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.io;
import .parser;

// text 报的几条，每条一行：第几行: 说法
test fn said_of(a: mem.Allocator, text: []const u8) []const u8 {
    @allow(.deinit) // 在区里
    var diags = Diags{ .a };
    _ = parser.parse(a, text, &diags);
    @allow(.deinit)
    var out: RawList(u8) = .{};
    for d in diags.list.items {
        out.append_slice(a, fmt.alloc_print(a, $"{text[0..d.begin].count("\n") + 1}: {d.message}\n"));
    }
    return out.items;
}

test "漏了、多了一个括号：只说那一处，后面的照常解析" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { text: []const u8, says: []const u8 };
    for x in [_]Case{
        // 块没合上：后面同样缩进的那一句说出来
        .{ .text = "fn f() void {\n    if (a) {\n        g();\n    h();\n}\n\nfn k() void {}\n",
            .says = "4: expected '}', found 'h': the '{' on line 2 isn't closed\n" },
        .{ .text = "fn f() void {\n    g();\n\npub fn k() void {}\n\nfn m() void {}\n",
            .says = "4: expected '}', found 'pub': the '{' on line 1 isn't closed\n" },
        .{
            .text = "fn f() void {\n    g();\n",
            .says = "3: expected '}', found end of file: the '{' on line 1 isn't closed\n"
        },
        // 少了左括号：头上那一行的下一行
        .{ .text = "fn f() void\n    g();\n}\n\nfn k() void {}\n", .says = "2: expected '{', found 'g'\n" },
        .{
            .text = "fn f() void {\n    on(|x| =>\n        g(x);\n        h(x);\n    });\n}\n",
            .says = "3: expected '{', found 'g'\n"
        },
        .{
            .text = "const s = css(.\n    .a = 1,\n    .b = 2,\n});\nfn k() void {}\n",
            .says = "2: expected '{', found '.'\n"
        },
        // 多一个
        .{ .text = "fn f() void {\n    g();\n}\n}\n\nfn k() void {}\n",
            .says = "4: this '}' closes nothing: one too many, or a '{' is missing above\n" },
        .{ .text = "fn f() void {\n    const b = make a, B);\n    g();\n}\n",
            .says = "2: this ')' closes nothing: one too many, or a '(' is missing above\n" },
        // 小括号：在分号前面、在头上
        .{ .text = "fn f() void {\n    g(a, h(b);\n    k();\n}\n", .says = "2: expected ')', found ';'\n" },
        .{ .text = "fn f(a: i32 void {\n    k();\n}\n\nfn m() void {}\n", .says = "1: expected ')', found 'void'\n" },
        .{
            .text = "fn f() void {\n    if (a == 1 {\n        k();\n    }\n    m();\n}\n",
            .says = "2: expected ')', found '{'\n"
        },
        .{ .text = "fn f() void {\n    g(.{ .a = 1 );\n    k();\n}\n", .says = "2: expected '}', found ')'\n" },
        // 上一行以逗号结尾：补在逗号前面，后面的还是外面那个的
        .{
            .text = "fn f() void {\n    switch (x) {\n        .a => g(1,\n        .b => h(),\n    }\n}\n",
            .says = "3: expected ')', found ','\n"
        },
        // 错在套着的里面：跳到这一句的末尾，不停在里层的 '}' 上
        .{ .text = "fn f() void {\n    g(.{ .a = .{ 1 + }, .b = 2 }, |x| => {\n        h(x);\n    });\n    k();\n}\n",
            .says = "2: expected an expression, found '}'\n" },
        // 漏了逗号、分号：当它有
        .{ .text = "const E = enum { a, b c, d };\nfn f(a: i32 b: i32) void {\n    g(a b)\n    k();\n}\n",
            .says = "1: expected ',', found 'c'\n2: expected ',', found 'b'\n3: expected ',', found 'b'\n3: expected ';' at the end of this line\n" },
        .{ .text = "const p = P{\n    .x = q\n    .y = 2\n};\n", .says = "2: expected ',' at the end of this line\n" },
    } {
        const got = said_of(a, x.text);
        if (got != x.says) io.eprintln($"{x.text}\n说的是：\n{got}该是：\n{x.says}");
        try #expect(got == x.says);
    }
}

test "括号配得上的不动：半开区间、挂着的参数、折成几行的条件" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    try #expect(said_of(
        a,
        "fn f() void {\n    for i in [0..3) { g(xs[i..]); if (i in (0..2]) k(); }\n    if (a\n            or b) {\n        g(h(.{\n            .a = 1\n        }), .{\n            2\n        });\n    }\n}\n"
    ) == "");
    // 缩进全乱、配不上的：不猜，照原来的读
    @allow(.deinit) // 在区里
    var diags = Diags{ .a };
    const toks = lexer.lex(a, "fn f() void {\nif (a) {\ng();\nif (b) {\nh();\n}\nk();\n}\n", &diags);
    var b = Balancer{ .a, .src = "fn f() void {\nif (a) {\ng();\nif (b) {\nh();\n}\nk();\n}\n", .toks };
    try #expect(b.balanced().ptr == toks.ptr and b.gave_up);
}

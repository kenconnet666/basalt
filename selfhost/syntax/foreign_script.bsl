//*
TypeScript、JavaScript、Rust 里一整句都不一样的写法：class 里不写 fn 的方法（add(x: number): boolean { … }）、不写类型的字段
（nextId = 1;）、type Mode = 'a' | 'b'、直接写在文件里的语句（没有 main）、use std::…;、mod x;。
做法同 foreign_oo.bsl：认得全的那一句换成这里的写法，认不全的留给别处说。
*//

import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.core.testing;
import std.io;
import .ast.{Node, Span};
import .lexer;
import .parser;

// 报一条带改法的（[p.pos, end] 换成 text），跳到 to 接着解析。照对的写法接不下去，所以这一句算坏的
fn swap(p: *Parser, end: usize, to: usize, said: []const u8, text: []const u8) void {
    const at = p.cur_span().to(p.span_of(end));
    p.error_with(at, said, p.written(at, text));
    p.go(to);
    p.mend();
    p.silenced = false;
}

// ---------------------------------------------------------------- 类型里的成员

/// 停在一个成员的开头（修饰词跳过了）：不写 fn 的方法、不写类型的字段。是的话说一句、跳过去。still：前面写着 static
pub fn script_member(p: *Parser, still: bool) bool {
    if (p.cur() != .identifier or p.silenced) return false;
    if (p.peek(1) == .eq) return bare_field(p);
    var at = p.pos;
    while (p.text(at) in .{ "get", "set", "async", "static" } and p.kind_at(at + 1) == .identifier) at += 1;
    const name = p.text(at);
    if (p.kind_at(at + 1) != .l_paren or name in .{ "constructor", "__init__", "destructor" }) return false;
    const close = closes_at(p, at + 1);
    var open = close + 1; // 体的 {
    var ret: []const u8 = "void";
    if (p.kind_at(open) == .colon) {
        const from = open + 1;
        while (p.kind_at(open) not in .{ .l_brace, .semicolon, .eof }) open += 1;
        ret = p.text_of(from, open);
        if (ret.starts_with("Promise<") and ret.ends_with(">")) ret = ret["Promise<".len .. ret.len - 1];
    }
    if (p.kind_at(open) != .l_brace) return false;
    const args = p.text_of(at + 2, close);
    const own: []const u8 = if (still) "" else "self: *Self";
    const text = fmt.alloc_print(
        p.a, $"fn {name}({own}{if (own.len != 0 and args.len != 0) ", " else ""}{args}) {ret} "
    );
    const from = p.cur_span().begin;
    const at_span = Span{ .begin = from, .end = p.span_of(open - 1).end };
    p.error_with(
        at_span,
        fmt.alloc_print(p.a, $"a method starts with 'fn' and takes the value it's called on first: '{text}{{ … }}'"),
        p.written(.{ .begin = from, .end = p.span_of(open).begin }, text)
    );
    p.go(closes_at(p, open) + 1); // 体等改成这里的写法以后再查
    p.mend();
    p.silenced = false;
    return true;
}

// nextId = 1;、name = "";：类型照值写出来
fn bare_field(p: *Parser) bool {
    const value = p.pos + 2;
    if (p.kind_at(value + 1) not in .{ .semicolon, .comma, .r_brace }
            and !p.t[#min(value + 1, p.t.len - 1)].newline_before)
        return false;
    const ty = switch (p.kind_at(value)) {
        .int_lit => "i32",
        .float_lit => "f64",
        .string_lit => "[]const u8",
        .kw_true, .kw_false => "bool",
        else => return false
    };
    const name = p.cur_text();
    const ends = p.kind_at(value + 1) in .{ .semicolon, .comma };
    swap(
        p, if (ends) value + 1 else value, if (ends) value + 2 else value + 1,
        "a field is written with its type: 'count: i32 = 0,'", fmt.alloc_print(p.a, $"{name}: {ty} = {p.text(value)},")
    );
    return true;
}

// ---------------------------------------------------------------- 顶层

/// 顶层：type Mode = 'a' | 'b';、use std::fmt;、mod x;、package main;、using System;。decls 是前面解析好的声明
/// （直接写在文件里的语句连前面挨着的 const 一起挪进 main）
pub fn script_decl(p: *Parser, decls: *List(*Node)) bool {
    if (p.silenced) return false;
    if (p.cur() == .identifier and (text_choice(p) or brought_in(p) or impl_block(p, decls))) return true;
    return loose_statements(p, decls);
}

// type Mode = 'open' | 'done'：几个写死的词里的一个，是枚举
fn text_choice(p: *Parser) bool {
    if (!p.is_ident("type") or p.peek(1) != .identifier or p.peek(2) != .eq) return false;
    var i = p.pos + 3;
    if (p.kind_at(i) == .pipe) i += 1;
    var names = List(u8).init(p.a);
    defer names.deinit();
    while (p.kind_at(i) == .string_lit) : (i += 1) {
        const word = p.text(i);
        const inner = word[1 .. word.len - 1];
        var d = lexer.Diags{ .a = p.a };
        defer d.deinit();
        const toks = lexer.lex(p.a, inner, &d);
        if (inner.len == 0) return false;
        const plain = toks.len == 2 and toks[0].kind == .identifier and toks[0].end == inner.len;
        names.print($"{if (names.items.len == 0) "" else ", "}{if (plain) "" else "`"}{inner}{if (plain) "" else "`"}");
        i += 1;
        if (p.kind_at(i) != .pipe) break;
    }
    if (!names.items.contains(",") or p.kind_at(i - 1) != .string_lit) return false;
    const end = if (p.kind_at(i) == .semicolon) i else i - 1;
    swap(
        p, end, end + 1,
        "one of a few names is an enum, and is written with a dot: 'const Mode = enum { open, done };', then '.open'",
        fmt.alloc_print(p.a, $"const {p.text(p.pos + 1)} = enum {{ {names.items} }};")
    );
    return true;
}

// Rust 的 use / mod，Go、Java 的 package，C#、C++ 的 using
fn brought_in(p: *Parser) bool {
    const word = p.cur_text();
    if (word not in .{ "use", "mod", "package", "using" } or p.peek(1) != .identifier) return false;
    var end = p.pos + 1; // 到这一行的分号（Go 的 package main 没有）
    while (p.kind_at(end) != .semicolon) : (end += 1) {
        const next = p.t[#min(end + 1, p.t.len - 1)];
        if (next.kind == .eof or (next.newline_before and parser.bracket_delta(next.kind) == 0 and word != "use"))
            break;
    }
    const path = p.text_of(p.pos + 1, if (p.kind_at(end) == .semicolon) end else end + 1).replace(p.a, "::", ".");
    const text = if (word == "mod") fmt.alloc_print(p.a, $"import .{path};")
        else if (word != "use"
            or path.starts_with("std.")
            or path.starts_with("core.")
            or path.starts_with("alloc.")) ""
        else if (path.starts_with("crate.")) fmt.alloc_print(p.a, $"import .{path["crate.".len..]};")
        else if (path.starts_with("self.")) fmt.alloc_print(p.a, $"import .{path["self.".len..]};")
        else if (path.starts_with("super.")) fmt.alloc_print(p.a, $"import ..{path["super.".len..]};")
        else fmt.alloc_print(p.a, $"import {path};");
    const said = if (word == "package")
        "there's no 'package' line here: a file is a module by where it sits (the file util.bsl in the folder app is 'import app.util;')"
        else "a module is brought in with 'import': 'import std.io;' (names from it: 'import std.io.{println};')";
    const at = p.cur_span().to(p.span_of(end));
    p.error_with(at, said, if (text.len != 0) p.written(at, text)
        else .{ .title = "remove it", .begin = at.begin, .end = at.end, .text = "" });
    p.go(end + 1);
    p.mend();
    p.silenced = false;
    return true;
}

// impl Point { … }、impl Shape for Circle { … }，前一个声明正是这个类型：花括号里的搬进类型里
fn impl_block(p: *Parser, decls: *List(*Node)) bool {
    if (!p.is_ident("impl") or decls.items.len == 0) return false;
    var i = p.pos + 1;
    while (p.kind_at(i) not in .{ .l_brace, .semicolon, .eof }) i += 1;
    if (p.kind_at(i) != .l_brace or p.kind_at(i - 1) != .identifier) return false;
    const before = decls.items[^1];
    const v = if (before.data is .var_decl x) x else return false;
    const c = (v.value ?? return false).data;
    const body = if (c is .container_type x) x else return false;
    const whole = v.value.!.span;
    if (v.name != p.text(i - 1) or !p.cut(whole.end, before.span.end).starts_with(";")) return false;
    const close = closes_at(p, i);
    const inner = p.cut(whole.begin, whole.end - 1).trim_end();
    const comma = if (body.fields.len != 0
        and body.decls.len == 0
        and !inner.ends_with(",")
        and !inner.ends_with("{")) ","
        else "";
    const from = (whole.begin as usize + inner.len) as u32;
    p.error_with(
        p.cur_span().to(p.span_of(i - 1)), "there's no 'impl' here: a type's methods are written inside its braces",
        .{
            .title = fmt.alloc_print(p.a, $"move them into '{v.name}'"), .begin = from, .end = p.span_of(close).end,
            .text = fmt.alloc_print(p.a, $"{comma}{p.cut(p.span_of(i).end, p.span_of(close).begin)}}};")
        }
    );
    p.go(close + 1);
    p.mend();
    p.silenced = false;
    return true;
}

/// 停在 enum 上：有的成员带着数据（Leaf { byte: u8 }、Circle(f32)）：是带标签的联合。整个换掉
pub fn data_enum(p: *Parser) ?*Node {
    if (p.silenced or p.peek(1) != .l_brace) return null;
    const start = p.pos;
    const close = closes_at(p, start + 1);
    if (p.kind_at(close) != .r_brace) return null;
    var out = List(u8).init(p.a);
    defer out.deinit();
    var carries = false;
    var i = start + 2;
    var from = p.span_of(start + 1).end; // 成员之间的空白、注释照原样
    while (i < close) {
        if (p.kind_at(i) != .identifier) return null;
        out.append_slice(p.cut(from, p.span_of(i).begin));
        out.append_slice(p.text(i));
        const next = p.kind_at(i + 1);
        from = p.span_of(i).end;
        if (next in .{ .l_brace, .l_paren }) {
            carries = true;
            const end = closes_at(p, i + 1);
            const inner = p.text_of(i + 2, end);
            if (next == .l_brace) out.print($": struct {{ {inner} }}")
            else out.print($": {if (next_comma(p, i + 2, end) < end) fmt.alloc_print(p.a, $".{{ {inner} }}") else inner}");
            from = p.span_of(end).end;
            i = end;
        }
        i += 1;
        if (p.kind_at(i) == .comma) i += 1 else if (i != close) return null;
    }
    if (!carries) return null;
    out.append_slice(p.cut(from, p.span_of(close).begin));
    const at = p.span_of(start).to(p.span_of(start + 1));
    p.error_with(
        at,
        "members that carry data make it a tagged union: 'union(enum) { point, circle: f32, box: struct { w: f32, h: f32 } }'",
        p.written(p.span_of(start).to(p.span_of(close)), fmt.alloc_print(p.a, $"union(enum) {{{out.items}}}"))
    );
    p.go(close + 1);
    p.mend();
    p.silenced = false;
    return p.make(p.since(start), .error_node);
}

// 文件里直接写着语句、没有 main（脚本）：从这里到文件末尾都是语句、变量的话，整个挪进 main
fn loose_statements(p: *Parser, decls: *List(*Node)) bool {
    const k = p.cur();
    if (!(k == .identifier and p.peek(1) in .{ .l_paren, .dot }) and k not in .{
        .kw_if, .kw_for, .kw_while, .kw_switch
    })
        return false;
    for t, i in p.t, [0..) {
        if (t.kind == .kw_fn and p.kind_at(i + 1) == .identifier and p.text(i + 1) == "main") return false;
    }
    var depth: i32 = 0;
    var fails = false; // 里面有 try：main 得能出错
    for i in [p.pos..p.t.len) {
        const t = p.t[i];
        if (depth == 0 and (t.kind in .{ .kw_fn, .kw_import, .kw_pub, .kw_export }
            or p.is_word(i, "function")
            or p.is_word(i, "class")
            or p.is_word(i, "interface") or p.is_word(i, "test"))) return false;
        if (depth == 0 and t.kind == .kw_struct) return false;
        fails = fails or t.kind == .kw_try;
        depth += parser.bracket_delta(t.kind);
    }
    var from = p.cur_span().begin;
    var kept = decls.items.len;
    while (kept > 0) : (kept -= 1) { // 前面挨着的变量也是这段脚本的：用到它们的语句在 main 里，初值也多半要跑起来才算得出
        const d = decls.items[kept - 1];
        const v = if (d.data is .var_decl x) x else break;
        if (v.is_pub or v.value == null or v.value.data in .{ .container_type, .interface_type, .lambda }) break;
        from = d.span.begin;
    }
    const end = p.t[p.t.len - 2].end;
    var body = List(u8).init(p.a);
    defer body.deinit();
    var lines = p.cut(from, end).split("\n");
    while (lines.next()) |line| body.print($"{if (line.trim().len == 0) "" else "    "}{line}\n");
    p.error_with(
        p.cur_span(), "statements go inside a function; the program starts in 'pub fn main() void { … }'",
        .{
            .title = "put them in 'pub fn main'", .begin = from, .end,
            .text = fmt.alloc_print(p.a, $"pub fn main() {if (fails) "!void" else "void"} {{\n{body.items}}}")
        }
    );
    decls.truncate(kept);
    p.go(p.t.len - 1);
    p.mend();
    p.silenced = false;
    return true;
}

// ---------------------------------------------------------------- 测试

test "TypeScript、Rust 的整句换成这里的写法" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    for pair in [_][2][]const u8{
        .{ "type Mode = \"open\" | \"all done\";", "const Mode = enum { open, `all done` };" },
        .{ "use std::collections::HashMap;\n", "\n" },
        .{ "use crate::geo::{Vec2, Rect};", "import .geo.{Vec2, Rect};" },
        .{ "mod geo;", "import .geo;" },
        .{
            "const N = enum {\n    None, // 空\n    Leaf { byte: u8 },\n    Pair(u8, u8),\n    Num(f32)\n};",
            "const N = union(enum) {\n    None, // 空\n    Leaf: struct { byte: u8 },\n    Pair: .{ u8, u8 },\n    Num: f32\n};"
        },
        .{
            "const P = struct { x: f32 };\n\nimpl P {\n    fn f() void {}\n}\n",
            "const P = struct { x: f32,\n    fn f() void {}\n};\n"
        },
        .{ "package main\n\nfn f() void {}", "\n\nfn f() void {}" },
        .{ "const S = struct {\n    count = 1;\n};", "const S = struct {\n    count: i32 = 1,\n};" },
        .{
            "const S = struct {\n    add(x: i32): bool { return true; }\n};",
            "const S = struct {\n    fn add(self: *Self, x: i32) bool { return true; }\n};"
        },
        .{
            "fn f() void {}\nconst a = g();\nf();\nif (a) { f(); }\n",
            "fn f() void {}\npub fn main() void {\n    const a = g();\n    f();\n    if (a) { f(); }\n}\n"
        }
    } {
        var diags = lexer.Diags{ .a };
        defer diags.deinit();
        _ = parser.parse(a, pair[0], &diags);
        const fix = if (diags.list.items.len != 0) diags.list.items[0].fix else null;
        const got = if (fix) |f| fmt.alloc_print(a, $"{pair[0][0..f.begin]}{f.text}{pair[0][f.end..]}") else "";
        #expect(got == pair[1]) catch |err| { io.eprintln($"{pair[0]}\n→ {got}"); return err; };
    }
}

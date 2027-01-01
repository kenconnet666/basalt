//*
C、C++、Go 里一整句都不一样的写法：类型在前、* 和 [] 贴着名字的声明（int *p = &x;、char name[16];、unsigned a = 1, b;）、
函数的头（int add(int a, int b) {）、typedef、#define、(double)x、do … while、sizeof(a) / sizeof(a[0])；Go 的 for、(T, error)、if err != nil。
和 foreign.bsl 一样说这里怎么写、带改法，只是这里一句一句地换成文字：那一句标成坏的（用到它声明的名字的地方不连带报），
换完再查一遍时它就是这里的写法了。认不全的不换，照平常的报。
*//

import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.core.testing;
import std.core.text.ascii;
import .ast.{Node, Span};

const name_first = "a declaration puts the name first: 'var NAME: TYPE = …;' ('const' when it doesn't change)";

// ---------------------------------------------------------------- C 的声明

// 一个 C 类型的头（unsigned int、const char、size_t、struct Item）换成这里的名字。next：后面那个记号；letters：char（指针是文本）；
// plain：就一个词，没有 const（foreign_decl 认得的那种）
const CBase = struct { text: []const u8, next: usize, is_const: bool, letters: bool, plain: bool };

fn c_base(p: *const Parser, from: usize) ?CBase {
    var i = from;
    var is_const = false;
    var signed = true;
    var short = false;
    var long = false;
    var core: []const u8 = "";
    var words: u32 = 0;
    while (true) : (i += 1) {
        const k = p.kind_at(i);
        if (k == .kw_const) {
            is_const = true;
            continue;
        }
        if (k in .{ .kw_struct, .kw_enum, .kw_union }
            and p.kind_at(i + 1) == .identifier
            and p.kind_at(i + 2) in .{ .identifier, .star, .star_star }) continue; // struct Item *x
        if (k != .identifier) break;
        const w = p.text(i);
        if (words == 0 and w in .{ "static", "register", "volatile", "inline" }) continue;
        if (w == "unsigned" or w == "signed") {
            signed = w == "signed";
        } else if (w == "long") {
            long = true;
        } else if (w == "short") {
            short = true;
        } else if (core.len == 0 and w in .{ "int", "char", "double", "float", "bool", "_Bool", "void" }) {
            core = w;
        } else break;
        words += 1;
    }
    var text: []const u8 = "";
    if (words == 0) {
        if (p.kind_at(i) != .identifier) return null;
        const w = p.text(i);
        if (!type_word(w) and !w.ends_with("_t")) return null;
        text = c_name(w);
        i += 1;
    } else {
        text = switch (core) {
            "char" => if (p.kind_at(from) == .identifier and p.text(from) == "signed") "i8" else "u8",
            "double" => "f64", "float" => "f32", "bool", "_Bool" => "bool", "void" => "void",
            else => if (long) (if (signed) "i64" else "u64") else if (short) (if (signed) "i16" else "u16")
                else if (signed) "i32" else "u32"
        };
    }
    const plain = i == from + 1 and !is_const and p.text(from) not in .{ "unsigned", "signed" };
    while (p.kind_at(i) == .kw_const) { // char const *s
        is_const = true;
        i += 1;
    }
    return .{ .text, .next = i, .is_const, .letters = core == "char", .plain };
}

fn c_name(w: []const u8) []const u8 {
    return switch (w) {
        "size_t", "uintptr_t" => "usize", "ssize_t", "ptrdiff_t", "intptr_t" => "isize", "int8_t" => "i8",
        "int16_t" => "i16", "int32_t" => "i32", "int64_t" => "i64", "uint8_t" => "u8", "uint16_t" => "u16",
        "uint32_t" => "u32", "uint64_t" => "u64", "float64" => "f64", "float32" => "f32", else => w
    };
}

// 声明的一个名字：*p = &x、name[16]、xs[] = {1, 2}（记号 [from, to)）
const CName = struct { name: []const u8, ty: []const u8, dims: []const []const u8, value: []const u8 };

fn c_declarator(p: *const Parser, b: *const CBase, from: usize, to: usize) ?CName {
    var i = from;
    var stars: u32 = 0;
    while (i < to and p.kind_at(i) in .{ .star, .star_star, .kw_const }) : (i += 1) {
        if (p.kind_at(i) != .kw_const) stars += if (p.kind_at(i) == .star_star) 2 else 1;
    }
    if (i >= to or p.kind_at(i) != .identifier) return null;
    const name = p.text(i);
    i += 1;
    var dims = List([]const u8).init(p.a);
    defer dims.deinit();
    while (i < to and p.kind_at(i) == .l_bracket) {
        const close = closes_at(p, i);
        dims.push(p.cut(p.t[i].end, p.t[close].begin).trim());
        i = close + 1;
    }
    var value: []const u8 = "";
    if (i < to) {
        if (p.kind_at(i) != .eq or i + 1 >= to) return null;
        value = between(p, i + 1, to - 1);
    }
    var ty = b.text;
    var left = stars;
    if (left > 0 and b.letters) { // char *：文本
        ty = "[]const u8";
        left -= 1;
    } else if (left > 0 and b.text == "void") {
        ty = "*anyopaque";
        left -= 1;
    }
    while (left > 0) : (left -= 1) {
        const first = left == stars and b.is_const;
        ty = fmt.alloc_print(p.a, $"*{if (first) "const " else ""}{ty}");
    }
    if (stars > 0 and value in .{ "NULL", "nullptr", "0" }) {
        ty = fmt.alloc_print(p.a, $"?{ty}");
        value = "null";
    }
    return .{ .name, .ty, .dims = dims.to_owned_slice(), .value };
}

fn with_dims(p: *const Parser, x: *const CName) []const u8 {
    var out: []const u8 = x.ty;
    var i = x.dims.len;
    while (i > 0) {
        i -= 1;
        out = fmt.alloc_print(p.a, $"[{x.dims[i]}]{out}");
    }
    return out;
}

// 一句声明的各个名字（记号 [from, to)，to 是分号）：每个写成一句；认不全是空
fn c_vars(p: *const Parser, b: *const CBase, from: usize, to: usize) []const u8 {
    var out = List(u8).init(p.a);
    defer out.deinit();
    var at = from;
    while (at < to) {
        const end = next_comma(p, at, to);
        const x = c_declarator(p, b, at, end) ?? return "";
        if (out.items.len != 0) out.push(' ');
        out.append_slice(c_var(p, b, &x));
        at = end + 1;
    }
    return out.to_owned_slice();
}

fn c_var(p: *const Parser, b: *const CBase, x: *const CName) []const u8 {
    const word = if (b.is_const and !x.ty.starts_with("*") and !x.ty.starts_with("?")) "const" else "var";
    if (x.dims.len == 0) {
        const value = if (x.value.len == 0) "undefined" else x.value;
        return fmt.alloc_print(p.a, $"{word} {x.name}: {x.ty} = {value};");
    }
    if (x.value.len == 0) return fmt.alloc_print(p.a, $"var {x.name}: {with_dims(p, x)} = undefined;");
    if (x.value.starts_with("\"")) return fmt.alloc_print(p.a, $"const {x.name} = {x.value};"); // char s[] = "abc"
    if (!x.value.starts_with("{")) return fmt.alloc_print(p.a, $"{word} {x.name} = {x.value};");
    const inner = x.value[1 .. x.value.len - 1].trim();
    if (inner in .{ "", "0" } and x.dims[0].len != 0)
        return fmt.alloc_print(p.a, $"{word} {x.name} = #zero({with_dims(p, x)});");
    const ty = with_dims(p, x);
    return fmt.alloc_print(
        p.a,
        $"{word} {x.name} = {if (x.dims[0].len == 0) "[_]" else ""}{if (x.dims[0].len == 0) ty[2..] else ty}{{ {inner.replace(p.a, "{", ".{")} }};"
    );
}

// 参数、字段：NAME: TYPE；int xs[] 当切片
fn c_param(p: *const Parser, b: *const CBase, from: usize, to: usize, field: bool) []const u8 {
    const x = c_declarator(p, b, from, to) ?? return "";
    if (x.value.len != 0) return "";
    if (!field and x.dims.len != 0)
        return fmt.alloc_print(p.a, $"{x.name}: []{if (b.is_const) "const " else ""}{x.ty}");
    return fmt.alloc_print(p.a, $"{x.name}: {with_dims(p, &x)}");
}

// 从第 from 个到第 last 个记号的原文；写到一半、还没有东西的（last 在 from 前面）是空
fn between(p: *const Parser, from: usize, last: usize) []const u8 {
    return if (from > last) "" else p.cut(p.t[from].begin, p.t[last].end);
}

// [from, to) 里这一层的下一个逗号；没有是 to
pub fn next_comma(p: *const Parser, from: usize, to: usize) usize {
    var depth: i32 = 0;
    for i in [from..to) {
        if (depth == 0 and p.kind_at(i) == .comma) return i;
        depth += bracket_delta(p.kind_at(i));
    }
    return to;
}

// 从 from 起这一层的分号；碰到闭括号、文件末尾是 null
pub fn next_semicolon(p: *const Parser, from: usize) ?usize {
    var depth: i32 = 0;
    var i = from;
    while (p.kind_at(i) != .eof) : (i += 1) {
        if (depth == 0 and p.kind_at(i) == .semicolon) return i;
        depth += bracket_delta(p.kind_at(i));
        if (depth < 0) return null;
    }
    return null;
}

/// 语句、顶层：int *p = &x;、const char *s = NULL;、int xs[] = {1, 2};、unsigned a = 1, b;。一个词的类型加一个名字的
/// （int x = 1;）foreign_decl 认，它能照着接着解析
pub fn c_decl(p: *Parser, start: usize) ?*Node {
    const near = p.peek(1);
    const like = switch (p.cur()) {
        .kw_const => near in .{ .identifier, .kw_struct }
            and p.peek(2) in .{ .identifier, .star, .star_star, .kw_const },
        .identifier => near in .{ .identifier, .star, .star_star, .kw_const, .kw_struct },
        .kw_struct => near == .identifier and p.peek(2) in .{ .identifier, .star, .star_star },
        else => false,
    };
    if (!like) return null;
    const b = c_base(p, p.pos) ?? return null;
    var i = b.next;
    while (p.kind_at(i) in .{ .star, .star_star, .kw_const }) i += 1;
    if (p.kind_at(i) != .identifier) return null;
    var after = i + 1;
    while (p.kind_at(after) == .l_bracket) after = closes_at(p, after) + 1;
    if (p.kind_at(after) not in .{ .eq, .semicolon, .comma }) return null;
    const end = next_semicolon(p, after) ?? return null;
    if (b.plain and i == b.next and after == i + 1 and next_comma(p, i, end) == end) return null;
    const text = c_vars(p, &b, b.next, end);
    if (text.len == 0) return null;
    return replaced(p, start, end, name_first, text);
}

// 从现在到第 end 个记号整个换成 text（空的只说、没有改法）：报一条，跳过去
pub fn replaced(p: *Parser, start: usize, end: usize, said: []const u8, text: []const u8) *Node {
    const whole = p.cur_span().to(p.span_of(end));
    p.error_with(whole, said, if (text.len == 0) null else p.written(whole, text));
    p.go(end + 1);
    p.mend();
    p.silenced = false;
    return p.make(p.since(start), .{ .block = .{ .stmts = &.{} } });
}

// ---------------------------------------------------------------- C 的函数、类型、宏

/// 顶层的 C 函数：int add(int a, int b) { …：头换成 fn add(a: i32, b: i32) i32 {，体下一遍再查；只有声明的（以 ; 结尾）去掉
pub fn c_function(p: *Parser) bool {
    if (p.cur() not in .{ .identifier, .kw_const, .kw_struct }) return false;
    const b = c_base(p, p.pos) ?? return false;
    var i = b.next;
    var stars: usize = 0;
    while (p.kind_at(i) in .{ .star, .star_star }) : (i += 1) { stars += 1; }
    if (p.kind_at(i) != .identifier or p.kind_at(i + 1) != .l_paren) return false;
    const close = closes_at(p, i + 1);
    const next = p.kind_at(close + 1);
    if (next == .semicolon) {
        const whole = p.cur_span().to(p.span_of(close + 1));
        p.error_with(
            whole, "a function needs no declaration ahead of it: it can be called before it's written",
            .{ .title = "remove it", .begin = whole.begin, .end = whole.end, .text = "" }
        );
        p.go(close + 2);
        p.mend();
        p.silenced = false;
        return true;
    }
    if (next != .l_brace) return false;
    const name = p.text(i);
    var params = List(u8).init(p.a);
    defer params.deinit();
    var at = i + 2;
    const only_void = close == i + 3 and p.text(at) == "void";
    var known = true;
    while (at < close and !only_void) {
        const end = next_comma(p, at, close);
        const pb = c_base(p, at);
        const one = if (pb) |x| c_param(p, &x, x.next, end, false) else "";
        known = known and one.len != 0;
        if (params.items.len != 0) params.append_slice(", ");
        params.append_slice(one);
        at = end + 1;
    }
    var ret = b.text;
    if (stars > 0)
        ret = if (b.letters) "[]const u8" else fmt.alloc_print(p.a, $"*{if (b.is_const) "const " else ""}{b.text}");
    const whole = p.cur_span().to(p.span_of(close));
    const main = name == "main"; // 程序的入口：返回值是退出码，参数走 process.args
    const text = if (main) (if (gives_value(p, close + 1)) "pub fn main() u8" else "pub fn main() void")
        else fmt.alloc_print(p.a, $"fn {name}({params.items}) {ret}");
    p.error_with(
        whole, "a function is declared 'fn NAME(a: TYPE) RETURN_TYPE { … }': 'fn' first, the return type after the ')'",
        if (known or main) p.written(whole, text) else null
    );
    p.go(close + 1);
    p.skip_group();
    p.mend();
    p.silenced = false;
    return true;
}

// 从 open（{）起的体里有没有 return 值;
fn gives_value(p: *const Parser, open: usize) bool {
    for i in [open..closes_at(p, open)) {
        if (p.kind_at(i) == .kw_return and p.kind_at(i + 1) != .semicolon) return true;
    }
    return false;
}

/// typedef struct { … } Item;、typedef enum { A, B } Color;、typedef unsigned int uint;（现在在 typedef 上）
pub fn c_typedef(p: *Parser) bool {
    if (!p.is_ident("typedef")) return false;
    var i = p.pos + 1;
    var text: []const u8 = "";
    var end: usize = 0;
    const word = p.kind_at(i);
    if (word in .{ .kw_struct, .kw_enum, .kw_union }) {
        if (p.kind_at(i + 1) == .identifier) i += 1; // typedef struct Tag {
        if (p.kind_at(i + 1) == .l_brace) {
            const close = closes_at(p, i + 1);
            if (p.kind_at(close + 1) == .identifier and p.kind_at(close + 2) == .semicolon) {
                end = close + 2;
                text = fmt.alloc_print(
                    p.a,
                    $"const {p.text(close + 1)} = {p.text(p.pos + 1)} {between(p, i + 1, close)};"
                );
            }
        }
    } else if (c_base(p, i)) |b| {
        const last = next_semicolon(p, i) ?? 0;
        if (last != 0) if (c_declarator(p, &b, b.next, last)) |x| {
            end = last;
            text = fmt.alloc_print(p.a, $"const {x.name} = {with_dims(p, &x)};");
        };
    }
    const said = "a type alias is a constant: 'const Count = i32;'";
    if (text.len == 0) {
        p.error_at(p.cur_span(), said);
        _ = p.advance();
        while (p.cur() not in .{ .eof, .semicolon }) { if (p.cur() == .l_brace) p.skip_group() else _ = p.advance(); }
        _ = p.accept(.semicolon);
        p.mend();
        p.silenced = false;
        return true;
    }
    _ = replaced(p, p.pos, end, said, text);
    return true;
}

/// 结构体里 C 写的字段：char name[16];、const char *title;、unsigned int n;（int x; 这样一个词加一个名字的容器自己认）。
/// 换成 name: [16]u8,；是的话跳过去
pub fn c_field(p: *Parser) bool {
    const near = p.peek(1);
    if (p.cur() not in .{ .identifier, .kw_const, .kw_struct } or near == .colon) return false;
    const b = c_base(p, p.pos) ?? return false;
    const end = next_semicolon(p, b.next) ?? return false;
    if (b.plain and p.kind_at(b.next) == .identifier and end == b.next + 1) return false;
    var out = List(u8).init(p.a);
    defer out.deinit();
    var at = b.next;
    while (at < end) {
        const stop = next_comma(p, at, end);
        const one = c_param(p, &b, at, stop, true);
        if (one.len == 0) return false;
        if (out.items.len != 0) out.push(' ');
        out.append_slice(one);
        out.push(',');
        at = stop + 1;
    }
    _ = replaced(p, p.pos, end, "a field is written 'NAME: TYPE'", out.to_owned_slice());
    return true;
}

/// #include、#define、#pragma once（现在在这个词上）：整行换成什么；不知道怎么换是 null（空的是去掉）
pub fn c_directive(p: *const Parser, word: []const u8, end: usize) ?[]const u8 {
    const from = p.pos + 1;
    const rest = if (end > from) between(p, from, end - 1) else "";
    if (word == "#pragma") return if (rest == "once") "" else null;
    if (word == "#include" or word == "#import") {
        if (rest.starts_with("<")) return ""; // 用到的标准库各自 import
        const file = rest.trim("\"").strip_suffix(".h") ?? return null;
        return if (rest.starts_with("\"")
            and !file.contains(".")) fmt.alloc_print(p.a, $"import .{file.replace(p.a, "/", ".")};")
            else null;
    }
    if (word != "#define" or p.kind_at(from) != .identifier) return null;
    if (end == from + 1) return ""; // #define UTIL_H
    if (p.kind_at(from + 1) == .l_paren and p.glued(from)) return null; // 带参数的宏
    const value = between(p, from + 1, end - 1);
    return fmt.alloc_print(p.a, $"const {p.text(from)} = {value};");
}

// ---------------------------------------------------------------- C 的表达式、语句

/// (double)total、(int)(a + b)、(char *)p（现在在左括号上）：转换写在后面
pub fn c_cast(p: *Parser, start: usize, flags: u32) ?*Node {
    if (p.peek(1) not in .{ .identifier, .kw_const }) return null;
    const b = c_base(p, p.pos + 1) ?? return null;
    var i = b.next;
    var ty = b.text;
    const pointer = p.kind_at(i) == .star;
    if (pointer) {
        ty = if (b.letters) "[]const u8" else if (b.text == "void") "*anyopaque"
            else fmt.alloc_print(p.a, $"*{if (b.is_const) "const " else ""}{b.text}");
        i += 1;
    }
    if (p.kind_at(i) != .r_paren or p.t[i + 1].newline_before) return null;
    if (!pointer and !c_word(p.text(i - 1))) return null; // (Foo)(x)、(count) - 1：括着的名字
    if (p.kind_at(i + 1) not in .{ .identifier, .int_lit, .float_lit, .char_lit, .l_paren, .minus, .star, .amp, .bang })
        return null;
    p.go(i + 1);
    const quiet = p.silenced;
    p.silenced = true; // 里面还套着的下一遍再改
    const value = p.prefix(flags);
    p.silenced = quiet;
    const whole = p.since(start);
    const text = p.cut(value.span.begin, value.span.end);
    p.remark(
        whole, "a conversion is written after the value: 'x as i32'",
        p.written(whole, fmt.alloc_print(p.a, $"({operand(p.a, text)} as {ty})"))
    );
    return p.make(whole, .error_node);
}

// 转换里肯定是类型的词（不是括着的变量）
fn c_word(w: []const u8) bool {
    return w in .{ "int", "char", "double", "float", "bool", "long", "short", "unsigned", "signed", "void" }
        or w.ends_with("_t");
}

/// func(x int) int { … } 是别的语言的函数值，function(3) 是调用一个叫这个名字的函数：看括号后面是不是跟着体。
/// for x in function(3) { … } 的大括号是循环的
pub fn bodied(self: *Parser) bool {
    if (self.pos > 0 and self.text(self.pos - 1) == "in") return false;
    const back = self.pos;
    defer self.pos = back;
    _ = self.advance();
    self.skip_group();
    return self.cur() == .l_brace or (self.cur() == .identifier and self.cur_text() not in .{ "in", "is", "not" });
}

/// sizeof(xs) / sizeof(xs[0])（现在在头一个 sizeof 上）：数组有几个
pub fn c_count(p: *Parser, start: usize) ?*Node {
    if (!p.is_ident("sizeof") or p.peek(1) != .l_paren) return null;
    const close = closes_at(p, p.pos + 1);
    if (p.kind_at(close + 1) != .slash or p.kind_at(close + 2) != .identifier or p.text(close + 2) != "sizeof")
        return null;
    if (p.kind_at(close + 3) != .l_paren) return null;
    const last = closes_at(p, close + 3);
    const xs = p.cut(p.t[p.pos + 1].end, p.t[close].begin).trim();
    const one = p.cut(p.t[close + 3].end, p.t[last].begin).trim();
    if (one != fmt.alloc_print(p.a, $"{xs}[0]") and one != fmt.alloc_print(p.a, $"*{xs}")) return null;
    p.go(last + 1);
    const whole = p.since(start);
    p.remark(
        whole, "how many an array or a slice has is its field 'len': write 'xs.len'",
        p.written(whole, fmt.alloc_print(p.a, $"{xs}.len"))
    );
    return p.make(whole, .error_node);
}

/// do { … } while (cond);（现在在 do 上）
pub fn do_while(p: *Parser, start: usize) *Node {
    const open = p.pos + 1;
    const close = closes_at(p, open);
    if (p.kind_at(close + 1) == .kw_catch) { // do { try f() } catch { … }（Swift）
        _ = p.advance();
        return try_block(p, start);
    }
    const said = "there's no 'do … while' here: write 'while (true) { …; if (!cond) break; }'";
    var end = close;
    var text: []const u8 = "";
    if (p.kind_at(close + 1) == .kw_while and p.kind_at(close + 2) == .l_paren) {
        const shut = closes_at(p, close + 2);
        end = if (p.kind_at(shut + 1) == .semicolon) shut + 1 else shut;
        var skips = false; // continue 会跳过末尾的判断：意思不一样，只说
        for i in [open..close) { skips = skips or p.kind_at(i) == .kw_continue; }
        const body = p.cut(p.t[open].end, p.t[close].begin);
        const leave = fmt.alloc_print(p.a, $"if (!({p.cut(p.t[close + 2].end, p.t[shut].begin)})) break;");
        const pad = p.indent_at(p.pos);
        if (!skips)
            text = if (body.contains("\n")) fmt.alloc_print(
                p.a, $"while (true) {{{body.trim_end()}\n{pad}    {leave}\n{pad}}}"
            )
                else fmt.alloc_print(p.a, $"while (true) {{ {body.trim()} {leave} }}");
    }
    if (text.len != 0) return replaced(p, start, end, said, text);
    p.error_at(p.cur_span(), said);
    p.go(end + 1);
    p.mend();
    p.silenced = false;
    return p.make(p.since(start), .{ .block = .{ .stmts = &.{} } });
}

/// while (n--) { …：先减再进（现在在 while 上）。最后 n 停在 0 而不是 -1，是猜的改法
pub fn count_down(p: *Parser, start: usize) ?*Node {
    const at = p.pos;
    if (p.kind_at(at + 1) != .l_paren or p.kind_at(at + 2) != .identifier or p.kind_at(at + 3) != .minus) return null;
    if (p.kind_at(at + 4) != .minus or p.kind_at(at + 5) != .r_paren or p.kind_at(at + 6) != .l_brace) return null;
    const name = p.text(at + 2);
    const pad = p.indent_at(at);
    const text = fmt.alloc_print(
        p.a,
        $"({name} > 0) {{\n{pad}    {name} -= 1;{if (p.t[at + 7].newline_before) "" else fmt.alloc_print(p.a, $"\n{pad}   ")}"
    );
    const whole = p.span_of(at + 1).to(p.span_of(at + 6));
    var fix = p.written(whole, text);
    fix.guess = true;
    p.error_with(
        whole,
        fmt.alloc_print(
            p.a, $"nothing changes a value inside an expression here: write 'while ({name} > 0) {{ {name} -= 1; … }}'"
        ),
        fix
    );
    p.go(at + 6);
    p.skip_group();
    p.mend();
    p.silenced = false;
    return p.make(p.since(start), .{ .block = .{ .stmts = &.{} } });
}

// ---------------------------------------------------------------- Go

/// Go 的 for（现在在 for 上）：for i := 0; i < n; i++ {、for i, x := range xs {、for _, x := range xs {、for i := range xs {、
/// for cond {、for {、for var i = 0; i < n; i++ {。换的是头，体下一遍再查；是的话跳过去、给那条语句
pub fn go_for(p: *Parser, start: usize) ?*Node {
    var at = p.pos + 1;
    if (p.kind_at(at) == .l_brace) return go_head(p, start, at, "while (true) ");
    // for var i = 0; i < n; i += 2 {：没写括号的三段式
    const bare = (p.kind_at(at) in .{ .kw_var, .kw_const } or p.text(at) == "let") and p.kind_at(at + 2) == .eq;
    if (bare) at += 1;
    if (p.kind_at(at) != .identifier) return null;
    const one = go_assign(p, at + 1);
    const two = p.kind_at(at + 1) == .comma and p.kind_at(at + 2) == .identifier and go_assign(p, at + 3);
    const value = if (bare) at + 2 else if (one) at + 3 else if (two) at + 5 else 0; // := 后面
    const open = go_open(p, at) ?? return null;
    if (value == 0) { // for n < 10 {：条件；for x in xs { 是这里的
        for i in [at..open) {
            if (p.kind_at(i) in .{ .semicolon, .comma, .colon }) return null;
            if (p.kind_at(i) == .identifier and p.text(i) in .{ "in", "of" }) return null;
        }
        if (open == at + 1) return null;
        return go_head(p, start, open, fmt.alloc_print(p.a, $"while ({between(p, at, open - 1)}) "));
    }
    const name = p.text(at);
    if (value + 1 >= open) return null; // for i := {：还没写完
    if (p.kind_at(value) == .identifier and p.text(value) == "range") {
        const xs = between(p, value + 1, open - 1);
        if (one) return go_head(p, start, open, fmt.alloc_print(p.a, $"for {name} in [0..{xs}.len) "));
        const x = p.text(at + 2);
        if (x == "_") return go_head(p, start, open, fmt.alloc_print(p.a, $"for {name} in [0..{xs}.len) "));
        if (name == "_") return go_head(p, start, open, fmt.alloc_print(p.a, $"for {x} in {xs} "));
        return go_head(p, start, open, fmt.alloc_print(p.a, $"for {x}, {name} in {xs}, [0..) "));
    }
    if (!one and !bare) return null;
    // i := lo; i < hi; i++
    const first = next_semicolon(p, value) ?? return null;
    const second = next_semicolon(p, first + 1) ?? return null;
    const op = p.kind_at(first + 2);
    if (second > open) return null;
    if (p.text(first + 1) != name or op not in .{ .lt, .lt_eq }
            or p.text(second + 1) != name or p.kind_at(second + 2) != .plus_plus or second + 3 != open)
        return stepping_head(p, start, p.pos, at, value, open, open);
    const lo = between(p, value, first - 1);
    const hi = between(p, first + 3, second - 1);
    if (lo.len == 0 or hi.len == 0) return null;
    return go_head(p, start, open, fmt.alloc_print(p.a, $"for {name} in [{lo}..{hi}{if (op == .lt) ")" else "]"} "));
}

fn go_assign(p: *const Parser, i: usize) bool {
    return p.kind_at(i) == .colon and p.kind_at(i + 1) == .eq and p.glued(i);
}

// 头上这一行的 {（不在括号里的头一个）；换行了、没有的是 null
fn go_open(p: *const Parser, from: usize) ?usize {
    var depth: i32 = 0;
    var i = from;
    while (p.kind_at(i) != .eof) : (i += 1) {
        if (i != from and p.t[i].newline_before) return null;
        if (depth == 0 and p.kind_at(i) == .l_brace) return i;
        depth += bracket_delta(p.kind_at(i));
    }
    return null;
}

// for … { 的头换成 text（带着后面的空格），体跳过去
fn go_head(p: *Parser, start: usize, open: usize, text: []const u8) *Node {
    const whole = Span{ .begin = p.cur_span().begin, .end = p.t[open].begin };
    return other_head(
        p, start, open, whole, "a loop is 'for x in xs { … }', 'for i in [lo..hi) { … }' or 'while (cond) { … }'",
        p.written(whole, text)
    );
}

/// for (int i = 10; i > 0; i--) {、for (var i = 0; i < n; i += 2) {：数法别的样子（现在在 ( 上）
pub fn stepping_for(p: *Parser, start: usize) ?*Node {
    const close = closes_at(p, p.pos);
    if (p.kind_at(close + 1) != .l_brace) return null;
    var eq = p.pos + 1;
    while (p.kind_at(eq) != .eq) : (eq += 1) { if (p.kind_at(eq) in .{ .eof, .semicolon }) return null; }
    var name = eq - 1;
    for i in [p.pos + 1 .. eq) { if (p.kind_at(i) == .colon) name = i - 1; }
    if (p.kind_at(name) != .identifier) return null;
    return stepping_head(p, start, p.pos - 1, name, eq + 1, close, close + 1);
}

// 倒着数、步长不是 1 的：名字提到外面，每圈的一步写在 while 上。name 后面是 value，头到 stop 为止，体从 open 起。
// 两个这样的循环提到外面的名字会重，算猜的改法
fn stepping_head(
    p: *Parser, start: usize, from: usize, name: usize, value: usize, stop: usize, open: usize
) ?*Node {
    const first = next_semicolon(p, value) ?? return null;
    const second = next_semicolon(p, first + 1) ?? return null;
    if (second >= stop or first == value or second == first + 1) return null;
    const step = step_text(p, second + 1, stop) ?? return null;
    const word = p.text(name - 1);
    const own = plain_type(word); // int i、size_t i；let i、auto i 不是类型
    const typed = if (p.kind_at(name + 1) == .colon and p.kind_at(name + 2) != .eq) between(p, name + 1, value - 2)
        else if (p.kind_at(name - 1) == .identifier
            and (own != word or word == "usize")) fmt.alloc_print(p.a, $": {own}")
        else if (first == value + 1 and p.kind_at(value) == .int_lit) ": i32"
        else "";
    const cond = between(p, first + 1, second - 1);
    const whole = Span{ .begin = p.t[from].begin, .end = p.t[open].begin };
    var fix = p.written(
        whole,
        fmt.alloc_print(
            p.a,
            $"var {p.text(name)}{typed} = {between(p, value, first - 1)};\n{p.indent_at(from)}while ({cond}) : ({step}) "
        )
    );
    fix.title = fmt.alloc_print(p.a, $"write 'while ({cond}) : ({step})'");
    fix.guess = true;
    const said = fmt.alloc_print(
        p.a,
        $"'for' goes up by one ('for i in [lo..hi)'); a loop that counts another way is a 'while' with its step: 'while ({cond}) : ({step}) {{ … }}'"
    );
    return other_head(p, start, open, whole, said, fix);
}

// 三段式的末一段 [from, to)：i++、--i 换成 i += 1；i += 2、i = i / 2 照写。别的是 null
fn step_text(p: *const Parser, from: usize, to: usize) ?[]const u8 {
    const n = to - from;
    if (n < 2) return null;
    if (p.kind_at(from) == .identifier) {
        if (n == 2 and p.kind_at(from + 1) == .plus_plus) return fmt.alloc_print(p.a, $"{p.text(from)} += 1");
        if (n == 3 and p.kind_at(from + 1) == .minus and p.kind_at(from + 2) == .minus)
            return fmt.alloc_print(p.a, $"{p.text(from)} -= 1");
    }
    const last = to - 1;
    if (p.kind_at(last) == .identifier) {
        if (n == 2 and p.kind_at(from) == .plus_plus) return fmt.alloc_print(p.a, $"{p.text(last)} += 1");
        if (n == 3 and p.kind_at(from) == .minus and p.kind_at(from + 1) == .minus)
            return fmt.alloc_print(p.a, $"{p.text(last)} -= 1");
    }
    var sets = false;
    for i in [from..to) {
        if (p.kind_at(i) in .{ .comma, .plus_plus }) return null;
        sets = sets or p.text(i) in .{ "=", "+=", "-=", "*=", "/=", ">>=", "<<=" };
    }
    return if (sets) between(p, from, last) else null;
}

fn other_head(p: *Parser, start: usize, open: usize, whole: Span, said: []const u8, fix: Fix) *Node {
    p.error_with(whole, said, fix);
    p.go(open);
    p.skip_group();
    p.mend();
    p.silenced = false;
    return p.make(p.since(start), .{ .block = .{ .stmts = &.{} } });
}

/// []int{ 1, 2, 3 }（Go 的切片字面量，t 是 []int、现在在 { 上）：数组，个数数出来
pub fn counted_literal(p: *Parser, t: *Node, flags: u32) *Node {
    if (t.data != .slice_type or p.cur() != .l_brace or p.newline_before() or flags != 0) return t;
    const at = Span{ .begin = t.span.begin, .end = t.span.begin + 2 };
    if (p.cut(at.begin, at.end) != "[]") return t;
    p.remark(
        at, "a list of values is an array: '[_]T{ 1, 2, 3 }' counts them (take '&' of it for a slice)",
        p.written(at, "[_]")
    );
    const len = p.make(at, .{ .ident = "_" });
    return p.make(t.span, .{ .array_type = .{ .len, .elem = t.data.slice_type.elem } });
}

/// Go 的错误处理（现在在一句的开头）：
///     x, err := f()                 → const x = try f();
///     if err != nil { return …err }
///     if err := f(); err != nil { return err } → try f();
pub fn go_error(p: *Parser, start: usize) ?*Node {
    const said = "a call that can fail is written 'try f()': the error goes to the caller by itself ('f() catch |e| { … }' handles it here)";
    const at = p.pos;
    if (p.cur() == .identifier
            and p.kind_at(at + 1) == .comma
            and p.kind_at(at + 2) == .identifier
            and go_assign(p, at + 3)) {
        const err = p.text(at + 2);
        const from = at + 5;
        var end = from + 1; // 值到行尾
        while (p.kind_at(end) != .eof and !p.t[end].newline_before) end += 1;
        const last = go_returns(p, end, err) ?? return null;
        const value = between(p, from, if (p.kind_at(end - 1) == .semicolon) end - 2 else end - 1);
        const name = p.text(at);
        const text = if (name == "_") fmt.alloc_print(p.a, $"_ = try {value};")
            else fmt.alloc_print(p.a, $"const {name} = try {value};");
        return replaced(p, start, last, said, text);
    }
    if (p.cur() != .kw_if or p.kind_at(at + 1) != .identifier or !go_assign(p, at + 2)) return null;
    const semi = next_semicolon(p, at + 4) ?? return null;
    const last = go_check(p, semi + 1, p.text(at + 1)) ?? return null;
    return replaced(p, start, last, said, fmt.alloc_print(p.a, $"try {between(p, at + 4, semi - 1)};"));
}

// 从 i 起是 if err != nil { return …, err }：最后一个记号
fn go_returns(p: *const Parser, i: usize, err: []const u8) ?usize {
    return if (p.kind_at(i) == .kw_if) go_check(p, i + 1, err) else null;
}

fn go_check(p: *const Parser, i: usize, err: []const u8) ?usize {
    if (p.text(i) != err or p.kind_at(i + 1) != .bang_eq or p.text(i + 2) != "nil" or p.kind_at(i + 3) != .l_brace)
        return null;
    const close = closes_at(p, i + 3);
    var last = close - 1;
    if (p.kind_at(last) == .semicolon) last -= 1;
    if (p.kind_at(i + 4) != .kw_return or p.text(last) != err) return null;
    return close;
}

/// defer func() { … }()（Go，现在在 func 上）：defer { … }，照它的意思接着解析
pub fn deferred_func(p: *Parser) ?*Node {
    const at = p.pos;
    if (!(p.is_ident("func") or p.is_ident("function"))
        or p.kind_at(at + 1) != .l_paren
        or p.kind_at(at + 2) != .r_paren
        or p.kind_at(at + 3) != .l_brace) return null;
    const close = closes_at(p, at + 3);
    if (p.kind_at(close + 1) != .l_paren or p.kind_at(close + 2) != .r_paren) return null;
    const last = if (p.kind_at(close + 3) == .semicolon) close + 3 else close + 2;
    const whole = p.cur_span().to(p.span_of(last));
    p.remark(
        whole, "what runs on the way out goes right into the braces: 'defer { … }'",
        p.written(whole, between(p, at + 3, close))
    );
    p.go(at + 3);
    const body = p.block();
    p.go(last + 1);
    p.mend();
    p.silenced = false;
    return body;
}

/// Go 的返回：return x, nil → return x;、return "", errors.New("no such user") → return error.no_such_user;（现在在 return 上）
pub fn go_return(p: *Parser, start: usize) ?*Node {
    const from = p.pos + 1;
    var end = from;
    while (p.kind_at(end) not in .{ .eof, .semicolon, .r_brace } and (end == from or !p.t[end].newline_before))
        end += 1;
    if (end == from or p.t[from].newline_before) return null;
    const comma = next_comma(p, from, end);
    const tail = if (comma == end) from else comma + 1; // 错误那一半
    const last = if (p.kind_at(end) == .semicolon) end else end - 1;
    const said = "a function returns one value: '!T' is a value or an error, 'return x;' or 'return error.not_found;'";
    if (comma != end and next_comma(p, tail, end) == end and end == tail + 1 and p.text(tail) == "nil")
        return replaced(
            p, start, last, said, fmt.alloc_print(p.a, $"return {between(p, from, comma - 1)};")
        );
    if (tail >= end) return null; // return a,：还没写完
    const made = between(p, tail, end - 1);
    if (end == tail + 1 and p.kind_at(tail) == .identifier) if (go_error_name(p, p.text(tail))) |name| // return 0, ErrEmpty
        return replaced(p, start, last, said, fmt.alloc_print(p.a, $"return error.{name};"));
    const words = made.strip_prefix("errors.New(\"") ?? made.strip_prefix("fmt.Errorf(\"") ?? return null;
    const name = error_name(p, words[0 .. words.index_of("\"") ?? return null]);
    if (name.len == 0) return null;
    return replaced(p, start, last, said, fmt.alloc_print(p.a, $"return error.{name};"));
}

/// 参数 jobs <-chan int、out chan<- T、c chan T（Go，现在在名字上）：说通道在这里怎么写、带改法，跳到名字还没读、类型读完的地方，
/// 给参数的类型（算坏的：用到它的地方不连带报）；不是通道的是 null
pub fn go_chan(p: *Parser) ?*Node {
    if (p.cur() != .identifier) return null;
    var i = p.pos + 1;
    const arrow: Fn(usize) bool = |k| => p.kind_at(k) == .lt and p.kind_at(k + 1) == .minus and p.glued(k);
    if (arrow(i)) i += 2;
    if (p.kind_at(i) != .identifier or p.text(i) != "chan") return null;
    i += 1;
    if (arrow(i)) i += 2;
    if (p.kind_at(i) != .identifier or p.kind_at(i + 1) not in .{ .comma, .r_paren }) return null;
    const whole = p.cur_span().to(p.span_of(i));
    const text = fmt.alloc_print(p.a, $"{p.cur_text()}: *thread.Channel({plain_type(p.text(i))})");
    p.remark(
        whole,
        "threads hand values to each other through a 'thread.Channel(T)': 'send', 'recv' (null when it's closed and empty), 'close'",
        p.written(whole, text)
    );
    const bad = p.make(whole, .error_node);
    // 名字还在 pos 上：把它挪到类型那个记号的位置，调用方照常读名字
    p.t[i].begin = p.t[p.pos].begin;
    p.t[i].end = p.t[p.pos].end;
    p.go(i);
    return bad;
}

// ErrNotFound（Go 里说好的错误的名字）→ not_found；不是这样起名的是 null
fn go_error_name(p: *const Parser, name: []const u8) ?[]const u8 {
    const rest = name.strip_prefix("Err") ?? return null;
    if (rest.len == 0 or !ascii.is_upper(rest[0])) return null;
    var out = List(u8).init(p.a);
    for ch, i in rest, [0..) {
        if (ascii.is_upper(ch) and i > 0 and !ascii.is_upper(rest[i - 1])) out.push('_');
        out.push(ascii.to_lower(ch));
    }
    return out.to_owned_slice();
}

/// 顶层的 var ErrEmpty = errors.New("empty")（Go，现在在 var 上）：错误不用声明，整行不要；用到它的 ErrEmpty 换成 error.empty
pub fn go_error_var(p: *Parser) bool {
    if (p.cur() not in .{ .kw_var, .kw_const }
            or p.peek(1) != .identifier
            or p.peek(2) != .eq
            or p.text(p.pos + 3) != "errors")
        return false;
    const own = p.text(p.pos + 1);
    const name = go_error_name(p, own) ?? return false;
    const open = p.pos + 6; // errors . New (
    if (p.kind_at(open) != .l_paren) return false;
    const close = closes_at(p, open);
    const end = if (p.kind_at(close + 1) == .semicolon) close + 1 else close;
    var after = p.span_of(end).end;
    if (after as usize < p.src.len and p.src[after] == '\n') after += 1;
    p.error_with(
        p.cur_span().to(p.span_of(end)),
        fmt.alloc_print(p.a, $"an error is just its name, made where it's returned: 'return error.{name};'"),
        .{ .title = "remove it", .begin = p.cur_span().begin, .end = after, .text = "" }
    );
    p.mend();
    p.silenced = false; // 用到它的地方各报各的
    for i in [0 .. p.t.len - 1) { // err == ErrEmpty
        if (p.kind_at(i) == .identifier
                and p.text(i) == own
                and i != p.pos + 1
                and (i == 0 or p.kind_at(i - 1) not in .{ .dot, .comma }))
            p.remark(
                p.span_of(i), fmt.alloc_print(p.a, $"this error is written 'error.{name}'"),
                p.written(p.span_of(i), fmt.alloc_print(p.a, $"error.{name}"))
            );
    }
    p.go(end + 1);
    return true;
}

// 错误的话写成错误的名字：no such user → no_such_user；太长、带占位的是空
fn error_name(p: *const Parser, said: []const u8) []const u8 {
    // bad area %f、read %s: %w：占位的和它后面的不要
    const words = said[0 .. said.index_of("%") ?? said.len].trim(" :,=");
    if (words.len == 0 or words.len > 40) return "";
    const out = mem.dupe(p.a, u8, words);
    for *ch in out {
        if (ch.* in .{ ' ', '-' }) ch.* = '_';
        ch.* = ascii.to_lower(ch.*);
        if (!ascii.is_ident(ch.*)) return "";
    }
    return if (ascii.is_digit(out[0])) "" else out;
}

/// Go 的返回类型 (T, error)、error（现在在类型的位置）：!T、!void
pub fn go_result(p: *Parser) ?*Node {
    const at = p.pos;
    const said = "a function returns one value, and one that can fail says so in its type: '!T'";
    // 体里有 nil、errors.New 的才是 Go 的；别的是在说错误值的类型（anyerror）、写错误集
    if (p.cur_text() == "error" and p.peek(1) == .l_brace and go_body(p, at + 1)) return go_type(p, at, said, "!void");
    if (p.cur() != .l_paren) return null;
    const close = closes_at(p, at);
    if (p.kind_at(close + 1) != .l_brace or p.text(close - 1) != "error" or p.kind_at(close - 2) != .comma) return null;
    if (next_comma(p, at + 1, close) != close - 2) return null;
    return go_type(p, close, said, fmt.alloc_print(p.a, $"!{between(p, at + 1, close - 3)}"));
}

fn go_body(p: *const Parser, open: usize) bool {
    for i in [open..closes_at(p, open)) {
        if (p.kind_at(i) == .identifier and p.text(i) in .{ "nil", "errors" }) return true;
    }
    return false;
}

fn go_type(p: *Parser, last: usize, said: []const u8, text: []const u8) *Node {
    const start = p.pos;
    const whole = p.cur_span().to(p.span_of(last));
    p.remark(whole, said, p.written(whole, text));
    p.go(last + 1);
    return p.make(p.since(start), .error_node);
}

test "C、Go 的写法：在每个字符的地方截断（正在打字）都解析得下去" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const texts = [_][]const u8{
        "int *p = &x, n[3] = {1, 2};\ntypedef struct { char a[4]; const char *b; } T;\nint f(int a, char *b) { do { a--; } while (a > 0); return (double)a / sizeof(q) / sizeof(q[0]); }\n",
        "func f(p *P, xs []int) (string, error) {\n for i := 0; i < 3; i++ { }\n for i, x := range xs { }\n for n < 5 { }\n v, err := g(1)\n if err != nil { return 0, err }\n if err := h(); err != nil { return err }\n while (n--) { }\n return x, errors.New(\"no such\")\n}\n",
        "fn f() void {\n defer func() { g() }();\n defer func() { }()\n}\n",
        "#include <a.h>\n#define N 3\nfn f() void {\n unsigned a = 1, b;\n const char *s = NULL;\n x = []int{1, 2};\n return a, nil;\n}\n"
    };
    for text in texts {
        for n in [0..text.len] {
            arena.reset();
            var diags = lexer.Diags{ .a = arena.allocator() };
            _ = parser.parse(arena.allocator(), text[0..n], &diags);
        }
    }
}

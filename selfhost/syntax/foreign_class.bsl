//*
C++、Java、C# 写在类型里的东西：类型在前的方法（int size() const {）、构造函数（Matrix(int r) : rows(r) {}）、析构（~Matrix()）、
运算符（Matrix operator*(const Matrix& o) const {）、带尖括号的字段（std::vector<T> data;）；和它们外面的 template <typename T>。
头认得全的换成这里的写法，体等改好了下一遍再查；认不全的只说一句。
*//

import std.core.collections.{List};
import std.core.fmt;
import std.core.text.ascii;
import .lexer;

const method_first = "a method starts with 'fn' and takes the value it's called on first";

/// 停在一个成员的开头（修饰词跳过了）：是上面说的那几种就说一句、整个跳过去。still：前面写着 static
pub fn class_member(p: *Parser, still: bool) bool {
    if (p.silenced) return false;
    if (p.cur() == .tilde) return destructor(p);
    if (p.cur() not in .{ .identifier, .kw_const } or p.peek(1) == .colon and p.peek(2) != .colon) return false;
    if (p.cur_text() in .{
        "get", "set", "async", "static", "def", "func", "fun", "function", "virtual", "abstract", "new"
    })
        return false;
    if (p.peek(1) == .l_paren) return constructor(p);
    const from = p.pos + (p.cur() == .kw_const) as usize;
    const t = oo_type(p, from) ?? return false;
    const at = after_marks(p, t.next);
    if (p.kind_at(at) != .identifier) return false;
    if (p.text(at) == "operator") return operator_fn(p, &t, at);
    if (p.kind_at(at + 1) == .l_paren) return method(p, &t, at, still);
    if (!t.generic or p.kind_at(at + 1) not in .{ .semicolon, .eq }) return false;
    const end = next_semicolon(p, at + 1) ?? return false; // std::vector<T> data;、Map<K, V> m = new HashMap<>();
    const empty = p.kind_at(at + 1) == .eq and p.text(at + 2) == "new" and t.made.len != 0 and t.grows.len == 0;
    _ = replaced(
        p, p.pos, end, "a field is written 'NAME: TYPE'",
        fmt.alloc_print(p.a, $"{p.text(at)}: {t.text}{if (empty) " = " else ""}{if (empty) t.made else ""},")
    );
    return true;
}

// 类型后面的 * & &&
fn after_marks(p: *const Parser, from: usize) usize {
    var i = from;
    while (p.kind_at(i) in .{ .star, .star_star, .amp } or p.text(i) == "&&") i += 1;
    return i;
}

// int size() const {：头整个换掉
fn method(p: *Parser, t: *const OoType, at: usize, still: bool) bool {
    const close = closes_at(p, at + 1);
    const open = body_of(p, close) ?? return false;
    const reads = p.kind_at(close + 1) == .kw_const;
    const own = if (still) "" else if (reads) "self: *const Self" else "self: *Self";
    const params = typed_params(p, at + 2, close);
    const list = params ?? "…";
    const text = fmt.alloc_print(
        p.a, $"fn {p.text(at)}({own}{if (own.len != 0 and list.len != 0) ", " else ""}{list}) {result_of(p, t)}"
    );
    return header(p, open, fmt.alloc_print(p.a, $"{method_first}: '{text} {{ … }}'"), if (params != null) text else "");
}

// 返回的类型：T& 是指针，const T& 是值
fn result_of(p: *const Parser, t: *const OoType) []const u8 {
    const marks = p.text(t.next);
    if (marks == "*") return fmt.alloc_print(p.a, $"*{if (p.cur() == .kw_const) "const " else ""}{t.text}");
    if (marks == "&" and p.cur() != .kw_const) return fmt.alloc_print(p.a, $"*{t.text}");
    return t.text;
}

// 参数表的 ) 后面到体的 {：中间只能是 const、noexcept、override、final、throws X, Y
fn body_of(p: *const Parser, close: usize) ?usize {
    var i = close + 1;
    if (p.kind_at(i) == .kw_const) i += 1;
    while (p.kind_at(i) == .identifier and p.text(i) in .{ "noexcept", "override", "final" }) i += 1;
    if (p.kind_at(i) == .identifier and p.text(i) == "throws")
        while (p.kind_at(i) in .{ .identifier, .comma, .dot }) i += 1;
    return if (p.kind_at(i) == .l_brace) i else null;
}

// 从现在到体的 { 前面换成 text（空的不给改法），体跳过去
fn header(p: *Parser, open: usize, said: []const u8, text: []const u8) bool {
    const from = p.cur_span().begin;
    p.error_with(
        .{ .begin = from, .end = p.span_of(open - 1).end }, said,
        if (text.len == 0) null
        else p.written(.{ .begin = from, .end = p.span_of(open).begin }, fmt.alloc_print(p.a, $"{text} "))
    );
    p.go(closes_at(p, open) + 1);
    p.mend();
    p.silenced = false;
    return true;
}

// const std::vector<int>& xs, T *p, int n：换成 xs: []const i32, p: *T, n: i32；有认不得的是 null
fn typed_params(p: *const Parser, from: usize, close: usize) ?[]const u8 {
    var out = List(u8).init(p.a);
    defer out.deinit();
    var i = from;
    while (i < close) {
        const end = next_comma(p, i, close);
        const fixed = p.kind_at(i) == .kw_const or p.text(i) == "final";
        const t = oo_type(p, i + fixed as usize) ?? return null;
        const at = after_marks(p, t.next);
        if (p.kind_at(at) != .identifier or at + 1 != end and p.kind_at(at + 1) != .eq) return null;
        const marks = p.text_of(t.next, at);
        const ty = switch (marks) {
            "" => t.text,
            "&" => if (!fixed) fmt.alloc_print(p.a, $"*{t.text}")
                else if (t.grows.len != 0) fmt.alloc_print(p.a, $"[]const {t.grows}") else t.text,
            "*" => fmt.alloc_print(p.a, $"*{if (fixed) "const " else ""}{t.text}"),
            "&&" => t.text,
            else => return null
        };
        const more = if (at + 1 == end) "" else fmt.alloc_print(p.a, $" {p.text_of(at + 1, end)}"); // = 默认值
        out.print($"{if (out.items.len == 0) "" else ", "}{p.text(at)}: {ty}{more}");
        i = end + 1;
    }
    return out.to_owned_slice();
}

// Matrix(int r, int c) : rows(r), cols(c) {}：体是空的整个换成 init；写着东西的只说一句
fn constructor(p: *Parser) bool {
    const name = p.cur_text();
    if (!ascii.is_upper(name[0])) return false;
    const close = closes_at(p, p.pos + 1);
    const params = typed_params(p, p.pos + 2, close);
    var i = close + 1;
    var fields = List(u8).init(p.a);
    defer fields.deinit();
    if (p.kind_at(i) == .colon) {
        i += 1;
        while (p.kind_at(i) == .identifier and p.kind_at(i + 1) in .{ .l_paren, .l_brace }) {
            const end = closes_at(p, i + 1);
            fields.print($"{if (fields.items.len == 0) "" else ", "}.{p.text(i)} = {p.text_of(i + 2, end)}");
            i = end + 1;
            if (p.kind_at(i) == .comma) i += 1;
        }
    }
    if (p.kind_at(i) != .l_brace) return false;
    const list = params ?? "…";
    const said = fmt.alloc_print(
        p.a,
        $"there's no constructor: a value is made by a function of the type that returns one, 'pub fn init({list}) Self {{ return .{{ {if (fields.items.len == 0) "…" else fields.items} }}; }}'"
    );
    const end = closes_at(p, i);
    if (params == null or fields.items.len == 0 or end != i + 1) return header(p, i, said, "");
    _ = replaced(
        p, p.pos, end, said,
        fmt.alloc_print(p.a, $"pub fn init({list}) Self {{ return .{{ {fields.items} }}; }}")
    );
    return true;
}

// ~Matrix() { free(p); }
fn destructor(p: *Parser) bool {
    if (p.peek(1) != .identifier or p.peek(2) != .l_paren or p.peek(3) != .r_paren) return false;
    const open = body_of(p, p.pos + 3) ?? return false;
    return header(
        p, open,
        "nothing runs by itself at the end: what has to be freed is freed by 'deinit', called with 'defer x.deinit();'",
        "pub fn deinit(self: *Self) void"
    );
}

// Matrix operator*(const Matrix& o) const {、T& operator()(int i, int j) {：at 在 operator 上
fn operator_fn(p: *Parser, t: *const OoType, at: usize) bool {
    var paren = at + 1;
    const calls = p.kind_at(paren) == .l_paren and p.kind_at(paren + 1) == .r_paren;
    if (calls) paren += 2 else while (p.kind_at(paren) not in .{ .l_paren, .eof }) paren += 1;
    const close = closes_at(p, paren);
    const open = body_of(p, close) ?? return false;
    const params = typed_params(p, paren + 1, close);
    const list = params ?? "…";
    if (calls) return header(
        p, open,
        fmt.alloc_print(
            p.a,
            $"a value can't be called like a function: give this a name, 'pub fn at(self: *Self, {list}) {result_of(p, t)} {{ … }}'"
        ), ""
    );
    const op = p.text_of(at + 1, paren);
    const text = fmt.alloc_print(p.a, $"pub fn operator{op}(self: Self, {list}) {t.text}");
    const both = params != null and op in .{ "+", "-", "*", "/", "%", "==", "<" } and list.len != 0;
    return header(
        p, open, fmt.alloc_print(p.a, $"an operator is a function of the type that takes both sides: '{text} {{ … }}'"),
        if (both) text else ""
    );
}

// ---------------------------------------------------------------- 语句、顶层

/// int x(5);、Matrix a(2, 2), b(2, 2);（C++ 里直接给构造的实参）：现在在类型上。数、文字的是初值，别的调它的 init
pub fn made_in_place(p: *Parser, start: usize) ?*Node {
    if (p.cur() != .identifier or p.peek(1) != .identifier or p.peek(2) != .l_paren) return null;
    if (p.t[p.pos + 1].newline_before) return null;
    const word = p.cur_text();
    const ty = plain_type(word);
    const plain = ty != word or word == "usize";
    if (!plain and !ascii.is_upper(word[0])) return null;
    var out = List(u8).init(p.a);
    defer out.deinit();
    var i = p.pos + 1;
    while (true) : (i += 1) {
        if (p.kind_at(i) != .identifier or p.kind_at(i + 1) != .l_paren) return null;
        const close = closes_at(p, i + 1);
        if (close == i + 2) return null;
        const inner = p.text_of(i + 2, close);
        out.print($"{if (out.items.len == 0) "" else " "}var {p.text(i)}");
        if (plain) out.print($": {ty} = {inner};") else out.print($" = {word}.init({inner});");
        i = close + 1;
        if (p.kind_at(i) == .semicolon) break;
        if (p.kind_at(i) != .comma) return null;
    }
    const text = out.to_owned_slice();
    return replaced(
        p, start, i,
        fmt.alloc_print(p.a, $"a declaration puts the name first, and gives the value after a '=': '{text}'"),
        text
    );
}

/// new Map()、new Point(1, 2)、new ArrayList<Integer>()（现在在 new 上）：没有 new。空的是 T{}（容器照它的写法），带实参的调 init
pub fn made_new(p: *Parser, start: usize) ?*Node {
    const t = oo_type(p, p.pos + 1) ?? return null;
    if (p.kind_at(t.next) != .l_paren) return null;
    const close = closes_at(p, t.next);
    const name = p.text(p.pos + 1);
    const inner = p.text_of(t.next + 1, close).trim();
    const text = if (inner.len != 0) fmt.alloc_print(p.a, $"{t.text}.init({inner})")
        else if (t.made.len != 0) t.made
        else if (name in .{ "Map", "Set", "WeakMap", "HashMap", "HashSet", "Dictionary" }) ".{}"
        else if (name in .{ "Array", "ArrayList", "List" }) ""
        else fmt.alloc_print(p.a, $"{t.text}{{}}");
    const whole = p.cur_span().to(p.span_of(close));
    p.error_with(
        whole, "there's no 'new' here: write 'T{ .field = … }', or call the type's own function ('T.init(…)')",
        if (text.len == 0) null else p.written(whole, text)
    );
    p.go(close + 1);
    p.mend();
    return p.make(p.since(start), .error_node);
}

/// template <typename T> class Box {、template <typename T> T max(T a, T b) {（现在在 template 上）：类型参数写到名字后面、
/// 第一次用到它的参数上，和后面的声明一起换，体下一遍再查
pub fn template_decl(p: *Parser) bool {
    const close = angle_end(p, p.pos + 1);
    if (close == 0) return false;
    const said = "type parameters are ordinary parameters: 'fn first(T: type, xs: []const T) T', 'const Box(T: type) = struct { v: T };'";
    var list = List(u8).init(p.a); // T: type, comptime N: usize
    defer list.deinit();
    var names = List([]const u8).init(p.a);
    defer names.deinit();
    var i = p.pos + 2;
    while (i + 1 < close and p.kind_at(i) == .identifier and p.kind_at(i + 1) == .identifier) {
        const word = p.text(i);
        const kind = if (word in .{ "typename", "class" }) "type" else plain_type(word);
        if (kind == "type") names.push(p.text(i + 1));
        list.print($"{if (list.items.len == 0) "" else ", "}{if (kind == "type") "" else "comptime "}{p.text(i + 1)}: {kind}");
        i += 2;
        if (p.kind_at(i) == .comma) i += 1;
    }
    const known = i == close;
    const next = close + 1;
    const whole = p.cur_span().to(p.span_of(close));
    if (known
            and p.text(next) in .{ "class", "struct" }
            and p.kind_at(next + 1) == .identifier
            and p.kind_at(next + 2) == .l_brace) {
        const end = closes_at(p, next + 2);
        const name = p.text(next + 1);
        p.error_with(
            whole, said,
            if (p.kind_at(end + 1) != .semicolon) null
            else p.written(
                p.cur_span().to(p.span_of(next + 1)), fmt.alloc_print(p.a, $"const {name}({list.items}) = struct")
            )
        );
        p.go(end + 1);
        _ = p.accept(.semicolon);
        p.mend();
        p.silenced = false;
        return true;
    }
    if (known and names.items.len == 1) if (template_fn(p, next, names.items[0])) |f| {
        const from = p.cur_span().begin;
        p.error_with(
            whole,
            said,
            p.written(.{ .begin = from, .end = p.span_of(f.open).begin }, fmt.alloc_print(p.a, $"{f.text} "))
        );
        p.go(closes_at(p, f.open) + 1);
        p.mend();
        p.silenced = false;
        return true;
    };
    p.error_at(whole, said);
    p.go(next);
    p.mend();
    p.silenced = false;
    return true;
}

// T max(T a, T b) {：fn max(a: $T, b: T) T；参数里没用到 T 的写成头一个参数 T: type
fn template_fn(p: *const Parser, from: usize, of: []const u8) ?struct { text: []const u8, open: usize } {
    const t = oo_type(p, from + (p.kind_at(from) == .kw_const) as usize) ?? return null;
    const at = after_marks(p, t.next);
    if (p.kind_at(at) != .identifier or p.kind_at(at + 1) != .l_paren) return null;
    const close = closes_at(p, at + 1);
    const open = body_of(p, close) ?? return null;
    const params = typed_params(p, at + 2, close) ?? return null;
    var list = fmt.alloc_print(p.a, $"{of}: type{if (params.len == 0) "" else ", "}{params}");
    var i: usize = 0;
    while (lexer.find_word(params, of, i)) |k| : (i = k + 1) { // 头一个当类型用的（前面不是参数名的位置）
        if (k == 0 or params[k + of.len ..].starts_with(":")) continue;
        list = fmt.alloc_print(p.a, $"{params[0..k]}${params[k..]}");
        break;
    }
    return .{ .text = fmt.alloc_print(p.a, $"fn {p.text(at)}({list}) {t.text}"), .open };
}

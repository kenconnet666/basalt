//*
C++、Java、C#、Swift、Kotlin 里一整句都不一样的写法：尖括号的类型在前的声明（std::vector<int> v = {1, 2};、List<String> names = new ArrayList<>();）、
std::cout << …、template <typename T>、record / data class、when (x) {、guard let、synchronized (x) {。
做法同 foreign_c.bsl：认得全的那一句换成这里的写法（标成坏的，用到它声明的名字的地方不连带报），认不全的只说一句、跳过去，
后面的照常分析。
*//

import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.core.testing;
import std.core.text.ascii;
import std.io;
import .ast.{Node, Span};
import .lexer;
import .parser;

// ---------------------------------------------------------------- 类型

// 一个类型（从某个记号起）在这里怎么写，next 是后面那个记号。made：空的怎么来（容器、文本；别的是空）
pub const OoType = struct {
    text: []const u8, next: usize, made: []const u8 = "",
    grows: []const u8 = "", // 列表：元素的类型
    generic: bool = false,
    half: bool = false // 合上它的是 >> 的前一半：next 还在那个 >> 上，外面那层用后一半
};

// std::vector<int>、Map<String, List<Integer>>、java.util.List<T>、int、String?。认不得的名字照原样，尖括号换成圆括号
pub fn oo_type(p: *const Parser, from: usize, depth: u32 = 0) ?OoType {
    if (depth > 8 or p.kind_at(from) != .identifier) return null;
    var i = from;
    while (true) { // std::chrono::x、java.util.List：最后一段是名字
        if (p.kind_at(i + 1) == .colon and p.kind_at(i + 2) == .colon and p.kind_at(i + 3) == .identifier) i += 3
        else if (p.kind_at(i + 1) == .dot and p.kind_at(i + 2) == .identifier and p.text(from) in .{ "java", "System" })
            i += 2
        else break;
    }
    const name = p.text(i);
    const a = p.a;
    i += 1;
    var args = List([]const u8).init(a);
    defer args.deinit();
    if (p.kind_at(i) == .lt) {
        i += 1;
        var closed = false;
        while (p.kind_at(i) not in .{ .gt, .shr, .eof }) {
            if (p.kind_at(i) == .int_lit) { // std::array<int, 4>
                args.push(p.text(i));
                i += 1;
            } else {
                const x = oo_type(p, i, depth + 1) ?? return null;
                args.push(x.text);
                i = x.next + x.half as usize;
                closed = x.half;
                if (closed) break;
                while (p.kind_at(i) in .{ .star, .amp }) i += 1;
            }
            if (p.kind_at(i) == .comma) i += 1 else break;
        }
        if (!closed) {
            if (p.kind_at(i) == .shr and depth > 0) {
                var inner = with_args(a, name, args.items);
                inner.next = i;
                inner.half = true;
                return inner;
            }
            if (p.kind_at(i) != .gt) return null;
            i += 1;
        }
    }
    var out = with_args(a, name, args.items);
    out.next = i;
    if (p.kind_at(i) == .question and p.glued(i - 1)) { // String?
        out.text = fmt.alloc_print(a, $"?{out.text}");
        out.made = "null";
        out.next += 1;
    }
    return out;
}

// 名字和类型实参 → 这里的类型
fn with_args(a: mem.Allocator, name: []const u8, args: []const []const u8) OoType {
    const n = args.len;
    const one = if (n > 0) args[0] else "T";
    const two = if (n > 1) args[1] else "V";
    const of: Fn([]const u8, []const u8, []const u8) OoType = |text, made, grows| => .{
        .text, .next = 0, .made, .grows, .generic = true
    };
    return switch (name) {
        "vector", "ArrayList", "List", "LinkedList", "MutableList", "IList", "IEnumerable" => of(
            fmt.alloc_print(a, $"List({one})"), fmt.alloc_print(a, $"List({one}).init(a)"), one
        ),
        "map", "unordered_map", "HashMap", "Map", "Dictionary", "MutableMap", "TreeMap", "LinkedHashMap" => of(
            fmt.alloc_print(a, $"HashMap({one}, {two})"), ".{}", ""
        ),
        "set", "unordered_set", "HashSet", "Set", "MutableSet", "TreeSet" => of(
            fmt.alloc_print(a, $"Set({one})"), ".{}", ""
        ),
        "deque", "queue", "stack", "Queue", "Deque", "ArrayDeque", "Stack" => of(
            fmt.alloc_print(a, $"Deque({one})"), ".{}", ""
        ),
        "priority_queue", "PriorityQueue" => of(fmt.alloc_print(a, $"PriorityQueue({one})"), ".init()", ""),
        "optional", "Optional", "Nullable" => of(fmt.alloc_print(a, $"?{one}"), "null", ""),
        "unique_ptr", "shared_ptr", "weak_ptr" => of(fmt.alloc_print(a, $"*{one}"), "", ""),
        "pair" => of(fmt.alloc_print(a, $".{{ {one}, {two} }}"), "", ""),
        "array" => of(fmt.alloc_print(a, $"[{two}]{one}"), "", ""),
        "span" => of(fmt.alloc_print(a, $"[]{one}"), "", ""),
        else => .{ .text = if (n == 0) plain_type(name) else called(a, name, args), .next = 0, .generic = n != 0 }
    };
}

fn called(a: mem.Allocator, name: []const u8, args: []const []const u8) []const u8 {
    var out = List(u8).init(a);
    out.print($"{name}(");
    for x, i in args, [0..) { out.print($"{if (i > 0) ", " else ""}{x}"); }
    out.push(')');
    return out.to_owned_slice();
}

pub fn plain_type(name: []const u8) []const u8 {
    return switch (name) {
        "int", "Integer", "Int", "Int32", "int32_t" => "i32", "long", "Long", "Int64", "int64_t" => "i64",
        "unsigned", "uint", "UInt", "uint32_t" => "u32", "size_t", "usize" => "usize",
        "short", "Short" => "i16", "byte", "Byte", "char", "Character", "Char" => "u8",
        "double", "Double" => "f64", "float", "Float" => "f32", "boolean", "Boolean", "Bool", "bool" => "bool",
        "string", "String", "string_view" => "[]const u8", else => name
    };
}

// ---------------------------------------------------------------- 语句

/// 停在 { 上、前面是 .名字：xs.map { it * 2 }、xs.filter { x -> x > 2 }（Kotlin、Groovy）、xs.map { $0 * 2 }、xs.map { x in x * 2 }（Swift）
/// 是写在括号外面的 lambda：说一句、带改法，换成 (|it| => it * 2) 的记号接着解析。不是这种的是 false
pub fn trailing_closure(p: *Parser) bool {
    const open = p.pos;
    const close = closes_at(p, open);
    if (p.kind_at(close) != .r_brace or close == open + 1) return false;
    if (p.kind_at(open + 1) == .dot or !ascii.is_lower(p.text(open - 1)[0])) return false; // ast.Span{ .begin = it.begin }：给类型的字段
    var from = open + 1; // 体从哪起
    var names: []const u8 = "";
    var i = from;
    while (p.kind_at(i) == .identifier and p.kind_at(i + 1) == .comma) i += 2;
    const arrow = p.kind_at(i + 1) == .minus and p.kind_at(i + 2) == .gt; // ->
    if (p.kind_at(i) == .identifier and (arrow or (p.text(i + 1) == "in" and i + 2 < close))) {
        names = p.text_of(from, i + 1);
        from = i + if (arrow) 3 else 2 as usize;
    } else for k in [from..close) {
        if (p.kind_at(k) == .identifier and p.text(k) == "it" and p.kind_at(k - 1) != .dot) { names = "it"; break; }
    }
    if (names.len == 0 or from >= close) return false;
    var depth: i32 = 0;
    for k in [from..close) {
        depth += parser.bracket_delta(p.kind_at(k));
        if (p.kind_at(k) == .semicolon or (depth == 0 and p.kind_at(k) == .comma)) return false; // 几句的体：结果写在哪不一样，不替它改
    }
    const at = p.cur_span().to(p.span_of(close));
    const whole = Span{ .begin = p.span_of(open - 1).end, .end = at.end }; // 名字和 { 之间的空格不要了
    const text = fmt.alloc_print(p.a, $"(|{names}| => {p.text_of(from, close)})");
    p.error_with(
        at, fmt.alloc_print(p.a, $"a lambda goes inside the parentheses, with its names in bars: '{text}'"),
        p.written(whole, text)
    );
    p.go(close + 1);
    p.mend();
    p.silenced = false;
    return true;
}

/// 语句开头：std::vector<int> v = {1, 2, 3};、Map<String, Integer> m = new HashMap<>();、std::string s = "hi";、std::cout << x;、
/// guard let x = f() else { return }、synchronized (x) { … }、when (x) { 1 -> … }
pub fn oo_stmt(p: *Parser, start: usize) ?*Node {
    if (p.cur() == .kw_if) return named_is_not(p, start);
    if (p.cur() == .identifier) {
        if (stream_out(p, start) ?? guard_let(p, start) ?? keyword_block(p, start)) |x| return x;
    }
    return typed_decl(p, start) ?? made_in_place(p, start);
}

// 尖括号的类型（或者 std:: 起头的）、一个名字、然后是 = ; ( {：是声明
fn typed_decl(p: *Parser, start: usize) ?*Node {
    if (java_array(p, start)) |x| return x;
    const sealed = p.cur() == .identifier and p.cur_text() in .{ "final", "readonly" } and p.peek(1) == .identifier; // final int k = 3;
    const first = p.pos + (p.cur() == .kw_const or sealed) as usize;
    if (p.kind_at(first) != .identifier) return null;
    // 每条语句都来问一次：先看一眼后面是不是 <、::，不是就不往下看
    const near = p.kind_at(first + 1);
    if (!sealed
            and near != .lt
            and !(near == .colon and p.kind_at(first + 2) == .colon)
            and !(near == .dot and p.text(first) in .{ "java", "System" }))
        return null;
    const t = oo_type(p, first) ?? return null;
    if (!t.generic and !sealed and !(p.text(first) == "std" and p.kind_at(first + 1) == .colon)) return null;
    var i = t.next;
    while (p.kind_at(i) in .{ .amp, .star }) i += 1;
    if (p.kind_at(i) != .identifier) return null;
    const after = p.kind_at(i + 1);
    if (after not in .{ .eq, .semicolon, .l_paren, .l_brace }) return null;
    const end = next_semicolon(p, i + 1) ?? return null;
    const word = if (p.cur() == .kw_const or sealed) "const" else "var";
    var out = List(u8).init(p.a);
    defer out.deinit();
    var known = true;
    var at = i;
    while (at < end) { // Matrix<double> a(2, 2), b(2, 2);
        const stop = next_comma(p, at, end);
        const one = if (p.kind_at(at) == .identifier) typed_name(p, &t, word, at, stop) else "";
        known = known and one.len != 0;
        out.print($"{if (out.items.len == 0) "" else " "}{one}");
        at = stop + 1;
    }
    return replaced(
        p, start, end,
        fmt.alloc_print(
            p.a,
            $"a declaration puts the name first, and a type takes its arguments in parentheses: '{word} {p.text(i)}: {t.text} = …'"
        ),
        if (known) out.to_owned_slice() else ""
    );
}

// 一条声明里的一个名字（第 i 个记号）连它的初值，到第 end 个记号前面：写成这里的一条；译不了的是空的
fn typed_name(p: *Parser, t: *const OoType, word: []const u8, i: usize, end: usize) []const u8 {
    const name = p.text(i);
    const after = if (i + 1 == end) Tok.semicolon else p.kind_at(i + 1);
    // 里面给了东西的：{1, 2, 3}、= {1, 2, 3}；new X<>()、X() 是空的
    const from = i + 1 + (after == .eq) as usize;
    const given = p.text_of(from, end);
    const listed = given.starts_with("{") and given.ends_with("}");
    const inner = if (listed) given[1 .. given.len - 1].trim() else "";
    const empty = given.len == 0 or (listed and inner.len == 0) or given in .{ "()", "std::nullopt", "nullptr", "null" }
        or given.starts_with("new ") or given.starts_with("std::make_unique") or given.starts_with("std::make_shared");
    if (after == .l_paren and !empty) { // v(10)：十个空的，没有一句话的写法；自己的类型调它的 init
        if (t.grows.len != 0) return "";
        if (t.generic and t.made.len == 0) return fmt.alloc_print(p.a, $"{word} {name} = {t.text}.init{given};");
    }
    const value = if (t.grows.len != 0 and listed and inner.len != 0)
        fmt.alloc_print(p.a, $"List({t.grows}).from(a, &.{{ {inner} }})")
        else if (empty) blank(t)
        else if (after == .l_paren) p.text_of(from + 1, end - 1)
        else given;
    const whole = t.grows.len != 0 and value.starts_with("List("); // 类型在右边写着了
    return if (whole) fmt.alloc_print(p.a, $"{word} {name} = {value};")
        else fmt.alloc_print(p.a, $"{word} {name}: {t.text} = {value};");
}

// int[] xs = new int[10];、String[] names = {"a", "b"};（Java、C#）
fn java_array(p: *Parser, start: usize) ?*Node {
    const at = p.pos;
    if (p.cur() != .identifier or p.peek(1) != .l_bracket or p.peek(2) != .r_bracket or p.peek(3) != .identifier)
        return null;
    if (p.kind_at(at + 4) not in .{ .eq, .semicolon }) return null;
    const end = next_semicolon(p, at + 4) ?? return null;
    const elem = plain_type(p.cur_text());
    const name = p.text(at + 3);
    var from = at + 5;
    var text: []const u8 = "";
    if (p.kind_at(at + 4) == .semicolon) text = fmt.alloc_print(p.a, $"var {name}: []{elem} = &.{{}};")
    else {
        if (p.kind_at(from) == .identifier and p.text(from) == "new" and p.kind_at(from + 2) == .l_bracket) {
            const close = closes_at(p, from + 2);
            if (close > from + 3) text = fmt.alloc_print( // new int[10]
                p.a, $"const {name} = mem.alloc(a, {elem}, {p.text_of(from + 3, close)});"
            );
            from = close + 1; // new int[] { 1, 2 }
        }
        const given = p.text_of(from, end);
        if (text.len == 0) text = if (given.starts_with("{") and given.ends_with("}"))
            fmt.alloc_print(p.a, $"var {name} = [_]{elem}{{ {given[1 .. given.len - 1].trim()} }};")
            else fmt.alloc_print(p.a, $"var {name}: []{elem} = {given};");
    }
    return replaced(
        p, start, end,
        "a declaration puts the name first and the brackets in front of the type: 'var xs = [_]i32{ 1, 2 };', or 'mem.alloc(a, i32, n)' for a length known only when it runs",
        text
    );
}

// 没给初值的：空的容器、文本；别的是 undefined
fn blank(t: *const OoType) []const u8 {
    return if (t.made.len != 0) t.made else if (t.text == "[]const u8") "\"\"" else "undefined";
}

// std::cout << "size " << n << std::endl;：一串 << 是一次 println
fn stream_out(p: *Parser, start: usize) ?*Node {
    var i = p.pos;
    if (p.text(i) == "std" and p.kind_at(i + 1) == .colon and p.kind_at(i + 2) == .colon) i += 3;
    if (p.kind_at(i) != .identifier or p.text(i) not in .{ "cout", "cerr", "clog" } or p.kind_at(i + 1) != .shl)
        return null;
    const end = next_semicolon(p, i + 1) ?? return null;
    var text = List(u8).init(p.a);
    defer text.deinit();
    var line = false;
    var at = i + 2;
    while (at < end) {
        var stop = at;
        var depth: i32 = 0;
        while (stop < end and (depth != 0 or p.kind_at(stop) != .shl)) : (stop += 1) depth += lexer_delta(p, stop);
        const piece = p.text_of(at, stop);
        line = piece in .{ "std::endl", "endl", "\"\\n\"", "'\\n'" };
        if (!line) {
            if (piece.starts_with("\"") and piece.ends_with("\"") and piece.len >= 2)
                text.append_slice(piece[1 .. piece.len - 1].replace(p.a, "{", "{{").replace(p.a, "}", "}}"))
            else text.print($"{{{piece}}}");
        }
        at = stop + 1;
    }
    var shown: []const u8 = text.to_owned_slice();
    if (shown.ends_with("\\n") and !line) { // "…\n" 收尾的也是一行
        shown = shown[0 .. shown.len - 2];
        line = true;
    }
    const to = if (p.text(i) == "cout") "print" else "eprint";
    const own = fmt.alloc_print(
        p.a, $"io.{to}{if (line) "ln" else ""}({if (shown.contains("{")) "$" else ""}\"{shown}\");"
    );
    return replaced(
        p, start, end,
        "printing is 'io.println(…)' (import std.io); values go in an interpolated string, '$\"size {n}\"'", own
    );
}

fn lexer_delta(p: *const Parser, i: usize) i32 {
    return parser.bracket_delta(p.kind_at(i));
}

// guard let age = ages["a"] else { return }、guard x > 0 else { return }（Swift）
fn guard_let(p: *Parser, start: usize) ?*Node {
    if (!p.is_ident("guard")) return null;
    var i = p.pos + 1;
    while (p.kind_at(i) not in .{ .eof, .semicolon, .kw_else, .l_brace }) i += 1;
    if (p.kind_at(i) != .kw_else or p.kind_at(i + 1) != .l_brace) return null;
    const close = closes_at(p, i + 1);
    const leave = p.text_of(i + 2, close).trim_chars("; \n");
    const has_name = p.text(p.pos + 1) in .{ "let", "var" }
        and p.kind_at(p.pos + 2) == .identifier
        and p.kind_at(p.pos + 3) == .eq;
    const simple = leave.len != 0 and !leave.contains(";") and !leave.contains("\n");
    if (has_name and simple) return replaced(
        p, start, close, "what to do when it's null goes after '??': 'const x = f() ?? return;'",
        fmt.alloc_print(p.a, $"const {p.text(p.pos + 2)} = {p.text_of(p.pos + 4, i)} ?? {leave};")
    );
    const cond = p.text_of(p.pos + 1, i);
    return replaced(
        p, start, close, "there's no 'guard' here: turn the condition round, 'if (!(cond)) return;'",
        fmt.alloc_print(p.a, $"if (!({cond})) {{ {leave}; }}")
    );
}

// if (shape is not .circle c) return;、if (x is not .slice s or s.len == 0) continue;（C# 的写法：不是就走，名字给后面用）：
// 取出来和走是一句，or 后面的另写一句
fn named_is_not(p: *Parser, start: usize) ?*Node {
    if (p.kind_at(p.pos + 1) != .l_paren) return null;
    const close = closes_at(p, p.pos + 1);
    var word = p.pos + 2;
    while (word < close and !(p.kind_at(word) == .identifier and p.text(word) == "is")) : (word += 1) {
        if (p.kind_at(word) in .{ .kw_and, .kw_or, .l_brace }) return null; // 前面还有别的条件的不好拆
    }
    if (word + 3 >= close or p.text(word + 1) != "not") return null;
    // 名字：接在类型后面、后面就是 ) 或者 or
    var at = word + 3;
    while (at < close) : (at += 1) {
        if (p.kind_at(at) == .identifier and p.kind_at(at - 1) in .{ .identifier, .r_paren, .r_bracket }) break;
    }
    if (at >= close or at + 1 != close and p.kind_at(at + 1) != .kw_or) return null;
    const braces = p.kind_at(close + 1) == .l_brace;
    var end = close + 1;
    if (braces) end = closes_at(p, end) else while (p.kind_at(end) not in .{ .semicolon, .eof }) end += 1;
    if (p.kind_at(end + 1) == .kw_else) return null;
    const leave = p.text_of(if (braces) close + 2 else close + 1, end).trim_chars("; \n");
    var words = leave.split(" ");
    if (leave.contains(";") or (words.next() ?? "") not in .{ "return", "break", "continue" }) return null;
    const name = p.text(at);
    const more = if (at + 1 == close) "" else fmt.alloc_print(p.a, $" if ({p.text_of(at + 2, close)}) {leave};");
    return replaced(
        p, start, end, "'is not' has nothing to give a name to: take the value out, and leave when it's something else",
        fmt.alloc_print(
            p.a,
            $"const {name} = if ({p.text_of(p.pos + 2, word + 1)} {p.text_of(word + 2, at + 1)}) {name} else {leave};{more}"
        )
    );
}

// synchronized (x) { … }、lock (x) { … }、when (x) { … }、using (…) { … }：说一句，整块跳过
fn keyword_block(p: *Parser, start: usize) ?*Node {
    const word = p.cur_text();
    const how = switch (word) {
        "synchronized", "lock" => "a lock is a value here: 'var held = m.lock(); defer held.deinit();' (m is a 'sync.Mutex', import std.thread.sync)",
        "when" => "'when' is 'switch' here: 'switch (x) { 1 => …, in [2..5] => …, else => … }'",
        "using", "with" => "what has to be closed is closed by a 'defer' on the next line: 'var f = …; defer f.close(io);'",
        else => return null
    };
    if (p.peek(1) != .l_paren) return null;
    const close = closes_at(p, p.pos + 1);
    if (p.kind_at(close + 1) != .l_brace or p.t[#min(close + 1, p.t.len - 1)].newline_before) return null;
    p.error_at(p.cur_span(), how);
    p.go(closes_at(p, close + 1) + 1);
    p.mend();
    p.silenced = false;
    return p.make(p.since(start), .{ .block = .{ .stmts = &.{} } });
}

// ---------------------------------------------------------------- 顶层、成员

/// 顶层：template <typename T> struct …、record Point(int x, int y) {}、data class User(val name: String)、extension Point { … }。
/// 是的话说一句、跳过去（记录换成结构体）
pub fn oo_decl(p: *Parser) bool {
    if (p.cur() != .identifier) return false;
    const word = p.cur_text();
    if (word == "template" and p.peek(1) == .lt) return template_decl(p);
    if (word == "extension" and p.peek(1) == .identifier) {
        p.error_at(
            p.cur_span(),
            "a type's methods are written inside its braces, 'const Point = struct { x: f32, fn len(self: *const Point) f32 { … } };'"
        );
        while (p.cur() not in .{ .l_brace, .eof }) _ = p.advance();
        if (p.cur() == .l_brace) p.skip_group();
        p.mend();
        p.silenced = false;
        return true;
    }
    const at = if (word == "record" and p.peek(1) == .identifier) p.pos + 1
        else if (word == "data" and p.kind_at(p.pos + 2) == .identifier) p.pos + 2
        else return false;
    if (p.kind_at(at + 1) != .l_paren) return false;
    const close = closes_at(p, at + 1);
    var fields = List(u8).init(p.a);
    defer fields.deinit();
    var i = at + 2;
    while (i < close) {
        const end = next_comma(p, i, close);
        const one = record_field(p, i, end) ?? return false;
        fields.print($"{if (fields.items.len == 0) "" else ", "}{one}");
        i = end + 1;
    }
    const end = if (p.kind_at(close + 1) == .l_brace) closes_at(p, close + 1)
        else if (p.kind_at(close + 1) == .semicolon) close + 1 else close;
    _ = replaced(
        p, p.pos, end, "a type is declared as a value: 'const Point = struct { x: i32, y: i32 };'",
        fmt.alloc_print(p.a, $"const {p.text(at)} = struct {{ {fields.items} }};")
    );
    return true;
}

/// 类型里的 public: / private: / protected:（C++ 的一段一段）：说一句、跳过去
pub fn access_section(p: *Parser) bool {
    if (p.cur() != .identifier or p.peek(1) != .colon or p.cur_text() not in .{ "public", "private", "protected" })
        return false;
    if (p.kind_at(p.pos + 2) != .r_brace and !p.t[#min(p.pos + 2, p.t.len - 1)].newline_before) return false; // public: u32,：真的字段
    const whole = p.cur_span().to(p.span_of(p.pos + 1));
    p.remark(
        whole, "there are no 'public:' sections: 'pub' goes in front of each declaration others may use",
        .{ .title = "remove it", .begin = whole.begin, .end = whole.end, .text = "" }
    );
    p.go(p.pos + 2);
    return true;
}

// int x（Java、C#）、val name: String = "a"（Kotlin）
fn record_field(p: *const Parser, from: usize, to: usize) ?[]const u8 {
    var i = from;
    if (p.kind_at(i) == .kw_var or p.text(i) in .{ "val", "final" }) i += 1;
    if (p.kind_at(i) == .identifier and p.kind_at(i + 1) == .colon) {
        const t = oo_type(p, i + 2) ?? return null;
        const value = if (p.kind_at(t.next) == .eq) fmt.alloc_print(p.a, $" = {p.text_of(t.next + 1, to)}") else "";
        return fmt.alloc_print(p.a, $"{p.text(i)}: {t.text}{value}");
    }
    const t = oo_type(p, i) ?? return null;
    if (p.kind_at(t.next) != .identifier or t.next + 1 != to) return null;
    return fmt.alloc_print(p.a, $"{p.text(t.next)}: {t.text}");
}

// < 在 open：配它的 > 是第几个记号；没有是 0
pub fn angle_end(p: *const Parser, open: usize) usize {
    var depth: i32 = 0;
    for i in [open..#min(open + 60, p.t.len)) {
        switch (p.kind_at(i)) {
            .lt => depth += 1,
            .gt => depth -= 1,
            .shr => depth -= 2,
            .semicolon, .l_brace, .eof => return 0,
            else => {}
        }
        if (depth <= 0) return i;
    }
    return 0;
}

test "C++、Java 的一句声明整句换成这里的写法" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "std::vector<int> v = {1, 2, 3};", "var v = List(i32).from(a, &.{ 1, 2, 3 });" },
        .{ "std::vector<int> v;", "var v = List(i32).init(a);" },
        .{ "std::map<std::string, std::vector<int>> m;", "var m: HashMap([]const u8, List(i32)) = .{};" },
        .{ "std::string s = \"hi\";", "var s: []const u8 = \"hi\";" },
        .{ "std::optional<int> o = std::nullopt;", "var o: ?i32 = null;" },
        .{ "const std::array<int, 4> xs = {1, 2};", "const xs: [4]i32 = {1, 2};" },
        .{ "List<String> names = new ArrayList<>();", "var names = List([]const u8).init(a);" },
        .{ "Map<String, Integer> count = new HashMap<>();", "var count: HashMap([]const u8, i32) = .{};" },
        .{ "Box<Dog> kept = make();", "var kept: Box(Dog) = make();" },
        .{ "final int k = 3;", "const k: i32 = 3;" },
        .{ "int[] xs = new int[10];", "const xs = mem.alloc(a, i32, 10);" },
        .{ "String[] names = {\"a\", \"b\"};", "var names = [_][]const u8{ \"a\", \"b\" };" },
        .{ "int[] ys = new int[] { 1, 2 };", "var ys = [_]i32{ 1, 2 };" },
        .{ "std::cout << \"size \" << v.size() << std::endl;", "io.println($\"size {v.size()}\");" },
        .{ "std::cerr << \"bad\\n\";", "io.eprintln(\"bad\");" },
        .{ "guard let age = ages.get(\"a\") else { return }", "const age = ages.get(\"a\") ?? return;" },
        .{ "guard n > 0 else { return }", "if (!(n > 0)) { return; }" },
        .{ "if (s is not .circle c) return;", "const c = if (s is .circle c) c else return;" },
        .{ "if (self.top() is not Node n) { return; }", "const n = if (self.top() is Node n) n else return;" },
        .{
            "if (f.ty is not .slice s or s.len == 0) continue;",
            "const s = if (f.ty is .slice s) s else continue; if (s.len == 0) continue;"
        }
    };
    for .{ from, to } in cases {
        const text = fmt.alloc_print(a, $"fn f() void {{\n    {from}\n    const after = 1;\n}}\n");
        var diags = lexer.Diags{ .a };
        _ = parser.parse(a, text, &diags);
        errdefer io.eprintln($"{from} → {if (diags.list.items.len == 0) "nothing" else if (diags.list.items[0].fix) |x| x.text else diags.list.items[0].message}");
        try #expect(diags.list.items.len == 1); // 只报这一处，后面的照常
        try #expect(diags.list.items[0].fix.!.text == to);
    }
}

test "记录、data class 换成结构体；template、extension 说一句、后面的照常分析" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "record Point(int x, int y) {}", "const Point = struct { x: i32, y: i32 };" },
        .{
            "data class User(val name: String, var age: Int = 0)",
            "const User = struct { name: []const u8, age: i32 = 0 };"
        },
        .{ "template <typename T, int N>", "" },
        .{ "extension Point { func twice() -> Point { Point(x: x * 2) } }", "" }
    };
    for .{ from, to } in cases {
        var diags = lexer.Diags{ .a };
        const m = parser.parse(a, fmt.alloc_print(a, $"{from}\nfn after() void {{}}\n"), &diags);
        try #expect(diags.list.items.len == 1 and m.decls.len == 1);
        try #expect((if (diags.list.items[0].fix) |x| x.text else "") == to);
    }
}

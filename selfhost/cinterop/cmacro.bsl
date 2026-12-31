//*
函数式的宏翻成函数（syntax.md 第 17.2 节，2026-12-29 自己定的，取代“函数式的宏不翻”）：lua_pop(L, n)、deflateInit(s, level)、
VK_MAKE_API_VERSION(…) 这些在 C 里和函数一样用。宏没有类型，类型让 clang 说，不猜：

1. 当 C++ 读一遍头文件，每个宏调一次，实参是“能转成任何类型”的 __bs_any<第几个>{}。它在哪里被转成了什么，那个参数就是什么类型
   （lua_settop(L, …) 要 lua_State *）。参加算术、比较的转不了：那个参数换成一个 int 再试，挑 int 最少的一种。
   拿来取字段的（(B)->n）看字段名：模块里只有一个结构体有这几个字段的，就是指着它的指针。
2. 照这些类型写成 C 的 static inline 函数，返回类型是 __typeof__(宏(…))，接在头文件后面再读一遍：之后和头文件里的 static inline 一样翻
   （cimport 的 function：C 包装 __bs_w_名字，体里就是这个宏）。

翻不了的照旧列在跳过的里：参数拿去拼名字、变成字符串的（# 和 ##），参数是类型名的，变参的，语句写的（除了 do { … } while (0)），
每次调用类型都不一样、连一个 int 也不收的。
*//

import std.core.fmt;
import std.core.mem;
import std.core.text.ascii;
import std.core.collections.{List, Set};
import .clang;

/// 一个函数式的宏
pub const Macro = struct {
    name: []const u8,
    params: []const []const u8,
    body: []const u8,
    known: [][]const u8 = &.{}, // 看字段名认出来的（"luaL_Buffer *"）；认不出的是空的
    types: []const []const u8 = &.{}, // 探出来的：每个参数的 C 类型
    result: []const u8 = "", // 返回的类型的名字（size_t）；C 和 C++ 可能不一样的（比较的结果、字符）是空的，让 C 求
    statement: bool = false, // do { … } while (0)：没有值
};

/// text 里 at 处定义的宏（at 指着名字）；变参的、体里有 # 的给 why
pub fn read(@arena a: mem.Allocator, text: []const u8, at: usize, name: []const u8, why: *[]const u8) ?Macro {
    why.* = "a function-like macro";
    var i = at + name.len;
    if (i >= text.len or text[i] != '(') return null;
    i += 1;
    var params = List([]const u8).init(a);
    const close = (text[i..].index_of(")") ?? return null) + i;
    for p in text[i..close].split(",") {
        const one = p.replace(a, "\\\n", " ").trim();
        if (one.contains("...")) { why.* = "a variadic macro"; return null; }
        if (one.len != 0) params.push(one);
    }
    // 体：到行尾，行末的 \ 接着下一行；注释去掉
    var body = List(u8).init(a);
    i = close + 1;
    while (i < text.len) {
        const c = text[i];
        if (c == '\\' and text[i + 1 ..].starts_with("\r\n")) { i += 3; body.push(' '); continue; }
        if (c == '\\' and text[i + 1 ..].starts_with("\n")) { i += 2; body.push(' '); continue; }
        if (c == '\n' or c == '\r') break;
        if (text[i..].starts_with("//")) break;
        if (text[i..].starts_with("/*")) {
            i += (text[i..].index_of("*/") ?? return null) + 2;
            body.push(' ');
            continue;
        }
        if (c == '"' or c == '\'') { // 字符串里的 # 不算
            const from = i;
            i += 1;
            while (i < text.len and text[i] != c) i += if (text[i] == '\\') 2 else 1;
            i = #min(i + 1, text.len);
            body.append_slice(text[from..i]);
            continue;
        }
        if (c == '#') { why.* = "a macro that pastes names or quotes its arguments"; return null; }
        body.push(c);
        i += 1;
    }
    const b = body.items.trim();
    if (b.len == 0) { why.* = "a macro that expands to nothing"; return null; }
    const statement = b.starts_with("do") and b.len > 2 and !ascii.is_ident(b[2]);
    if (!statement and b[0] == '{') return null;
    return .{ .name, .params = params.items, .body = b, .statement };
}

// 哪几个参数换成 int：一位一个。少的在前；参数多的只试没有、一个、全部
fn masks(@arena a: mem.Allocator, n: usize) []const u32 {
    var out = List(u32).init(a);
    const all = (1 as u32 << n as u5) - 1;
    if (n <= 3) {
        for bits in [0 .. n + 1) { for m in [0 .. all + 1) { if (#pop_count(m) == bits) out.push(m); } }
    } else {
        out.push(0);
        for i in [0..n) { out.push(1 as u32 << i as u5); }
        out.push(all);
    }
    return out.items;
}

fn call(@arena a: mem.Allocator, m: *const Macro, mask: u32) []const u8 {
    var out = List(u8).init(a);
    out.print($"{m.name}(");
    for _, i in m.params, [0..) {
        if (i != 0) out.append_slice(", ");
        const known = if (i < m.known.len) m.known[i] else "";
        if (known.len != 0) out.print($"__bs_of<{known}>()")
        else if (mask >> i as u5 & 1 != 0) out.append_slice("__bs_int()") else out.print($"__bs_any<{i}>{{}}");
    }
    out.push(')');
    return out.items;
}

/// 探类型用的 C++：接在 #include 后面，一种试法一行
pub fn probes(@arena a: mem.Allocator, includes: []const u8, macros: []const Macro) []const u8 {
    var out = List(u8).init(a);
    out.append_slice(includes);
    // int 不能和空指针比：不然 p == NULL 的 p 会当成 int
    out.append_slice("#undef NULL\n#define NULL nullptr\ntemplate <int I> struct __bs_any { template <class T> operator T() const; };\ntemplate <class T> T __bs_of();\nint __bs_int();\n");
    for *m, k in macros, [0..) {
        for mask in masks(a, m.params.len) {
            const c = call(a, m, mask);
            if (m.statement) out.print($"void __bs_p_{k}_{mask}() {{ {c}; }}\n")
            else out.print($"decltype(auto) __bs_p_{k}_{mask}() {{ return ({c}); }}\n");
        }
    }
    return out.items;
}

/// 从探过的 C++ 里取类型；bad 是报了错的行（从 1 数）。取不出来的宏 types 留空
pub fn settle(
    @arena a: mem.Allocator, api: *const clang.Api, top: []const clang.Cursor, bad: *const Set(u32), macros: []Macro
) void {
    var done: Set(usize) = .{};
    defer done.deinit(a);
    for d in top { // 一个宏的几种试法按 int 从少到多排着：头一个行的就是它
        if (d.kind != clang.CursorKind.function_decl) continue;
        const name = api.take(a, api.get_cursor_spelling(d));
        const rest = name.strip_prefix("__bs_p_") ?? continue;
        const cut = rest.index_of("_") ?? continue;
        const k = fmt.parse_int(usize, rest[0..cut], 10) catch continue;
        const mask = fmt.parse_int(u32, rest[cut + 1 ..], 10) catch continue;
        var line: u32 = 0;
        api.get_expansion_location(api.get_cursor_location(d), null, &line, null, null);
        if (bad.contains(line) or done.contains(k)) continue;
        const m = &macros[k];
        const types = mem.alloc(a, []const u8, m.params.len);
        for *t, i in types, [0..) {
            t.* = if (i < m.known.len and m.known[i].len != 0) m.known[i]
                else if (mask >> i as u5 & 1 != 0) "int"
                else "";
        }
        find(a, api, d, "", "", false, types);
        var whole = true;
        for t in types { whole = whole and t.len != 0; }
        if (!whole) continue; // 没用到的参数、只拿去求 sizeof 的：不知道是什么
        done.put(a, k);
        m.types = types;
        const r = api.take(a, api.get_type_spelling(api.get_result_type(api.get_cursor_type(d)))).trim_end(" &"); // 读出来的是值
        if (r.starts_with("const char (&)[") or r.starts_with("const char (")) m.result = "const char *" // 字符串字面量
        else if (plain(r) and r != "bool" and !r.contains("char") and !r.contains("__bs_")) m.result = r;
    }
}

// 只知道是个地址：明写的转换 (char *)(L) 什么指针都收
fn any_pointer(t: []const u8) bool {
    return t == "void *" or t == "const void *";
}

// into：外面最近的一次转换转成了什么；cast：外面紧挨着的是明写的转换；asked：它是哪个函数的实参的话，那个参数声明里写的类型（size_t、lua_CFunction：名字比展开的好认）
fn find(
    @arena a: mem.Allocator, api: *const clang.Api, at: clang.Cursor, into: []const u8, asked: []const u8,
    cast: bool, types: [][]const u8
) void {
    const kids = clang.children(a, api, at);
    var callee = clang.Type{ .kind = clang.TypeKind.invalid, .data = .{ null, null } };
    if (at.kind == clang.CursorKind.call_expr and kids.len != 0) {
        callee = api.get_cursor_type(kids[0]);
        if (callee.kind == clang.TypeKind.pointer) callee = api.get_pointee_type(callee);
    }
    for k, n in kids, [0..) {
        const t = api.get_cursor_type(k);
        const own = api.take(a, api.get_type_spelling(t));
        const bare = own.strip_prefix("const ") ?? own;
        if (bare.strip_prefix("__bs_any<")) |r| {
            const i = fmt.parse_int(usize, r[0 .. r.index_of(">") ?? r.len], 10) catch continue;
            const say = if (asked.len != 0) asked else into;
            if (say.len != 0 and i < types.len and (types[i].len == 0 or types[i] == "bool" or any_pointer(types[i])))
                types[i] = say;
            continue;
        }
        var want = asked;
        if (n != 0 and callee.kind == clang.TypeKind.function_proto) {
            const p = api.get_arg_type(callee, n as u32 - 1);
            const same = p.kind != clang.TypeKind.invalid
                and api.take(a, api.get_type_spelling(api.get_canonical_type(p))) == api.take(
                    a, api.get_type_spelling(api.get_canonical_type(t))
                );
            want = if (same) api.take(a, api.get_type_spelling(api.get_unqualified_type(p))) else "";
        }
        // x.operator T()：调用的孩子头一个是成员
        const inner = clang.children(a, api, k);
        const calls = k.kind == clang.CursorKind.call_expr;
        const converts = calls and inner.len != 0 and inner[0].kind == clang.CursorKind.member_ref_expr;
        // (char *)(L)：转成什么是宏里头的事，给它什么指针都行
        const written = cast and converts and own.ends_with("*");
        const to = if (written) (if (own.starts_with("const ")) "const void *" else "void *") else own;
        const inside = k.kind == clang.CursorKind.cstyle_cast_expr
            or cast and (k.kind in .{ clang.CursorKind.paren_expr, clang.CursorKind.unexposed_expr });
        find(
            a, api, k, if (converts) to else if (calls) "" else into, if (calls and !converts) "" else want, inside,
            types
        );
    }
}

/// 各个参数在体里取了哪些字段（(B)->n、B->size）；没取过的是空的
pub fn fields_of(@arena a: mem.Allocator, m: *const Macro) []const []const []const u8 {
    const out = mem.alloc(a, []const []const u8, m.params.len);
    for *o, p in out, m.params {
        var names = List([]const u8).init(a);
        var from: usize = 0;
        while (m.body[from..].index_of(p)) |k| {
            const at = from + k;
            from = at + p.len;
            if (at != 0 and ascii.is_ident(m.body[at - 1])) continue;
            var i = from;
            while (i < m.body.len and (m.body[i] == ' ' or m.body[i] == ')')) i += 1;
            if (!m.body[i..].starts_with("->")) continue;
            i += 2;
            while (i < m.body.len and m.body[i] == ' ') i += 1;
            var end = i;
            while (end < m.body.len and ascii.is_ident(m.body[end])) end += 1;
            if (end > i) names.push(m.body[i..end]);
        }
        o.* = names.items;
    }
    return out;
}

/// 认出来的顺着传：参数原样交给另一个宏，那边知道是指着什么的，这边也就知道（#define empty(l) (len(l) == 0)）
pub fn spread(macros: []Macro) void {
    var more = true;
    while (more) {
        more = false;
        for *m in macros {
            for p, i in m.params, [0..) {
                if (m.known[i].len != 0) continue;
                const k = handed(m, p, macros) ?? continue;
                m.known[i] = k;
                more = true;
            }
        }
    }
}

// 参数 p 在 m 的体里原样（外面可以套括号）当了哪个宏的哪个参数
fn handed(m: *const Macro, p: []const u8, macros: []const Macro) ?[]const u8 {
    for *o in macros {
        var from: usize = 0;
        while (m.body[from..].index_of(o.name)) |k| {
            const at = from + k;
            from = at + o.name.len;
            if (at != 0 and ascii.is_ident(m.body[at - 1]) or from >= m.body.len or m.body[from] != '(') continue;
            var depth: usize = 0;
            var nth: usize = 0;
            var start = from + 1;
            for c, i in m.body[from..], [from..) {
                if (c == '(') depth += 1;
                const ends = c == ')' and depth == 1;
                if (ends or (c == ',' and depth == 1)) {
                    if (m.body[start..i].trim(" ()") == p and nth < o.known.len and o.known[nth].len != 0)
                        return o.known[nth];
                    nth += 1;
                    start = i + 1;
                }
                if (ends) break;
                if (c == ')') depth -= 1;
            }
        }
    }
    return null;
}

/// 宏的体只是一个名字（#define lua_strlen lua_rawlen）时是那个名字
pub fn alias(@arena a: mem.Allocator, text: []const u8, at: usize, name: []const u8) ?[]const u8 {
    var rest = text[#min(at + name.len, text.len)..];
    rest = rest[0 .. rest.index_of("\n") ?? rest.len];
    if (rest.index_of("/*")) |k| rest = rest[0..k];
    if (rest.index_of("//")) |k| rest = rest[0..k];
    const b = mem.dupe(a, u8, rest.trim(" \t\r()"));
    if (b.len == 0 or !ascii.is_ident_start(b[0])) return null;
    for ch in b { if (!ascii.is_ident(ch)) return null; }
    return b;
}

// 能直接写在名字前面的类型：size_t、const char *；函数指针、数组、引用要放进 __typeof__
fn plain(t: []const u8) bool {
    for ch in t { if (!ascii.is_ident(ch) and ch != ' ' and ch != '*') return false; }
    return t.len != 0;
}

/// 探出了类型的写成 C 的 static inline 函数，一个一行；tags 是没有 typedef 的结构体这些（C++ 里直接写名字，C 要 typedef 一下）
pub fn functions(@arena a: mem.Allocator, tags: []const [2][]const u8, macros: []const Macro) []const u8 {
    var out = List(u8).init(a);
    for t in tags { out.print($"typedef {t[0]} {t[1]} {t[1]};\n"); }
    for *m in macros {
        if (m.types.len != m.params.len) continue;
        var ps = List(u8).init(a);
        var as_values = List(u8).init(a);
        for t, i in m.types, [0..) {
            const sep = if (i == 0) "" else ", ";
            if (plain(t)) ps.print($"{sep}{t} {m.params[i]}") else ps.print($"{sep}__typeof__({t}) {m.params[i]}");
            as_values.print($"{sep}*(__typeof__({t}) *)0");
        }
        const args = m.params.join(a, ", ");
        // (名字)：不当宏展开；0, x：数组、字符串字面量退化成指针
        if (m.statement)
            out.print($"static inline void ({m.name})({if (ps.items.len == 0) "void" else ps.items}) {{ {m.name}({args}); }}\n")
        else out.print($"static inline {if (m.result.len != 0) m.result else fmt.alloc_print(a, $"__typeof__((0, {m.name}({as_values.items})))")} ({m.name})({if (ps.items.len == 0) "void" else ps.items}) {{ return {m.name}({args}); }}\n");
    }
    return out.items;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "函数式的宏：参数、体（接行、注释），翻不了的说为什么；取的字段、顺着传、别名" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const text = "#define pop(L,n)   settop(L, \\\n   -(n)-1) /* 注 */ // 尾\n#define V(f, ...) f(__VA_ARGS__)\n#define S(x) #x\n#define H(x) f(\"#\", x)\n#define E(x)\n#define len2(l) ((l)->len)\n#define empty(l) (len2((l)) == 0)\n#define old len2 // 别名\n#define two 2\n";
    const at: Fn([]const u8) usize = |n| => text.index_of(fmt.alloc_print(a, $"#define {n}")).! + 8;
    const pop = read(a, text, at("pop"), "pop", &why).!;
    try #expect(pop.params.len == 2 and pop.params[1] == "n" and pop.body == "settop(L,     -(n)-1)");
    try #expect(read(a, text, at("V("), "V", &why) == null and why == "a variadic macro");
    try #expect(read(a, text, at("S("), "S", &why) == null and why.contains("quotes"));
    try #expect(read(a, text, at("H("), "H", &why).!.body.contains("#"));
    try #expect(read(a, text, at("E("), "E", &why) == null and why.contains("nothing"));
    var ms = [_]Macro{ read(a, text, at("len2"), "len2", &why).!, read(a, text, at("empty"), "empty", &why).! };
    try #expect(fields_of(a, &ms[0])[0][0] == "len" and fields_of(a, &ms[1])[0].len == 0);
    for *m in &ms { m.known = mem.alloc(a, []const u8, 1); m.known[0] = ""; }
    ms[0].known[0] = "list *";
    spread(&ms);
    try #expect(ms[1].known[0] == "list *");
    try #expect(alias(a, text, at("old"), "old").! == "len2" and alias(a, text, at("two"), "two") == null);
    try #expect(masks(a, 2).len == 4 and masks(a, 2)[3] == 3 and masks(a, 5).len == 7);
}

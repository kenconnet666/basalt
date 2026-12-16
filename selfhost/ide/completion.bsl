//*
LSP 的补全（同 C++ 版 compiler/daemon/queries.cpp 的 completion）：按光标前的字符分位置——字符串、注释里、正在起名字时不补，
@ 后面是属性，@allow(.…) 里是警告的种类，# 后面是内建，. 后面是成员，别处是名字。名字和成员把打了一半的名字换成探针
（sema/code_index.bsl 的 Probe）再查一遍，拿那里能写的名字；语句还没写完时补一个 ; 再试；探针没碰到（有语法错、在没查的代码里）
时按语法树给光标所在函数的参数和局部、文件顶层的声明。名字的位置再加上关键字、基本类型。
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.fmt;
import std.core.collections.{List, Set};
import std.lsp.protocol;
import std.lsp.{Text, Encoding};
import ..syntax.ast;
import ..syntax.lexer;
import ..syntax.lexer.{Diags};
import ..syntax.parser;
import ..sema.checker.{warning_kinds, attribute_names};
import ..sema.builtins.{builtin_names};
import ..sema.calls.{wait_forms};
import ..sema.code_index.{SymbolKind, Probe};
import .analysis.{Session, Analysis};
import .queries.{doc_of};

const Place = enum { none, attr, allow_kind, builtin, member, names };

// 写在合适位置的上下文关键字、基本类型、类型的位置上的关键字
const context_words = [_][]const u8{ "test", "bench", "fuzz", "where", "noalias", "from", "is", "in", "not" };
const primitives = [_][]const u8{ "void", "bool", "u8", "u16", "u32", "u64", "u128", "usize", "i8", "i16", "i32", "i64", "i128", "isize", "f16", "bf16", "f32", "f64", "f80", "f128", "d64", "d128", "d256", "d512", "type", "anyopaque", "anyerror", "noreturn" };
const type_words = [_][]const u8{ "struct", "enum", "union", "interface", "opaque", "fn", "error", "Self", "distinct" };

// 光标前打了一半的名字从 start 开始：它在什么位置
fn place_of(a: mem.Allocator, text: []const u8, start: u32) Place {
    var diags = Diags{ .a };
    const toks = lexer.lex(a, text, &diags).!;
    const run_place_of: Fn() Place = || => {
        var prev: ?lexer.Token = null;
        var gap: u32 = 0; // 光标前最后一个记号的末尾
        for t in toks {
            if (t.kind == .eof or t.begin >= start) break;
            const text_like = t.kind == .string_lit or t.kind == .char_lit or t.kind == .ml_string_line or t.kind == .istring_text or t.kind == .istring_begin;
            if (text_like and start < t.end + (if (t.kind == .ml_string_line) 1 else 0)) return .none; // 字符串行：停在行尾也算在里面
            prev = t;
            if (t.end <= start) gap = t.end;
        }
        // 注释不出记号：光标前最后一个记号到光标所在的行之间有没关上的 //* 块（按整行的 //*、*// 数），或者这一行光标前有 //
        var bol = start;
        while (bol > 0 and text[bol - 1] != '\n') bol -= 1;
        var depth: u32 = 0;
        var ls: u32 = 0;
        if (gap != 0) { // gap 那一行前面是代码：从下一行起
            ls = if (text[gap..].index_of("\n")) |nl| gap + nl as u32 + 1 else bol;
        }
        while (ls < bol) {
            const m = lexer.block_mark(text, ls);
            if (m == .open) depth += 1 else if (m == .close and depth > 0) depth -= 1;
            const eol = text[ls..].index_of("\n") orelse break;
            ls += eol as u32 + 1;
        }
        if (depth > 0) return .none;
        var c = #max(gap, bol);
        while (c + 1 < start) : (c += 1) {
            if (text[c] == '/' and text[c + 1] == '/') return .none;
        }
        if (prev) |p| {
            if ((p.kind == .kw_const or p.kind == .kw_var or p.kind == .kw_fn) and p.end <= start) return .none; // 正在起名字
        }
        var k = start;
        while (k > 0 and (text[k - 1] == ' ' or text[k - 1] == '\t')) k -= 1;
        if (k > 0 and text[k - 1] == '@') return .attr;
        if (k > 0 and text[k - 1] == '#') return .builtin;
        if (k > 0 and text[k - 1] == '.' and !(k > 1 and text[k - 2] == '.')) {
            var j = k - 1; // @allow(.unused, .探针)：补警告的种类
            while (j > 0 and (ascii.is_ident(text[j - 1]) or text[j - 1] == ' ' or text[j - 1] == ',' or text[j - 1] == '.')) j -= 1;
            if (j > 0 and text[j - 1] == '(' and text[0 .. j - 1].trim_end().ends_with("@allow")) return .allow_kind;
            return .member;
        }
        return .names;
    };
    const outcome = run_place_of();
    mem.free(a, toks);
    diags.deinit();
    return outcome;
}

// 探针没碰到时按语法树给：光标所在函数的参数、光标前声明的局部（解析器出错恢复以后还在的），文件顶层的声明和 import 绑的名字
fn syntactic_names(a: mem.Allocator, text: []const u8, start: u32, out: *Probe) void {
    var diags = Diags{ .a };
    const m = parser.parse(a, text, &diags);
    for d in m.decls {
        if (d.data != .fn_decl or start < d.span.begin or start > d.span.end) continue;
        const fd = d.data.fn_decl;
        const body = fd.body orelse continue;
        var nodes: List(*ast.Node) = .{};
        ast.walk(a, body, &nodes).!;
        var i = nodes.items.len;
        while (i > 0) { // 近的先
            i -= 1;
            const n = nodes.items[i];
            if (n.data == .var_decl and n.span.end <= start) add(out, n.data.var_decl.name, .local);
        }
        for p in fd.params { add(out, p.name, .param); }
        nodes.deinit(a);
    }
    for d in m.decls {
        switch (d.data) {
            .fn_decl => |f| add(out, f.name, .function),
            .import_decl => |imp| {
                if (imp.items.len != 0) {
                    for it in imp.items { add(out, it.name, .module); }
                } else if (!imp.glob) {
                    add(out, if (imp.alias.len != 0) imp.alias else if (imp.path.len != 0) imp.path[^1] else "", .module);
                }
            },
            .var_decl => |v| {
                const val: ?*ast.Node = v.value;
                const k: SymbolKind = if (val != null and val.?.data == .container_type) switch (val.?.data.container_type.kind) {
                    .enum_ => .enum_,
                    .union_ => .union_,
                    .struct_ => .struct_,
                } else if (val != null and val.?.data == .interface_type) .interface_ else if (v.is_const) .constant else .variable;
                add(out, v.name, k);
            },
            else => {},
        }
    }
    diags.deinit();
}

fn add(out: *Probe, name: []const u8, kind: SymbolKind) void {
    if (name.len == 0) return;
    for it in out.items.items {
        if (it.label == name) return;
    }
    out.items.push(out.a, .{ .label = mem.dupe(out.a, u8, name).!, .kind }).!;
}

fn item_kind(k: SymbolKind) protocol.CompletionItemKind {
    return switch (k) {
        .local, .param, .variable => .variable,
        .constant => .constant,
        .function => .function,
        .method => .method,
        .field => .field,
        .struct_, .union_ => .struct_,
        .enum_ => .enum_,
        .interface_ => .interface_,
        .type, .type_param => .type_parameter,
        .enum_member => .enum_member,
        .module => .module,
        .operator => .operator,
    };
}

// 数学符号的输入（syntax.md 第 6.4 节的符号运算符）：光标前是 \名字 时补成符号（\otimes → ⊗、\cup → ∪，名字同 LaTeX、Julia），
// 整段 \名字 换掉（编辑器默认只换名字那一段，所以每项带 textEdit）。字符串、注释里不补；不是这种位置给 null
const MathSymbol = struct { name: []const u8, sym: []const u8 };
const math_symbols = [_]MathSymbol{
    .{ .name = "circ", .sym = "∘" },       .{ .name = "otimes", .sym = "⊗" },  .{ .name = "oplus", .sym = "⊕" },
    .{ .name = "odot", .sym = "⊙" },       .{ .name = "times", .sym = "×" },   .{ .name = "cdot", .sym = "⋅" },
    .{ .name = "cup", .sym = "∪" },        .{ .name = "cap", .sym = "∩" },     .{ .name = "in", .sym = "∈" },
    .{ .name = "notin", .sym = "∉" },      .{ .name = "subset", .sym = "⊂" },  .{ .name = "subseteq", .sym = "⊆" },
    .{ .name = "supset", .sym = "⊃" },     .{ .name = "supseteq", .sym = "⊇" }, .{ .name = "approx", .sym = "≈" },
    .{ .name = "equiv", .sym = "≡" },
};

pub fn symbols(a: mem.Allocator, doc: Text, offset0: u32, enc: Encoding) ?protocol.CompletionList {
    const text = doc.bytes;
    const offset = #min(offset0 as usize, text.len) as u32;
    var start = offset;
    while (start > 0 and ascii.is_alpha(text[start - 1])) start -= 1;
    if (start == 0 or text[start - 1] != '\\') return null;
    if (start >= 2 and text[start - 2] == '\\') return null; // \\ 是多行字符串
    if (place_of(a, text, start - 1) == .none) return null;
    const prefix = text[start..offset];
    const range = protocol.Range{ .start = doc.position_of(start - 1, enc), .end = doc.position_of(offset, enc) };
    var items: List(protocol.CompletionItem) = .{};
    for m in math_symbols {
        if (!m.name.starts_with(prefix)) continue;
        items.push(a, .{
            .label = fmt.alloc_print(a, $"\\{m.name}").!,
            .kind = .operator,
            .detail = m.sym,
            .filter_text = fmt.alloc_print(a, $"\\{m.name}").!,
            .text_edit = .{ .text_edit = .{ .range, .new_text = m.sym } },
        }).!;
    }
    return .{ .is_incomplete = false, .items = items.to_owned_slice(a).! };
}

fn is_type_kind(k: SymbolKind) bool {
    return switch (k) {
        .struct_, .enum_, .union_, .interface_, .type, .module => true,
        else => false,
    };
}

// 补全的列表（从 a 分配）；text 是文档现在的文字，offset 在它里面
const Items = struct {
    a: mem.Allocator,
    prefix: []const u8,
    seen: Set([]const u8) = .{},
    list: List(protocol.CompletionItem) = .{},

    fn add(self: *Items, label: []const u8, kind: protocol.CompletionItemKind, detail: []const u8, sort: []const u8, docs: []const u8) void {
        if (label.len < self.prefix.len or !ascii.eql_ignore_case(label[0..self.prefix.len], self.prefix)) return;
        if (self.seen.put(self.a, label).!) return; // 原来就有
        self.list.push(self.a, .{
            .label,
            .kind,
            .sort_text = sort,
            .detail = if (detail.len == 0) null else detail,
            .documentation = if (docs.len == 0) null else .{ .markup_content = .{ .kind = "markdown", .value = docs } },
        }).!;
    }
};

pub fn completion(s: *Session, a: mem.Allocator, path: []const u8, text: []const u8, offset0: u32) mem.Error!protocol.CompletionList {
    const offset = #min(offset0 as usize, text.len) as u32;
    var start = offset;
    var end = offset;
    while (start > 0 and ascii.is_ident(text[start - 1])) start -= 1;
    while (end < text.len and ascii.is_ident(text[end])) end += 1; // 光标在名字中间：整个名字换成探针
    var out = Items{ .a, .prefix = text[start..offset] };
    const place = place_of(a, text, start);
    switch (place) {
        .none => {},
        .attr => for n in attribute_names { out.add(n, .property, "attribute", fmt.alloc_print(a, $"1{n}").!, ""); },
        .allow_kind => for n in warning_kinds { out.add(n, .enum_member, "kind of warning", fmt.alloc_print(a, $"1{n}").!, ""); },
        .builtin => for n in builtin_names { out.add(n, .function, "builtin", fmt.alloc_print(a, $"1{n}").!, ""); },
        .member, .names => {
            // 半个名字换成探针再查；语句还没写完（后面紧跟着下一句）时补一个 ; 再试
            var probe = Probe{ .a, .name = "basalt_completion_probe_" };
            var an: ?*Analysis = null;
            const release: Fn() void = || => { if (an) |x| x.destroy(); };
            for suffix in ([_][]const u8{ "", ";" }) {
                probe.items.clear();
                probe.hit = false;
                probe.member = false;
                probe.types_only = false;
                if (an) |x| x.destroy();
                const probed = fmt.alloc_print(a, $"{text[0..start]}{probe.name}{suffix}{text[end..]}") catch |err| { release(); probe.deinit(); return err; };
                an = s.probe(path, probed, &probe) catch |err| { release(); probe.deinit(); return err; };
                if (probe.hit) break;
            }
            if (!probe.hit and place == .names) syntactic_names(a, text, start, &probe);
            for it, i in probe.items.items, [0..) {
                if (probe.types_only and !is_type_kind(it.kind)) continue;
                const docs = if (probe.hit and an != null and an.?.known(it.decl)) doc_of(an.?, a, it.decl, it.kind, it.label) else "";
                out.add(it.label, item_kind(it.kind), it.detail, fmt.alloc_print(a, $"0{i:05}") catch |err| { release(); probe.deinit(); return err; }, docs); // 里层的先（探针记的先后）
            }
            if (place == .names and !probe.member) {
                if (!probe.types_only) {
                    for k in lexer.keywords { out.add(k.text, .keyword, "", fmt.alloc_print(a, $"9{k.text}") catch |err| { release(); probe.deinit(); return err; }, ""); }
                    for w in context_words { out.add(w, .keyword, "", fmt.alloc_print(a, $"9{w}") catch |err| { release(); probe.deinit(); return err; }, ""); }
                } else {
                    for w in type_words { out.add(w, .keyword, "", fmt.alloc_print(a, $"9{w}") catch |err| { release(); probe.deinit(); return err; }, ""); }
                }
                for w in primitives { out.add(w, .type_parameter, "", fmt.alloc_print(a, $"8{w}") catch |err| { release(); probe.deinit(); return err; }, ""); }
            }
            release();
            probe.deinit();
        },
    }
    return .{ .is_incomplete = false, .items = out.list.items };
}

// ---------------------------------------------------------------- 测试

import std.io;
import std.core.testing;

fn labels(a: mem.Allocator, l: protocol.CompletionList) []const u8 {
    var out: List(u8) = .{};
    for it in l.items {
        out.append_slice(a, it.label).!;
        out.push(a, ' ').!;
    }
    return out.to_owned_slice(a).!;
}

test "LSP 的补全：值的字段、期望的枚举的成员、作用域里的名字和关键字、属性、内建；字符串和注释里不补" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    const a = arena.allocator();
    var tmp = io.TempDir.create(ga, "basalt-completion-test") catch |err| { arena.deinit(); return err; };
    const path = tmp.file(a, "app.bsl") catch |err| { tmp.deinit(); arena.deinit(); return err; };
    const text = "const Point = struct {\n    x: f32,\n    y: f32,\n};\nconst Color = enum { red, green };\n\n@inl\nfn add(p: Point, q: u32) f32 {\n    const c: Color = .re;\n    _ = c;\n    _ = \"ad\";\n    // ad\n    _ = #sq;\n    return p.x + ad;\n}\n";
    io.write_file(io.blocking(), path, text) catch |err| { tmp.deinit(); arena.deinit(); return err; };
    var s = Session.init(ga);
    const at: Fn([]const u8, u32) u32 = |needle, delta| => text.index_of(needle).? as u32 + delta;
    const fields = labels(a, completion(&s, a, path, text, at("x + ad", 0)) catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; });
    #expect(fields.index_of("x ") != null and fields.index_of("y ") != null and fields.index_of("add ") == null) catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; };
    const members = labels(a, completion(&s, a, path, text, at(".re;", 3)) catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; });
    #expect(members == "red ") catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; };
    const names = labels(a, completion(&s, a, path, text, at("ad;", 2)) catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; });
    #expect(names.index_of("add ") != null and names.index_of("and ") == null) catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; }; // 前缀 ad：add，关键字 and 不是 ad 开头
    const scope = labels(a, completion(&s, a, path, text, at("ad;", 0)) catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; });
    #expect(scope.index_of("p ") != null and scope.index_of("q ") != null and scope.index_of("c ") != null and scope.index_of("Point ") != null and scope.index_of("return ") != null and scope.index_of("u32 ") != null) catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; };
    #expect(scope.index_of("await_all") == null) catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; };
    const async_text = "import std.core.co;\nasync fn work() co.Task(void) { await_; }";
    const waits = labels(a, completion(&s, a, path, async_text, async_text.index_of("await_").? as u32 + 6) catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; });
    for form in wait_forms { (#expect(waits.index_of(form.name) != null) catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; }); }
    #expect(labels(a, completion(&s, a, path, text, at("@inl", 4)) catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; }) == "inline ") catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; };
    #expect(labels(a, completion(&s, a, path, text, at("#sq", 3)) catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; }) == "sqrt ") catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; };
    #expect(labels(a, completion(&s, a, path, text, at("\"ad\"", 3)) catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; }).len == 0) catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; };
    #expect(labels(a, completion(&s, a, path, text, at("// ad", 5)) catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; }).len == 0) catch |err| { s.deinit(); tmp.deinit(); arena.deinit(); return err; };
    s.deinit();
    tmp.deinit();
    arena.deinit();
}

test "LSP 的错误补全只列出标记枚举中的无歧义成员" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    var tmp = io.TempDir.create(ga, "basalt-error-members") catch |err| { arena.deinit(); return err; };
    var session = Session.init(ga);
    const result = check_error_members(&session, arena.allocator(), &tmp);
    session.deinit();
    tmp.deinit();
    arena.deinit();
    return result;
}

fn check_error_members(s: *Session, a: mem.Allocator, tmp: *io.TempDir) anyerror!void {
    const path = tmp.file(a, "app.bsl") catch |err| return err;
    const text = "const Kind = enum { normal };\nconst Disk = enum { missing, denied };\nconst Net = enum { timeout, denied };\nfn read() Kind | !Disk | !Net | null { return error.; }";
    io.write_file(io.blocking(), path, text) catch |err| return err;
    const at = text.index_of("error.").? as u32 + 6;
    const names = labels(a, completion(s, a, path, text, at) catch |err| return err);
    #expect(names.index_of("missing ") != null and names.index_of("timeout ") != null) catch |err| return err;
    #expect(names.index_of("normal ") == null and names.index_of("denied ") == null) catch |err| return err;
}

test "LSP 的补全：数学符号（\\otimes → ⊗，整段 \\名字 换掉；字符串里、不是 \\ 后面不补）" {
    var arena = mem.Arena.init(testing.allocator());
    const run_checks: Fn() anyerror!void = || => {
        const a = arena.allocator();
        const doc = Text.init(a, "const m = a \\otim") catch |err| return err;
        const l = symbols(a, doc, 17, .utf16).?;
        #expect(l.items.len == 1 and l.items[0].text_edit.?.text_edit.new_text == "⊗") catch |err| return err;
        const r = l.items[0].text_edit.?.text_edit.range;
        #expect(r.start.line == 0 and r.start.character == 12 and r.end.character == 17) catch |err| return err;
        #expect(symbols(a, Text.init(a, "x \\sub") catch |err| return err, 6, .utf16).?.items.len == 2) catch |err| return err; // subset、subseteq
        #expect(symbols(a, Text.init(a, "const s = \"a\\nam\";") catch |err| return err, 16, .utf16) == null) catch |err| return err; // 字符串里的 \\n 后面
        #expect(symbols(a, Text.init(a, "const otim") catch |err| return err, 10, .utf16) == null) catch |err| return err;
    };
    const result = run_checks();
    arena.deinit();
    return result;
}

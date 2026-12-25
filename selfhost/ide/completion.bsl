//*
LSP 的补全：按光标前的字符分位置——字符串、注释里、正在起名字时不补，
@ 后面是属性，@allow(.…) 里是警告的种类，# 后面是内建，. 后面是成员，别处是名字。名字和成员把打了一半的名字换成探针
（sema/code_index.bsl 的 Probe）再查一遍，拿那里能写的名字；语句还没写完、补一个 ; 语法错更少时补上再查；探针没碰到（有语法错、在没查的代码里）
时按语法树给光标所在函数的参数和局部、文件顶层的声明。名字的位置再加上关键字、基本类型。import 的路径只列目录、看语法树（import_paths.bsl）。
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.fmt;
import std.core.collections.{List, RawList, Set};
import std.lsp.protocol;
import std.lsp.{Text, Encoding};
import basalt.syntax.ast;
import basalt.syntax.lexer;
import basalt.syntax.lexer.{Diags};
import basalt.syntax.parser;
import basalt.front.checker.{warning_kinds, attribute_names};
import basalt.front.builtins.{builtins};
import basalt.front.code_index.{SymbolKind, Probe};
import .analysis.{Session, Analysis};
import .queries.{doc_of, FnFinder};
import .import_paths;
import .lang_docs;

const Place = union(enum) { none, attr, allow_kind, builtin, member, names, import_path: import_paths.ImportAt };

// 写在合适位置的上下文关键字、基本类型、类型的位置上的关键字
const context_words = [_][]const u8{ "test", "bench", "fuzz", "where", "noalias", "auto", "is", "in", "not" };
const primitives = [_][]const u8{
    "void", "bool", "u8", "u16", "u32", "u64", "u128", "usize", "i8", "i16", "i32", "i64", "i128", "isize", "f16",
    "bf16", "f32", "f64", "f80", "f128", "d64", "d128", "d256", "d512", "type", "anyopaque", "anyerror", "noreturn"
};
const type_words = [_][]const u8{ "struct", "enum", "union", "interface", "opaque", "fn", "error", "Self", "distinct" };

// 光标前打了一半的名字从 start 开始：它在什么位置
fn place_of(a: mem.Allocator, text: []const u8, start: u32) Place {
    var diags = Diags{ .a };
    defer diags.deinit();
    const toks = lexer.lex(a, text, &diags);
    defer mem.free(a, toks);
    var prev: ?lexer.Token = null;
    var gap: u32 = 0; // 光标前最后一个记号的末尾
    for t in toks {
        if (t.kind == .eof or t.begin >= start) break;
        const text_like = t.kind == .string_lit
            or t.kind == .char_lit
            or t.kind == .ml_string_line
            or t.kind == .istring_text
            or t.kind == .istring_begin;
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
        const eol = text[ls..].index_of("\n") ?? break;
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
        while (j > 0
                and (ascii.is_ident(text[j - 1]) or text[j - 1] == ' ' or text[j - 1] == ',' or text[j - 1] == '.'))
            j -= 1;
        if (j > 0 and text[j - 1] == '(' and text[0 .. j - 1].trim_end().ends_with("@allow")) return .allow_kind;
        return if (import_paths.import_at(a, text, toks, start)) |at| .{ .import_path = at } else .member;
    }
    return if (import_paths.import_at(a, text, toks, start)) |at| .{ .import_path = at } else .names;
}

// 探针没碰到时按语法树给：光标所在函数的参数、光标前声明的局部（解析器出错恢复以后还在的），文件顶层的声明和 import 绑的名字
fn syntactic_names(a: mem.Allocator, text: []const u8, start: u32, out: *Probe) void {
    var diags = Diags{ .a };
    const m = parser.parse(a, text, &diags);
    for d in m.decls {
        if (d.data != .fn_decl or start < d.span.begin or start > d.span.end) continue;
        const fd = d.data.fn_decl;
        const body = fd.body ?? continue;
        var nodes: RawList(*ast.Node) = .{};
        ast.walk(a, body, &nodes);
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
                    for *it in imp.items { add(out, it.bound(), .module); }
                } else if (!imp.glob) {
                    add(
                        out, if (imp.alias.len != 0) imp.alias else if (imp.path.len != 0) imp.path[^1] else "", .module
                    );
                }
            },
            .var_decl => |v| {
                add(out, v.name, import_paths.kind_of(v));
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
    out.items.push(out.a, .{ .label = mem.dupe(out.a, u8, name), .kind });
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
        .label => .text,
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
    var items = List(protocol.CompletionItem).init(a);
    for m in math_symbols {
        if (!m.name.starts_with(prefix)) continue;
        items.push(.{
            .label = fmt.alloc_print(a, $"\\{m.name}"),
            .kind = .operator,
            .detail = m.sym,
            .filter_text = fmt.alloc_print(a, $"\\{m.name}"),
            .text_edit = .{ .text_edit = .{ .range, .new_text = m.sym } },
        });
    }
    return .{ .is_incomplete = false, .items = items.to_owned_slice() };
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
    list: RawList(protocol.CompletionItem) = .{},

    fn add(
        self: *Items, label: []const u8, kind: protocol.CompletionItemKind, detail: []const u8, sort: []const u8,
        docs: []const u8, snippet: ?[]const u8 = null
    ) void {
        if (label.len < self.prefix.len or !ascii.eql_ignore_case(label[0..self.prefix.len], self.prefix)) return;
        if (self.seen.put(self.a, label)) return; // 原来就有
        self.list.push(self.a, .{
            .label,
            .kind,
            .sort_text = sort,
            .detail = if (detail.len == 0) null else detail,
            .documentation = if (docs.len == 0) null else .{ .markup_content = .{ .kind = "markdown", .value = docs } },
            .insert_text = snippet,
            .insert_text_format = if (snippet != null) .snippet else null,
        });
    }
};

// 光标在 at 处：只要解析它所在的那一个顶层声明，几千行的文件不用整篇来——现成的分析（文字还是这一份）里知道它从哪到哪。
// 没有分析、不在哪个声明里的是整篇。换掉的那个名字算在里面，别处的错误两种写法都有，不影响比
fn around(live: ?*Analysis, a: mem.Allocator, path: []const u8, text: []const u8, at: u32) [2]u32 {
    const whole = [2]u32{ 0, text.len as u32 };
    const an = live ?? return whole;
    const unit = an.unit_of(a, path) ?? return whole;
    const u = &an.prog.units.items[unit];
    if (u.text != text) return whole;
    for d in u.module.decls { if (d.span.begin <= at and at <= d.span.end) return .{ d.span.begin, d.span.end }; }
    return whole;
}

fn syntax_errors(a: mem.Allocator, text: []const u8) usize {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var diags = Diags{ .a = arena.allocator() };
    defer diags.deinit();
    _ = parser.parse(arena.allocator(), text, &diags);
    return diags.list.items.len;
}

// 常写的几种语句、声明的骨架：写在一句开头时给。名字比关键字多一个词，打 for 时两样都在
const Skeleton = struct { label: []const u8, detail: []const u8, text: []const u8 };
const statements = [_]Skeleton{
    .{ .label = "for in", .detail = "for x in xs { … }", .text = "for ${1:x} in ${2:xs} {\n\t$0\n}" },
    .{ .label = "for range", .detail = "for i in [0..n) { … }", .text = "for ${1:i} in [${2:0}..${3:n}) {\n\t$0\n}" },
    .{ .label = "if block", .detail = "if (…) { … }", .text = "if (${1:condition}) {\n\t$0\n}" },
    .{ .label = "if value", .detail = "if (x) |v| { … }", .text = "if (${1:optional}) |${2:value}| {\n\t$0\n}" },
    .{ .label = "while block", .detail = "while (…) { … }", .text = "while (${1:condition}) {\n\t$0\n}" },
    .{
        .label = "while value",
        .detail = "while (it.next()) |x| { … }",
        .text = "while (${1:it.next()}) |${2:x}| {\n\t$0\n}"
    },
    .{
        .label = "switch block",
        .detail = "switch (…) { … }",
        .text = "switch (${1:value}) {\n\t.${2:case} => $0,\n\telse => {},\n}"
    },
    .{ .label = "defer deinit", .detail = "defer …;", .text = "defer ${1:x}.deinit();$0" },
};
const declarations = [_]Skeleton{
    .{ .label = "fn block", .detail = "fn name() void { … }", .text = "fn ${1:name}($2) ${3:void} {\n\t$0\n}" },
    .{ .label = "pub fn", .detail = "pub fn name() void { … }", .text = "pub fn ${1:name}($2) ${3:void} {\n\t$0\n}" },
    .{ .label = "test block", .detail = "test \"…\" { … }", .text = "test \"${1:name}\" {\n\t$0\n}" },
    .{
        .label = "struct block",
        .detail = "const Name = struct { … };",
        .text = "const ${1:Name} = struct {\n\t$0\n};"
    },
    .{ .label = "enum block", .detail = "const Name = enum { … };", .text = "const ${1:Name} = enum { $0 };" },
    .{
        .label = "union block",
        .detail = "const Name = union(enum) { … };",
        .text = "const ${1:Name} = union(enum) {\n\t$0\n};"
    },
};

// 光标前的词在一句的开头时能写哪些骨架：文件的最外层是声明，里面是语句；不在开头是空的
fn skeletons(a: mem.Allocator, text: []const u8, start: u32) []const Skeleton {
    var diags = Diags{ .a };
    defer diags.deinit();
    const toks = lexer.lex(a, text, &diags);
    defer mem.free(a, toks);
    var depth: usize = 0;
    var prev: lexer.Tok = .semicolon;
    for t in toks {
        if (t.kind == .eof or t.begin >= start) break;
        if (t.kind == .l_brace or t.kind == .dot_brace) depth += 1;
        if (t.kind == .r_brace) depth -|= 1;
        prev = t.kind;
    }
    if (prev != .semicolon and prev != .l_brace and prev != .r_brace) return &.{};
    return if (depth == 0) declarations[0..] else statements[0..];
}

// 属性、内建在 docs/syntax.md 里的那一行（同悬停的）
fn written(list: []const lang_docs.Doc, name: []const u8) []const u8 {
    const d = lang_docs.find(list, name) ?? return "";
    return d.text;
}

// live：path 现在的分析（别的文件没变过；写锁由调的人拿着），能在上面只重查光标所在的函数时不用整个程序再查一遍；
// 用完它的文字是 text（改不回去时 cancelled 是真：要整个重查）
pub fn completion(
    s: *Session, a: mem.Allocator, path: []const u8, text: []const u8, offset0: u32, live: ?*Analysis
) protocol.CompletionList {
    const offset = #min(offset0 as usize, text.len) as u32;
    var start = offset;
    var end = offset;
    while (start > 0 and ascii.is_ident(text[start - 1])) start -= 1;
    while (end < text.len and ascii.is_ident(text[end])) end += 1; // 光标在名字中间：整个名字换成探针
    var out = Items{ .a, .prefix = text[start..offset] };
    const place = place_of(a, text, start);
    switch (place) {
        .none => {},
        .attr => for n in attribute_names {
            out.add(n, .property, "attribute", fmt.alloc_print(a, $"1{n}"), written(lang_docs.attributes[0..], n));
        },
        .allow_kind => for n in warning_kinds {
            out.add(n, .enum_member, "kind of warning", fmt.alloc_print(a, $"1{n}"), "");
        },
        .builtin => for x in builtins {
            out.add(
                x.name, .function, "builtin", fmt.alloc_print(a, $"1{x.name}"), written(lang_docs.builtins[0..], x.name)
            );
        },
        .import_path => |at| {
            var idle = Probe{ .a, .name = "", .hit = true }; // 只要装好的包，不用查
            defer idle.deinit();
            const an = live ?? s.probe(path, text, &idle);
            defer if (live == null) an.destroy();
            const unit = an.unit_of(a, path) ?? return .{ .is_incomplete = false, .items = &.{} };
            for c in import_paths.choices(a, &an.prog, unit, at) {
                out.add(c.name, item_kind(c.kind), c.detail, fmt.alloc_print(a, $"0{c.name}"), "");
            }
        },
        .member, .names => {
            // 半个名字换成探针再查；语句还没写完（后面紧跟着下一句）时补一个 ; 再试
            var probe = Probe{ .a, .name = "basalt_completion_probe_" };
            defer probe.deinit();
            var an: ?*Analysis = null;
            var on_live = false; // an 就是 live
            defer {
                if (on_live) {
                    if (!live.!.edit_raw(path, text, null)) live.!.cancelled = true;
                } else if (an) |x| x.destroy();
            }
            const written_as = [_][]const u8{
                fmt.alloc_print(a, $"{text[0..start]}{probe.name}{text[end..]}"),
                fmt.alloc_print(a, $"{text[0..start]}{probe.name};{text[end..]}")
            };
            const near = around(live, a, path, text, start);
            const before = text[near[0]..start];
            const after = text[end..#max(near[1], end)];
            const broken = syntax_errors(a, fmt.alloc_print(a, $"{before}{probe.name}{after}"));
            const mended = broken != 0
                and syntax_errors(a, fmt.alloc_print(a, $"{before}{probe.name};{after}")) < broken;
            const first: usize = if (mended) 1 else 0;
            for k in [0..2) {
                if (k == 1 and broken == 0) break; // 语法本来就好好的：那里没有能补的（字段名、起名字的地方）
                const probed = written_as[if (k == 0) first else 1 - first];
                probe.items.clear();
                probe.hit = false;
                probe.member = false;
                probe.types_only = false;
                probe.on_type = false;
                if (live) |x| {
                    if (x.probe_raw(path, probed, &probe)) {
                        on_live = true;
                        an = x;
                        if (probe.hit) break;
                        continue;
                    }
                }
                if (!on_live) if (an) |x| x.destroy();
                an = s.probe(path, probed, &probe);
                if (probe.hit) break;
            }
            if (!probe.hit and place == .names) syntactic_names(a, text, start, &probe);
            var fns: ?FnFinder = if (an) |x| .{ .an = x, .a } else null;
            const rest = text[end..].trim_start();
            const called = rest.len != 0 and rest[0] == '('; // 后面已经有括号：只换名字
            for it, i in probe.items.items, [0..) {
                if (probe.types_only and !is_type_kind(it.kind)) continue;
                const docs = if (probe.hit
                    and an != null
                    and an.known(it.decl)) doc_of(an, a, it.decl, it.kind, it.label)
                    else "";
                var snippet: ?[]const u8 = null;
                if (!called and probe.hit and (it.kind == .function or it.kind == .method)) {
                    if (fns) |*x| snippet = x.call(it.decl, it.label, probe.member and !probe.on_type);
                }
                out.add(it.label, item_kind(it.kind), it.detail, fmt.alloc_print(a, $"0{i:05}"), docs, snippet); // 里层的先（探针记的先后）
            }
            if (place == .names and !probe.member) {
                if (!probe.types_only) {
                    for k in skeletons(a, text, start) {
                        out.add(k.label, .snippet, k.detail, fmt.alloc_print(a, $"7{k.label}"), "", k.text);
                    }
                    for k in lexer.keywords { out.add(k.text, .keyword, "", fmt.alloc_print(a, $"9{k.text}"), ""); }
                    for w in context_words { out.add(w, .keyword, "", fmt.alloc_print(a, $"9{w}"), ""); }
                } else {
                    for w in type_words { out.add(w, .keyword, "", fmt.alloc_print(a, $"9{w}"), ""); }
                }
                for w in primitives { out.add(w, .type_parameter, "", fmt.alloc_print(a, $"8{w}"), ""); }
            }
        },
    }
    return .{ .is_incomplete = false, .items = out.list.items };
}

// ---------------------------------------------------------------- 测试

import std.io;
import std.core.testing;

fn labels(a: mem.Allocator, l: protocol.CompletionList) []const u8 {
    var out = List(u8).init(a);
    for it in l.items {
        out.append_slice(it.label);
        out.push(' ');
    }
    return out.to_owned_slice();
}

// 整个查一遍的和在现成的分析上探的两条路，结果要一样
fn complete(s: *Session, a: mem.Allocator, path: []const u8, text: []const u8, offset: u32) protocol.CompletionList {
    const whole = completion(s, a, path, text, offset, null);
    s.set_file(path, text); // 当编辑器里开着的：语法树单独一份
    const an = s.analyze(path);
    defer an.release();
    const quick = completion(s, a, path, text, offset, an);
    if (labels(a, quick) != labels(a, whole) or an.cancelled)
        #panic(fmt.alloc_print(a, $"completion on the live analysis differs: {labels(a, quick)} | {labels(a, whole)}"));
    return quick;
}

test "LSP 的补全：值的字段、期望的枚举的成员、作用域里的名字和关键字、属性、内建；字符串和注释里不补" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-completion-test");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const text = "const Point = struct {\n    x: f32,\n    y: f32,\n};\nconst Color = enum { red, green };\n\n@inl\nfn add(p: Point, q: u32) f32 {\n    const c: Color = .re;\n    _ = c;\n    _ = \"ad\";\n    // ad\n    _ = #sq;\n    return p.x + ad;\n}\n";
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(ga);
    defer s.deinit();
    const at: Fn([]const u8, u32) u32 = |needle, delta| => text.index_of(needle).! as u32 + delta;
    const fields = labels(a, complete(&s, a, path, text, at("x + ad", 0)));
    try #expect(fields.index_of("x ") != null and fields.index_of("y ") != null and fields.index_of("add ") == null);
    const members = labels(a, complete(&s, a, path, text, at(".re;", 3)));
    try #expect(members == "red ");
    const names = labels(a, complete(&s, a, path, text, at("ad;", 2)));
    try #expect(names.index_of("add ") != null and names.index_of("and ") == null); // 前缀 ad：add，关键字 and 不是 ad 开头
    const scope = labels(a, complete(&s, a, path, text, at("ad;", 0)));
    try #expect(scope.index_of("p ") != null
        and scope.index_of("q ") != null
        and scope.index_of("c ") != null
        and scope.index_of("Point ") != null
        and scope.index_of("return ") != null
        and scope.index_of("u32 ") != null);
    try #expect(labels(a, complete(&s, a, path, text, at("@inl", 4))) == "inline ");
    try #expect(labels(a, complete(&s, a, path, text, at("#sq", 3))) == "sqrt ");
    try #expect(labels(a, complete(&s, a, path, text, at("\"ad\"", 3))).len == 0);
    try #expect(labels(a, complete(&s, a, path, text, at("// ad", 5))).len == 0);
}

test "LSP 的补全：字面量里的字段名——结构体给还没写的字段，联合给带载荷的变体，标志枚举给成员；按位置写的照旧给枚举的成员" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-completion-test");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const text = "const Color = enum { red, green };\nconst Size = union(enum) { auto, px: f32, em: f32 };\n@flags\nconst Sides = enum { top, bottom };\nconst Style = struct {\n    color: Color = .red,\n    width: Size = .auto,\n    sides: Sides = .{},\n    weight: u32 = 400,\n};\n\nfn show(s: Style) u32 {\n    return s.weight;\n}\n\nfn styles() u32 {\n    const one = Style{ .color = .green, .wi };\n    const two: Style = .{ .width = .{ .p = 2 }, .sides = .{ .to = true } };\n    const three: [2]Color = .{ .red, .gr };\n    return show(.{ .we = 700 }) + one.weight + two.weight + three.len as u32;\n}\n";
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(ga);
    defer s.deinit();
    const at: Fn([]const u8, u32) u32 = |needle, delta| => text.index_of(needle).! as u32 + delta;
    try #expect(labels(a, complete(&s, a, path, text, at(".wi }", 3))) == "width "); // T{ … }，没写 = 的简写
    // . 后面什么都没打：没写过的字段都给，写过的（color）不给
    try #expect(labels(a, complete(&s, a, path, text, at(".wi }", 1))) == "width sides weight ");
    try #expect(labels(a, complete(&s, a, path, text, at(".p = 2", 2))) == "px "); // 联合：带载荷的变体（auto 直接写 .auto）
    try #expect(labels(a, complete(&s, a, path, text, at(".to = true", 3))) == "top "); // 标志枚举
    try #expect(labels(a, complete(&s, a, path, text, at(".we = 700", 3))) == "weight "); // 实参：期望的类型是参数的
    try #expect(labels(a, complete(&s, a, path, text, at(".gr }", 3))) == "green "); // 数组里按位置写的：枚举的成员
}

test "LSP 的补全：builtin. 后面给它有的东西，类型的位置只给类型" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-completion-test");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const text = "import builtin;\n\nfn pick(o: builtin.O) bool {\n    return o == builtin.o;\n}\n\nfn all() bool {\n    return builtin.;\n}\n";
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(ga);
    defer s.deinit();
    const at: Fn([]const u8, u32) u32 = |needle, delta| => text.index_of(needle).! as u32 + delta;
    try #expect(labels(a, complete(&s, a, path, text, at("builtin.O)", 9))) == "Os ");
    try #expect(labels(a, complete(&s, a, path, text, at("builtin.o;", 9))) == "os Os "); // 前缀不分大小写
    const every = labels(a, complete(&s, a, path, text, at("builtin.;", 8)));
    const names: []const []const u8 = &.{
        "arch ", "libc ", "endian ", "os ", "mode ", "is_test ", "sanitize ", "profile ", "hot ", "counters ", "Src ",
        "Os ",
        "Mode ", "Sanitize "
    };
    for name in names { try #expect(every.index_of(name) != null); }
    const kinds = labels(a, complete(&s, a, path, text, at("builtin.O)", 8)));
    try #expect(kinds.index_of("Sanitize ") != null and kinds.index_of("arch ") == null);
}

test "LSP 的补全：方法按第一个参数的类型认（不一定叫 self）；泛型容器的；字符串、切片、数的内建方法" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-completion-methods");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const text = "import std.core.collections.{List};\nconst Cx = struct {\n    n: i32,\n    pub fn wake(c: *Cx) void {\n        c.n = 1;\n    }\n    pub fn el(c: *const Cx, x: $T) T {\n        _ = c;\n        return x;\n    }\n    pub fn of(n: i32) Cx {\n        return .{ .n };\n    }\n};\nfn use(c: *Cx, s: []const u8, xs: []i32, l: *List(i32), k: i32) void {\n    c.aa;\n    s.bb;\n    xs.cc;\n    l.dd;\n    k.ee;\n}\n";
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(ga);
    defer s.deinit();
    const at: Fn([]const u8) u32 = |needle| => text.index_of(needle).! as u32 + 1;
    const own = labels(a, complete(&s, a, path, text, at(".aa")));
    try #expect(own.contains("n ") and own.contains("wake ") and own.contains("el ") and !own.contains("of "));
    const str = labels(a, complete(&s, a, path, text, at(".bb")));
    try #expect(str.contains("len ")
        and str.contains("trim ")
        and str.contains("starts_with ")
        and str.contains("contains "));
    const slice = labels(a, complete(&s, a, path, text, at(".cc")));
    try #expect(slice.contains("sort_by ") and !slice.contains("trim "));
    const list = labels(a, complete(&s, a, path, text, at(".dd")));
    try #expect(list.contains("push ") and list.contains("items ") and !list.contains(" init "));
    const num = labels(a, complete(&s, a, path, text, at(".ee")));
    try #expect(num.contains("clamp ") and !num.contains("len "));
}

test "LSP 的补全：函数带着参数的片段，接收者和有默认值的不写；后面有括号的只换名字；一句开头有骨架" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-completion-snippet");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const text = "const Box = struct {\n    w: i32,\n    fn grow(self: *Box, by: i32, step: i32 = 1) void {\n        self.w += by * step;\n    }\n};\nfn area(w: i32, h: i32) i32 {\n    return w * h;\n}\nfn none() void {}\nfn use(b: *Box) void {\n    b.gr;\n    Box.gro;\n    are;\n    ar(1, 2);\n    non;\n    for\n}\nfn\n";
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(ga);
    defer s.deinit();
    const at: Fn([]const u8, []const u8) []const u8 = |needle, label| => {
        const l = complete(&s, a, path, text, (text.index_of(needle).! + needle.len) as u32);
        for it in l.items { if (it.label == label) return it.insert_text ?? "plain"; }
        return "missing";
    };
    try #expect(at("b.gr", "grow") == "grow(${1:by})");
    try #expect(at("Box.gro", "grow") == "grow(${1:self}, ${2:by})");
    try #expect(at("    are", "area") == "area(${1:w}, ${2:h})");
    try #expect(at("are;\n    ar", "area") == "plain");
    try #expect(at("    non", "none") == "none()");
    try #expect(at("    for", "for in").starts_with("for ${1:x} in") and at("    for", "for") == "plain");
    try #expect(at("for\n}\nfn", "fn block").starts_with("fn ${1:name}") and at("for\n}\nfn", "for in") == "missing");
}

test "LSP 的补全：名字后面已经有括号的（x.名字(…)）照样给——值的方法、类型上的方法、模块的函数；只换名字，不带参数的片段" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-completion-called");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const text = "import std.core.mem;\n\nconst Box = struct {\n    w: i32,\n    fn grow(self: *Box, by: i32) void {\n        self.w += by;\n    }\n};\n\nfn use(a: mem.Allocator, b: *Box) []u8 {\n    b.gr(1);\n    Box.gro(b, 1);\n    return mem.du(a, u8, \"x\");\n}\n";
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(ga);
    defer s.deinit();
    const at: Fn([]const u8, []const u8) []const u8 = |needle, label| => {
        const l = complete(&s, a, path, text, (text.index_of(needle).! + needle.len) as u32);
        for it in l.items { if (it.label == label) return it.insert_text ?? "plain"; }
        return "missing";
    };
    try #expect(at("b.gr", "grow") == "plain" and at("b.gr", "w") == "missing"); // 前缀 gr：字段 w 不在里面
    try #expect(at("Box.gro", "grow") == "plain");
    try #expect(at("mem.du", "dupe") == "plain");
    try #expect(at("    b.", "grow") == "plain" and at("    b.", "w") == "plain"); // . 后面什么都没打：字段也给
}

test "LSP 的补全：error. 后面给程序里用到过的错误名（返回的、分支里的）" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-completion-errors");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const text = "fn load(n: i32) !i32 {\n    if (n < 0) return error.Missing;\n    if (n == 0) return error.Broken;\n    return n;\n}\n\nfn use(n: i32) !i32 {\n    const v = load(n) catch |e| switch (e) {\n        error.Mi => 0,\n        else => 1,\n    };\n    if (v > 9) return error.Br;\n    return v;\n}\n";
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(ga);
    defer s.deinit();
    const at: Fn([]const u8, u32) u32 = |needle, delta| => text.index_of(needle).! as u32 + delta;
    try #expect(labels(a, complete(&s, a, path, text, at("error.Mi =>", 8))) == "Missing ");
    try #expect(labels(a, complete(&s, a, path, text, at("error.Br;", 8))) == "Broken ");
    // . 后面什么都没打：写着的都给，按名字排（别处打到一半的 Mi 也是“写着的”；光标上的这个不算）
    try #expect(labels(a, complete(&s, a, path, text, at("error.Br;", 6))) == "Broken Mi Missing ");
}

test "LSP 的补全：import 的路径——包、文件夹里的模块、挑名字；自己不列" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-completion-import");
    defer tmp.deinit();
    try io.blocking().make_dir(tmp.file(a, "parts"));
    try io.write_file(
        io.blocking(), tmp.file(a, "parts/wheel.bsl"),
        "pub fn spin() void {}\npub const Rim = struct { r: f32 };\nfn hidden() void {}\n"
    );
    try io.write_file(io.blocking(), tmp.file(a, "helper.bsl"), "pub fn help() void {}\n");
    const path = tmp.file(a, "app.bsl");
    const text = "import std.core.;\nimport .;\nimport .parts.;\nimport .parts.wheel.{sp};\nimport st;\nimport std.;\nfn use() void {}\n";
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(ga);
    defer s.deinit();
    const at: Fn([]const u8) []const u8 = |needle| => {
        const l = complete(&s, a, path, text, (text.index_of(needle).! + needle.len) as u32);
        return fmt.alloc_print(a, $" {labels(a, l)}");
    };
    const core = at("import std.core.");
    try #expect(core.contains(" mem ") and core.contains(" collections ") and core.contains(" time "));
    const here = at("import .");
    try #expect(here.contains(" helper ") and here.contains(" parts ") and !here.contains(" app "));
    try #expect(at("import .parts.") == " wheel ");
    try #expect(at("wheel.{") == " spin Rim ");
    try #expect(at("wheel.{sp") == " spin ");
    try #expect(at("import st") == " std ");
    const pkgs = at("import std.core.;\nimport .;\nimport .parts.;\nimport .parts.wheel.{sp};\nimport st;\nimport std.");
    try #expect(pkgs.contains(" core ") and pkgs.contains(" io ") and pkgs.contains(" thread "));
}

test "LSP 的补全：index.bsl 的 auto import 带进来的名字别的文件里也有；lambda 里有外层函数的局部变量" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-completion-scope");
    defer tmp.deinit();
    try io.blocking().make_dir(tmp.file(a, "app"));
    try io.write_file(io.blocking(), tmp.file(a, "package.jsonc"), "{ \"name\": \"scope\" }\n"); // 有包才有文件夹的 index.bsl
    try io.write_file(
        io.blocking(), tmp.file(a, "app/index.bsl"), "auto import std.io;\npub const answer: u32 = 42;\n"
    );
    try io.write_file(
        io.blocking(), tmp.file(a, "main.bsl"), "import .app.part;\npub fn main() void {\n    part.show();\n}\n"
    );
    const path = tmp.file(a, "app/part.bsl");
    const text = "fn apply(f: Fn(u32) u32) u32 {\n    return f(1);\n}\n\npub fn show() void {\n    const outer_thing: u32 = 1;\n    _ = apply(|inner_x| => {\n        const here = inner_x;\n        return here + o;\n    });\n    i\n}\n";
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(ga);
    defer s.deinit();
    const at: Fn([]const u8) []const u8 = |needle| => {
        const l = complete(&s, a, path, text, (text.index_of(needle).! + needle.len) as u32);
        return fmt.alloc_print(a, $" {labels(a, l)}");
    };
    const in_lambda = at("return here + o");
    try #expect(in_lambda.contains(" outer_thing ") and !in_lambda.contains(" inner_x ")); // 按已经写的 o 筛过
    const bare = at("    });\n    i");
    try #expect(bare.contains(" io ") and !bare.contains(" outer_thing "));
}

test "LSP 的补全：数学符号（\\otimes → ⊗，整段 \\名字 换掉；字符串里、不是 \\ 后面不补）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const doc = Text.init(a, "const m = a \\otim");
    const l = symbols(a, doc, 17, .utf16).!;
    try #expect(l.items.len == 1 and l.items[0].text_edit.!.text_edit.new_text == "⊗");
    const r = l.items[0].text_edit.!.text_edit.range;
    try #expect(r.start.line == 0 and r.start.character == 12 and r.end.character == 17);
    try #expect(symbols(a, Text.init(a, "x \\sub"), 6, .utf16).!.items.len == 2); // subset、subseteq
    try #expect(symbols(a, Text.init(a, "const s = \"a\\nam\";"), 16, .utf16) == null); // 字符串里的 \\n 后面
    try #expect(symbols(a, Text.init(a, "const otim"), 10, .utf16) == null);
}

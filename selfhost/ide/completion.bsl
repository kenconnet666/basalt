//*
LSP 的补全：按光标前的字符分位置——字符串、注释里、正在起名字时不补，
@ 后面是属性，@allow(.…) 里是警告的种类，# 后面是内建，. 后面是成员，别处是名字。名字和成员把打了一半的名字换成探针
（sema/code_index.bsl 的 Probe）再查一遍，拿那里能写的名字；语句还没写完、补一个 ; 语法错更少时补上再查；探针没碰到（有语法错、在没查的代码里）
时按语法树给光标所在函数的参数和局部、文件顶层的声明。名字的位置再加上关键字、基本类型。import 的路径只列目录、看语法树（import_paths.bsl）。
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.fmt;
import std.core.collections.{HashMap, List, RawList, Set};
import std.core.hash;
import std.core.sort;
import std.lsp.protocol;
import std.lsp.{Text, Encoding};
import basalt.syntax.ast;
import basalt.syntax.lexer;
import basalt.syntax.lexer.{Diags};
import basalt.syntax.parser;
import basalt.front.checker.{attribute_names};
import basalt.front.builtins.{builtins};
import basalt.front.code_index.{SymbolKind, Probe, ProbeItem, ShownCall};
import basalt.front.load;
import std.thread.sync;
import .analysis;
import .analysis.{Session, Analysis};
import .queries.{doc_of, old_note, FnFinder, Outdated};
import .import_paths;
import .place;
import .importing;
import .lang_docs;

// 写在合适位置的上下文关键字、基本类型、类型的位置上的关键字
const context_words = [_][]const u8{ "test", "bench", "fuzz", "where", "noalias", "auto", "is", "in", "not" };
const primitives = [_][]const u8{
    "void", "bool", "u8", "u16", "u32", "u64", "u128", "usize", "i8", "i16", "i32", "i64", "i128", "isize", "f16",
    "bf16", "f32", "f64", "f80", "f128", "d64", "d128", "d256", "d512", "type", "anyopaque", "anyerror", "noreturn"
};
const type_words = [_][]const u8{ "struct", "enum", "union", "interface", "opaque", "fn", "error", "Self", "distinct" };
// 一个声明开头写的：最外层的、类型的体里的、pub 后面的
const top_words = [_][]const u8{
    "pub", "fn", "const", "var", "import", "test", "bench", "fuzz", "export", "extern", "threadlocal", "auto",
    "comptime"
};
const container_words = [_][]const u8{ "pub", "fn", "const", "var", "extern", "comptime" };
const pub_words = [_][]const u8{ "fn", "const", "var", "extern", "threadlocal", "auto" };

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
    if (place.find(a, text, start - 1).place == .none) return null;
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

/// short 是不是 name 的缩写：rf、rdfile 对 read_file，gt 对 getThing。字母按先后都在 name 里，头一个在一个词的开头，
/// 后面的每个要么挨着前一个、要么在后面某个词的开头（中间跳着的不算：一两个字母什么都对得上）
fn abbreviates(short: []const u8, name: []const u8) bool {
    if (short.len < 2) return false;
    const starts: Fn(usize) bool = |i| => {
        return i == 0 or name[i - 1] == '_' or (ascii.is_upper(name[i]) and !ascii.is_upper(name[i - 1]));
    };
    var at: usize = 0;
    for ch, k in short, [0..) {
        var i = at;
        while (i < name.len) : (i += 1) {
            const here = (k != 0 and i == at) or starts(i);
            if (here and ascii.to_lower(name[i]) == ascii.to_lower(ch)) break;
        }
        if (i == name.len) return false;
        at = i + 1;
    }
    return true;
}

// 补全的列表（从 a 分配）；text 是文档现在的文字，offset 在它里面
/// #embed_file("图/ic"：列那个文件夹（相对写着它的文件），文件夹带 /。不在这种字符串里是 null
pub fn files(a: mem.Allocator, doc: Text, path: []const u8, offset0: u32, enc: Encoding) ?protocol.CompletionList {
    const text = doc.bytes;
    const offset = #min(offset0 as usize, text.len) as u32;
    const begin = if (place.find(a, text, offset).place is .file x) x else return null;
    const typed = text[begin..offset];
    const cut = if (typed.last_index_of_any("/\\")) |i| i + 1 else 0;
    var items = List(protocol.CompletionItem).init(a);
    const folder = io.path.sibling(a, path, if (cut == 0) "." else typed[0..cut]);
    const range = protocol.Range{
        .start = doc.position_of(begin + cut as u32, enc),
        .end = doc.position_of(offset, enc)
    };
    for x in io.blocking().read_dir(a, folder) catch &.{} {
        if (x.name.starts_with(".") or !x.name.starts_with_ignore_case(typed[cut..])) continue;
        const name = if (x.is_dir) fmt.alloc_print(a, $"{x.name}/") else x.name as []const u8;
        items.push(.{
            .label = name, .kind = if (x.is_dir) .folder else .file,
            .sort_text = fmt.alloc_print(a, $"{if (x.is_dir) 0 else 1}{name}"),
            .text_edit = .{ .text_edit = .{ .range, .new_text = name } }
        });
    }
    return .{ .is_incomplete = false, .items = items.to_owned_slice() };
}

/// 光标在写着成员名的字符串里：按 " 自动弹出来时只管这种，别的字符串不打扰
pub fn in_member_text(a: mem.Allocator, text: []const u8, offset: u32) bool {
    return place.find(a, text, #min(offset as usize, text.len) as u32).place is .member_text;
}

const Items = struct {
    a: mem.Allocator,
    prefix: []const u8,
    seen: Set([]const u8) = .{},
    list: RawList(protocol.CompletionItem) = .{},
    edits: ?[]const protocol.TextEdit = null, // 选了哪一项都要一起改的（?T 的值后面的 . 写成 ?.）

    fn begins(self: *const Items, name: []const u8) bool {
        return name.len >= self.prefix.len and ascii.eql_ignore_case(name[0..self.prefix.len], self.prefix);
    }

    fn add(
        self: *Items, label: []const u8, kind: protocol.CompletionItemKind, detail: []const u8, order: []const u8,
        docs: []const u8, snippet: ?[]const u8 = null, also: []const []const u8 = &.{}, call: ShownCall = .{},
        old: bool = false // 弃用的：划掉、排到最后
    ) void {
        const whole = self.begins(label);
        var by: ?[]const u8 = null; // 打的是别处的叫法（@also_called）：编辑器照它筛，填进去的还是这里的名字
        if (!whole and !abbreviates(self.prefix, label)) {
            for x in also { if (by == null and self.begins(x)) by = x; }
            if (by == null) return;
        }
        if (!self.seen.put(self.a, label)) return; // 原来就有
        self.list.push(self.a, .{
            .label,
            .kind,
            .sort_text = if (old) fmt.alloc_print(self.a, $"z{order}")
                else if (whole) order else fmt.alloc_print(self.a, $"b{order}"), // 缩写对上的排在开头就是的后面
            .tags = if (old) &.{ .deprecated } else null,
            .label_details = if (by == null and call.params.len == 0) null else .{ // take(n: u64)   Bound(Q)
                .detail = if (by) |x| fmt.alloc_print(self.a, $"{call.params} ({x})") else call.params,
                .description = if (call.ret.len == 0) null else call.ret
            },
            .filter_text = by,
            .detail = if (call.params.len != 0) fmt.alloc_print(self.a, $"{call.params} {call.ret}")
                else if (detail.len == 0) null else detail,
            .documentation = if (docs.len == 0) null else .{ .markup_content = .{ .kind = "markdown", .value = docs } },
            .insert_text = if (snippet == null and by != null) label else snippet,
            .insert_text_format = if (snippet != null) .snippet else null,
            .additional_text_edits = self.edits
        });
    }
};

// 可能没有的值后面打了 .：选了哪个成员都把它补成 ?.（TypeScript 的编辑器这样做）。start 是成员名字开头
fn question_mark(a: mem.Allocator, text: []const u8, start: u32, enc: Encoding) ?[]const protocol.TextEdit {
    const dot = text[0..start].trim_end().len;
    if (dot == 0 or text[dot - 1] != '.') return null;
    const at = Text.init(a, text).position_of((dot - 1) as u32, enc);
    const one = mem.alloc(a, protocol.TextEdit, 1);
    one[0] = .{ .range = .{ .start = at, .end = at }, .new_text = "?" };
    return one;
}

// 会出错的调用后面打了 .：base 是它那一段。选了哪个成员都把它补成 (try f()).（已经写了 try 的只补括号）；
// 所在的函数不能往外交错误时补成 f().!.
fn passed_up(
    a: mem.Allocator, text: []const u8, base: ast.Span, can_try: bool, enc: Encoding
) ?[]const protocol.TextEdit {
    if (base.end as usize > text.len) return null;
    const doc = Text.init(a, text);
    const put: Fn(u32, []const u8) protocol.TextEdit = |at, new_text| => {
        const p = doc.position_of(at, enc);
        return .{ .range = .{ .start = p, .end = p }, .new_text };
    };
    const before = text[0..base.begin].trim_end();
    const tried = before.ends_with("try") and (before.len == 3 or !ascii.is_ident(before[^4]));
    if (!can_try and !tried) {
        const one = mem.alloc(a, protocol.TextEdit, 1);
        one[0] = put(base.end, ".!");
        return one;
    }
    const two = mem.alloc(a, protocol.TextEdit, 2);
    two[0] = if (tried) put((before.len - 3) as u32, "(") else put(base.begin, "(try ");
    two[1] = put(base.end, ")");
    return two;
}

// 光标在 at 处：只要解析它所在的那一个顶层声明，几千行的文件不用整篇来——现成的分析（文字还是这一份）里知道它从哪到哪。
// 没有分析、不在哪个声明里的是整篇。换掉的那个名字算在里面，别处的错误两种写法都有，不影响比
fn around(live: ?*Analysis, a: mem.Allocator, path: []const u8, text: []const u8, at: u32) [2]u32 {
    const whole = [2]u32{ 0, text.len as u32 };
    const an = live ?? return whole;
    const unit = an.unit_of(a, path) ?? return whole;
    const u = &an.prog.units.items[unit];
    if (u.text != text) { // 正在打字：改动落在哪个声明里就看哪个
        const part = analysis.changed_part(u, text);
        return if (part[0] <= at and at <= part[1]) part else whole;
    }
    for d in u.module.decls { if (d.span.begin <= at and at <= d.span.end) return .{ d.span.begin, d.span.end }; }
    return whole;
}

// 正在写的一句多半还缺个收尾：光标处的名字换成探针，at 处再补上 text
const Mend = struct {
    at: u32,
    text: []const u8,
    errors: usize = 0,
    order: usize = 0,

    // 文字的 [from, to) 那一段改好的样子；光标处的名字是 name
    fn apply(
        self: *const Mend, a: mem.Allocator, text: []const u8, name: [2]u32, probe: []const u8, from: usize, to: usize
    ) []const u8 {
        const at = self.at as usize;
        const head = text[from .. name[0] as usize];
        return fmt.alloc_print(a, $"{head}{probe}{text[name[1] as usize .. at]}{self.text}{text[at..to]}");
    }
};

// 试哪几种补法、先试哪个：语法错少的先，比不补还多错的不要。补的是分号（语句）、逗号（字面量的一项、实参）、
// => {}（switch 的分支刚写到名字）；这一行光标后面只剩收尾的括号（编辑器配好的）时补在它们后面。
// 错一样多时先试不补的；下一行是 . 开头的先试逗号：.jobs 换行 .cancel 连起来没有语法错，可是成了取成员
fn mends(a: mem.Allocator, text: []const u8, near: [2]u32, name: [2]u32, probe: []const u8) []const Mend {
    var close = name[1] as usize;
    while (close < text.len and " \t)]}".index_of_byte(text[close]) != null) close += 1;
    const rest = text[close..];
    const ends_line = rest.len == 0 or rest[0] == '\r' or rest[0] == '\n' or rest.starts_with("//");
    if (!ends_line) close = name[1] as usize;
    const next = rest.trim_start();
    const listed = ends_line and next.starts_with(".") and !next.starts_with("..");
    const none = Mend{ .at = name[1], .text = "" };
    const comma = Mend{ .at = close as u32, .text = "," };
    const all = [_]Mend{ // {}：for、while 的头刚写完
        if (listed) comma else none, if (listed) none else comma, .{ .at = close as u32, .text = ";" },
        .{ .at = name[1], .text = ";" }, .{ .at = name[1], .text = " => {}," },
        .{ .at = close as u32, .text = " {}" }
    };
    const to = #max(near[1] as usize, close);
    @allow(.deinit) // 从 a 分配
    var out: RawList(Mend) = .{};
    for m0, i in all, [0..) {
        var m = m0;
        m.order = i;
        m.errors = syntax_errors(a, m.apply(a, text, name, probe, near[0], to));
        out.push(a, m);
    }
    const plain = out.items[if (listed) 1 else 0].errors;
    out.items.sort_by(|x, y| => x.errors < y.errors or (x.errors == y.errors and x.order < y.order));
    var n = out.items.len;
    while (n > 0 and out.items[n - 1].errors > plain) n -= 1;
    return out.items[0..n];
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

// 属性、内建在 docs/syntax.md 里的那一行（同悬停的）
fn written(list: []const lang_docs.Doc, name: []const u8) []const u8 {
    const d = lang_docs.find(list, name) ?? return "";
    return d.text;
}

/// 位置按哪种单位算（只有补 import 的改动用）；编辑器认不认代码片段（函数带着参数填、语句的骨架）
/// typed：光标给在词的开头（答案是全部的，编辑器自己筛）时，已经打了的那几个字母——找还没 import 的名字用
pub const Options = struct { enc: Encoding = .utf8, snippets: bool = true, typed: []const u8 = "" };

const enough = 100; // 还没 import 的最多给几个

// 列一个还没 import 的名字：选了连那条 import 一起补上，函数带着要填的参数
fn with_import(
    a: mem.Allocator, doc: *const Text, f: *const importing.Found, out: *Items, called: bool, opts: Options,
    order: []const u8
) void {
    var insert = f.write;
    const snippet = opts.snippets and !called and f.params != null;
    if (snippet) {
        var call = List(u8).init(a);
        call.append_slice(fmt.alloc_print(a, $"{f.write}("));
        for p, k in f.params.!, [1..) {
            call.append_slice(fmt.alloc_print(a, $"{if (k > 1) ", " else ""}${{{k}:{p}}}"));
        }
        call.push(')');
        insert = call.to_owned_slice();
    }
    var edits: ?[]const protocol.TextEdit = null;
    if (f.edit) |e| {
        const one = mem.alloc(a, protocol.TextEdit, 1);
        one[0] = .{
            .range = .{ .start = doc.position_of(e.begin, opts.enc), .end = doc.position_of(e.end, opts.enc) },
            .new_text = e.text
        };
        edits = one;
    }
    out.list.push(a, .{
        .label = f.name,
        .label_details = .{ .description = f.module },
        .kind = item_kind(f.kind),
        .detail = if (f.edit != null) fmt.alloc_print(a, $"import {f.module}") else f.module,
        .documentation = if (f.docs.len == 0) null else .{ .markup_content = .{ .kind = "markdown", .value = f.docs } },
        .sort_text = order,
        .insert_text = if (insert == f.name) null else insert,
        .insert_text_format = if (snippet) .snippet else null,
        .additional_text_edits = edits
    });
}

// 正写着 fmt.，fmt 还没 import（自己也没有叫这个的）：给那个模块里的名字，选了补上 import（Go 的编辑器这样做）
fn unimported(
    s: *Session, a: mem.Allocator, an: *Analysis, path: []const u8, text: []const u8, start: u32, called: bool,
    out: *Items, opts: Options
) void {
    const dot = text[0..start].trim_end().len;
    if (dot == 0 or text[dot - 1] != '.') return;
    var from = dot - 1;
    while (from > 0 and ascii.is_ident(text[from - 1])) from -= 1;
    const name = text[from .. dot - 1];
    if (name.len == 0 or (from > 0 and (text[from - 1] == '.' or text[from - 1] == '@' or text[from - 1] == '#')))
        return;
    var own = Probe{ .a, .name = "" };
    defer own.deinit();
    syntactic_names(a, text, start, &own);
    for it in own.items.items { if (it.label == name) return; } // 自己的一个变量，只是类型还算不出
    const doc = Text.init(a, text);
    for *f, i in importing.inside(a, &an.prog, an.unit_of(a, path) ?? return, text, &s.outlines, name), [0..) {
        if (out.begins(f.name)) with_import(a, &doc, f, out, called, opts, fmt.alloc_print(a, $"0{i:05}"));
    }
}

// 还没 import 的名字（别的模块里 pub 的，importing.bsl）：选了连那条 import 一起补上。排在这里能写的、关键字后面；
// 这个文件已经从那里 import 过别的在前，再是自己包里的，标准库和依赖的包在后。types：类型的位置，只要类型和模块。给的不全是 true
fn elsewhere(
    s: *Session, a: mem.Allocator, an: *Analysis, unit: u32, text: []const u8, out: *Items, typed: []const u8,
    types: bool, called: bool, opts: Options
) bool {
    const found = importing.find(
        a, &an.prog, unit, text, &s.outlines, |name| => {
            return name.len >= typed.len
                and ascii.eql_ignore_case(name[0..typed.len], typed)
                and !out.seen.contains(name);
        }
    );
    const doc = Text.init(a, text);
    for *f, i in found, [0..) {
        if (i == enough) return true;
        if (types and !is_type_kind(f.kind)) continue;
        // 这个文件已经在用的模块在前，再是自己包里的
        const near: u8 = if (f.name == typed) 0 else if (f.used) 1 else if (f.own) 2 else 3; // 正好打全了的最前
        with_import(a, &doc, f, out, called, opts, fmt.alloc_print(a, $"a{near}{f.name}{f.module}"));
    }
    return false;
}

// 整个程序里哪些名字写在 . 后面过，写在哪个文件里：只在声明它的那个文件里写过的成员，外面的人多半用不着。
// 照字节找（注释、字符串里的也算），只拿来排先后；会话里留着一份，装进来的文件多了少了再数
pub const Dotted = struct {
    a: mem.Allocator,
    lock: sync.Mutex = .{},
    files: usize = 0, // 数的时候程序有几个文件
    names: HashMap([]const u8, u64) = .{}, // 名字 → 写过它的文件（键的散列）；不止一个是 many

    const many: u64 = 0;

    pub fn deinit(self: *Dotted) void {
        self.clear();
        self.names.deinit(self.a);
    }

    fn clear(self: *Dotted) void {
        var it = self.names.iter();
        while (it.next()) |e| mem.free(self.a, e.key);
        self.names.clear();
    }

    fn refresh(self: *Dotted, prog: *const load.Program) void {
        var held = self.lock.lock();
        defer held.deinit();
        if (self.files == prog.units.items.len) return;
        self.files = prog.units.items.len;
        self.clear();
        for u in prog.units.items {
            const file = hash.rapidhash(u.key, 0) | 1; // 不和 many 撞
            var rest = u.text;
            while (rest.index_of_byte('.')) |dot| {
                rest = rest[dot + 1 ..];
                var n: usize = 0;
                while (n < rest.len and ascii.is_ident(rest[n])) n += 1;
                if (n == 0) continue;
                if (self.names.get_ptr(rest[0..n])) |x| {
                    if (x.* != file) x.* = many;
                } else self.names.put(self.a, mem.dupe(self.a, u8, rest[0..n]), file);
                rest = rest[n..];
            }
        }
    }

    // .name 在 home 以外的文件里写过
    fn used_outside(self: *Dotted, home: []const u8, name: []const u8) bool {
        var held = self.lock.lock();
        defer held.deinit();
        const at = self.names.get(name) ?? return false;
        return at != (hash.rapidhash(home, 0) | 1);
    }
};

// 照先后排好的下标：离光标近的地方写过的、这个文件里用得多的在前（写的多半是刚写过的那几个），类型正是那里要的再往前；
// 除了声明它的那个文件没人写过的成员（HashMap 的 ctrl、slots）往后放；都一样时照探针记的先后（里层的先、照声明的先后）。
// 几样的轻重是拿真实代码里的名字试出来的（tools/check/lsp_complete.py）
fn ranks(
    a: mem.Allocator, spot: *const place.Spot, items: []const ProbeItem, member: bool, wanted: []const u8,
    inner: Fn(*const ProbeItem) bool
) []const u32 {
    const Use = struct { n: u32 = 0, near: u32 = 1_000_000 }; // 用了几次、最近的隔几行
    var uses: HashMap([]const u8, Use) = .{};
    defer uses.deinit(a);
    for it in items { uses.put(a, it.label, .{}); }
    const text = spot.text;
    const here = text[0..spot.start].count("\n") as i64;
    var line: i64 = 0;
    var from: u32 = 0;
    for t, i in spot.toks, [0..) {
        if (t.kind != .identifier or t.begin == spot.start) continue;
        if ((i != 0 and spot.toks[i - 1].kind == .dot) != member) continue; // 成员和单独的名字分开数
        const u = uses.get_ptr(text[t.begin..t.end]) ?? continue;
        line += text[from..t.begin].count("\n") as i64;
        from = t.begin;
        u.n += 1;
        u.near = #min(u.near, #abs(line - here) as u32);
    }
    const score = mem.alloc(a, f32, items.len);
    for *s, *it, i in score, items, [0..) {
        const u = uses.get(it.label) ?? Use{};
        s.* = #log(1.0 + u.n as f32) + 2.0 / (1.0 + u.near as f32 / 10.0) - 0.04 * i as f32;
        if (u.n == 0 and inner(it)) s.* -= 0.8;
        if (wanted.len != 0 and gives(it.detail, wanted)) s.* += 4.0;
    }
    const by = mem.alloc(a, u32, items.len);
    for *x, i in by, [0..) { x.* = i as u32; }
    sort.sort_by(a, by, |x, y| => score[x.*] > score[y.*] or (score[x.*] == score[y.*] and x.* < y.*));
    return by;
}

// 这一项（类型、签名写成 detail）给得出 wanted 吗：正是它、返回它的函数；[]u8 能当 []const u8
fn gives(detail: []const u8, wanted: []const u8) bool {
    var got = detail;
    if (got.starts_with("fn (")) got = got[(got.last_index_of(") ") ?? return false) + 2 ..];
    if (got.starts_with("!")) got = got[1..];
    if (got == wanted) return true;
    const at = wanted.index_of("const ") ?? return false;
    return got.len + "const ".len == wanted.len and got[0..at] == wanted[0..at] and got[at..] == wanted[at + 6 ..];
}

// 写成字符串的成员名（#field(x, "na"）：把那个调用换成 x.na 再问一遍，按要的种类留下
fn in_text(
    s: *Session, @arena a: mem.Allocator, path: []const u8, text: []const u8, start: u32, offset: u32, live: ?*Analysis,
    x: *const place.MemberText, opts: Options
) protocol.CompletionList {
    const of = text[x.from..x.to];
    const typed = text[start..offset];
    // 字段、方法问这个类型的值；类型里的常量问类型自己
    const typed_out = text[x.begin] != '#'; // FieldType(T, "…") 写在类型的位置上：换进去的也得是个类型
    const before = [_][]const u8{
        text[0..x.begin],
        if (typed_out) "#TypeOf(" else "",
        if (x.of_type and x.wants != .constant) fmt.alloc_print(a, $"(undefined as {of})") else of,
        "."
    }.concat(a);
    const asked = [_][]const u8{ before, typed, if (typed_out) ")" else "", text[x.end..] }.concat(a);
    const all = completion(
        s,
        a,
        path,
        asked,
        (before.len + typed.len) as u32,
        live,
        .{ .enc = opts.enc, .snippets = false, .typed = opts.typed }
    );
    var out = List(protocol.CompletionItem).init(a);
    for it in all.items {
        const method = it.kind in .{ .method, .function };
        const ok = switch (x.wants) {
            .any => true,
            .field => it.kind in .{ .field, .enum_member },
            .method => method,
            .constant => !method and it.kind not in .{ .field, .enum_member },
        };
        if (ok) out.push(.{ ..it, .additional_text_edits = null }); // 那边的改动（补 try、?.）对不上这里的位置
    }
    return .{ .is_incomplete = all.is_incomplete, .items = out.items };
}

// live：path 现在的分析（别的文件没变过；写锁由调的人拿着），能在上面只重查光标所在的函数时不用整个程序再查一遍；
// 这份不变
pub fn completion(
    s: *Session, a: mem.Allocator, path: []const u8, text: []const u8, offset0: u32, live: ?*Analysis,
    opts: Options = .{}
) protocol.CompletionList {
    const offset = #min(offset0 as usize, text.len) as u32;
    var start = offset;
    var end = offset;
    while (start > 0 and ascii.is_ident(text[start - 1])) start -= 1;
    while (end < text.len and ascii.is_ident(text[end])) end += 1; // 光标在名字中间：整个名字换成探针
    var out = Items{ .a, .prefix = text[start..offset] };
    const spot = place.find(a, text, start);
    var more = false; // 再打字要重新问
    switch (spot.place) {
        .none, .file => {},
        .member_text => |x| return in_text(s, a, path, text, start, offset, live, &x, opts),
        .label => for x, i in spot.labels(a), [0..) {
            out.add(x[0], .value, x[1], fmt.alloc_print(a, $"0{i:02}"), "");
        },
        .param => for x, i in spot.declared(a, out.prefix), [0..) {
            out.add(x, .variable, "", fmt.alloc_print(a, $"0{i:02}"), "");
        },
        .opening => {
            const words = if (spot.after_pub()) pub_words[0..] else if (spot.inside(.container)) container_words[0..]
                else top_words[0..];
            for w, i in words, [0..) { out.add(w, .keyword, "", fmt.alloc_print(a, $"0{i:02}"), ""); }
            if (opts.snippets and !spot.after_pub()) for k in declarations {
                if (spot.inside(.container) and k.label.starts_with("test")) continue;
                out.add(k.label, .snippet, k.detail, fmt.alloc_print(a, $"7{k.label}"), "", k.text);
            }
            if (spot.inside(.container) and out.prefix.len != 0) for x, i in spot.declared(a, out.prefix), [0..) {
                out.add(x, .field, "", fmt.alloc_print(a, $"8{i:02}"), "");
            }
        },
        .attr => for n in attribute_names {
            out.add(n, .property, "attribute", fmt.alloc_print(a, $"1{n}"), written(lang_docs.attributes[0..], n));
        },
        .options => |xs| for x, i in xs, [0..) { // 照表里的先后：常用的在前
            out.add(x.name, .enum_member, x.docs, fmt.alloc_print(a, $"1{i:02}"), "");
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
            var own: ?*Analysis = null; // 在 live 上探不到时另外查的一份
            defer if (own) |x| x.destroy();
            const near = around(live, a, path, text, start);
            for m, i in mends(a, text, near, .{ start, end }, probe.name), [0..) {
                const probed = m.apply(a, text, .{ start, end }, probe.name, 0, text.len);
                probe.items.clear();
                probe.seen.clear();
                probe.hit = false;
                probe.member = false;
                probe.types_only = false;
                probe.on_type = false;
                probe.through_optional = false;
                probe.through_error = null;
                if (live) |x| {
                    if (x.glimpse(path, probed, start, &probe)) { // 只查光标所在的那一小段
                        an = x;
                        if (probe.items.items.len != 0) break;
                        continue;
                    }
                    if (an != null) continue;
                    if (i == 2) break; // 每试一种都是整个查一遍：编辑器里只试头两种
                }
                if (own) |x| x.destroy();
                own = s.probe(path, probed, &probe);
                an = own;
                if (probe.hit and probe.items.items.len != 0) break;
            }
            if (!probe.hit and spot.place == .names) syntactic_names(a, text, start, &probe);
            var fns: ?FnFinder = if (an) |x| .{ .an = x, .a } else null;
            if (probe.through_optional) out.edits = question_mark(a, text, start, opts.enc);
            if (probe.through_error) |b| out.edits = passed_up(a, text, b, probe.can_try, opts.enc);
            const rest = text[end..].trim_start();
            const called = rest.len != 0 and rest[0] == '('; // 后面已经有括号：只换名字
            // 值的成员：声明在别的文件里、除了那个文件没人写过
            if (an) |x| s.dotted.refresh(&x.prog);
            const here = if (an) |x| x.unit_of(a, path) else null;
            const inner: Fn(*const ProbeItem) bool = |it| => {
                const x = an ?? return false;
                if (!probe.member or probe.on_type or !x.known(it.decl) or it.decl.unit == here) return false;
                return !s.dotted.used_outside(x.prog.units.items[it.decl.unit].key, it.label);
            };
            var outdated: ?Outdated = if (an) |x| .{ .a, .an = x } else null;
            const order = ranks(a, &spot, probe.items.items, spot.place == .member, probe.wanted, inner);
            for k, i in order, [0..) {
                const it = &probe.items.items[k];
                if (probe.types_only and !is_type_kind(it.kind)) continue;
                const old = if (outdated) |*x| x.why(it.decl) else null;
                const docs = if (probe.hit
                    and an != null
                    and an.known(it.decl)) doc_of(an, a, it.decl, it.kind, it.label)
                    else it.docs;
                var snippet: ?[]const u8 = null;
                if (opts.snippets and !called and probe.hit and (it.kind == .function or it.kind == .method)) {
                    if (it.insert.len != 0) snippet = it.insert
                    else if (fns) |*x| snippet = x.call(it.decl, it.label, probe.member and !probe.on_type);
                }
                out.add(
                    it.label, item_kind(it.kind), it.detail, fmt.alloc_print(a, $"0{i:05}"), old_note(a, old, docs),
                    snippet,
                    it.also,
                    it.call, old != null
                );
            }
            if (spot.place == .member and out.list.items.len == 0) {
                if (an) |x| unimported(s, a, x, path, text, start, called, &out, opts);
            }
            if (spot.place == .names and !probe.member) {
                if (!probe.types_only) {
                    for k in if (opts.snippets and spot.starts_statement()) statements[0..] else &.{} {
                        out.add(k.label, .snippet, k.detail, fmt.alloc_print(a, $"7{k.label}"), "", k.text);
                    }
                    for k in lexer.keywords { out.add(k.text, .keyword, "", fmt.alloc_print(a, $"9{k.text}"), ""); }
                    for w in context_words { out.add(w, .keyword, "", fmt.alloc_print(a, $"9{w}"), ""); }
                } else {
                    for w in type_words { out.add(w, .keyword, "", fmt.alloc_print(a, $"9{w}"), ""); }
                }
                for w in primitives { out.add(w, .type_parameter, "", fmt.alloc_print(a, $"8{w}"), ""); }
                // 打了两个字母才给还没 import 的：一个字母的太多，都是噪音
                const typed = if (opts.typed.len != 0) opts.typed else out.prefix;
                more = typed.len < 2;
                if (!more) if (an) |x| {
                    if (x.unit_of(a, path)) |unit|
                        more = elsewhere(s, a, x, unit, text, &out, typed, probe.types_only, called, opts);
                };
            }
        },
    }
    return .{ .is_incomplete = more, .items = out.list.items };
}

// ---------------------------------------------------------------- 测试

import std.io;
import std.core.testing;
import .queries.{definition as jump_to};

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
    // . 后面什么都没打：没写过的字段都给（下面用过的 weight 在前），写过的（color）不给
    try #expect(labels(a, complete(&s, a, path, text, at(".wi }", 1))) == "weight width sides ");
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

test "LSP 的补全：标了 @deprecated 的划掉、排到最后——函数、方法、字段、类型的旧名字、枚举的成员" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-completion-old");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const text = "const Box = struct {\n    @deprecated(\"use size_b\") size_a: u32 = 0,\n    size_b: u32 = 0,\n    @deprecated fn size_c(self: *const Box) u32 { return self.size_b; }\n};\nconst Kind = enum { @deprecated kind_a, kind_b };\n@deprecated const BoxOld = Box;\nfn main(b: Box, k: Kind) void {\n    _ = b.si;\n    _ = k == .ki;\n    _ = Bo;\n}\n";
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(testing.allocator());
    defer s.deinit();
    for x in [_].{ []const u8, []const u8, []const []const u8 }{
        .{ "b.si", "size_b", &.{ "size_a", "size_c" } },
        .{ "== .ki", "kind_b", &.{"kind_a"} },
        .{ "_ = Bo", "Box", &.{"BoxOld"} }
    } {
        const items = complete(&s, a, path, text, (text.index_of(x.0).! + x.0.len) as u32).items;
        const good = items[items.index_where(|i| => i.label == x.1).!];
        try #expect(good.tags == null);
        for name in x.2 {
            const old = items[items.index_where(|i| => i.label == name).!];
            try #expect(old.tags.!.contains(.deprecated) and good.sort_text.!.compare(old.sort_text.!) < 0);
            try #expect(old.documentation.!.markup_content.value.starts_with("**Deprecated**"));
        }
    }
}

test "LSP 的补全：打别处的叫法（@also_called）也找得到，填进去的是这里的名字；自己就对得上的照旧" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-completion-also");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const text = "const Q = struct {\n    @also_called(\"rows\")\n    items: u32 = 0,\n    @also_called(\"limit\", \"top\")\n    pub fn take(self: Q, n: u32) Q {\n        _ = n;\n        return self;\n    }\n};\nfn use(q: Q) void {\n    q.lim;\n    q.ta;\n    q.ro;\n    const w = Q{ .row };\n}\n";
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(testing.allocator());
    defer s.deinit();
    const by = complete(&s, a, path, text, text.index_of("q.lim").! as u32 + 5).items;
    try #expect(by.len == 1 and by[0].label == "take" and by[0].insert_text.!.starts_with("take"));
    try #expect(by[0].filter_text.! == "limit" and by[0].label_details.!.detail.! == "(n: u32) (limit)");
    const own = complete(&s, a, path, text, text.index_of("q.ta").! as u32 + 4).items;
    try #expect(own.len == 1 and own[0].label == "take" and own[0].filter_text == null);
    // 怎么调照声明写、不带接收者
    try #expect(own[0].label_details.!.detail.! == "(n: u32)" and own[0].detail.!.starts_with("(n: u32) "));
    // 字段也一样：取它的值、写字面量时
    for spot in [_][]const u8{ "q.ro", "Q{ .row" } {
        const f = complete(&s, a, path, text, (text.index_of(spot).! + spot.len) as u32).items;
        try #expect(f.len == 1 and f[0].label == "items" and f[0].filter_text.! == "rows");
    }
}

test "LSP 的补全：交给 @like(T) 的字面量给 T 的字段（写过的不给）、枚举的成员" {
    const whole =
        \\const Kind = enum { red, blue };
        \\const Row = struct { id: i64 = 0, made: u32 = 0, kind: Kind = .red };
        \\fn put(@like(Row) row: $R) usize { _ = row; return #size_of(R); }
        \\pub fn main() void {
        \\    const day: u32 = 3;
        \\    _ = put(.{ .id = 1, .made = day, .kind = .blue });
        \\}
    ;
    var h = try Half.init("basalt-completion-like", whole);
    defer h.deinit();
    const line = "put(.{ .id = 1, .made = day, .kind = .blue });";
    try #expect(h.at(line, "put(.{ .", " });") == " id made kind " or h.at(line, "put(.{ .i", " });") == " id ");
    try #expect(h.at(line, "put(.{ .id = 1, .ma", " });") == " made ");
    try #expect(h.at(line, "put(.{ .id = 1, .i", " });").index_of(" id ") == null);
    try #expect(h.at(line, "put(.{ .kind = .b", " });") == " blue ");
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
    // . 后面什么都没打：写着的都给，离得近的在前（别处打到一半的 Mi 也是“写着的”；光标上的这个不算）
    try #expect(labels(a, complete(&s, a, path, text, at("error.Br;", 6))) == "Mi Broken Missing ");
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
    // pub import .x.* 转出的（一层层下去，两个互相转出不绕圈）：模块名后面有，写错了也提得出来
    try io.write_file(io.blocking(), tmp.file(a, "deep.bsl"), "pub import .hub.*;\npub fn dig() void {}\n");
    try io.write_file(
        io.blocking(), tmp.file(a, "hub.bsl"), "pub import .deep.*;\npub fn spin() void {}\nfn own() void {}\n"
    );
    const user = "import .hub;\npub fn main() void {\n    hub.\n}\n";
    try io.write_file(io.blocking(), tmp.file(a, "user.bsl"), user);
    var s2 = Session.init(ga);
    defer s2.deinit();
    const out = complete(&s2, a, tmp.file(a, "user.bsl"), user, (user.index_of("hub.\n").! + 4) as u32);
    const given = fmt.alloc_print(a, $" {labels(a, out)}");
    try #expect(given.contains(" dig ") and given.contains(" spin ") and !given.contains(" own "));
}

// 一份好的程序里改一处：needle 换成 half + rest，光标在两段中间，给那里的补全（前后各有一个空格）
test const Half = struct {
    arena: mem.Arena,
    tmp: io.TempDir,
    s: Session,
    whole: []const u8,

    fn init(name: []const u8, whole: []const u8) !Half {
        const ga = testing.allocator();
        return .{ .arena = mem.Arena.init(ga), .tmp = try io.TempDir.create(ga, name), .s = Session.init(ga), .whole };
    }

    fn deinit(self: *Half) void {
        self.s.deinit();
        self.tmp.deinit();
        self.arena.deinit();
    }

    fn at(self: *Half, needle: []const u8, half: []const u8, rest: []const u8) []const u8 {
        const a = self.arena.allocator();
        const from = self.whole.index_of(needle).!;
        const text = fmt.alloc_print(a, $"{self.whole[0..from]}{half}{rest}{self.whole[from + needle.len ..]}");
        const path = self.tmp.file(a, "app.bsl");
        io.write_file(io.blocking(), path, self.whole) catch #panic("can't write the test's file");
        return fmt.alloc_print(a, $" {labels(a, complete(&self.s, a, path, text, (from + half.len) as u32))}");
    }
};

test "LSP 的补全：一句写到一半——[]const 后面的类型、比标签和 switch 的分支（带载荷的也给，写过的不给）、还没写到 else 的 if、少了逗号的字面量、后面有括号的函数、接口的默认方法" {
    const whole = "import std.core.mem;\n\nconst Shape = union(enum) { empty, circle: f32, box: [2]f32 };\nconst Conf = struct { jobs: u32 = 1, quiet: bool = false };\nconst Named = interface {\n    fn name(self: *const Self) []const u8;\n    fn shout(self: *const Self) usize {\n        return self.name().len + 1;\n    }\n};\nconst Dog = struct {\n    fn name(self: *const Dog) []const u8 {\n        _ = self;\n        return \"dog\";\n    }\n};\n\nfn area(w: u32, h: u32) u32 {\n    return w * h;\n}\n\nfn first(a: mem.Allocator, xs: []const Shape, s: Shape) usize {\n    if (s == .circle) return xs.len;\n    switch (s) {\n        .empty => {},\n        .circle, .box => return 1,\n    }\n    const text = if (s == .empty) mem.dupe(a, u8, \"x\") else mem.dupe(a, u8, \"y\");\n    const c = Conf{\n        .jobs = 2,\n        .quiet = true\n    };\n    return area(c.jobs, 2) as usize + text.len;\n}\n\nfn loud(x: *const $T) usize where T: Named {\n    return x.shout();\n}\n\npub fn main() void {\n    const d = Dog{};\n    _ = loud(&d) + Named.shout(&d);\n}\n";
    var h = try Half.init("basalt-completion-half", whole);
    defer h.deinit();
    const at: Fn([]const u8, []const u8, []const u8) []const u8 = |needle, half, rest| => h.at(needle, half, rest);
    try #expect(at("xs: []const Shape", "xs: []const Sha", "").contains(" Shape "));
    try #expect(at(".circle) return xs.len;", ".ci", "") == " circle ");
    try #expect(at(".circle, .box => return 1,", ".", "") == " circle box ");
    try #expect(at(".circle, .box => return 1,", ".circle, .b", "") == " box ");
    try #expect(at("mem.dupe(a, u8, \"x\") else mem.dupe(a, u8, \"y\");", "mem.dup", "").contains(" dupe "));
    try #expect(at(".jobs = 2,", ".jo", "") == " jobs ");
    try #expect(at("area(c.jobs", "are", "(c.jobs").contains(" area "));
    try #expect(at("return area(c.jobs, 2) as usize + text.len;", "return if (tex", ")").contains(" text "));
    try #expect(at("self.name().len + 1;", "self.sh", "") == " shout ");
    try #expect(at("x.shout();", "x.sh", "") == " shout ");
}

test "LSP 的补全：SQL 查询里——数据源后面的子句（带 lambda 的骨架）、范围变量的列和关系、对多关系上的聚合" {
    const whole =
        \\const Post = struct { id: i64, title: []const u8, author: i64 };
        \\const User = struct {
        \\    id: i64,
        \\    name: []const u8,
        \\    pub const relations = comptime .{ .posts = has_many(Post) };
        \\};
        \\fn has_many(T: type) i64 {
        \\    _ = T;
        \\    return 1;
        \\}
        \\const Kind = enum { var_, field, int, bin, str, contains, agg, group_key, native };
        \\const Node = struct { kind: Kind, a: u32 = 0, b: u32 = 0, n: i64 = 0, s: []const u8 = "", func: Kind = .agg };
        \\const Order = struct { node: u32, desc: bool = false };
        \\const Tree = struct {
        \\    nodes: []const Node, joins: []const u32, wheres: []const u32, orders: []const Order, select: []const u32,
        \\    group: []const u32 = &.{}, having: []const u32 = &.{}
        \\};
        \\fn Rows(R: type) type {
        \\    return struct {
        \\        pub const Entity = R;
        \\        pub const Row = R;
        \\        pub fn param(self: *const Rows(R), v: $T) i64 { _ = self; return v as i64; }
        \\        pub fn run_query(self: *const Rows(R), tree: Tree, params: []const i64, f: Fn(R) $R2) Rows(R2) {
        \\            _ = .{ self, tree, params };
        \\            _ = f;
        \\            return .{};
        \\        }
        \\        pub fn take(self: Rows(R), n: u64) Rows(R) { _ = n; return self; }
        \\    };
        \\}
        \\fn Src(E: type) type {
        \\    return struct {
        \\        pub const Entity = E;
        \\        pub fn param(self: *const Src(E), v: $T) i64 { _ = self; return v as i64; }
        \\        pub fn run_query(self: *const Src(E), tree: Tree, params: []const i64, f: Fn(E) $R) Rows(R) {
        \\            _ = .{ self, tree, params };
        \\            _ = f;
        \\            return .{};
        \\        }
        \\    };
        \\}
        \\pub fn main() void {
        \\    const users = Src(User){};
        \\    const a = users.where(|u| => u.id > 3).select(|u| => u.id).take(3);
        \\    _ = a;
        \\}
    ;
    var h = try Half.init("basalt-completion-query", whole);
    defer h.deinit();
    const at: Fn([]const u8, []const u8, []const u8) []const u8 = |needle, half, rest| => h.at(needle, half, rest);
    const line = "users.where(|u| => u.id > 3).select(|u| => u.id).take(3);";
    try #expect(at(line, "users.wh", "") == " where ");
    try #expect(at(line, "users.filt", "") == " where "); // 别的库里的叫法
    try #expect(at(line, "users.where(|u| => u.", ");") == " posts id name "); // 离得近的在前
    try #expect(at("u.id > 3", "u.na", "") == " name ");
    try #expect(at("u.id > 3", "u.posts.an", "()") == " any ");
    try #expect(at("u.id > 3", "u.posts.gr", "") == " group_join ");
    try #expect(at("u.id > 3", "u.posts.any(|p| => p.", ")") == " id author title "
        or at("u.id > 3", "u.posts.any(|p| => p.", ")") == " id title author ");
    try #expect(at("u.id > 3", "u.name.sta", "(\"a\")").contains(" starts_with ")
        or at("u.id > 3", "u.name.le", " > 1") == " len ");
    try #expect(at(line, "users.where(|u| => u.id > 3).sel", ";") == " select ");
    try #expect(at(line, "users.ta", "") == " take "); // 只在查询上有的（to_list、take），直接接在数据源后面也给
    try #expect(!at(line, "users.", "").contains(" run_query ")); // 编译器自己调的不列
    try #expect(at(line, "users.group_by(|u| => u.name).select(|g| => g.co", ");") == " count count_distinct ");
    try #expect(!at("u.id > 3", "u.id.", "").contains(" div_ceil ")); // 翻不成 SQL 的不列
}

test "LSP 的补全：函数体以外的（顶层常量的初值、字段的类型和默认值、签名），编译期跑的方法里的：在现成的分析上瞄一眼，和整个查一遍的一样" {
    const whole =
        \\import std.core.mem;
        \\
        \\fn Column(T: type) type {
        \\    return struct {
        \\        name: []const u8 = "",
        \\        unique: bool = false,
        \\        value: ?T = null,
        \\
        \\        pub fn named(self: Self, n: []const u8) Self {
        \\            var c = self;
        \\            c.name = n;
        \\            return c;
        \\        }
        \\    };
        \\}
        \\
        \\fn look(comptime of: Column(i32)) []const u8 {
        \\    return of.name;
        \\}
        \\
        \\const Style = struct { width: u32 = 0, color: Color = .red };
        \\const Sheet = struct {
        \\    pub const Rule = struct { of: Style };
        \\    all: ?Sheet.Rule = null,
        \\};
        \\const Color = enum { red, green };
        \\
        \\fn css(comptime s: Style) u32 {
        \\    return s.width;
        \\}
        \\
        \\const wide = comptime css(.{ .width = 3, .color = .green });
        \\
        \\fn show(a: mem.Allocator, at: Style) u32 {
        \\    _ = a;
        \\    return at.width;
        \\}
        \\
        \\pub fn main() void {
        \\    const id = comptime (Column(i32){}).named("id");
        \\    _ = comptime look(id);
        \\    _ = .{ show(undefined, .{}) + wide, Sheet{} };
        \\}
    ;
    var h = try Half.init("basalt-completion-outside", whole);
    defer h.deinit();
    const at: Fn([]const u8, []const u8, []const u8) []const u8 = |needle, half, rest| => h.at(needle, half, rest);
    try #expect(at(".width = 3, .color = .green", ".wi", "") == " width ");
    try #expect(at(".width = 3, .color = .green", ".width = 3, .color = .g", "") == " green ");
    try #expect(at("color: Color = .red", "color: Col", " = .red").contains(" Color "));
    try #expect(at("color: Color = .red", "color: Color = .", "") == " green red ");
    try #expect(at("at: Style", "at: Sty", "").contains(" Style "));
    try #expect(at("all: ?Sheet.Rule", "all: ?Sheet.", " = null,") == " Rule "); // 类型里面的类型
    try #expect(at("at: Style", "at: Sheet.", "") == " Rule ");
    try #expect(at(".width = 3, .color = .green", ".width = 3, .color = if (true) .", "") == " red green "); // 还没写到 else
    try #expect(at("a: mem.Allocator", "a: mem.All", "").contains(" Allocator "));
    try #expect(at("c.name = n;", "c.un", "") == " unique ");
    try #expect(at("var c = self;", "var c = se", "").contains(" self "));
    try #expect(at("return of.name;", "return of.", "").contains(" unique "));
}

test "LSP 的补全：还没 import 的名字也给，选了补上那条 import——类型点名、函数带着模块名；已经点名 import 过那个模块的并进花括号；只打了一个字母的不给、说接着要问" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-completion-elsewhere");
    defer tmp.deinit();
    const fs = io.blocking();
    try fs.make_dir(tmp.file(a, "parts"));
    try io.write_file(fs, tmp.file(a, "package.jsonc"), "{ \"name\": \"cart\" }\n");
    try io.write_file(
        fs, tmp.file(a, "parts/wheel.bsl"),
        "// 一只轮子\npub const Wheel = struct { r: f32 };\npub fn spin(w: Wheel, times: u32 = 1) void {\n    _ = w.r * times as f32;\n}\nfn hidden_wheel() void {}\n"
    );
    try io.write_file(fs, tmp.file(a, "helper.bsl"), "pub fn help() void {}\n");
    const path = tmp.file(a, "main.bsl");
    var s = Session.init(ga);
    defer s.deinit();
    // 程序里只写着 word，光标在它末尾；给出叫 label 的那一项：填什么 | 说明 | 补的 import @ 插在第几行:第几列
    const at: Fn([]const u8, []const u8, []const u8) []const u8 = |imports, word, label| => {
        const text = fmt.alloc_print(a, $"{imports}pub fn main() void {{\n    {word}\n}}\n");
        try_write(fs, path, text);
        const l = complete(&s, a, path, text, (text.len - 3) as u32);
        for it in l.items {
            if (it.label != label) continue;
            const es = it.additional_text_edits ?? return fmt.alloc_print(a, $"{it.insert_text ?? label}");
            const r = es[0].range.start;
            return fmt.alloc_print(a, $"{it.insert_text ?? label} | {es[0].new_text.trim()} @ {r.line}:{r.character}");
        }
        return if (l.is_incomplete) "incomplete" else "missing";
    };
    const none = "import std.io;\n\n";
    try #expect(at(none, "Whe", "Wheel") == "Wheel | import .parts.wheel.{Wheel}; @ 1:0");
    try #expect(at(none, "spi", "spin") == "wheel.spin(${1:w}) | import .parts.wheel; @ 1:0");
    try #expect(at(none, "hidden_w", "hidden_wheel") == "missing");
    try #expect(at(none, "RawL", "RawList") == "RawList | import std.core.collections.{RawList}; @ 0:0"); // 照字母排：在 std.io 前面
    const picked = "import std.core.collections.{List};\nimport std.core.fmt;\n\n";
    try #expect(at(picked, "RawL", "RawList") == "RawList | , RawList @ 0:33");
    try #expect(at(picked, "parse_i", "parse_int") == "fmt.parse_int(${1:T}, ${2:s})"); // 模块已经在了
    try #expect(at(none, "help", "help") == "help()"
        and at(none, "helpe", "helper") == "helper | import .helper; @ 1:0");
    try #expect(at(none, "W", "Wheel") == "incomplete");
    // 没依赖 std.io 的程序：它的 index.bsl 里有 pub import std.core.io.{ListWriter}，那个包没装进来、没有编号（2026-12-28 在这里越界，语言服务整个退出）
    const small = "import std.core.mem;\n\n";
    try #expect(at(small, "ListW", "ListWriter").starts_with("ListWriter | import std."));
    try #expect(at(small, "TcpLis", "TcpListener") == "TcpListener | import std.io.{TcpListener}; @ 1:0");
}

test "LSP 的补全：可能没有的值后面打 .，给里面那个的成员，选了连 . 一起改成 ?.；没用过的类型，大家常用的成员在它自己才用的前面" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-completion-optional");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const text = "import std.core.collections.{HashMap};\nconst Node = struct { next: ?*Node = null, size: u32 = 1 };\nfn use(n: *Node, m: *HashMap(u32, u32)) void {\n    n.next.;\n    n.next.?.;\n    m.;\n}\n";
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(ga);
    defer s.deinit();
    const items: Fn([]const u8) []const protocol.CompletionItem = |needle| => {
        return complete(&s, a, path, text, (text.index_of(needle).! + needle.len) as u32).items;
    };
    for it in items("n.next.") {
        const e = it.additional_text_edits.![0]; // 插在 . 前面的一个 ?
        try #expect(e.new_text == "?" and e.range.start.character == 10 and e.range.end.character == 10);
    }
    try #expect(items("n.next.").len == 2 and items("n.next.?.").len == 2);
    for it in items("n.next.?.") { try #expect(it.additional_text_edits == null); }
    const order: Fn([]const u8) usize = |label| => {
        for it, i in items("    m."), [0..) { if (it.label == label) return i; }
        #panic("no such member");
    };
    try #expect(order("get") < order("ctrl") and order("put") < order("growth_left"));
}

test "LSP 的补全：没 import 的模块后面打 . 给它的名字、补上 import；会出错的调用后面给里面那个的成员、补成 (try …)" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-completion-through");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    try io.write_file(io.blocking(), path, "");
    var s = Session.init(ga);
    defer s.deinit();
    // body 放在 main 里，光标在它末尾；给出叫 label 的那一项选了以后整行变成什么（连别处的改动一起算）
    const after: Fn([]const u8, []const u8, []const u8) []const u8 = |ret, body, label| => {
        const text = fmt.alloc_print(
            a,
            $"import std.core.mem;\n\nconst Point = struct {{ x: f32, y: f32 }};\nfn find(n: u32) !Point {{\n    if (n == 0) return error.none;\n    return .{{ .x = 1, .y = 2 }};\n}}\nfn work() {ret} {{\n    {body}\n}}\n"
        );
        const at = (text.len - 3) as u32;
        const doc = Text.init(a, text);
        for it in complete(&s, a, path, text, at).items {
            if (it.label != label) continue;
            var out = List(u8).init(a);
            var from: usize = 0;
            for e in it.additional_text_edits ?? &.{} {
                const k = doc.offset_of(e.range.start, .utf8) as usize;
                out.append_slice(text[from..k]);
                out.append_slice(e.new_text);
                from = k;
            }
            out.append_slice(text[from..at]);
            out.append_slice(it.insert_text ?? label);
            return out.to_owned_slice();
        }
        return "missing";
    };
    try #expect(after("!void", "const p = find(1).", "x").ends_with("    const p = (try find(1)).x"));
    try #expect(after("!void", "const p = try find(1).", "x").ends_with("    const p = (try find(1)).x"));
    try #expect(after("void", "const p = find(1).", "y").ends_with("    const p = find(1).!.y"));
    const printed = after("void", "const t = fmt.", "alloc_print");
    try #expect(printed.starts_with("import std.core.fmt;\nimport std.core.mem;\n")
        and printed.contains("const t = fmt.alloc_print("));
    try #expect(after("void", "const fmt2 = 1; const t = fmt2.", "alloc_print") == "missing");
    try #expect(after("void", "const n: u32 = 3; const t = n.", "is_nan") == "missing"); // 只有浮点能用
    try #expect(after("void", "const n: u32 = 3; const t = n.", "div_ceil") != "missing");
    try #expect(after("void", "const n: f32 = 3; const t = n.", "is_nan") != "missing");
}

test "LSP 的补全：写到一半的代码不把服务弄崩——单写一个 std.、.{ . 后面没名字、函数还没名字、括号里空着" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-completion-half");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    try io.write_file(io.blocking(), path, "");
    var s = Session.init(ga);
    defer s.deinit();
    const halves = [_][]const u8{
        "    std.", "    const x = .{ .", "    const x = .{ .a = 1, . };", "    use(.{.", "}\npub fn <T>", "}\npub fn",
        "}\nfn (",
        "}\nconst = struct {", "    for", "    switch () { ."
    };
    for half in halves {
        const text = fmt.alloc_print(a, $"fn use(x: u32) void {{\n    _ = x;\n}}\npub fn main() void {{\n{half}\n}}\n");
        _ = complete(&s, a, path, text, (text.len - 3) as u32); // 光标在写了一半的那一行末尾：走得完就行
    }
}

test fn try_write(fs: io.Io, path: []const u8, text: []const u8) void {
    io.write_file(fs, path, text) catch #panic("can't write the test's file");
}

test "LSP 的补全：先后——类型正是那里要的在前，再是离得近、用得多的；实参还没写全的调用照样按参数的类型给" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-completion-order");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const text = "const Color = enum { red, green };\nconst Pen = struct {\n    name: []const u8,\n    width: u32,\n    color: Color,\n    label: []u8,\n};\nfn draw(w: u32, c: Color, s: []const u8) void {\n    _ = .{ w, c, s };\n}\nfn use(p: Pen, q: Pen) void {\n    draw(p.w, .red, p.name);\n    draw(q.);\n    draw(1, .g);\n    draw(1, q.);\n    draw(1, .red, q.);\n}\n";
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(ga);
    defer s.deinit();
    const at: Fn([]const u8) []const u8 = |needle| => {
        return labels(a, complete(&s, a, path, text, (text.index_of(needle).! + needle.len) as u32));
    };
    try #expect(at("    draw(q.").starts_with("width "));
    try #expect(at("draw(1, .g") == "green ");
    try #expect(at("draw(1, q.").starts_with("color "));
    const text_like = at("draw(1, .red, q.");
    try #expect(text_like.starts_with("name label ") or text_like.starts_with("label name ")); // []u8 也能当 []const u8
}

test "LSP 的补全：缩写也对得上（rf 对 read_file），只在词的开头或者挨着的地方接" {
    try #expect(abbreviates("rf", "read_file") and abbreviates("rdfi", "rd_file") and abbreviates("RawL", "RawList"));
    try #expect(abbreviates("gt", "getThing") and abbreviates("fl", "read_file_lines"));
    try #expect(!abbreviates("rdl", "read_file") and !abbreviates("ea", "read") and !abbreviates("r", "file_read"));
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

test "LSP 的补全：起名字的地方——参数给 self 和这个文件里写过的 名字: 类型，类型的体里、最外层给声明的开头，break : 后面给标签；局部、捕获的名字不补" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-completion-naming");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const head = "const Cx = struct { n: u32 };\nfn one(cx: *Cx, n: u32) u32 { return cx.n + n; }\nfn two(cx: *Cx) void { cx.n = 1; }\n";
    try io.write_file(io.blocking(), path, head);
    var s = Session.init(ga);
    defer s.deinit();
    const at: Fn([]const u8) []const u8 = |half| => { // ^ 是光标
        const text = fmt.alloc_print(a, $"{head}{half}\n");
        const i = text.index_of("^").!;
        const whole = fmt.alloc_print(a, $"{text[0..i]}{text[i + 1 ..]}");
        return labels(a, complete(&s, a, path, whole, i as u32));
    };
    try #expect(at("const Box = struct {\n    w: u32,\n    fn grow(^) void {}\n};") ==
        "self: *const Box self: *Box cx: *Cx n: u32 w: u32 ");
    try #expect(at("fn three(n: u32, c^) void {}") == "cx: *Cx " and at("fn three(n: u32, ^) void {}") == "cx: *Cx ");
    try #expect(at("fn three(n: ^u32) void {}").contains("Cx "));
    const loops = "fn four(n: u32) void {\n    outer: while (n != 0) {\n        inner: for x in [0..n) {\n            if (x == 3) ";
    try #expect(at(fmt.alloc_print(a, $"{loops}break :^;\n        }}\n    }}\n}}")) == "inner outer ");
    try #expect(at(fmt.alloc_print(a, $"{loops}continue :o^;\n        }}\n    }}\n}}")) == "outer ");
    try #expect(at("p^").starts_with("pub ") and at("pub f^").starts_with("fn ") and !at("^").contains("one "));
    try #expect(at("const Box = struct {\n    f^\n};").starts_with("fn ") and at("const E = error { b^ };") == "");
    const quiet = [_][]const u8{
        "fn five(n: ?u32) void { if (n) |v^| {} }", "fn five() void { for x^ in [0..3) {} }",
        "fn five() void { for x, i^ in xs, [0..) {} }", "fn five() void { f() catch |e^| {}; }"
    };
    for q in quiet { try #expect(at(q) == ""); }
    try #expect(at("fn five(n: u32) u32 { const mask: u32 = 1; return (n) | m^; }").contains("mask "));
    // 上面一个函数的括号没关全：下面的照样认得出在哪
    try #expect(at("fn six() void {\n    if ((\n\nfn seven(c^) void {}") == "cx: *Cx ");
}

test "LSP 的补全：只是个名字的 .x（库拿它当字段名用）给同一次调用里那个类型的字段" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-completion-words");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const text =
        \\const Post = struct { id: u32, user_id: u32, title: []const u8 };
        \\const User = struct { id: u32, name: []const u8 };
        \\
        \\fn many(T: type, o: $O) usize {
        \\    _ = o;
        \\    return #fields(T).len;
        \\}
        \\
        \\pub fn main() void {
        \\    _ = many(Post, .{ .to = .user_id });
        \\    _ = many(User, .{ .to = .name, .nope = .elsewhere });
        \\    const links = .{ .Post = .{ .author = many(User, .{ .from = .title }) } };
        \\    _ = links;
        \\}
        \\
        ;
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(ga);
    defer s.deinit();
    const at: Fn([]const u8, u32) u32 = |needle, delta| => text.index_of(needle).! as u32 + delta;
    const words = labels(a, complete(&s, a, path, text, at(".user_id }", 1)));
    try #expect(words.len == "id user_id title ".len and words.contains("user_id ") and words.contains("title "));
    try #expect(labels(a, complete(&s, a, path, text, at(".name,", 3))) == "name ");
    const an = s.analyze(path);
    defer an.release();
    const to = jump_to(an, a, 0, at(".user_id }", 3), .utf16).!;
    try #expect(to.range.start.line == 0 and to.range.start.character == at("user_id: u32", 0));
    const from = jump_to(an, a, 0, at(".title }", 3), .utf16).!; // User 没有 title：是外面那个类型名（.Post）的
    try #expect(from.range.start.line == 0 and from.range.start.character == at("title: []", 0));
}

test "LSP 的补全：写成字符串的成员名——#field、#has_field、#offset_of、FieldType 给字段，#has_method、#has_decl 给方法、常量" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-completion-text");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const head =
        \\import std.core.types;
        \\const Order = struct {
        \\    price: f64, pages: u32,
        \\    pub const limit: u32 = 3;
        \\    pub fn paid(self: Order) bool { return self.price > 0; }
        \\};
        \\const Shape = union(enum) { circle: f64, square: u32 };
        \\
        \\pub fn main() void {
        \\    const o = Order{ .price = 1, .pages = 2 };
        \\    _ = o;
        \\
        ;
    for x in [_].{ []const u8, []const u8 }{ // 写到一半的那句（^ 是光标）、给的
        .{ "    const x = #field(o, \"^\");", "price pages paid " },
        .{ "    const x = #field(o, \"pa^\");", "pages paid " },
        .{ "    const x = #has_field(Order, \"^\");", "price pages " },
        .{ "    const x = #offset_of(Order, \"p^rice\") + 1;", "price pages " },
        .{ "    const x: types.FieldType(Order, \"^\") = 1;", "price pages " },
        .{ "    const x = #has_method(Order, \"^\");", "paid " },
        .{ "    const x = #has_decl(Order, \"^\");", "limit " },
        .{ "    const x = #union_init(Shape, \"^\", 2);", "circle square " },
        .{ "    const x = #field(o, \"pa^", "pages paid " }, // 引号还没关上
        .{ "    const x = #has_field(Order, \"^);", "price pages " },
        .{ "    const x = #embed_file(\"^\");", "" }, // 不是成员名的字符串照旧不补
        .{ "    const x = #field(o, \"a ^\");", "" }
    } {
        const line = x.0.replace(a, "^", "");
        const text = [_][]const u8{ head, line, "\n    _ = x;\n}\n" }.concat(a);
        try io.write_file(io.blocking(), path, text);
        var s = Session.init(ga);
        defer s.deinit();
        const got = labels(a, complete(&s, a, path, text, (head.len + x.0.index_of("^").!) as u32));
        if (got != x.1) { io.println($"{x.0}: '{got}', want '{x.1}'"); return error.test_failed; }
    }
}

test "LSP 的补全：#embed_file 的路径——列写着它的文件旁边的，一层层往里；别的字符串不管" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-completion-files");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    try io.blocking().make_path(tmp.file(a, "图/大"));
    for f in [_][]const u8{ "logo-dark.png", "logo.png", ".hidden", "图/冰.png" } {
        try io.write_file(io.blocking(), tmp.file(a, f), "x");
    }
    for x in [_].{ []const u8, ?[]const u8 }{
        .{ "const x = #embed_file(\"^\");", "图/ logo-dark.png logo.png " },
        .{ "const x = #embed_file(\"logo-^\");", "logo-dark.png " },
        .{ "const x = #embed_file(\"./图/^", "大/ 冰.png " },
        .{ "const x = #embed_file(\"nowhere/^\");", "" },
        .{ "const x = open(\"^\");", null }
    } {
        const text = x.0.replace(a, "^", "");
        const got = files(a, Text.init(a, text), path, x.0.index_of("^").! as u32, .utf8);
        if (x.1 == null) { try #expect(got == null); continue; }
        const items = mem.dupe(a, protocol.CompletionItem, got.!.items);
        items.sort_by(|p, q| => p.sort_text.!.precedes(q.sort_text.!));
        try #expect(labels(a, .{ .is_incomplete = false, .items }) == x.1);
    }
}

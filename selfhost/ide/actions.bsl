//*
快速修复和重构（LSP 的 codeAction、给代理的 actions / fix）：诊断自己带的改法（换成最像的名字、别的语言的写法换成
basalt 的），和看语法树出的重构（给函数加文档注释的骨架、把选中的表达式抽成常量……）。结果是字节偏移的改动，
换成 WorkspaceEdit 在 rename.bsl。别的查询在 queries.bsl。
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.fmt;
import std.core.collections.{List, RawList};
import std.lsp.{Encoding};
import basalt.syntax.ast;
import basalt.syntax.doc;
import basalt.front.checker.{Span, Diag, warning_kind, warning_kinds};
import .analysis.{Analysis, diagnostic};
import .importing;
import .importing.{Outlines};
import std.lsp.protocol;

pub const Action = protocol.CodeAction;

// 一个快速修复 / 重构：字节偏移的改动（LSP 的 codeAction 换成 WorkspaceEdit；给代理的 actions 直接套上）
pub const Change = struct {
    title: []const u8,
    kind: []const u8, // quickfix、refactor.rewrite、refactor.extract
    preferred: bool = false, // 诊断自己带的改法
    diag: ?*const Diag = null, // 修的是哪条（检查器的）诊断
    edits: []const RenameEdit,
};

// 位置所在行的开头；从行首到 at 是缩进（只有空白）时给出它
const LineIndent = struct { bol: u32, indent: []const u8 };

fn line_indent(text: []const u8, at: u32) ?LineIndent {
    var bol = at;
    while (bol > 0 and text[bol - 1] != '\n') bol -= 1;
    const indent = text[bol..at];
    for c in indent {
        if (c != ' ' and c != '\t') return null;
    }
    return .{ .bol, .indent };
}

// 加文档注释（syntax.md 第 1.2 节）：光标在没有文档的函数的 fn 那行上时，上面加一段骨架——
// 概要一行、每个参数一行 @param（self 和 _ 不写）、有返回值时 @return
fn add_doc_action(an: *const Analysis, a: mem.Allocator, unit: u32, begin: u32, out: *RawList(Change)) void {
    var found: ?*ast.Node = null;
    for n in fn_nodes(an, a, unit) {
        if (n.node.span.begin <= begin and begin <= n.node.data.fn_decl.name_span.end) found = n.node;
    }
    const n = found ?? return;
    const fd = n.data.fn_decl;
    const lines = an.lines_of(unit);
    if (doc.doc_before(a, &lines, n.span.begin) != null) return;
    var at = n.span.begin;
    for x in fd.attrs { at = #min(at, x.span.begin); } // 属性写在上一行时文档放在属性上面
    const li = line_indent(an.text_of(unit).bytes, at) ?? return;
    var text = List(u8).init(a);
    text.append_slice(fmt.alloc_print(a, $"{li.indent}// \n")); // 贴在声明上面的注释就是文档（syntax.md 第 1.2 节）
    for p in fd.params {
        if (p.name.len != 0 and p.name != "self" and p.name != "_")
            text.append_slice(fmt.alloc_print(a, $"{li.indent}// @param {p.name} \n"));
    }
    var ret = fd.ret;
    if (ret) |r| {
        if (r.data == .error_union_type) ret = r.data.error_union_type;
    }
    if (ret) |r| {
        const nothing = r.data == .ident and (r.data.ident == "void" or r.data.ident == "noreturn");
        if (!nothing) text.append_slice(fmt.alloc_print(a, $"{li.indent}// @return \n"));
    }
    const edits = [_]RenameEdit{.{ .at = .{ .unit, .begin = li.bol, .end = li.bol }, .text = text.to_owned_slice() }};
    out.push(a, .{
        .title = "Add a doc comment",
        .kind = "refactor.rewrite",
        .edits = mem.dupe(a, RenameEdit, &edits)
    });
}

// 能当一个值抽出去的表达式
fn extractable(n: *const ast.Node) bool {
    return switch (n.data) {
        .ident, .int_lit, .float_lit, .char_lit, .string_lit, .istring, .bool_lit, .enum_lit, .anon_init, .typed_init,
        .field, .index, .slice, .deref,
        .unwrap_error, .error_lit, .catch_expr, .call, .builtin_call, .binary, .unary, .as_expr, .in_expr, .lambda,
        .comptime_expr, .query, .if_expr, .switch_expr => true,
        else => false,
    };
}

// 从 n 往下找正好是 [begin, end) 的、能抽出去的最里面那个表达式：best 是从顶层声明到它的一串节点
fn find_path(
    a: mem.Allocator, n: *ast.Node, begin: u32, end: u32, path: *RawList(*ast.Node), best: *RawList(*ast.Node)
) void {
    if (n.span.begin > begin or n.span.end < end) return;
    path.push(a, n);
    if (n.span.begin == begin and n.span.end == end and extractable(n)) { // 同一段的取最里面的
        best.clear();
        best.append_slice(a, path.items);
    }
    var kids: RawList(*ast.Node) = .{};
    ast.children(a, n, &kids);
    for k in kids.items { find_path(a, k, begin, end, path, best); }
    _ = path.pop();
    kids.deinit(a);
}

// 抽成常量：选中的正好是一个表达式时，在它所在的语句前面加 const value = …;，原处换成 value。抽出去就是提前算一次，
// 会改变行为的不抽：循环的条件 / 序列、短路的右边（and / or / ?? / catch）、if / switch 表达式的分支、表达式体的 lambda、
// 查询里（每个元素算一次）、赋值的左边和取地址的操作数（抽出去就是另一个地方了）
fn extract_action(
    an: *const Analysis, a: mem.Allocator, unit: u32, begin0: u32, end0: u32, out: *RawList(Change)
) void {
    const text = an.text_of(unit).bytes;
    var begin = begin0;
    var end = #min(end0 as usize, text.len) as u32;
    while (begin < end and ascii.is_space(text[begin])) begin += 1;
    while (end > begin and ascii.is_space(text[end - 1])) end -= 1;
    if (begin >= end) return;
    var path: RawList(*ast.Node) = .{};
    defer path.deinit(a);
    var best: RawList(*ast.Node) = .{};
    defer best.deinit(a);
    for d in an.prog.units.items[unit].module.decls { find_path(a, d, begin, end, &path, &best); }
    const nodes = best.items;
    var stmt: usize = 0; // 最里面的「块里的一条语句」
    for i in [1..nodes.len) {
        if (nodes[i - 1].data == .block and nodes[i - 1].data.block.stmts.contains(nodes[i])) stmt = i;
    }
    if (stmt == 0 or stmt + 1 >= nodes.len) return; // 不在函数体里，或者选中的就是整条语句
    const s = nodes[stmt];
    switch (s.data) {
        .while_loop, .for_loop => return,
        else => {},
    }
    for k in [stmt .. nodes.len - 1) {
        const p = nodes[k];
        const c = nodes[k + 1];
        switch (p.data) {
            .binary => |b| if (c == b.rhs and (b.op == .kw_and or b.op == .kw_or or b.op == .question2)) return,
            .catch_expr => |ct| if (c == ct.rhs) return,
            .if_expr => |i| if (c != i.cond) return,
            .switch_expr => |sw| if (c != sw.operand) return,
            .lambda, .query, .while_loop, .for_loop => return,
            .assign => |asg| if (c == asg.lhs) return,
            .unary => |u| if (u.op == .amp) return,
            else => {},
        }
    }
    // 名字：value，所在的声明里已经有这个词就加个数
    const scope = text[nodes[0].span.begin..nodes[0].span.end];
    var name: []const u8 = "value";
    var n: u32 = 2;
    while (scope.contains_word(name)) : (n += 1) name = fmt.alloc_print(a, $"value{n}");
    const expr_text = text[begin..end];
    var edits = List(RenameEdit).init(a);
    if (line_indent(text, s.span.begin)) |li| {
        edits.push(.{
            .at = .{ .unit, .begin = li.bol, .end = li.bol },
            .text = fmt.alloc_print(a, $"{li.indent}const {name} = {expr_text};\n")
        });
    } else { // 语句前面同一行还有别的
        edits.push(.{
            .at = .{ .unit, .begin = s.span.begin, .end = s.span.begin },
            .text = fmt.alloc_print(a, $"const {name} = {expr_text}; ")
        });
    }
    edits.push(.{ .at = .{ .unit, .begin, .end }, .text = name });
    out.push(a, .{
        .title = fmt.alloc_print(a, $"Extract into a constant '{name}'"),
        .kind = "refactor.extract",
        .edits = edits.to_owned_slice()
    });
}

// 警告的快速修复：在管它的最里面那个声明 / import / test / 局部变量 / 循环上加 @allow(.种类)（build.md 第 4.5 节）；
// 范围同检查器的 collect_allows：连同上面的属性和文档注释（S108 报在文档注释里）
fn allow_action(an: *const Analysis, a: mem.Allocator, unit: u32, d: *const Diag, out: *RawList(Change)) void {
    const k = warning_kind(d.code) ?? return;
    if ((d.severity != .warning and d.severity != .hint) or d.span.unit != unit) return;
    const lines = an.lines_of(unit);
    var best_at: u32 = 0;
    var best_len: u32 = 0xFFFF_FFFF;
    var nodes: RawList(*ast.Node) = .{};
    defer nodes.deinit(a);
    for decl in an.prog.units.items[unit].module.decls { ast.walk(a, decl, &nodes); }
    for n in nodes.items {
        const attrs: []ast.Attr = switch (n.data) {
            .fn_decl => |f| f.attrs,
            .var_decl => |v| v.attrs,
            .import_decl => |i| i.attrs,
            .test_decl => |t| t.attrs,
            .while_loop => |w| w.attrs,
            .for_loop => |f| f.attrs,
            else => continue,
        };
        var at = n.span.begin;
        for x in attrs { at = #min(at, x.span.begin); }
        var from = at;
        if (doc.doc_before(a, &lines, at)) |dc| from = dc.span.begin;
        if (from <= d.span.begin and d.span.begin < n.span.end and n.span.end - from < best_len) {
            best_at = at;
            best_len = n.span.end - from;
        }
    }
    if (best_len == 0xFFFF_FFFF) return;
    const attr = fmt.alloc_print(a, $"@allow(.{warning_kinds[k]})");
    var edit = RenameEdit{ .at = .{ .unit, .begin = best_at, .end = best_at }, .text = fmt.alloc_print(a, $"{attr} ") }; // 前面同一行还有别的：就写在它前面
    if (line_indent(an.text_of(unit).bytes, best_at)) |li|
        edit = .{
            .at = .{ .unit, .begin = li.bol, .end = li.bol },
            .text = fmt.alloc_print(a, $"{li.indent}{attr}\n")
        };
    const edits = [_]RenameEdit{edit};
    out.push(a, .{
        .title = fmt.alloc_print(a, $"Allow this warning here: {attr}"),
        .kind = "quickfix",
        .diag = d,
        .edits = mem.dupe(a, RenameEdit, &edits)
    });
}

// 不认识的名字（S001）又没有确定的改法时，别的模块里有的话给“加上 import”，几个模块都有就给几条。都是猜的：挑哪个由人定
fn import_fixes(an: *const Analysis, a: mem.Allocator, d: *const Diag, kept: *Outlines) []Fix {
    if (d.code != "S001" or !an.known(d.span)) return &.{};
    for f in d.fixes.items { if (!f.guess) return &.{}; }
    const u = &an.prog.units.items[d.span.unit];
    const name = an.span_text(d.span);
    const dotted = u.text[d.span.end..].starts_with("."); // x.y 的 x：模块或者类型
    const called = u.text[d.span.end..].starts_with("(");
    @allow(.deinit) // 从 a 分配
    var out: RawList(Fix) = .{};
    for x in importing.find(a, &an.prog, d.span.unit, u.text, kept, |n| => n == name) {
        if (if (dotted) x.kind == .function or x.kind == .constant or x.kind == .variable else x.kind == .module)
            continue;
        if (called and x.kind != .function and x.kind != .type) continue;
        @allow(.deinit)
        var edits: RawList(RenameEdit) = .{};
        if (x.edit) |e|
            edits.push(a, .{ .at = .{ .unit = d.span.unit, .begin = e.begin, .end = e.end }, .text = e.text });
        if (x.write != name) edits.push(a, .{ .at = d.span, .text = x.write });
        const title = if (x.edit == null) fmt.alloc_print(a, $"change to '{x.write}'")
            else if (x.kind == .module) fmt.alloc_print(a, $"import '{x.module}'")
            else fmt.alloc_print(a, $"import '{x.name}' from '{x.module}'");
        out.push(a, .{ .at = d.span, .title, .guess = true, .edits = edits.items });
    }
    return out.items;
}

// [begin, end) 上能做的快速修复和重构（字节偏移的改动）：加文档、抽成常量、诊断带的改法、加上 import、允许这条警告、语法报的改法
pub fn changes(
    an: *const Analysis, a: mem.Allocator, unit: u32, begin: u32, end: u32, kept: ?*Outlines = null
) []Change {
    var out: RawList(Change) = .{};
    add_doc_action(an, a, unit, begin, &out);
    extract_action(an, a, unit, begin, end, &out);
    for *d in an.w.diags.items {
        if (d.span.unit != unit or d.span.end < begin or d.span.begin > end) continue;
        for fix in d.fixes.items {
            var edits = List(RenameEdit).init(a);
            for e in fix.edits {
                if (an.known(e.span)) edits.push(.{ .at = e.span, .text = e.text });
            }
            out.push(a, .{
                .title = fix.title,
                .kind = "quickfix",
                .preferred = !fix.guess, // 猜的（换成最像的名字）不当首选：一键“全部修复”不带上它
                .diag = d,
                .edits = edits.to_owned_slice()
            });
        }
        if (kept) |k| {
            for f in import_fixes(an, a, d, k) {
                out.push(a, .{ .title = f.title, .kind = "quickfix", .diag = d, .edits = f.edits });
            }
        }
        allow_action(an, a, unit, d, &out); // 正经的改法在前面（isPreferred）
    }
    // 整理 import（JetBrains 的 Optimize Imports、VS Code 的 Organize Imports 要 source.organizeImports）：这个文件里没用到的 import 都去掉
    var unused: RawList(RenameEdit) = .{};
    for *d in an.w.diags.items {
        if (d.span.unit != unit or !(d.code == "S102")) continue;
        for fix in d.fixes.items {
            for e in fix.edits {
                if (an.known(e.span)) unused.push(a, .{ .at = e.span, .text = e.text });
            }
        }
    }
    if (unused.items.len != 0)
        out.push(a, .{
            .title = "Remove unused imports",
            .kind = "source.organizeImports",
            .edits = unused.to_owned_slice(a)
        });
    // 语法报的带改法（缺的 ';'）
    const shown = an.prog.units.items[unit].path;
    for d in an.prog.diags.items {
        const fix = d.fix ?? continue;
        if (d.file != shown or d.end < begin or d.begin > end) continue;
        const edits = [_]RenameEdit{.{ .at = .{ .unit, .begin = fix.begin, .end = fix.end }, .text = fix.text }};
        out.push(a, .{
            .title = fix.title,
            .kind = "quickfix",
            .preferred = !fix.guess,
            .edits = mem.dupe(a, RenameEdit, &edits)
        });
    }
    return out.to_owned_slice(a);
}

/// 一条诊断带的一个改法：at 是那条诊断的位置（光标在这上面时给出来），guess 是猜的（拼错的名字换成最像的，不当首选）
pub const Fix = struct { at: Span, title: []const u8, guess: bool = false, edits: []RenameEdit };

/// 这个文件里诊断带的全部改法（检查器报的和语法报的），按位置排。不经协议的使用方（界面库的编辑器）拿它做快速修复：
/// 一次取回来、跟着诊断一起留着，光标到哪条上就给哪条的
pub fn fixes(an: *const Analysis, a: mem.Allocator, unit: u32, kept: ?*Outlines = null) []Fix {
    var out: RawList(Fix) = .{};
    for *d in an.w.diags.items {
        if (d.span.unit != unit) continue;
        for fix in d.fixes.items {
            var edits = List(RenameEdit).init(a);
            for e in fix.edits {
                if (an.known(e.span)) edits.push(.{ .at = e.span, .text = e.text });
            }
            out.push(a, .{ .at = d.span, .title = fix.title, .guess = fix.guess, .edits = edits.to_owned_slice() });
        }
        if (kept) |k| out.append_slice(a, import_fixes(an, a, d, k));
    }
    const shown = an.prog.units.items[unit].path;
    for d in an.prog.diags.items {
        const fix = d.fix ?? continue;
        if (d.file != shown) continue;
        const edits = [_]RenameEdit{.{ .at = .{ .unit, .begin = fix.begin, .end = fix.end }, .text = fix.text }};
        out.push(a, .{
            .at = .{ .unit, .begin = d.begin, .end = d.end },
            .title = fix.title,
            .guess = fix.guess,
            .edits = mem.dupe(a, RenameEdit, &edits)
        });
    }
    out.items.sort_by(|x, y| => x.at.begin < y.at.begin);
    return out.to_owned_slice(a);
}

// LSP 的 textDocument/codeAction：changes 换成协议的写法
pub fn code_actions(
    an: *const Analysis, a: mem.Allocator, unit: u32, begin: u32, end: u32, enc: Encoding, kept: ?*Outlines = null
) []Action {
    const list = changes(an, a, unit, begin, end, kept);
    const out = mem.alloc(a, Action, list.len);
    for c, i in list, [0..) {
        var diags: ?[]protocol.Diagnostic = null;
        if (c.diag) |d| {
            const ds = mem.alloc(a, protocol.Diagnostic, 1);
            ds[0] = diagnostic(an, a, d, enc).!;
            diags = ds;
        }
        out[i] = .{
            .title = c.title,
            .kind = c.kind,
            .is_preferred = if (c.preferred) true else null,
            .diagnostics = diags,
            .edit = workspace_edit(an, a, c.edits, enc)
        };
    }
    return out;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "LSP 的查询：重构——给函数加文档注释的骨架；把选中的表达式抽成常量，短路的右边不抽" {
    const files = [_][2][]const u8{
        .{
            "app.bsl",
            "fn area(w: u32, h: u32) u32 {\n    return w * h + 1;\n}\n\npub fn main() void {\n    const ok = true and area(1, 2) > 0;\n    _ = ok;\n    _ = area(2, 3) * 2;\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "refactor", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    const b = f.pos(u, "fn area");
    const doc_actions = to_json(a, code_actions(f.an, a, u, b, b, .utf16));
    try #expect(doc_actions.index_of("Add a doc comment") != null
        and doc_actions.index_of("// \\n// @param w \\n// @param h \\n// @return \\n") != null);
    const e = f.pos(u, "area(2, 3)");
    const ex = to_json(a, code_actions(f.an, a, u, e, e + 10, .utf16));
    try #expect(ex.index_of("Extract into a constant 'value'") != null
        and ex.index_of("    const value = area(2, 3);\\n") != null
        and ex.index_of("\"newText\":\"value\"") != null);
    const s = f.pos(u, "area(1, 2)");
    try #expect(to_json(a, code_actions(f.an, a, u, s, s + 10, .utf16)).index_of("Extract") == null); // and 的右边：提前算就不短路了
}

test "LSP 的查询：拼错的名字的快速修复——换成最像的那个；是猜的，不当首选" {
    const files = [_][2][]const u8{
        .{
            "app.bsl",
            "const P = struct { width: u32 };\n\npub fn main() void {\n    const p = P{ .width = 2 };\n    _ = p.widht;\n    _ = p?.width;\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "spelling", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    const at = f.pos(u, "widht");
    const guess = to_json(a, code_actions(f.an, a, u, at, at + 5, .utf16));
    try #expect(guess.contains("\"title\":\"change to 'width'\"")
        and guess.contains("\"newText\":\"width\"")
        and !guess.contains("\"isPreferred\":true"));
    const sure_at = f.pos(u, "?.width");
    const sure = to_json(a, code_actions(f.an, a, u, sure_at, sure_at + 2, .utf16)); // 确定的改法（?. 改成 .）照旧是首选
    try #expect(sure.contains("\"newText\":\".\"") and sure.contains("\"isPreferred\":true"));
}

test "LSP 的查询：别的语言的写法带快速修复（&& 换成 and、let 换成 const）；fixes 给出这个文件里诊断带的全部改法" {
    const files = [_][2][]const u8{
        .{
            "app.bsl",
            "const P = struct { width: u32 };\n\npub fn main() void {\n    let p = P{ .width = 2 };\n    if (p.width == 2 && p.widht == 3) {}\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "foreign", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    const at = f.pos(u, "&&");
    const and_fix = to_json(a, code_actions(f.an, a, u, at, at + 2, .utf16));
    try #expect(and_fix.contains("\"title\":\"write 'and'\"")
        and and_fix.contains("\"newText\":\"and\"")
        and and_fix.contains("\"isPreferred\":true"));
    const all = fixes(f.an, a, u);
    try #expect(all.len == 3); // let、&&、widht，按位置排
    try #expect(all[0].title == "write 'const'" and all[0].edits[0].text == "const" and !all[0].guess);
    try #expect(all[1].title == "write 'and'" and all[1].at.begin == at and all[1].at.end == at + 2);
    try #expect(all[2].title == "change to 'width'" and all[2].guess);
}

test "LSP 的查询：不认识的名字的快速修复——别的模块里有的给“加上 import”：类型点名、函数换成带模块名的写法；是猜的，不当首选" {
    const files = [_][2][]const u8{
        .{
            "app.bsl",
            "pub fn main() void {\n    const d = Duration.from_ms(3);\n    const n = parse_int(i32, \"12\", 10) catch 0;\n    _ = d;\n    _ = n;\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "add-import", files[0..], "app.bsl");
    defer f.deinit();
    var kept = Outlines{ .a = testing.allocator() };
    defer kept.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    const all = fixes(f.an, a, u, &kept);
    try #expect(all.len == 2 and all[0].guess and all[0].title == "import 'Duration' from 'std.core.time'");
    try #expect(all[0].edits.len == 1 and all[0].edits[0].text == "import std.core.time.{Duration};\n\np");
    try #expect(all[1].edits.len == 2 and all[1].edits[1].text == "fmt.parse_int");
    const at = f.pos(u, "parse_int");
    const json = to_json(a, code_actions(f.an, a, u, at, at + 9, .utf16, &kept));
    try #expect(json.contains("import 'parse_int' from 'std.core.fmt'") and !json.contains("\"isPreferred\":true"));
}

//*
只看语法树和文字的查询（不靠检查的结果，程序有错也给）：折叠（textDocument/foldingRange）、选区扩大（textDocument/selectionRange）、
import 路径的链接（textDocument/documentLink）、一句里写着哪些调用（调试时挑着步入）。2026-12-14 对照成熟的语言插件补的（plan.md“插件对照成熟的语言插件补齐”一行）：
JetBrains 的 LSP 客户端和 VS Code 都按服务声明的能力接上，插件不用各写一份
*//

import std.core.mem;
import std.core.collections.{List, RawList, Set};
import std.lsp;
import std.lsp.{Encoding};
import std.lsp.protocol;
import basalt.syntax.ast;
import basalt.syntax.lexer.{Diags};
import basalt.syntax.parser;
import basalt.front.load.{no_unit};
import .analysis.{Analysis};

// 折叠：多行的块（函数体、类型的体、块、switch、多行的初始化）、连着的 // 注释和 //* … *// 文档块、连着的 import。
// 块折到收尾的 } 的上一行（} 留着看得见，同 C / Rust 的插件）；只有两行的（开头和收尾）不折
pub fn folding_ranges(an: *const Analysis, a: mem.Allocator, unit: u32) []protocol.FoldingRange {
    var out = Folds{ .a };
    const ix = an.lines_of(unit);
    var nodes: RawList(*ast.Node) = .{};
    defer nodes.deinit(a);
    const decls = an.prog.units.items[unit].module.decls;
    for d in decls { ast.walk(a, d, &nodes); }
    for n in nodes.items {
        const foldable = switch (n.data) {
            .block, .container_type, .interface_type, .switch_expr, .anon_init, .typed_init => true,
            else => false,
        };
        if (!foldable or n.span.end <= n.span.begin) continue;
        const first = ix.line_of(n.span.begin) - 1;
        const last = ix.line_of(n.span.end - 1) - 1; // 收尾的 } 那行
        if (last >= first + 2) out.add(first, last - 1, null);
    }
    // 连着的 import（中间没有别的声明）
    var i: usize = 0;
    while (i < decls.len) {
        if (decls[i].data != .import_decl) {
            i += 1;
            continue;
        }
        var j = i;
        while (j + 1 < decls.len and decls[j + 1].data == .import_decl) j += 1;
        const first = ix.line_of(decls[i].span.begin) - 1;
        const last = ix.line_of(decls[j].span.end - 1) - 1;
        if (last > first) out.add(first, last, "imports");
        i = j + 1;
    }
    // 注释：//* 到 *// 的文档块；连着两行以上的 // 注释
    var line: u32 = 1;
    const count = ix.count();
    while (line <= count) {
        const t = ix.line_text(line).trim_start();
        if (t.starts_with("//*")) {
            var end = line;
            while (end <= count and !ix.line_text(end).contains("*//")) end += 1;
            if (end > count) end = count;
            if (end > line) out.add(line - 1, end - 1, "comment");
            line = end + 1;
        } else if (t.starts_with("//")) {
            var end = line;
            while (end + 1 <= count) {
                const next = ix.line_text(end + 1).trim_start();
                if (!next.starts_with("//") or next.starts_with("//*")) break;
                end += 1;
            }
            if (end > line) out.add(line - 1, end - 1, "comment");
            line = end + 1;
        } else {
            line += 1;
        }
    }
    return out.list.to_owned_slice(a);
}

// 同样的行范围只要一个（函数体和它的块、类型和它的声明是同一段）
const Folds = struct {
    a: mem.Allocator,
    list: RawList(protocol.FoldingRange) = .{},
    seen: Set(u64) = .{},

    fn add(self: *Folds, first: u32, last: u32, kind: ?[]const u8) void {
        if (!self.seen.put(self.a, first as u64 << 32 | last)) return;
        self.list.push(self.a, .{ .start_line = first, .end_line = last, .kind });
    }
};

// 选区扩大（JetBrains 的 Extend Selection、VS Code 的 Expand Selection）：光标处的名字 → 包着它的一层层语法节点 → 整个文件。
// 每个位置给一串，从里往外经 parent 连着
pub fn selection_ranges(
    an: *const Analysis, a: mem.Allocator, unit: u32, offsets: []const u32, enc: Encoding
) []protocol.SelectionRange {
    var nodes: RawList(*ast.Node) = .{};
    defer nodes.deinit(a);
    for d in an.prog.units.items[unit].module.decls { ast.walk(a, d, &nodes); }
    const text = an.text_of(unit).bytes;
    const out = mem.alloc(a, protocol.SelectionRange, offsets.len);
    for off, k in offsets, [0..) {
        // 从外往里：整个文件、包着它的节点（大的在前）、光标处的名字
        var spans: RawList([2]u32) = .{};
        spans.push(a, .{ 0, text.len as u32 });
        var inside = List(*ast.Node).init(a);
        for n in nodes.items {
            if (n.span.begin <= off and off <= n.span.end and n.span.end > n.span.begin) inside.push(n);
        }
        inside.items.sort_by(|x, y| => (x.*.span.end - x.*.span.begin) > (y.*.span.end - y.*.span.begin));
        for n in inside.items { push_span(a, &spans, n.span.begin, n.span.end); }
        var b = off;
        var e = off;
        while (b > 0 and word_byte(text[b - 1])) b -= 1;
        while (e < text.len and word_byte(text[e])) e += 1;
        if (e > b) push_span(a, &spans, b, e);
        var parent: ?*const protocol.SelectionRange = null;
        for s, i in spans.items, [0..) {
            const r = protocol.SelectionRange{
                .range = an.range(.{ .unit, .begin = s[0], .end = s[1] }, enc),
                .parent
            };
            if (i + 1 == spans.items.len) {
                out[k] = r;
            } else {
                const cell = mem.create(a, protocol.SelectionRange);
                cell.* = r;
                parent = cell;
            }
        }
        inside.deinit();
        spans.deinit(a);
    }
    return out;
}

// 和上一段（外面那段）一样的不要，比它大的（语法树里偶尔有）也不要
fn push_span(a: mem.Allocator, spans: *RawList([2]u32), b: u32, e: u32) void {
    const outer = spans.items[^1];
    if (b < outer[0] or e > outer[1] or (b == outer[0] and e == outer[1])) return;
    spans.push(a, .{ b, e });
}

fn word_byte(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_' or c >= 0x80;
}

// import 的路径点了去它指的模块文件（std.io 去 std/io/index.bsl，.geo 去旁边的 geo.bsl）；C 头文件翻成的模块不给
pub fn document_links(an: *const Analysis, a: mem.Allocator, unit: u32, enc: Encoding) []protocol.DocumentLink {
    var out = List(protocol.DocumentLink).init(a);
    for imp in an.prog.units.items[unit].imports.items {
        const target = imp.target.unit;
        if (target == no_unit or an.prog.units.items[target].is_c) continue;
        const ps = imp.decl.path_span;
        const path = an.path_of(target);
        out.push(.{
            .range = an.range(.{ .unit, .begin = ps.begin, .end = ps.end }, enc),
            .target = lsp.path_to_uri(a, path).!,
            .tooltip = path
        });
    }
    return out.to_owned_slice();
}

/// 第 line 行（从 1 数）那一句里写着的调用：函数、方法的名字，照写的先后，一样的只要一个。里面的块、lambda 的体不算（那是别的句子）。
/// 停在那一行时挑着步入（调试器的 step_into）的候选
pub fn calls_at(a: mem.Allocator, source: []const u8, line: u32) []const []const u8 {
    var at: usize = 0;
    for _ in [1..#max(line, 1)) { at += (source[at..].index_of("\n") ?? return &.{}) + 1; }
    while (at < source.len and (source[at] == ' ' or source[at] == '\t')) at += 1;
    var diags = Diags{ .a };
    defer diags.deinit();
    const m = parser.parse(a, source, &diags);
    @allow(.deinit) // 从 a 分配
    var out: RawList([]const u8) = .{};
    var best: ?*ast.Node = null; // 装着这一行开头的最小的一句
    for d in m.decls {
        if (d.span.begin as usize > at or d.span.end as usize < at) continue;
        var nodes: RawList(*ast.Node) = .{};
        ast.walk(a, d, &nodes);
        for n in nodes.items {
            if (n.data != .block) continue;
            for x in n.data.block.stmts {
                if (x.span.begin as usize > at or x.span.end as usize < at) continue;
                if (best == null or x.span.end - x.span.begin <= best.span.end - best.span.begin) best = x;
            }
        }
        nodes.deinit(a);
    }
    collect_calls(a, best ?? return &.{}, &out);
    return out.items;
}

fn collect_calls(a: mem.Allocator, n: *ast.Node, out: *RawList([]const u8)) void {
    if (n.data == .block or n.data == .lambda) return;
    if (n.data is .call c) {
        const name = switch (c.callee.data) { .ident => |x| x, .field => |f| f.name, else => "" };
        if (name.len != 0 and !out.items.contains(name)) out.push(a, name);
    }
    var kids: RawList(*ast.Node) = .{};
    defer kids.deinit(a);
    ast.children(a, n, &kids);
    for k in kids.items { collect_calls(a, k, out); }
}

import std.core.testing;

test "挑着步入的候选：停着的那一句里的调用，照写的先后；套着的块、lambda 里的不算" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const code = "fn f() void {\n    const x = draw(size(4), tint(c.shade(), 7),\n        name);\n    if (ready(x)) {\n        go(x);\n    }\n    xs.sort_by(|p, q| => less(p, q));\n}\n";
    const at: Fn(u32) []const []const u8 = |line| => calls_at(arena.allocator(), code, line);
    const draw = at(2);
    try #expect(draw.len == 4 and draw[0] == "draw" and draw[1] == "size" and draw[2] == "tint" and draw[3] == "shade");
    try #expect(at(4).len == 1 and at(4)[0] == "ready" and at(5).len == 1 and at(5)[0] == "go");
    try #expect(at(7).len == 1 and at(7)[0] == "sort_by" and at(99).len == 0);
}

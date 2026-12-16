//*
LSP 的查询（同 C++ 版 compiler/daemon/queries.cpp）：悬停、跳转、找引用、改名、语义着色、类型提示查分析时记的索引
（sema/code_index.bsl）；大纲、参数提示、代码动作看语法树。结果是 std.lsp 的协议类型，从调用的人给的分配器分配
（多半是请求的 arena）；位置按 enc 换算。泛型实例、贴进来的 fn 里同一处会记几次：取第一个、去重。
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.fmt;
import std.core.json;
import std.core.collections.{List, HashMap, Set};
import std.lsp;
import std.lsp.{Encoding};
import ..syntax.ast;
import ..syntax.doc;
import ..syntax.lexer;
import ..sema.checker.{Span, Diag, warning_kind, warning_kinds};
import ..sema.code_index.{Ref, Decl, SymbolKind};
import ..sema.types;
import .analysis.{Analysis, diagnostic};
import .lang_docs;

import std.lsp.protocol;

// 光标落在 [begin, end] 里（名字的末尾也算：光标常停在名字后面）
fn covers(s: Span, unit: u32, offset: u32) bool {
    return s.unit == unit and s.begin <= offset and offset <= s.end;
}

fn width(s: Span) u32 {
    return s.end - s.begin;
}

// 光标处最里面的那个名字的引用；光标在声明上时借一个指到它的（悬停、跳转、找引用、改名在声明上和在用处一样）
pub fn ref_at(an: *const Analysis, unit: u32, offset: u32) ?*const Ref {
    var best: ?*const Ref = null;
    for (an.index.refs.items) |*r| {
        if (covers(r.use, unit, offset) and (best == null or width(r.use) < width(best.?.use))) best = r;
    }
    if (best != null) return best;
    for (an.index.refs.items) |*r| {
        if (r.decl.end > r.decl.begin and covers(r.decl, unit, offset) and (best == null or width(r.decl) < width(best.?.decl))) best = r;
    }
    return best;
}

// 光标处的声明（没人用到的也有：索引的 decls）
fn decl_entry_at(an: *const Analysis, unit: u32, offset: u32) ?*const Decl {
    var best: ?*const Decl = null;
    for (an.index.decls.items) |*d| {
        if (covers(d.name, unit, offset) and (best == null or width(d.name) < width(best.?.name))) best = d;
    }
    return best;
}

pub fn kind_word(k: SymbolKind) []const u8 {
    return switch (k) {
        .local => "local",
        .param => "param",
        .constant => "const",
        .variable => "var",
        .function, .method => "fn",
        .field => "field",
        .struct_ => "struct",
        .enum_ => "enum",
        .union_ => "union",
        .interface_ => "interface",
        .type => "type",
        .enum_member => "enum member",
        .module => "module",
        .type_param => "type parameter",
        .operator => "operator",
    };
}

// ---------------------------------------------------------------- 函数的声明、文档

// 模块里的函数声明（顶层的、结构体 / 枚举 / 联合里的方法、接口里的方法）：fn_decl 的节点（节点的 span 是整个声明）
fn fn_nodes(an: *const Analysis, a: mem.Allocator, unit: u32) []*ast.Node {
    var out: List(*ast.Node) = .{};
    collect_fns(a, an.prog.units.items[unit].module.decls, &out);
    return out.to_owned_slice(a).!;
}

fn collect_fns(a: mem.Allocator, decls: []*ast.Node, out: *List(*ast.Node)) void {
    for (decls) |n| {
        switch (n.data) {
            .fn_decl => out.push(a, n).!,
            .var_decl => |v| {
                const val = v.value orelse continue;
                switch (val.data) {
                    .container_type => |c| collect_fns(a, c.decls, out),
                    .interface_type => |i| collect_fns(a, i.methods, out),
                    else => {},
                }
            },
            else => {},
        }
    }
}

// 名字在 decl 的那个函数
pub fn fn_named_at(an: *const Analysis, a: mem.Allocator, decl: Span) ?*ast.Node {
    if (!an.known(decl)) return null;
    for (fn_nodes(an, a, decl.unit)) |n| {
        if (n.data.fn_decl.name_span.begin == decl.begin) return n;
    }
    return null;
}

// 参数 decl 所在的函数（参数的文档在函数的 @param 里）
fn fn_of_param(an: *const Analysis, a: mem.Allocator, decl: Span) ?*ast.Node {
    for (fn_nodes(an, a, decl.unit)) |n| {
        for (n.data.fn_decl.params) |p| {
            if (p.span.begin <= decl.begin and decl.begin < p.span.end) return n;
        }
    }
    return null;
}

fn fn_named(an: *const Analysis, a: mem.Allocator, unit: u32, name: []const u8) ?*ast.Node {
    for (fn_nodes(an, a, unit)) |n| {
        if (n.data.fn_decl.name == name) return n;
    }
    return null;
}

// 带参数名字的签名（pub fn area(w: u32, h: u32) u32）
pub fn signature_of(an: *const Analysis, a: mem.Allocator, n: *ast.Node, params: ?*List([2]u32)) []u8 {
    return doc.fn_signature(a, an.text_of(unit_of_node(an, n)).bytes, n.data.fn_decl, params);
}

// 函数节点在哪个模块（fn_nodes 给的节点都在 decl 的模块里：调的人知道；这里按名字的位置找回来）
fn unit_of_node(an: *const Analysis, n: *ast.Node) u32 {
    for (an.prog.units.items, 0..) |u, i| {
        const t = u.text;
        const fd = n.data.fn_decl;
        if (fd.name_span.end <= t.len and t[fd.name_span.begin..fd.name_span.end] == fd.name and owns(u.module.decls, n)) return i as u32;
    }
    return 0;
}

fn owns(decls: []*ast.Node, n: *ast.Node) bool {
    for (decls) |d| {
        if (d == n) return true;
        if (d.data == .var_decl) {
            if (d.data.var_decl.value) |val| {
                switch (val.data) {
                    .container_type => |c| if (owns(c.decls, n)) return true,
                    .interface_type => |i| if (owns(i.methods, n)) return true,
                    else => {},
                }
            }
        }
    }
    return false;
}

// 声明的文档：参数的在函数的 @param 里，模块的是文件开头的 //* … *//，局部变量不带
pub fn doc_of(an: *const Analysis, a: mem.Allocator, decl: Span, kind: SymbolKind, name: []const u8) []const u8 {
    if (!an.known(decl)) return "";
    const lines = an.lines_of(decl.unit);
    switch (kind) {
        .param => {
            const n = fn_of_param(an, a, decl) orelse return "";
            const d = doc.doc_before(a, &lines, n.span.begin) orelse return "";
            return if (d.param(name)) |t| t.text else "";
        },
        .local => return "",
        .module => return if (doc.module_doc(a, &lines)) |d| d.markdown(a) else "",
        else => return if (doc.doc_before(a, &lines, decl.begin)) |d| d.markdown(a) else "",
    }
}

// ---------------------------------------------------------------- 悬停、跳转、找引用

pub fn hover(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, enc: Encoding) ?protocol.Hover {
    if (lang_name_at(an, unit, offset)) |ln| { // 编译器自带的 @属性、#内建：文档里那一行
        const shown = fmt.alloc_print(a, $"```basalt\n{if (ln.attr) "@" else "#"}{ln.doc.name}\n```\n---\n{ln.doc.text}\n\n（docs/syntax.md 第 {ln.doc.line} 行）").!;
        return .{ .contents = .{ .markup_content = .{ .kind = "markdown", .value = shown } }, .range = an.range(ln.span, enc) };
    }
    var text: []const u8 = "";
    var docs: []const u8 = "";
    var at = Span{};
    var expanded: []const u8 = ""; // 值的类型的轮廓（同 TS 悬停时的展开）：枚举的成员、结构体的字段、方法
    var self = HoverSelf{}; // 悬停的这个名字的声明
    var of_type = Span{}; // 值的类型的声明
    var regions: List(Span) = .{}; // 悬停的文字照着的源码（名字的种类、去处从里面来）
    const outcome: ?protocol.Hover = finish: {
        if (ref_at(an, unit, offset)) |r| {
            text = r.detail;
            at = if (covers(r.use, unit, offset)) r.use else r.decl; // 在声明上时借的引用：范围是声明
            self = .{ .decl = r.decl, .kind = r.kind, .is_mut = r.is_mut };
            of_type = r.of_type;
            if (r.kind == .function or r.kind == .method) {
                if (fn_named_at(an, a, r.decl)) |n| {
                    text = doc.fn_signature(a, an.text_of(r.decl.unit).bytes, n.data.fn_decl, null);
                    regions.push(a, fn_header(n, r.decl.unit)).!;
                }
            }
            if (is_type_kind(r.kind)) {
                if (type_outline(an, a, r.decl)) |o| {
                    text = o;
                    outline_regions(an, a, r.decl, &regions);
                }
            } else if (r.of_type.end > r.of_type.begin) {
                expanded = type_outline(an, a, r.of_type) orelse "";
                if (expanded.len != 0) outline_regions(an, a, r.of_type, &regions);
            }
            docs = doc_of(an, a, r.decl, r.kind, an.span_text(at));
        } else if (decl_entry_at(an, unit, offset)) |d| { // 没人用到的声明
            const name = an.span_text(d.name);
            text = fmt.alloc_print(a, $"{kind_word(d.kind)} {name}").!;
            at = d.name;
            self = .{ .decl = d.name, .kind = d.kind, .is_mut = d.is_mut };
            if (d.kind == .function or d.kind == .method) {
                if (fn_named_at(an, a, d.name)) |n| {
                    text = doc.fn_signature(a, an.text_of(d.name.unit).bytes, n.data.fn_decl, null);
                    regions.push(a, fn_header(n, d.name.unit)).!;
                }
            }
            if (is_type_kind(d.kind)) {
                if (type_outline(an, a, d.name)) |o| {
                    text = o;
                    outline_regions(an, a, d.name, &regions);
                }
            }
            docs = doc_of(an, a, d.name, d.kind, name);
        } else { // 别的表达式：最里面的那个的类型
            var best: ?usize = null;
            for (an.index.types.items, 0..) |t, i| {
                if (covers(t.span, unit, offset) and (best == null or width(t.span) < width(an.index.types.items[best.?].span))) best = i;
            }
            const i = best orelse break :finish null;
            text = an.index.types.items[i].ty;
            at = an.index.types.items[i].span;
        }
        var md: List(u8) = .{};
        md.append_slice(a, fmt.alloc_print(a, $"```basalt\n{text}\n```").!).!;
        if (docs.len != 0) md.append_slice(a, fmt.alloc_print(a, $"\n---\n{docs}").!).!;
        if (expanded.len != 0) md.append_slice(a, fmt.alloc_print(a, $"\n---\n```basalt\n{expanded}\n```").!).!;
        hover_names(an, a, &md, fmt.alloc_print(a, $"{text}\n{expanded}").!, regions.items, of_type, self, enc);
        break :finish .{ .contents = .{ .markup_content = .{ .kind = "markdown", .value = md.to_owned_slice(a).! } }, .range = an.range(at, enc) };
    };
    regions.deinit(a);
    return outcome;
}

// 悬停的文字里写到的名字：Markdown 的链接引用定义（渲染时不显示，VS Code 照旧），[名字]: 去处 "种类 修饰…"。
// 种类、修饰同语义着色（semantic_legend；同 semantic_tokens 按用到的地方、声明的地方记），去处是声明：file:///…#L行,列（从 1 数），
// 同一个名字指两处的写 <>。JetBrains 的插件读出来，签名、轮廓按编辑器的语义着色上色、名字照编辑器里 Ctrl+单击的规则做成链接
// （用户 2026-12-14 要的：悬停的着色、跳转和编辑器里一样，同 TS 的悬停）；种类对不上的同名的不写（分不清是哪个）。
// 名字从 regions 里用到的、声明的来，加上值的类型（of_type）和悬停的名字自己（带 declaration）；
// [basalt.declaration] 是悬停的名字自己的声明（插件的“去源码”、弹窗底下写的位置）
fn hover_names(an: *const Analysis, a: mem.Allocator, md: *List(u8), shown: []const u8, regions: []const Span, of_type: Span, self: HoverSelf, enc: Encoding) void {
    var names: List(HoverName) = .{};
    const has_self = an.known(self.decl) and self.decl.end > self.decl.begin;
    if (has_self) add_name(a, &names, shown, an.span_text(self.decl), self.decl, token_type(self.kind), token_mods(self.kind, self.is_mut) | m_declaration);
    for (an.index.refs.items) |r| {
        const mods = token_mods(r.kind, r.is_mut);
        if (in_regions(regions, r.use)) add_name(a, &names, shown, an.span_text(r.use), r.decl, token_type(r.kind), mods);
        if (r.decl.end > r.decl.begin and in_regions(regions, r.decl)) add_name(a, &names, shown, an.span_text(r.decl), r.decl, token_type(r.kind), mods | m_declaration);
    }
    for (an.index.decls.items) |d| {
        if (in_regions(regions, d.name)) add_name(a, &names, shown, an.span_text(d.name), d.name, token_type(d.kind), token_mods(d.kind, d.is_mut) | m_declaration);
    }
    if (an.known(of_type) and of_type.end > of_type.begin) {
        const k = kind_of_decl(an, of_type);
        add_name(a, &names, shown, an.span_text(of_type), of_type, token_type(k), token_mods(k, false));
    }
    var first = true;
    if (has_self) emit_name(an, a, md, &first, "basalt.declaration", self.decl, true, "", enc);
    const legend = semantic_legend();
    const bits = [_]u32{ m_declaration, m_readonly, m_constant }; // 同 token_modifiers 的顺序
    for (names.items) |n| {
        if (n.many_kinds) continue;
        var title: List(u8) = .{};
        title.append_slice(a, legend.token_types[n.ty]).!;
        for (legend.token_modifiers, 0..) |m, i| {
            if (n.mods & bits[i] != 0) {
                title.push(a, ' ').!;
                title.append_slice(a, m).!;
            }
        }
        emit_name(an, a, md, &first, n.name, n.decl, !n.many_decls and an.known(n.decl), title.items, enc);
        title.deinit(a);
    }
    names.deinit(a);
}

const HoverSelf = struct { decl: Span = .{}, kind: SymbolKind = .local, is_mut: bool = false };

const HoverName = struct { name: []const u8, decl: Span, ty: u32, mods: u32, many_decls: bool = false, many_kinds: bool = false };

// 记一个名字（shown 里写着的才记）；同名的先记的为准，种类、去处对不上的记下来
fn add_name(a: mem.Allocator, out: *List(HoverName), shown: []const u8, name: []const u8, decl: Span, ty: u32, mods: u32) void {
    if (!has_word(shown, name)) return;
    for (out.items) |*n| {
        if (n.name != name) continue;
        if (n.ty != ty) n.many_kinds = true;
        if (n.decl.unit != decl.unit or n.decl.begin != decl.begin) n.many_decls = true;
        return;
    }
    out.push(a, .{ .name, .decl, .ty, .mods }).!;
}

fn emit_name(an: *const Analysis, a: mem.Allocator, md: *List(u8), first: *bool, label: []const u8, decl: Span, located: bool, title: []const u8, enc: Encoding) void {
    var dest: []const u8 = "<>";
    if (located) {
        if (lsp.path_to_uri(a, an.path_of(decl.unit))) |uri| {
            const p = an.position(decl.unit, decl.begin, enc);
            dest = fmt.alloc_print(a, $"{uri}#L{p.line + 1},{p.character + 1}").!;
        } else |_| {}
    }
    md.append_slice(a, if (first.*) "\n\n" else "\n").!;
    first.* = false;
    if (title.len == 0) {
        md.append_slice(a, fmt.alloc_print(a, $"[{label}]: {dest}").!).!;
    } else {
        md.append_slice(a, fmt.alloc_print(a, $"[{label}]: {dest} \"{title}\"").!).!;
    }
}

fn in_regions(regions: []const Span, s: Span) bool {
    for (regions) |g| {
        if (s.unit == g.unit and g.begin <= s.begin and s.end <= g.end) return true;
    }
    return false;
}

// 声明 decl 的种类（值的类型的声明：指到它的引用、没人用的声明里找；找不到当类型）
fn kind_of_decl(an: *const Analysis, decl: Span) SymbolKind {
    for (an.index.refs.items) |r| {
        if (r.decl.unit == decl.unit and r.decl.begin == decl.begin) return r.kind;
    }
    for (an.index.decls.items) |d| {
        if (d.name.unit == decl.unit and d.name.begin == decl.begin) return d.kind;
    }
    return .type;
}

// text 里有没有单独的一个词 name（前后不是名字里的字符）
fn has_word(text: []const u8, name: []const u8) bool {
    if (name.len == 0) return false;
    var from: usize = 0;
    while (from + name.len <= text.len) {
        const i = from + (text[from..].index_of(name) orelse return false);
        const before_ok = i == 0 or !ascii.is_ident(text[i - 1]);
        const after_ok = i + name.len == text.len or !ascii.is_ident(text[i + name.len]);
        if (before_ok and after_ok) return true;
        from = i + 1;
    }
    return false;
}

// 函数的签名在源码里的范围（到函数体前）
fn fn_header(n: *const ast.Node, unit: u32) Span {
    const end = if (n.data.fn_decl.body) |b| b.span.begin else n.span.end;
    return .{ .unit, .begin = n.span.begin, .end };
}

// 类型的轮廓（type_outline）照着的源码：声明头（到 { 为止）、字段、方法的签名（不含方法体：方法体里同名的局部变量不算）
fn outline_regions(an: *const Analysis, a: mem.Allocator, decl: Span, out: *List(Span)) void {
    if (!an.known(decl)) return;
    const node = type_node(an.prog.units.items[decl.unit].module.decls, decl.begin) orelse return;
    const value = node.data.var_decl.value orelse return;
    const text = an.text_of(decl.unit).bytes;
    const brace = text[value.span.begin..value.span.end].index_of("{") orelse return;
    out.push(a, .{ .unit = decl.unit, .begin = node.span.begin, .end = (value.span.begin + brace + 1) as u32 }).!;
    switch (value.data) {
        .container_type => |ct| {
            for (ct.fields) |f| {
                const end = if (f.value) |v| v.span.end else if (f.ty) |t| t.span.end else f.span.end;
                out.push(a, .{ .unit = decl.unit, .begin = f.span.begin, .end }).!;
            }
            for (ct.decls) |d| {
                if (d.data == .fn_decl) out.push(a, fn_header(d, decl.unit)).!;
            }
        },
        .interface_type => |it| {
            for (it.methods) |m| out.push(a, fn_header(m, decl.unit)).!;
        },
        else => {},
    }
}

// 一个类型的内存布局（悬停时写在轮廓里）：头一行“大小、对齐（按哪个目标）”，结构体的字段各一句“偏移、大小”（按源码里字段的先后）；
// 同 #size_of / #offset_of 按分析的目标算。泛型的模板（没有具体的类型）、按位紧排的字段不写
const TypeLayout = struct { head: []const u8, fields: []const []const u8 };

fn layout_of(an: *const Analysis, a: mem.Allocator, decl: Span) ?TypeLayout {
    if (decl.unit >= an.w.mods.len) return null;
    const m = &an.w.mods[decl.unit];
    const i = m.syms.get(an.span_text(decl)) orelse return null;
    const t = m.symbols.items[i].ty orelse return null;
    const lay = &an.tt.layout;
    const size = types.type_size(lay, t);
    const head = fmt.alloc_print(a, $"{size} byte{if (size == 1) "" else "s"}, align {types.type_align(lay, t)} ({an.w.opts.target.name()})").!;
    if (t.data != .struct_) return .{ .head, .fields = &.{} };
    const st = t.data.struct_;
    const notes = mem.alloc(a, []const u8, st.fields.items.len).!;
    for (st.fields.items, 0..) |f, k| {
        notes[k] = if (st.backing != null) fmt.alloc_print(a, $"bits {st.bit_offset.items[k]}…").! else fmt.alloc_print(a, $"@{types.field_offset(lay, st, k)}, {types.type_size(lay, f.ty)}").!;
    }
    return .{ .head, .fields = notes };
}

// 悬停时出轮廓的：.type 是类型构造器（const Hmac(H: type) = struct { … }）和别名，别名没有容器体、type_outline 给 null，照旧显示原来的文字
fn is_type_kind(k: SymbolKind) bool {
    return k == .struct_ or k == .enum_ or k == .union_ or k == .interface_ or k == .type;
}

// 一个类型展开成的轮廓（悬停用）：声明头照源码，字段 / 枚举的成员 / 联合的变体照源码（名字到值或者类型的结尾），
// 方法写签名（同大纲）；超过 max 行的截断、说还有几个。decl 是类型的名字；找不到声明（编译器造的类型）是 null
fn type_outline(an: *const Analysis, a: mem.Allocator, decl: Span) ?[]const u8 {
    if (!an.known(decl)) return null;
    const node = type_node(an.prog.units.items[decl.unit].module.decls, decl.begin) orelse return null;
    const vd = node.data.var_decl;
    const value = vd.value orelse return null;
    const text = an.text_of(decl.unit).bytes;
    const brace = text[value.span.begin..value.span.end].index_of("{") orelse return null;
    var lines: List([]const u8) = .{};
    const outcome: ?[]const u8 = finish: {
        switch (value.data) {
            .container_type => |ct| {
                for (ct.fields) |f| {
                    const end = if (f.value) |v| v.span.end else if (f.ty) |t| t.span.end else f.span.end;
                    lines.push(a, fmt.alloc_print(a, $"{text[f.span.begin..end]},").!).!;
                }
                for (ct.decls) |d| {
                    if (d.data == .fn_decl) lines.push(a, doc.fn_signature(a, text, d.data.fn_decl, null)).!;
                }
            },
            .interface_type => |it| {
                for (it.methods) |m| lines.push(a, doc.fn_signature(a, text, m.data.fn_decl, null)).!;
            },
            else => break :finish null,
        }
        const max = 40;
        var out: List(u8) = .{};
        const lay = layout_of(an, a, decl); // 大小、对齐、字段的偏移（同 rust-analyzer 的悬停）
        if (lay) |l| out.append_slice(a, fmt.alloc_print(a, $"// {l.head}\n").!).!;
        out.append_slice(a, text[node.span.begin .. value.span.begin + brace + 1]).!; // pub const Color = enum(u8) {
        for (lines.items[0..#min(lines.items.len, max)], 0..) |l, i| {
            const note: []const u8 = if (lay != null and i < lay.?.fields.len and lay.?.fields[i].len != 0) fmt.alloc_print(a, $"  // {lay.?.fields[i]}").! else "";
            out.append_slice(a, fmt.alloc_print(a, $"\n    {l}{note}").!).!;
        }
        if (lines.items.len > max) out.append_slice(a, fmt.alloc_print(a, $"\n    // … {lines.items.len - max} more").!).!;
        out.append_slice(a, "\n}").!;
        break :finish out.to_owned_slice(a).!;
    };
    lines.deinit(a);
    return outcome;
}

// 名字从 name_at 起的类型声明（const X = struct / enum / union / interface { … }；套在类型里的也找）
fn type_node(decls: []*ast.Node, name_at: u32) ?*ast.Node {
    for (decls) |d| {
        if (d.data != .var_decl) continue;
        const vd = d.data.var_decl;
        if (vd.name_span.begin == name_at) return d;
        const v = vd.value orelse continue;
        if (v.data == .container_type) {
            if (type_node(v.data.container_type.decls, name_at)) |n| return n;
        }
    }
    return null;
}

// 光标处的名字指的声明：在用到的地方就是它的声明，在声明上就是这个声明
pub fn decl_at(an: *const Analysis, unit: u32, offset: u32) ?Span {
    if (ref_at(an, unit, offset)) |r| return if (an.known(r.decl)) r.decl else null;
    if (decl_entry_at(an, unit, offset)) |d| {
        if (d.kind != .module) return d.name; // 没人用到的声明：就是它自己
    }
    return null;
}

pub fn definition(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, enc: Encoding) ?protocol.Location {
    if (lang_name_at(an, unit, offset)) |ln| return lang_location(an, a, ln.doc);
    const d = decl_at(an, unit, offset) orelse return null;
    return an.location(a, d, enc).!;
}

// 光标所在的编译器自带的 @属性 / #内建（lang_docs 里有出处的；库定义的属性不算，走索引）
const LangName = struct { attr: bool, doc: lang_docs.Doc, span: Span };

fn lang_name_at(an: *const Analysis, unit: u32, offset: u32) ?LangName {
    const t = an.prog.units.items[unit].text;
    var at = #min(offset as usize, t.len);
    if (at < t.len and (t[at] == '@' or t[at] == '#')) at += 1; // 光标在 @ / # 上
    var b = at;
    while (b > 0 and ascii.is_ident(t[b - 1])) b -= 1;
    var e = at;
    while (e < t.len and ascii.is_ident(t[e])) e += 1;
    if (b == 0 or e == b or (t[b - 1] != '@' and t[b - 1] != '#')) return null;
    const attr = t[b - 1] == '@';
    if (attr and e < t.len and t[e] == '.') return null; // @orm.column：库定义的属性
    const d = lang_docs.find(if (attr) lang_docs.attributes[0..] else lang_docs.builtins[0..], t[b..e]) orelse return null;
    return .{ .attr, .doc = d, .span = .{ .unit, .begin = (b - 1) as u32, .end = e as u32 } };
}

// 文档里那一行：工具链的 std 的上一级的 docs/syntax.md（编译器的仓库里是；发布的包里没有文档时不跳）
fn lang_location(an: *const Analysis, a: mem.Allocator, d: lang_docs.Doc) ?protocol.Location {
    if (an.prog.std_root.len == 0) return null;
    const path = fmt.alloc_print(a, $"{io.path.parent(an.prog.std_root)}/docs/syntax.md").!;
    if (!io.exists(io.blocking(), path)) return null;
    const pos = protocol.Position{ .line = d.line - 1, .character = 0 };
    return .{ .uri = lsp.path_to_uri(a, path).!, .range = .{ .start = pos, .end = pos } };
}

// 用到 decl 的地方（去重），include_decl 时声明在最前
pub fn uses_of(an: *const Analysis, a: mem.Allocator, decl: Span, include_decl: bool) []Span {
    var out: List(Span) = .{};
    var seen: Set(u64) = .{};
    if (include_decl) {
        out.push(a, decl).!;
        _ = seen.put(a, key(decl)).!;
    }
    for (an.index.refs.items) |r| {
        if (r.decl.unit == decl.unit and r.decl.begin == decl.begin and !seen.put(a, key(r.use)).!) out.push(a, r.use).!; // put 给的是原来有没有
    }
    const exit_value: []Span = out.to_owned_slice(a).!;
    seen.deinit(a);
    return exit_value;
}

fn key(s: Span) u64 {
    return (s.unit as u64) << 32 | s.begin as u64;
}

pub fn references(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, include_decl: bool, enc: Encoding) []protocol.Location {
    const decl = decl_at(an, unit, offset) orelse return &.{};
    var out: List(protocol.Location) = .{};
    for (uses_of(an, a, decl, include_decl)) |s| out.push(a, an.location(a, s, enc).!).!;
    return out.to_owned_slice(a).!;
}

// ---------------------------------------------------------------- 参数提示

// cur 是文档现在的文字（可能比分析新），offset 在它里面；analyzed 是分析里这个文档的模块
pub fn signature_help(an: *const Analysis, a: mem.Allocator, analyzed: ?u32, cur: []const u8, offset0: u32, enc: Encoding) ?protocol.SignatureHelp {
    // 光标往前找没配对的 (：同一层的逗号数就是第几个参数（字符串里的括号不管：少见，错了只是提示不准）
    var depth: u32 = 0;
    var commas: u32 = 0;
    var open: ?u32 = null;
    var i = #min(offset0 as usize, cur.len) as u32;
    while (i > 0) : (i -= 1) {
        const c = cur[i - 1];
        if (c == ')' or c == ']' or c == '}') {
            depth += 1;
        } else if (c == '(' or c == '[' or c == '{') {
            if (depth == 0) {
                if (c == '(') open = i - 1;
                break;
            }
            depth -= 1;
        } else if (c == ',' and depth == 0) {
            commas += 1;
        } else if (c == ';' and depth == 0) {
            break;
        }
    }
    var e = open orelse return null;
    while (e > 0 and cur[e - 1] == ' ') e -= 1;
    var b = e;
    while (b > 0 and ascii.is_ident(cur[b - 1])) b -= 1;
    if (b == e) return null;
    const name = cur[b..e];
    // 被调的函数：最近一次分析里这个位置的引用；编辑着位置变了的话按名字找（先找这个文件里的）
    var node: ?*ast.Node = null;
    if (analyzed) |u| {
        if (an.text_of(u).bytes == cur) {
            if (ref_at(an, u, b)) |r| node = fn_named_at(an, a, r.decl);
        }
        if (node == null) node = fn_named(an, a, u, name);
    }
    var k: u32 = 0;
    while (node == null and k < an.unit_count()) : (k += 1) node = fn_named(an, a, k, name);
    const n = node orelse return null;
    const fd = n.data.fn_decl;
    const unit = unit_of_node(an, n);
    var ranges: List([2]u32) = .{};
    const label = doc.fn_signature(a, an.text_of(unit).bytes, fd, &ranges);
    const lines = an.lines_of(unit);
    const d = doc.doc_before(a, &lines, n.span.begin);
    var params: List(protocol.ParameterInformation) = .{};
    for (fd.params, 0..) |p, j| {
        var info = protocol.ParameterInformation{ .label = .{ .value1 = .{ enc.count(label[0..ranges.items[j][0]]), enc.count(label[0..ranges.items[j][1]]) } } };
        if (d) |dc| {
            if (dc.param(p.name)) |t| info.documentation = .{ .markup_content = .{ .kind = "markdown", .value = t.text } };
        }
        params.push(a, info).!;
    }
    var active = commas;
    if (b > 0 and cur[b - 1] == '.' and fd.params.len != 0 and fd.params[0].name == "self") active += 1; // x.f(…)：self 已经给了
    var sig = protocol.SignatureInformation{ .label, .parameters = params.to_owned_slice(a).! };
    if (d) |dc| {
        var md: List(u8) = .{};
        md.append_slice(a, dc.summary).!;
        if (dc.body.len != 0) md.append_slice(a, fmt.alloc_print(a, $"\n\n{dc.body}").!).!;
        if (dc.first("return")) |r| md.append_slice(a, fmt.alloc_print(a, $"\n\n**Returns** {r.text}").!).!;
        sig.documentation = .{ .markup_content = .{ .kind = "markdown", .value = md.to_owned_slice(a).! } };
    }
    const sigs = mem.alloc(a, protocol.SignatureInformation, 1).!;
    sigs[0] = sig;
    const exit_value: ?protocol.SignatureHelp = .{ .signatures = sigs, .active_signature = 0, .active_parameter = active };
    ranges.deinit(a);
    return exit_value;
}

// ---------------------------------------------------------------- 大纲

fn symbol(an: *const Analysis, unit: u32, name: []const u8, kind: protocol.SymbolKind, whole: ast.Span, sel0: ast.Span, kids: []const protocol.DocumentSymbol, enc: Encoding) protocol.DocumentSymbol {
    const sel = if (sel0.begin < whole.begin or sel0.end > whole.end) whole else sel0;
    return .{
        .name = if (name.len == 0) "_" else name,
        .kind,
        .range = an.range(.{ .unit, .begin = whole.begin, .end = whole.end }, enc),
        .selection_range = an.range(.{ .unit, .begin = sel.begin, .end = sel.end }, enc),
        .children = if (kids.len == 0) null else kids,
    };
}

fn decl_symbols(an: *const Analysis, a: mem.Allocator, unit: u32, decls: []*ast.Node, in_type: bool, enc: Encoding) []protocol.DocumentSymbol {
    var out: List(protocol.DocumentSymbol) = .{};
    for (decls) |n| {
        switch (n.data) {
            .fn_decl => |f| out.push(a, symbol(an, unit, f.name, if (in_type) .method else .function, n.span, f.name_span, &.{}, enc)).!,
            .test_decl => |t| {
                const word = if (t.is_bench) "bench" else if (t.is_fuzz) "fuzz" else "test";
                out.push(a, symbol(an, unit, fmt.alloc_print(a, $"{word} \"{t.name}\"").!, .function, n.span, t.name_span, &.{}, enc)).!;
            },
            .var_decl => |v| {
                if (v.name.len == 0) continue;
                const val: ?*ast.Node = v.value;
                if (val != null and val.?.data == .container_type) {
                    const c = val.?.data.container_type;
                    var kids: List(protocol.DocumentSymbol) = .{};
                    for (c.fields) |f| kids.push(a, symbol(an, unit, f.name, if (c.kind == .enum_) .enum_member else .field, f.span, f.span, &.{}, enc)).!;
                    kids.append_slice(a, decl_symbols(an, a, unit, c.decls, true, enc)).!;
                    out.push(a, symbol(an, unit, v.name, if (c.kind == .enum_) .enum_ else .struct_, n.span, v.name_span, kids.to_owned_slice(a).!, enc)).!;
                } else if (val != null and val.?.data == .interface_type) {
                    var kids: List(protocol.DocumentSymbol) = .{};
                    for (val.?.data.interface_type.methods) |m| kids.push(a, symbol(an, unit, m.data.fn_decl.name, .method, m.span, m.data.fn_decl.name_span, &.{}, enc)).!;
                    out.push(a, symbol(an, unit, v.name, .interface_, n.span, v.name_span, kids.to_owned_slice(a).!, enc)).!;
                } else {
                    out.push(a, symbol(an, unit, v.name, if (v.is_const) .constant else .variable, n.span, v.name_span, &.{}, enc)).!;
                }
            },
            else => {},
        }
    }
    return out.to_owned_slice(a).!;
}

pub fn document_symbols(an: *const Analysis, a: mem.Allocator, unit: u32, enc: Encoding) []protocol.DocumentSymbol {
    return decl_symbols(an, a, unit, an.prog.units.items[unit].module.decls, false, enc);
}

// ---------------------------------------------------------------- 改名

pub const RenameEdit = struct { at: Span, text: []const u8 };

// 改名的结果：改得全时是每一处，改不全时是为什么
pub const Renamed = union(enum) {
    why: []const u8,
    edits: []RenameEdit,
};

const Renamable = union(enum) {
    why: []const u8,
    ok: struct { decl: Span, kind: SymbolKind },
};

// decl 所在的顶层声明是不是 pub（字段、成员、方法看它们所在的类型）
fn top_level_pub(an: *const Analysis, decl: Span) bool {
    for (an.prog.units.items[decl.unit].module.decls) |d| {
        if (d.span.begin <= decl.begin and decl.end <= d.span.end) {
            return switch (d.data) {
                .fn_decl => |f| f.is_pub,
                .var_decl => |v| v.is_pub,
                else => false,
            };
        }
    }
    return false;
}

// decl 是不是接口里的方法
fn interface_method(an: *const Analysis, a: mem.Allocator, decl: Span) bool {
    var nodes: List(*ast.Node) = .{};
    const outcome: bool = finish: {
        for (an.prog.units.items[decl.unit].module.decls) |d| ast.walk(a, d, &nodes).!;
        for (nodes.items) |n| {
            if (n.data != .interface_type) continue;
            for (n.data.interface_type.methods) |m| {
                if (m.data.fn_decl.name_span.begin == decl.begin) break :finish true;
            }
        }
        break :finish false;
    };
    nodes.deinit(a);
    return outcome;
}

// 光标处的名字改得全时给出它的声明和种类，改不全的给出为什么
fn renamable(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32) Renamable {
    const decl = decl_at(an, unit, offset) orelse return .{ .why = "no name here to rename" };
    var ref: ?*const Ref = null;
    for (an.index.refs.items) |*r| {
        if (r.decl.unit == decl.unit and r.decl.begin == decl.begin) {
            ref = r;
            break;
        }
    }
    const r = ref orelse return .{ .why = "no name here to rename" };
    const u = an.prog.units.items[decl.unit];
    if (u.is_c) return .{ .why = "the declaration isn't in a basalt file of this program" };
    const pkg = an.prog.packages.items[u.package];
    if (pkg.external) { // std 不是根包时也算 external；在 std 里写代码时能改名
        const where = if (an.prog.is_std(u.package)) "the standard library" else "a downloaded package";
        return .{ .why = fmt.alloc_print(a, $"'{an.span_text(decl)}' is declared in {where}").! };
    }
    switch (r.kind) {
        .local, .param, .type_param => return .{ .ok = .{ .decl, .kind = r.kind } },
        .module => return .{ .why = "a module's name is its file's name; rename the file" },
        .operator => return .{ .why = "an operator's name is its symbol" },
        else => {
            if (r.kind == .method and interface_method(an, a, decl)) return .{ .why = "renaming an interface's method would leave the types that implement it behind" };
            if (pkg.implicit and top_level_pub(an, decl)) { // 散文件：分析只读了入口 import 到的，别的散文件可能 import 着它
                return .{ .why = "this file isn't in a package, so files that import its pub declarations aren't known (add a package.jsonc)" };
            }
            return .{ .ok = .{ .decl, .kind = r.kind } };
        },
    }
}

// prepareRename：改得了时给出名字的范围和现在的名字
pub const Prepared = union(enum) {
    why: []const u8,
    ok: struct { range: protocol.Range, placeholder: []const u8 },
};

pub fn prepare_rename(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, enc: Encoding) Prepared {
    const found = switch (renamable(an, a, unit, offset)) {
        .why => |w| return .{ .why = w },
        .ok => |o| o,
    };
    var at = found.decl;
    if (ref_at(an, unit, offset)) |r| {
        if (covers(r.use, unit, offset)) at = r.use; // 光标在用到的地方：选中那里的名字
    }
    return .{ .ok = .{ .range = an.range(at, enc), .placeholder = an.span_text(at) } };
}

pub fn rename_edits(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, new_name: []const u8) Renamed {
    const found = switch (renamable(an, a, unit, offset)) {
        .why => |w| return .{ .why = w },
        .ok => |o| o,
    };
    // 新名字要是一个普通的名字（切出来只有一个 identifier，不是关键字）
    var diags = lexer.Diags{ .a };
    const toks = lexer.lex(a, new_name, &diags).!;
    if (toks.len != 2 or toks[0].kind != .identifier or toks[0].begin != 0 or toks[0].end != new_name.len or diags.list.items.len != 0) {
        const exit_value: Renamed = .{ .why = fmt.alloc_print(a, $"'{new_name}' isn't a name").! };
        diags.deinit();
        return exit_value;
    }
    const old = an.span_text(found.decl);
    var shorthand: Set(u64) = .{}; // 解构、结构体字面量的简写 .x：字段名和同名的局部变量是同一个记号
    for (an.index.refs.items) |r| {
        if (r.shorthand) _ = shorthand.put(a, key(r.use)).!;
    }
    var out: List(RenameEdit) = .{};
    for (uses_of(an, a, found.decl, true)) |s| {
        var text: []const u8 = new_name;
        if (shorthand.contains(key(s))) text = if (found.kind == .field) fmt.alloc_print(a, $"{new_name} = {old}").! else fmt.alloc_print(a, $"{old} = {new_name}").!; // .新名 = x / .x = 新名
        out.push(a, .{ .at = s, .text }).!;
    }
    const exit_value: Renamed = .{ .edits = out.to_owned_slice(a).! };
    shorthand.deinit(a);
    diags.deinit();
    return exit_value;
}

pub const RenameResult = union(enum) {
    why: []const u8,
    edit: protocol.WorkspaceEdit,
};

pub fn rename(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, new_name: []const u8, enc: Encoding) RenameResult {
    return switch (rename_edits(an, a, unit, offset, new_name)) {
        .why => |w| .{ .why = w },
        .edits => |list| .{ .edit = workspace_edit(an, a, list, enc) },
    };
}

// ---------------------------------------------------------------- 编辑（WorkspaceEdit 的 changes 是 URI → TextEdit[] 的对象）

fn position_value(a: mem.Allocator, p: protocol.Position) json.Value {
    const m = mem.alloc(a, json.Member, 2).!;
    m[0] = .{ .key = "line", .value = .{ .integer = p.line as i64 } };
    m[1] = .{ .key = "character", .value = .{ .integer = p.character as i64 } };
    return .{ .object = m };
}

fn text_edit_value(an: *const Analysis, a: mem.Allocator, s: Span, text: []const u8, enc: Encoding) json.Value {
    const r = an.range(s, enc);
    const range = mem.alloc(a, json.Member, 2).!;
    range[0] = .{ .key = "start", .value = position_value(a, r.start) };
    range[1] = .{ .key = "end", .value = position_value(a, r.end) };
    const m = mem.alloc(a, json.Member, 2).!;
    m[0] = .{ .key = "range", .value = .{ .object = range } };
    m[1] = .{ .key = "newText", .value = .{ .string = text } };
    return .{ .object = m };
}

// 几处改动（可以在几个文件里）→ WorkspaceEdit，文件按第一次出现的先后
pub fn workspace_edit(an: *const Analysis, a: mem.Allocator, edits: []const RenameEdit, enc: Encoding) protocol.WorkspaceEdit {
    var units: List(u32) = .{};
    for (edits) |e| {
        if (!units.items.contains(e.at.unit)) units.push(a, e.at.unit).!;
    }
    var files: List(json.Member) = .{};
    for (units.items) |u| {
        var list: List(json.Value) = .{};
        for (edits) |e| {
            if (e.at.unit == u) list.push(a, text_edit_value(an, a, e.at, e.text, enc)).!;
        }
        files.push(a, .{ .key = lsp.path_to_uri(a, an.path_of(u)).!, .value = .{ .array = list.to_owned_slice(a).! } }).!;
    }
    const exit_value: protocol.WorkspaceEdit = .{ .changes = .{ .object = files.to_owned_slice(a).! } };
    units.deinit(a);
    return exit_value;
}

// ---------------------------------------------------------------- 行内提示

// 实参最后那个名字（x、self.x、&x、x.*）和参数名一样（忽略开头的 _ 和大小写）
fn names_same(arg0: *ast.Node, param: []const u8) bool {
    var arg = arg0;
    while (true) {
        if (arg.data == .unary and arg.data.unary.op == .amp) {
            arg = arg.data.unary.operand;
        } else if (arg.data == .deref) {
            arg = arg.data.deref;
        } else {
            break;
        }
    }
    const name: []const u8 = switch (arg.data) {
        .ident => |id| id,
        .field => |f| f.name,
        else => "",
    };
    return name.len != 0 and ascii.eql_ignore_case(ltrim_underscore(name), ltrim_underscore(param));
}

fn ltrim_underscore(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and s[i] == '_') i += 1;
    return s[i..];
}

// 调用处的参数名（自己定的，照 rust-analyzer 默认的规矩藏掉一眼看得出的）：实参就是同名的名字、参数叫 _ / self、
// 只有一个参数并且函数名就是它或以 _它 结尾（set_width(w)）时不标。按语法树走：泛型、贴进来的 fn 里的调用也只标一次
fn param_hints(an: *const Analysis, a: mem.Allocator, unit: u32, begin: u32, end: u32, enc: Encoding, out: *List(protocol.InlayHint)) void {
    var refs: HashMap(u32, *const Ref) = .{}; // 这个文件里名字的开头 → 引用（同一处记了几次取第一个）
    for (an.index.refs.items) |*r| {
        if (r.use.unit == unit and !refs.contains(r.use.begin)) refs.put(a, r.use.begin, r).!;
    }
    var fns: HashMap(u64, *ast.Node) = .{}; // 声明的位置 → 函数（同一个函数调很多次只找一次）
    var nodes: List(*ast.Node) = .{};
    for (an.prog.units.items[unit].module.decls) |d| ast.walk(a, d, &nodes).!;
    for (nodes.items) |n| {
        if (n.data != .call) continue;
        const c = n.data.call;
        if (c.args.len == 0 or n.span.end < begin or n.span.begin > end) continue;
        var base: ?*ast.Node = null;
        const name: ?ast.Span = switch (c.callee.data) {
            .ident => c.callee.span,
            .field => |f| blk: {
                base = f.base;
                break :blk f.name_span;
            },
            else => null,
        };
        const r = refs.get((name orelse continue).begin) orelse continue;
        if (!an.known(r.decl) or (r.kind != .function and r.kind != .method)) continue;
        const k = key(r.decl);
        const fnode = fns.get(k) orelse blk: {
            const f = fn_named_at(an, a, r.decl) orelse continue;
            fns.put(a, k, f).!;
            break :blk f;
        };
        const fd = fnode.data.fn_decl;
        const skip: usize = if (base != null and fd.params.len != 0 and fd.params[0].name == "self" and !names_type(&refs, base.?)) 1 else 0; // x.f(…)：self 已经给了
        const one = fd.params.len - skip == 1;
        var i: usize = 0;
        while (i < c.args.len and i + skip < fd.params.len) : (i += 1) {
            const p = fd.params[i + skip].name;
            const arg = c.args[i];
            if (p.len == 0 or p == "_" or p == "self" or arg.span.begin < begin or arg.span.begin > end or names_same(arg, p)) continue;
            if (one and (fd.name == p or (fd.name.ends_with(p) and fd.name[0 .. fd.name.len - p.len].ends_with("_")))) continue;
            out.push(a, .{ .position = an.position(unit, arg.span.begin, enc), .label = .{ .string = fmt.alloc_print(a, $"{p}:").! }, .kind = .parameter, .padding_right = true }).!;
        }
    }
    nodes.deinit(a);
    fns.deinit(a);
    refs.deinit(a);
}

// Type.f(x, …)、mod.f(…)：self 写在实参里
fn names_type(refs: *const HashMap(u32, *const Ref), base: *ast.Node) bool {
    if (base.data == .ident and base.data.ident == "Self") return true;
    const s: ast.Span = switch (base.data) {
        .ident => base.span,
        .field => |f| f.name_span,
        else => return false,
    };
    const r = refs.get(s.begin) orelse return false;
    return switch (r.kind) {
        .struct_, .enum_, .union_, .interface_, .type, .module => true,
        else => false,
    };
}

pub fn inlay_hints(an: *const Analysis, a: mem.Allocator, unit: u32, begin: u32, end: u32, enc: Encoding) []protocol.InlayHint {
    var out: List(protocol.InlayHint) = .{};
    var seen: Set(u32) = .{};
    for (an.index.hints.items) |h| {
        if (h.at.unit == unit and h.at.begin >= begin and h.at.begin <= end and !seen.put(a, h.at.begin).!) {
            out.push(a, .{ .position = an.position(unit, h.at.begin, enc), .label = .{ .string = h.label }, .kind = .type_ }).!;
        }
    }
    param_hints(an, a, unit, begin, end, enc, &out);
    const exit_value: []protocol.InlayHint = out.to_owned_slice(a).!;
    seen.deinit(a);
    return exit_value;
}

// ---------------------------------------------------------------- 语义着色

// legend 的下标（标准的名字，主题都认）
const t_namespace: u32 = 0;
const t_type: u32 = 1;
const t_struct: u32 = 2;
const t_enum: u32 = 3;
const t_interface: u32 = 4;
const t_parameter: u32 = 5;
const t_variable: u32 = 6;
const t_property: u32 = 7;
const t_enum_member: u32 = 8;
const t_function: u32 = 9;
const t_method: u32 = 10;
const t_keyword: u32 = 11;
const t_type_parameter: u32 = 12;
const t_operator: u32 = 13;
// constant：模块里的 const（编译期就定了的值；同 rust-analyzer 的自定义修饰）。不可变的局部变量只是 readonly——
// 编辑器按 C++ / C# 的习惯，常量一个颜色、const 的局部变量和别的局部变量一个颜色
const m_declaration: u32 = 1;
const m_readonly: u32 = 2;
const m_constant: u32 = 4;

pub fn semantic_legend() protocol.SemanticTokensLegend {
    return .{
        .token_types = &.{ "namespace", "type", "struct", "enum", "interface", "parameter", "variable", "property", "enumMember", "function", "method", "keyword", "typeParameter", "operator" },
        .token_modifiers = &.{ "declaration", "readonly", "constant" },
    };
}

fn token_mods(k: SymbolKind, is_mut: bool) u32 {
    const m: u32 = if (!is_mut and (k == .local or k == .param or k == .constant)) m_readonly else 0;
    return if (k == .constant) m | m_constant else m;
}

fn token_type(k: SymbolKind) u32 {
    return switch (k) {
        .local, .constant, .variable => t_variable,
        .param => t_parameter,
        .function => t_function,
        .method => t_method,
        .field => t_property,
        .struct_, .union_ => t_struct,
        .enum_ => t_enum,
        .interface_ => t_interface,
        .type => t_type,
        .enum_member => t_enum_member,
        .module => t_namespace,
        .type_param => t_type_parameter,
        .operator => t_operator,
    };
}

const Tk = struct { begin: u32, end: u32, ty: u32, mods: u32, seq: u32 };

fn tk_less(x: *const Tk, y: *const Tk) bool {
    return x.begin < y.begin or (x.begin == y.begin and x.seq < y.seq);
}

pub fn semantic_tokens(an: *const Analysis, a: mem.Allocator, unit: u32, enc: Encoding) protocol.SemanticTokens {
    var toks: List(Tk) = .{}; // 同一处只留先记的那个（泛型实例、贴进来的代码里同一处会记几次）
    for (an.index.refs.items) |r| {
        const mods = token_mods(r.kind, r.is_mut);
        if (r.use.unit == unit) toks.push(a, .{ .begin = r.use.begin, .end = r.use.end, .ty = token_type(r.kind), .mods, .seq = toks.items.len as u32 }).!;
        if (r.decl.unit == unit and r.decl.end > r.decl.begin) toks.push(a, .{ .begin = r.decl.begin, .end = r.decl.end, .ty = token_type(r.kind), .mods = mods | m_declaration, .seq = toks.items.len as u32 }).!;
    }
    // 没用到的声明（refs 里没有它）也着色
    for (an.index.decls.items) |d| {
        if (d.name.unit == unit) toks.push(a, .{ .begin = d.name.begin, .end = d.name.end, .ty = token_type(d.kind), .mods = token_mods(d.kind, d.is_mut) | m_declaration, .seq = toks.items.len as u32 }).!;
    }
    // 当关键字用的上下文关键字（解析器记下的；test、where、from … select）：TextMate 的语法分不清它们和同名的变量
    for (an.prog.units.items[unit].module.keywords) |k| toks.push(a, .{ .begin = k.begin, .end = k.end, .ty = t_keyword, .mods = 0, .seq = toks.items.len as u32 }).!;
    for (an.prog.units.items[unit].module.attr_args) |k| toks.push(a, .{ .begin = k.begin, .end = k.end, .ty = t_enum_member, .mods = 0, .seq = toks.items.len as u32 }).!; // @inline(.always) 的 always
    toks.items.sort_by(tk_less);
    var data: List(u32) = .{};
    var line: u32 = 0;
    var col: u32 = 0;
    var last: ?u32 = null;
    for (toks.items) |t| {
        if (last != null and last.? == t.begin) continue;
        last = t.begin;
        const b = an.position(unit, t.begin, enc);
        const e = an.position(unit, t.end, enc);
        if (e.line != b.line or e.character <= b.character) continue; // 跨行的不要（名字不会跨行）
        data.append_slice(a, &.{ b.line - line, if (b.line == line) b.character - col else b.character, e.character - b.character, t.ty, t.mods }).!;
        line = b.line;
        col = b.character;
    }
    const exit_value: protocol.SemanticTokens = .{ .data = data.to_owned_slice(a).! };
    toks.deinit(a);
    return exit_value;
}

// ---------------------------------------------------------------- 快速修复、重构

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
    for (indent) |c| {
        if (c != ' ' and c != '\t') return null;
    }
    return .{ .bol, .indent };
}

// 加文档注释（syntax.md 第 1.2 节）：光标在没有文档的函数的 fn 那行上时，上面加一段骨架——
// 概要一行、每个参数一行 @param（self 和 _ 不写）、有返回值时 @return
fn add_doc_action(an: *const Analysis, a: mem.Allocator, unit: u32, begin: u32, out: *List(Change)) void {
    var found: ?*ast.Node = null;
    for (fn_nodes(an, a, unit)) |n| {
        if (n.span.begin <= begin and begin <= n.data.fn_decl.name_span.end) found = n;
    }
    const n = found orelse return;
    const fd = n.data.fn_decl;
    const lines = an.lines_of(unit);
    if (doc.doc_before(a, &lines, n.span.begin) != null) return;
    var at = n.span.begin;
    for (fd.attrs) |x| at = #min(at, x.span.begin); // 属性写在上一行时文档放在属性上面
    const li = line_indent(an.text_of(unit).bytes, at) orelse return;
    var text: List(u8) = .{};
    text.append_slice(a, fmt.alloc_print(a, $"{li.indent}// \n").!).!; // 贴在声明上面的注释就是文档（syntax.md 第 1.2 节）
    for (fd.params) |p| {
        if (p.name.len != 0 and p.name != "self" and p.name != "_") text.append_slice(a, fmt.alloc_print(a, $"{li.indent}// @param {p.name} \n").!).!;
    }
    var ret = fd.ret;
    if (ret) |r| {
        if (r.data == .error_union_type) ret = r.data.error_union_type.payload;
    }
    if (ret) |r| {
        const nothing = r.data == .ident and (r.data.ident == "void" or r.data.ident == "noreturn");
        if (!nothing) text.append_slice(a, fmt.alloc_print(a, $"{li.indent}// @return \n").!).!;
    }
    const edits = [_]RenameEdit{.{ .at = .{ .unit, .begin = li.bol, .end = li.bol }, .text = text.to_owned_slice(a).! }};
    out.push(a, .{ .title = "Add a doc comment", .kind = "refactor.rewrite", .edits = mem.dupe(a, RenameEdit, &edits).! }).!;
}

// 能当一个值抽出去的表达式
fn extractable(n: *const ast.Node) bool {
    return switch (n.data) {
        .ident, .int_lit, .float_lit, .char_lit, .string_lit, .istring, .bool_lit, .enum_lit, .anon_init, .typed_init, .field, .index, .slice, .deref,
        .unwrap, .unwrap_error, .error_lit, .catch_expr, .call, .builtin_call, .binary, .unary, .as_expr, .in_expr, .lambda,
        .comptime_expr, .query, .if_expr, .switch_expr => true,
        else => false,
    };
}

// 从 n 往下找正好是 [begin, end) 的、能抽出去的最里面那个表达式：best 是从顶层声明到它的一串节点
fn find_path(a: mem.Allocator, n: *ast.Node, begin: u32, end: u32, path: *List(*ast.Node), best: *List(*ast.Node)) void {
    if (n.span.begin > begin or n.span.end < end) return;
    path.push(a, n).!;
    if (n.span.begin == begin and n.span.end == end and extractable(n)) { // 同一段的取最里面的
        best.clear();
        best.append_slice(a, path.items).!;
    }
    var kids: List(*ast.Node) = .{};
    ast.children(a, n, &kids).!;
    for (kids.items) |k| find_path(a, k, begin, end, path, best);
    _ = path.pop();
    kids.deinit(a);
}

// 抽成常量：选中的正好是一个表达式时，在它所在的语句前面加 const value = …;，原处换成 value。抽出去就是提前算一次，
// 会改变行为的不抽：循环的条件 / 序列、短路的右边（and / or / orelse / catch）、if / switch 表达式的分支、表达式体的 lambda、
// 查询里（每个元素算一次）、赋值的左边和取地址的操作数（抽出去就是另一个地方了）
fn extract_action(an: *const Analysis, a: mem.Allocator, unit: u32, begin0: u32, end0: u32, out: *List(Change)) void {
    const text = an.text_of(unit).bytes;
    var begin = begin0;
    var end = #min(end0 as usize, text.len) as u32;
    while (begin < end and ascii.is_space(text[begin])) begin += 1;
    while (end > begin and ascii.is_space(text[end - 1])) end -= 1;
    if (begin >= end) return;
    var path: List(*ast.Node) = .{};
    var best: List(*ast.Node) = .{};
    finish: {
        for (an.prog.units.items[unit].module.decls) |d| find_path(a, d, begin, end, &path, &best);
        const nodes = best.items;
        var stmt: usize = 0; // 最里面的「块里的一条语句」
        for (1..nodes.len) |i| {
            if (nodes[i - 1].data == .block and nodes[i - 1].data.block.stmts.contains(nodes[i])) stmt = i;
        }
        if (stmt == 0 or stmt + 1 >= nodes.len) break :finish; // 不在函数体里，或者选中的就是整条语句
        const s = nodes[stmt];
        switch (s.data) {
            .while_loop, .for_loop => break :finish,
            else => {},
        }
        for (stmt .. nodes.len - 1) |k| {
            const p = nodes[k];
            const c = nodes[k + 1];
            switch (p.data) {
                .binary => |b| if (c == b.rhs and (b.op == .kw_and or b.op == .kw_or or b.op == .kw_orelse)) break :finish,
                .catch_expr => |ct| if (c == ct.rhs) break :finish,
                .if_expr => |i| if (c != i.cond) break :finish,
                .switch_expr => |sw| if (c != sw.operand) break :finish,
                .lambda, .query, .while_loop, .for_loop => break :finish,
                .assign => |asg| if (c == asg.lhs) break :finish,
                .unary => |u| if (u.op == .amp) break :finish,
                else => {},
            }
        }
        // 名字：value，所在的声明里已经有这个词就加个数
        const scope = text[nodes[0].span.begin..nodes[0].span.end];
        var name: []const u8 = "value";
        var n: u32 = 2;
        while (scope.contains_word(name)) : (n += 1) name = fmt.alloc_print(a, $"value{n}").!;
        const expr_text = text[begin..end];
        var edits: List(RenameEdit) = .{};
        if (line_indent(text, s.span.begin)) |li| {
            edits.push(a, .{ .at = .{ .unit, .begin = li.bol, .end = li.bol }, .text = fmt.alloc_print(a, $"{li.indent}const {name} = {expr_text};\n").! }).!;
        } else { // 语句前面同一行还有别的
            edits.push(a, .{ .at = .{ .unit, .begin = s.span.begin, .end = s.span.begin }, .text = fmt.alloc_print(a, $"const {name} = {expr_text}; ").! }).!;
        }
        edits.push(a, .{ .at = .{ .unit, .begin, .end }, .text = name }).!;
        out.push(a, .{ .title = fmt.alloc_print(a, $"Extract into a constant '{name}'").!, .kind = "refactor.extract", .edits = edits.to_owned_slice(a).! }).!;
    }
    best.deinit(a);
    path.deinit(a);
}

// 警告的快速修复：在管它的最里面那个声明 / import / test / 局部变量 / 循环上加 @allow(.种类)（build.md 第 4.5 节）；
// 范围同检查器的 collect_allows：连同上面的属性和文档注释（S108 报在文档注释里）
fn allow_action(an: *const Analysis, a: mem.Allocator, unit: u32, d: *const Diag, out: *List(Change)) void {
    const k = warning_kind(d.code) orelse return;
    if ((d.severity != .warning and d.severity != .hint) or d.span.unit != unit) return;
    const lines = an.lines_of(unit);
    var best_at: u32 = 0;
    var best_len: u32 = 0xFFFF_FFFF;
    var nodes: List(*ast.Node) = .{};
    for (an.prog.units.items[unit].module.decls) |decl| ast.walk(a, decl, &nodes).!;
    for (nodes.items) |n| {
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
        for (attrs) |x| at = #min(at, x.span.begin);
        var from = at;
        if (doc.doc_before(a, &lines, at)) |dc| from = dc.span.begin;
        if (from <= d.span.begin and d.span.begin < n.span.end and n.span.end - from < best_len) {
            best_at = at;
            best_len = n.span.end - from;
        }
    }
    if (best_len == 0xFFFF_FFFF) { nodes.deinit(a); return; };
    const attr = fmt.alloc_print(a, $"@allow(.{warning_kinds[k]})").!;
    var edit = RenameEdit{ .at = .{ .unit, .begin = best_at, .end = best_at }, .text = fmt.alloc_print(a, $"{attr} ").! }; // 前面同一行还有别的：就写在它前面
    if (line_indent(an.text_of(unit).bytes, best_at)) |li| edit = .{ .at = .{ .unit, .begin = li.bol, .end = li.bol }, .text = fmt.alloc_print(a, $"{li.indent}{attr}\n").! };
    const edits = [_]RenameEdit{edit};
    out.push(a, .{ .title = fmt.alloc_print(a, $"Allow this warning here: {attr}").!, .kind = "quickfix", .diag = d, .edits = mem.dupe(a, RenameEdit, &edits).! }).!;
    nodes.deinit(a);
}

// [begin, end) 上能做的快速修复和重构（字节偏移的改动）：加文档、抽成常量、诊断带的改法、允许这条警告、语法报的改法
pub fn changes(an: *const Analysis, a: mem.Allocator, unit: u32, begin: u32, end: u32) []Change {
    var out: List(Change) = .{};
    add_doc_action(an, a, unit, begin, &out);
    extract_action(an, a, unit, begin, end, &out);
    for (an.w.diags.items) |*d| {
        if (d.span.unit != unit or d.span.end < begin or d.span.begin > end) continue;
        for (d.fixes.items) |fix| {
            var edits: List(RenameEdit) = .{};
            for (fix.edits) |e| {
                if (an.known(e.span)) edits.push(a, .{ .at = e.span, .text = e.text }).!;
            }
            out.push(a, .{ .title = fix.title, .kind = "quickfix", .preferred = true, .diag = d, .edits = edits.to_owned_slice(a).! }).!;
        }
        allow_action(an, a, unit, d, &out); // 正经的改法在前面（isPreferred）
    }
    // 整理 import（JetBrains 的 Optimize Imports、VS Code 的 Organize Imports 要 source.organizeImports）：这个文件里没用到的 import 都去掉
    var unused: List(RenameEdit) = .{};
    for (an.w.diags.items) |*d| {
        if (d.span.unit != unit or !(d.code == "S102")) continue;
        for (d.fixes.items) |fix| {
            for (fix.edits) |e| {
                if (an.known(e.span)) unused.push(a, .{ .at = e.span, .text = e.text }).!;
            }
        }
    }
    if (unused.items.len != 0) out.push(a, .{ .title = "Remove unused imports", .kind = "source.organizeImports", .edits = unused.to_owned_slice(a).! }).!;
    // 语法报的带改法（缺的 ';'）
    const shown = an.prog.units.items[unit].path;
    for (an.prog.diags.items) |d| {
        const fix = d.fix orelse continue;
        if (d.file != shown or d.end < begin or d.begin > end) continue;
        const edits = [_]RenameEdit{.{ .at = .{ .unit, .begin = fix.begin, .end = fix.end }, .text = fix.text }};
        out.push(a, .{ .title = fix.title, .kind = "quickfix", .preferred = true, .edits = mem.dupe(a, RenameEdit, &edits).! }).!;
    }
    return out.to_owned_slice(a).!;
}

// LSP 的 textDocument/codeAction：changes 换成协议的写法
pub fn code_actions(an: *const Analysis, a: mem.Allocator, unit: u32, begin: u32, end: u32, enc: Encoding) []Action {
    const list = changes(an, a, unit, begin, end);
    const out = mem.alloc(a, Action, list.len).!;
    for (list, 0..) |c, i| {
        var diags: ?[]protocol.Diagnostic = null;
        if (c.diag) |d| {
            const ds = mem.alloc(a, protocol.Diagnostic, 1).!;
            ds[0] = diagnostic(an, a, d, enc).!;
            diags = ds;
        }
        out[i] = .{ .title = c.title, .kind = c.kind, .is_preferred = if (c.preferred) true else null, .diagnostics = diags, .edit = workspace_edit(an, a, c.edits, enc) };
    }
    return out;
}

// ---------------------------------------------------------------- 用处高亮、按名字找符号、类型的定义、调用层次（2026-12-14 补的）

// 光标处的名字在这个文件里的声明和用处（documentHighlight）：声明和赋值的左边算写，别的算读
pub fn highlights(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, enc: Encoding) []protocol.DocumentHighlight {
    const decl = decl_at(an, unit, offset) orelse return &.{};
    const text = an.text_of(unit).bytes;
    var out: List(protocol.DocumentHighlight) = .{};
    for (uses_of(an, a, decl, true)) |s| {
        if (s.unit != unit) continue;
        const write = (s.unit == decl.unit and s.begin == decl.begin) or assigned(text, s.end);
        out.push(a, .{ .range = an.range(s, enc), .kind = if (write) .write else .read }).!;
    }
    return out.to_owned_slice(a).!;
}

// 名字后面紧跟着赋值（=、+=、<<= 这些；== 不算）
fn assigned(text: []const u8, end: u32) bool {
    var i = end as usize;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    if (i >= text.len) return false;
    const rest = text[i..];
    if (rest[0] == '=') return rest.len < 2 or rest[1] != '=';
    for ([_][]const u8{ "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=", "+%=", "-%=", "*%=", "+|=", "-|=" }) |op| {
        if (rest.starts_with(op)) return true;
    }
    return false;
}

// 按名字找符号（workspace/symbol：JetBrains 的 Go to Symbol、VS Code 的 Ctrl+T）：分析里读进来的模块里的函数、方法、类型、
// 常量、全局变量、字段、枚举成员；名字按顺序含着 query 的字（不分大小写，同编辑器的模糊匹配）；最多 1000 个
pub fn workspace_symbols(an: *const Analysis, a: mem.Allocator, query: []const u8, enc: Encoding) []protocol.WorkspaceSymbol {
    var out: List(protocol.WorkspaceSymbol) = .{};
    for (an.index.decls.items) |d| {
        const kind = proto_kind(d.kind) orelse continue;
        if (!an.known(d.name) or an.prog.units.items[d.name.unit].is_c) continue;
        const name = an.span_text(d.name);
        if (name.len == 0 or name == "_" or !fuzzy(name, query)) continue;
        out.push(a, .{ .name, .kind, .container_name = an.prog.units.items[d.name.unit].prefix, .location = .{ .location = an.location(a, d.name, enc).! } }).!;
        if (out.items.len >= 1000) break;
    }
    return out.to_owned_slice(a).!;
}

// 名字按顺序含着 q 的每个字（不分 ASCII 大小写）；q 空的都算
fn fuzzy(name: []const u8, q: []const u8) bool {
    var i: usize = 0;
    for (q) |c| {
        while (i < name.len and ascii.to_lower(name[i]) != ascii.to_lower(c)) i += 1;
        if (i == name.len) return false;
        i += 1;
    }
    return true;
}

// 索引里的种类 → 协议的；局部、参数、类型参数、模块、运算符不进按名字找
fn proto_kind(k: SymbolKind) ?protocol.SymbolKind {
    return switch (k) {
        .function => .function,
        .method => .method,
        .struct_, .union_ => .struct_,
        .enum_ => .enum_,
        .interface_ => .interface_,
        .type => .class,
        .constant => .constant,
        .variable => .variable,
        .field => .field,
        .enum_member => .enum_member,
        else => null,
    };
}

// 跳到类型的定义：名字（变量、参数、字段）的类型是结构体 / 枚举 / 联合时它的声明（剥掉指针、可选）
pub fn type_definition(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, enc: Encoding) ?protocol.Location {
    const decl = decl_at(an, unit, offset) orelse return null;
    for (an.index.refs.items) |r| { // 光标在用处上、在声明上都行：找指着这个声明、知道类型的那条
        if (r.decl.unit == decl.unit and r.decl.begin == decl.begin and an.known(r.of_type)) return an.location(a, r.of_type, enc).!;
    }
    return null;
}

// 调用层次（callHierarchy）：光标处的函数 / 方法；它被谁调（incoming：每个调它的函数和调的地方）、它调了谁（outgoing）
pub fn prepare_calls(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, enc: Encoding) []protocol.CallHierarchyItem {
    const decl = decl_at(an, unit, offset) orelse return &.{};
    const item = call_item(an, a, decl, enc) orelse return &.{};
    const out = mem.alloc(a, protocol.CallHierarchyItem, 1).!;
    out[0] = item;
    return out;
}

pub fn incoming_calls(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, enc: Encoding) []protocol.CallHierarchyIncomingCall {
    const decl = decl_at(an, unit, offset) orelse return &.{};
    var callers: List(Span) = .{}; // 调它的函数（名字）
    var ranges: List(List(protocol.Range)) = .{};
    for (an.index.refs.items) |r| {
        if (r.decl.unit != decl.unit or r.decl.begin != decl.begin or (r.use.unit == decl.unit and r.use.begin == decl.begin)) continue;
        const caller = enclosing_fn(an, a, r.use) orelse continue;
        const k = index_of_span(callers.items, caller.data.fn_decl.name_span, r.use.unit) orelse blk: {
            callers.push(a, .{ .unit = r.use.unit, .begin = caller.data.fn_decl.name_span.begin, .end = caller.data.fn_decl.name_span.end }).!;
            ranges.push(a, .{}).!;
            break :blk callers.items.len - 1;
        };
        ranges.items[k].push(a, an.range(r.use, enc)).!;
    }
    var out: List(protocol.CallHierarchyIncomingCall) = .{};
    for (callers.items, 0..) |c, k| {
        const item = call_item(an, a, c, enc) orelse continue;
        out.push(a, .{ .from = item, .from_ranges = ranges.items[k].to_owned_slice(a).! }).!;
    }
    const exit_value: []protocol.CallHierarchyIncomingCall = out.to_owned_slice(a).!;
    ranges.deinit(a);
    callers.deinit(a);
    return exit_value;
}

pub fn outgoing_calls(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, enc: Encoding) []protocol.CallHierarchyOutgoingCall {
    const decl = decl_at(an, unit, offset) orelse return &.{};
    const f = fn_named_at(an, a, decl) orelse return &.{};
    var callees: List(Span) = .{};
    var ranges: List(List(protocol.Range)) = .{};
    for (an.index.refs.items) |r| {
        if (r.use.unit != decl.unit or r.use.begin < f.span.begin or r.use.end > f.span.end or r.use.begin == decl.begin) continue;
        if (r.kind != .function and r.kind != .method) continue;
        const k = index_of_span(callees.items, .{ .begin = r.decl.begin, .end = r.decl.end }, r.decl.unit) orelse blk: {
            callees.push(a, r.decl).!;
            ranges.push(a, .{}).!;
            break :blk callees.items.len - 1;
        };
        ranges.items[k].push(a, an.range(r.use, enc)).!;
    }
    var out: List(protocol.CallHierarchyOutgoingCall) = .{};
    for (callees.items, 0..) |c, k| {
        const item = call_item(an, a, c, enc) orelse continue;
        out.push(a, .{ .to = item, .from_ranges = ranges.items[k].to_owned_slice(a).! }).!;
    }
    const exit_value: []protocol.CallHierarchyOutgoingCall = out.to_owned_slice(a).!;
    ranges.deinit(a);
    callees.deinit(a);
    return exit_value;
}

fn index_of_span(list: []const Span, s: ast.Span, unit: u32) ?usize {
    for (list, 0..) |x, i| {
        if (x.unit == unit and x.begin == s.begin) return i;
    }
    return null;
}

// 调试时行尾显示的值（textDocument/inlineValue，LSP 3.17；VS Code 的 debug.inlineValues 默认只在语言支持时显示）：
// 停住的位置所在的函数里，从函数开头到停住的那一行、在 [first, last] 里的参数和局部变量（声明和用到的地方），
// 一个名字在一行上只给一次；值由调试器按名字在当前帧里找（同 C# / Java 扩展的做法）
pub fn inline_values(an: *const Analysis, a: mem.Allocator, unit: u32, first: u32, last: u32, stopped: u32, enc: Encoding) []protocol.InlineValue {
    var out: List(protocol.InlineValue) = .{};
    const f = enclosing_fn(an, a, .{ .unit, .begin = stopped, .end = stopped }) orelse return out.to_owned_slice(a).!;
    const lines = an.lines_of(unit);
    const stop_line = lines.line_of(stopped);
    // 用到的地方（引用表）和声明的地方（声明表：参数、const / var）；停住那一行上的声明还没执行到，不给
    var spans: List(Span) = .{};
    const inside: Fn(Span) bool = |x| => x.unit == unit and x.begin >= f.span.begin and x.end <= f.span.end and x.begin >= first and x.end <= last;
    for (an.index.refs.items) |r| {
        if ((r.kind == .local or r.kind == .param) and inside(r.use) and lines.line_of(r.use.begin) <= stop_line) spans.push(a, r.use).!;
    }
    for (an.index.decls.items) |d| {
        if ((d.kind == .local or d.kind == .param) and inside(d.name) and lines.line_of(d.name.begin) < stop_line) spans.push(a, d.name).!;
    }
    spans.items.sort_by(|x, y| => x.begin < y.begin);
    var seen: Set(u64) = .{}; // 行 << 32 | 名字的哈希：一行上同一个名字只给一次
    for (spans.items) |sp| {
        const name = an.span_text(sp);
        if (name.len == 0 or name == "_") continue;
        if (seen.put(a, ((lines.line_of(sp.begin) as u64) << 32) | (#hash(name) & 0xFFFF_FFFF)).!) continue;
        out.push(a, .{ .inline_value_variable_lookup = .{ .range = an.range(sp, enc), .variable_name = name, .case_sensitive_lookup = true } }).!;
    }
    const exit_value: []protocol.InlineValue = out.to_owned_slice(a).!;
    seen.deinit(a);
    spans.deinit(a);
    return exit_value;
}

// 包着 use 的最里层的函数
fn enclosing_fn(an: *const Analysis, a: mem.Allocator, use: Span) ?*ast.Node {
    var best: ?*ast.Node = null;
    for (fn_nodes(an, a, use.unit)) |n| {
        if (n.span.begin <= use.begin and use.end <= n.span.end) {
            if (best == null or n.span.end - n.span.begin < best.?.span.end - best.?.span.begin) best = n;
        }
    }
    return best;
}

// 名字在 decl 的函数 / 方法当调用层次的一项（不是函数的给 null）
fn call_item(an: *const Analysis, a: mem.Allocator, decl: Span, enc: Encoding) ?protocol.CallHierarchyItem {
    if (!an.known(decl)) return null;
    const n = fn_named_at(an, a, decl) orelse return null;
    const f = n.data.fn_decl;
    const whole = Span{ .unit = decl.unit, .begin = n.span.begin, .end = n.span.end };
    return .{
        .name = f.name,
        .kind = if (f.params.len > 0 and f.params[0].name == "self") .method else .function,
        .detail = an.prog.units.items[decl.unit].prefix,
        .uri = lsp.path_to_uri(a, an.path_of(decl.unit)).!,
        .range = an.range(whole, enc),
        .selection_range = an.range(decl, enc),
    };
}

// ---------------------------------------------------------------- 测试

import std.io;
import std.core.testing;
import .analysis;
import .structure;

// 临时目录里放几个文件、把 entry 当入口分析（用完 destroy、删目录）
const Fixture = struct {
    arena: mem.Arena,
    tmp: io.TempDir,
    an: *Analysis,

    fn init(a: mem.Allocator, name: []const u8, files: []const [2][]const u8, entry: []const u8) anyerror!Fixture {
        var arena = mem.Arena.init(a);
        const al = arena.allocator();
        var tmp = io.TempDir.create(a, fmt.alloc_print(al, $"basalt-{name}") catch |err| return err) catch |err| return err;
        for (files) |f| (io.write_file(io.blocking(), tmp.file(al, f[0]) catch |err| { tmp.deinit(); return err; }, f[1]) catch |err| { tmp.deinit(); return err; });
        var s = analysis.Session.init(a);
        const outcome: anyerror!Fixture = finish: {
            break :finish .{ .arena, .tmp, .an = s.analyze(tmp.file(al, entry) catch |err| break :finish err) catch |err| break :finish err };
        };
        s.deinit();
        if (outcome) |_| {} else |_| { tmp.deinit(); }
        return outcome;
    }

    fn deinit(self: *Fixture) void {
        self.an.destroy();
        self.tmp.deinit();
        self.arena.deinit();
    }

    fn unit(self: *Fixture, file: []const u8) u32 {
        return self.an.unit_of(self.arena.allocator(), self.tmp.file(self.arena.allocator(), file).!).?;
    }

    // 文件里第一次出现 s 的偏移
    fn pos(self: *Fixture, unit: u32, s: []const u8) u32 {
        return self.an.text_of(unit).bytes.index_of(s).? as u32;
    }

    // 改名的每一处：“文件:行:换成的”排好序、用 , 连起来；改不了是 error: 为什么
    fn edits(self: *Fixture, unit: u32, offset: u32, name: []const u8) []const u8 {
        const a = self.arena.allocator();
        switch (rename_edits(self.an, a, unit, offset, name)) {
            .why => |w| return fmt.alloc_print(a, $"error: {w}").!,
            .edits => |list| {
                var out: List([]const u8) = .{};
                for (list) |e| {
                    const line = self.an.position(e.at.unit, e.at.begin, .utf8).line + 1;
                    out.push(a, fmt.alloc_print(a, $"{io.path.file_name(self.an.path_of(e.at.unit))}:{line}:{e.text}").!).!;
                }
                out.items.sort();
                var joined: List(u8) = .{};
                for (out.items, 0..) |x, i| {
                    if (i != 0) joined.append_slice(a, ", ").!;
                    joined.append_slice(a, x).!;
                }
                const exit_value: []const u8 = joined.to_owned_slice(a).!;
                out.deinit(a);
                return exit_value;
            },
        }
    }
};

fn to_json(a: mem.Allocator, v: $T) []const u8 {
    var out: List(u8) = .{};
    var w = io.ListWriter{ .list = &out, .a };
    json.write_with(w.writer(), v, lsp.json_options) catch {};
    return out.to_owned_slice(a).!;
}

test "LSP 的查询：用处高亮（读写）、按名字找符号、类型的定义、调用层次、整理 import；折叠、选区扩大、import 的链接" {
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" },
        .{ "geo.bsl", "pub const Vec2 = struct {\n    x: f32,\n    y: f32,\n};\n\npub fn len2(v: Vec2) f32 {\n    return v.x * v.x + v.y * v.y;\n}\n" },
        .{ "main.bsl", "import .geo.{Vec2};\nimport .geo;\nimport std.core.mem;\n\n// 两行的\n// 注释\npub fn main() void {\n    var p = Vec2{ .x = 1, .y = 2 };\n    p.x = 3;\n    _ = geo.len2(p);\n    _ = twice(p);\n}\n\nfn twice(v: Vec2) f32 {\n    return geo.len2(v) * 2;\n}\n" },
    };
    var f = Fixture.init(testing.allocator(), "navigation", files[0..], "main.bsl") catch |err| return err;
    const failed_with: ?anyerror = finish: {
        const a = f.arena.allocator();
        const m = f.unit("main.bsl");
        const g = f.unit("geo.bsl");
        #expect(f.an.loaded and f.an.w.errors == 0) catch |err| break :finish err;
        // 用处高亮：p 的声明算写，p.x = 3 里的 p、两次传参算读；字段 x 在初始化和 p.x = 3 里都是写
        const hp = highlights(f.an, a, m, f.pos(m, "p = Vec2"), .utf16);
        #expect(hp.len == 4 and hp[0].kind.? == .write and hp[1].kind.? == .read) catch |err| break :finish err;
        const hx = highlights(f.an, a, m, f.pos(m, "x = 3"), .utf16);
        #expect(hx.len == 2 and hx[0].kind.? == .write and hx[1].kind.? == .write) catch |err| break :finish err;
        // 按名字找符号：模糊匹配（v2 找到 Vec2）
        var found_len = false;
        for (workspace_symbols(f.an, a, "len", .utf16)) |w| found_len = found_len or (w.name == "len2" and w.kind == .function);
        var found_vec = false;
        for (workspace_symbols(f.an, a, "v2", .utf16)) |w| found_vec = found_vec or (w.name == "Vec2" and w.kind == .struct_);
        #expect(found_len and found_vec) catch |err| break :finish err;
        // 类型的定义：p 的类型 Vec2 在 geo.bsl 的第一行
        const td = type_definition(f.an, a, m, f.pos(m, "p = Vec2"), .utf16).?;
        #expect(td.uri.ends_with("geo.bsl") and td.range.start.line == 0) catch |err| break :finish err;
        // 调用层次：len2 被 main 和 twice 调；twice 调了 len2
        #expect(prepare_calls(f.an, a, g, f.pos(g, "len2"), .utf16).len == 1) catch |err| break :finish err;
        #expect(incoming_calls(f.an, a, g, f.pos(g, "len2"), .utf16).len == 2) catch |err| break :finish err;
        const out = outgoing_calls(f.an, a, m, f.pos(m, "twice(v"), .utf16);
        #expect(out.len == 1 and out[0].to.name == "len2" and out[0].from_ranges.len == 1) catch |err| break :finish err;
        // 整理 import：没用到的 std.core.mem 去掉
        var organize = false;
        for (changes(f.an, a, m, 0, 0)) |c| organize = organize or (c.kind == "source.organizeImports" and c.edits.len == 1);
        #expect(organize) catch |err| break :finish err;
        // 折叠：三个 import、两行的注释、main 和 twice 的体（折到 } 的上一行）
        const folds = structure.folding_ranges(f.an, a, m);
        var imports = false;
        var comment = false;
        var main_body = false;
        for (folds) |r| {
            imports = imports or (r.start_line == 0 and r.end_line == 2 and r.kind.? == "imports");
            comment = comment or (r.start_line == 4 and r.end_line == 5 and r.kind.? == "comment");
            main_body = main_body or (r.start_line == 6 and r.end_line == 10);
        }
        #expect(imports and comment and main_body) catch |err| break :finish err;
        // 选区扩大：p.x = 3 的 x → p.x → 这条语句 → …… → 整个文件
        const sel = structure.selection_ranges(f.an, a, m, &.{f.pos(m, "x = 3")}, .utf16);
        #expect(sel.len == 1 and sel[0].range.start.character == 6 and sel[0].range.end.character == 7) catch |err| break :finish err;
        var depth: u32 = 0;
        var r: ?*const protocol.SelectionRange = &sel[0];
        while (r) |x| : (r = x.parent) depth += 1;
        #expect(depth >= 5) catch |err| break :finish err;
        // import 的链接：三个，std.core.mem 指到 std/core/mem/index.bsl
        const links = structure.document_links(f.an, a, m, .utf16);
        #expect(links.len == 3 and links[0].target.?.ends_with("geo.bsl") and links[2].target.?.ends_with("mem/index.bsl")) catch |err| break :finish err;
        break :finish null;
    };
    f.deinit();
    if (failed_with) |failure| return failure;
}

test "LSP 的查询：改名——类型、字段（解构和结构体字面量的简写拆开）、枚举成员、包里 pub 的函数、绑到简写的局部变量；模块不改" {
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" },
        .{ "geo.bsl", "pub const Vec2 = struct {\n    x: f32,\n    y: f32,\n\n    pub fn zero() Vec2 {\n        return .{ .x = 0, .y = 0 };\n    }\n};\n\npub const Color = enum { red, green };\n\npub fn len2(v: Vec2) f32 {\n    const .{ .x, .y = w } = v;\n    return x * x + w * w;\n}\npub fn make(x: f32, y: f32) Vec2 {\n    return .{ .x, .y };\n}\n" },
        .{ "main.bsl", "import .geo.{Vec2, Color};\nimport .geo;\n\npub fn main() void {\n    const v = Vec2{ .x = 1, .y = 2 };\n    const z: Vec2 = Vec2.zero();\n    const c: Color = .red;\n    _ = geo.len2(v) + z.x;\n    _ = c == Color.red;\n}\n" },
    };
    var f = Fixture.init(testing.allocator(), "rename", files[0..], "main.bsl") catch |err| return err;
    const failed_with: ?anyerror = finish: {
        #expect(f.an.loaded and f.an.w.errors == 0) catch |err| break :finish err;
        const m = f.unit("main.bsl");
        const g = f.unit("geo.bsl");
        #expect(f.edits(g, f.pos(g, "x: f32"), "px") == "geo.bsl:13:px = x, geo.bsl:17:px = x, geo.bsl:2:px, geo.bsl:6:px, main.bsl:5:px, main.bsl:8:px") catch |err| break :finish err;
        #expect(f.edits(m, f.pos(m, "Vec2{"), "Point") == "geo.bsl:12:Point, geo.bsl:16:Point, geo.bsl:1:Point, geo.bsl:5:Point, main.bsl:1:Point, main.bsl:5:Point, main.bsl:6:Point, main.bsl:6:Point") catch |err| break :finish err;
        #expect(f.edits(m, f.pos(m, "red;"), "crimson") == "geo.bsl:10:crimson, main.bsl:7:crimson, main.bsl:9:crimson") catch |err| break :finish err;
        #expect(f.edits(g, f.pos(g, "x * x"), "a") == "geo.bsl:13:x = a, geo.bsl:14:a, geo.bsl:14:a") catch |err| break :finish err;
        #expect(f.edits(g, f.pos(g, "x: f32, y: f32) Vec2"), "a") == "geo.bsl:16:a, geo.bsl:17:x = a") catch |err| break :finish err;
        #expect(f.edits(m, f.pos(m, "len2"), "length2") == "geo.bsl:12:length2, main.bsl:8:length2") catch |err| break :finish err;
        #expect(f.edits(m, f.pos(m, "geo.len2"), "g").starts_with("error: a module's name")) catch |err| break :finish err;
        #expect(f.edits(m, f.pos(m, "len2"), "has space") == "error: 'has space' isn't a name") catch |err| break :finish err;
        break :finish null;
    };
    f.deinit();
    if (failed_with) |failure| return failure;
}

test "LSP 的查询：悬停时展开类型（类型名上是它的轮廓；值上另起一块是它的类型的轮廓）、内存布局" {
    const files = [_][2][]const u8{
        .{ "app.bsl", "pub const Color = enum(u8) {\n    red,\n    green = 3,\n\n    pub fn warm(self: Color) bool {\n        return self == .red;\n    }\n};\n\nconst Point = struct { x: i32, y: i32 = 0 };\n\npub fn main() void {\n    const c: Color = .green;\n    const p = Point{ .x = 1 };\n    _ = c.warm();\n    _ = p.x;\n}\n" },
    };
    var f = Fixture.init(testing.allocator(), "hover_types", files[0..], "app.bsl") catch |err| return err;
    const failed_with: ?anyerror = finish: {
        const a = f.arena.allocator();
        const u = f.unit("app.bsl");
        #expect(f.an.loaded and f.an.w.errors == 0) catch |err| break :finish err;
        const ht = to_json(a, hover(f.an, a, u, f.pos(u, "Color = .green"), .utf16)); // 类型名上
        #expect(ht.index_of("pub const Color = enum(u8) {") != null and ht.index_of("    red,") != null and ht.index_of("    green = 3,") != null) catch |err| break :finish err;
        #expect(ht.index_of("pub fn warm(self: Color) bool") != null) catch |err| break :finish err;
        const hv = to_json(a, hover(f.an, a, u, f.pos(u, "c.warm"), .utf16)); // 值上：c: Color，下面是 Color 的轮廓
        #expect(hv.index_of("c: Color") != null and hv.index_of("    green = 3,") != null) catch |err| break :finish err;
        const hp = to_json(a, hover(f.an, a, u, f.pos(u, "p.x;"), .utf16));
        #expect(hp.index_of("const Point = struct {") != null and hp.index_of("    y: i32 = 0,") != null) catch |err| break :finish err;
        // 内存布局（同 rust-analyzer 的悬停）：大小、对齐，字段的偏移和大小
        #expect(hp.index_of("// 8 bytes, align 4 (") != null and hp.index_of("x: i32,  // @0, 4") != null and hp.index_of("y: i32 = 0,  // @4, 4") != null) catch |err| break :finish err;
        #expect(ht.index_of("// 1 byte, align 1 (") != null) catch |err| break :finish err;
        break :finish null;
    };
    f.deinit();
    if (failed_with) |failure| return failure;
}

test "LSP 的查询：调试时行尾的值（inlineValue）——停住那一行以前的参数和局部变量，一行上同一个名字一次" {
    const files = [_][2][]const u8{
        .{ "dbg.bsl", "fn add(x: u32) u32 {\n    const a: u32 = x;\n    var b = a + a;\n    b += a;\n    const c = b * 2;\n    return c;\n}\n\npub fn main() void {\n    _ = add(1);\n}\n" },
    };
    var f = Fixture.init(testing.allocator(), "inline_values", files[0..], "dbg.bsl") catch |err| return err;
    const a = f.arena.allocator();
    const u = f.unit("dbg.bsl");
    #expect(f.an.loaded and f.an.w.errors == 0) catch |err| { f.deinit(); return err; };
    const text = f.an.text_of(u).bytes;
    const stopped = f.pos(u, "b += a"); // 停在第 4 行
    const got = inline_values(f.an, a, u, 0, text.len as u32, stopped, .utf16);
    var seen: List(u8) = .{};
    for (got) |v| {
        const l = v.inline_value_variable_lookup;
        seen.append_slice(a, fmt.alloc_print(a, $"{l.range.start.line + 1}:{l.variable_name.?} ").!).!;
    }
    // 第 1 行的参数 x，第 2 行 a、x，第 3 行 b、a（a 用了两次只给一次），第 4 行 b、a；第 5 行以后的 c 不给，main 里的不给
    #expect(seen.items == "1:x 2:a 2:x 3:b 3:a 4:b 4:a ") catch |err| { seen.deinit(a); f.deinit(); return err; };
    seen.deinit(a);
    f.deinit();
}

test "LSP：缩小联合类型后保留原声明、引用和当前位置类型" {
    const source = "const Fault = enum { bad };\nfn read(v: u32 | Fault | null) u32 {\n    if (false and v == null) #compile_error_at(\"x\", ~(0 as usize), \"unreachable\");\n    if v is Fault { return 0; }\n    if v == null { return 1; }\n    return v + 1;\n}";
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = Fixture.init(testing.allocator(), "narrowed", files[0..], "app.bsl") catch |err| return err;
    const failed_with: ?anyerror = finish: {
        const u = f.unit("app.bsl");
        const a = f.arena.allocator();
        #expect(f.an.loaded and f.an.w.errors == 0) catch |err| break :finish err;
        const use = f.pos(u, "v + 1");
        #expect(to_json(a, hover(f.an, a, u, use, .utf16)).index_of("v: u32") != null) catch |err| break :finish err;
        #expect(to_json(a, definition(f.an, a, u, use, .utf16)).index_of("\"line\":1") != null) catch |err| break :finish err;
        #expect(references(f.an, a, u, f.pos(u, "v: u32"), true, .utf16).len == 5) catch |err| break :finish err;
        break :finish null;
    };
    f.deinit();
    if (failed_with) |failure| return failure;
}

test "LSP 的成员判断只标记运算符，名为 not 和 in 的参数仍是标识符" {
    const source = "fn inside(not: i32, in: i32) bool { return not not in 0..in and in in 1..5; }";
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = Fixture.init(testing.allocator(), "membership", files[0..], "app.bsl") catch |err| return err;
    const failed_with: ?anyerror = finish: {
        const u = f.unit("app.bsl");
        #expect(f.an.loaded and f.an.w.errors == 0) catch |err| break :finish err;
        const data = semantic_tokens(f.an, f.arena.allocator(), u, .utf16).data;
        var col: u32 = 0;
        var count: usize = 0;
        var i: usize = 0;
        while (i < data.len) : (i += 5) {
            col += data[i + 1];
            if (data[i + 3] != t_keyword) continue;
            const word = source[col .. col + data[i + 2]];
            #expect(word == (if (count == 0) "not" else "in")) catch |err| break :finish err;
            count += 1;
        }
        #expect(count == 3) catch |err| break :finish err;
        break :finish null;
    };
    f.deinit();
    if (failed_with) |failure| return failure;
}

test "LSP 的查询：悬停、跳转、找引用、大纲、着色、类型和参数提示、参数提示的签名" {
    const files = [_][2][]const u8{
        .{ "app.bsl", "// 答案\nconst answer: u32 = 42;\n\npub fn main() void {\n    const x = answer + 1;\n    _ = add(x, 2);\n}\n\n// 加起来\n// @param p 左边\nfn add(p: u32, q: u32) u32 {\n    return p + q;\n}\n" },
    };
    var f = Fixture.init(testing.allocator(), "queries", files[0..], "app.bsl") catch |err| return err;
    const failed_with: ?anyerror = finish: {
        const a = f.arena.allocator();
        const u = f.unit("app.bsl");
        #expect(f.an.loaded and f.an.w.errors == 0) catch |err| break :finish err;
        const h = to_json(a, hover(f.an, a, u, f.pos(u, "answer +"), .utf16));
        #expect(h.index_of("const answer: u32") != null and h.index_of("答案") != null) catch |err| break :finish err;
        const ha = to_json(a, hover(f.an, a, u, f.pos(u, "add(x"), .utf16));
        #expect(ha.index_of("fn add(p: u32, q: u32) u32") != null and ha.index_of("加起来") != null) catch |err| break :finish err;
        #expect(to_json(a, definition(f.an, a, u, f.pos(u, "answer +"), .utf16)).index_of("\"line\":1") != null) catch |err| break :finish err;
        #expect(references(f.an, a, u, f.pos(u, "answer: u32"), true, .utf16).len == 2) catch |err| break :finish err;
        const syms = to_json(a, document_symbols(f.an, a, u, .utf16));
        #expect(syms.index_of("\"name\":\"answer\"") != null and syms.index_of("\"name\":\"main\"") != null) catch |err| break :finish err;
        #expect(semantic_tokens(f.an, a, u, .utf16).data.len >= 5 * 8) catch |err| break :finish err;
        const hints = to_json(a, inlay_hints(f.an, a, u, 0, f.an.text_of(u).bytes.len as u32, .utf16));
        #expect(hints.index_of("\": u32\"") != null and hints.index_of("\"p:\"") != null and hints.index_of("\"q:\"") != null) catch |err| break :finish err;
        const text = f.an.text_of(u).bytes;
        const sig = to_json(a, signature_help(f.an, a, u, text, f.pos(u, "2);"), .utf16));
        #expect(sig.index_of("\"activeParameter\":1") != null and sig.index_of("左边") != null) catch |err| break :finish err;
        break :finish null;
    };
    f.deinit();
    if (failed_with) |failure| return failure;
}

test "LSP 的查询：重构——给函数加文档注释的骨架；把选中的表达式抽成常量，短路的右边不抽" {
    const files = [_][2][]const u8{
        .{ "app.bsl", "fn area(w: u32, h: u32) u32 {\n    return w * h + 1;\n}\n\npub fn main() void {\n    const ok = true and area(1, 2) > 0;\n    _ = ok;\n    _ = area(2, 3) * 2;\n}\n" },
    };
    var f = Fixture.init(testing.allocator(), "refactor", files[0..], "app.bsl") catch |err| return err;
    const failed_with: ?anyerror = finish: {
        const a = f.arena.allocator();
        const u = f.unit("app.bsl");
        const b = f.pos(u, "fn area");
        const doc_actions = to_json(a, code_actions(f.an, a, u, b, b, .utf16));
        #expect(doc_actions.index_of("Add a doc comment") != null and doc_actions.index_of("// \\n// @param w \\n// @param h \\n// @return \\n") != null) catch |err| break :finish err;
        const e = f.pos(u, "area(2, 3)");
        const ex = to_json(a, code_actions(f.an, a, u, e, e + 10, .utf16));
        #expect(ex.index_of("Extract into a constant 'value'") != null and ex.index_of("    const value = area(2, 3);\\n") != null and ex.index_of("\"newText\":\"value\"") != null) catch |err| break :finish err;
        const s = f.pos(u, "area(1, 2)");
        #expect(to_json(a, code_actions(f.an, a, u, s, s + 10, .utf16)).index_of("Extract") == null) catch |err| break :finish err; // and 的右边：提前算就不短路了
        break :finish null;
    };
    f.deinit();
    if (failed_with) |failure| return failure;
}

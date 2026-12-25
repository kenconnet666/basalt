//*
悬停：光标处的名字是什么——声明的那一行、它的文档，类型名上是它的轮廓（字段、方法），值上另起一块是它的类型的轮廓；
关键字、内建、属性给语言文档里的说明；悬停里出现的类型名都带着去处（点得开）。docs/syntax.md 里的代码块也答（hover_in_docs）。
查的是分析时记的索引和语法树（同 queries.bsl，别的查询在那里）。
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.fmt;
import std.core.collections.{List, RawList};
import std.lsp;
import std.lsp.{Encoding};
import basalt.syntax.ast;
import basalt.syntax.doc;
import basalt.front.checker.{Span};
import basalt.front.code_index.{kind_of_type, SymbolKind, detail_text};
import basalt.front.types;
import basalt.front.hir;
import .names as named_things;
import .analysis.{Analysis};
import .lang_docs;

import std.lsp.protocol;

pub fn hover(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, enc: Encoding) ?protocol.Hover {
    if (lang_name_at(an, unit, offset)) |ln| { // 编译器自带的 @属性、#内建：文档里那一行
        const head = if (ln.option.len != 0) fmt.alloc_print(a, $"@{ln.doc.name}(.{ln.option})")
            else fmt.alloc_print(a, $"{if (ln.attr) "@" else "#"}{ln.doc.name}");
        return .{
            .contents = .{ .markup_content = .{ .kind = "markdown", .value = lang_hover(an, a, head, &ln.doc, enc) } },
            .range = an.range(ln.span, enc)
        };
    }
    if (keyword_at(an, unit, offset)) |k| { // where / in / is / test …：解析器记下的当关键字用的名字：一句话说明
        const shown = fmt.alloc_print(a, $"```basalt\n{k.doc.word}\n```\n---\n{k.doc.text}");
        return .{
            .contents = .{ .markup_content = .{ .kind = "markdown", .value = shown } },
            .range = an.range(k.span, enc)
        };
    }
    var text: []const u8 = "";
    var docs: []const u8 = "";
    var at = Span{};
    var expanded: []const u8 = ""; // 值的类型的轮廓（同 TS 悬停时的展开）：枚举的成员、结构体的字段、方法
    var self = HoverSelf{}; // 悬停的这个名字的声明
    var of_type = Span{}; // 值的类型的声明
    var regions: RawList(Span) = .{}; // 悬停的文字照着的源码（名字的种类、去处从里面来）
    defer regions.deinit(a);
    var ty: ?*const types.Type = null; // 文字里写的类型：推出来的（const rows = …）源码里没写，名字从类型本身来
    var listed: ?*const types.Type = null; // 成员列在 expanded 里的那个类型（没有声明可照着抄的）
    if (ref_at(an, unit, offset)) |r| {
        text = detail_text(a, r);
        ty = r.detail.ty;
        at = if (covers(r.use, unit, offset)) r.use else r.decl; // 在声明上时借的引用：范围是声明
        self = .{ .decl = r.decl, .kind = r.kind, .is_mut = r.is_mut };
        of_type = r.of_type;
        if (r.kind == .field
                or r.kind == .enum_member
                or r.kind == .param
                or r.kind == .local
                or r.kind == .constant
                or r.kind == .variable) {
            // 字段、联合体的变体、参数、变量：悬停写着的类型（?Allocator、[]const u8）就是声明那一行里写的，名字（Allocator）也要能点过去
            if (an.known(r.decl) and r.decl.end > r.decl.begin) regions.push(a, decl_line_region(an, r.decl));
        }
        if (r.kind == .function or r.kind == .method) {
            if (fn_named_at(an, a, r.decl)) |n| {
                text = doc.fn_signature(a, an.text_of(r.decl.unit).bytes, n.data.fn_decl, null);
                regions.push(a, fn_header(n, r.decl.unit));
            }
            // 类型函数的调用（Combobox(City)）：签名底下是这一次造出来的类型。在声明上借来的引用不算（那是随便哪一次的）
            if (r.made != null and covers(r.use, unit, offset)) {
                expanded = outline_of(an, a, "", types.type_name(a, r.made.!), "", r.made.!) ?? "";
                if (expanded.len != 0) listed = r.made;
            }
        }
        if (is_type_kind(r.kind)) {
            if (type_outline(an, a, r.decl)) |o| {
                text = o;
                outline_regions(an, a, r.decl, &regions);
            }
        } else if (r.of_type.end > r.of_type.begin) {
            expanded = type_outline(an, a, r.of_type) ?? "";
            if (expanded.len != 0) outline_regions(an, a, r.of_type, &regions);
        }
        // 值的类型是类型函数造的（List(u32)）：没有可照着抄的声明，列这一次造出来的字段、方法
        if (expanded.len == 0 and !is_type_kind(r.kind) and r.kind != .function and r.kind != .method) {
            if (made_type(r.detail.ty)) |t| {
                expanded = outline_of(an, a, "", types.type_name(a, t), "", t) ?? "";
                if (expanded.len != 0) listed = t;
            }
        }
        docs = doc_of(an, a, r.decl, r.kind, an.span_text(at));
    } else if (decl_entry_at(an, unit, offset)) |d| { // 没人用到的声明
        const name = an.span_text(d.name);
        text = fmt.alloc_print(a, $"{kind_word(d.kind)} {name}");
        at = d.name;
        self = .{ .decl = d.name, .kind = d.kind, .is_mut = d.is_mut };
        if (d.kind == .function or d.kind == .method) {
            if (fn_named_at(an, a, d.name)) |n| {
                text = doc.fn_signature(a, an.text_of(d.name.unit).bytes, n.data.fn_decl, null);
                regions.push(a, fn_header(n, d.name.unit));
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
        for t, i in an.index.types.items, [0..) {
            if (covers(t.span, unit, offset)
                    and (best == null or width(t.span) < width(an.index.types.items[best].span)))
                best = i;
        }
        if (best) |i| {
            ty = an.index.types.items[i].ty;
            text = types.type_name(a, an.index.types.items[i].ty);
            at = an.index.types.items[i].span;
        } else {
            const x = scoped_hover(an, a, unit, offset) ?? return null;
            text = x.text;
            at = x.at;
            self = .{ .decl = x.decl, .kind = x.kind };
            docs = doc_of(an, a, x.decl, x.kind, an.span_text(at));
        }
    }
    var md: RawList(u8) = .{};
    md.append_slice(a, fmt.alloc_print(a, $"```basalt\n{text}\n```"));
    if (docs.len != 0) md.append_slice(a, fmt.alloc_print(a, $"\n---\n{docs}"));
    if (expanded.len != 0) md.append_slice(a, fmt.alloc_print(a, $"\n---\n```basalt\n{expanded}\n```"));
    hover_names(
        an, a, &md, fmt.alloc_print(a, $"{text}\n{expanded}"), regions.items, of_type, ty, listed, self, at, enc
    );
    return .{
        .contents = .{ .markup_content = .{ .kind = "markdown", .value = md.to_owned_slice(a) } },
        .range = an.range(at, enc)
    };
}

// 编译器自带的一样东西的悬停：是类型（#StructField）时先列出成员，再是文档里那一行
fn lang_hover(an: *const Analysis, a: mem.Allocator, head: []const u8, d: *const lang_docs.Doc, enc: Encoding) []u8 {
    const t = lang_type(an, d.name);
    var code = head;
    if (t) |x| { if (outline_of(an, a, "", head, "", x)) |o| code = o; }
    var md: RawList(u8) = .{};
    md.append_slice(a, fmt.alloc_print(
        a, $"```basalt\n{code}\n```\n---\n{d.text}\n\n（docs/syntax.md 第 {d.line} 行）"
    ));
    if (t) |x| hover_names(an, a, &md, code, &.{}, .{}, null, x, .{}, .{}, enc);
    return md.to_owned_slice(a);
}

// t 剥掉单个指针和可选以后是类型函数造出来的结构体 / 枚举 / 联合时是它
fn made_type(t0: ?*const types.Type) ?*const types.Type {
    var t = t0 ?? return null;
    while (true) {
        switch (t.data) {
            .pointer => |p| {
                if (p.many) return null;
                t = p.elem;
            },
            .optional => |o| t = o,
            else => break,
        }
    }
    const nd = named_of(t) ?? return null;
    return if (nd.env != null) t else null;
}

fn named_of(t: *const types.Type) ?*const types.Named {
    return switch (t.data) {
        .struct_ => |s| &s.named,
        .enum_ => |e| &e.named,
        .union_ => |u| &u.named,
        else => null,
    };
}

// 编译器自带的类型在文档里的那一条；写在源码里的类型是 null
fn doc_of_type(t: *const types.Type) ?lang_docs.Doc {
    const shown = (named_of(t) ?? return null).display;
    if (shown.starts_with("#")) return lang_docs.find(lang_docs.builtins[0..], shown[1..]);
    return if (shown == "builtin.Src") lang_docs.find(lang_docs.builtins[0..], "src") else null;
}

// 反过来：文档里叫 name 的是不是一个类型（这份分析里用到了才有）
fn lang_type(an: *const Analysis, name: []const u8) ?*types.Type {
    const tt = &an.tt;
    for x in ([_]?*types.Type{
        tt.struct_field, tt.enum_field, tt.decl_rec, tt.decl_kind, tt.param_rec, tt.part_rec, tt.type_kind
    }) {
        const t = x ?? continue;
        const d = doc_of_type(t) ?? continue;
        if (d.name == name) return t;
    }
    return null;
}

/// 点开悬停里编译器自带的类型：去处是 docs/syntax.md 的一行一列，那里说的是哪一样（不是源码，没有分析能查）
pub fn hover_in_docs(an: *const Analysis, a: mem.Allocator, at: protocol.Position, enc: Encoding) ?protocol.Hover {
    for d in lang_docs.builtins {
        if (d.line != at.line + 1 or d.column != at.character + 1) continue;
        const md = lang_hover(an, a, fmt.alloc_print(a, $"#{d.name}"), &d, enc);
        return .{ .contents = .{ .markup_content = .{ .kind = "markdown", .value = md } } };
    }
    return null;
}

// 声明的名字起、到这一行末尾（名字后面写的类型在里面）
fn decl_line_region(an: *const Analysis, decl: Span) Span {
    const text = an.text_of(decl.unit).bytes;
    var e = decl.end;
    while (e < text.len and text[e] != '\n') e += 1;
    return .{ .unit = decl.unit, .begin = decl.begin, .end = e };
}

// 悬停的文字里写到的名字：Markdown 的链接引用定义（渲染时不显示，VS Code 照旧），[名字]: 去处 "种类 修饰…"。
// 种类、修饰同语义着色（semantic_legend；同 semantic_tokens 按用到的地方、声明的地方记），去处是声明：file:///…#L行,列（从 1 数），
// 同一个名字指两处的写 <>。JetBrains 的插件读出来，签名、轮廓按编辑器的语义着色上色、名字照编辑器里 Ctrl+单击的规则做成链接
// （用户 2026-12-14 要的：悬停的着色、跳转和编辑器里一样，同 TS 的悬停）；种类对不上的同名的不写（分不清是哪个）。
// 名字从 regions 里用到的、声明的来，加上值的类型（of_type）和悬停的名字自己（带 declaration）；
// [basalt.declaration] 是悬停的名字自己的声明（插件的“去源码”、弹窗底下写的位置）
fn hover_names(
    an: *const Analysis, a: mem.Allocator, md: *RawList(u8), shown: []const u8, regions: []const Span, of_type: Span,
    ty: ?*const types.Type, listed: ?*const types.Type, self: HoverSelf, at: Span, enc: Encoding
) void {
    var names: RawList(HoverName) = .{};
    const has_self = an.known(self.decl) and self.decl.end > self.decl.begin;
    if (has_self)
        add_name(
            a, &names, shown, an.span_text(self.decl), self.decl, token_type(self.kind),
            token_mods(self.kind, self.is_mut) | m_declaration
        );
    for d in ([_]Span{ self.decl, of_type }) { if (unwritten(an, d)) |t| outline_names(an, a, &names, shown, t); }
    if (listed) |t| outline_names(an, a, &names, shown, t); // 成员列在里面的那个类型
    if (ty) |t| type_names(an, a, &names, shown, t, 0);
    // 到这里的名字是从类型本身来的（悬停的文字就是照它写的）：后面照源码、照作用域找到的同名的别的东西不算数
    for *n in names.items { n.sure = true; }
    for r in an.index.refs.items {
        const mods = token_mods(r.kind, r.is_mut);
        if (in_regions(regions, r.use))
            add_name(a, &names, shown, an.span_text(r.use), r.decl, token_type(r.kind), mods);
        if (r.decl.end > r.decl.begin and in_regions(regions, r.decl))
            add_name(a, &names, shown, an.span_text(r.decl), r.decl, token_type(r.kind), mods | m_declaration);
    }
    for d in an.index.decls.items {
        if (in_regions(regions, d.name))
            add_name(
                a, &names, shown, an.span_text(d.name), d.name, token_type(d.kind),
                token_mods(d.kind, d.is_mut) | m_declaration
            );
    }
    if (an.known(of_type) and of_type.end > of_type.begin) {
        const k = kind_of_decl(an, of_type);
        add_name(a, &names, shown, an.span_text(of_type), of_type, token_type(k), token_mods(k, false));
    }
    scoped_names(an, a, &names, shown, &.{ self.decl, of_type, at });
    var first = true;
    if (has_self) emit_name(an, a, md, &first, "basalt.declaration", self.decl, true, "", enc);
    const legend = semantic_legend();
    const bits = [_]u32{ m_declaration, m_readonly, m_constant }; // 同 token_modifiers 的顺序
    for n in names.items {
        if (n.many_kinds) continue;
        var title = List(u8).init(a);
        title.append_slice(legend.token_types[n.ty]);
        for m, i in legend.token_modifiers, [0..) {
            if (n.mods & bits[i] != 0) {
                title.push(' ');
                title.append_slice(m);
            }
        }
        if (n.line != 0) emit_in_docs(an, a, md, &first, &n, title.items)
        else emit_name(an, a, md, &first, n.name, n.decl, !n.many_decls and an.known(n.decl), title.items, enc);
        title.deinit();
    }
    names.deinit(a);
}

// 类型 t 写出来的那些名字：自己、泛型的实参、套着它的类型，指针 / 切片 / 可选 / 函数……里面的，匿名结构体的字段和它们的类型
pub fn type_names(
    an: *const Analysis, a: mem.Allocator, out: *RawList(HoverName), shown: []const u8, t: *const types.Type, depth: u32
) void {
    if (depth > 8 or out.items.len > 200) return;
    if (t.distinct_name) |d| return full_name(an, a, out, shown, d.name, .type);
    switch (t.data) {
        .pointer => |p| type_names(an, a, out, shown, p.elem, depth + 1),
        .slice => |s| type_names(an, a, out, shown, s.elem, depth + 1),
        .array => |x| type_names(an, a, out, shown, x.elem, depth + 1),
        .vector => |v| type_names(an, a, out, shown, v.elem, depth + 1),
        .optional => |e| type_names(an, a, out, shown, e, depth + 1),
        .error_union => |u| type_names(an, a, out, shown, u.payload, depth + 1),
        .gpu_buffer => |g| type_names(an, a, out, shown, g.elem, depth + 1),
        .closure => |sig| type_names(an, a, out, shown, sig, depth + 1),
        .function => |f| {
            for p in f.params { type_names(an, a, out, shown, p, depth + 1); }
            type_names(an, a, out, shown, f.ret, depth + 1);
        },
        .struct_ => |s| {
            if (!s.structural()) return named_names(an, a, out, shown, t, depth);
            for *f in s.fields.items {
                if (f.origin.end > f.origin.begin and an.known(f.origin))
                    add_name(a, out, shown, f.name, f.origin, token_type(.field), 0);
                type_names(an, a, out, shown, f.ty, depth + 1);
            }
        },
        .enum_, .union_ => named_names(an, a, out, shown, t, depth),
        .interface_ => |i| {
            full_name(an, a, out, shown, i.name[0 .. i.name.index_of("(") ?? i.name.len], .interface_);
            if (i.env) |env| env_names(an, a, out, shown, env, depth);
        },
        else => {},
    }
}

fn named_names(
    an: *const Analysis, a: mem.Allocator, out: *RawList(HoverName), shown: []const u8, t: *const types.Type, depth: u32
) void {
    const nd = named_of(t) ?? return;
    if (nd.name_span.end > nd.name_span.begin and nd.unit < an.unit_count()) {
        const decl = Span{ .unit = nd.unit, .begin = nd.name_span.begin, .end = nd.name_span.end };
        if (an.known(decl)) add_name(a, out, shown, an.span_text(decl), decl, token_type(kind_of_type(t)), 0);
    } else if (maker_of(an, a, nd)) |f| {
        add_name(a, out, shown, an.span_text(f), f, token_type(.function), 0);
    } else if (doc_of_type(t)) |d| {
        const name = if (d.name == "src") "Src" else d.name;
        if (has_word(shown, name) and !named(out.items, name))
            out.push(a, .{
                .name,
                .decl = .{},
                .ty = token_type(kind_of_type(t)),
                .mods = 0,
                .line = d.line,
                .column = d.column
            });
    }
    if (nd.env) |env| env_names(an, a, out, shown, env, depth);
    if (nd.outer) |o| type_names(an, a, out, shown, o, depth + 1);
}

// 类型函数造的类型（fn Keyed(Row: type, Key: type) type { return struct { … }; }）没有自己的名字，写出来叫函数的名字：
// 指到包着它的 struct { … } 的那个函数（套着几层的取最里面的）
fn maker_of(an: *const Analysis, a: mem.Allocator, nd: *const types.Named) ?Span {
    if (nd.unit >= an.unit_count() or nd.span.end <= nd.span.begin) return null;
    var best: ?Span = null;
    var narrow: u32 = 0;
    for x in fn_nodes(an, a, nd.unit) {
        const at = x.node.span;
        if (at.begin > nd.span.begin or nd.span.end > at.end) continue;
        if (best != null and at.end - at.begin >= narrow) continue;
        const name = x.node.data.fn_decl.name_span;
        narrow = at.end - at.begin;
        best = Span{ .unit = nd.unit, .begin = name.begin, .end = name.end };
    }
    const found = best ?? return null;
    return if (an.known(found)) found else null;
}

// 泛型的实参：类型，或者一个值（它的类型的名字也写在里面）
fn env_names(
    an: *const Analysis, a: mem.Allocator, out: *RawList(HoverName), shown: []const u8, env: *const hir.Env, depth: u32
) void {
    for *kv in env.items {
        switch (kv.value) {
            .ty => |t| type_names(an, a, out, shown, t, depth + 1),
            .expr => |e| type_names(an, a, out, shown, e.ty, depth + 1),
            else => {},
        }
    }
}

fn full_name(
    an: *const Analysis, a: mem.Allocator, out: *RawList(HoverName), shown: []const u8, name: []const u8,
    kind: SymbolKind
) void {
    const x = named_things.by_full_name(an, name) ?? return;
    if (an.known(x.decl)) add_name(a, out, shown, an.span_text(x.decl), x.decl, token_type(kind), 0);
}

// 前面没说到的、说得不一样的（登记里几处同名）类型名：照写着它们的那段源码（悬停的名字的声明、它的类型的声明）的作用域去找（names.bsl）
fn scoped_names(
    an: *const Analysis, a: mem.Allocator, out: *RawList(HoverName), shown: []const u8, places: []const Span
) void {
    var i: usize = 0;
    while (i < shown.len) {
        if (!ascii.is_ident(shown[i])) {
            i += 1;
            continue;
        }
        const from = i;
        while (i < shown.len and ascii.is_ident(shown[i])) i += 1;
        const word = shown[from..i];
        if (!ascii.is_upper(word[0])) continue; // 类型照约定都是大写开头
        var old: ?*HoverName = null;
        for *n in out.items { if (n.name == word) old = n; }
        if (old) |n| {
            if (!n.many_kinds and !n.many_decls and an.known(n.decl) and n.decl.end > n.decl.begin) continue;
            if (n.sure and n.line != 0) continue; // 编译器自带的类型：去处在文档里
        }
        var hit = false;
        for at in places {
            if (at.end <= at.begin) continue;
            const of = qualifier(shown, from);
            const x = (if (of.len != 0) named_things.find_in(an, a, at, of, word)
                else named_things.find(an, a, at, word)) ?? continue;
            if (!an.known(x.decl)) continue;
            const found = HoverName{ .name = word, .decl = x.decl, .ty = token_type(x.kind), .mods = 0 };
            if (old) |n| n.* = found else out.push(a, found);
            hit = true;
            break;
        }
        if (!hit and qualifier(shown, from).len == 0) {
            for at in places { // 直接看不见的：这个文件 import 的模块里的（写的时候带着模块名）
                if (at.end <= at.begin) continue;
                const x = named_things.find_imported(an, at, word) ?? continue;
                if (!an.known(x.decl)) continue;
                const found = HoverName{ .name = word, .decl = x.decl, .ty = token_type(x.kind), .mods = 0 };
                if (old) |n| n.* = found else out.push(a, found); // 登记里有它但不知道指哪（泛型的占位实例里）：换成找到的
                break;
            }
        }
    }
}

// text[at..] 的名字前面写着的 名字.（mem.Allocator 的 mem）；没有是空的
fn qualifier(text: []const u8, at: usize) []const u8 {
    if (at < 2 or text[at - 1] != '.') return "";
    var end = at - 1;
    if (text[end - 1] == ')') { // Adapter(C, D).SessionOf：看括号前面的名字
        var open: u32 = 0;
        while (end > 0) {
            end -= 1;
            if (text[end] == ')') open += 1;
            if (text[end] == '(') open -= 1;
            if (open == 0) break;
        }
    }
    var from = end;
    while (from > 0 and ascii.is_ident(text[from - 1])) from -= 1;
    return text[from..end];
}

// 索引里没有的名字（依赖包的函数体里、没人用的泛型的参数）：照作用域找到声明，按声明写
fn scoped_hover(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32) ?ScopedHover {
    const text = an.text_of(unit).bytes;
    var from = #min(offset as usize, text.len);
    while (from > 0 and ascii.is_ident(text[from - 1])) from -= 1;
    var to = from;
    while (to < text.len and ascii.is_ident(text[to])) to += 1;
    if (to == from) return null;
    const word = text[from..to];
    const at = Span{ .unit, .begin = from as u32, .end = to as u32 };
    const of = qualifier(text, from);
    const x = (if (of.len != 0) named_things.find_in(an, a, at, of, word)
        else named_things.find(an, a, at, word)) ?? return null;
    if (!an.known(x.decl)) return null;
    if (x.kind == .type_param)
        return .{ .at, .decl = x.decl, .kind = x.kind, .text = fmt.alloc_print(a, $"type parameter {word}") };
    if (fn_named_at(an, a, x.decl)) |n|
        return .{
            .at,
            .decl = x.decl,
            .kind = .function,
            .text = doc.fn_signature(a, an.text_of(x.decl.unit).bytes, n.data.fn_decl, null)
        };
    return .{
        .at,
        .decl = x.decl,
        .kind = x.kind,
        .text = type_outline(an, a, x.decl) ?? fmt.alloc_print(a, $"{kind_word(x.kind)} {word}")
    };
}

const ScopedHover = struct { at: Span, decl: Span, kind: SymbolKind, text: []const u8 };

const HoverSelf = struct { decl: Span = .{}, kind: SymbolKind = .local, is_mut: bool = false };

pub const HoverName = struct {
    name: []const u8,
    decl: Span,
    ty: u32,
    mods: u32,
    many_decls: bool = false,
    many_kinds: bool = false,
    sure: bool = false, // 从悬停的那个类型本身来的：别处同名的不改它
    line: u32 = 0, // 编译器自带的类型：去处是 docs/syntax.md 的这一行、这一列
    column: u32 = 0
};

// 记一个名字（shown 里写着的才记）；同名的先记的为准，去处对不上的记下来（同一个声明说成两种——类型函数造的类型
// 一处说是结构体、一处说是函数——不算对不上）
fn add_name(
    a: mem.Allocator, out: *RawList(HoverName), shown: []const u8, name: []const u8, decl: Span, ty: u32, mods: u32
) void {
    if (!has_word(shown, name)) return;
    for *n in out.items {
        if (n.name != name) continue;
        if (n.sure or (n.decl.unit == decl.unit and n.decl.begin == decl.begin)) return;
        n.many_decls = true;
        if (n.ty != ty) n.many_kinds = true;
        return;
    }
    out.push(a, .{ .name, .decl, .ty, .mods });
}

// [StructField]: file:///…/docs/syntax.md#L行,列 "struct"
fn emit_in_docs(
    an: *const Analysis, a: mem.Allocator, md: *RawList(u8), first: *bool, n: *const HoverName, title: []const u8
) void {
    const d = lang_docs.Doc{ .name = n.name, .line = n.line, .column = n.column, .text = "" };
    const to = lang_location(an, a, d) ?? return;
    md.append_slice(a, fmt.alloc_print(
        a, $"{if (first.*) "\n\n" else "\n"}[{n.name}]: {to.uri}#L{n.line},{n.column} \"{title}\""
    ));
    first.* = false;
}

fn named(xs: []const HoverName, name: []const u8) bool {
    for x in xs { if (x.name == name) return true; }
    return false;
}

fn emit_name(
    an: *const Analysis, a: mem.Allocator, md: *RawList(u8), first: *bool, label: []const u8, decl: Span, located: bool,
    title: []const u8, enc: Encoding
) void {
    var dest: []const u8 = "<>";
    if (located) {
        if (lsp.path_to_uri(a, an.path_of(decl.unit))) |uri| {
            const p = an.position(decl.unit, decl.begin, enc);
            dest = fmt.alloc_print(a, $"{uri}#L{p.line + 1},{p.character + 1}");
        } else |_| {}
    }
    md.append_slice(a, if (first.*) "\n\n" else "\n");
    first.* = false;
    if (title.len == 0) {
        md.append_slice(a, fmt.alloc_print(a, $"[{label}]: {dest}"));
    } else {
        md.append_slice(a, fmt.alloc_print(a, $"[{label}]: {dest} \"{title}\""));
    }
}

fn in_regions(regions: []const Span, s: Span) bool {
    for g in regions {
        if (s.unit == g.unit and g.begin <= s.begin and s.end <= g.end) return true;
    }
    return false;
}

// 声明 decl 的种类（值的类型的声明：指到它的引用、没人用的声明里找；找不到当类型）
fn kind_of_decl(an: *const Analysis, decl: Span) SymbolKind {
    for r in an.index.refs.items {
        if (r.decl.unit == decl.unit and r.decl.begin == decl.begin) return r.kind;
    }
    for d in an.index.decls.items {
        if (d.name.unit == decl.unit and d.name.begin == decl.begin) return d.kind;
    }
    return .type;
}

// text 里有没有单独的一个词 name（前后不是名字里的字符）
fn has_word(text: []const u8, name: []const u8) bool {
    if (name.len == 0) return false;
    var from: usize = 0;
    while (from + name.len <= text.len) {
        const i = from + (text[from..].index_of(name) ?? return false);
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
fn outline_regions(an: *const Analysis, a: mem.Allocator, decl: Span, out: *RawList(Span)) void {
    if (!an.known(decl)) return;
    const node = type_node(an.prog.units.items[decl.unit].module.decls, decl.begin) ?? return;
    const value = node.data.var_decl.value ?? return;
    const text = an.text_of(decl.unit).bytes;
    const brace = text[value.span.begin..value.span.end].index_of("{") ?? return;
    out.push(a, .{ .unit = decl.unit, .begin = node.span.begin, .end = (value.span.begin + brace + 1) as u32 });
    switch (value.data) {
        .container_type => |ct| {
            for f in ct.fields {
                const end = if (f.value) |v| v.span.end else if (f.ty) |t| t.span.end else f.span.end;
                out.push(a, .{ .unit = decl.unit, .begin = f.span.begin, .end });
            }
            for d in ct.decls {
                if (d.data == .fn_decl) out.push(a, fn_header(d, decl.unit));
            }
        },
        .interface_type => |it| {
            for m in it.methods { out.push(a, fn_header(m, decl.unit)); }
        },
        else => {},
    }
}

// 一个类型的内存布局（悬停时写在轮廓里）：头一行“大小、对齐（按哪个目标）”，结构体的字段各一句“偏移、大小”（按源码里字段的先后）；
// 同 #size_of / #offset_of 按分析的目标算。泛型的模板（没有具体的类型）、按位紧排的字段不写
const TypeLayout = struct { head: []const u8, fields: []const []const u8 };

// 声明在 decl 的那个顶层的名字指的类型（const X = struct { … }、别名、类型函数造的）
fn type_of_decl(an: *const Analysis, decl: Span) ?*types.Type {
    if (decl.unit >= an.w.mods.len or !an.known(decl)) return null;
    const m = &an.w.mods[decl.unit];
    const i = m.syms.get(an.span_text(decl)) ?? return null;
    const s = &m.symbols.items[i];
    return if (s.span.begin == decl.begin) s.ty else null;
}

// 声明在 decl 的类型在那里没有写体（const Topic = query.table("t").fields(…)、const Ints = RawList(i32)）：是哪个类型；写着体的给 null
fn unwritten(an: *const Analysis, decl: Span) ?*types.Type {
    const t = type_of_decl(an, decl) ?? return null;
    switch (t.data) { .struct_, .enum_, .union_ => {}, else => return null }
    if (type_node(an.prog.units.items[decl.unit].module.decls, decl.begin)) |n| {
        const v = n.data.var_decl.value ?? return null;
        if (v.data == .container_type or v.data == .interface_type) return null;
    }
    return t;
}

fn layout_of(an: *const Analysis, a: mem.Allocator, decl: Span) ?TypeLayout {
    const t = type_of_decl(an, decl) ?? return null;
    const lay = &an.tt.layout;
    const size = types.type_size(lay, t);
    const head = fmt.alloc_print(
        a, $"{size} byte{if (size == 1) "" else "s"}, align {types.type_align(lay, t)} ({an.w.opts.target.name()})"
    );
    if (t.data != .struct_) return .{ .head, .fields = &.{} };
    const st = t.data.struct_;
    const notes = mem.alloc(a, []const u8, st.fields.items.len);
    for f, k in st.fields.items, [0..) {
        notes[k] = if (st.backing != null) fmt.alloc_print(a, $"bits {st.bit_offset.items[k]}…")
            else fmt.alloc_print(a, $"@{types.field_offset(lay, st, k)}, {types.type_size(lay, f.ty)}");
    }
    return .{ .head, .fields = notes };
}

// 悬停时出轮廓的：.type 是类型构造器（const Hmac(H: type) = struct { … }）和别名
fn is_type_kind(k: SymbolKind) bool {
    return k == .struct_ or k == .enum_ or k == .union_ or k == .interface_ or k == .type;
}

// 一个类型展开成的轮廓（悬停用）：声明头照源码，字段 / 枚举的成员 / 联合的变体照源码（名字到值或者类型的结尾），
// 方法写签名（同大纲）；超过 max 行的截断、说还有几个。decl 是类型的名字。那里没有写体的（类型函数造的、别名）从类型本身列；
// 不是结构体、枚举、联合的别名（const Bytes = []u8）是 null
fn type_outline(an: *const Analysis, a: mem.Allocator, decl: Span) ?[]const u8 {
    if (!an.known(decl)) return null;
    if (unwritten(an, decl)) |t| return outline_from_type(an, a, decl, t);
    const node = type_node(an.prog.units.items[decl.unit].module.decls, decl.begin) ?? return null;
    const vd = node.data.var_decl;
    const value = vd.value ?? return null;
    const text = an.text_of(decl.unit).bytes;
    const brace = text[value.span.begin..value.span.end].index_of("{") ?? return null;
    var lines = List([]const u8).init(a);
    switch (value.data) {
        .container_type => |ct| {
            for f in ct.fields {
                const end = if (f.value) |v| v.span.end else if (f.ty) |t| t.span.end else f.span.end;
                lines.push(fmt.alloc_print(a, $"{text[f.span.begin..end]},"));
            }
            for d in ct.decls {
                if (d.data == .fn_decl) lines.push(doc.fn_signature(a, text, d.data.fn_decl, null));
            }
        },
        .interface_type => |it| {
            for m in it.methods { lines.push(doc.fn_signature(a, text, m.data.fn_decl, null)); }
        },
        else => { lines.deinit(); return null; },
    }
    const max = 40;
    var out = List(u8).init(a);
    const lay = layout_of(an, a, decl); // 大小、对齐、字段的偏移（同 rust-analyzer 的悬停）
    if (lay != null) out.append_slice(fmt.alloc_print(a, $"// {lay.head}\n"));
    out.append_slice(text[node.span.begin .. value.span.begin + brace + 1]); // pub const Color = enum(u8) {
    for l, i in lines.items[0..#min(lines.items.len, max)], [0..) {
        const note: []const u8 = if (lay != null
            and i < lay.fields.len
            and lay.fields[i].len != 0) fmt.alloc_print(a, $"  // {lay.fields[i]}")
            else "";
        out.append_slice(fmt.alloc_print(a, $"\n    {l}{note}"));
    }
    if (lines.items.len > max) out.append_slice(fmt.alloc_print(a, $"\n    // … {lines.items.len - max} more"));
    out.append_slice("\n}");
    const outcome: ?[]const u8 = out.to_owned_slice();
    lines.deinit();
    return outcome;
}

// const Topic = struct { // query.table("t").fields(…) 和定下来的字段、成员、变体、方法
fn outline_from_type(an: *const Analysis, a: mem.Allocator, decl: Span, t: *const types.Type) ?[]const u8 {
    const lay = if (layout_of(an, a, decl)) |l| fmt.alloc_print(a, $"// {l.head}\n") else "";
    return outline_of(an, a, lay, fmt.alloc_print(a, $"const {an.span_text(decl)}"), made_from(an, a, decl), t);
}

fn outline_of(
    an: *const Analysis, a: mem.Allocator, above: []const u8, head: []const u8, note: []const u8, t: *const types.Type
) ?[]const u8 {
    var lines = List([]const u8).init(a);
    defer lines.deinit();
    const nd = named_of(t) ?? return null;
    switch (t.data) {
        .struct_ => |s| for f in s.fields.items {
            lines.push(fmt.alloc_print(a, $"{f.name}: {types.type_name(a, f.ty)},"));
        },
        .enum_ => |e| for m in e.members.items { lines.push(fmt.alloc_print(a, $"{m.name} = {m.value},")); },
        .union_ => |u| for v in u.variants.items {
            lines.push(if (v.payload.data == .void_) fmt.alloc_print(a, $"{v.name},")
                else fmt.alloc_print(a, $"{v.name}: {types.type_name(a, v.payload)},"));
        },
        else => {},
    }
    if (nd.unit < an.unit_count()) { // 方法照写着它们的那段源码
        const text = an.text_of(nd.unit).bytes;
        for d in body_decls(nd) { if (d.data == .fn_decl) lines.push(doc.fn_signature(a, text, d.data.fn_decl, null)); }
    }
    const max = 40;
    var out = List(u8).init(a);
    out.append_slice(above);
    const kind = switch (t.data) { .struct_ => "struct", .enum_ => "enum", else => "union(enum)" };
    out.append_slice(fmt.alloc_print(a, $"{head} = {kind} {{{note}"));
    for l in lines.items[0..#min(lines.items.len, max)] { out.append_slice(fmt.alloc_print(a, $"\n    {l}")); }
    if (lines.items.len > max) out.append_slice(fmt.alloc_print(a, $"\n    // … {lines.items.len - max} more"));
    out.append_slice("\n}");
    return out.to_owned_slice();
}

fn body_decls(nd: *const types.Named) []*ast.Node {
    const d = nd.decl ?? return &.{};
    return if (d.data == .container_type) d.data.container_type.decls else &.{};
}

// 右边写的是什么：短的照抄，长的调用写成 query.table("t").fields(…)
fn made_from(an: *const Analysis, a: mem.Allocator, decl: Span) []const u8 {
    const n = type_node(an.prog.units.items[decl.unit].module.decls, decl.begin) ?? return "";
    const v = n.data.var_decl.value ?? return "";
    const text = an.text_of(decl.unit).bytes;
    const whole = text[v.span.begin..v.span.end];
    if (whole.len <= 60 and whole.index_of("\n") == null) return fmt.alloc_print(a, $" // {whole}");
    if (v.data != .call) return "";
    const callee = v.data.call.callee.span;
    return fmt.alloc_print(a, $" // {text[callee.begin..callee.end]}(…)");
}

// outline_from_type 里写到的名字和它们的去处
fn outline_names(
    an: *const Analysis, a: mem.Allocator, out: *RawList(HoverName), shown: []const u8, t: *const types.Type
) void {
    const nd = named_of(t) ?? return;
    const member: Fn([]const u8, Span, ast.Span, SymbolKind) void = |name, origin, sp, kind| => {
        const at = if (origin.end != 0) origin else Span{ .unit = nd.unit, .begin = sp.begin, .end = sp.end };
        if (at.end > at.begin and an.known(at)) add_name(a, out, shown, name, at, token_type(kind), 0);
    };
    switch (t.data) {
        .struct_ => |s| for f in s.fields.items {
            member(f.name, f.origin, f.span, .field);
            type_names(an, a, out, shown, f.ty, 1);
        },
        .enum_ => |e| for m in e.members.items { member(m.name, m.origin, m.span, .enum_member); },
        .union_ => |u| for v in u.variants.items {
            member(v.name, v.origin, v.span, .enum_member);
            type_names(an, a, out, shown, v.payload, 1);
        },
        else => {},
    }
    for d in body_decls(nd) {
        if (d.data == .fn_decl) member(d.data.fn_decl.name, .{}, d.data.fn_decl.name_span, .method);
    }
}

// 名字从 name_at 起的类型声明（const X = struct / enum / union / interface { … }；套在类型里的也找）
fn type_node(decls: []*ast.Node, name_at: u32) ?*ast.Node {
    for d in decls {
        if (d.data != .var_decl) continue;
        const vd = d.data.var_decl;
        if (vd.name_span.begin == name_at) return d;
        const v = vd.value ?? continue;
        if (v.data == .container_type) {
            if (type_node(v.data.container_type.decls, name_at)) |n| return n;
        }
    }
    return null;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.io;

test "LSP 的查询：悬停时展开类型（类型名上是它的轮廓；值上另起一块是它的类型的轮廓）、内存布局" {
    const files = [_][2][]const u8{
        .{
            "app.bsl",
            "pub const Color = enum(u8) {\n    red,\n    green = 3,\n\n    pub fn warm(self: Color) bool {\n        return self == .red;\n    }\n};\n\nconst Point = struct { x: i32, y: i32 = 0 };\n\npub fn main() void {\n    const c: Color = .green;\n    const p = Point{ .x = 1 };\n    _ = c.warm();\n    _ = p.x;\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "hover_types", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const ht = to_json(a, hover(f.an, a, u, f.pos(u, "Color = .green"), .utf16)); // 类型名上
    try #expect(ht.index_of("pub const Color = enum(u8) {") != null
        and ht.index_of("    red,") != null
        and ht.index_of("    green = 3,") != null);
    try #expect(ht.index_of("pub fn warm(self: Color) bool") != null);
    const hv = to_json(a, hover(f.an, a, u, f.pos(u, "c.warm"), .utf16)); // 值上：c: Color，下面是 Color 的轮廓
    try #expect(hv.index_of("c: Color") != null and hv.index_of("    green = 3,") != null);
    const hp = to_json(a, hover(f.an, a, u, f.pos(u, "p.x;"), .utf16));
    try #expect(hp.index_of("const Point = struct {") != null and hp.index_of("    y: i32 = 0,") != null);
    // 内存布局（同 rust-analyzer 的悬停）：大小、对齐，字段的偏移和大小
    try #expect(hp.index_of("// 8 bytes, align 4 (") != null
        and hp.index_of("x: i32,  // @0, 4") != null
        and hp.index_of("y: i32 = 0,  // @4, 4") != null);
    try #expect(ht.index_of("// 1 byte, align 1 (") != null);
}

test "LSP 的查询：解析器记成关键字的每个词（is、not、in、test……）悬停都有一句说明" {
    const files = [_][2][]const u8{
        .{
            "app.bsl",
            "const Shape = union(enum) { circle: f32, square: f32 };\n\nfn area(s: Shape, xs: []const u8) f32 {\n    if (s is .circle r) return r;\n    if (s is not .square) return 0;\n    for x in xs {\n        if (x not in [0..3)) return 1;\n    }\n    return 2;\n}\n\ntest \"t\" {\n}\n\npub fn main() void {\n    _ = area(.{ .circle = 1 }, \"ab\");\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "hover_keywords", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const text = f.an.prog.units.items[u].text;
    const words = f.an.prog.units.items[u].module.keywords;
    try #expect(words.len >= 7); // is、is not、in、not in、test
    // 2026-12-24 以前 is 没有说明（keyword_docs 里漏了）：悬停落到别的东西上，或者什么都没有
    for k in words {
        const word = text[k.begin..k.end];
        const got = to_json(a, hover(f.an, a, u, k.begin, .utf16));
        if (!got.contains(fmt.alloc_print(a, $"`{word} ")) and !got.contains(fmt.alloc_print(a, $" {word} "))) {
            io.eprintln($"no hover text for keyword '{word}': {got}");
            return error.keyword_without_doc;
        }
    }
}

test "LSP 的查询：悬停在类型函数的调用上，签名底下列出这一次造出来的类型的成员" {
    const files = [_][2][]const u8{
        .{
            "app.bsl",
            "pub fn Pair(T: type) type {\n    return struct {\n        left: T,\n        right: ?T = null,\n\n        pub fn first(own: *const Pair(T)) T {\n            return own.left;\n        }\n    };\n}\n\nconst Wide = Pair(u64);\n\npub fn main() void {\n    const p = Pair(i32){ .left = 1 };\n    const w: Pair(bool) = .{ .left = true };\n    _ = p.first() + (if (w.left) 1 else 0) + (Wide{ .left = 2 }).left as i32;\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "hover_type_call", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    // 字面量前面的、类型位置上的、别名右边的：各是各的实参
    const lit = to_json(a, hover(f.an, a, u, f.pos(u, "Pair(i32){"), .utf16));
    try #expect(lit.contains("pub fn Pair(T: type) type") and lit.contains("Pair(i32) = struct {"));
    try #expect(lit.contains("    left: i32,") and lit.contains("    right: ?i32,") and lit.contains("pub fn first("));
    const typed = to_json(a, hover(f.an, a, u, f.pos(u, "Pair(bool) ="), .utf16));
    try #expect(typed.contains("Pair(bool) = struct {") and typed.contains("    left: bool,"));
    const alias = to_json(a, hover(f.an, a, u, f.pos(u, "Pair(u64);"), .utf16));
    try #expect(alias.contains("Pair(u64) = struct {") and alias.contains("    left: u64,"));
    // 声明上只有签名：不拿随便哪一次调用的结果充数
    const decl = to_json(a, hover(f.an, a, u, f.pos(u, "Pair(T: type)"), .utf16));
    try #expect(decl.contains("pub fn Pair(T: type) type") and !decl.contains("= struct {"));
}

test "LSP 的查询：类型函数造的类型、别名没有写体，悬停照样列出成员，名字指到写它们的那一行" {
    const files = [_][2][]const u8{
        .{
            "app.bsl",
            "fn Row(comptime xs: $X) type {\n    comptime var fs: [#fields(X).len]#StructField = undefined;\n    comptime {\n        for f, i in #fields(X), [0..) {\n            fs[i] = .{ .name = f.name, .type = i32 };\n        }\n    }\n    return #Struct(&fs);\n}\n\nconst Box(T: type) = struct {\n    item: T,\n\n    pub fn get(self: *const Box(T)) T {\n        return self.item;\n    }\n};\n\nconst Topic = Row(.{\n    .id = 1 as i32,\n    .stars = 2 as i32\n});\nconst Held = Box(Topic);\n\npub fn main() void {\n    const t = Topic{ .id = 1, .stars = 2 };\n    const h = Held{ .item = t };\n    _ = h.get().id + t.stars;\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "hover_made", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const made = to_json(a, hover(f.an, a, u, f.pos(u, "Topic{ .id"), .utf16));
    try #expect(made.contains("const Topic = struct { // Row(…)") and made.contains("    stars: i32,"));
    try #expect(made.contains("[stars]: ") and made.contains("#L21,6")); // 指到 .stars = 2 那一行
    const value = to_json(a, hover(f.an, a, u, f.pos(u, "t.stars"), .utf16));
    try #expect(value.contains("t: Topic") and value.contains("    id: i32,"));
    const held = to_json(a, hover(f.an, a, u, f.pos(u, "Held{ .item"), .utf16));
    // 编译器自带的类型：直接悬停列出成员；别处写到它时去处是文档里那一行，点过去还是这一份
    const own = to_json(a, hover(f.an, a, u, f.pos(u, "StructField = undefined"), .utf16));
    try #expect(own.contains("#StructField = struct {") and own.contains("    default: "));
    const list = to_json(a, hover(f.an, a, u, f.pos(u, "fs[i]"), .utf16));
    try #expect(list.contains("[StructField]: ") and list.contains("docs/syntax.md#L"));
    const d = lang_docs.find(lang_docs.builtins[0..], "StructField").!;
    const there = hover_in_docs(f.an, a, .{ .line = d.line - 1, .character = d.column - 1 }, .utf16);
    try #expect(to_json(a, there).contains("#StructField = struct {"));
    try #expect(hover_in_docs(f.an, a, .{ .line = d.line - 1, .character = 0 }, .utf16) == null);
    try #expect(held.contains("struct { // Box(Topic)")
        and held.contains("    item: Topic,")
        and held.contains("pub fn get("));
}

test "LSP 的查询：悬停和行内提示里的类型名都有去处——推出来的类型、匿名结构体的字段、类型函数、类型参数、Self、模块.名字" {
    const files = [_][2][]const u8{
        .{
            "app.bsl",
            \\import .geo;
            \\import .geo.{Bag, Point};
            \\const Extra = struct { code: u32 = 0 };
            \\fn rows(xs: []const Point) []const Point { return xs; }
            \\pub fn main() void {
            \\    const one = geo.origin();
            \\    const got = rows(&.{one});
            \\    const bag = Bag(Extra){ .x = .{} };
            \\    _ = bag.with(.{});
            \\    const made = .{ .extra = Extra{}, .at = one };
            \\    _ = .{ got, made };
            \\}
        },
        .{
            "geo.bsl",
            \\pub const Point = struct { x: i32 = 0 };
            \\pub fn origin() Point { return .{}; }
            \\pub fn Bag(T: type) type {
            \\    return struct {
            \\        x: T,
            \\        pub fn with(self: Self, y: T) Bag(T) { return if (true) .{ .x = y } else self; }
            \\    };
            \\}
        }
    };
    var f = try Fixture.init(testing.allocator(), "hover_links", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    const got = hover(f.an, a, u, f.pos(u, "got ="), .utf8).!.contents.markup_content.value; // got: []const Point，源码里没写
    try #expect(got.contains("[Point]: file:///") and got.contains("geo.bsl#L1,11"));
    const bag = hover(f.an, a, u, f.pos(u, "bag ="), .utf8).!.contents.markup_content.value;
    try #expect(bag.contains("[Extra]: file:///") and bag.contains("app.bsl#L3,7"));
    const made = hover(f.an, a, u, f.pos(u, "made ="), .utf8).!.contents.markup_content.value;
    try #expect(made.contains("[Extra]: file:///") and made.contains("[Point]: file:///"));
    const with = hover(f.an, a, u, f.pos(u, "with("), .utf8).!.contents.markup_content.value; // 签名里的：geo.bsl 里才有的名字
    try #expect(with.contains("[T]: file:///") and with.contains("geo.bsl#L3,12"));
    try #expect(with.contains("[Self]: file:///") and with.contains("[Bag]: file:///"));
    for h in inlay_hints(f.an, a, u, 0, f.an.text_of(u).bytes.len as u32, .utf8) { // 类型的提示：名字那一段有位置
        var word = "";
        for p in h.label.inlay_hint_label_part_array { if (p.location != null) word = p.value; }
        try #expect(word.len != 0);
    }
}

test "LSP 的查询：带着模块名写的类型悬停时也有去处——联合体变体的类型、泛型里的类型函数（显示出来不带模块名）" {
    const files = [_][2][]const u8{
        .{
            "app.bsl",
            \\import .geo;
            \\const Reply = union(enum) { why: []const u8, at: geo.Point };
            \\fn pairs(Row: type, rows: []const Row) usize {
            \\    var out: [1]geo.Pair(Row, u8) = undefined;
            \\    _ = &out;
            \\    return rows.len;
            \\}
            \\pub fn main() void {
            \\    const r = Reply{ .at = .{} };
            \\    _ = .{ r, pairs(u32, &.{}) };
            \\}
        },
        .{
            "geo.bsl",
            \\pub const Point = struct { x: i32 = 0 };
            \\pub fn Pair(A: type, B: type) type {
            \\    return struct { a: A, b: B };
            \\}
        }
    };
    var f = try Fixture.init(testing.allocator(), "hover_qualified", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const at = hover(f.an, a, u, f.pos(u, "at: geo"), .utf8).!.contents.markup_content.value; // 变体声明的那一行里写的
    try #expect(at.contains("[Point]: file:///") and at.contains("geo.bsl#L1,11"));
    const out = hover(f.an, a, u, f.pos(u, "out:"), .utf8).!.contents.markup_content.value; // 直接看不见 Pair：在 import 的模块里找
    try #expect(out.contains("[Pair]: file:///") and out.contains("geo.bsl#L2,8"));
}

test "LSP 的查询：悬停里的类型名指到它真是的那个——这个文件里有同名的别的类型时不指过去" {
    const files = [_][2][]const u8{
        .{
            "app.bsl",
            \\import .geo;
            \\const List = struct { n: u32 = 0 };
            \\const Vec = geo.List(u32);
            \\fn count(xs: *const Vec, own: List) usize { return xs.len + own.n as usize; }
            \\pub fn main() void {
            \\    const v = Vec{};
            \\    const made = geo.make();
            \\    _ = .{ count(&v, .{}), made };
            \\}
        },
        .{
            "geo.bsl",
            \\pub fn List(T: type) type {
            \\    return struct { len: usize = 0, first: ?T = null };
            \\}
            \\pub fn make() List(u8) { return .{}; }
        }
    };
    var f = try Fixture.init(testing.allocator(), "hover_same_name", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const here = "app.bsl#L2,7"; // 自己的 List
    const there = "geo.bsl#L1,8"; // geo 的
    const link = |text: []const u8| => text[text.index_of("[List]: ").!..];
    for at in ([_][]const u8{ "Vec = geo", "v = Vec", "xs: *const", "made = geo" }) {
        const got = hover(f.an, a, u, f.pos(u, at), .utf8).!.contents.markup_content.value;
        try #expect(link(got).contains(there) and !got.contains(here));
    }
    const own = hover(f.an, a, u, f.pos(u, "own: List"), .utf8).!.contents.markup_content.value;
    try #expect(link(own).contains(here) and !own.contains(there));
    // 类型函数造的类型的值：底下列这一次造出来的字段
    const made = hover(f.an, a, u, f.pos(u, "made = geo"), .utf8).!.contents.markup_content.value;
    try #expect(made.contains("made: List(u8)")
        and made.contains("List(u8) = struct {")
        and made.contains("first: ?u8,"));
}

//*
LSP 的查询：悬停、跳转、找引用、改名、语义着色、类型提示查分析时记的索引
（sema/code_index.bsl）；大纲、参数提示、代码动作看语法树。结果是 std.lsp 的协议类型，从调用的人给的分配器分配
（多半是请求的 arena）；位置按 enc 换算。泛型实例、贴进来的 fn 里同一处会记几次：取第一个、去重。
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.fmt;
import std.core.json;
import std.core.collections.{List, HashMap, RawList, Set};
import std.lsp;
import std.lsp.{Encoding};
import basalt.syntax.ast;
import basalt.syntax.doc;
import basalt.syntax.lexer;
import basalt.front.checker.{Span, Diag, warning_kind, warning_kinds};
import basalt.front.code_index.{kind_of_type, Ref, Decl, SymbolKind, detail_text};
import basalt.front.load;
import basalt.front.types;
import basalt.front.hir;
import .names as named_things;
import .analysis.{Analysis, diagnostic};
import .lang_docs;
import .keyword_docs;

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
    for *r in an.index.refs.items {
        if (!covers(r.use, unit, offset)) continue;
        // 同一个名字上有两条的（.{ .d } 的 d：字面量自己的字段，也是同名的变量）：要指到别处的那条
        if (best == null
                or width(r.use) < width(best.use)
                or (width(r.use) == width(best.use) and declares(best) and !declares(r)))
            best = r;
    }
    if (best != null) return best;
    for *r in an.index.refs.items {
        if (r.decl.end > r.decl.begin
                and covers(r.decl, unit, offset)
                and (best == null or width(r.decl) < width(best.decl)))
            best = r;
    }
    return best;
}

// 这条登记的就是声明自己（没写类型的结构体字面量里的字段名）
fn declares(r: *const Ref) bool {
    return r.decl.unit == r.use.unit and r.decl.begin == r.use.begin and r.decl.end == r.use.end;
}

// 光标处的声明（没人用到的也有：索引的 decls）
fn decl_entry_at(an: *const Analysis, unit: u32, offset: u32) ?*const Decl {
    var best: ?*const Decl = null;
    for *d in an.index.decls.items {
        if (covers(d.name, unit, offset) and (best == null or width(d.name) < width(best.name))) best = d;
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
        .label => "label",
    };
}

// ---------------------------------------------------------------- 函数的声明、文档

// 模块里的函数声明（顶层的、结构体 / 枚举 / 联合里的方法、接口里的方法）：fn_decl 的节点（节点的 span 是整个声明）
fn fn_nodes(an: *const Analysis, a: mem.Allocator, unit: u32) []FnIn {
    var out: RawList(FnIn) = .{};
    collect_fns(a, an.prog.units.items[unit].module.decls, "", &out);
    return out.to_owned_slice(a);
}

const FnIn = struct { node: *ast.Node, owner: []const u8 }; // owner：在哪个类型里，模块里的是空的

fn collect_fns(a: mem.Allocator, decls: []*ast.Node, owner: []const u8, out: *RawList(FnIn)) void {
    for n in decls {
        switch (n.data) {
            .fn_decl => |f| {
                out.push(a, .{ .node = n, .owner });
                // 类型函数（fn List(T: type) type { return struct { … }; }）：它给的类型里的方法也算
                const body = f.body ?? continue;
                const ret = f.ret ?? continue;
                if (body.data != .block or ret.data != .ident or ret.data.ident != "type") continue;
                for st in body.data.block.stmts {
                    if (st.data == .var_decl) {
                        const one = [_]*ast.Node{st};
                        collect_fns(a, mem.dupe(a, *ast.Node, one[0..]), "", out);
                    } else if (st.data == .return_expr) {
                        const v = st.data.return_expr ?? continue;
                        if (v.data == .container_type) collect_fns(a, v.data.container_type.decls, f.name, out);
                    }
                }
            },
            .var_decl => |v| {
                const val = v.value ?? continue;
                switch (val.data) {
                    .container_type => |c| collect_fns(a, c.decls, v.name, out),
                    .interface_type => |i| collect_fns(a, i.methods, v.name, out),
                    else => {},
                }
            },
            else => {},
        }
    }
}

// 名字在 decl 的那个函数
pub fn fn_named_at(an: *const Analysis, a: mem.Allocator, decl: Span) ?*ast.Node {
    return (fn_in_at(an, a, decl) ?? return null).node;
}

fn fn_in_at(an: *const Analysis, a: mem.Allocator, decl: Span) ?FnIn {
    if (!an.known(decl)) return null;
    for n in fn_nodes(an, a, decl.unit) {
        if (n.node.data.fn_decl.name_span.begin == decl.begin) return n;
    }
    return null;
}

/// 一次要认很多个声明（补全的每个候选）：每个模块的函数只收一遍
pub const FnFinder = struct {
    an: *const Analysis,
    a: mem.Allocator,
    units: Set(u32) = .{},
    at: HashMap(u64, FnIn) = .{}, // 名字的位置 → 函数

    fn get(self: *FnFinder, decl: Span) ?FnIn {
        if (!self.an.known(decl)) return null;
        if (!self.units.put(self.a, decl.unit)) {
            for n in fn_nodes(self.an, self.a, decl.unit) {
                self.at.put(self.a, key(.{ .unit = decl.unit, .begin = n.node.data.fn_decl.name_span.begin }), n);
            }
        }
        return self.at.get(key(decl));
    }

    /// 调用它的片段：f(${1:a}, ${2:b})；有默认值的参数不写，on_value 时接收者是点前面的那个。不是函数的是 null
    pub fn call(self: *FnFinder, decl: Span, name: []const u8, on_value: bool) ?[]const u8 {
        const f = self.get(decl) ?? return null;
        const ps = f.node.data.fn_decl.params;
        const first: usize = if (on_value and receives(self.an, decl.unit, f)) 1 else 0;
        var out = List(u8).init(self.a);
        out.append_slice(name);
        out.push('(');
        for p, i in ps[first..], [1..) {
            if (p.value != null) break;
            if (i > 1) out.append_slice(", ");
            out.append_slice(fmt.alloc_print(self.a, $"${{{i}:{p.name}}}"));
        }
        out.push(')');
        return out.to_owned_slice();
    }
};

// 这个函数能不能写成 x.f(…)：类型里的看第一个参数，内建类型的方法（s.trim()、xs.contains(x)）看是哪个模块的
fn receives(an: *const Analysis, unit: u32, f: FnIn) bool {
    const d = f.node.data.fn_decl;
    if (f.owner.len != 0) return ast.receives(d, f.owner);
    const of = an.prog.units.items[unit].prefix;
    for m in ([_][]const u8{ "std.core.text.str", "std.core.collections.slice", "std.core.math.num" }) {
        if (of == m or load.std_named(of, m)) return d.params.len != 0;
    }
    return false;
}

// 参数 decl 所在的函数（参数的文档在函数的 @param 里）
fn fn_of_param(an: *const Analysis, a: mem.Allocator, decl: Span) ?*ast.Node {
    for n in fn_nodes(an, a, decl.unit) {
        for p in n.node.data.fn_decl.params {
            if (p.span.begin <= decl.begin and decl.begin < p.span.end) return n.node;
        }
    }
    return null;
}

fn fn_named(an: *const Analysis, a: mem.Allocator, unit: u32, name: []const u8) ?FnIn {
    for n in fn_nodes(an, a, unit) {
        if (n.node.data.fn_decl.name == name) return n;
    }
    return null;
}

// 声明的文档：参数的在函数的 @param 里，模块的是文件开头的 //* … *//，局部变量不带
pub fn doc_of(an: *const Analysis, a: mem.Allocator, decl: Span, kind: SymbolKind, name: []const u8) []const u8 {
    if (!an.known(decl)) return "";
    const lines = an.lines_of(decl.unit);
    switch (kind) {
        .param => {
            const n = fn_of_param(an, a, decl) ?? return "";
            const d = doc.doc_before(a, &lines, n.span.begin) ?? return "";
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
fn type_names(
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

const HoverName = struct {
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
    const d = decl_at(an, unit, offset) ?? return null;
    return an.location(a, d, enc).!;
}

// 光标所在的编译器自带的 @属性 / #内建（lang_docs 里有出处的；库定义的属性不算，走索引）
const LangName = struct { attr: bool, doc: lang_docs.Doc, span: Span, option: []const u8 = "" }; // option：光标在属性的选项上（@inline(.always) 的 always）

// 光标在解析器记下的上下文关键字上（Module.keywords 的位置）：给 keyword_docs 里那一条
const KeywordAt = struct { doc: keyword_docs.Doc, span: Span };

fn keyword_at(an: *const Analysis, unit: u32, offset: u32) ?KeywordAt {
    const text = an.prog.units.items[unit].text;
    for k in an.prog.units.items[unit].module.keywords {
        if (offset < k.begin or offset > k.end or k.end > text.len) continue;
        const d = keyword_docs.find(text[k.begin..k.end]) ?? continue;
        return .{ .doc = d, .span = .{ .unit, .begin = k.begin, .end = k.end } };
    }
    return null;
}

fn lang_name_at(an: *const Analysis, unit: u32, offset: u32) ?LangName {
    const t = an.prog.units.items[unit].text;
    var at = #min(offset as usize, t.len);
    if (at < t.len and (t[at] == '@' or t[at] == '#')) at += 1; // 光标在 @ / # 上
    var b = at;
    while (b > 0 and ascii.is_ident(t[b - 1])) b -= 1;
    var e = at;
    while (e < t.len and ascii.is_ident(t[e])) e += 1;
    if (b > 0 and e > b and t[b - 1] == '.') return attr_option_at(t, unit, b, e);
    if (b == 0 or e == b or (t[b - 1] != '@' and t[b - 1] != '#')) return null;
    const attr = t[b - 1] == '@';
    if (attr and e < t.len and t[e] == '.') return null; // @orm.column：库定义的属性
    const d = lang_docs.find(if (attr) lang_docs.attributes[0..] else lang_docs.builtins[0..], t[b..e]) ?? return null;
    return .{ .attr, .doc = d, .span = .{ .unit, .begin = (b - 1) as u32, .end = e as u32 } };
}

// 光标在编译器自带属性的选项上（@inline(.always)、@layout(.c)、@allow(.unused) 的名字 [b, e)）：往回找同一行里没配上的 '('，它前面是 @属性名。
// 给那个属性的文档（悬停写成 @inline(.always)，跳转到属性那一行）
fn attr_option_at(t: []const u8, unit: u32, b: usize, e: usize) ?LangName {
    var i = b - 1; // 指着 '.'
    var depth: u32 = 0;
    while (i > 0) {
        i -= 1;
        const ch = t[i];
        if (ch == '\n') return null;
        if (ch == ')') {
            depth += 1;
        } else if (ch == '(') {
            if (depth == 0) break;
            depth -= 1;
        }
    }
    if (t[i] != '(') return null;
    var nb = i;
    while (nb > 0 and ascii.is_ident(t[nb - 1])) nb -= 1;
    if (nb == 0 or nb == i or t[nb - 1] != '@') return null;
    const d = lang_docs.find(lang_docs.attributes[0..], t[nb..i]) ?? return null;
    return .{ .attr = true, .doc = d, .span = .{ .unit, .begin = b as u32, .end = e as u32 }, .option = t[b..e] };
}

// 文档里那一行：工具链的 std 的上一级的 docs/syntax.md（编译器的仓库里是；发布的包里没有文档时不跳）
fn lang_location(an: *const Analysis, a: mem.Allocator, d: lang_docs.Doc) ?protocol.Location {
    if (an.prog.std_root.len == 0) return null;
    const path = fmt.alloc_print(a, $"{io.path.parent(an.prog.std_root)}/docs/syntax.md");
    if (!io.exists(io.blocking(), path)) return null;
    const pos = protocol.Position{ .line = d.line - 1, .character = d.column - 1 };
    return .{ .uri = lsp.path_to_uri(a, path).!, .range = .{ .start = pos, .end = pos } };
}

// 用到 decl 的地方（去重），include_decl 时声明在最前
pub fn uses_of(an: *const Analysis, a: mem.Allocator, decl: Span, include_decl: bool) []Span {
    var out = List(Span).init(a);
    var seen: Set(u64) = .{};
    defer seen.deinit(a);
    if (include_decl) {
        out.push(decl);
        _ = seen.put(a, key(decl));
    }
    for r in an.index.refs.items {
        if (r.decl.unit == decl.unit and r.decl.begin == decl.begin and !seen.put(a, key(r.use))) out.push(r.use); // put 给的是原来有没有
    }
    return out.to_owned_slice();
}

fn key(s: Span) u64 {
    return (s.unit as u64) << 32 | s.begin as u64;
}

pub fn references(
    an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, include_decl: bool, enc: Encoding
) []protocol.Location {
    const decl = decl_at(an, unit, offset) ?? return &.{};
    var out = List(protocol.Location).init(a);
    for s in uses_of(an, a, decl, include_decl) { out.push(an.location(a, s, enc).!); }
    // .{ .d } 的 d 是两样东西：变量 d 的用处，也是这个字面量的字段 d 的声明——取这个字段的地方一起给（同 TypeScript 的简写属性）
    for *r in an.index.refs.items {
        if (r.kind != .field or !declares(r) or !covers(r.use, unit, offset) or r.decl.begin == decl.begin) continue;
        for s in uses_of(an, a, r.decl, false) { if (s.begin != r.use.begin) out.push(an.location(a, s, enc).!); }
        break;
    }
    return out.to_owned_slice();
}

// 别的分析里同一个声明的用处（跨包：std 的函数在 selfhost 里的用处只记在以 selfhost 为根的分析里，在 std 的文件里问找引用时看不到）。
// decl 是 an 里的声明；other 里按文件找回同一个位置——那个文件在两份分析里的文字得一样（偏移才对得上），不一样的不合并
pub fn references_elsewhere(
    an: *const Analysis, other: *const Analysis, a: mem.Allocator, decl: Span, enc: Encoding
) []protocol.Location {
    const ou = other.unit_of(a, an.path_of(decl.unit)) ?? return &.{};
    if (other.prog.units.items[ou].text != an.prog.units.items[decl.unit].text) return &.{};
    var out = List(protocol.Location).init(a);
    for s in uses_of(other, a, .{ .unit = ou, .begin = decl.begin, .end = decl.end }, false) {
        out.push(other.location(a, s, enc).!);
    }
    return out.to_owned_slice();
}

// ---------------------------------------------------------------- 参数提示

// cur 是文档现在的文字（可能比分析新），offset 在它里面；analyzed 是分析里这个文档的模块
pub fn signature_help(
    an: *const Analysis, a: mem.Allocator, analyzed: ?u32, cur: []const u8, offset0: u32, enc: Encoding
) ?protocol.SignatureHelp {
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
    var e = open ?? return null;
    while (e > 0 and cur[e - 1] == ' ') e -= 1;
    var b = e;
    while (b > 0 and ascii.is_ident(cur[b - 1])) b -= 1;
    if (b == e) return null;
    const name = cur[b..e];
    // 被调的函数：最近一次分析里这个位置的引用；编辑着位置变了的话按名字找（先找这个文件里的）
    var node: ?FnIn = null;
    var unit: u32 = 0; // node 在哪个模块
    if (analyzed != null) {
        if (an.text_of(analyzed).bytes == cur) {
            if (ref_at(an, analyzed, b)) |r| {
                node = fn_in_at(an, a, r.decl);
                unit = r.decl.unit;
            }
        }
        if (node == null) {
            node = fn_named(an, a, analyzed, name);
            unit = analyzed;
        }
    }
    var k: u32 = 0;
    while (node == null and k < an.unit_count()) : (k += 1) {
        node = fn_named(an, a, k, name);
        unit = k;
    }
    const f = node ?? return null;
    const n = f.node;
    const fd = n.data.fn_decl;
    var ranges: RawList([2]u32) = .{};
    defer ranges.deinit(a);
    const label = doc.fn_signature(a, an.text_of(unit).bytes, fd, &ranges);
    const lines = an.lines_of(unit);
    const d = doc.doc_before(a, &lines, n.span.begin);
    var params = List(protocol.ParameterInformation).init(a);
    for p, j in fd.params, [0..) {
        var info = protocol.ParameterInformation{ .label = .{ .value1 = .{
            enc.count(label[0..ranges.items[j][0]]), enc.count(label[0..ranges.items[j][1]])
        } } };
        if (d != null) {
            if (d.param(p.name)) |t|
                info.documentation = .{ .markup_content = .{ .kind = "markdown", .value = t.text } };
        }
        params.push(info);
    }
    var active = commas;
    if (b > 0 and cur[b - 1] == '.' and receives(an, unit, f)) active += 1; // x.f(…)：self 已经给了
    var sig = protocol.SignatureInformation{ .label, .parameters = params.to_owned_slice() };
    if (d != null) {
        var md = List(u8).init(a);
        md.append_slice(d.summary);
        if (d.body.len != 0) md.append_slice(fmt.alloc_print(a, $"\n\n{d.body}"));
        if (d.first("return")) |r| md.append_slice(fmt.alloc_print(a, $"\n\n**Returns** {r.text}"));
        sig.documentation = .{ .markup_content = .{ .kind = "markdown", .value = md.to_owned_slice() } };
    }
    const sigs = mem.alloc(a, protocol.SignatureInformation, 1);
    sigs[0] = sig;
    return .{ .signatures = sigs, .active_signature = 0, .active_parameter = active };
}

// ---------------------------------------------------------------- 大纲

fn symbol(
    an: *const Analysis, unit: u32, name: []const u8, kind: protocol.SymbolKind, whole: ast.Span, sel0: ast.Span,
    kids: []const protocol.DocumentSymbol, enc: Encoding
) protocol.DocumentSymbol {
    const sel = if (sel0.begin < whole.begin or sel0.end > whole.end) whole else sel0;
    return .{
        .name = if (name.len == 0) "_" else name,
        .kind,
        .range = an.range(.{ .unit, .begin = whole.begin, .end = whole.end }, enc),
        .selection_range = an.range(.{ .unit, .begin = sel.begin, .end = sel.end }, enc),
        .children = if (kids.len == 0) null else kids,
    };
}

fn decl_symbols(
    an: *const Analysis, a: mem.Allocator, unit: u32, decls: []*ast.Node, in_type: bool, enc: Encoding
) []protocol.DocumentSymbol {
    var out = List(protocol.DocumentSymbol).init(a);
    for n in decls {
        switch (n.data) {
            .fn_decl => |f| out.push(symbol(
                an,
                unit,
                f.name,
                if (in_type) .method else .function,
                n.span,
                f.name_span,
                &.{},
                enc
            )),
            .test_decl => |t| {
                const word = if (t.is_bench) "bench" else if (t.is_fuzz) "fuzz" else "test";
                out.push(symbol(
                    an,
                    unit,
                    fmt.alloc_print(a, $"{word} \"{t.name}\""),
                    .function,
                    n.span,
                    t.name_span,
                    &.{},
                    enc
                ));
            },
            .var_decl => |v| {
                if (v.name.len == 0) continue;
                const val: ?*ast.Node = v.value;
                if (val != null and val.data == .container_type) {
                    const c = val.data.container_type;
                    var kids = List(protocol.DocumentSymbol).init(a);
                    for f in c.fields {
                        kids.push(symbol(
                            an,
                            unit,
                            f.name,
                            if (c.kind == .enum_) .enum_member else .field,
                            f.span,
                            f.span,
                            &.{},
                            enc
                        ));
                    }
                    kids.append_slice(decl_symbols(an, a, unit, c.decls, true, enc));
                    out.push(symbol(
                        an, unit, v.name, if (c.kind == .enum_) .enum_ else .struct_, n.span, v.name_span,
                        kids.to_owned_slice(), enc
                    ));
                } else if (val != null and val.data == .interface_type) {
                    var kids = List(protocol.DocumentSymbol).init(a);
                    for m in val.data.interface_type.methods {
                        kids.push(symbol(
                            an,
                            unit,
                            m.data.fn_decl.name,
                            .method,
                            m.span,
                            m.data.fn_decl.name_span,
                            &.{},
                            enc
                        ));
                    }
                    out.push(symbol(an, unit, v.name, .interface_, n.span, v.name_span, kids.to_owned_slice(), enc));
                } else {
                    out.push(symbol(
                        an,
                        unit,
                        v.name,
                        if (v.is_const) .constant else .variable,
                        n.span,
                        v.name_span,
                        &.{},
                        enc
                    ));
                }
            },
            else => {},
        }
    }
    return out.to_owned_slice();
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
    for d in an.prog.units.items[decl.unit].module.decls {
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
    var nodes: RawList(*ast.Node) = .{};
    defer nodes.deinit(a);
    for d in an.prog.units.items[decl.unit].module.decls { ast.walk(a, d, &nodes); }
    for n in nodes.items {
        if (n.data != .interface_type) continue;
        for m in n.data.interface_type.methods {
            if (m.data.fn_decl.name_span.begin == decl.begin) return true;
        }
    }
    return false;
}

// 光标处的名字改得全时给出它的声明和种类，改不全的给出为什么
fn renamable(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32) Renamable {
    const decl = decl_at(an, unit, offset) ?? return .{ .why = "no name here to rename" };
    var ref: ?*const Ref = null;
    for *r in an.index.refs.items {
        if (r.decl.unit == decl.unit and r.decl.begin == decl.begin) {
            ref = r;
            break;
        }
    }
    const r = ref ?? return .{ .why = "no name here to rename" };
    const u = an.prog.units.items[decl.unit];
    if (u.is_c) return .{ .why = "the declaration isn't in a basalt file of this program" };
    const pkg = an.prog.packages.items[u.package];
    if (pkg.external) { // std 不是根包时也算 external；在 std 里写代码时能改名
        const where = if (an.prog.is_std(u.package)) "the standard library" else "a downloaded package";
        return .{ .why = fmt.alloc_print(a, $"'{an.span_text(decl)}' is declared in {where}") };
    }
    switch (r.kind) {
        .local, .param, .type_param, .label => return .{ .ok = .{ .decl, .kind = r.kind } },
        .module => return .{ .why = "a module's name is its file's name; rename the file" },
        .operator => return .{ .why = "an operator's name is its symbol" },
        else => {
            if (r.kind == .method and interface_method(an, a, decl))
                return .{ .why = "renaming an interface's method would leave the types that implement it behind" };
            if (pkg.implicit and top_level_pub(an, decl)) { // 散文件：分析只读了入口 import 到的，别的散文件可能 import 着它
                return .{
                    .why = "this file isn't in a package, so files that import its pub declarations aren't known (add a package.jsonc)"
                };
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
    if (!plain_name(a, new_name)) return .{ .why = fmt.alloc_print(a, $"'{new_name}' isn't a name") };
    const old = an.span_text(found.decl);
    var shorthand: Set(u64) = .{}; // 解构、结构体字面量的简写 .x：字段名和同名的局部变量是同一个记号
    defer shorthand.deinit(a);
    for r in an.index.refs.items {
        if (r.shorthand) _ = shorthand.put(a, key(r.use));
    }
    var out = List(RenameEdit).init(a);
    for s in uses_of(an, a, found.decl, true) {
        var text: []const u8 = new_name;
        if (shorthand.contains(key(s)))
            text = if (found.kind == .field) fmt.alloc_print(a, $"{new_name} = {old}")
                else fmt.alloc_print(a, $"{old} = {new_name}"); // .新名 = x / .x = 新名
        out.push(.{ .at = s, .text });
    }
    return .{ .edits = out.to_owned_slice() };
}

// 是不是一个普通的名字（切出来只有一个 identifier，不是关键字）
fn plain_name(a: mem.Allocator, name: []const u8) bool {
    var diags = lexer.Diags{ .a };
    defer diags.deinit();
    const toks = lexer.lex(a, name, &diags);
    return toks.len == 2
        and toks[0].kind == .identifier
        and toks[0].begin == 0
        and toks[0].end == name.len
        and diags.list.items.len == 0;
}

/// 文件改名（lib.bsl → name.bsl，还在原来的文件夹里；文件夹改名时 unit 是它的 index.bsl）：别的文件里写着它的名字的地方——
/// import 路径里那一段、表达式里的模块名（lib.twice）——都换成新名字。old / new_name 是不带 .bsl 的名字。
/// 经别名用的（import .lib as l）只换 import 里那一段；这个程序外面的（标准库、下载的包）不动
pub fn file_rename_edits(
    an: *const Analysis, a: mem.Allocator, unit: u32, old: []const u8, new_name: []const u8
) Renamed {
    if (!plain_name(a, new_name))
        return .{ .why = fmt.alloc_print(
            a, $"'{new_name}' can't be a module's name (a file's name without '.bsl' is how it's imported)"
        ) };
    var seen: Set(u64) = .{};
    defer seen.deinit(a);
    var out = List(RenameEdit).init(a);
    for r in an.index.refs.items {
        // 模块名的去处是那个文件的开头（code_index 的 index_import / index_module_use）
        if (r.kind != .module or r.decl.unit != unit or r.decl.begin != 0 or r.decl.end != 0) continue;
        if (an.span_text(r.use) != old) continue;
        const u = an.prog.units.items[r.use.unit];
        if (u.is_c or an.prog.packages.items[u.package].external) continue;
        if (seen.put(a, key(r.use))) continue;
        out.push(.{ .at = r.use, .text = new_name });
    }
    return .{ .edits = out.to_owned_slice() };
}

pub const RenameResult = union(enum) {
    why: []const u8,
    edit: protocol.WorkspaceEdit,
};

// 同 rename，再把别的分析里同一个声明的用处一起改（跨包：在 std 里改名，selfhost 里调它的地方跟着改；同 references_elsewhere 的条件）
pub fn rename_across(
    an: *const Analysis, others: []*Analysis, a: mem.Allocator, unit: u32, offset: u32, new_name: []const u8,
    enc: Encoding
) RenameResult {
    const edits = switch (rename_edits(an, a, unit, offset, new_name)) {
        .why => |w| return .{ .why = w },
        .edits => |list| list,
    };
    const decl = decl_at(an, unit, offset) ?? return .{ .edit = workspace_edit(an, a, edits, enc) };
    var files = List(json.Member).init(a);
    var seen: Set([]const u8) = .{}; // 文件 + 偏移：几份分析里的同一处只改一次
    defer seen.deinit(a);
    for e in edits { add_edit(an, a, &files, &seen, e.at, e.text, enc); }
    for other in others {
        const ou = other.unit_of(a, an.path_of(decl.unit)) ?? continue;
        if (other.prog.units.items[ou].text != an.prog.units.items[decl.unit].text) continue;
        var shorthand: Set(u64) = .{};
        defer shorthand.deinit(a);
        for r in other.index.refs.items {
            if (r.shorthand) _ = shorthand.put(a, key(r.use));
        }
        const old = an.span_text(decl);
        for s in uses_of(other, a, .{ .unit = ou, .begin = decl.begin, .end = decl.end }, false) {
            const text = if (shorthand.contains(key(s))) fmt.alloc_print(a, $"{old} = {new_name}") else new_name;
            add_edit(other, a, &files, &seen, s, text, enc);
        }
    }
    return .{ .edit = .{ .changes = .{ .object = files.to_owned_slice() } } };
}

// 一处改动放进按文件分的表（同一个文件、同一个偏移的只放一次）
fn add_edit(
    an: *const Analysis, a: mem.Allocator, files: *List(json.Member), seen: *Set([]const u8), at: Span,
    text: []const u8, enc: Encoding
) void {
    const uri = lsp.path_to_uri(a, an.path_of(at.unit)).!;
    if (seen.put(a, fmt.alloc_print(a, $"{uri}#{at.begin}"))) return;
    const v = text_edit_value(an, a, at, text, enc);
    for *f in files.items {
        if (f.key == uri) {
            var list = List(json.Value).init(a);
            list.append_slice(f.value.array);
            list.push(v);
            f.value = .{ .array = list.to_owned_slice() };
            return;
        }
    }
    files.push(.{ .key = uri, .value = .{ .array = mem.dupe(a, json.Value, &.{v}) } });
}

pub fn rename(
    an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, new_name: []const u8, enc: Encoding
) RenameResult {
    return switch (rename_edits(an, a, unit, offset, new_name)) {
        .why => |w| .{ .why = w },
        .edits => |list| .{ .edit = workspace_edit(an, a, list, enc) },
    };
}

// ---------------------------------------------------------------- 编辑（WorkspaceEdit 的 changes 是 URI → TextEdit[] 的对象）

fn position_value(a: mem.Allocator, p: protocol.Position) json.Value {
    const m = mem.alloc(a, json.Member, 2);
    m[0] = .{ .key = "line", .value = .{ .integer = p.line as i64 } };
    m[1] = .{ .key = "character", .value = .{ .integer = p.character as i64 } };
    return .{ .object = m };
}

fn text_edit_value(an: *const Analysis, a: mem.Allocator, s: Span, text: []const u8, enc: Encoding) json.Value {
    const r = an.range(s, enc);
    const range = mem.alloc(a, json.Member, 2);
    range[0] = .{ .key = "start", .value = position_value(a, r.start) };
    range[1] = .{ .key = "end", .value = position_value(a, r.end) };
    const m = mem.alloc(a, json.Member, 2);
    m[0] = .{ .key = "range", .value = .{ .object = range } };
    m[1] = .{ .key = "newText", .value = .{ .string = text } };
    return .{ .object = m };
}

// 几处改动（可以在几个文件里）→ WorkspaceEdit，文件按第一次出现的先后
pub fn workspace_edit(
    an: *const Analysis, a: mem.Allocator, edits: []const RenameEdit, enc: Encoding
) protocol.WorkspaceEdit {
    var units = List(u32).init(a);
    defer units.deinit();
    for e in edits {
        if (!units.items.contains(e.at.unit)) units.push(e.at.unit);
    }
    var files = List(json.Member).init(a);
    for u in units.items {
        var list = List(json.Value).init(a);
        for e in edits {
            if (e.at.unit == u) list.push(text_edit_value(an, a, e.at, e.text, enc));
        }
        files.push(.{ .key = lsp.path_to_uri(a, an.path_of(u)).!, .value = .{ .array = list.to_owned_slice() } });
    }
    return .{ .changes = .{ .object = files.to_owned_slice() } };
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
fn param_hints(
    an: *const Analysis, a: mem.Allocator, unit: u32, begin: u32, end: u32, enc: Encoding,
    out: *RawList(protocol.InlayHint)
) void {
    var refs: HashMap(u32, *const Ref) = .{}; // 这个文件里名字的开头 → 引用（同一处记了几次取第一个）
    for *r in an.index.refs.items {
        if (r.use.unit == unit and !refs.contains(r.use.begin)) refs.put(a, r.use.begin, r);
    }
    var fns: HashMap(u64, FnIn) = .{}; // 声明的位置 → 函数（同一个函数调很多次只找一次）
    var nodes: RawList(*ast.Node) = .{};
    for d in an.prog.units.items[unit].module.decls { ast.walk(a, d, &nodes); }
    for n in nodes.items {
        if (n.data != .call) continue;
        const c = n.data.call;
        if (c.args.len == 0 or n.span.end < begin or n.span.begin > end) continue;
        var base: ?*ast.Node = null;
        var name: ?ast.Span = undefined;
        switch (c.callee.data) {
            .ident => name = c.callee.span,
            .field => |f| {
                base = f.base;
                name = f.name_span;
            },
            else => name = null,
        }
        const r = refs.get((name ?? continue).begin) ?? continue;
        if (!an.known(r.decl) or (r.kind != .function and r.kind != .method)) continue;
        const k = key(r.decl);
        var fnode: FnIn = undefined;
        if (fns.get(k)) |existing| fnode = existing else {
            const f = fn_in_at(an, a, r.decl) ?? continue;
            fns.put(a, k, f);
            fnode = f;
        }
        const fd = fnode.node.data.fn_decl;
        const skip: usize = if (base != null and !names_type(&refs, base) and receives(an, r.decl.unit, fnode)) 1
            else 0; // x.f(…)：self 已经给了
        const one = fd.params.len - skip == 1;
        var i: usize = 0;
        while (i < c.args.len and i + skip < fd.params.len) : (i += 1) {
            const p = fd.params[i + skip].name;
            const arg = c.args[i];
            if (p.len == 0
                    or p == "_"
                    or p == "self"
                    or arg.span.begin < begin
                    or arg.span.begin > end
                    or names_same(arg, p))
                continue;
            if (one and (fd.name == p or (fd.name.ends_with(p) and fd.name[0 .. fd.name.len - p.len].ends_with("_"))))
                continue;
            out.push(a, .{
                .position = an.position(unit, arg.span.begin, enc),
                .label = .{ .inlay_hint_label_part_array = param_label(
                    an, a, p, r.decl.unit, &fd.params[i + skip], enc
                ) },
                .kind = .parameter,
                .padding_right = true
            });
        }
    }
    nodes.deinit(a);
    fns.deinit(a);
    refs.deinit(a);
}

// "名字:"，名字带上形参声明的位置
fn param_label(
    an: *const Analysis, a: mem.Allocator, name: []const u8, unit: u32, p: *const ast.Param, enc: Encoding
) []protocol.InlayHintLabelPart {
    const at = Span{ .unit, .begin = p.span.begin, .end = p.span.begin + name.len as u32 };
    const uri = lsp.path_to_uri(a, an.path_of(unit)) catch "";
    return mem.dupe(a, protocol.InlayHintLabelPart, &.{.{
        .value = fmt.alloc_print(a, $"{name}:"),
        .location = if (uri.len == 0) null else .{ .uri, .range = an.range(at, enc) }
    }});
}

// Type.f(x, …)、mod.f(…)：self 写在实参里
fn names_type(refs: *const HashMap(u32, *const Ref), base: *ast.Node) bool {
    if (base.data == .ident and base.data.ident == "Self") return true;
    const s: ast.Span = switch (base.data) {
        .ident => base.span,
        .field => |f| f.name_span,
        else => return false,
    };
    const r = refs.get(s.begin) ?? return false;
    return switch (r.kind) {
        .struct_, .enum_, .union_, .interface_, .type, .module => true,
        else => false,
    };
}

// ": 类型" 切成一段段：里面的类型名带上声明的位置（编辑器里 Ctrl+单击能跳），同悬停的规则
fn type_label(
    an: *const Analysis, a: mem.Allocator, t: *const types.Type, enc: Encoding
) []protocol.InlayHintLabelPart {
    const text = fmt.alloc_print(a, $": {types.type_name(a, t)}");
    var names: RawList(HoverName) = .{};
    defer names.deinit(a);
    type_names(an, a, &names, text, t, 0);
    var parts: RawList(protocol.InlayHintLabelPart) = .{};
    var done: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (!ascii.is_ident(text[i])) {
            i += 1;
            continue;
        }
        const from = i;
        while (i < text.len and ascii.is_ident(text[i])) i += 1;
        for *n in names.items {
            if (n.name != text[from..i] or n.many_decls or n.many_kinds or !an.known(n.decl)) continue;
            const at = protocol.Location{
                .uri = lsp.path_to_uri(a, an.path_of(n.decl.unit)) catch break,
                .range = an.range(n.decl, enc)
            };
            if (from > done) parts.push(a, .{ .value = text[done..from] });
            parts.push(a, .{ .value = text[from..i], .location = at });
            done = i;
            break;
        }
    }
    if (done < text.len) parts.push(a, .{ .value = text[done..] });
    return parts.to_owned_slice(a);
}

pub fn inlay_hints(
    an: *const Analysis, a: mem.Allocator, unit: u32, begin: u32, end: u32, enc: Encoding
) []protocol.InlayHint {
    var out: RawList(protocol.InlayHint) = .{};
    var seen: Set(u32) = .{};
    defer seen.deinit(a);
    for h in an.index.hints.items {
        if (h.at.unit == unit and h.at.begin >= begin and h.at.begin <= end and !seen.put(a, h.at.begin)) {
            out.push(a, .{
                .position = an.position(unit, h.at.begin, enc),
                .label = .{ .inlay_hint_label_part_array = type_label(an, a, h.ty, enc) },
                .kind = .type_
            });
        }
    }
    param_hints(an, a, unit, begin, end, enc, &out);
    return out.to_owned_slice(a);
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
const t_label: u32 = 14;
// constant：模块里的 const（编译期就定了的值；同 rust-analyzer 的自定义修饰）。不可变的局部变量只是 readonly——
// 编辑器按 C++ / C# 的习惯，常量一个颜色、const 的局部变量和别的局部变量一个颜色
const m_declaration: u32 = 1;
const m_readonly: u32 = 2;
const m_constant: u32 = 4;

pub fn semantic_legend() protocol.SemanticTokensLegend {
    return .{
        .token_types = &.{
            "namespace", "type", "struct", "enum", "interface", "parameter", "variable", "property", "enumMember",
            "function", "method", "keyword", "typeParameter", "operator", "label"
        },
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
        .label => t_label,
    };
}

const Tk = struct { begin: u32, end: u32, ty: u32, mods: u32, seq: u32 };

fn tk_less(x: *const Tk, y: *const Tk) bool {
    return x.begin < y.begin or (x.begin == y.begin and x.seq < y.seq);
}

pub fn semantic_tokens(an: *const Analysis, a: mem.Allocator, unit: u32, enc: Encoding) protocol.SemanticTokens {
    var toks = List(Tk).init(a); // 同一处只留先记的那个（泛型实例、贴进来的代码里同一处会记几次）
    defer toks.deinit();
    const src = an.text_of(unit).bytes;
    // 声明先记（同一处先记的留下）：声明处的颜色按声明本身的种类（类型函数 pub fn Src(…) type 是函数，引用它造的类型时带着的声明位置也指到这个名字）；
    // 没用到的声明（refs 里没有它）也着色
    for d in an.index.decls.items {
        if (d.name.unit == unit)
            toks.push(.{
                .begin = d.name.begin,
                .end = d.name.end,
                .ty = token_type(d.kind),
                .mods = token_mods(d.kind, d.is_mut) | m_declaration,
                .seq = toks.items.len as u32
            });
    }
    // 没写类型的结构体字面量里的字段名：简写 .d 的位置上还记着变量 d 的用处（先记的），写成字段的就着字段的颜色
    for *r in an.index.refs.items {
        if (r.kind == .field and r.use.unit == unit and declares(r))
            toks.push(.{
                .begin = r.use.begin,
                .end = r.use.end,
                .ty = token_type(.field),
                .mods = token_mods(.field, false) | m_declaration,
                .seq = toks.items.len as u32
            });
    }
    for r in an.index.refs.items {
        const mods = token_mods(r.kind, r.is_mut);
        // @名字 的名字不着语义色：整个 @名字 留给词法的注解色（否则 @ 和名字两个颜色）
        if (r.use.unit == unit and r.use.end <= src.len and !(r.use.begin > 0 and src[r.use.begin - 1] == '@'))
            toks.push(.{
                .begin = r.use.begin,
                .end = r.use.end,
                .ty = token_type(r.kind),
                .mods,
                .seq = toks.items.len as u32
            });
        if (r.decl.unit == unit and r.decl.end > r.decl.begin)
            toks.push(.{
                .begin = r.decl.begin,
                .end = r.decl.end,
                .ty = token_type(r.kind),
                .mods = mods | m_declaration,
                .seq = toks.items.len as u32
            });
    }
    // 当关键字用的上下文关键字（解析器记下的；test、where 这些）：TextMate 的语法分不清它们和同名的变量
    for k in an.prog.units.items[unit].module.keywords {
        toks.push(.{ .begin = k.begin, .end = k.end, .ty = t_keyword, .mods = 0, .seq = toks.items.len as u32 });
    }
    // 兜底（后记的，同一处有登记的就让给它）：.名字 当枚举成员、字面量里的 .名字 = 当字段——类型算不出来的、
    // 编译期走不到的那支里的、属性的实参（@inline(.always)）也有颜色
    for k in an.prog.units.items[unit].module.members {
        toks.push(.{ .begin = k.begin, .end = k.end, .ty = t_enum_member, .mods = 0, .seq = toks.items.len as u32 });
    }
    for k in an.prog.units.items[unit].module.init_names {
        toks.push(.{ .begin = k.begin, .end = k.end, .ty = t_property, .mods = 0, .seq = toks.items.len as u32 });
    }
    toks.items.sort_by(tk_less);
    var data = List(u32).init(a);
    var line: u32 = 0;
    var col: u32 = 0;
    var last: ?u32 = null;
    for t in toks.items {
        if (t.end <= t.begin) continue; // 零长度的（合成出来的代码登记的）不算，也不能占住这个位置：同一处的真标记（from 关键字这类）要留下
        if (last != null and last == t.begin) continue;
        last = t.begin;
        const b = an.position(unit, t.begin, enc);
        const e = an.position(unit, t.end, enc);
        if (e.line != b.line or e.character <= b.character) continue; // 跨行的不要（名字不会跨行）
        data.append_slice(&.{
            b.line - line, if (b.line == line) b.character - col else b.character, e.character - b.character, t.ty,
            t.mods
        });
        line = b.line;
        col = b.character;
    }
    return .{ .data = data.to_owned_slice() };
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

// [begin, end) 上能做的快速修复和重构（字节偏移的改动）：加文档、抽成常量、诊断带的改法、允许这条警告、语法报的改法
pub fn changes(an: *const Analysis, a: mem.Allocator, unit: u32, begin: u32, end: u32) []Change {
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
            .preferred = true,
            .edits = mem.dupe(a, RenameEdit, &edits)
        });
    }
    return out.to_owned_slice(a);
}

/// 一条诊断带的一个改法：at 是那条诊断的位置（光标在这上面时给出来），guess 是猜的（拼错的名字换成最像的，不当首选）
pub const Fix = struct { at: Span, title: []const u8, guess: bool = false, edits: []RenameEdit };

/// 这个文件里诊断带的全部改法（检查器报的和语法报的），按位置排。不经协议的使用方（界面库的编辑器）拿它做快速修复：
/// 一次取回来、跟着诊断一起留着，光标到哪条上就给哪条的
pub fn fixes(an: *const Analysis, a: mem.Allocator, unit: u32) []Fix {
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
    }
    const shown = an.prog.units.items[unit].path;
    for d in an.prog.diags.items {
        const fix = d.fix ?? continue;
        if (d.file != shown) continue;
        const edits = [_]RenameEdit{.{ .at = .{ .unit, .begin = fix.begin, .end = fix.end }, .text = fix.text }};
        out.push(a, .{
            .at = .{ .unit, .begin = d.begin, .end = d.end },
            .title = fix.title,
            .edits = mem.dupe(a, RenameEdit, &edits)
        });
    }
    out.items.sort_by(|x, y| => x.at.begin < y.at.begin);
    return out.to_owned_slice(a);
}

// LSP 的 textDocument/codeAction：changes 换成协议的写法
pub fn code_actions(an: *const Analysis, a: mem.Allocator, unit: u32, begin: u32, end: u32, enc: Encoding) []Action {
    const list = changes(an, a, unit, begin, end);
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

// ---------------------------------------------------------------- 用处高亮、按名字找符号、类型的定义、调用层次（2026-12-14 补的）

// 光标处的名字在这个文件里的声明和用处（documentHighlight）：声明和赋值的左边算写，别的算读
pub fn highlights(
    an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, enc: Encoding
) []protocol.DocumentHighlight {
    const decl = decl_at(an, unit, offset) ?? return &.{};
    const text = an.text_of(unit).bytes;
    var out = List(protocol.DocumentHighlight).init(a);
    for s in uses_of(an, a, decl, true) {
        if (s.unit != unit) continue;
        const write = (s.unit == decl.unit and s.begin == decl.begin) or assigned(text, s.end);
        out.push(.{ .range = an.range(s, enc), .kind = if (write) .write else .read });
    }
    return out.to_owned_slice();
}

// 名字后面紧跟着赋值（=、+=、<<= 这些；== 不算）
fn assigned(text: []const u8, end: u32) bool {
    var i = end as usize;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    if (i >= text.len) return false;
    const rest = text[i..];
    if (rest[0] == '=') return rest.len < 2 or rest[1] != '=';
    for op in ([_][]const u8{
        "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=", "+%=", "-%=", "*%=", "+|=", "-|="
    }) {
        if (rest.starts_with(op)) return true;
    }
    return false;
}

// 按名字找符号（workspace/symbol：JetBrains 的 Go to Symbol、VS Code 的 Ctrl+T）：分析里读进来的模块里的函数、方法、类型、
// 常量、全局变量、字段、枚举成员；名字按顺序含着 query 的字（不分大小写，同编辑器的模糊匹配）；最多 1000 个
pub fn workspace_symbols(
    an: *const Analysis, a: mem.Allocator, query: []const u8, enc: Encoding
) []protocol.WorkspaceSymbol {
    var out = List(protocol.WorkspaceSymbol).init(a);
    for d in an.index.decls.items {
        const kind = proto_kind(d.kind) ?? continue;
        if (!an.known(d.name) or an.prog.units.items[d.name.unit].is_c) continue;
        const name = an.span_text(d.name);
        if (name.len == 0 or name == "_" or !fuzzy(name, query)) continue;
        out.push(.{
            .name,
            .kind,
            .container_name = an.prog.units.items[d.name.unit].prefix,
            .location = .{ .location = an.location(a, d.name, enc).! }
        });
        if (out.items.len >= 1000) break;
    }
    return out.to_owned_slice();
}

// 名字按顺序含着 q 的每个字（不分 ASCII 大小写）；q 空的都算
fn fuzzy(name: []const u8, q: []const u8) bool {
    var i: usize = 0;
    for c in q {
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
pub fn type_definition(
    an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, enc: Encoding
) ?protocol.Location {
    const decl = decl_at(an, unit, offset) ?? return null;
    for r in an.index.refs.items { // 光标在用处上、在声明上都行：找指着这个声明、知道类型的那条
        if (r.decl.unit == decl.unit and r.decl.begin == decl.begin and an.known(r.of_type))
            return an.location(a, r.of_type, enc).!;
    }
    return null;
}

// 调用层次（callHierarchy）：光标处的函数 / 方法；它被谁调（incoming：每个调它的函数和调的地方）、它调了谁（outgoing）
pub fn prepare_calls(
    an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, enc: Encoding
) []protocol.CallHierarchyItem {
    const decl = decl_at(an, unit, offset) ?? return &.{};
    const item = call_item(an, a, decl, enc) ?? return &.{};
    const out = mem.alloc(a, protocol.CallHierarchyItem, 1);
    out[0] = item;
    return out;
}

pub fn incoming_calls(
    an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, enc: Encoding
) []protocol.CallHierarchyIncomingCall {
    const decl = decl_at(an, unit, offset) ?? return &.{};
    var callers = List(Span).init(a); // 调它的函数（名字）
    defer callers.deinit();
    var ranges = List(RawList(protocol.Range)).init(a);
    defer ranges.deinit();
    for r in an.index.refs.items {
        if (r.decl.unit != decl.unit
                or r.decl.begin != decl.begin
                or (r.use.unit == decl.unit and r.use.begin == decl.begin))
            continue;
        const caller = enclosing_fn(an, a, r.use) ?? continue;
        var k: usize = undefined;
        if (index_of_span(callers.items, caller.data.fn_decl.name_span, r.use.unit)) |existing| k = existing else {
            callers.push(.{
                .unit = r.use.unit,
                .begin = caller.data.fn_decl.name_span.begin,
                .end = caller.data.fn_decl.name_span.end
            });
            ranges.push(.{});
            k = callers.items.len - 1;
        }
        ranges.items[k].push(a, an.range(r.use, enc));
    }
    var out = List(protocol.CallHierarchyIncomingCall).init(a);
    for c, k in callers.items, [0..) {
        const item = call_item(an, a, c, enc) ?? continue;
        out.push(.{ .from = item, .from_ranges = ranges.items[k].to_owned_slice(a) });
    }
    return out.to_owned_slice();
}

pub fn outgoing_calls(
    an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, enc: Encoding
) []protocol.CallHierarchyOutgoingCall {
    const decl = decl_at(an, unit, offset) ?? return &.{};
    const f = fn_named_at(an, a, decl) ?? return &.{};
    var callees = List(Span).init(a);
    defer callees.deinit();
    var ranges = List(RawList(protocol.Range)).init(a);
    defer ranges.deinit();
    for r in an.index.refs.items {
        if (r.use.unit != decl.unit
                or r.use.begin < f.span.begin
                or r.use.end > f.span.end
                or r.use.begin == decl.begin)
            continue;
        if (r.kind != .function and r.kind != .method) continue;
        var k: usize = undefined;
        if (index_of_span(callees.items, .{ .begin = r.decl.begin, .end = r.decl.end }, r.decl.unit)) |existing|
            k = existing
        else {
            callees.push(r.decl);
            ranges.push(.{});
            k = callees.items.len - 1;
        }
        ranges.items[k].push(a, an.range(r.use, enc));
    }
    var out = List(protocol.CallHierarchyOutgoingCall).init(a);
    for c, k in callees.items, [0..) {
        const item = call_item(an, a, c, enc) ?? continue;
        out.push(.{ .to = item, .from_ranges = ranges.items[k].to_owned_slice(a) });
    }
    return out.to_owned_slice();
}

fn index_of_span(list: []const Span, s: ast.Span, unit: u32) ?usize {
    for x, i in list, [0..) {
        if (x.unit == unit and x.begin == s.begin) return i;
    }
    return null;
}

// 调试时行尾显示的值（textDocument/inlineValue，LSP 3.17；VS Code 的 debug.inlineValues 默认只在语言支持时显示）：
// 停住的位置所在的函数里，从函数开头到停住的那一行、在 [first, last] 里的参数和局部变量（声明和用到的地方），
// 一个名字在一行上只给一次；值由调试器按名字在当前帧里找（同 C# / Java 扩展的做法）
pub fn inline_values(
    an: *const Analysis, a: mem.Allocator, unit: u32, first: u32, last: u32, stopped: u32, enc: Encoding
) []protocol.InlineValue {
    var out = List(protocol.InlineValue).init(a);
    const f = enclosing_fn(an, a, .{ .unit, .begin = stopped, .end = stopped }) ?? return out.to_owned_slice();
    const lines = an.lines_of(unit);
    const stop_line = lines.line_of(stopped);
    // 用到的地方（引用表）和声明的地方（声明表：参数、const / var）；停住那一行上的声明还没执行到，不给
    var spans = List(Span).init(a);
    defer spans.deinit();
    const inside: Fn(Span) bool = |x| => x.unit == unit
        and x.begin >= f.span.begin
        and x.end <= f.span.end
        and x.begin >= first
        and x.end <= last;
    for r in an.index.refs.items {
        if ((r.kind == .local or r.kind == .param) and inside(r.use) and lines.line_of(r.use.begin) <= stop_line)
            spans.push(r.use);
    }
    for d in an.index.decls.items {
        if ((d.kind == .local or d.kind == .param) and inside(d.name) and lines.line_of(d.name.begin) < stop_line)
            spans.push(d.name);
    }
    spans.items.sort_by(|x, y| => x.begin < y.begin);
    var seen: Set(u64) = .{}; // 行 << 32 | 名字的哈希：一行上同一个名字只给一次
    defer seen.deinit(a);
    for sp in spans.items {
        const name = an.span_text(sp);
        if (name.len == 0 or name == "_") continue;
        if (seen.put(a, ((lines.line_of(sp.begin) as u64) << 32) | (#hash(name) & 0xFFFF_FFFF))) continue;
        out.push(.{ .inline_value_variable_lookup = .{
            .range = an.range(sp, enc),
            .variable_name = name,
            .case_sensitive_lookup = true
        } });
    }
    return out.to_owned_slice();
}

// 包着 use 的最里层的函数
fn enclosing_fn(an: *const Analysis, a: mem.Allocator, use: Span) ?*ast.Node {
    var best: ?*ast.Node = null;
    for x in fn_nodes(an, a, use.unit) {
        const n = x.node;
        if (n.span.begin <= use.begin and use.end <= n.span.end) {
            if (best == null or n.span.end - n.span.begin < best.span.end - best.span.begin) best = n;
        }
    }
    return best;
}

// 名字在 decl 的函数 / 方法当调用层次的一项（不是函数的给 null）
fn call_item(an: *const Analysis, a: mem.Allocator, decl: Span, enc: Encoding) ?protocol.CallHierarchyItem {
    if (!an.known(decl)) return null;
    const x = fn_in_at(an, a, decl) ?? return null;
    const n = x.node;
    const f = n.data.fn_decl;
    const whole = Span{ .unit = decl.unit, .begin = n.span.begin, .end = n.span.end };
    return .{
        .name = f.name,
        .kind = if (receives(an, decl.unit, x)) .method else .function,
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

    fn init(a: mem.Allocator, name: []const u8, files: []const [2][]const u8, entry: []const u8) !Fixture {
        var arena = mem.Arena.init(a);
        errdefer arena.deinit();
        const al = arena.allocator();
        var tmp = try io.TempDir.create(a, fmt.alloc_print(al, $"basalt-{name}"));
        errdefer tmp.deinit();
        for f in files { try io.write_file(io.blocking(), tmp.file(al, f[0]), f[1]); }
        var s = analysis.Session.init(a);
        defer s.deinit();
        return .{ .arena, .tmp, .an = s.analyze(tmp.file(al, entry)) };
    }

    fn deinit(self: *Fixture) void {
        self.an.destroy();
        self.tmp.deinit();
        self.arena.deinit();
    }

    fn unit(self: *Fixture, file: []const u8) u32 {
        return self.an.unit_of(self.arena.allocator(), self.tmp.file(self.arena.allocator(), file)).!;
    }

    // 文件里第一次出现 s 的偏移
    fn pos(self: *Fixture, unit: u32, s: []const u8) u32 {
        return self.an.text_of(unit).bytes.index_of(s).! as u32;
    }

    // 文件改名时别处要改的每一处，写法同 edits
    fn file_edits(self: *Fixture, unit: u32, old: []const u8, name: []const u8) []const u8 {
        return self.listed(file_rename_edits(self.an, self.arena.allocator(), unit, old, name));
    }

    // 改名的每一处：“文件:行:换成的”排好序、用 , 连起来；改不了是 error: 为什么
    fn edits(self: *Fixture, unit: u32, offset: u32, name: []const u8) []const u8 {
        return self.listed(rename_edits(self.an, self.arena.allocator(), unit, offset, name));
    }

    fn listed(self: *Fixture, got: Renamed) []const u8 {
        const a = self.arena.allocator();
        switch (got) {
            .why => |w| return fmt.alloc_print(a, $"error: {w}"),
            .edits => |list| {
                var out = List([]const u8).init(a);
                defer out.deinit();
                for e in list {
                    const line = self.an.position(e.at.unit, e.at.begin, .utf8).line + 1;
                    out.push(fmt.alloc_print(a, $"{io.path.file_name(self.an.path_of(e.at.unit))}:{line}:{e.text}"));
                }
                out.items.sort();
                var joined = List(u8).init(a);
                for x, i in out.items, [0..) {
                    if (i != 0) joined.append_slice(", ");
                    joined.append_slice(x);
                }
                return joined.to_owned_slice();
            },
        }
    }
};

fn to_json(a: mem.Allocator, v: $T) []const u8 {
    var out: RawList(u8) = .{};
    var w = io.ListWriter{ .list = &out, .a };
    json.write_with(w.writer(), v, lsp.json_options) catch {};
    return out.to_owned_slice(a);
}

test "LSP 的查询：用处高亮（读写）、按名字找符号、类型的定义、调用层次、整理 import；折叠、选区扩大、import 的链接" {
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" },
        .{
            "geo.bsl",
            "pub const Vec2 = struct {\n    x: f32,\n    y: f32,\n};\n\npub fn len2(v: Vec2) f32 {\n    return v.x * v.x + v.y * v.y;\n}\n"
        },
        .{
            "main.bsl",
            "import .geo.{Vec2};\nimport .geo;\nimport std.core.mem;\n\n// 两行的\n// 注释\npub fn main() void {\n    var p = Vec2{ .x = 1, .y = 2 };\n    p.x = 3;\n    _ = geo.len2(p);\n    _ = twice(p);\n}\n\nfn twice(v: Vec2) f32 {\n    return geo.len2(v) * 2;\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "navigation", files[0..], "main.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const m = f.unit("main.bsl");
    const g = f.unit("geo.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    // 用处高亮：p 的声明算写，p.x = 3 里的 p、两次传参算读；字段 x 在初始化和 p.x = 3 里都是写
    const hp = highlights(f.an, a, m, f.pos(m, "p = Vec2"), .utf16);
    try #expect(hp.len == 4 and hp[0].kind.! == .write and hp[1].kind.! == .read);
    const hx = highlights(f.an, a, m, f.pos(m, "x = 3"), .utf16);
    try #expect(hx.len == 2 and hx[0].kind.! == .write and hx[1].kind.! == .write);
    // 按名字找符号：模糊匹配（v2 找到 Vec2）
    var found_len = false;
    for w in workspace_symbols(f.an, a, "len", .utf16) {
        found_len = found_len or (w.name == "len2" and w.kind == .function);
    }
    var found_vec = false;
    for w in workspace_symbols(f.an, a, "v2", .utf16) {
        found_vec = found_vec or (w.name == "Vec2" and w.kind == .struct_);
    }
    try #expect(found_len and found_vec);
    // 类型的定义：p 的类型 Vec2 在 geo.bsl 的第一行
    const td = type_definition(f.an, a, m, f.pos(m, "p = Vec2"), .utf16).!;
    try #expect(td.uri.ends_with("geo.bsl") and td.range.start.line == 0);
    // 调用层次：len2 被 main 和 twice 调；twice 调了 len2
    try #expect(prepare_calls(f.an, a, g, f.pos(g, "len2"), .utf16).len == 1);
    try #expect(incoming_calls(f.an, a, g, f.pos(g, "len2"), .utf16).len == 2);
    const out = outgoing_calls(f.an, a, m, f.pos(m, "twice(v"), .utf16);
    try #expect(out.len == 1 and out[0].to.name == "len2" and out[0].from_ranges.len == 1);
    // 整理 import：没用到的 std.core.mem 去掉
    var organize = false;
    for c in changes(f.an, a, m, 0, 0) {
        organize = organize or (c.kind == "source.organizeImports" and c.edits.len == 1);
    }
    try #expect(organize);
    // 折叠：三个 import、两行的注释、main 和 twice 的体（折到 } 的上一行）
    const folds = structure.folding_ranges(f.an, a, m);
    var imports = false;
    var comment = false;
    var main_body = false;
    for r in folds {
        imports = imports or (r.start_line == 0 and r.end_line == 2 and r.kind.! == "imports");
        comment = comment or (r.start_line == 4 and r.end_line == 5 and r.kind.! == "comment");
        main_body = main_body or (r.start_line == 6 and r.end_line == 10);
    }
    try #expect(imports and comment and main_body);
    // 选区扩大：p.x = 3 的 x → p.x → 这条语句 → …… → 整个文件
    const sel = structure.selection_ranges(f.an, a, m, &.{f.pos(m, "x = 3")}, .utf16);
    try #expect(sel.len == 1 and sel[0].range.start.character == 6 and sel[0].range.end.character == 7);
    var depth: u32 = 0;
    var r: ?*const protocol.SelectionRange = &sel[0];
    while (r) |x| : (r = x.parent) depth += 1;
    try #expect(depth >= 5);
    // import 的链接：三个，std.core.mem 指到 std/core/mem/index.bsl
    const links = structure.document_links(f.an, a, m, .utf16);
    try #expect(links.len == 3
        and links[0].target.!.ends_with("geo.bsl")
        and links[2].target.!.ends_with("mem/index.bsl"));
}

test "LSP 的查询：改名——类型、字段（解构和结构体字面量的简写拆开）、枚举成员、包里 pub 的函数、绑到简写的局部变量；模块不改" {
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" },
        .{
            "geo.bsl",
            "pub const Vec2 = struct {\n    x: f32,\n    y: f32,\n\n    pub fn zero() Vec2 {\n        return .{ .x = 0, .y = 0 };\n    }\n};\n\npub const Color = enum { red, green };\n\npub fn len2(v: Vec2) f32 {\n    const .{ .x, .y = w } = v;\n    return x * x + w * w;\n}\npub fn make(x: f32, y: f32) Vec2 {\n    return .{ .x, .y };\n}\n"
        },
        .{
            "main.bsl",
            "import .geo.{Vec2, Color};\nimport .geo;\n\npub fn main() void {\n    const v = Vec2{ .x = 1, .y = 2 };\n    const z: Vec2 = Vec2.zero();\n    const c: Color = .red;\n    _ = geo.len2(v) + z.x;\n    _ = c == Color.red;\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "rename", files[0..], "main.bsl");
    defer f.deinit();
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const m = f.unit("main.bsl");
    const g = f.unit("geo.bsl");
    try #expect(f.edits(
        g, f.pos(g, "x: f32"), "px"
    ) == "geo.bsl:13:px = x, geo.bsl:17:px = x, geo.bsl:2:px, geo.bsl:6:px, main.bsl:5:px, main.bsl:8:px");
    try #expect(f.edits(
        m, f.pos(m, "Vec2{"), "Point"
    ) == "geo.bsl:12:Point, geo.bsl:16:Point, geo.bsl:1:Point, geo.bsl:5:Point, main.bsl:1:Point, main.bsl:5:Point, main.bsl:6:Point, main.bsl:6:Point");
    try #expect(f.edits(
        m, f.pos(m, "red;"), "crimson"
    ) == "geo.bsl:10:crimson, main.bsl:7:crimson, main.bsl:9:crimson");
    try #expect(f.edits(g, f.pos(g, "x * x"), "a") == "geo.bsl:13:x = a, geo.bsl:14:a, geo.bsl:14:a");
    try #expect(f.edits(g, f.pos(g, "x: f32, y: f32) Vec2"), "a") == "geo.bsl:16:a, geo.bsl:17:x = a");
    try #expect(f.edits(m, f.pos(m, "len2"), "length2") == "geo.bsl:12:length2, main.bsl:8:length2");
    try #expect(f.edits(m, f.pos(m, "geo.len2"), "g").starts_with("error: a module's name"));
    try #expect(f.edits(m, f.pos(m, "len2"), "has space") == "error: 'has space' isn't a name");
}

test "LSP 的查询：文件改名——别的文件里 import 它的那一段、经模块名用到它的地方跟着换；经别名用的只换 import 里那一段；名字不行的说为什么" {
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" },
        .{ "lib.bsl", "pub fn twice(x: i32) i32 {\n    return x * 2;\n}\n" },
        .{ "other.bsl", "import .lib;\n\npub fn f() i32 {\n    return lib.twice(1);\n}\n" },
        .{
            "main.bsl",
            "import .lib;\nimport .lib.{twice};\nimport .lib as l;\nimport .other;\n\npub fn main() void {\n    _ = lib.twice(1) + twice(2) + l.twice(3) + other.f();\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "rename-file", files[0..], "main.bsl");
    defer f.deinit();
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const lib = f.unit("lib.bsl");
    try #expect(f.file_edits(
        lib, "lib", "util"
    ) == "main.bsl:1:util, main.bsl:2:util, main.bsl:3:util, main.bsl:7:util, other.bsl:1:util, other.bsl:4:util");
    try #expect(f.file_edits(f.unit("other.bsl"), "other", "more") == "main.bsl:4:more, main.bsl:7:more");
    try #expect(f.file_edits(lib, "lib", "my-lib").starts_with("error: 'my-lib' can't be a module's name"));
    try #expect(f.file_edits(f.unit("main.bsl"), "main", "app") == ""); // 没人 import 它
}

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

test "LSP 的查询：调试时行尾的值（inlineValue）——停住那一行以前的参数和局部变量，一行上同一个名字一次" {
    const files = [_][2][]const u8{
        .{
            "dbg.bsl",
            "fn add(x: u32) u32 {\n    const a: u32 = x;\n    var b = a + a;\n    b += a;\n    const c = b * 2;\n    return c;\n}\n\npub fn main() void {\n    _ = add(1);\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "inline_values", files[0..], "dbg.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("dbg.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const text = f.an.text_of(u).bytes;
    const stopped = f.pos(u, "b += a"); // 停在第 4 行
    const got = inline_values(f.an, a, u, 0, text.len as u32, stopped, .utf16);
    var seen = List(u8).init(a);
    defer seen.deinit();
    for v in got {
        const l = v.inline_value_variable_lookup;
        seen.append_slice(fmt.alloc_print(a, $"{l.range.start.line + 1}:{l.variable_name.!} "));
    }
    // 第 1 行的参数 x，第 2 行 a、x，第 3 行 b、a（a 用了两次只给一次），第 4 行 b、a；第 5 行以后的 c 不给，main 里的不给
    try #expect(seen.items == "1:x 2:a 2:x 3:b 3:a 4:b 4:a ");
}

test "LSP：缩小联合类型后保留原声明、引用和当前位置类型" {
    const source = "const Fault = enum { bad };\nfn read(v: u32 | Fault | null) u32 {\n    if (false and v == null) #compile_error_at(\"x\", ~(0 as usize), \"unreachable\");\n    if (v is Fault) { return 0; }\n    if (v == null) { return 1; }\n    return v + 1;\n}";
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "narrowed", files[0..], "app.bsl");
    defer f.deinit();
    const u = f.unit("app.bsl");
    const a = f.arena.allocator();
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const use = f.pos(u, "v + 1");
    try #expect(to_json(a, hover(f.an, a, u, use, .utf16)).index_of("v: u32") != null);
    try #expect(to_json(a, definition(f.an, a, u, use, .utf16)).index_of("\"line\":1") != null);
    try #expect(references(f.an, a, u, f.pos(u, "v: u32"), true, .utf16).len == 5);
}

test "LSP 的成员判断只标记运算符，名为 not 和 in 的参数仍是标识符" {
    const source = "fn inside(not: i32, in: i32) bool { return not not in [0..in) and in in [1..5); }";
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "membership", files[0..], "app.bsl");
    defer f.deinit();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const data = semantic_tokens(f.an, f.arena.allocator(), u, .utf16).data;
    var col: u32 = 0;
    var count: usize = 0;
    var i: usize = 0;
    while (i < data.len) : (i += 5) {
        col += data[i + 1];
        if (data[i + 3] != t_keyword) continue;
        const word = source[col .. col + data[i + 2]];
        try #expect(word == (if (count == 0) "not" else "in"));
        count += 1;
    }
    try #expect(count == 3);
}

test "LSP：类型函数里的局部常量在返回的类型里也认得；照着枚举的成员造的字段跳到那个成员；not in 有说明" {
    const source = "fn Bits(comptime n: usize) type {\n    const Word = if (n <= 8) u8 else u16;\n    return struct {\n        bits: Word = 0,\n        next: ?*Bits(n) = null,\n    };\n}\n\nconst State = enum { hover, focus };\n\nfn Flags(E: type) type {\n    comptime var out: [#fields(E).len]#StructField = undefined;\n    for f, i in #fields(E), [0..) { out[i] = .{ .name = f.name, .type = bool, .default = false }; }\n    return #Struct(out[0..]);\n}\n\npub fn main() void {\n    const b = Bits(4){};\n    const f = Flags(State){ .hover = true, .focus = b.bits not in [0..3) };\n    _ = f.focus;\n}\n";
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "local_types", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    try #expect(to_json(a, definition(f.an, a, u, f.pos(u, "Word = 0"), .utf16)).index_of("\"line\":1,") != null);
    try #expect(to_json(a, definition(f.an, a, u, f.pos(u, "hover = true"), .utf16)).index_of("\"line\":8,") != null);
    try #expect(to_json(a, hover(f.an, a, u, f.pos(u, "not in"), .utf16)).index_of("不在里面") != null);
}

// 着色的结果（每个词五个数：隔几行、隔几列、多长、种类、修饰）里第 line 行第 col 列开头的那个词是什么种类；没有是 null
test fn token_kind_at(data: []const u32, line: u32, col: u32) ?u32 {
    var l: u32 = 0;
    var c: u32 = 0;
    var i: usize = 0;
    while (i + 5 <= data.len) {
        if (data[i] != 0) c = 0;
        l += data[i];
        c += data[i + 1];
        if (l == line and c == col) return data[i + 3];
        i += 5;
    }
    return null;
}

test "LSP：编译期的循环里，头一转不走的那支里声明的局部类型别名——声明和用处都着类型色（试查剪掉的分支时记的是暂定的）" {
    const source = "fn ItemOf(T: type) type {\n    return #elem(T);\n}\n\nconst Line = struct { n: u32 = 0 };\nconst Order = struct { id: u32, lines: []Line };\n\nfn count(row: $Q) usize {\n    var total: usize = 0;\n    for f in #fields(Q) {\n        if (#type_kind(f.type) == .slice) {\n            const Item = ItemOf(f.type);\n            const none: []Item = &.{};\n            total += none.len + #field(row, f.name).len;\n        }\n    }\n    return total;\n}\n\npub fn main() void {\n    _ = count(Order{ .id = 1, .lines = &.{} });\n}\n";
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "pruned_first", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const data = semantic_tokens(f.an, a, u, .utf16).data;
    // 第 11 行（从 0 数）的 const Item，第 12 行的 []Item：种类 1 是 type
    try #expect(token_kind_at(data, 11, 18) == 1);
    try #expect(token_kind_at(data, 12, 26) == 1);
    try #expect(to_json(a, definition(f.an, a, u, f.pos(u, "Item = &"), .utf16)).index_of("\"line\":11,") != null);
}

test "LSP：没人用的泛型里推不出来的地方照样着色——类型里算不出的常量、推不出的局部写在类型的位置上，类型不知道的字面量的字段，出了错的运算的另一边，类型算不出的编译期参数，实例定不下来的泛型调用" {
    const source = "import std.core.mem;\nimport std.core.collections.{List, HashMap};\n\npub fn Wrap(R: type) type {\n    return struct {\n        inner: *R,\n        a: mem.Allocator,\n        cols: []const u8,\n    };\n}\n\npub fn Source(S: type) type {\n    return struct {\n        pub const Entity = S.Entity;\n        src: S,\n\n        pub fn nest(self: *const Self, f: Fn(Entity) $R) R {\n            return f(self.src.first());\n        }\n\n        pub fn collect(self: *const Self, a: mem.Allocator, K: type) !usize {\n            const Child = S.Entity;\n            var out = List(Child).init(a);\n            defer out.deinit();\n            var index: HashMap(K, usize) = .{};\n            defer index.deinit(a);\n            out.push(self.src.first());\n            return out.items.len + index.len();\n        }\n\n        pub fn wrap(self: *const Self, a: mem.Allocator, cols: []const u8) usize {\n            var cur = self.src.rows();\n            const w = Wrap(S.Rows){ .inner = &cur, .a = a, .cols };\n            return w.cols.len;\n        }\n\n        pub fn piece(self: *const Self, a: mem.Allocator, text: []const u8, start: usize, i: usize) []u8 {\n            _ = self;\n            return mem.dupe(a, u8, text[start..i]);\n        }\n    };\n}\n\npub fn RelName(Sch: type, P: type) type {\n    _ = P;\n    return #decl(Sch, \"Rel\");\n}\n\npub fn RelTarget(Sch: type, P: type, comptime name: []const u8) type {\n    _ = Sch;\n    _ = name;\n    return P;\n}\n\npub const SaveOptions = struct { strict: bool = false };\n\npub fn Adapter(Sch: type) type {\n    return struct {\n        pub const Session = struct {\n            a: mem.Allocator,\n\n            pub fn save(\n                self: *const Session, P: type, parent: *const P, comptime which: RelName(Sch, P),\n                children: []const RelTarget(Sch, P, #tag_name(which)), comptime opts: SaveOptions\n            ) !usize {\n                return try self.save_named(P, parent, #tag_name(which), children, opts);\n            }\n\n            fn save_named(\n                self: *const Session, P: type, parent: *const P, comptime name: []const u8, children: []const P,\n                comptime opts: SaveOptions\n            ) !usize {\n                _ = self;\n                _ = parent;\n                if (opts.strict and children.len == 0) return error.empty;\n                return children.len + name.len;\n            }\n        };\n    };\n}\n";
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "guessed_names", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const data = semantic_tokens(f.an, a, u, .utf16).data;
    try #expect(token_kind_at(data, 16, 45) != null); // Entity：Fn(…) 里写的是类型里的常量
    try #expect(token_kind_at(data, 22, 27) != null); // Child：类型构造器的实参是推不出的局部
    try #expect(token_kind_at(data, 32, 37) != null); // inner：类型不知道的字面量的字段名
    try #expect(token_kind_at(data, 27, 35) != null); // index：左边出了错的运算的右边
    try #expect(token_kind_at(data, 63, 62) != null); // which：签名里用到类型算不出的编译期参数
    try #expect(token_kind_at(data, 65, 32) != null); // save_named：实例定不下来的泛型调用的名字
    // 类型算不出的编译期参数、类型函数里写的类型的方法的参数：都跳到参数自己
    try #expect(to_json(a, definition(f.an, a, u, f.pos(u, "which), children, opts"), .utf16))
        .index_of("\"line\":62,") != null);
}

test "LSP：@like(Q.Target) 里的类型名着色、能跳；类型算不出来的地方，.名字 当枚举成员、字面量里的 .名字 = 当字段兜底着色" {
    const source =
        \\const Row = struct { id: u32 };
        \\fn Plan(E: type) type {
        \\    return struct {
        \\        pub const Target = E;
        \\    };
        \\}
        \\fn Bound(Q: type) type {
        \\    return struct {
        \\        q: Q,
        \\        pub fn set(self: Bound(Q), @like(Q.Target) sets: $S) usize {
        \\            _ = self;
        \\            return #fields(S).len;
        \\        }
        \\    };
        \\}
        \\fn wrap(v: $V) ?V {
        \\    return v;
        \\}
        \\fn take(x: $X) usize {
        \\    return #fields(X).len;
        \\}
        \\fn probe(E: type, old: E) usize {
        \\    var n: usize = 0;
        \\    for f in #fields(E) {
        \\        const v = wrap(#field(old, f.name));
        \\        if (v is .null_) n += 1;
        \\        n += take(.{ .base = v });
        \\    }
        \\    return n;
        \\}
        \\pub fn main() void {
        \\    const b = Bound(Plan(Row)){ .q = .{} };
        \\    _ = b.set(.{ .id = 1 });
        \\}
    ;
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "like_and_fallback", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const data = semantic_tokens(f.an, a, u, .utf16).data;
    try #expect(token_kind_at(data, 9, 41) != null and token_kind_at(data, 9, 43) != null); // @like 里的 Q、Target
    try #expect(to_json(a, definition(f.an, a, u, f.pos(u, "Q.Target) sets"), .utf16)).index_of("\"line\":6,") != null);
    try #expect(token_kind_at(data, 25, 18) == 8); // is .null_：v 的类型在没实例的泛型里算不出来，照写法是枚举成员
    try #expect(token_kind_at(data, 26, 22) == 7); // .base =：字面量的类型不知道，照写法是字段
}

test "LSP：经模块名用到的没写类型的常量、只在编译期有的常量（lib.major、lib.setup）——名字有颜色、能跳到声明" {
    const lib =
        \\pub const version_major = 23;
        \\pub const Mode = enum { fast, small };
        \\pub const Setup = struct { mode: Mode, Item: type };
        \\pub const setup = Setup{ .mode = .fast, .Item = u32 };
    ;
    const app =
        \\import .lib;
        \\
        \\pub fn main() void {
        \\    const n: lib.setup.Item = lib.version_major;
        \\    _ = n;
        \\}
    ;
    const files = [_][2][]const u8{ .{ "lib.bsl", lib }, .{ "app.bsl", app } };
    var f = try Fixture.init(testing.allocator(), "folded_consts", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const data = semantic_tokens(f.an, a, u, .utf16).data;
    // 用处登记在名字上：登记在整个 lib.名字 上会和 lib 的着色撞在同一个开头，名字就没颜色了
    try #expect(token_kind_at(data, 3, 34) != null and token_kind_at(data, 3, 17) != null);
    try #expect(to_json(a, definition(f.an, a, u, f.pos(u, "version_major;"), .utf16)).index_of("lib.bsl") != null);
    try #expect(to_json(a, definition(f.an, a, u, f.pos(u, "setup.Item"), .utf16)).index_of("\"line\":3,") != null);
}

test "LSP：comptime q: $Q 的 Q 只在参数上写了一次（体里、返回类型里用的是 q）——照样着色" {
    const source =
        \\fn Rows(W: type, comptime q: $Q, comptime not: $N) type {
        \\    return struct {
        \\        world: *W,
        \\        pub const wanted = #fields(Q).len + #fields(N).len;
        \\
        \\        pub fn start(w: *W) Rows(W, q, not) {
        \\            return .{ .world = w };
        \\        }
        \\    };
        \\}
        \\
        \\pub const World = struct {
        \\    n: usize = 0,
        \\
        \\    pub fn query_without(self: *Self, comptime q: $Q, comptime not: $N) Rows(Self, q, not) {
        \\        return Rows(Self, q, not).start(self);
        \\    }
        \\};
        \\
        \\pub fn main() void {
        \\    var w = World{};
        \\    const b = w.query_without(.{u32}, .{u8});
        \\    _ = b.world.n;
        \\}
    ;
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "comptime_infer", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const data = semantic_tokens(f.an, a, u, .utf16).data;
    try #expect(token_kind_at(data, 14, 51) != null and token_kind_at(data, 14, 69) != null);
}

test "LSP：只在编译期走不到的那支里用过的方法（试查时头一次造出来）——方法体里的名字照样着色" {
    const source =
        \\const Bag(K: type) = struct {
        \\    items: [4]K = undefined,
        \\    n: usize = 0,
        \\
        \\    pub fn iter(self: *const Self) BagIter(K) {
        \\        return .{ .bag = self };
        \\    }
        \\
        \\    pub fn count(self: *const Self) usize {
        \\        return self.n;
        \\    }
        \\};
        \\
        \\const BagIter(K: type) = struct {
        \\    bag: *const Bag(K),
        \\    at: usize = 0,
        \\
        \\    pub fn next(self: *Self) ?K {
        \\        if (self.at >= self.bag.n) return null;
        \\        self.at += 1;
        \\        return self.bag.items[self.at - 1];
        \\    }
        \\};
        \\
        \\fn total(T: type, bag: *const Bag(u32)) u32 {
        \\    var sum: u32 = 0;
        \\    if (comptime #type_kind(T) == .float) {
        \\        for x in bag { sum += x; }
        \\    }
        \\    return sum + bag.count() as u32;
        \\}
        \\
        \\pub fn main() void {
        \\    var b = Bag(u32){};
        \\    _ = total(u32, &b);
        \\}
    ;
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "trial_made_method", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const data = semantic_tokens(f.an, a, u, .utf16).data;
    // Bag(u32).iter、BagIter(u32).next 没人真调：试查完它们只标了“等用到了再查”，要靠“没人调的方法也查一遍”那一步排上
    try #expect(token_kind_at(data, 5, 25) != null and token_kind_at(data, 20, 24) != null);
}

test "SQL 查询翻出来的调用里报的错，附注一路指到写查询的那一行（翻出来的节点自己没有位置）" {
    const source =
        \\const Person = struct { id: i64 };
        \\fn Src(E: type) type {
        \\    return struct {
        \\        pub const Entity = E;
        \\        pub fn param(self: *const Src(E), v: $T) i64 { _ = self; return v as i64; }
        \\        pub fn run_query(self: *const Src(E), tree: struct { nodes: []const u8 = &.{} }, params: []const i64, f: Fn(E) $R) R {
        \\            _ = self;
        \\            _ = tree;
        \\            _ = params;
        \\            if (#size_of(R) != 0) #compile_error("no plan for this query");
        \\            return undefined;
        \\        }
        \\    };
        \\}
        \\pub fn main() void {
        \\    const people = Src(Person){};
        \\    _ = people.where(|p| => p.id > 3).select(|p| => p.id);
        \\}
    ;
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "query_notes", files[0..], "app.bsl");
    defer f.deinit();
    var found = false;
    for *d in f.an.w.diags.items {
        if (d.code != "S029") continue;
        for n in d.notes.items { found = found or f.an.span_text(n.span).starts_with("people.where"); }
    }
    try #expect(found);
}

test "LSP：没人用的泛型里，方法返回自己这个类型函数的更大的实例（Bound(Paged(Q))）：分析有尽头，方法体里照样认得" {
    const source =
        \\fn Paged(Q: type) type {
        \\    return struct { q: Q, page: u32 = 0 };
        \\}
        \\fn Sorted(Q: type) type {
        \\    return struct { q: Q, desc: bool = false };
        \\}
        \\pub fn Session(Db: type) type {
        \\    return struct {
        \\        db: *Db,
        \\        pub fn Bound(Q: type) type {
        \\            return struct {
        \\                q: Q,
        \\                pub fn paged(self: Self) Bound(Paged(Q)) { return .{ .q = .{ .q = self.q } }; }
        \\                pub fn sorted(self: Self) Bound(Sorted(Q)) { return .{ .q = .{ .q = self.q } }; }
        \\            };
        \\        }
        \\        pub fn bind(self: *Self, q: $Q) Bound(Q) { _ = self; return .{ .q }; }
        \\    };
        \\}
        \\pub fn main() void {}
    ;
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "growing_types", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0 and !f.an.w.out_of_guesses());
    try #expect(to_json(a, hover(f.an, a, u, f.pos(u, "q } }; }"), .utf16)).index_of("q: Q") != null);
    try #expect(to_json(a, definition(f.an, a, u, f.pos(u, "Sorted(Q)) {"), .utf16)).index_of("\"line\":3,") != null);
}

test "LSP：类型函数照着别的结构体造的字段（#fields → #Struct，再套一层也一样）跳到原来写的那个字段，找引用也算上" {
    const source = "const Rules = struct {\n    color: u32 = 0,\n    width: u32 = 0,\n};\n\nfn Partial(T: type) type {\n    comptime var out: [#fields(T).len]#StructField = undefined;\n    for f, i in #fields(T), [0..) { out[i] = .{ .name = f.name, .type = ?f.type, .default = null }; }\n    return #Struct(out[0..]);\n}\n\nconst Patch = Partial(Rules);\n\nfn lay(p: Patch, q: Partial(Patch)) bool {\n    return p.width == null and q.color == null;\n}\n\npub fn main() void {\n    _ = lay(.{ .color = 1 }, .{});\n}\n";
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "made_fields", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const at = [_][2][]const u8{
        .{ "color = 1", "\"line\":1," }, .{ "width == null", "\"line\":2," },
        .{ "color == null", "\"line\":1," }
    };
    for x in at { try #expect(to_json(a, definition(f.an, a, u, f.pos(u, x[0]), .utf16)).index_of(x[1]) != null); }
    try #expect(references(f.an, a, u, f.pos(u, "color: u32"), true, .utf16).len == 3);
}

test "LSP 的查询：参数提示按类型认接收者（c: *Cx），泛型容器和字符串的方法也不错位，说明也有" {
    const files = [_][2][]const u8{
        .{
            "app.bsl",
            "const Cx = struct {\n    n: i32,\n    fn put(c: *Cx, first: i32, second: i32) void {\n        c.n = first + second;\n    }\n};\n\nfn Box(T: type) type {\n    return struct {\n        v: T,\n\n        // 换掉里面的\n        fn swap(b: *Box(T), next: T, twice: bool) void {\n            _ = twice;\n            b.v = next;\n        }\n    };\n}\n\npub fn main() void {\n    var c = Cx{ .n = 0 };\n    c.put(1, 2);\n    Cx.put(&c, 3, 4);\n    var b = Box(i32){ .v = 1 };\n    b.swap(5, true);\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "receivers", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const text = f.an.text_of(u).bytes;
    var out = List(u8).init(a);
    defer out.deinit();
    for h in inlay_hints(f.an, a, u, 0, text.len as u32, .utf8) {
        const s = h.label.inlay_hint_label_part_array[0].value;
        if (s.ends_with(":") and s.len > 1) { out.append_slice(s); out.push(' '); }
    }
    try #expect(out.as_slice() == "first: second: first: second: T: next: twice: ");
    const sig = signature_help(f.an, a, u, text, f.pos(u, "1, 2);"), .utf8).!;
    try #expect(sig.active_parameter.! == 1);
    try #expect(to_json(a, hover(f.an, a, u, f.pos(u, "swap(5"), .utf8)).contains("换掉里面的"));
}

test "LSP 的查询：悬停、跳转、找引用、大纲、着色、类型和参数提示、参数提示的签名" {
    const files = [_][2][]const u8{
        .{
            "app.bsl",
            "// 答案\nconst answer: u32 = 42;\n\npub fn main() void {\n    const x = answer + 1;\n    _ = add(x, 2);\n}\n\n// 加起来\n// @param p 左边\nfn add(p: u32, q: u32) u32 {\n    return p + q;\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "queries", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const h = to_json(a, hover(f.an, a, u, f.pos(u, "answer +"), .utf16));
    try #expect(h.index_of("const answer: u32") != null and h.index_of("答案") != null);
    const ha = to_json(a, hover(f.an, a, u, f.pos(u, "add(x"), .utf16));
    try #expect(ha.index_of("fn add(p: u32, q: u32) u32") != null and ha.index_of("加起来") != null);
    try #expect(to_json(a, definition(f.an, a, u, f.pos(u, "answer +"), .utf16)).index_of("\"line\":1") != null);
    try #expect(references(f.an, a, u, f.pos(u, "answer: u32"), true, .utf16).len == 2);
    const syms = to_json(a, document_symbols(f.an, a, u, .utf16));
    try #expect(syms.index_of("\"name\":\"answer\"") != null and syms.index_of("\"name\":\"main\"") != null);
    try #expect(semantic_tokens(f.an, a, u, .utf16).data.len >= 5 * 8);
    const hints = to_json(a, inlay_hints(f.an, a, u, 0, f.an.text_of(u).bytes.len as u32, .utf16));
    try #expect(hints.index_of("\": u32\"") != null
        and hints.index_of("\"p:\"") != null
        and hints.index_of("\"q:\"") != null);
    const text = f.an.text_of(u).bytes;
    const sig = to_json(a, signature_help(f.an, a, u, text, f.pos(u, "2);"), .utf16));
    try #expect(sig.index_of("\"activeParameter\":1") != null and sig.index_of("左边") != null);
}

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

test "LSP 的查询：没写类型的结构体的字段跳到同一个函数里字面量上的名字（前面最近的一处）；简写 .d 是变量 d，改名时拆开" {
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" },
        .{
            "app.bsl",
            "fn pass(v: $V, f: *fn(V) i32) i32 {\n    return f(v);\n}\n\npub fn main() void {\n    const d: i32 = 1;\n    const how: i32 = 2;\n    _ = pass(.{ .d, .how }, |x| => x.d + x.how);\n    _ = pass(.{ .d = how, .how = d }, |y| => y.d - y.how);\n    const pair = .{ .d, .n = how };\n    _ = pair.n;\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "anon_fields", files[0..], "app.bsl");
    defer f.deinit();
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    const goes = |at: []const u8| => to_json(a, definition(f.an, a, u, f.pos(u, at), .utf16).!.range.start);
    try #expect(goes("d + x.how") == "{\"line\":7,\"character\":17}"); // x.d：同一句里的 .d
    try #expect(goes("how);\n    _ = pass(.{ .d = how") == "{\"line\":7,\"character\":21}");
    try #expect(goes("d - y.how") == "{\"line\":8,\"character\":17}"); // 一样的样子写了两处：前面最近的
    try #expect(goes("n;") == "{\"line\":9,\"character\":25}");
    try #expect(goes("d, .how }") == "{\"line\":5,\"character\":10}"); // 简写：变量 d
    try #expect(goes("v);") == "{\"line\":0,\"character\":8}");
    try #expect(f.edits(u, f.pos(u, "d: i32 = 1"), "dd")
        == "app.bsl:10:d = dd, app.bsl:6:dd, app.bsl:8:d = dd, app.bsl:9:dd");
    try #expect(f.edits(u, f.pos(u, "d + x.how"), "nd") == "app.bsl:8:nd, app.bsl:8:nd = d");
    // 在简写上找引用：变量 d 的用处，加上取这个字段的地方
    const refs = to_json(a, references(f.an, a, u, f.pos(u, "d, .how }"), true, .utf16));
    try #expect(refs.count("\"start\":{\"line\":7,") == 2 and refs.count("\"start\":{\"line\":") == 5);
    // 简写的 .d 着字段的颜色（和 .d = … 一样），不是变量的
    const toks = semantic_tokens(f.an, a, u, .utf16).data;
    var on_line: u32 = 0;
    var col: u32 = 0;
    var kinds = List(u32).init(a);
    defer kinds.deinit();
    for i in [0 .. toks.len / 5) {
        if (toks[i * 5] != 0) col = 0;
        on_line += toks[i * 5];
        col += toks[i * 5 + 1];
        if (on_line == 7 and (col == 17 or col == 21) or on_line == 8 and col == 17) kinds.push(toks[i * 5 + 3]);
    }
    try #expect(kinds.items.len == 3 and kinds.items[0] == token_type(.field) and kinds.items[1] == kinds.items[2]
        and kinds.items[0] == kinds.items[1]);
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

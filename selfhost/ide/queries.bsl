//*
LSP 的查询：跳转、找引用、转到实现、语义着色、类型提示查分析时记的索引
（sema/code_index.bsl）；大纲、参数提示看语法树。悬停在 hover.bsl、改名在 rename.bsl、快速修复和重构在 actions.bsl
（这里把它们的入口转出去：用的人照旧写 queries.x）。结果是 std.lsp 的协议类型，从调用的人给的分配器分配
（多半是请求的 arena）；位置按 enc 换算。泛型实例、贴进来的 fn 里同一处会记几次：取第一个、去重。
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.text.{matches_words};
import std.core.fmt;
import std.core.json;
import std.core.collections.{List, HashMap, RawList, Set};
import std.lsp;
import std.lsp.{Encoding};
import basalt.syntax.ast;
import basalt.syntax.doc;
import basalt.front.checker.{Span};
import basalt.front.code_index.{Ref, Decl, SymbolKind};
import basalt.front.code_index;
import basalt.front.lints.{deprecated_in};
import basalt.front.load;
import basalt.front.types;
import .analysis.{Analysis};
import .lang_docs;
import .keyword_docs;
import .type_names.{type_here};

import std.lsp.protocol;
pub import .hover.{hover, hover_in_docs}; // 悬停在 hover.bsl；用的人照旧写 queries.hover
pub import .move.{MovedNames, move_names};
pub import .relocate.{MovedFolder, relocate_edits, relocate_folder_edits, source_in};
pub import .rename.{
    RenameEdit, Renamed, Prepared, prepare_rename, rename_edits, file_rename_edits, RenameResult, EditSet,
    rename_elsewhere, renames_of, rename, workspace_edit
}; // 改名在 rename.bsl
pub import .actions.{Action, Change, changes, Fix, fixes, code_actions}; // 快速修复、重构在 actions.bsl

// 光标落在 [begin, end] 里（名字的末尾也算：光标常停在名字后面）
pub fn covers(s: Span, unit: u32, offset: u32) bool {
    return s.unit == unit and s.begin <= offset and offset <= s.end;
}

pub fn width(s: Span) u32 {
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
pub fn decl_entry_at(an: *const Analysis, unit: u32, offset: u32) ?*const Decl {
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
pub fn fn_nodes(an: *const Analysis, a: mem.Allocator, unit: u32) []FnIn {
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
        if (self.units.put(self.a, decl.unit)) {
            for n in fn_nodes(self.an, self.a, decl.unit) {
                self.at.put(self.a, span_key(.{ .unit = decl.unit, .begin = n.node.data.fn_decl.name_span.begin }), n);
            }
        }
        return self.at.get(span_key(decl));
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

// 标了 @deprecated 的声明：名字的开头 → 那句说明。一个文件头一次问到时走一遍它的树（没写过这个属性的不走）
pub const Outdated = struct {
    @arena a: mem.Allocator,
    an: *const Analysis,
    seen: HashMap(u32, HashMap(u32, []const u8)) = .{},

    // 没弃用的是 null，没写说明的是空的
    pub fn why(self: *Outdated, at: Span) ?[]const u8 {
        if (!self.an.known(at)) return null;
        if (self.seen.get_ptr(at.unit) == null) self.seen.put(self.a, at.unit, self.walk(at.unit));
        return self.seen.get_ptr(at.unit).!.get(at.begin);
    }

    fn walk(self: *Outdated, unit: u32) HashMap(u32, []const u8) {
        var out = HashMap(u32, []const u8){};
        const u = &self.an.prog.units.items[unit];
        if (!u.text.contains("@deprecated")) return out;
        for d in u.module.decls {
            ast.visit(self.a, d, |n| => switch (n.data) {
                .fn_decl => |f| if (deprecated_in(f.attrs)) |t| out.put(self.a, f.name_span.begin, t),
                .var_decl => |v| if (deprecated_in(v.attrs)) |t| out.put(self.a, v.name_span.begin, t),
                .container_type => |c| for f in c.fields {
                    if (deprecated_in(f.attrs)) |t| out.put(self.a, f.span.begin, t);
                },
                else => {}
            });
        }
        return out;
    }
};

// 文档前面添一句“弃用了、改用什么”
pub fn old_note(a: mem.Allocator, why: ?[]const u8, docs: []const u8) []const u8 {
    const w = why ?? return docs;
    return fmt.alloc_print(
        a, $"**Deprecated**{if (w.len == 0) "" else ": "}{w}{if (docs.len == 0) "" else "\n\n"}{docs}"
    );
}

// ---------------------------------------------------------------- 悬停、跳转、找引用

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

pub fn keyword_at(an: *const Analysis, unit: u32, offset: u32) ?KeywordAt {
    const text = an.prog.units.items[unit].text;
    for k in an.prog.units.items[unit].module.keywords {
        if (offset < k.begin or offset > k.end or k.end > text.len) continue;
        const d = keyword_docs.find(text[k.begin..k.end]) ?? continue;
        return .{ .doc = d, .span = .{ .unit, .begin = k.begin, .end = k.end } };
    }
    return null;
}

pub fn lang_name_at(an: *const Analysis, unit: u32, offset: u32) ?LangName {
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
pub fn lang_location(an: *const Analysis, a: mem.Allocator, d: lang_docs.Doc) ?protocol.Location {
    if (an.prog.std_root.len == 0) return null;
    const path = fmt.alloc_print(a, $"{io.path.parent(an.prog.std_root)}/docs/syntax.md");
    if (!io.exists(io.blocking(), path)) return null;
    const pos = protocol.Position{ .line = d.line - 1, .character = d.column - 1 };
    return .{ .uri = lsp.path_to_uri(a, path).!, .range = .{ .start = pos, .end = pos } };
}

// 用到 decl 的地方（去重），include_decl 时声明在最前。import .shapes.{Box as Crate} 以后写着 Crate 的地方也是 Box 的用处
pub fn uses_of(an: *const Analysis, a: mem.Allocator, decl: Span, include_decl: bool) []Span {
    var names: Set(u64) = .{}; // 声明自己、它在各个文件里另起的名字（另起的名字再转出去又起一个的也算）
    defer names.deinit(a);
    names.put(a, span_key(decl));
    var more = true;
    while (more) {
        more = false;
        for *r in an.index.refs.items {
            if (r.renames and names.contains(span_key(r.decl)) and names.put(a, span_key(r.use))) more = true;
        }
    }
    return collect_uses(an, a, decl, include_decl, &names, true);
}

// 同 uses_of，只要写着它自己名字的地方（改名用）：as 后面另起的名字、用那个名字的地方不算
pub fn uses_by_name(an: *const Analysis, a: mem.Allocator, decl: Span, include_decl: bool) []Span {
    var names: Set(u64) = .{};
    defer names.deinit(a);
    names.put(a, span_key(decl));
    return collect_uses(an, a, decl, include_decl, &names, false);
}

fn collect_uses(
    an: *const Analysis, a: mem.Allocator, decl: Span, include_decl: bool, names: *const Set(u64), renamed: bool
) []Span {
    var out = List(Span).init(a);
    var seen: Set(u64) = .{};
    defer seen.deinit(a);
    if (include_decl) {
        out.push(decl);
        seen.put(a, span_key(decl));
    }
    for *r in an.index.refs.items {
        if (r.renames and !renamed) continue;
        if (names.contains(span_key(r.decl)) and seen.put(a, span_key(r.use))) out.push(r.use);
    }
    return out.to_owned_slice();
}

// 一个位置当哈希表的键（哪个模块、从哪开始）
pub fn span_key(s: Span) u64 {
    return (s.unit as u64) << 32 | s.begin as u64;
}

// 光标处的名字的用处。简写是两样东西，两样的都给：.{ .d } 的 d 是变量 d 的用处、也是这个字面量的字段 d；
// const .{ .d } = x 的 d 是 x 的字段、也是新声明的变量（同 TypeScript 的简写）
fn uses_at(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, include_decl: bool) []Span {
    const decl = decl_at(an, unit, offset) ?? return &.{};
    var out = List(Span).init(a);
    out.append_slice(uses_of(an, a, decl, include_decl));
    const here = (ref_at(an, unit, offset) ?? return out.to_owned_slice()).use;
    for *r in an.index.refs.items { // 另一样：声明就写在这个名字上的
        const d = r.decl;
        if (d.unit != here.unit or d.begin != here.begin or d.end != here.end or d.begin == d.end) continue;
        if (d.unit == decl.unit and d.begin == decl.begin) break;
        for s in uses_of(an, a, d, false) { if (span_key(s) != span_key(here)) out.push(s); }
        break;
    }
    return out.to_owned_slice();
}

pub fn references(
    an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, include_decl: bool, enc: Encoding
) []protocol.Location {
    var out = List(protocol.Location).init(a);
    for s in uses_at(an, a, unit, offset, include_decl) { out.push(an.location(a, s, enc).!); }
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
    // #内建：说明没有写成签名的（悬停带出处）。别按名字找：#max(…) 会找成库里另一个 max
    if (b > 0 and cur[b - 1] == '#') return null;
    const member = b > 0 and cur[b - 1] == '.';
    // 被调的函数：最近一次分析里这个位置的引用；编辑着位置变了的话按名字找（先找这个文件里的）
    var node: ?FnIn = null;
    var unit: u32 = 0; // node 在哪个模块
    if (analyzed != null) {
        if (an.text_of(analyzed).bytes == cur) {
            if (ref_at(an, analyzed, b)) |r| {
                node = fn_in_at(an, a, r.decl);
                unit = r.decl.unit;
                // 调的是一个值（局部的闭包、参数里的回调、字段里的函数指针）：照它的类型给。局部的、参数不是能调的类型时
                // 没有提示——以前接着按名字找，f(2, 3) 找成别的文件里碰巧叫 f 的函数
                const value = r.kind == .local
                    or r.kind == .param
                    or r.kind == .variable
                    or r.kind == .constant
                    or r.kind == .field;
                if (node == null and value) {
                    if (typed_signature(a, name, r, commas, enc)) |s| return s;
                    if (r.kind == .local or r.kind == .param) return null;
                }
            }
        }
        if (node == null) {
            node = fn_named(an, a, analyzed, name);
            unit = analyzed;
        }
    }
    // 别的文件里按名字找：单独的名字只认模块里 pub 的函数（类型里的方法、不 pub 的在这里本来就写不出来），
    // . 后面的认方法和 pub 的函数
    var k: u32 = 0;
    while (node == null and k < an.unit_count()) : (k += 1) {
        for n in fn_nodes(an, a, k) {
            const d = n.node.data.fn_decl;
            if (d.name != name) continue;
            if (if (member) (n.owner.len != 0 or d.is_pub) else (n.owner.len == 0 and d.is_pub)) {
                node = n;
                unit = k;
                break;
            }
        }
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
    if (member and receives(an, unit, f)) active += 1; // x.f(…)：self 已经给了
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

// 调的是一个值：它的类型是 Fn(…) / fn (…) 时照类型给签名（名字: 类型，各个参数是类型里逗号隔开的那几段）；不是是 null
fn typed_signature(
    a: mem.Allocator, name: []const u8, r: *const Ref, commas: u32, enc: Encoding
) ?protocol.SignatureHelp {
    const text = types.type_name(a, r.detail.ty ?? return null);
    const at = text.index_of("Fn(") ?? text.index_of("fn (") ?? return null;
    const open = at + text[at..].index_of("(").!;
    const label = fmt.alloc_print(a, $"{name}: {text}");
    const shift = name.len + 2;
    var params = List(protocol.ParameterInformation).init(a);
    var depth: u32 = 0;
    var start = open + 1;
    for ch, i in text[open..], [open..) {
        const closes = ch == ')' or ch == ']' or ch == '}';
        if (ch == '(' or ch == '[' or ch == '{') depth += 1;
        if (closes) depth -= 1;
        if (!(ch == ',' and depth == 1) and !(closes and depth == 0)) continue;
        while (start < i and text[start] == ' ') start += 1;
        if (start < i)
            params.push(.{ .label = .{ .value1 = .{
                enc.count(label[0 .. shift + start]), enc.count(label[0 .. shift + i])
            } } });
        start = i + 1;
        if (depth == 0) break;
    }
    const sigs = mem.alloc(a, protocol.SignatureInformation, 1);
    sigs[0] = .{ .label, .parameters = params.to_owned_slice() };
    return .{ .signatures = sigs, .active_signature = 0, .active_parameter = commas };
}

// ---------------------------------------------------------------- 大纲

// 一个文件的大纲。名字后面的一句（detail，VS Code 的大纲、JetBrains 的结构里淡淡的那段）是源码里写着的：函数是参数和返回类型，
// 字段、写了类型的常量变量是类型，没写类型的常量是它的值（只要字面量）
const Outliner = struct {
    an: *const Analysis,
    @arena a: mem.Allocator,
    unit: u32,
    enc: Encoding,
    text: []const u8,

    fn one(
        self: *const Outliner, name: []const u8, kind: protocol.SymbolKind, whole: ast.Span, sel0: ast.Span,
        note: []const u8 = "", kids: []const protocol.DocumentSymbol = &.{}, attrs: []ast.Attr = &.{}
    ) protocol.DocumentSymbol {
        const sel = if (sel0.begin < whole.begin or sel0.end > whole.end) whole else sel0;
        const unit = self.unit;
        return .{
            .name = if (name.len == 0) "_" else name,
            .detail = if (note.len == 0) null else note,
            .kind,
            .range = self.an.range(.{ .unit, .begin = whole.begin, .end = whole.end }, self.enc),
            .selection_range = self.an.range(.{ .unit, .begin = sel.begin, .end = sel.end }, self.enc),
            .children = if (kids.len == 0) null else kids,
            .tags = if (deprecated_in(attrs) == null) null else &.{ .deprecated } // 大纲里也划掉
        };
    }

    // 源码里的一段写成一行：注释不要，空白和换行并成一个空格；太长的截断
    fn line(self: *const Outliner, begin: u32, end: u32) []const u8 {
        const most = 160;
        var out: RawList(u8) = .{};
        const s = self.text[begin..#max(begin, end)];
        var i: usize = 0;
        while (i < s.len and out.items.len < most) : (i += 1) {
            if (s[i..].starts_with("//")) i += s[i..].index_of_byte('\n') ?? s.len - i;
            if (i >= s.len) break;
            const blank = s[i] == ' ' or s[i] == '\t' or s[i] == '\n' or s[i] == '\r';
            if (!blank) out.push(self.a, s[i])
            else if (out.items.len != 0 and out.items[^1] != ' ' and out.items[^1] != '(') out.push(self.a, ' ');
        }
        while (i < s.len and out.items.len != 0 and s[i] & 0xC0 == 0x80) { // 不切在半个字上
            out.push(self.a, s[i]);
            i += 1;
        }
        const whole = out.items.trim();
        return if (i < s.len) fmt.alloc_print(self.a, $"{whole}…") else whole.replace(self.a, " )", ")");
    }

    fn function(self: *const Outliner, n: *const ast.Node, f: *const ast.FnDecl, kind: protocol.SymbolKind)
        protocol.DocumentSymbol {
            const end = if (f.body) |b| b.span.begin else n.span.end;
            return self.one(
                f.name, kind, n.span, f.name_span, self.line(f.name_span.end, end).trim_end().trim(";"), &.{},
                f.attrs
            );
        }

    // 常量、变量、字段：写着的类型，不然是字面量的值
    fn typed(self: *const Outliner, ty: ?*const ast.Node, value: ?*const ast.Node) []const u8 {
        if (ty) |t| return self.line(t.span.begin, t.span.end);
        const v = value ?? return "";
        const plain = switch (v.data) {
            .int_lit, .float_lit, .string_lit, .bool_lit, .char_lit, .enum_lit, .unary => true,
            else => false
        };
        return if (plain) fmt.alloc_print(self.a, $"= {self.line(v.span.begin, v.span.end)}") else "";
    }

    fn decls(self: *const Outliner, all: []*ast.Node, in_type: bool) []protocol.DocumentSymbol {
        var out: RawList(protocol.DocumentSymbol) = .{};
        for n in all {
            switch (n.data) {
                .fn_decl => |f| out.push(self.a, self.function(n, f, if (in_type) .method else .function)),
                .test_decl => |t| {
                    out.push(self.a, self.one(
                        fmt.alloc_print(self.a, $"{test_word(t)} \"{t.name}\""), .function, n.span, t.name_span
                    ));
                },
                .var_decl => |v| { if (v.name.len != 0) out.push(self.a, self.variable(n, v)); },
                else => {},
            }
        }
        return out.items;
    }

    fn variable(self: *const Outliner, n: *const ast.Node, v: *const ast.VarDecl) protocol.DocumentSymbol {
        const val = v.value ?? return self.one(
            v.name, if (v.is_const) .constant else .variable, n.span, v.name_span, self.typed(v.ty, null), &.{}, v.attrs
        );
        var kids: RawList(protocol.DocumentSymbol) = .{};
        switch (val.data) {
            .container_type => |c| {
                for f in c.fields {
                    kids.push(self.a, self.one(
                        f.name, if (c.kind == .enum_) .enum_member else .field, f.span, f.span,
                        self.typed(f.ty, if (c.kind == .enum_) f.value else null), &.{}, f.attrs
                    ));
                }
                kids.append_slice(self.a, self.decls(c.decls, true));
                return self.one(
                    v.name, if (c.kind == .enum_) .enum_ else .struct_, n.span, v.name_span, "", kids.items, v.attrs
                );
            },
            .interface_type => |it| {
                for m in it.methods { kids.push(self.a, self.function(m, m.data.fn_decl, .method)); }
                return self.one(v.name, .interface_, n.span, v.name_span, "", kids.items, v.attrs);
            },
            else => return self.one(
                v.name,
                if (v.is_const) .constant else .variable,
                n.span,
                v.name_span,
                self.typed(v.ty, val),
                &.{},
                v.attrs
            ),
        }
    }
};

pub fn document_symbols(an: *const Analysis, a: mem.Allocator, unit: u32, enc: Encoding) []protocol.DocumentSymbol {
    const u = &an.prog.units.items[unit];
    const o = Outliner{ .an, .a, .unit, .enc, .text = u.text };
    return o.decls(u.module.decls, false);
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
        const k = span_key(r.decl);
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
            if (one and p.len == 1) continue; // println(s)、abs(x)：只有一个参数、名字就一个字母，写出来没有信息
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
        if (h.at.unit == unit and h.at.begin >= begin and h.at.begin <= end and seen.put(a, h.at.begin)) {
            out.push(a, .{
                .position = an.position(unit, h.at.begin, enc),
                .label = .{ .inlay_hint_label_part_array = type_label(an, a, h.ty, enc) },
                .kind = .type_,
                .text_edits = written_type(an, a, unit, h, enc)
            });
        }
    }
    param_hints(an, a, unit, begin, end, enc, &out);
    return out.to_owned_slice(a);
}

// 双击类型提示把它写进源码的改动：const x = … 才写得下类型（for、捕获的不行），类型照这个文件看得到的名字写
fn written_type(
    an: *const Analysis, a: mem.Allocator, unit: u32, h: code_index.Hint, enc: Encoding
) ?[]protocol.TextEdit {
    const rest = an.text_of(unit).bytes[h.at.begin..].trim_start();
    if (!rest.starts_with("=") or rest.starts_with("==") or rest.starts_with("=>")) return null;
    const ty = type_here(an, a, unit, #const_cast(h.ty)) ?? return null;
    const at = an.position(unit, h.at.begin, enc);
    const edits = mem.alloc(a, protocol.TextEdit, 1);
    edits[0] = .{ .range = .{ .start = at, .end = at }, .new_text = fmt.alloc_print(a, $": {ty}") };
    return edits;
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
pub const m_declaration: u32 = 1;
pub const m_readonly: u32 = 2;
pub const m_constant: u32 = 4;

pub fn semantic_legend() protocol.SemanticTokensLegend {
    return .{
        .token_types = &.{
            "namespace", "type", "struct", "enum", "interface", "parameter", "variable", "property", "enumMember",
            "function", "method", "keyword", "typeParameter", "operator", "label"
        },
        .token_modifiers = &.{ "declaration", "readonly", "constant" },
    };
}

pub fn token_mods(k: SymbolKind, is_mut: bool) u32 {
    const m: u32 = if (!is_mut and (k == .local or k == .param or k == .constant)) m_readonly else 0;
    return if (k == .constant) m | m_constant else m;
}

pub fn token_type(k: SymbolKind) u32 {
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
        // 当函数用的 lambda（.default(|| => .open)）的“声明”是它整个：里面的名字各有各的颜色，不拿一种颜色盖住
        if (r.decl.unit == unit
                and r.decl.end > r.decl.begin
                and !(r.kind == .function and an.span_text(r.decl).starts_with("|")))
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

// ---------------------------------------------------------------- 用处高亮、按名字找符号、类型的定义、调用层次（2026-12-14 补的）

// 光标处的名字在这个文件里的声明和用处（documentHighlight）：声明和赋值的左边算写，别的算读
pub fn highlights(
    an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, enc: Encoding
) []protocol.DocumentHighlight {
    const decl = decl_at(an, unit, offset) ?? return &.{};
    const text = an.text_of(unit).bytes;
    var out = List(protocol.DocumentHighlight).init(a);
    for s in uses_at(an, a, unit, offset, true) {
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
// 常量、全局变量、字段、枚举成员；名字里有 query，或者照词头对得上（gop 是 get_or_put；不分大小写）；最多 1000 个
pub fn workspace_symbols(
    an: *const Analysis, a: mem.Allocator, query: []const u8, enc: Encoding
) []protocol.WorkspaceSymbol {
    var out = List(protocol.WorkspaceSymbol).init(a);
    for d in an.index.decls.items {
        const kind = proto_kind(d.kind) ?? continue;
        if (!an.known(d.name) or an.prog.units.items[d.name.unit].is_c) continue;
        const name = an.span_text(d.name);
        if (name.len == 0 or name == "_" or !(name.contains_ignore_case(query) or matches_words(name, query))) continue;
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

// 转到实现：光标在接口的名字上（声明处、用处都行）给按结构满足它的类型，在接口里的方法名上给各个类型里的那个方法
//（分析完时记的：sema/code_index.bsl 的 index_impls）
pub fn implementations(
    an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, enc: Encoding
) []protocol.Location {
    var out = List(protocol.Location).init(a);
    const decl = decl_at(an, unit, offset) ?? return out.to_owned_slice();
    for i in an.index.impls.items {
        if (i.iface.unit == decl.unit and i.iface.begin == decl.begin and an.known(i.ty))
            out.push(an.location(a, i.ty, enc).!);
    }
    for i in an.index.impl_methods.items {
        if (i.want.unit == decl.unit and i.want.begin == decl.begin and an.known(i.have))
            out.push(an.location(a, i.have, enc).!);
    }
    return out.to_owned_slice();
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
        const caller = if (enclosing_fn(an, a, r.use)) |f| f.data.fn_decl.name_span
            else if (enclosing_test(an, r.use)) |t| t.data.test_decl.name_span
            else continue;
        var k: usize = undefined;
        if (index_of_span(callers.items, caller, r.use.unit)) |existing| k = existing else {
            callers.push(.{ .unit = r.use.unit, .begin = caller.begin, .end = caller.end });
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
        if (!seen.put(a, ((lines.line_of(sp.begin) as u64) << 32) | (#hash(name) & 0xFFFF_FFFF))) continue;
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

fn test_word(t: *const ast.TestDecl) []const u8 {
    return if (t.is_bench) "bench" else if (t.is_fuzz) "fuzz" else "test";
}

// 包着 use 的测试块（test、bench、fuzz）
fn enclosing_test(an: *const Analysis, use: Span) ?*ast.Node {
    for n in an.prog.units.items[use.unit].module.decls {
        if (n.data == .test_decl and n.span.begin <= use.begin and use.end <= n.span.end) return n;
    }
    return null;
}

// 名字在 decl 的函数 / 方法 / 测试当调用层次的一项（不是的给 null）；detail 是在哪个模块、哪个类型里
fn call_item(an: *const Analysis, a: mem.Allocator, decl: Span, enc: Encoding) ?protocol.CallHierarchyItem {
    if (!an.known(decl)) return null;
    const prefix = an.prog.units.items[decl.unit].prefix;
    const uri = lsp.path_to_uri(a, an.path_of(decl.unit)).!;
    if (enclosing_test(an, decl)) |n| {
        const t = n.data.test_decl;
        if (t.name_span.begin != decl.begin) return null;
        return .{
            .name = fmt.alloc_print(a, $"{test_word(t)} \"{t.name}\""), .kind = .event, .detail = prefix, .uri,
            .range = an.range(.{ .unit = decl.unit, .begin = n.span.begin, .end = n.span.end }, enc),
            .selection_range = an.range(decl, enc)
        };
    }
    const x = fn_in_at(an, a, decl) ?? return null;
    const n = x.node;
    return .{
        .name = n.data.fn_decl.name,
        .kind = if (receives(an, decl.unit, x)) .method else .function,
        .detail = if (x.owner.len == 0) prefix else fmt.alloc_print(a, $"{prefix}.{x.owner}"), .uri,
        .range = an.range(.{ .unit = decl.unit, .begin = n.span.begin, .end = n.span.end }, enc),
        .selection_range = an.range(decl, enc),
    };
}

// ---------------------------------------------------------------- 测试

import std.io;
import std.core.testing;
import .analysis;
import .structure;

// 临时目录里放几个文件、把 entry 当入口分析（用完 destroy、删目录）。pub：这个文件夹里别的文件的测试也用
pub const Fixture = struct {
    arena: mem.Arena,
    tmp: io.TempDir,
    an: *Analysis,

    pub fn init(a: mem.Allocator, name: []const u8, files: []const [2][]const u8, entry: []const u8) !Fixture {
        var arena = mem.Arena.init(a);
        errdefer arena.deinit();
        const al = arena.allocator();
        var tmp = try io.TempDir.create(a, fmt.alloc_print(al, $"basalt-{name}"));
        errdefer tmp.deinit();
        for f in files {
            const path = tmp.file(al, f[0]);
            try io.blocking().make_path(io.path.parent(path));
            try io.write_file(io.blocking(), path, f[1]);
        }
        var s = analysis.Session.init(a);
        defer s.deinit();
        return .{ .arena, .tmp, .an = s.analyze(tmp.file(al, entry)) };
    }

    pub fn deinit(self: *Fixture) void {
        self.an.destroy();
        self.tmp.deinit();
        self.arena.deinit();
    }

    pub fn unit(self: *Fixture, file: []const u8) u32 {
        return self.an.unit_of(self.arena.allocator(), self.tmp.file(self.arena.allocator(), file)).!;
    }

    // 文件里第一次出现 s 的偏移
    pub fn pos(self: *Fixture, unit: u32, s: []const u8) u32 {
        return self.an.text_of(unit).bytes.index_of(s).! as u32;
    }

    // 文件改名时别处要改的每一处，写法同 edits
    pub fn file_edits(self: *Fixture, unit: u32, old: []const u8, name: []const u8) []const u8 {
        return self.listed(file_rename_edits(self.an, self.arena.allocator(), unit, old, name));
    }

    // 改名的每一处：“文件:行:换成的”排好序、用 , 连起来；改不了是 error: 为什么
    pub fn edits(self: *Fixture, unit: u32, offset: u32, name: []const u8) []const u8 {
        return self.listed(rename_edits(self.an, self.arena.allocator(), unit, offset, name));
    }

    pub fn listed(self: *Fixture, got: Renamed) []const u8 {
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

pub fn to_json(a: mem.Allocator, v: $T) []const u8 {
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

test "LSP：泛型里的 T 写在算式里（T == Box）是参数的用处，不算绑的那个类型的引用" {
    const source = "const Box = struct { n: i32 };\nconst Other = struct { s: i32 };\nfn same(a: $T, b: T) bool {\n    if (T == Other) return a.s == b.s;\n    if (T == Box) return a.n == b.n;\n    return false;\n}\nfn pick(T: type, x: T) T {\n    if (T == Box) return x;\n    return x;\n}\npub fn main() void {\n    const b = Box{ .n = 1 };\n    _ = same(b, b);\n    _ = pick(Box, b);\n}\n";
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "bound_type", files[0..], "app.bsl");
    defer f.deinit();
    const u = f.unit("app.bsl");
    const a = f.arena.allocator();
    try #expect(f.an.loaded and f.an.w.errors == 0);
    // Box：声明、两处 == Box、Box{、pick(Box——五处；T 是 Box 的实例里的 T 不算
    try #expect(references(f.an, a, u, f.pos(u, "Box = struct"), true, .utf16).len == 5);
    // T（same 的）：$T、b: T、两处 T ==
    try #expect(references(f.an, a, u, f.pos(u, "T, b: T"), true, .utf16).len == 4);
    // 悬停在算式里的 T 上还是“类型参数 T = Box”，跳到参数
    try #expect(to_json(a, hover(f.an, a, u, f.pos(u, "T == Other"), .utf16)).index_of("type parameter T") != null);
    try #expect(to_json(a, definition(f.an, a, u, f.pos(u, "T == Other"), .utf16)).index_of("\"line\":2") != null);
}

test "LSP：#field(v, f.name) 的名字是算出来的，不算哪个字段的引用；写成字符串的只算引号里面那一段（改名不动引号）" {
    const source = "const P = struct { x: i32, y: i32 };\nfn sum(v: $T) i32 {\n    var n: i32 = 0;\n    for f in #fields(T) { n += #field(v, f.name); }\n    return n;\n}\npub fn main() void {\n    const p = P{ .x = 1, .y = 2 };\n    _ = sum(p) + #field(p, \"x\") + p.x;\n}\n";
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "reflected_field", files[0..], "app.bsl");
    defer f.deinit();
    const u = f.unit("app.bsl");
    const a = f.arena.allocator();
    try #expect(f.an.loaded and f.an.w.errors == 0);
    // x：声明、.x = 1、"x" 里面、p.x——四处；f.name 不算
    try #expect(references(f.an, a, u, f.pos(u, "x: i32"), true, .utf16).len == 4);
    try #expect(references(f.an, a, u, f.pos(u, "y: i32"), true, .utf16).len == 2);
    switch (rename_edits(f.an, a, u, f.pos(u, "x: i32"), "left")) {
        .why => return error.cant_rename,
        .edits => |edits| {
            try #expect(edits.len == 4);
            for e in edits { try #expect(f.an.span_text(e.at) == "x"); } // 引号、f.name 都不在改的范围里
        },
    }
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
    const source = "import std.core.mem;\nimport std.core.collections.{List, HashMap};\n\npub fn Wrap(R: type) type {\n    return struct {\n        inner: *R,\n        a: mem.Allocator,\n        cols: []const u8,\n    };\n}\n\npub fn Source(S: type) type {\n    return struct {\n        pub const Entity = S.Entity;\n        src: S,\n\n        pub fn nest(self: *const Self, f: Fn(Entity) $R) R {\n            return f(self.src.first());\n        }\n\n        pub fn collect(self: *const Self, a: mem.Allocator, K: type) !usize {\n            const Child = S.Entity;\n            var out = List(Child).init(a);\n            defer out.deinit();\n            var index: HashMap(K, usize) = .{};\n            defer index.deinit(a);\n            out.push(self.src.first());\n            return out.items.len + index.len();\n        }\n\n        pub fn wrap(self: *const Self, a: mem.Allocator, cols: []const u8) usize {\n            var cur = self.src.rows();\n            const w = Wrap(S.Rows){ .inner = &cur, .a = a, .cols };\n            return w.cols.len;\n        }\n\n        pub fn piece(self: *const Self, a: mem.Allocator, text: []const u8, start: usize, i: usize) []u8 {\n            _ = self;\n            return mem.dupe(a, u8, text[start..i]);\n        }\n    };\n}\n\npub fn RelName(Sch: type, P: type) type {\n    _ = P;\n    return Sch.Rel;\n}\n\npub fn RelTarget(Sch: type, P: type, comptime name: []const u8) type {\n    _ = Sch;\n    _ = name;\n    return P;\n}\n\npub const SaveOptions = struct { strict: bool = false };\n\npub fn Adapter(Sch: type) type {\n    return struct {\n        pub const Session = struct {\n            a: mem.Allocator,\n\n            pub fn save(\n                self: *const Session, P: type, parent: *const P, comptime which: RelName(Sch, P),\n                children: []const RelTarget(Sch, P, #tag_name(which)), comptime opts: SaveOptions\n            ) !usize {\n                return try self.save_named(P, parent, #tag_name(which), children, opts);\n            }\n\n            fn save_named(\n                self: *const Session, P: type, parent: *const P, comptime name: []const u8, children: []const P,\n                comptime opts: SaveOptions\n            ) !usize {\n                _ = self;\n                _ = parent;\n                if (opts.strict and children.len == 0) return error.empty;\n                return children.len + name.len;\n            }\n        };\n    };\n}\n";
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

test "LSP：转到实现——接口的名字上（声明处、用处都行）给按结构满足它的类型，接口里的方法名上给各个类型里的那个方法；不满足的不列" {
    const source =
        \\const Shape = interface {
        \\    fn area(self: *const Self) f32;
        \\    fn name(self: *const Self) []const u8;
        \\
        \\    fn twice(self: *const Self) f32 {
        \\        return self.area() * 2;
        \\    }
        \\};
        \\
        \\const Circle = struct {
        \\    r: f32,
        \\
        \\    pub fn area(self: *const Circle) f32 {
        \\        return 3 * self.r * self.r;
        \\    }
        \\
        \\    pub fn name(self: *const Circle) []const u8 {
        \\        _ = self;
        \\        return "circle";
        \\    }
        \\};
        \\
        \\const Square = struct {
        \\    side: f32,
        \\
        \\    pub fn area(self: *const Square) f32 {
        \\        return self.side * self.side;
        \\    }
        \\
        \\    pub fn name(self: *const Square) []const u8 {
        \\        _ = self;
        \\        return "square";
        \\    }
        \\};
        \\
        \\const Dot = struct {
        \\    x: f32,
        \\
        \\    pub fn name(self: *const Dot) []const u8 {
        \\        _ = self;
        \\        return "dot";
        \\    }
        \\};
        \\
        \\fn total(s: *const Shape) f32 {
        \\    return s.area();
        \\}
        \\
        \\pub fn main() void {
        \\    const c = Circle{ .r = 1 };
        \\    const d = Dot{ .x = 0 };
        \\    _ = total(&c as *const Shape);
        \\    _ = d.name();
        \\}
    ;
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "implementations", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    // 声明处：Circle、Square 两个（没人当接口用过的 Square 也算）；Dot 少一个 area，不列
    const at_decl = to_json(a, implementations(f.an, a, u, f.pos(u, "Shape = interface"), .utf16));
    try #expect(implementations(f.an, a, u, f.pos(u, "Shape = interface"), .utf16).len == 2);
    try #expect(at_decl.index_of("\"line\":9,") != null and at_decl.index_of("\"line\":22,") != null);
    // 用处上问也一样
    try #expect(implementations(f.an, a, u, f.pos(u, "Shape) f32 {"), .utf16).len == 2);
    // 接口里的方法：两个类型各自的 area；有默认实现、没人另写的 twice 没有
    const methods = to_json(a, implementations(f.an, a, u, f.pos(u, "area(self: *const Self)"), .utf16));
    try #expect(methods.index_of("\"line\":12,") != null and methods.index_of("\"line\":25,") != null);
    try #expect(implementations(f.an, a, u, f.pos(u, "twice(self"), .utf16).len == 0);
    // 不是接口的东西上是空的
    try #expect(implementations(f.an, a, u, f.pos(u, "Dot = struct"), .utf16).len == 0);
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

test "LSP 的着色：SQL 查询里不当代码查的地方——条件里列上的方法（指到标准库的函数）、链最外面的修饰、列和枚举成员比" {
    const source =
        \\import std.core.str;
        \\const Level = enum { low, high };
        \\const Post = struct { id: i64, title: []const u8, star: i64, level: Level };
        \\fn later(comptime f: *const fn () Level) Level { return f(); }
        \\const Kind = enum { var_, field, int, bin, str, contains, agg, group_key, native, text, eq, and_ };
        \\const Node = struct { kind: Kind, a: u32 = 0, b: u32 = 0, n: i64 = 0, s: []const u8 = "", func: Kind = .agg, op: Kind = .eq };
        \\const Order = struct { node: u32, desc: bool = false };
        \\const Tree = struct {
        \\    nodes: []const Node, joins: []const u32, wheres: []const u32, orders: []const Order, select: []const u32,
        \\    group: []const u32 = &.{}, having: []const u32 = &.{}
        \\};
        \\fn Rows(R: type) type {
        \\    return struct {
        \\        pub const Entity = R;
        \\        pub const Row = R;
        \\        limit: u64 = 0,
        \\        pub fn param(self: *const Rows(R), v: $T) i64 { _ = self; return v as i64; }
        \\        pub fn run_query(self: *const Rows(R), tree: Tree, params: []const i64, f: Fn(R) $R2) Rows(R2) {
        \\            _ = self; _ = tree; _ = params; _ = f;
        \\            return .{};
        \\        }
        \\        pub fn take(self: Rows(R), n: u64) Rows(R) { var q = self; q.limit = n; return q; }
        \\    };
        \\}
        \\fn Src(E: type) type {
        \\    return struct {
        \\        pub const Entity = E;
        \\        pub fn param(self: *const Src(E), v: $T) i64 { _ = self; return v as i64; }
        \\        pub fn run_query(self: *const Src(E), tree: Tree, params: []const i64, f: Fn(E) $R) Rows(R) {
        \\            _ = self; _ = tree; _ = params; _ = f;
        \\            return .{};
        \\        }
        \\    };
        \\}
        \\pub fn main() void {
        \\    const posts = Src(Post){};
        \\    const a = posts.where(|p| => p.title.contains("x") and p.level == .high).select(|p| => p.id).take(3);
        \\    _ = a;
        \\    _ = later(|| => .low);
        \\    _ = str.contains("abc", "b"); // 字符串的方法在 std.core.str：程序里得有人 import 过它
        \\}
    ;
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "query_colors", files[0..], "app.bsl");
    defer f.deinit();
    const al = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const data = semantic_tokens(f.an, al, u, .utf16).data;
    const line: u32 = 36; // const a = posts.where(…)…（0 起）
    const text = "    const a = posts.where(|p| => p.title.contains(\"x\") and p.level == .high).select(|p| => p.id).take(3);";
    // 条件里列上的方法（where 的 lambda 不当代码查）、链最外面的修饰：都有颜色
    try #expect(token_kind_at(data, line, text.index_of("contains").! as u32) != null);
    try #expect(token_kind_at(data, line, text.index_of("take").! as u32) != null);
    // lambda 的参数：用的地方和声明的地方同一种颜色
    const param = token_kind_at(data, line, text.index_of("p| => p.title").! as u32);
    try #expect(param != null and param == token_kind_at(data, line, text.index_of("p.title").! as u32));
    // p.level == .high：跳到枚举的成员（第 1 行）；当函数用的 lambda（|| => .low）不整段一个颜色，里面的 .low 有自己的
    try #expect(token_kind_at(data, line, text.index_of("high").! as u32) != null);
    try #expect(to_json(al, definition(f.an, al, u, f.pos(u, "high).select"), .utf16)).index_of("\"line\":1").! > 0);
    try #expect(token_kind_at(data, line + 2, "    _ = later(".len as u32) == null);
    try #expect(token_kind_at(data, line + 2, "    _ = later(|| => .".len as u32) != null);
    // contains 跳到标准库里字符串的那个函数
    try #expect(to_json(al, definition(f.an, al, u, f.pos(u, "contains(\"x\")"), .utf16)).index_of("str.bsl") != null);
}

// 2026-12-29：r598 起着色时去取“声明的文字”，没有声明的（unit 是空值）越界，带检查的语言服务一打开 ORM 的源文件就停
test "LSP 的着色：没有声明的（查询里的 any、没有位置的）——有颜色，取它的文字是空的" {
    const source =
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
        \\const Kind = enum { var_, field, int, bin, str, contains, agg, group_key, native, text, eq, and_, gt, exists };
        \\const Node = struct { kind: Kind, a: u32 = 0, b: u32 = 0, n: i64 = 0, s: []const u8 = "", func: Kind = .agg, op: Kind = .agg };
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
        \\    const a = users.where(|u| => u.posts.any(|p| => p.id > 1) and u.name.contains("x")).select(|u| => u.id);
        \\    _ = a;
        \\}
    ;
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "query_builtins", files[0..], "app.bsl");
    defer f.deinit();
    const al = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const data = semantic_tokens(f.an, al, u, .utf16).data;
    const text = "    const a = users.where(|u| => u.posts.any(";
    const line = source[0..source.index_of("const a = users").!].count("\n") as u32;
    try #expect(token_kind_at(data, line, text.index_of("any(").! as u32) != null);
    try #expect(f.an.span_text(.{ .unit = 0xffff_ffff, .begin = 0, .end = 4 }) == "");
}

test "LSP：查询链上每个 lambda 的参数悬停都有类型——连表以后可能是空的写 ?T，分组的 g 是组（用户 2026-12-31 看到只有一个光名字）" {
    const source =
        \\const User = struct { id: i64, name: []const u8 };
        \\const Post = struct { id: i64, user_id: i64, title: []const u8 };
        \\const Kind = enum { var_, field, int, bin, group_key, agg };
        \\const Join = struct { var_: u32, kind: enum { inner, left, right }, on: u32 };
        \\const Node = struct { kind: Kind, a: u32 = 0, b: u32 = 0, n: i64 = 0, s: []const u8 = "", func: enum { none, count } = .none, op: enum { eq } = .eq };
        \\const Order = struct { node: u32, desc: bool = false };
        \\const Tree = struct {
        \\    nodes: []const Node, joins: []const Join, wheres: []const u32, orders: []const Order, select: []const u32,
        \\    group: u32 = 0, having: []const u32 = &.{}
        \\};
        \\fn Rows(R: type) type { return struct { pub const Row = R; }; }
        \\fn Group(K: type) type {
        \\    return struct {
        \\        key: K,
        \\        pub fn count(self: *const Self) i64 { _ = self; return 0; }
        \\    };
        \\}
        \\fn Grouped(K: type) type {
        \\    return struct {
        \\        pub const Entity = Group(K);
        \\        pub fn param(self: *const Self, v: $T) i64 { _ = self; return v as i64; }
        \\        pub fn run_query(self: *const Self, tree: Tree, params: []const i64, f: Fn(Group(K)) $R) Rows(R) {
        \\            _ = .{ self, tree, params };
        \\            _ = f;
        \\            return .{};
        \\        }
        \\    };
        \\}
        \\fn Src(E: type) type {
        \\    return struct {
        \\        pub const Entity = E;
        \\        pub fn param(self: *const Self, v: $T) i64 { _ = self; return v as i64; }
        \\        pub fn left(self: Self) Self { return self; }
        \\        pub fn run_query(self: *const Self, tree: Tree, params: []const i64, f: Fn(E) $R) Rows(R) {
        \\            _ = .{ self, tree, params };
        \\            _ = f;
        \\            return .{};
        \\        }
        \\        pub fn group_join(self: *const Self, joins: *const $J, f: $F) Grouped(#return_type(F)) {
        \\            _ = .{ self, joins };
        \\            _ = f;
        \\            return .{};
        \\        }
        \\    };
        \\}
        \\pub fn main() void {
        \\    const users = Src(User){};
        \\    const posts = Src(Post){};
        \\    const a = users.left_join(posts, |u1, p1| => u1.id == p1.user_id)
        \\        .where(|u1, p1| => u1.id == 2)
        \\        .right_join(posts, |u1, p1, q1| => u1.id == q1.user_id)
        \\        .where(|u1, p1, q1| => q1.id == 3)
        \\        .group_by(|u1, p1, q1| => q1.title)
        \\        .order_by(|gg| => gg.key)
        \\        .select(|gg| => .{ .title = gg.key, .n = gg.count() });
        \\    _ = a;
        \\}
    ;
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "query_params", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const cases = [_].{ []const u8, []const u8 }{
        .{ "u1, p1| => u1.id == p1", "u1: User" }, .{ "p1| => u1.id == p1", "p1: Post" }, // ON 里两边都是真的行
        .{ "u1, p1| => u1.id == 2", "u1: User" }, .{ "p1| => u1.id == 2", "p1: ?Post" }, // 左连接的右边可能没配上
        .{ "u1, p1, q1| => u1", "u1: User" }, .{ "p1, q1| => u1", "p1: ?Post" }, .{ "q1| => u1", "q1: Post" },
        .{ "u1, p1, q1| => q1.id", "u1: ?User" }, .{ "p1, q1| => q1.id", "p1: ?Post" }, .{ "q1| => q1.id", "q1: Post" }, // 右连接前面的都可能没配上
        .{ "u1, p1, q1| => q1.title", "u1: ?User" }, .{ "q1.title", "q1: Post" },
        .{ "gg| => gg.key", "gg: Group([]const u8)" },
        .{ "gg.key)", "gg: Group([]const u8)" },
        .{ "key)\n", "field key: []const u8" },
        .{ "gg| => .{ .title", "gg: Group([]const u8)" }, .{ "gg.count()", "gg: Group([]const u8)" }
    };
    for c in cases {
        const said = to_json(a, hover(f.an, a, u, f.pos(u, c.0), .utf16));
        try #expect(said.contains(c.1));
    }
}

test "LSP：comptime 参数用到的地方悬停也带写着的类型；叫 type 的字段照样写出类型" {
    const source =
        \\fn read(T: type, x: T, comptime name: []const u8, comptime times: u32) u32 {
        \\    var n: u32 = 0;
        \\    for f in #fields(T) { if (f.type == u32 and f.name == name) n += #field(x, f.name) * times; }
        \\    return n;
        \\}
        \\pub fn main() void { _ = read(struct { a: u32 }, .{ .a = 1 }, "a", 2); }
    ;
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "comptime_params", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const cases = [_].{ []const u8, []const u8 }{
        .{ "name) n +=", "comptime name: []const u8" },
        .{ "times; }", "comptime times: u32 = 2" },
        .{ "type == u32", "field type: type" }
    };
    for c in cases { try #expect(to_json(a, hover(f.an, a, u, f.pos(u, c.0), .utf16)).contains(c.1)); }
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
    try #expect(out.as_slice() == "first: second: first: second: next: twice: ");
    const sig = signature_help(f.an, a, u, text, f.pos(u, "1, 2);"), .utf8).!;
    try #expect(sig.active_parameter.! == 1);
    try #expect(to_json(a, hover(f.an, a, u, f.pos(u, "swap(5"), .utf8)).contains("换掉里面的"));
}

test "LSP 的查询：参数提示——调一个 Fn 值、函数指针照它的类型给；#内建、不能调的局部变量没有（不按名字找成别处同名的函数）" {
    const files = [_][2][]const u8{
        .{
            "app.bsl",
            "import .other;\n\nfn twice(n: i32) i32 {\n    return n * 2;\n}\n\nfn run(hook: *fn (i32) i32, n: i32) i32 {\n    const f: Fn(i32, []const u8) i32 = |x, s| => x + s.len as i32;\n    const max = 3;\n    return f(2, \"ab\") + hook(n) + #max(1, 2) + max + other.f(1);\n}\n\npub fn main() void {\n    _ = run(twice, 1);\n}\n"
        },
        .{
            "other.bsl",
            "pub fn f(only: i32) i32 {\n    return only;\n}\n\npub fn max(xs: []const i32) i32 {\n    return xs[0];\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "callable", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const text = f.an.text_of(u).bytes;
    // 局部的闭包：名字和它的类型，第二个参数是 []const u8 那一段（不是 other.bsl 里的 f）
    const closure = signature_help(f.an, a, u, text, f.pos(u, "\"ab\") +"), .utf8).!;
    const sig = closure.signatures[0];
    try #expect(sig.label == "f: Fn(i32, []const u8) i32" and closure.active_parameter.! == 1);
    const second = sig.parameters.![1].label.value1;
    try #expect(sig.label[second[0]..second[1]] == "[]const u8" and sig.parameters.!.len == 2);
    // 参数里的函数指针
    const pointer = signature_help(f.an, a, u, text, f.pos(u, "n) + #max"), .utf8).!;
    try #expect(pointer.signatures[0].label == "hook: *fn (i32) i32" and pointer.signatures[0].parameters.!.len == 1);
    // #max(…)：不是 other.bsl 的 max
    try #expect(signature_help(f.an, a, u, text, f.pos(u, "1, 2) + max"), .utf8) == null);
    // 模块的函数照旧
    try #expect(signature_help(f.an, a, u, text, f.pos(u, "1);\n}\n\npub fn main"), .utf8).!.signatures[0].label
        .contains("only: i32"));
}

test "LSP 的大纲：名字后面的一句是写着的签名、类型、字面量的值——写成一行，注释不要；成员在类型下面" {
    const files = [_][2][]const u8{.{
        "app.bsl",
        \\const limit = 3;
        \\const words: []const []const u8 = &.{ "a", "b" };
        \\const Shape = union(enum) { empty, circle: f32 };
        \\const Level = enum(u8) { low = 1, high };
        \\const Named = interface { fn name(self: *const Self) []const u8; };
        \\const Box = struct {
        \\    pub const Side = struct { n: u32 = 0 };
        \\    side: Side = .{}, // 一条边
        \\
        \\    pub fn grow(
        \\        self: *Box, by: u32, // 长多少
        \\        twice: bool = false
        \\    ) !void {
        \\        self.side.n += if (twice) by * 2 else by;
        \\    }
        \\};
        \\pub fn main() void {}
        \\test "一条" {
        \\    var b = Box{};
        \\    try b.grow(1);
        \\}
    }};
    var f = try Fixture.init(testing.allocator(), "outline", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const all = document_symbols(f.an, a, f.unit("app.bsl"), .utf8);
    const Said = struct {
        fn of(al: mem.Allocator, xs: []const protocol.DocumentSymbol) []const u8 {
            var parts = mem.alloc(al, []const u8, xs.len);
            for *o, x in parts, xs {
                const inner = if (x.children) |k| fmt.alloc_print(al, $" [{Said.of(al, k)}]") else "";
                o.* = fmt.alloc_print(al, $"{x.name}{if (x.detail) |d| fmt.alloc_print(al, $" <{d}>") else ""}{inner}");
            }
            return parts.join(al, "; ");
        }
    };
    try #expect(Said.of(a, all[0..5]) == "limit <= 3>; words <[]const []const u8>; Shape [empty; circle <f32>]; " ++
        "Level [low <= 1>; high]; Named [name <(self: *const Self) []const u8>]");
    try #expect(Said.of(a, all[5..]) == "Box [side <Side>; Side [n <u32>]; " ++
        "grow <(self: *Box, by: u32, twice: bool = false) !void>]; main <() void>; test \"一条\"");
    // 调用层次：测试里的调用也算；方法带着在哪个类型里
    const u = f.unit("app.bsl");
    const who = incoming_calls(f.an, a, u, f.pos(u, "grow(\n"), .utf8);
    try #expect(who.len == 1 and who[0].from.name == "test \"一条\"" and who[0].from_ranges.len == 1);
    try #expect(prepare_calls(f.an, a, u, f.pos(u, "grow(1)"), .utf8)[0].detail.!.ends_with("Box"));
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

test "LSP 的查询：标了 @deprecated 的——大纲里带划掉的标记，悬停先说弃用了、改用什么；用到的地方一键换成说明里点名的那个" {
    const files = [_][2][]const u8{
        .{
            "app.bsl",
            "const Box = struct {\n    // 原来的宽\n    @deprecated(\"use width\") w: u32 = 0,\n    width: u32 = 0\n};\n@deprecated fn old() u32 { return 1; }\n\npub fn main() void {\n    const b = Box{};\n    _ = b.w + old();\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "outdated", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    const all = document_symbols(f.an, a, u, .utf8);
    try #expect(all[0].tags == null and all[0].children.![0].tags.!.contains(.deprecated));
    try #expect(all[0].children.![1].tags == null and all[1].tags.!.contains(.deprecated));
    const field = to_json(a, hover(f.an, a, u, f.pos(u, "w + old"), .utf16));
    try #expect(field.contains("**Deprecated**: use width") and field.contains("原来的宽"));
    try #expect(to_json(a, hover(f.an, a, u, f.pos(u, "old();"), .utf16)).contains("**Deprecated**"));
    try #expect(!to_json(a, hover(f.an, a, u, f.pos(u, "width: u32"), .utf16)).contains("Deprecated"));
    const at = f.pos(u, "w + old");
    try #expect(to_json(a, code_actions(f.an, a, u, at, at + 1, .utf16)).contains("change to 'width'"));
}

test "LSP 的查询：类型提示——初值上看得出类型的不提（T{ … }、as、T.make(…)、文本和 bool）；只有一个参数、名字一个字母的不提参数名" {
    const files = [_][2][]const u8{
        .{
            "app.bsl",
            "const Size = struct {\n    w: f32,\n\n    fn unit() Size {\n        return .{ .w = 1 };\n    }\n    fn wide(self: Size) f32 {\n        return self.w;\n    }\n};\n\nfn neg(x: f32) f32 {\n    return -x;\n}\nfn twice(value: f32) f32 {\n    return value * 2;\n}\n\npub fn main() void {\n    const a = Size{ .w = 2 };\n    const b = Size.unit();\n    const c = 3 as usize;\n    const d = \"text\";\n    const e = true;\n    const f = a.wide();\n    const g = neg(twice(f));\n    _ = b;\n    _ = c;\n    _ = d;\n    _ = e;\n    _ = g;\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "queries-hints", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const hints = inlay_hints(f.an, a, u, 0, f.an.text_of(u).bytes.len as u32, .utf8);
    var types_n: usize = 0;
    var params: usize = 0;
    for h in hints {
        const s = h.label.inlay_hint_label_part_array[0].value;
        if (h.kind.! == .type_) {
            types_n += 1;
            try #expect(s == ": f32" and (h.position.line == 24 or h.position.line == 25)); // 只有 f、g
        } else {
            params += 1;
            try #expect(s == "value:"); // neg(x) 不提，twice(value) 提
        }
    }
    try #expect(types_n == 2 and params == 1);
}

test "LSP 的查询：解构的简写 const .{ .x } = p 是字段、也是新变量：找引用两样都给，颜色照变量" {
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" },
        .{
            "app.bsl",
            "const P = struct { x: i32, y: i32 };\nfn at() P { return .{ .x = 1, .y = 2 }; }\npub fn main() void {\n    const .{ .x, .y = b } = at();\n    _ = x + b;\n    _ = x + at().x;\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "pattern_short", files[0..], "app.bsl");
    defer f.deinit();
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    // 在简写上：字段的声明、字面量、这里、at().x，加上变量的两处用处
    try #expect(references(f.an, a, u, f.pos(u, "x, .y = b"), true, .utf16).len == 6);
    try #expect(references(f.an, a, u, f.pos(u, "x + b"), true, .utf16).len == 3); // 在变量上：只有变量的
    try #expect(highlights(f.an, a, u, f.pos(u, "x, .y = b"), .utf16).len == 6);
    const toks = semantic_tokens(f.an, a, u, .utf16);
    try #expect(token_kind_at(toks.data, 3, 14) == t_variable and token_kind_at(toks.data, 4, 8) == t_variable);
    try #expect(token_kind_at(toks.data, 3, 18) == t_property);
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

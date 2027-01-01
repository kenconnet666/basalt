//*
写法上的警告：模块查完以后的——没用到的 import（S102）、没人用的私有声明（S126）、文档注释的标签（S108）、删掉的写法（S115），
只看写法、不等类型。检查声明的使用时另报 @deprecated（S105）。
*//

import std.core.collections.{List, HashMap, RawList, Set};
import std.core.text.{LineIndex};
import std.core.fmt;
import std.core.text.ascii;
import basalt.syntax.ast;
import basalt.syntax.doc;
import basalt.syntax.lexer.{find_word};

pub fn finish_module(c: *Checker) void {
    // 外部包的警告最后都丢掉：没用的 import、文档注释不查（每个模块各要遍历一遍语法树、建一遍行号表，
    // 打印 hi 的小程序里 std 的几十个模块每次白算几毫秒）；删掉的写法报的是错误（S115），照查
    if (!c.external()) {
        warn_imports(c);
        warn_private(c);
        warn_docs(c);
    }
    removed_forms(c);
}

fn text_of(c: *Checker, s: Span) []const u8 {
    const t = c.src().text;
    return t[#min(s.begin as usize, t.len)..#min(s.end as usize, t.len)];
}

// 语法上坏掉的那几句里写着 name：那里没有语法树，认得出是个词就当用了（打到一半时 import 不闪“没用到”）
fn in_broken_text(c: *const Checker, name: []const u8) bool {
    const src = c.src();
    for b in src.module.broken { if (find_word(src.text[b.begin..b.end], name, 0) != null) return true; }
    return false;
}

// 没用到的 import（S102）：这个模块有错时不报（出错的地方用到的没记上）。没展开的泛型模板、没调过的 fn、
// 编译期剪掉的分支没查过，里面用到的 import 没记上 used；局部变量不能和本模块的声明同名（S003），
// 所以写法里出现了这个名字就是用了这个 import
pub fn warn_imports(c: *Checker) void {
    const w = c.w;
    for d in w.diags.items {
        if (d.severity == .error_ and d.span.unit == c.unit) return;
    }
    var named: Set([]const u8) = .{};
    const attrs: Fn([]const ast.Attr) void = |xs| => { // 属性的名字不是名字节点：@SqlFn、@query.SqlFn（写在没用到的泛型函数上时没人查过它）
        for x in xs { named.put(c.al(), x.name[0 .. x.name.index_of_byte('.') ?? x.name.len]); }
    };
    for d in c.src().module.decls {
        if (d.data == .import_decl) continue;
        ast.visit(c.al(), d, |n| => {
            switch (n.data) {
                .ident => |x| _ = named.put(c.al(), x),
                .fn_decl => |f| attrs(f.attrs),
                .var_decl => |v| attrs(v.attrs),
                .container_type => |t| {
                    for f in t.fields { attrs(f.attrs); }
                },
                else => {},
            }
        });
    }
    for *s in c.symbols.items {
        if (!s.is_import or s.used) continue;
        if (s.unit == no_unit and s.kind != .builtin_module) { // 没找到的模块（报过了）：用没用到说不准，别把名字删了
            s.used = true;
            continue;
        }
        const imp = s.decl.!.data.import_decl;
        const name = if (imp.items.len == 0) bound_name(imp) else s.name; // 列表里的：起了别名的是别名
        s.used = named.contains(name) or in_broken_text(c, name) or w.allowed("S102", s.span);
    }
    // 同一条 import 里没用到的有几个（都没用到时改法删整条）
    var unused_items: HashMap(*ast.Node, usize) = .{};
    for s in c.symbols.items {
        if (!s.is_import or s.used) continue;
        const k = s.decl.!;
        unused_items.get_or_put(c.al(), k, 0).* += 1;
    }
    for s in c.symbols.items {
        if (!s.is_import or s.used) continue;
        const it = import_item(s.decl.!.data.import_decl, s.span);
        const said = if (it != null and it.alias.len != 0) s.name else text_of(c, s.span); // 起了别名的说别名
        c.warn("S102", s.span, fmt.alloc_print(c.al(), $"'{said}' is imported but never used"));
        remove_import(c, s.decl.!, s.span, unused_items.get(s.decl.!) ?? 1);
    }
    for g in c.globs.items {
        if (g.used or g.decl.is_pub) continue; // pub import .x.* 是转出给别人用的，不报
        const at = c.at(g.decl.path_span);
        c.warn("S102", at, fmt.alloc_print(c.al(), $"nothing from '{text_of(c, at)}' is used"));
        if (glob_node(c, g.decl)) |node| c.fix("remove the unused import", c.whole_lines(c.at(node.span)), "");
    }
    unused_items.deinit(c.al());
    named.deinit(c.al());
}

// 删掉没用到的 import 的改法：一条 import 里只有它、或者都没用到时删整条；后面还有用到的名字时删这个名字到下一个名字的开头；
// 结尾一串都没用到时由这串的第一个删一整段（从前面最后一个用到的名字的结尾起），各个改法才不重叠
// 一个名字：头一个提到它的声明、是不是不止一个声明提到
const Mention = struct { first: *ast.Node, more: bool = false };

// 没写 pub 的函数、常量、变量只有这个文件看得见：一处都没用到就是没用的（S126）。照写法数名字（模板、没调过的函数没查过体），
// 自己的体里提到自己（递归）不算；汇编里按名字调的（写在字符串里）算用了；导出的、放进指定段的是给别处找的。有错时不报（同上）
pub fn warn_private(c: *Checker) void {
    for d in c.w.diags.items {
        if (d.severity == .error_ and d.span.unit == c.unit) return;
    }
    var by: HashMap([]const u8, Mention) = .{};
    var texts: RawList([]const u8) = .{};
    for d in c.src().module.decls {
        if (d.data == .import_decl) continue;
        const mention = |name: []const u8| => {
            const x = by.get_or_put(c.al(), name, .{ .first = d });
            if (x.first != d) x.more = true;
        };
        const attrs = |xs: []const ast.Attr| => {
            for x in xs { mention(x.name[0 .. x.name.index_of_byte('.') ?? x.name.len]); }
        };
        ast.visit(c.al(), d, |n| => {
            switch (n.data) {
                .ident, .enum_lit => |x| mention(x), // .{ .x } 是 .x = x 的简写
                .string_lit => |x| texts.push(c.al(), x),
                .fn_decl => |f| attrs(f.attrs),
                .var_decl => |v| attrs(v.attrs),
                .container_type => |t| { for f in t.fields { attrs(f.attrs); } },
                else => {},
            }
        });
    }
    for d in c.src().module.decls {
        const .{ name, at, kept } = switch (d.data) {
            .fn_decl => |f| .{ f.name, f.name_span, f.is_pub or f.is_export or found_elsewhere(f.attrs) },
            .var_decl => |v| .{ v.name, v.name_span, v.is_pub or v.pattern != null or found_elsewhere(v.attrs) },
            else => continue,
        };
        if (kept or name.len == 0 or name[0] == '_' or name == "main" or is_operator_name(name)) continue; // 运算符按符号用
        if (by.get(name)) |x| if (x.more or x.first != d) continue;
        if (in_broken_text(c, name)) continue;
        var spoken = false;
        for t in texts.items { spoken = spoken or t.contains(name); }
        if (spoken) continue;
        c.warn(
            "S126", c.at(at),
            fmt.alloc_print(
                c.al(),
                $"nothing uses '{name}', and only this file can see it: delete it, or write 'pub' if other files should"
            )
        );
        c.guess("delete it", with_comments(c, c.at(d.span)), "");
    }
}

// 一个声明占的整行，连着行尾的、上面紧挨着的说明（// 开头的几行；分节的横线、文件头的 //* 不算）和后面的一个空行
fn with_comments(c: *const Checker, d: Span) Span {
    const t = c.src().text;
    var end = d.end as usize;
    const rest = t[end .. end + (t[end..].index_of("\n") ?? t.len - end)];
    if (rest.trim().starts_with("//")) end += rest.len;
    const s = c.whole_lines(.{ .unit = d.unit, .begin = d.begin, .end = end as u32 });
    var from = s.begin as usize;
    while (from > 0) {
        const start = if (t[0 .. from - 1].last_index_of("\n")) |i| i + 1 else 0;
        const line = t[start..from].trim();
        if (!line.starts_with("//") or line.starts_with("// ---") or line.starts_with("//*")) break;
        from = start;
    }
    var to = s.end as usize;
    if (to < t.len and t[to] == '\n' and (from == 0 or t[0..from].ends_with("\n\n"))) to += 1;
    return .{ .unit = s.unit, .begin = from as u32, .end = to as u32 };
}

// 别处按名字、按段找得到的：导出、中断、着色器的入口、放进指定的段
fn found_elsewhere(attrs: []const ast.Attr) bool {
    for a in attrs {
        if (a.name in .{ "export", "interrupt", "section", "kernel", "vertex", "fragment" }) return true;
    }
    return false;
}

fn remove_import(c: *Checker, node: *ast.Node, item: Span, unused: usize) void {
    const imp = node.data.import_decl;
    if (imp.items.len <= 1 or unused == imp.items.len) {
        c.fix("remove the unused import", c.whole_lines(c.at(node.span)), "");
        return;
    }
    var k: usize = 0;
    while (k < imp.items.len and imp.items[k].span.begin != item.begin) k += 1;
    if (k == imp.items.len) return;
    var last_used: usize = imp.items.len;
    for it, i in imp.items, [0..) {
        if (!import_unused(c, it.span.begin)) last_used = i;
    }
    if (last_used == imp.items.len) return;
    if (k < last_used) {
        c.fix(
            "remove the unused name",
            .{ .unit = item.unit, .begin = item.begin, .end = imp.items[k + 1].span.begin },
            ""
        );
    } else if (k == last_used + 1) {
        c.fix(
            "remove the unused name",
            .{
                .unit = item.unit,
                .begin = imp.items[last_used].end(),
                .end = imp.items[imp.items.len - 1].end()
            },
            ""
        );
    }
}

// 从 begin 起的那个导入的名字没用到
fn import_unused(c: *Checker, begin: u32) bool {
    for s in c.symbols.items {
        if (s.is_import and s.span.begin == begin) return !s.used;
    }
    return false;
}

// import .x.* 的那条声明（Glob 只记了 ast.Import）
fn glob_node(c: *Checker, imp: *ast.Import) ?*ast.Node {
    for d in c.src().module.decls {
        if (d.data == .import_decl and d.data.import_decl == imp) return d;
    }
    return null;
}

// 文档注释的标签（S108，syntax.md 第 1.2 节）：@param 要是真有的参数、不重复；什么都不返回的不写 @return；
// @error 要是函数推得出的错误种类里有的（推不出的不查）；只有函数收 @param / @return / @error
// （类型构造器的类型参数也收 @param）；拼错了的标签报出来
fn warn_docs(c: *Checker) void {
    var lines = LineIndex.init(c.al(), c.src().text);
    for d in c.src().module.decls { walk_docs(c, &lines, d); }
}

fn walk_docs(c: *Checker, lines: *const LineIndex, n: *ast.Node) void {
    switch (n.data) {
        .fn_decl => |f| check_doc(c, lines, n.span.begin, f.params, f, f.ret),
        .var_decl => |v| {
            check_doc(c, lines, n.span.begin, v.params, null, null);
            const val = v.value ?? return;
            switch (val.data) {
                .container_type => |ct| {
                    for fd in ct.fields { check_doc(c, lines, fd.span.begin, &.{}, null, null); }
                    for d in ct.decls { walk_docs(c, lines, d); }
                },
                .interface_type => |it| {
                    for m in it.methods { walk_docs(c, lines, m); }
                    for fd in it.assoc { check_doc(c, lines, fd.span.begin, &.{}, null, null); }
                },
                else => {},
            }
        },
        else => {},
    }
}

fn check_doc(
    c: *Checker, lines: *const LineIndex, begin: u32, params: []ast.Param, decl: ?*ast.FnDecl, ret: ?*ast.Node
) void {
    const d = doc.doc_before(c.al(), lines, begin) ?? return;
    const is_fn = decl != null;
    var seen = List([]const u8).init(c.al());
    for t in d.tags {
        const at = c.at(t.span);
        if (t.tag == "deprecated") {
            c.warn(
                "S108", at,
                "write the attribute '@deprecated(\"…\")' in front of the declaration instead of a '@deprecated' doc tag (then users get warned)"
            );
        } else if (t.tag == "param") {
            var known = false;
            for p in params { known = known or p.name == t.name; }
            if (!is_fn and params.len == 0) {
                c.warn("S108", at, "only functions and type constructors take '@param'");
            } else if (t.name.len == 0) {
                c.warn("S108", at, "'@param' needs the parameter's name: '@param name what it is'");
            } else if (!known) {
                c.warn("S108", at, fmt.alloc_print(c.al(), $"'@param {t.name}': there's no parameter '{t.name}'"));
            } else if (seen.items.contains(t.name)) {
                c.warn("S108", at, fmt.alloc_print(c.al(), $"parameter '{t.name}' is documented twice"));
            } else {
                seen.push(t.name);
            }
        } else if (t.tag == "return") {
            const nothing = ret != null
                and ret.data == .ident
                and (ret.data.ident == "void" or ret.data.ident == "noreturn");
            if (!is_fn) {
                c.warn("S108", at, "only functions take '@return'");
            } else if (nothing) {
                c.warn("S108", at, "'@return' on a function that returns nothing");
            }
        } else if (t.tag == "error") {
            if (!is_fn) {
                c.warn("S108", at, "only functions take '@error'");
            } else if (t.name.len != 0 and !may_return(c, decl, t.name)) {
                c.warn("S108", at, fmt.alloc_print(c.al(), $"'error.{t.name}' can't come out of this function"));
            }
        } else if (t.tag != "example" and t.tag != "see") { // 解析时只留下了像拼错了的
            c.warn(
                "S108", at,
                fmt.alloc_print(c.al(), $"unknown doc tag '@{t.tag}': did you mean '@{doc.suggest_doc_tag(t.tag)}'?")
            );
        }
    }
    seen.deinit();
}

// 函数（泛型的每个实例）推得出的错误种类里有没有 name；推不出、没有实例的算有
fn may_return(c: *Checker, decl: *ast.FnDecl, name: []const u8) bool {
    var known = false;
    for f in c.w.functions.items {
        if (f.decl != decl) continue;
        const kinds = kinds_of(c.w, f) ?? return true;
        if (kinds.contains(name)) return true;
        known = true;
    }
    return !known;
}

// 删掉的旧写法（syntax.md 第 24 节的弃用流程：报过一批 S114、全仓库改完以后删，S115）：普通文件里的 import x.*、comptime T: type
fn removed_forms(c: *Checker) void {
    const u = c.src();
    for d in u.module.decls {
        if (d.data != .import_decl) continue;
        const imp = d.data.import_decl;
        if (imp.glob and !(u.is_index and imp.is_pub)) {
            c.err(
                "S115", c.at(imp.path_span),
                "'import x.*' was removed outside a folder's index.bsl (it hid where names come from): name them, 'import x.{a, b}'; index.bsl still re-exports with 'pub import x.*'"
            );
        }
    }
    for d in u.module.decls { ast.visit(c.al(), d, |n| => old_type_params(c, n)); }
}

// fn List(comptime T: type)：类型参数前面不写 comptime
fn old_type_params(c: *Checker, n: *ast.Node) void {
    const params = switch (n.data) {
        .fn_decl => |f| f.params,
        .var_decl => |v| v.params,
        else => return,
    };
    for p in params {
        if (!p.is_comptime or !is_type_kw(p.ty)) continue;
        const kw = word_before(c, p.span, "comptime");
        c.err(
            "S115", c.at(kw ?? p.span),
            fmt.alloc_print(
                c.al(),
                $"'comptime' on a type parameter was removed (a type is always known when compiling): write '{p.name}: type'"
            )
        );
        if (kw != null) c.fix("drop 'comptime'", c.at(.{ .begin = kw.begin, .end = p.span.begin }), "");
    }
}

// s 前面紧挨着（隔着空白）的 word：给出它的位置，不是给 null
fn word_before(c: *Checker, s: ast.Span, word: []const u8) ?ast.Span {
    const t = c.src().text;
    var i = #min(s.begin as usize, t.len);
    while (i > 0 and (t[i - 1] == ' ' or t[i - 1] == '\t' or t[i - 1] == '\n' or t[i - 1] == '\r')) i -= 1;
    if (i < word.len or t[i - word.len .. i] != word) return null;
    return .{ .begin = (i - word.len) as u32, .end = i as u32 };
}

// 属性 deprecated（写不写说明都算）：不是的给 null
pub fn deprecated_in(attrs: []ast.Attr) ?[]const u8 {
    for a in attrs {
        if (a.name != "deprecated") continue;
        if (a.args.len == 1 and a.args[0].data == .string_lit) return a.args[0].data.string_lit;
        return "";
    }
    return null;
}

// 声明（函数、全局变量、类型）上的 @deprecated
pub fn decl_deprecated(n: ?*ast.Node) ?[]const u8 {
    const d = n ?? return null;
    return switch (d.data) {
        .fn_decl => |f| deprecated_in(f.attrs),
        .var_decl => |v| deprecated_in(v.attrs),
        else => null,
    };
}

// 用到了 @deprecated 的声明：警告 S105。home 是声明它的文件：说明里写着 use X、改用 X，那里又真有个 X 的，带一键换过去的改法
pub fn deprecated_use(c: *Checker, why: ?[]const u8, name: []const u8, at: Span, home: u32) void {
    const w = why ?? return;
    // 一个名字常先看一眼再用，同一处只说一次
    if (c.w.diags.items.any(|d| => d.code == "S105" and d.span == at)) return;
    const tail = if (w.len == 0) "" else fmt.alloc_print(c.al(), $": {w}");
    c.warn("S105", at, fmt.alloc_print(c.al(), $"'{name}' is deprecated{tail}"));
    const new = replacement(w) ?? return;
    if (new == name or home >= c.w.prog.units.items.len or !declares(c.w.prog.units.items[home].text, new)) return;
    if (!c.span_text(at).ends_with(name)) return;
    const title = fmt.alloc_print(c.al(), $"change to '{new}'");
    c.guess(title, .{ .unit = at.unit, .begin = at.end - name.len as u32, .end = at.end }, new);
}

// "use make_it"、"改用 New（……）" 里的那个名字；没有是 null
fn replacement(why: []const u8) ?[]const u8 {
    for lead in [_][]const u8{ "use ", "Use ", "改用 ", "换成 ", "用 " } {
        const rest = why.strip_prefix(lead) ?? continue;
        const from = rest.trim_start("'`\"");
        var n: usize = 0;
        while (n < from.len and ascii.is_ident(from[n])) n += 1;
        return if (n == 0) null else from[0..n];
    }
    return null;
}

// 这份源码里声明了 x 吗：函数、常量、变量，字段、枚举成员（只看写法）
fn declares(text: []const u8, x: []const u8) bool {
    var from: usize = 0;
    while (find_word(text, x, from)) |i| {
        from = i + x.len;
        const before = text[0..i].trim_end();
        const after = text[from..].trim_start();
        if (before.ends_with("fn") or before.ends_with("const") or before.ends_with("var")) return true;
        const starts = before.ends_with(",") or before.ends_with("{") or before.ends_with(")") or before.ends_with(";");
        if (starts and after.len != 0 and after[0] in .{ ':', ',', '}', '=' }) return true;
    }
    return false;
}

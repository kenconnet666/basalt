//*
写法上的警告：模块查完以后的（同 C++ 的 Checker::finish）——没用到的 import（S102）、文档注释的标签（S108）、删掉的写法（S115），
只看写法、不等类型；查的时候报的——正写法以外的写法（S114）、用到了 @deprecated 的（S105）。
*//

import std.core.collections.{List, Set, HashMap};
import std.core.text.{LineIndex};
import std.core.fmt;
import ..syntax.ast;
import ..syntax.doc;

pub fn finish_module(c: *Checker) void {
    // 外部包的警告最后都丢掉：没用的 import、文档注释不查（每个模块各要遍历一遍语法树、建一遍行号表，
    // 打印 hi 的小程序里 std 的几十个模块每次白算几毫秒）；删掉的写法报的是错误（S115），照查
    if (!c.external()) {
        warn_imports(c);
        warn_docs(c);
    }
    removed_forms(c);
}

fn text_of(c: *Checker, s: Span) []const u8 {
    const t = c.src().text;
    return t[#min(s.begin as usize, t.len)..#min(s.end as usize, t.len)];
}

// 没用到的 import（S102）：这个模块有错时不报（出错的地方用到的没记上）。没展开的泛型模板、没调过的 inline fn、
// 编译期剪掉的分支没查过，里面用到的 import 没记上 used；局部变量不能和本模块的声明同名（S003），
// 所以写法里出现了这个名字就是用了这个 import
fn warn_imports(c: *Checker) void {
    const w = c.w;
    for (w.diags.items) |d| {
        if (d.severity == .error_ and d.span.unit == c.unit) return;
    }
    var named: Set([]const u8) = .{};
    defer named.deinit(c.al());
    var nodes: List(*ast.Node) = .{};
    defer nodes.deinit(c.al());
    for (c.src().module.decls) |d| {
        if (d.data != .import_decl) ast.walk(c.al(), d, &nodes).!;
    }
    for (nodes.items) |n| {
        if (n.data == .ident) _ = named.put(c.al(), n.data.ident).!;
    }
    for (c.symbols.items) |*s| {
        if (!s.is_import or s.used) continue;
        const imp = s.decl.?.data.import_decl;
        const name = if (imp.items.len == 0) bound_name(imp) else text_of(c, s.span);
        s.used = named.contains(name) or w.allowed("S102", s.span);
    }
    // 同一条 import 里没用到的有几个（都没用到时改法删整条）
    var unused_items: HashMap(*ast.Node, usize) = .{};
    defer unused_items.deinit(c.al());
    for (c.symbols.items) |s| {
        if (!s.is_import or s.used) continue;
        const k = s.decl.?;
        unused_items.put(c.al(), k, (unused_items.get(k) orelse 0) + 1).!;
    }
    for (c.symbols.items) |s| {
        if (!s.is_import or s.used) continue;
        c.warn("S102", s.span, fmt.alloc_print(c.al(), $"'{text_of(c, s.span)}' is imported but never used").!);
        remove_import(c, s.decl.?, s.span, unused_items.get(s.decl.?) orelse 1);
    }
    for (c.globs.items) |g| {
        if (g.used or g.decl.is_pub) continue; // pub import .x.* 是转出给别人用的，不报
        const at = c.at(g.decl.path_span);
        c.warn("S102", at, fmt.alloc_print(c.al(), $"nothing from '{text_of(c, at)}' is used").!);
        if (glob_node(c, g.decl)) |node| c.fix("remove the unused import", c.whole_lines(c.at(node.span)), "");
    }
}

// 删掉没用到的 import 的改法：一条 import 里只有它、或者都没用到时删整条；不然删这个名字和它前后的逗号
fn remove_import(c: *Checker, node: *ast.Node, item: Span, unused: usize) void {
    const imp = node.data.import_decl;
    if (imp.items.len <= 1 or unused == imp.items.len) {
        c.fix("remove the unused import", c.whole_lines(c.at(node.span)), "");
        return;
    }
    var k: usize = 0;
    while (k < imp.items.len and imp.items[k].span.begin != item.begin) k += 1;
    if (k == imp.items.len) return;
    if (k + 1 < imp.items.len) {
        c.fix("remove the unused name", .{ .unit = item.unit, .begin = item.begin, .end = imp.items[k + 1].span.begin }, "");
    } else {
        c.fix("remove the unused name", .{ .unit = item.unit, .begin = imp.items[k - 1].span.end, .end = item.end }, "");
    }
}

// import .x.* 的那条声明（Glob 只记了 ast.Import）
fn glob_node(c: *Checker, imp: *ast.Import) ?*ast.Node {
    for (c.src().module.decls) |d| {
        if (d.data == .import_decl and d.data.import_decl == imp) return d;
    }
    return null;
}

// 文档注释的标签（S108，syntax.md 第 1.2 节）：@param 要是真有的参数、不重复；什么都不返回的不写 @return；
// 错误集写明了的（error{ … } 或者本模块里这样的常量）@error 要在里面；只有函数收 @param / @return / @error
// （类型构造器的类型参数也收 @param）；拼错了的标签报出来
fn warn_docs(c: *Checker) void {
    var lines = LineIndex.init(c.al(), c.src().text).!;
    for (c.src().module.decls) |d| walk_docs(c, &lines, d);
}

fn walk_docs(c: *Checker, lines: *const LineIndex, n: *ast.Node) void {
    switch (n.data) {
        .fn_decl => |f| check_doc(c, lines, n.span.begin, f.params, true, f.ret),
        .var_decl => |v| {
            check_doc(c, lines, n.span.begin, v.params, false, null);
            const val = v.value orelse return;
            switch (val.data) {
                .container_type => |ct| {
                    for (ct.fields) |fd| check_doc(c, lines, fd.span.begin, &.{}, false, null);
                    for (ct.decls) |d| walk_docs(c, lines, d);
                },
                .interface_type => |it| {
                    for (it.methods) |m| walk_docs(c, lines, m);
                    for (it.assoc) |fd| check_doc(c, lines, fd.span.begin, &.{}, false, null);
                },
                else => {},
            }
        },
        else => {},
    }
}

fn check_doc(c: *Checker, lines: *const LineIndex, begin: u32, params: []ast.Param, is_fn: bool, ret: ?*ast.Node) void {
    const d = doc.doc_before(c.al(), lines, begin) orelse return;
    var seen: List([]const u8) = .{};
    defer seen.deinit(c.al());
    for (d.tags) |t| {
        const at = c.at(t.span);
        if (t.tag == "deprecated") {
            c.warn("S108", at, "write the attribute '@deprecated(\"…\")' in front of the declaration instead of a '@deprecated' doc tag (then users get warned)");
        } else if (t.tag == "param") {
            var known = false;
            for (params) |p| known = known or p.name == t.name;
            if (!is_fn and params.len == 0) {
                c.warn("S108", at, "only functions and type constructors take '@param'");
            } else if (t.name.len == 0) {
                c.warn("S108", at, "'@param' needs the parameter's name: '@param name what it is'");
            } else if (!known) {
                c.warn("S108", at, fmt.alloc_print(c.al(), $"'@param {t.name}': there's no parameter '{t.name}'").!);
            } else if (seen.items.contains(t.name)) {
                c.warn("S108", at, fmt.alloc_print(c.al(), $"parameter '{t.name}' is documented twice").!);
            } else {
                seen.push(c.al(), t.name).!;
            }
        } else if (t.tag == "return") {
            const nothing = ret != null and ret.?.data == .ident and (ret.?.data.ident == "void" or ret.?.data.ident == "noreturn");
            if (!is_fn) {
                c.warn("S108", at, "only functions take '@return'");
            } else if (nothing) {
                c.warn("S108", at, "'@return' on a function that returns nothing");
            }
        } else if (t.tag == "error") {
            if (!is_fn) {
                c.warn("S108", at, "only functions take '@error'");
            } else if (error_names(c, ret)) |names| {
                var hit = false;
                for (names) |x| hit = hit or x.name == t.name;
                if (!hit) c.warn("S108", at, fmt.alloc_print(c.al(), $"'error.{t.name}' isn't in the function's error set").!);
            }
        } else if (t.tag != "example" and t.tag != "see") { // 解析时只留下了像拼错了的
            c.warn("S108", at, fmt.alloc_print(c.al(), $"unknown doc tag '@{t.tag}': did you mean '@{doc.suggest_doc_tag(t.tag)}'?").!);
        }
    }
}

// 写明了的错误集的名字；推断的（!T）、拼起来的、别的模块的给 null（不查）
fn error_names(c: *Checker, ret: ?*ast.Node) ?[]ast.NameSpan {
    const r = ret orelse return null;
    if (r.data != .error_union_type) return null;
    var set = r.data.error_union_type.set orelse return null;
    if (set.data == .ident) {
        const name = set.data.ident;
        var found: ?*ast.Node = null;
        for (c.src().module.decls) |d| {
            if (d.data == .var_decl and d.data.var_decl.name == name) found = d.data.var_decl.value;
        }
        set = found orelse return null;
    }
    return if (set.data == .error_set_type) set.data.error_set_type else null;
}

// 删掉的旧写法（syntax.md 第 24 节的弃用流程：报过一批 S114、全仓库改完以后删，S115）：普通文件里的 import x.*、comptime T: type
fn removed_forms(c: *Checker) void {
    const u = c.src();
    for (u.module.decls) |d| {
        if (d.data != .import_decl) continue;
        const imp = d.data.import_decl;
        if (imp.glob and !(u.is_index and imp.is_pub)) {
            c.err("S115", c.at(imp.path_span), "'import x.*' was removed outside a folder's index.bsl (it hid where names come from): name them, 'import x.{a, b}'; index.bsl still re-exports with 'pub import x.*'");
        }
    }
    var nodes: List(*ast.Node) = .{};
    defer nodes.deinit(c.al());
    for (u.module.decls) |d| ast.walk(c.al(), d, &nodes).!;
    for (nodes.items) |n| {
        const params = switch (n.data) {
            .fn_decl => |f| f.params,
            .var_decl => |v| v.params,
            else => continue,
        };
        for (params) |p| {
            if (!p.is_comptime or !is_type_kw(p.ty)) continue;
            const kw = word_before(c, p.span, "comptime");
            c.err("S115", c.at(kw orelse p.span), fmt.alloc_print(c.al(), $"'comptime' on a type parameter was removed (a type is always known when compiling): write '{p.name}: type'").!);
            if (kw) |k| c.fix("drop 'comptime'", c.at(.{ .begin = k.begin, .end = p.span.begin }), "");
        }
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

// ---------------------------------------------------------------- 查的时候报的：S114、S105

// 风格警告 S114：贴进来的 inline fn 的体里不报（只看写法，它自己查的时候报过了）
pub fn style(b: *Body, at: ast.Span, msg: []const u8) void {
    if (b.paste != null) return;
    b.x.c.warn("S114", b.at(at), msg);
}

// 风格警告的改法（贴进来的 inline fn 里没报的不加）
pub fn style_fix(b: *Body, title: []const u8, at: ast.Span, text: []const u8) void {
    if (b.paste != null) return;
    b.x.c.fix(title, b.at(at), text);
}

// var x: T = T{ … }：类型写了两遍，写成 .{ … }
pub fn same_type_twice(c: *Checker, v: *ast.VarDecl) void {
    const val = v.value orelse return;
    const tn = v.ty orelse return;
    if (val.data != .typed_init) return;
    const ti = val.data.typed_init;
    if (text_of(c, c.at(ti.ty.span)) != text_of(c, c.at(tn.span))) return;
    c.warn("S114", c.at(ti.ty.span), "the type is already written on the left: write '.{ … }'");
    c.fix("write '.{ … }'", c.at(ti.ty.span), ".");
}

// .x = x：写成 .x（同名字段的简写）
pub fn same_name_field(b: *Body, it: ast.InitItem) void {
    const v = it.value;
    if (it.name.len == 0 or it.spread or v.data != .ident or v.data.ident != it.name or v.span.begin == it.name_span.begin) return;
    style(b, .{ .begin = it.name_span.begin, .end = v.span.end }, fmt.alloc_print(b.al(), $"'.{it.name} = {it.name}' is written '.{it.name}'").!);
    style_fix(b, fmt.alloc_print(b.al(), $"write '.{it.name}'").!, .{ .begin = it.name_span.end, .end = v.span.end }, "");
}

// x catch oom()（自己写的 noreturn、不带参数）：写成 x.!
pub fn catch_noreturn_style(b: *Body, c: ast.Catch) void {
    if (c.capture != null or c.rhs.data != .call) return;
    const call = c.rhs.data.call;
    if (call.args.len != 0 or call.trailing != null or call.callee.data != .ident) return;
    const name = call.callee.data.ident;
    if (b.find_local(name) != null or type_fn_named(b.x, name)) return; // 类型自己的函数：不去模块里找
    const s = lookup(b.x.c, name, b.at(call.callee.span)) orelse return;
    if (s.kind != .fn_ or s.generic) return;
    resolve(b.x.c, s);
    const f = s.func orelse return;
    const sig = f.ty orelse return;
    if (sig.data.function.ret.data != .noreturn) return;
    style(b, .{ .begin = c.op_span.begin, .end = c.rhs.span.end }, "stop on an error with 'x.!': it also prints where the error came from");
    const postfix = switch (c.lhs.data) {
        .call, .ident, .field, .index, .unwrap, .deref => true,
        else => false,
    };
    if (postfix) style_fix(b, "write '.!'", .{ .begin = c.lhs.span.end, .end = c.rhs.span.end }, ".!");
}

// xs[xs.len - 1]、xs[a..xs.len - 2]：写成倒数下标 xs[^1]、xs[a..^2]（第十五批加的写法；2026-12-13 盘点时加成正写法，basalt fix 一键改）。
// 两边的 xs 要写得一样、只是名字和字段（不带调用：算两遍和算一遍不一样）
pub fn from_end_style(b: *Body, base: *ast.Node, idx: *ast.Node) void {
    if (idx.data != .binary) return;
    const bin = idx.data.binary;
    if (bin.op != .minus or bin.rhs.data != .int_lit or bin.lhs.data != .field) return;
    const f = bin.lhs.data.field;
    if (f.name != "len" or f.opt or !plain_path(base)) return;
    const k = bin.rhs.data.int_lit;
    if (k == "0") return;
    const c = b.x.c;
    if (text_of(c, b.at(f.base.span)) != text_of(c, b.at(base.span))) return;
    style(b, idx.span, fmt.alloc_print(b.al(), $"counting from the end is written '^{k}'").!);
    style_fix(b, fmt.alloc_print(b.al(), $"write '^{k}'").!, idx.span, fmt.alloc_print(b.al(), $"^{k}").!);
}

fn plain_path(n: *ast.Node) bool {
    return switch (n.data) {
        .ident => true,
        .field => |f| !f.opt and plain_path(f.base),
        else => false,
    };
}

// str.trim(s)、slice.contains(xs, x)：内建类型的方法的模块里、第一个参数是切片的函数写成方法（syntax.md 第 24 节的写法总表）
pub fn method_form_style(b: *Body, s: *Symbol, n: *ast.Node, c: ast.Call) void {
    if (s.owner == no_unit or c.args.len == 0 or c.trailing != null) return;
    const mod = b.x.c.w.prog.units.items[s.owner].prefix;
    if (mod != "std.core.text.str" and mod != "std.core.collections.slice") return;
    const d = s.decl orelse return;
    if (d.data != .fn_decl) return;
    const fd = d.data.fn_decl;
    if (fd.params.len == 0 or fd.params[0].ty == null or fd.params[0].ty.?.data != .slice_type) return;
    const recv = c.args[0];
    const postfix = switch (recv.data) {
        .ident, .field, .call, .index, .slice, .unwrap, .deref, .string_lit => true,
        else => false,
    };
    const r = text_of(b.x.c, b.at(recv.span));
    const rr = if (postfix) r else fmt.alloc_print(b.al(), $"({r})").!;
    var rest: []const u8 = "";
    const whole = text_of(b.x.c, b.at(n.span));
    if (c.args.len > 1 and whole.ends_with(")")) rest = text_of(b.x.c, b.at(.{ .begin = c.args[1].span.begin, .end = n.span.end - 1 }));
    const text = fmt.alloc_print(b.al(), $"{rr}.{fd.name}({rest})").!;
    style(b, n.span, fmt.alloc_print(b.al(), $"'{fd.name}' is a method of its first argument: write '{text}'").!);
    style_fix(b, "write as a method", n.span, text);
}

// seq.items(xs).filter(…).map(…).count() 这样的链：写成查询
pub fn seq_chain_style(b: *Body, n: *ast.Node, f: ast.FieldExpr) void {
    const ends = [_][2][]const u8{ .{ "collect", "into list(a)" }, .{ "count", "into count" }, .{ "sum", "into sum" }, .{ "min", "into min" }, .{ "max", "into max" }, .{ "first", "into first" }, .{ "last", "into last" }, .{ "any", "into any" }, .{ "all", "into all" }, .{ "find", "into first" } };
    var into: []const u8 = "";
    for (ends) |e| {
        if (f.name == e[0]) into = e[1];
    }
    if (into.len == 0) return;
    var at = f.base;
    while (at.data == .call) { // 往里走过 .filter(…) / .map(…)，到 seq.items(…) 这样的头
        const cl = at.data.call;
        if (cl.callee.data != .field) return;
        const cf = cl.callee.data.field;
        if (cf.name == "filter" or cf.name == "map") {
            at = cf.base;
            continue;
        }
        if (cf.name != "items" and cf.name != "range" and cf.name != "of") return;
        const m = module_named(b.ctx(), cf.base) orelse return;
        if (m.unit == no_unit or b.x.c.w.prog.units.items[m.unit].prefix != "std.core.collections.seq") return;
        style(b, n.span, fmt.alloc_print(b.al(), $"this chain is a query: 'from x in xs where … select … {into}' (seq is for what a query can't say: zip, take_while, enumerate …)").!);
        return;
    }
}

// 属性 deprecated（写不写说明都算）：不是的给 null
pub fn deprecated_in(attrs: []ast.Attr) ?[]const u8 {
    for (attrs) |a| {
        if (a.name != "deprecated") continue;
        if (a.args.len == 1 and a.args[0].data == .string_lit) return a.args[0].data.string_lit;
        return "";
    }
    return null;
}

// 声明（函数、全局变量、类型）上的 @deprecated
pub fn decl_deprecated(n: ?*ast.Node) ?[]const u8 {
    const d = n orelse return null;
    return switch (d.data) {
        .fn_decl => |f| deprecated_in(f.attrs),
        .var_decl => |v| deprecated_in(v.attrs),
        else => null,
    };
}

// 用到了 @deprecated 的声明：警告 S105
pub fn deprecated_use(c: *Checker, why: ?[]const u8, name: []const u8, at: Span) void {
    const w = why orelse return;
    const tail = if (w.len == 0) "" else fmt.alloc_print(c.al(), $": {w}").!;
    c.warn("S105", at, fmt.alloc_print(c.al(), $"'{name}' is deprecated{tail}").!);
}

//*
basalt doc [路径] [--out=目录] [--html]（syntax.md 第 1.2 节）：把入口所在的包里各模块 pub 的声明和它们的文档注释生成 Markdown。
一个模块一个文件（文件名是模块的名字：app.geo.md），再加一个 index.md 列出各模块和它的概要（模块说明的第一段）。默认写到 basalt-out/doc；
标准库的是 basalt doc std/core。--html 写成网站（docsite.bsl）：能搜、代码上了色，双击 index.html 就能看。

写了什么：模块的说明；pub 的函数（源码里的签名 + 文档）；pub 的类型（文档、字段 / 成员 / 变体和它们的文档、pub 的方法和常量）；
pub 的常量、全局变量；类型构造器；接口的方法。不等检查通过（语法树有了就能出，有错的地方照样列）。
*//

import std.core.mem;
import std.core.text.{LineIndex};
import std.core.fmt;
import std.io;
import std.core.collections.{List, RawList};
import basalt.front.load;
import basalt.syntax.ast;
import basalt.syntax.doc;
import .docsite;

pub fn doc_cmd(a: mem.Allocator, args: []const []const u8) u8 {
    var input: []const u8 = ".";
    var out_dir: []const u8 = "basalt-out/doc";
    var html = false;
    for x in args {
        if (x.starts_with("--out=")) out_dir = x[6..] else if (x == "--html") html = true else input = x;
    }
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    io.blocking().make_path(out_dir) catch {};
    var p = load.Program.init(al);
    defer p.deinit();
    p.fetcher = packages.fetcher();
    p.tests = true; // 按测试构建读：路径能是包的目录，根包的文件都读进来（不只是入口 import 到的）
    if (!p.load(input)) {
        if (p.failure.len != 0) io.eprintln($"error: can't load {input}: {p.failure}"); // 没有说法的：诊断已经打过了
        return 1;
    }
    var index: RawList(u8) = .{};
    defer index.deinit(al);
    const root_name = if (p.packages.items.len != 0) p.packages.items[0].name else input;
    index.append_slice(al, fmt.alloc_print(al, $"# {root_name}\n\n"));
    var n: usize = 0;
    var pages = List(docsite.Page).init(al);
    var blk = io.blocking();
    for u in p.units.items {
        if (u.package != 0 or u.is_c) continue; // 只写根包（依赖、std 各有各的）
        const md = fmt.alloc_print(al, $"{module_markdown(al, &u)}\n");
        const lines = LineIndex.init(al, u.text);
        const summary = if (doc.module_doc(al, &lines)) |x| x.headline() else "";
        n += 1;
        if (html) {
            pages.push(.{ .name = u.prefix, .text = md, .summary });
            continue;
        }
        const file = fmt.alloc_print(al, $"{out_dir}/{u.prefix}.md");
        io.write_atomic(blk, al, file, md) catch {
            io.eprintln($"error: can't write {file}");
            return 1;
        };
        const said = if (summary.len != 0) fmt.alloc_print(al, $" — {summary}") else "";
        index.append_slice(al, fmt.alloc_print(al, $"- [{u.prefix}]({u.prefix}.md){said}\n"));
    }
    if (html) {
        docsite.write_site(al, out_dir, root_name, pages.items) catch |e| {
            io.eprintln($"error: can't write to {out_dir}: {#error_name(e)}");
            return 1;
        };
        io.eprintln($"wrote {n} module{if (n == 1) "" else "s"} to {out_dir}/index.html");
        return 0;
    }
    const idx = fmt.alloc_print(al, $"{out_dir}/index.md");
    io.write_atomic(blk, al, idx, index.items) catch {
        io.eprintln($"error: can't write {idx}");
        return 1;
    };
    io.eprintln($"wrote {n} module{if (n == 1) "" else "s"} to {out_dir}");
    return 0;
}

// 一个模块的 Markdown
fn module_markdown(al: mem.Allocator, u: *const load.Unit) []const u8 {
    const text = u.text;
    const lines = LineIndex.init(al, text);
    var out: RawList(u8) = .{};
    out.append_slice(al, fmt.alloc_print(al, $"# {u.prefix}\n\n"));
    append_doc(al, &out, doc.module_doc(al, &lines));
    for d in u.module.decls {
        switch (d.data) {
            .fn_decl => |fd| {
                if (!fd.is_pub or fd.is_test) continue;
                out.append_slice(
                    al, fmt.alloc_print(al, $"## fn {fd.name}\n\n{code(al, doc.fn_signature(al, text, fd, null))}")
                );
                append_doc(al, &out, doc.doc_before(al, &lines, d.span.begin));
                if (made_type(al, fd)) |made| type_doc(al, &out, text, &lines, fd.name, made);
            },
            .var_decl => |v| {
                if (!v.is_pub or v.is_test or v.name.len == 0) continue;
                const value = v.value;
                out.append_slice(
                    al, fmt.alloc_print(al, $"## {kind_of(v)} {v.name}\n\n{code(al, var_head(al, text, v))}")
                );
                append_doc(al, &out, doc.doc_before(al, &lines, d.span.begin));
                if (value != null) type_doc(al, &out, text, &lines, v.name, value);
            },
            else => {},
        }
    }
    while (out.items.len > 1 and out.items[^1] == '\n' and out.items[^2] == '\n') _ = out.pop();
    return out.to_owned_slice(al);
}

// 别的包里怎么 import 这个模块：文件夹里的文件由包的 index.bsl 转出来时名字短一截（std/core/text/regex.bsl 是 import std.core.regex）。
// 就叫自己的前缀、没转出来的是空的
fn import_name(al: mem.Allocator, u: *const load.Unit) []const u8 {
    var dir = io.path.parent(u.path);
    var within = io.path.stem(u.path); // 相对包的根，用 . 隔开：text.regex
    while (!io.is_file(io.blocking(), io.path.join(al, dir, "package.jsonc"))) {
        const up = io.path.parent(dir);
        if (up.len == dir.len or up.len == 0) return "";
        within = fmt.alloc_print(al, $"{io.path.file_name(dir)}.{within}");
        dir = up;
    }
    if (!u.prefix.ends_with(fmt.alloc_print(al, $".{within}"))) return "";
    const root = u.prefix[0 .. u.prefix.len - within.len - 1];
    const index = io.read_file(io.blocking(), al, io.path.join(al, dir, "index.bsl")) catch return "";
    for line in index.lines() {
        const what = (line.strip_prefix("pub import .") ?? continue).strip_prefix(within) ?? continue;
        const last = within[(within.last_index_of(".") ?? return "") + 1 ..];
        if (what.starts_with(";")) return fmt.alloc_print(al, $"{root}.{last}");
        const alias = what.strip_prefix(" as ") ?? continue;
        return fmt.alloc_print(al, $"{root}.{alias[0 .. alias.index_of(";") ?? alias.len]}");
    }
    return "";
}

// 一个模块对外的接口，给代理看的轮廓（MCP 的 api、basalt api；同 gopls 的 go_package_api）：第一行是模块名、路径、说明的第一句；
// 下面一项一行——pub import 转出的、函数的签名、类型（字段 / 成员 / 变体和 pub 的方法、常量缩进在下面）、常量和全局变量，
// 有文档的接上第一句。比 basalt doc 的 Markdown 紧：一屏看得完一个模块
/// p 给了、转出来的不太多时，pub import 转出来的每个名字也写一行：是什么、第一句说明（std.mcp 的 index.bsl 自己什么都没声明）
pub fn module_outline(al: mem.Allocator, u: *const load.Unit, p: ?*const load.Program = null) []const u8 {
    const lines = LineIndex.init(al, u.text);
    var out: RawList(u8) = .{};
    const m = one_line(al, doc.module_doc(al, &lines));
    const way = import_name(al, u);
    const how = if (way.len == 0) "" else fmt.alloc_print(al, $" — import {way}");
    out.append_slice(al, fmt.alloc_print(al, $"module {u.prefix}{how} ({u.path}){dash(al, m)}\n"));
    var many: usize = 0;
    for e in u.imports.items { if (e.decl.is_pub) many += #max(e.decl.items.len, 1); }
    for d in u.module.decls {
        decl_outline(al, &out, u, &lines, d);
        if (d.data is .import_decl im and im.is_pub and many <= most_exports)
            if (p) |all| exported(al, &out, all, u, im);
    }
    return out.to_owned_slice(al);
}

const most_exports = 60; // 转出来的比这多就不一个个写了：std.io 有两百个，一个个看用 name

// 一句 pub import 转出来的，一个名字一行
fn exported(
    al: mem.Allocator, out: *RawList(u8), p: *const load.Program, u: *const load.Unit, im: *const ast.Import
) void {
    const e = u.imports.items.find(|x| => x.decl.is_pub and x.decl.path.ptr == im.path.ptr) ?? return;
    if (e.target.unit == load.no_unit or im.glob) return;
    if (im.items.len == 0 and e.target.member.len == 0) { // 整个模块
        const to = &p.units.items[e.target.unit];
        const lines = LineIndex.init(al, to.text);
        const said = one_line(al, doc.module_doc(al, &lines));
        if (said.len != 0) out.append_slice(al, fmt.alloc_print(al, $"    {said}\n"));
        return;
    }
    if (im.items.len == 0) return out.append_slice(al, brief(al, p, e.target.unit, e.target.member));
    for it in im.items { out.append_slice(al, brief(al, p, e.target.unit, it.name)); }
}

// 模块里叫 name 的那一项的头一行（再转一手的跟过去）；找不到是空的
fn brief(@arena al: mem.Allocator, p: *const load.Program, unit: u32, name: []const u8) []const u8 {
    const u = &p.units.items[unit];
    const lines = LineIndex.init(al, u.text);
    for d in u.module.decls {
        const own = switch (d.data) {
            .fn_decl => |f| f.is_pub and !f.is_test and f.name == name,
            .var_decl => |v| v.is_pub and !v.is_test and v.name == name,
            else => false,
        };
        if (!own) continue;
        var all: RawList(u8) = .{};
        decl_outline(al, &all, u, &lines, d);
        const first = all.items[0 .. all.items.index_of_byte('\n') ?? all.items.len];
        return fmt.alloc_print(al, $"    {first}\n");
    }
    for e in u.imports.items {
        if (!e.decl.is_pub or e.target.unit == load.no_unit) continue;
        for it in e.decl.items {
            if ((if (it.alias.len != 0) it.alias else it.name) == name) return brief(al, p, e.target.unit, it.name);
        }
    }
    return "";
}

/// 只要模块里叫 name 的那一项（pub import 转出来的跟到声明它的模块里）：第一行是它在哪，下面同 module_outline；没有的是 null
pub fn named_outline(al: mem.Allocator, p: *const load.Program, unit: u32, name: []const u8) ?[]const u8 {
    const u = &p.units.items[unit];
    for d in u.module.decls {
        const own = switch (d.data) {
            .fn_decl => |f| f.is_pub and !f.is_test and f.name == name,
            .var_decl => |v| v.is_pub and !v.is_test and v.name == name,
            else => false,
        };
        if (!own) continue;
        const lines = LineIndex.init(al, u.text);
        var out: RawList(u8) = .{};
        out.append_slice(al, fmt.alloc_print(al, $"{u.path}:{lines.line_of(d.span.begin)}\n"));
        const said = whole(al, doc.doc_before(al, &lines, d.span.begin));
        if (said.contains("\n") or said.len > 160) out.append_slice(al, fmt.alloc_print(al, $"{said}\n")); // 一行放得下的跟在签名后面
        decl_outline(al, &out, u, &lines, d);
        // 怎么用多半写在文件开头（“game 是上面那样的一个结构体”）
        const about = whole(al, doc.module_doc(al, &lines));
        if (about.len != 0)
            out.append_slice(al, fmt.alloc_print(al, $"\nabout {io.path.file_name(u.path)}:\n{about}\n"));
        return out.to_owned_slice(al);
    }
    for e in u.imports.items {
        if (!e.decl.is_pub or e.target.unit == load.no_unit) continue;
        const im = e.decl;
        if (im.glob) {
            if (named_outline(al, p, e.target.unit, name)) |found| return found;
        } else if (im.items.len != 0) {
            for it in im.items {
                if ((if (it.alias.len != 0) it.alias else it.name) == name)
                    return named_outline(al, p, e.target.unit, it.name);
            }
        } else if ((if (im.alias.len > 0) im.alias else if (im.path.len == 0) "" else im.path[^1]) == name) {
            if (e.target.member.len != 0) return named_outline(al, p, e.target.unit, e.target.member);
            return module_outline(al, &p.units.items[e.target.unit]);
        }
    }
    return null;
}

/// 模块里哪个名字登记过别处的这个叫法（@also_called）：std.io 的 Channel 是 Queue、Listener 是 TcpListener。没有的给 null
pub fn known_as(p: *const load.Program, unit: u32, name: []const u8) ?[]const u8 {
    const u = &p.units.items[unit];
    for d in u.module.decls {
        switch (d.data) {
            .fn_decl => |f| if (f.is_pub and called(f.attrs, name)) return f.name,
            .var_decl => |v| if (v.is_pub and called(v.attrs, name)) return v.name,
            else => {},
        }
    }
    for e in u.imports.items {
        if (!e.decl.is_pub or e.target.unit == load.no_unit) continue;
        if (!e.decl.glob and e.decl.items.len == 0) continue; // 转出来的整个模块：它里面的不算这里的
        const own = known_as(p, e.target.unit, name) ?? continue;
        if (e.decl.glob) return own;
        for it in e.decl.items { if (it.name == own) return if (it.alias.len != 0) it.alias else own; }
    }
    return null;
}

fn called(attrs: []const ast.Attr, name: []const u8) bool {
    for a in attrs {
        if (a.name != "also_called") continue;
        for x in a.args { if (x.data is .string_lit s and s == name) return true; }
    }
    return false;
}

// 一个声明在轮廓里的那几行；不是 pub 的什么也不写
fn decl_outline(
    al: mem.Allocator, out: *RawList(u8), u: *const load.Unit, lines: *const LineIndex, d: *const ast.Node
) void {
    const text = u.text;
    switch (d.data) {
        .import_decl => |im| {
            if (im.is_pub)
                out.append_slice(al, fmt.alloc_print(al, $"{collapsed(al, text[d.span.begin..d.span.end])}\n"));
        },
        .fn_decl => |fd| {
            if (!fd.is_pub or fd.is_test) return;
            out.append_slice(
                al,
                fmt.alloc_print(
                    al,
                    $"{doc.fn_signature(al, text, fd, null)}{dash(al, one_line(al, doc.doc_before(al, lines, d.span.begin)))}\n"
                )
            );
            if (made_type(al, fd)) |made| type_members(al, out, text, lines, made, "    ");
        },
        .var_decl => |v| {
            if (!v.is_pub or v.is_test or v.name.len == 0) return;
            out.append_slice(
                al,
                fmt.alloc_print(
                    al,
                    $"{var_head(al, text, v)} ({kind_of(v)}){dash(al, one_line(al, doc.doc_before(al, lines, d.span.begin)))}\n"
                )
            );
            if (v.value) |value| type_members(al, out, text, lines, value, "    ");
        },
        else => {},
    }
}

// 类型的字段、pub 的方法和常量（接口的方法都算），每行前面空 pad；里面嵌着的 pub 类型再往里一层。不是类型的什么也不写
fn type_members(
    @arena al: mem.Allocator, out: *RawList(u8), text: []const u8, lines: *const LineIndex, value: *const ast.Node,
    pad: []const u8
) void {
    switch (value.data) {
        .container_type => |c| {
            for f in c.fields {
                const last = f.value ?? f.ty;
                const end = if (last != null) last.span.end else f.span.end;
                const shown = collapsed(al, text[f.span.begin..end]);
                out.append_slice(
                    al, fmt.alloc_print(al, $"{pad}{shown}{dash(al, field_doc(al, lines, f.span.begin, end))}\n")
                );
            }
            for dn in c.decls { member_line(al, out, text, lines, dn, false, pad); }
        },
        .interface_type => |i| {
            for mn in i.methods { member_line(al, out, text, lines, mn, true, pad); }
        },
        else => {},
    }
}

// 字段的说明：这一行后面跟着的 // 注释；没有就是上面紧挨着的注释。字段前面这一行还有别的东西时
// （一行里写了几个字段的结构体）上面的注释是整个类型的，不算它的
fn field_doc(al: mem.Allocator, lines: *const LineIndex, begin: u32, end: u32) []const u8 {
    const text = lines.text;
    var e: usize = end;
    while (e < text.len and text[e] != '\n') e += 1;
    if (text[end..e].index_of("//")) |k| {
        const said = text[end + k + 2 .. e].trim();
        if (said.len != 0 and text[end .. end + k].trim().len <= 1) return said; // 中间只隔着一个逗号
    }
    if (text[lines.line_start(lines.line_of(begin))..begin].trim().len != 0) return "";
    return one_line(al, doc.doc_before(al, lines, begin));
}

// 类型函数（fn List(T: type) type）return 的那个写出来的类型；别的函数、返回别处的类型的是 null
fn made_type(al: mem.Allocator, fd: *const ast.FnDecl) ?*const ast.Node {
    if (!(fd.ret != null and fd.ret.data is .ident r and r == "type")) return null;
    var nodes: RawList(*ast.Node) = .{};
    defer nodes.deinit(al);
    ast.walk(al, fd.body ?? return null, &nodes);
    for n in nodes.items {
        const x = if (n.data is .return_expr x) x ?? continue else continue;
        if (x.data == .container_type or x.data == .interface_type) return x;
    }
    return null;
}

// 类型里 pub 的方法、常量（接口的方法都算：every）
fn member_line(
    @arena al: mem.Allocator, out: *RawList(u8), text: []const u8, lines: *const LineIndex, dn: *const ast.Node,
    every: bool, pad: []const u8
) void {
    const head: []const u8 = switch (dn.data) {
        .fn_decl => |fd| if (fd.is_test or !(fd.is_pub or every)) return else doc.fn_signature(al, text, fd, null),
        .var_decl => |cv| if (!cv.is_pub) return else var_head(al, text, cv),
        else => return,
    };
    out.append_slice(
        al, fmt.alloc_print(al, $"{pad}{head}{dash(al, one_line(al, doc.doc_before(al, lines, dn.span.begin)))}\n")
    );
    if (dn.data is .var_decl nested) {
        if (nested.value) |x| type_members(al, out, text, lines, x, fmt.alloc_print(al, $"{pad}    "));
    }
}

// 说明接在后面：“ — 说明”（没有的不接；长的截到 160 个字节以内的字边界）
fn dash(al: mem.Allocator, s: []const u8) []const u8 {
    if (s.len == 0) return "";
    var n = #min(s.len, 160);
    while (n < s.len and n > 0 and (s[n] & 0xC0) == 0x80) n -= 1; // 不切开 UTF-8 的字
    return fmt.alloc_print(al, $" — {s[0..n]}{if (n < s.len) "…" else ""}");
}

// 叫 name 的类型的字段、pub 的方法和常量，嵌在里面的 pub 类型接着写（Cache.Entry）；接口的方法都写。不是类型的什么也不写
fn type_doc(
    @arena al: mem.Allocator, out: *RawList(u8), text: []const u8, lines: *const LineIndex, name: []const u8,
    value: *const ast.Node
) void {
    if (value.data is .interface_type i) {
        for mn in i.methods { method_doc(al, out, text, lines, name, mn); }
        return;
    }
    const c = if (value.data is .container_type c) c else return;
    const what = switch (c.kind) {
        .struct_ => "Fields",
        .enum_ => "Members",
        .union_ => "Variants",
    };
    if (c.fields.len != 0) {
        out.append_slice(al, fmt.alloc_print(al, $"**{what}**\n\n"));
        for f in c.fields {
            const last = f.value ?? f.ty;
            const end = if (last != null) last.span.end else f.span.end;
            const shown = collapsed(al, text[f.span.begin..end]);
            const d = field_doc(al, lines, f.span.begin, end);
            out.append_slice(
                al, fmt.alloc_print(al, $"- `{shown}`{if (d.len == 0) "" else fmt.alloc_print(al, $" — {d}")}\n")
            );
        }
        out.append_slice(al, "\n");
    }
    for dn in c.decls { // pub 的方法和常量
        switch (dn.data) {
            .fn_decl => |fd| if (fd.is_pub and !fd.is_test) method_doc(al, out, text, lines, name, dn),
            .var_decl => |cv| {
                if (!cv.is_pub) continue;
                const full = fmt.alloc_print(al, $"{name}.{cv.name}");
                out.append_slice(al, fmt.alloc_print(al, $"### {full}\n\n{code(al, var_head(al, text, cv))}"));
                append_doc(al, out, doc.doc_before(al, lines, dn.span.begin));
                if (cv.value) |x| type_doc(al, out, text, lines, full, x);
            },
            else => {},
        }
    }
}

fn method_doc(
    @arena al: mem.Allocator, out: *RawList(u8), text: []const u8, lines: *const LineIndex, owner: []const u8,
    dn: *const ast.Node
) void {
    const m = dn.data.fn_decl;
    out.append_slice(
        al, fmt.alloc_print(al, $"### {owner}.{m.name}\n\n{code(al, doc.fn_signature(al, text, m, null))}")
    );
    append_doc(al, out, doc.doc_before(al, lines, dn.span.begin));
}

// 标题里的种类：struct / enum / union / interface / const / var
fn kind_of(v: *const ast.VarDecl) []const u8 {
    const x = v.value ?? return if (v.is_const) "const" else "var";
    return switch (x.data) {
        .container_type => |c| switch (c.kind) {
            .struct_ => "struct",
            .enum_ => "enum",
            .union_ => "union",
        },
        .interface_type => "interface",
        else => if (v.is_const) "const" else "var",
    };
}

// 声明的源码（到 = 前面）：pub const max_len: usize
fn var_head(al: mem.Allocator, text: []const u8, v: *const ast.VarDecl) []const u8 {
    var s = List(u8).init(al);
    s.append_slice(fmt.alloc_print(
        al, $"{if (v.is_pub) "pub " else ""}{if (v.is_const) "const " else "var "}{v.name}"
    ));
    if (v.is_ctor) {
        s.push('(');
        for pa, i in v.params, [0..) {
            if (i != 0) s.append_slice(", ");
            s.append_slice(collapsed(al, text[pa.span.begin..if (pa.ty) |t| t.span.end else pa.span.end]));
        }
        s.push(')');
    }
    if (v.ty) |t| s.append_slice(fmt.alloc_print(al, $": {collapsed(al, text[t.span.begin..t.span.end])}"));
    return s.to_owned_slice();
}

fn collapsed(al: mem.Allocator, s: []const u8) []const u8 {
    var out: RawList(u8) = .{};
    doc.collapsed(al, s, &out);
    return out.to_owned_slice(al);
}

fn code(al: mem.Allocator, s: []const u8) []const u8 {
    return fmt.alloc_print(al, $"```basalt\n{s}\n```\n\n");
}

// 文档接在后面（没有的不接）
fn append_doc(al: mem.Allocator, out: *RawList(u8), d: ?doc.DocComment) void {
    const x = d ?? return;
    const md = x.markdown(al);
    if (md.len != 0) out.append_slice(al, fmt.alloc_print(al, $"{md}\n\n"));
}

// 一行的说明：文档的概要和正文压成一行（字段、成员的列表里用）
// 整段，原来怎么分行就怎么分行
fn whole(al: mem.Allocator, d: ?doc.DocComment) []const u8 {
    const x = d ?? return "";
    return if (x.body.len == 0) x.summary else fmt.alloc_print(al, $"{x.summary}\n\n{x.body}");
}

fn one_line(al: mem.Allocator, d: ?doc.DocComment) []const u8 {
    const x = d ?? return "";
    const text = if (x.body.index_of("```")) |i| x.body[0..i].trim() else x.body; // 例子放不进一行
    const s = if (text.len == 0) mem.dupe(al, u8, x.summary) else fmt.alloc_print(al, $"{x.summary} {text}");
    for *ch in s {
        if (ch.* == '\n') ch.* = ' ';
    }
    return s;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.time;
import basalt.pkg.packages;

test "basalt doc：模块说明、pub 的函数（签名和 @param）、类型的字段和方法，不 pub 的不写" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const dir = fmt.alloc_print(al, $"basalt-out/doc-test-{time.Instant.now().ns}");
    defer io.blocking().delete_tree(al, dir) catch {};
    io.blocking().make_path(dir) catch {};
    const src =
        \\// 平面几何。
        \\
        \\// 二维的点
        \\pub const Vec2 = struct {
        \\    // 横坐标
        \\    x: f32,
        \\    y: f32 = 0,
        \\
        \\    // 长度的平方
        \\    // @return x² + y²
        \\    pub fn len2(self: Vec2) f32 {
        \\        return self.x * self.x + self.y * self.y;
        \\    }
        \\};
        \\
        \\// 两点的距离的平方
        \\// @param a 一个点
        \\// @param b 另一个点
        \\pub fn dist2(a: Vec2, b: Vec2) f32 {
        \\    const d = Vec2{ .x = a.x - b.x, .y = a.y - b.y };
        \\    return d.len2();
        \\}
        \\
        \\fn hidden() void {}
        \\
        \\// 一叠
        \\pub fn Stack(T: type) type {
        \\    const Local = struct { unseen: T };
        \\    return struct {
        \\        items: []T, // 底下的在前
        \\
        \\        // 从上往下看
        \\        pub const Down = struct {
        \\            at: usize,
        \\            pub fn next(self: *Down) ?T { return null; }
        \\        };
        \\
        \\        // 最上面的
        \\        pub fn top(self: *const Self) ?T { return null; }
        \\    };
        \\}
        \\
    ;
    const file = fmt.alloc_print(al, $"{dir}/geo.bsl");
    try io.write_file(io.blocking(), file, src);
    const out = fmt.alloc_print(al, $"{dir}/doc");
    try #expect(doc_cmd(a, &.{ file, fmt.alloc_print(al, $"--out={out}") }) == 0);
    const t = try io.read_file(io.blocking(), al, fmt.alloc_print(al, $"{out}/geo.md"));
    try #expect(t.starts_with("# geo\n\n平面几何。"));
    try #expect(t.index_of("## struct Vec2\n\n```basalt\npub const Vec2\n```\n\n二维的点") != null);
    try #expect(t.index_of("- `x: f32` — 横坐标") != null and t.index_of("- `y: f32 = 0`") != null);
    try #expect(t.index_of("### Vec2.len2\n\n```basalt\npub fn len2(self: Vec2) f32\n```\n\n长度的平方\n\n**Returns** x² + y²") != null);
    try #expect(t.index_of("## fn dist2") != null and t.index_of("- `a` — 一个点") != null);
    try #expect(t.index_of("hidden") == null and t.index_of("unseen") == null);
    // 类型函数返回的类型、嵌着的类型都接着写
    try #expect(t.contains("## fn Stack") and t.contains("- `items: []T` — 底下的在前"));
    try #expect(t.contains("### Stack.top\n\n```basalt\npub fn top(self: *const Self) ?T\n```\n\n最上面的"));
    try #expect(t.contains("### Stack.Down\n") and t.contains("从上往下看\n\n**Fields**\n\n- `at: usize`"));
    try #expect(t.contains("### Stack.Down.next\n"));
    // --html：每个模块一页、首页、搜索用的名字
    const site = fmt.alloc_print(al, $"{dir}/site");
    try #expect(doc_cmd(a, &.{ file, fmt.alloc_print(al, $"--out={site}"), "--html" }) == 0);
    const read = |name: []const u8| => io.read_file(io.blocking(), al, fmt.alloc_print(al, $"{site}/{name}"));
    const page = try read("geo.html");
    try #expect(page.contains("<h2 id=\"struct-vec2\">struct Vec2</h2>")
        and page.contains("<span class=k>fn</span> <span class=f>dist2</span>"));
    try #expect((try read("index.html")).contains("<a href=\"geo.html\">geo</a></dt><dd>平面几何"));
    try #expect((try read("names.js")).contains("{\"n\":\"Vec2.len2\",\"k\":\"\",\"p\":\"geo\",\"h\":\"vec2len2\"}"));
}

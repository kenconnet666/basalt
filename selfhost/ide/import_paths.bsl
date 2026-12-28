//*
import 的路径写到一半时接下来能写什么：import std.| → 标准库的包，import .| → 这个文件夹里的模块和子文件夹，
import std.core.mem.{| → 模块里 pub 的名字。只列目录、看语法树，不检查程序。

    const at = import_at(toks, start) ?? …;       // 光标在不在 import 里、前面写了哪几段
    for c in choices(a, &an.prog, unit, at) { … }

规则同 load.Program.resolve（build.md 第 1、2 节）：自己包里的按文件走，别的包只看得见 index.bsl 导出的。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{RawList};
import std.io;
import basalt.syntax.ast;
import basalt.syntax.lexer;
import basalt.syntax.lexer.{Diags};
import basalt.syntax.parser;
import basalt.front.load;
import basalt.front.code_index.{SymbolKind};

// 光标前写了的：几个点、哪几段；picking 是在 .{ … } 里挑名字
pub const ImportAt = struct { dots: u32 = 0, path: [][]const u8 = &.{}, picking: bool = false };

pub const Choice = struct { name: []const u8, kind: SymbolKind, detail: []const u8 = "" };

// 走到的地方：一个文件夹（照文件走）、一个模块（看它的声明）；文件夹和同名的文件都有时两样都在
pub const Place = struct {
    dir: []const u8 = "",
    file: []const u8 = "",
};

// start：正在写的那个名字从哪开始。不在 import 里（或者在 as 后面起名字）是 null
pub fn import_at(a: mem.Allocator, text: []const u8, toks: []const lexer.Token, start: u32) ?ImportAt {
    var from: ?usize = null;
    var to = toks.len;
    for t, i in toks, [0..) {
        if (t.kind == .eof or t.begin >= start) {
            to = i;
            break;
        }
        if (t.kind == .kw_import) from = i + 1;
    }
    var at = ImportAt{};
    var path: RawList([]const u8) = .{};
    const first = from ?? return null;
    for t, i in toks[first..to], [first..) {
        const after_dot = i == first or toks[i - 1].kind == .dot or toks[i - 1].kind == .dot2;
        switch (t.kind) {
            .dot, .dot2 => {
                if (at.picking) return null;
                if (i == first) at.dots = if (t.kind == .dot) 1 else 2;
            },
            .dot_brace => at.picking = true,
            .comma => if (!at.picking) return null,
            .l_brace => {
                if (!after_dot) return null;
                at.picking = true;
            },
            else => {
                const word = text[t.begin..t.end];
                if (t.kind != .identifier and lexer.keyword_kind(word) == .identifier) return null; // 分号、别的符号：不在这条 import 里了
                if (at.picking) continue;
                if (!after_dot) return null; // import a b：前一条没写完，或者是 as
                path.push(a, word);
            },
        }
    }
    if (!at.picking and to > first and toks[to - 1].kind != .dot and toks[to - 1].kind != .dot2) return null; // 名字和光标之间没有点
    at.path = path.to_owned_slice(a);
    return at;
}

pub fn choices(a: mem.Allocator, prog: *load.Program, unit: u32, at: ImportAt) []Choice {
    var out: RawList(Choice) = .{};
    if (at.dots == 0 and at.path.len < 2 and !at.picking) package_names(a, prog, unit, at.path, &out);
    if (at.dots == 0 and at.path.len == 0) return out.to_owned_slice(a);
    const file = prog.disk.items[unit];
    const place = find(a, prog, prog.units.items[unit].package, file, at.dots, at.path) ?? return out.to_owned_slice(a);
    if (place.dir.len != 0 and !at.picking) {
        const here = prog.list_dir(place.dir);
        for d in here.dirs.items {
            if (!d.starts_with(".") and d != "basalt-out")
                add(a, &out, .{ .name = d, .kind = .module, .detail = "folder" });
        }
        for f in here.bsl.items {
            const own = at.path.len == 0 and at.dots == 1 and f == io.path.file_name(file);
            if (f != "index.bsl" and !own)
                add(a, &out, .{ .name = io.path.stem(f), .kind = .module, .detail = "module" });
        }
    }
    if (place.file.len == 0) return out.to_owned_slice(a);
    for d in module_of(a, prog, place.file).decls {
        switch (d.data) {
            .fn_decl => |f| if (f.is_pub) add(a, &out, .{ .name = f.name, .kind = .function }),
            .var_decl => |v| if (v.is_pub) add(a, &out, .{ .name = v.name, .kind = kind_of(v) }),
            .import_decl => |imp| {
                if (!imp.is_pub or imp.glob) continue;
                for *it in imp.items { add(a, &out, .{ .name = it.bound(), .kind = .type }); }
                if (imp.items.len == 0) add(a, &out, .{ .name = bound(imp), .kind = .module, .detail = "module" });
            },
            else => {},
        }
    }
    return out.to_owned_slice(a);
}

fn add(a: mem.Allocator, out: *RawList(Choice), c: Choice) void {
    for x in out.items {
        if (x.name == c.name) return;
    }
    if (c.name.len != 0) out.push(a, .{ .name = mem.dupe(a, u8, c.name), .kind = c.kind, .detail = c.detail }); // 名字指着语法树：比它活得长
}

// import 绑的名字
pub fn bound(imp: *const ast.Import) []const u8 {
    return if (imp.alias.len != 0) imp.alias else if (imp.path.len == 0) "" else imp.path[^1];
}

// 一个 const / var 声明的种类：只看写法
pub fn kind_of(v: *const ast.VarDecl) SymbolKind {
    if (v.value) |x| {
        if (x.data == .interface_type) return .interface_;
        if (x.data is .container_type c)
            return switch (c.kind) { .enum_ => .enum_, .union_ => .union_, .struct_ => .struct_ };
    }
    return if (v.is_const) .constant else .variable;
}

// 包名的第一段、第二段：自己的包、依赖的包、C 头文件模块、标准库
fn package_names(a: mem.Allocator, prog: *load.Program, unit: u32, path: [][]const u8, out: *RawList(Choice)) void {
    const pk = &prog.packages.items[prog.units.items[unit].package];
    const next: Fn([]const u8) void = |name| => {
        var parts = name.split(".");
        const head = parts.next() ?? return;
        const shown = if (path.len == 0) head else if (head == path[0]) parts.next() ?? return else return;
        add(a, out, .{ .name = shown, .kind = .module, .detail = "package" });
    };
    if (!pk.implicit) next(pk.name);
    for d in pk.deps.items { next(d.name); }
    if (path.len == 0) {
        for c in pk.c_modules.items { add(a, out, .{ .name = c.name, .kind = .module, .detail = "C module" }); }
        next("std");
        next("builtin");
    } else if (path[0] == "std" and prog.std_root.len != 0) {
        for d in prog.list_dir(prog.std_root).dirs.items { next(fmt.alloc_print(a, $"std.{d}")); }
    }
}

// 从 file（包 pkg 里的；没装进来的包是 no_unit）里的 import dots path 落到哪
pub fn find(a: mem.Allocator, prog: *load.Program, pkg: u32, file: []const u8, dots: u32, path: [][]const u8) ?Place {
    if (dots != 0) {
        var dir = io.path.parent(io.path.absolute(a, file) catch return null);
        if (dots == 2) dir = io.path.parent(dir);
        return walk(a, prog, dir, path);
    }
    if (path.len == 0) return null;
    if (pkg != load.no_unit) { // 没装进来的（这个包没依赖的 std.io 的 index.bsl 里写的 import std.core.io）：没有编号，只认 std 的全名
        const pk = &prog.packages.items[pkg];
        const own = if (pk.implicit) 0 else load.Program.name_prefix(path, pk.name);
        const dep = load.Program.longest_dep(pk, path);
        if (dep.long > own) return exports(a, prog, dep.index, prog.packages.items[dep.index].dir, path[dep.long..]);
        if (own > 0) return walk(a, prog, pk.dir, path[own..]);
    }
    if (path[0] != "std" or path.len < 2 or prog.std_root.len == 0) return null;
    return exports(a, prog, load.no_unit, io.path.join(a, prog.std_root, path[1]), path[2..]);
}

// 按文件走（同 Program.walk）
fn walk(a: mem.Allocator, prog: *load.Program, start: []const u8, path: [][]const u8) ?Place {
    var at = Place{ .dir = start };
    for part in path {
        if (at.dir.len == 0) return null;
        const here = prog.list_dir(at.dir);
        const name = fmt.alloc_print(a, $"{part}.bsl");
        var next = Place{};
        if (here.dirs.items.contains(part)) {
            next.dir = io.path.join(a, at.dir, part);
            if (prog.list_dir(next.dir).files.items.contains("index.bsl"))
                next.file = io.path.join(a, next.dir, "index.bsl");
        }
        if (here.files.items.contains(name)) next.file = io.path.join(a, at.dir, here.real.get(name) ?? name);
        if (next.dir.len == 0 and next.file.len == 0) return null;
        at = next;
    }
    return at;
}

// 别的包：从它的 index.bsl 起，每一段是转出的模块（同 Program.exports）。没读进来的包（pkg 是 no_unit）只能跟相对的转出
fn exports(a: mem.Allocator, prog: *load.Program, pkg: u32, dir: []const u8, path: [][]const u8) ?Place {
    var file: []const u8 = io.path.join(a, dir, "index.bsl");
    for part in path {
        var next: ?Place = null;
        for d in module_of(a, prog, file).decls {
            if (d.data != .import_decl) continue;
            const imp = d.data.import_decl;
            if (!imp.is_pub or imp.glob or imp.items.len != 0 or bound(imp) != part) continue;
            if (imp.dots != 0 or pkg != load.no_unit) next = find(a, prog, pkg, file, imp.dots, imp.path);
        }
        const to = next ?? return null;
        if (to.file.len == 0) return null;
        file = to.file;
    }
    return .{ .file };
}

// 一个模块的语法树：读进来的用现成的，不然当场解析（读不了的是空的）
fn module_of(a: mem.Allocator, prog: *load.Program, file: []const u8) ast.Module {
    if (prog.by_key.get(prog.key_of(file))) |i| return prog.units.items[i].module;
    var diags = Diags{ .a };
    defer diags.deinit();
    const text = io.read_file(io.blocking(), a, file) catch return .{ .decls = &.{}, .keywords = &.{} };
    return parser.parse(a, text, &diags);
}

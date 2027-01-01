//*
还没 import 的名字：别的模块里 pub 的，在哪个模块、代码里写什么、要补哪一条 import。补全拿它给没 import 的名字，
“不认识的名字”的快速修复拿它给“加上 import”。

    const found = find(a, &an.prog, unit, &session.outlines, |name| => name.starts_with("Li"));
    for f in found { … f.write（List、fmt.alloc_print）、f.edit（补 import 的那一处改动） }

找的范围：自己包里的每个文件，依赖的包和标准库从它们的 index.bsl 转出的一层层往下（同 import 看得见的，import_paths.bsl）。
同一个声明从几条路都够得着时只要最短的那条。

代码里怎么写（自己定的，照这几个仓库里的习惯）：类型点名 import（import std.core.collections.{List};），函数、常量带着模块名
（fmt.alloc_print）；这个文件已经从那个模块点名 import 过别的，就都并进那个花括号；模块已经整个 import 了的不用再补。

没读进来的文件（标准库里这个程序没用到的）当场解析，只留声明的名单（Outlines，会话里留着）；磁盘上的变了以后头一次用时核对时间和大小。
*//

import std.core.mem;
import std.core.fmt;
import std.core.text.ascii;
import std.core.text.{LineIndex};
import std.core.collections.{HashMap, RawList, Set};
import std.io;
import basalt.syntax.ast;
import basalt.syntax.doc;
import basalt.syntax.lexer.{Diags};
import basalt.syntax.parser;
import basalt.front.load;
import basalt.front.code_index.{SymbolKind};
import basalt.front.whereabouts;
import basalt.front.whereabouts.{Put};
import .import_paths;

pub const Found = struct {
    name: []const u8,
    kind: SymbolKind,
    module: []const u8, // 在哪个模块（import 的写法）；name 就是模块时是它自己
    write: []const u8, // 代码里写什么
    edit: ?Put, // 补哪条 import；那个模块已经整个 import 了是 null
    params: ?[]const []const u8, // 函数要填的参数（有默认值的不算）；不是函数是 null
    docs: []const u8,
    used: bool = false, // 这个文件已经从那个模块 import 着别的
    own: bool = false, // 在自己的包里
    file: []const u8 = "", // 模块：它是哪个文件
};

// 模块里 pub 的一个名字
const Entry = struct {
    name: []const u8,
    kind: SymbolKind,
    at: u32 = 0, // 声明从哪开始（取文档）
    params: ?[]const []const u8 = null,
    via: ?Via = null, // pub import 转出来的
    item: []const u8 = "", // 点名转出的：那边叫什么；空的是整个模块（glob：里面的名字都算这里的）
    glob: bool = false,
};

const Via = struct { dots: u32, path: [][]const u8 };
const Outline = struct { text: []const u8 = "", entries: []const Entry = &.{} };

/// 没读进来的文件里有哪些 pub 的名字，留着下回用
pub const Outlines = struct {
    a: mem.Allocator,
    files: HashMap([]const u8, *Kept) = .{},
    round: u32 = 0, // 磁盘上的可能变了就加一：在那以前核对过的要重新核对

    const Kept = struct { arena: mem.Arena, round: u32, size: u64, at: i64, outline: Outline };

    pub fn deinit(self: *Outlines) void {
        var it = self.files.iter();
        while (it.next()) |e| {
            e.value.arena.deinit();
            mem.destroy(self.a, e.value);
            mem.free(self.a, e.key);
        }
        self.files.deinit(self.a);
    }

    /// 磁盘上的文件可能变了
    pub fn stale(self: *Outlines) void {
        self.round += 1;
    }

    fn add(self: *Outlines, file: []const u8) *Kept {
        const k = mem.create(self.a, Kept);
        k.* = .{ .arena = mem.Arena.init(self.a), .round = 0, .size = 0, .at = 0, .outline = .{} };
        self.files.put(self.a, mem.dupe(self.a, u8, file), k);
        return k;
    }

    fn get(self: *Outlines, file: []const u8) Outline {
        const fs = io.blocking();
        const old = self.files.get(file);
        if (old) |k| { if (k.round == self.round) return k.outline; }
        const info = fs.stat(file) catch return .{};
        const k = old ?? self.add(file);
        k.round = self.round;
        if (k.size == info.size and k.at == info.modified_ns) return k.outline;
        k.arena.deinit();
        k.arena = mem.Arena.init(self.a);
        k.size = info.size;
        k.at = info.modified_ns;
        k.outline = .{};
        const al = k.arena.allocator();
        const text = io.read_file(fs, al, file) catch return .{};
        var tree = mem.Arena.init(self.a); // 语法树用完就还：几百个文件的都留着太占地方
        defer tree.deinit();
        var diags = Diags{ .a = tree.allocator() };
        defer diags.deinit();
        const m = parser.parse(tree.allocator(), text, &diags);
        k.outline = .{ .text, .entries = entries_of(al, &m, true) };
        return k.outline;
    }
};

// keep：名单要比语法树活得长，指着它的都抄一份
fn entries_of(@arena a: mem.Allocator, m: *const ast.Module, keep: bool) []const Entry {
    const own: Fn([]const u8) []const u8 = |s| => if (keep) mem.dupe(a, u8, s) else s;
    var out: RawList(Entry) = .{};
    for d in m.decls {
        switch (d.data) {
            .fn_decl => |f| {
                if (!f.is_pub) continue;
                var ps: RawList([]const u8) = .{};
                for p in f.params {
                    if (p.value != null) break;
                    ps.push(a, own(p.name));
                }
                const makes_type = is_type_word(f.ret); // List(T: type) type
                out.push(a, .{
                    .name = own(f.name), .kind = if (makes_type) .type else .function, .at = d.span.begin,
                    .params = if (makes_type) null else ps.items
                });
            },
            .var_decl => |v| if (v.is_pub) out.push(a, .{
                .name = own(v.name), .kind = import_paths.kind_of(v), .at = d.span.begin
            }),
            .import_decl => |imp| {
                if (!imp.is_pub) continue;
                var path = imp.path;
                if (keep) {
                    path = mem.dupe(a, []const u8, path);
                    for *x in path { x.* = own(x.*); }
                }
                const via = Via{ .dots = imp.dots, .path };
                if (imp.glob) {
                    out.push(a, .{ .name = "", .kind = .module, .via, .glob = true });
                } else if (imp.items.len == 0) {
                    out.push(a, .{ .name = own(import_paths.bound(imp)), .kind = .module, .via });
                }
                for *x in imp.items {
                    out.push(a, .{ .name = own(x.bound()), .kind = .type, .via, .item = own(x.name) });
                }
            },
            else => {},
        }
    }
    return out.items;
}

fn is_type_word(n: ?*const ast.Node) bool {
    const x = n ?? return false;
    return if (x.data is .ident word) word == "type" else false;
}

// 这个文件里写着的一条 import：落到哪个文件
const Have = struct { imp: *const ast.Import, file: []const u8 };

// 里面的函数是内建类型的方法（front/sema/calls.bsl 的 builtin_method）：不拿来 import
const builtin_methods = [_][]const u8{
    "/std/core/text/str.bsl", "/std/core/collections/slice.bsl", "/std/core/math/num.bsl"
};

const Part = enum { own, modules, all };

// 往下找的一个模块
const Stop = struct { from: []const u8, file: []const u8, pkg: u32 };

const Finder = struct {
    a: mem.Allocator,
    prog: *load.Program,
    unit: u32,
    text: []const u8,
    kept: *Outlines,
    want: Fn([]const u8) bool,
    have: []const Have = &.{},
    todo: RawList(Stop) = .{},
    seen: Set([]const u8) = .{}, // 走过的文件；给过的声明（文件 + 名字）
    out: RawList(Found) = .{},

    fn outline(self: *Finder, file: []const u8) Outline {
        if (self.prog.by_key.get(self.prog.key_of(file))) |i| {
            const u = &self.prog.units.items[i];
            return .{ .text = u.text, .entries = entries_of(self.a, &u.module, false) };
        }
        return self.kept.get(file);
    }

    fn queue(self: *Finder, from: []const u8, file: []const u8, pkg: u32) void {
        if (file.len != 0 and self.seen.put(self.a, self.prog.key_of(file)))
            self.todo.push(self.a, .{ .from, .file, .pkg });
    }

    // 自己包里的每个文件：别的文件夹的看它 pub 的名字，同一个文件夹的只有模块名（里面的不用 import 就看得见）
    fn own_package(self: *Finder) void {
        const units = self.prog.units.items;
        const here = &units[self.unit];
        const pk = &self.prog.packages.items[here.package];
        const dir = io.path.parent(self.prog.key_of(self.prog.disk.items[self.unit]));
        for *u, i in units, [0..) {
            if (i == self.unit as usize or u.package != here.package or u.is_c) continue;
            const file = self.prog.key_of(self.prog.disk.items[i]);
            if (io.path.stem(file).ends_with("_test")) continue;
            const from = whereabouts.module_path(self.a, pk, dir, file, u.is_index) ?? continue;
            self.module(from, file, u.text);
            if (here.siblings.items.contains(i as u32)) continue;
            self.names(.{ .from, .file, .pkg = here.package }, .own);
        }
    }

    // 依赖的包、标准库：从 index.bsl 转出的往下
    fn others(self: *Finder) void {
        const prog = self.prog;
        const pk = &prog.packages.items[prog.units.items[self.unit].package];
        for d in pk.deps.items {
            self.queue(d.name, io.path.join(self.a, prog.packages.items[d.index].dir, "index.bsl"), d.index);
        }
        if (prog.std_package >= 0 and pk.name != "std.core")
            self.queue(
                "std.core", io.path.join(self.a, prog.packages.items[prog.std_package as usize].dir, "index.bsl"),
                prog.std_package as u32
            );
        if (prog.std_root.len != 0 and !prog.in_std(pk.dir)) {
            for d in prog.list_dir(prog.std_root).dirs.items {
                const file = io.path.join(self.a, io.path.join(self.a, prog.std_root, d), "index.bsl");
                self.module(fmt.alloc_print(self.a, $"std.{d}"), file, null);
                self.queue(fmt.alloc_print(self.a, $"std.{d}"), file, load.no_unit);
            }
        }
        var at: usize = 0;
        const roots = self.todo.items.len;
        while (at < self.todo.items.len) : (at += 1)
            self.names(self.todo.items[at], if (at < roots) .modules else .all);
        // 包的 index.bsl 直接点名转出的最后看：std.core.{HashMap} 也行，习惯写的是 std.core.collections.{HashMap}
        for r in self.todo.items[0..roots] { self.names(r, .own); }
    }

    // 模块 stop 里 pub 的名字。part：它自己的和点名转出的（own）、转出的模块接着往下走（modules）、两样都要
    fn names(self: *Finder, stop: Stop, part: Part) void {
        const o = self.outline(stop.file);
        for *e in o.entries {
            const deeper = part != .own and e.via != null and !e.glob and e.item.len == 0;
            if (part == .modules and !deeper) continue;
            if (!deeper and !e.glob and !self.want(e.name)) continue;
            const via = e.via ?? {
                self.give(e, e.name, stop, stop.file, o.text);
                continue;
            };
            const place = import_paths.find(self.a, self.prog, stop.pkg, stop.file, via.dots, via.path) ?? continue;
            if (place.file.len == 0) continue;
            if (e.glob) {
                self.names(.{ .from = stop.from, .file = place.file, .pkg = stop.pkg }, .own);
            } else if (e.item.len == 0) {
                const from = fmt.alloc_print(self.a, $"{stop.from}.{e.name}");
                if (self.want(e.name)) self.module(from, place.file, null);
                if (deeper) self.queue(from, place.file, stop.pkg);
            } else {
                self.item(e, stop, place.file, e.item, 0);
            }
        }
    }

    // 点名转出的 e：跟到真正声明它的那个文件（知道是类型还是函数、有没有文档）
    fn item(self: *Finder, e: *const Entry, stop: Stop, file: []const u8, name: []const u8, depth: u32) void {
        const o = self.outline(file);
        for *x in o.entries {
            if (x.name != name or x.glob) continue;
            const via = x.via ?? return self.give(x, e.name, stop, file, o.text);
            if (depth > 4) return;
            const next = import_paths.find(self.a, self.prog, stop.pkg, file, via.dots, via.path) ?? return;
            if (x.item.len == 0 or next.file.len == 0) return;
            return self.item(e, stop, next.file, x.item, depth + 1);
        }
    }

    // 声明 e（写在 file 里）从模块 stop 那里叫 name
    fn give(
        self: *Finder, e: *const Entry, name: []const u8, stop: Stop, file: []const u8, text: []const u8
    ) void {
        const key = self.prog.key_of(file);
        for m in builtin_methods { if (key.ends_with(m)) return; } // s.trim()、xs.sort()：当方法用的
        if (!self.seen.put(self.a, fmt.alloc_print(self.a, $"{key}:{e.name}"))) return;
        const is_type = switch (e.kind) {
            .struct_, .enum_, .union_, .interface_, .type => true,
            else => ascii.is_upper(name[0]), // pub const Kind = other.Kind;
        };
        const own = mem.dupe(self.a, u8, name); // 补全用完就放掉分析：指着它的文字的抄出来
        var f = Found{
            .name = own, .kind = e.kind, .module = mem.dupe(self.a, u8, stop.from), .write = own, .edit = null,
            .params = e.params, .docs = ""
        };
        if (is_type and e.kind == .constant) f.kind = .type;
        const lines = LineIndex.init(self.a, text);
        if (doc.doc_before(self.a, &lines, e.at)) |d| f.docs = d.markdown(self.a);
        f.own = stop.pkg == self.prog.units.items[self.unit].package;
        self.place(&f, is_type, stop.from, stop.file);
        self.out.push(self.a, f);
    }

    // 模块自己（import std.io; 的 io）
    fn module(self: *Finder, from: []const u8, file: []const u8, text: ?[]const u8) void {
        const name = mem.dupe(self.a, u8, from[(from.last_index_of(".") ?? return) + 1 ..]);
        if (!self.want(name)) return;
        const key = self.prog.key_of(file);
        for h in self.have { if (h.file == key and h.imp.items.len == 0 and !h.imp.glob) return; } // import 过了
        if (!self.seen.put(self.a, fmt.alloc_print(self.a, $"{key}:"))) return;
        const lines = LineIndex.init(self.a, text ?? self.outline(file).text);
        const docs = if (doc.module_doc(self.a, &lines)) |d| d.markdown(self.a) else "";
        self.out.push(self.a, .{
            .name, .kind = .module, .module = from, .write = name, .edit = self.line($"import {from};"), .params = null,
            .docs, .file
        });
    }

    fn line(self: *Finder, s: fmt.Interp) Put {
        return whereabouts.import_line(self.a, self.text, fmt.alloc_print(self.a, s));
    }

    // 模块 from 里的 f 在代码里怎么写、补哪条 import
    fn place(self: *Finder, f: *Found, by_name: bool, from: []const u8, file: []const u8) void {
        const key = self.prog.key_of(file);
        for h in self.have {
            if (h.file != key or h.imp.glob) continue;
            f.used = true;
            if (h.imp.items.len == 0) { // 整个 import 了：带着模块名写
                f.write = fmt.alloc_print(self.a, $"{import_paths.bound(h.imp)}.{f.name}");
                return;
            }
            const at = whereabouts.list_end(self.text, h.imp.items[^1].span.end) ?? continue;
            f.edit = .{ .begin = at, .end = at, .text = fmt.alloc_print(self.a, $", {f.name}") };
            return;
        }
        if (by_name) {
            f.edit = self.line($"import {from}.{{{f.name}}};");
            return;
        }
        f.write = fmt.alloc_print(self.a, $"{from[(if (from.last_index_of(".")) |i| i + 1 else 0)..]}.{f.name}");
        f.edit = self.line($"import {from};");
    }
};

/// 从 unit 这个文件够得着、还没 import 的名字里 want 要的。text 是文件现在的文字（改动的位置照它）。
/// 调的人拿着会话的锁：装模块那层的缓存（列过的文件夹、路径的键）、kept 会添东西
pub fn find(
    a: mem.Allocator, program: *const load.Program, unit: u32, text: []const u8, kept: *Outlines,
    want: Fn([]const u8) bool
) []Found {
    var f = searching(a, program, unit, text, kept, want);
    f.own_package();
    f.others();
    return f.out.items;
}

/// 正写着 fmt.，fmt 还没 import：叫 name 的那个模块里 pub 的名字，写的就是名字自己、补的都是 import 那个模块的一条。
/// 几个包里都有叫这个的，自己包的在前、std.core 的在标准库别处的前面；没有这样的模块是空的
pub fn inside(
    a: mem.Allocator, program: *const load.Program, unit: u32, text: []const u8, kept: *Outlines, name: []const u8
) []Found {
    var best: ?Found = null;
    const rank: Fn(*const Found) u32 = |f| => if (f.own) 0 else if (f.module.starts_with("std.core.")) 1 else 2;
    for *m in find(a, program, unit, text, kept, |n| => n == name) {
        if (m.kind != .module or m.file.len == 0) continue;
        if (best) |*b| { if (rank(m) >= rank(b)) continue; }
        best = m.*;
    }
    const at = best ?? return &.{};
    var f = searching(a, program, unit, text, kept, |_| => true);
    f.names(.{ .from = at.module, .file = at.file, .pkg = f.prog.units.items[unit].package }, .own);
    for *x in f.out.items {
        x.write = x.name;
        x.edit = at.edit;
    }
    return f.out.items;
}

fn searching(
    a: mem.Allocator, program: *const load.Program, unit: u32, text: []const u8, kept: *Outlines,
    want: Fn([]const u8) bool
) Finder {
    const prog = #const_cast(program); // 只添缓存
    const u = &prog.units.items[unit];
    @allow(.deinit) // 从 a 分配
    var have: RawList(Have) = .{};
    for d in u.module.decls {
        if (d.data != .import_decl) continue;
        const imp = d.data.import_decl;
        const at = imp.path_span; // 补全把光标处的字换过：光标后面的 import 位置对不上，不往里并
        if (at.end as usize > text.len or text[at.begin..at.end] != u.text[at.begin..at.end]) continue;
        const to = import_paths.find(a, prog, u.package, prog.disk.items[unit], imp.dots, imp.path) ?? continue;
        if (to.file.len != 0) have.push(a, .{ .imp, .file = prog.key_of(to.file) });
    }
    return .{ .a, .prog, .unit, .text, .kept, .want, .have = have.items };
}

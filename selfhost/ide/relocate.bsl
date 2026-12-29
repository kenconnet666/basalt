//*
把一个文件挪到同一个包的别的文件夹（geo.bsl → shapes/geo.bsl），包里别的地方跟着改：

  挪走的：相对的 import（.x、..x）照新的地方重写；以前同一个文件夹里直接看得见的名字、那边 index.bsl 自动导入的，补上 import；
          #embed_file 的相对路径重写；
  原来的文件夹：直接用着它的 pub 名字的文件补一条 import；
  写着 import 它的（连 index.bsl 里的 pub import）：路径换掉，后面的 .{ … }、as 不动。文件名也换了的，用到的模块名跟着换。

怎么写新的路径（build.md 第 2 节）：在自己文件夹里的写 .x，在上一层文件夹里的写 ..x，再远的从包名写起；原来就从包名写起的还从包名写。
做不了的说为什么：别的包、index.bsl（它就是那个文件夹）、按目标分的（x.windows.bsl）、那边已经有同名的文件或者同名的 pub 声明。
改动的位置都照挪以前的，挪走的文件自己的也在里面：先改，再挪。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{HashMap, RawList, Set};
import std.io;
import basalt.syntax.ast;
import basalt.front.checker.{Span};
import basalt.front.load;
import .analysis.{Analysis};
import .rename.{RenameEdit, Renamed, file_rename_edits};

/// to：挪到哪（带 .bsl，绝对路径或者相对当前目录的）。还在原来的文件夹里的是改名
pub fn relocate_edits(an: *const Analysis, a: mem.Allocator, unit: u32, to: []const u8) Renamed {
    const from = io.path.absolute(a, an.path_of(unit)) catch return .{ .why = "its path can't be read" };
    const dest = io.path.absolute(a, to) catch return .{ .why = "the new path can't be read" };
    if (!dest.ends_with(".bsl")) return .{ .why = "a basalt file's name ends with '.bsl'" };
    const old = stem(from);
    const new = stem(dest);
    if (io.path.parent(from) == io.path.parent(dest)) return file_rename_edits(an, a, unit, old, new);
    if (old == "index") return .{ .why = "index.bsl is the folder itself: move the folder" };
    if (new == "index") return .{ .why = "index.bsl is the folder itself: give the file a name of its own" };
    if (old.contains(".") or new.contains("."))
        return .{
            .why = "a file for one target (x.windows.bsl) goes with the others of its module: move them by hand"
        };
    const u = &an.prog.units.items[unit];
    const pkg = &an.prog.packages.items[u.package];
    if (pkg.external) return .{ .why = "it isn't in this package" };
    if (io.exists(io.blocking(), dest))
        return .{ .why = fmt.alloc_print(a, $"there's a file {io.path.file_name(dest)} there already") };
    var r = Relocate{
        .an, .a, .unit, .pkg, .root = io.path.absolute(a, pkg.dir) catch pkg.dir, .text = an.text_of(unit).bytes,
        .from = io.path.parent(from), .to = io.path.parent(dest), .old, .new
    };
    if (r.elsewhere()) return .{ .why = "that folder is in another package: a file can only move inside its own" };
    r.meets_namesake();
    if (r.why.len == 0) r.own_imports();
    if (r.why.len == 0) r.own_names();
    if (r.why.len == 0) r.neighbours();
    if (r.why.len == 0) r.importers();
    if (r.why.len == 0) r.embedded();
    if (r.why.len != 0) return .{ .why = r.why };
    r.edits.items.sort_by(|x, y| => if (x.at.unit == y.at.unit) x.at.begin < y.at.begin else x.at.unit < y.at.unit);
    return .{ .edits = r.edits.items };
}

const Relocate = struct {
    an: *const Analysis,
    @arena a: mem.Allocator,
    unit: u32,
    pkg: *const load.Package,
    root: []const u8, // 包的文件夹
    text: []const u8,
    from: []const u8, // 原来的文件夹
    to: []const u8,
    old: []const u8, // 原来的名字，不带 .bsl
    new: []const u8,
    edits: RawList(RenameEdit) = .{},
    why: []const u8 = "",

    // ---- 路径

    // 新的文件夹往上最近的 package.jsonc 不是这个包的
    fn elsewhere(self: *const Relocate) bool {
        if (!io.path.inside(self.to, self.root)) return true;
        var dir = self.to;
        while (dir.len > self.root.len) : (dir = io.path.parent(dir)) {
            if (io.exists(io.blocking(), io.path.join(self.a, dir, "package.jsonc"))) return true;
        }
        return false;
    }

    // 文件夹 dir 里的文件写 import 怎么指到 target（不带 .bsl；文件夹的 index 就是那个文件夹）；whole：从包名写起
    fn written(self: *Relocate, dir: []const u8, target: []const u8, whole: bool) []const u8 {
        const up = io.path.parent(dir);
        if (!whole) {
            if (below(target, dir)) |x| return dotted(self.a, ".", x);
            if (io.path.inside(up, self.root)) { if (below(target, up)) |x| return dotted(self.a, "..", x); }
        }
        if (self.pkg.implicit) {
            self.why = "it would be more than one folder away from what it imports, and there's no package name to write that with (add a package.jsonc)";
            return "";
        }
        if (target == self.root) return self.pkg.name;
        return dotted(self.a, fmt.alloc_print(self.a, $"{self.pkg.name}."), below(target, self.root) ?? target);
    }

    fn home(self: *const Relocate) []const u8 { return io.path.join(self.a, self.to, self.new); }

    // 一个单元在哪个文件夹：读进来的路径照人写的（可能有 //、..），比以前先规整成和 to、root 一样的
    fn folder(self: *const Relocate, path: []const u8) []const u8 {
        return io.path.parent(io.path.absolute(self.a, path) catch path);
    }

    fn folder_of(self: *const Relocate, unit: u32) []const u8 { return self.folder(self.an.path_of(unit)); }

    // 编出来的程序里，同一个包的、不是 C 头文件的
    fn ours(self: *const Relocate, unit: u32) bool {
        const u = &self.an.prog.units.items[unit];
        return !u.is_c and &self.an.prog.packages.items[u.package] == self.pkg;
    }

    // ---- 各处

    fn meets_namesake(self: *Relocate) void {
        for d in self.an.prog.units.items[self.unit].module.decls {
            const mine = declared(d) ?? continue;
            if (!mine.is_pub) continue;
            for *u in self.an.prog.units.items {
                if (u.is_c or self.folder(u.path) != self.to) continue;
                for e in u.module.decls {
                    const x = declared(e) ?? continue;
                    if (!x.is_pub or x.name != mine.name) continue;
                    self.why = fmt.alloc_print(
                        self.a, $"{io.path.file_name(u.path)} there has a pub '{mine.name}' too"
                    );
                    return;
                }
            }
        }
    }

    // 挪走的文件里相对的 import
    fn own_imports(self: *Relocate) void {
        for d in self.an.prog.units.items[self.unit].module.decls {
            const i = if (d.data is .import_decl x) x else continue;
            if (i.dots == 0 or i.path.len == 0) continue;
            const p = path_text(self.text, i);
            const base = if (i.dots == 1) self.from else io.path.parent(self.from);
            const now = self.written(self.to, io.path.join(self.a, base, i.path.join(self.a, "/")), false);
            if (now != self.text[p.0 as usize .. p.1 as usize]) self.put(self.unit, p.0, p.1, now);
        }
    }

    // 挪走的文件里以前不写 import 就看得见的
    fn own_names(self: *Relocate) void {
        @allow(.deinit) // 从 a 分配（下面几个也是）
        const have = self.bound(self.unit);
        @allow(.deinit)
        const passed = self.passed_on(null);
        var wants = Wants{};
        for *r in self.an.index.refs.items {
            if (r.use.unit != self.unit or r.decl.unit == self.unit or !self.bare(r.use)) continue;
            const word = self.an.span_text(r.use);
            if (have.contains(word)) continue;
            if (r.decl.unit < self.an.prog.units.items.len as u32 and self.shared(r.decl, self.from)) {
                wants.add(self.a, r.decl.unit, word);
            } else if (passed.get(word)) |k| {
                wants.add(self.a, k, word);
            } else if (self.automatic(word)) |line| wants.copy(self.a, line);
        }
        var out: RawList(u8) = .{};
        for line in wants.lines.items { out.append_slice(self.a, line); }
        wants.by_unit.items.sort_by(|x, y| => mem.less(self.an.path_of(x.unit), self.an.path_of(y.unit)));
        for *w in wants.by_unit.items {
            const path = self.an.path_of(w.unit);
            const target = if (stem(path) == "index") self.from else path[0 .. path.len - 4];
            out.append_slice(self.a, self.line(self.to, target, w.names.items));
        }
        self.add_imports(self.unit, out.items);
    }

    // 原来的文件夹里直接用着它的
    fn neighbours(self: *Relocate) void {
        @allow(.deinit)
        const passed = self.passed_on(self.unit);
        var wants = Wants{};
        var last: ?u32 = null;
        @allow(.deinit)
        var have: Set([]const u8) = .{};
        for *r in self.an.index.refs.items {
            if (r.use.unit == self.unit
                    or !self.ours(r.use.unit)
                    or self.folder_of(r.use.unit) != self.from
                    or !self.bare(r.use))
                continue;
            const word = self.an.span_text(r.use);
            const mine = if (r.decl.unit == self.unit) self.shared(r.decl, self.from)
                else r.decl.unit != r.use.unit and passed.contains(word);
            if (!mine) continue;
            if (last != r.use.unit) { last = r.use.unit; have = self.bound(r.use.unit); }
            if (!have.contains(word)) wants.add(self.a, r.use.unit, word);
        }
        for *w in wants.by_unit.items { self.add_imports(w.unit, self.line(self.from, self.home(), w.names.items)); }
    }

    // 写着 import 它的
    fn importers(self: *Relocate) void {
        for *u, k in self.an.prog.units.items, [0 as u32 ..) {
            if (k == self.unit or !self.ours(k)) continue;
            const text = self.an.text_of(k).bytes;
            var renamed = false; // 这个文件里模块名换了
            for d in u.module.decls {
                const i = if (d.data is .import_decl x) x else continue;
                const at = self.segment(k, d) ?? continue; // 路径里指着它的那一段
                const p = path_text(text, i);
                const now = self.written(self.folder(u.path), self.home(), i.dots == 0);
                if (self.why.len != 0) return;
                const names_it = at.end == p.1 and i.items.len == 0 and !i.glob and i.alias.len == 0;
                if (names_it and self.old != self.new) {
                    if (i.is_pub) { // 转出去的名字不变：外面（别的包）照旧
                        self.put(k, p.0, at.end, fmt.alloc_print(self.a, $"{now} as {self.old}"));
                        continue;
                    }
                    renamed = true;
                }
                self.put(k, p.0, at.end, now);
            }
            if (!renamed) continue;
            for *r in self.an.index.refs.items { // geo.area(…) → shape.area(…)
                if (r.use.unit != k or r.kind != .module or r.decl.unit != self.unit or r.decl.end != 0) continue;
                if (self.an.span_text(r.use) == self.old and self.bare(r.use))
                    self.put(k, r.use.begin, r.use.end, self.new);
            }
        }
    }

    // #embed_file("testdata/x.bin")、#gpu_module("shaders/x.bsl")：相对写着它的文件。挪走的文件里的都重写，别处的只管嵌着挪走的这个文件的
    fn embedded(self: *Relocate) void {
        const me = io.path.join(self.a, self.from, fmt.alloc_print(self.a, $"{self.old}.bsl"));
        for *u, k in self.an.prog.units.items, [0 as u32 ..) {
            if (!self.ours(k) or !u.text.contains("#embed_file") and !u.text.contains("#gpu_module")) continue;
            const dir = self.folder(u.path);
            var all: RawList(*ast.Node) = .{};
            for d in u.module.decls { ast.walk(self.a, d, &all); }
            for n in all.items {
                const c = if (n.data is .builtin_call x) x else continue;
                if (!(c.name in .{ "embed_file", "gpu_module" }) or c.args.len != 1 or c.args[0].data != .string_lit)
                    continue;
                const p = c.args[0].data.string_lit;
                if (io.path.is_absolute(p)) continue;
                var whole: []const u8 = io.path.absolute(self.a, io.path.join(self.a, dir, p)) catch continue;
                const same = whole == me;
                if (k != self.unit and !same) continue;
                if (same) whole = fmt.alloc_print(self.a, $"{self.home()}.bsl");
                const at = c.args[0].span;
                const now = io.path.relative(self.a, if (k == self.unit) self.to else dir, whole);
                self.put(k, at.begin, at.end, fmt.alloc_print(self.a, $"\"{now}\""));
            }
        }
    }

    // ---- 小件

    fn put(self: *Relocate, unit: u32, begin: u32, end: u32, text: []const u8) void {
        self.edits.push(self.a, .{ .at = .{ .unit, .begin, .end }, .text });
    }

    // import 路径里指着挪走的文件的那一段
    fn segment(self: *const Relocate, unit: u32, d: *const ast.Node) ?Span {
        for *r in self.an.index.refs.items {
            if (r.use.unit != unit or r.kind != .module or r.decl.unit != self.unit or r.decl.end != 0) continue;
            if (r.use.begin >= d.span.begin and r.use.begin < d.span.end) return r.use;
        }
        return null;
    }

    // 单独写着的名字：不在点后面，也不在 import 里
    fn bare(self: *const Relocate, use: Span) bool {
        const t = self.an.text_of(use.unit).bytes;
        if (use.end as usize > t.len or use.end <= use.begin) return false; // 查询里合成的
        if (use.begin > 0 and t[use.begin as usize - 1] == '.') return false;
        return !in_import(self.an.prog.units.items[use.unit].module, use.begin);
    }

    // decl 是文件夹 dir 里一个文件的顶层 pub 声明（同一个文件夹里不写 import 就看得见）
    fn shared(self: *const Relocate, decl: Span, dir: []const u8) bool {
        if (self.folder_of(decl.unit) != dir) return false;
        for d in self.an.prog.units.items[decl.unit].module.decls {
            const x = declared(d) ?? continue;
            if (x.span.begin == decl.begin) return x.is_pub;
        }
        return false;
    }

    // 原来的文件夹里谁转手了什么名字（pub import ..list.sortable.{Reorder}：旁边的文件不写 import 也看得见）；only 给了就只看那个文件
    fn passed_on(self: *const Relocate, only: ?u32) HashMap([]const u8, u32) {
        var out: HashMap([]const u8, u32) = .{};
        for *u, k in self.an.prog.units.items, [0 as u32 ..) {
            if (if (only) |x| k != x else k == self.unit) continue;
            if (u.is_c or self.folder(u.path) != self.from) continue;
            for d in u.module.decls {
                const i = if (d.data is .import_decl x) x else continue;
                if (!i.is_pub or i.glob or i.path.len == 0) continue;
                for *x in i.items { _ = out.get_or_put(self.a, x.bound(), k); }
                if (i.items.len == 0) _ = out.get_or_put(self.a, if (i.alias.len != 0) i.alias else i.path[^1], k);
            }
        }
        return out;
    }

    // 原来那边（往上直到包根）的 index.bsl 自动导入的、新的地方没有的：抄成一条普通的 import
    fn automatic(self: *Relocate, word: []const u8) ?[]const u8 {
        var dir = self.from;
        while (io.path.inside(dir, self.root)) : (dir = io.path.parent(dir)) {
            if (io.path.inside(self.to, dir)) return null; // 这一层起两边都有
            for *u in self.an.prog.units.items {
                if (!u.is_index or self.folder(u.path) != dir) continue;
                for d in u.module.decls {
                    const i = if (d.data is .import_decl x) x else continue;
                    if (!i.is_auto or i.path.len == 0) continue;
                    const p = path_text(u.text, i);
                    const path = if (i.dots == 0) u.text[p.0 as usize .. p.1 as usize] else self.written(
                        self.to,
                        io.path.join(self.a, if (i.dots == 1) dir else io.path.parent(dir), i.path.join(self.a, "/")),
                        false
                    );
                    for *x in i.items {
                        if (x.bound() != word) continue;
                        const alias = if (x.alias.len != 0) fmt.alloc_print(self.a, $" as {x.alias}") else "";
                        return fmt.alloc_print(self.a, $"import {path}.{{{x.name}{alias}}};\n");
                    }
                    if (i.items.len != 0 or i.glob) continue;
                    if (i.alias == word) return fmt.alloc_print(self.a, $"import {path} as {word};\n");
                    if (i.alias.len == 0 and i.path[^1] == word) return fmt.alloc_print(self.a, $"import {path};\n");
                }
            }
        }
        return null;
    }

    // 这个文件的 import 绑了哪些名字
    fn bound(self: *const Relocate, unit: u32) Set([]const u8) {
        var out: Set([]const u8) = .{};
        for d in self.an.prog.units.items[unit].module.decls {
            const i = if (d.data is .import_decl x) x else continue;
            for *x in i.items { out.put(self.a, x.bound()); }
            if (i.items.len != 0 or i.glob or i.path.len == 0) continue;
            out.put(self.a, if (i.alias.len != 0) i.alias else i.path[^1]);
        }
        return out;
    }

    fn line(self: *Relocate, dir: []const u8, target: []const u8, names: [][]const u8) []const u8 {
        names.sort();
        return fmt.alloc_print(self.a, $"import {self.written(dir, target, false)}.{{{names.join(self.a, ", ")}}};\n");
    }

    // 接在开头那一片 import 后面；一条也没有就放在第一个声明（连着它的注释、属性）前面，空一行
    fn add_imports(self: *Relocate, unit: u32, lines: []const u8) void {
        if (lines.len == 0) return;
        const t = self.an.text_of(unit).bytes;
        const all = self.an.prog.units.items[unit].module.decls;
        var after: ?usize = null;
        for d in all { if (d.data != .import_decl) break; after = d.span.end as usize; }
        if (after) |e| {
            const at = e + (t[e..].index_of_byte('\n') ?? t.len - e);
            const crlf = at > 0 and at <= t.len and t[at - 1] == '\r';
            const end = if (at < t.len) at + 1 else at;
            const text = if (at < t.len) lines else fmt.alloc_print(self.a, $"\n{lines}");
            return self.put(unit, end as u32, end as u32, if (crlf) text.replace(self.a, "\n", "\r\n") else text);
        }
        var at = if (all.len == 0) t.len else all[0].span.begin as usize;
        while (at > 0) { // 紧挨着的注释、属性
            var bol = at - 1;
            while (bol > 0 and t[bol - 1] != '\n') bol -= 1;
            const above = t[bol..at].trim();
            if (above.len == 0 or !(above.starts_with("//") or above.starts_with("@")) or above.starts_with("*//"))
                break;
            at = bol;
        }
        self.put(unit, at as u32, at as u32, fmt.alloc_print(self.a, $"{lines}\n"));
    }
};

// 要补的 import：哪个文件的哪些名字（不重），和整条抄来的
const Wants = struct {
    by_unit: RawList(struct { unit: u32, names: RawList([]const u8) }) = .{},
    lines: RawList([]const u8) = .{},

    fn add(self: *Wants, @arena a: mem.Allocator, unit: u32, name: []const u8) void {
        for *x in self.by_unit.items {
            if (x.unit != unit) continue;
            if (!x.names.items.contains(name)) x.names.push(a, name);
            return;
        }
        self.by_unit.push(a, .{ .unit, .names = .{} });
        self.by_unit.items[^1].names.push(a, name);
    }

    fn copy(self: *Wants, @arena a: mem.Allocator, line: []const u8) void {
        if (!self.lines.items.contains(line)) self.lines.push(a, line);
    }
};

const Declared = struct { name: []const u8, span: ast.Span, is_pub: bool };

fn declared(n: *const ast.Node) ?Declared {
    return switch (n.data) {
        .fn_decl => |f| .{ .name = f.name, .span = f.name_span, .is_pub = f.is_pub },
        .var_decl => |v| if (v.pattern != null) null else .{ .name = v.name, .span = v.name_span, .is_pub = v.is_pub },
        else => null
    };
}

fn in_import(m: ast.Module, at: u32) bool {
    for d in m.decls { if (d.data == .import_decl and at >= d.span.begin and at < d.span.end) return true; }
    return false;
}

// import 里路径写在哪一段：连着前面的点，不连后面的 .{ … }、.*
fn path_text(t: []const u8, i: *const ast.Import) .{ u32, u32 } {
    var begin = i.path_span.begin as usize;
    while (begin > 0 and t[begin - 1] == '.') begin -= 1;
    var at = begin;
    while (at < t.len and t[at] == '.') at += 1;
    for k in [0..i.path.len) {
        if (k != 0) at += 1;
        while (at < t.len and t[at] != '.' and t[at] != ';' and t[at] != ' ' and t[at] != '\n' and t[at] != '\r')
            at += 1;
    }
    return .{ begin as u32, at as u32 };
}

fn stem(path: []const u8) []const u8 {
    const name = io.path.file_name(path);
    return name.strip_suffix(".bsl") ?? name;
}

// target 在文件夹 dir 里时是底下那一截；就是它自己、不在里面是 null
fn below(target: []const u8, dir: []const u8) ?[]const u8 {
    return if (io.path.inside(target, dir) and target.len > dir.len) target[dir.len + 1 ..] else null;
}

fn dotted(@arena a: mem.Allocator, lead: []const u8, path: []const u8) []const u8 {
    return fmt.alloc_print(a, $"{lead}{path.replace(a, "/", ".")}");
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import .analysis;
import .queries.{Fixture};

// 真的改、真的挪，再查一遍整个包：没有错。给 read 那几个文件现在的字，接在一起；做不了的给为什么
test fn moved(
    @arena keep: mem.Allocator, name: []const u8, files: []const [2][]const u8, from: []const u8, to: []const u8,
    read: []const []const u8
) ![]const u8 {
    const gpa = testing.allocator();
    var f = try Fixture.init(gpa, name, files, "main.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    for *d in f.an.w.diags.items {
        if (d.severity == .error_) io.eprintln($"before: {f.an.path_of(d.span.unit)}: {d.message}");
    }
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const edits = switch (relocate_edits(f.an, a, f.unit(from), f.tmp.file(a, to))) {
        .why => |w| return mem.dupe(keep, u8, w),
        .edits => |x| x,
    };
    const fs = io.blocking();
    var k = edits.len;
    while (k > 0) {
        k -= 1;
        const at = edits[k].at;
        const path = f.an.path_of(at.unit);
        const t = try io.read_file(fs, a, path);
        try io.write_file(
            fs, path, fmt.alloc_print(a, $"{t[0 .. at.begin as usize]}{edits[k].text}{t[at.end as usize ..]}")
        );
    }
    try fs.make_path(io.path.parent(f.tmp.file(a, to)));
    try fs.rename(f.tmp.file(a, from), f.tmp.file(a, to));
    var s = analysis.Session.init(gpa);
    defer s.deinit();
    const again = s.analyze(f.tmp.file(a, "main.bsl"));
    defer again.destroy();
    for *d in again.w.diags.items {
        if (d.severity == .error_)
            io.eprintln($"{again.path_of(d.span.unit)}: {d.message}\n{again.text_of(d.span.unit).bytes}");
    }
    try #expect(again.loaded and again.w.errors == 0);
    var out: RawList(u8) = .{};
    for x in read { out.append_slice(a, try io.read_file(fs, a, f.tmp.file(a, x))); }
    return mem.dupe(keep, u8, out.items);
}

const app = [2][]const u8{ "package.jsonc", "{ \"name\": \"app\" }\n" };

test "挪文件：自己相对的 import 重写、直接看得见的名字补 import；原来的邻居补、写着 import 它的换路径，pub import 的也是" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_][2][]const u8{
        app,
        .{ "shapes/index.bsl", "auto import std.core.math;\n\npub import .geo;\npub import .geo.{Box as Crate};\n" },
        .{
            "shapes/geo.bsl",
            "//*\n形状\n*//\nimport .unit;\nimport ..tools.{twice};\npub import ..tools.{Odd};\n\n/// 盒子\npub const Box = struct { w: f32 = one, side: Side = .left, tag: Tag = 1 };\n\npub fn area(b: Box) f32 {\n    return twice(math.pi * b.w * unit.small);\n}\n"
        },
        .{ "shapes/unit.bsl", "pub import ..tools.{Tag};\n\npub const small: f32 = 0.5;\npub const one: f32 = 1;\n" },
        .{
            "shapes/side.bsl",
            "pub const Side = enum { left, right };\nconst odd: Odd = 3;\n\npub fn wide(b: Box) f32 {\n    return area(b) * 2;\n}\n"
        },
        .{
            "tools.bsl",
            "pub const Tag = u8;\npub const Odd = u16;\n\npub fn twice(x: f32) f32 {\n    return x * 2;\n}\n"
        },
        .{
            "main.bsl",
            "import app.shapes.geo.{area};\nimport .shapes.geo as g;\nimport .shapes.side;\nimport .shapes;\n\npub fn main() void {\n    _ = area(.{}) + side.wide(g.Box{}) + shapes.geo.area(shapes.Crate{});\n}\n"
        },
    };
    const got = try moved(a, "relocate", &files, "shapes/geo.bsl", "solid/deep/geo.bsl", &.{
        "solid/deep/geo.bsl", "shapes/index.bsl", "shapes/side.bsl", "main.bsl"
    });
    try #expect(got.contains(
        "import app.shapes.unit;\nimport app.tools.{twice};\npub import app.tools.{Odd};\nimport std.core.math;\nimport app.shapes.side.{Side};\nimport app.shapes.unit.{Tag, one};\n\n/// 盒子\n"
    ));
    try #expect(got.contains("pub import ..solid.deep.geo;\npub import ..solid.deep.geo.{Box as Crate};\n"));
    try #expect(got.contains("import ..solid.deep.geo.{Box, Odd, area};\n\npub const Side"));
    try #expect(got.contains("import app.solid.deep.geo.{area};\nimport .solid.deep.geo as g;\nimport .shapes.side;\n"));
}

test "挪文件：近的写点；文件名也换了，用到的模块名跟着换，转出去的名字不变；#embed_file 的路径" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_][2][]const u8{
        app,
        .{ "text/index.bsl", "pub import .words;\n" },
        .{
            "text/words.bsl",
            "pub const all = #embed_file(\"data/words.txt\");\n\npub fn count() usize {\n    return all.len;\n}\n"
        },
        .{ "text/data/words.txt", "a b" },
        .{ "util/pad.bsl", "pub fn pad() usize {\n    return 1;\n}\n" },
        .{
            "main.bsl",
            "import .text.words;\nimport .text;\n\npub fn main() void {\n    _ = words.count() + text.words.count();\n}\n"
        },
    };
    const got = try moved(a, "relocate-name", &files, "text/words.bsl", "util/dict.bsl", &.{
        "util/dict.bsl", "text/index.bsl", "main.bsl"
    });
    try #expect(got.starts_with("pub const all = #embed_file(\"../text/data/words.txt\");\n"));
    try #expect(got.contains("pub import ..util.dict as words;\n"));
    try #expect(got.ends_with(
        "import .util.dict;\nimport .text;\n\npub fn main() void {\n    _ = dict.count() + text.words.count();\n}\n"
    ));
}

test "挪文件：做不了的说为什么" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_][2][]const u8{
        app,
        .{ "a/index.bsl", "pub import .one;\n" },
        .{ "a/one.bsl", "pub fn go() void {}\n" },
        .{ "b/one.bsl", "pub fn other() void {}\n" },
        .{ "b/two.bsl", "pub fn go() void {}\n" },
        .{ "sub/package.jsonc", "{ \"name\": \"sub\" }\n" },
        .{
            "main.bsl",
            "import .a.one;\nimport .b.two;\nimport .b.one as x;\n\npub fn main() void {\n    one.go();\n    two.go();\n    x.other();\n}\n"
        },
    };
    const why: Fn([]const u8, []const u8) []const u8 = |from, to| => moved(
        a,
        "relocate-why",
        &files,
        from,
        to,
        &.{}
    ) catch "failed";
    try #expect(why("a/one.bsl", "b/one.bsl") == "there's a file one.bsl there already");
    try #expect(why("a/one.bsl", "b/three.bsl") == "two.bsl there has a pub 'go' too");
    try #expect(why("a/index.bsl", "b/index.bsl").starts_with("index.bsl is the folder itself"));
    try #expect(why("a/one.bsl", "sub/one.bsl").starts_with("that folder is in another package"));
    try #expect(why("a/one.bsl", "b/one.txt").starts_with("a basalt file's name ends with"));
}

//*
把一个文件挪到同一个包的别的文件夹（geo.bsl → shapes/geo.bsl），包里别的地方跟着改：

  挪走的：相对的 import（.x、..x）照新的地方重写；以前同一个文件夹里直接看得见的名字、那边 index.bsl 自动导入的，补上 import；
          #embed_file 的相对路径重写；
  原来的文件夹：直接用着它的 pub 名字的文件补一条 import；
  写着 import 它的（连 index.bsl 里的 pub import）：路径换掉，后面的 .{ … }、as 不动。文件名也换了的，用到的模块名跟着换。

怎么写新的路径（build.md 第 2 节）：在自己文件夹里的写 .x，在上一层文件夹里的写 ..x，再远的从包名写起；原来就从包名写起的还从包名写。
做不了的说为什么：别的包、index.bsl（它就是那个文件夹）、按目标分的（x.windows.bsl）、那边已经有同名的文件或者同名的 pub 声明。
改动的位置都照挪以前的，挪走的文件自己的也在里面：先改，再挪。

整个文件夹（relocate_folder_edits，挪地方、改名都是它）：一起挪的互相看得见的不变，要改的是写着它的路径——别处 import 它里面的、它里面写到
外面去的、嵌进来的文件；原来上面几层的 index.bsl 自动导入的名字，里面用着的补一条 import。只换了文件夹的名字时，用着模块名的地方跟着换。
*//

import std.core.mem;
import std.core.fmt;
import std.core.text.{ascii};
import std.core.collections.{HashMap, RawList, Set};
import std.io;
import basalt.syntax.ast;
import basalt.syntax.doc;
import basalt.front.checker.{Span};
import basalt.front.load;
import basalt.syntax.lexer.{Diags, has_word};
import basalt.syntax.parser;
import .analysis.{Analysis};
import .rename.{LooseFile, RenameEdit, Renamed, file_rename_edits};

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

// 编出来的、点开头的文件夹不进去（不看 .gitignore：整个项目放在被忽略的地方时就什么也看不到了）
fn built(e: io.WalkEntry) bool {
    const name = io.path.file_name(e.path);
    return e.is_dir and (name.starts_with(".") or name in .{ "basalt-out", "node_modules" });
}

/// 文件夹里随便一个 basalt 文件（有 index.bsl 就是它）：装进来分析用；没有是 null
pub fn source_in(a: mem.Allocator, dir: []const u8) ?[]const u8 {
    const fs = io.blocking();
    const index = io.path.join(a, dir, "index.bsl");
    if (io.exists(fs, index)) return index;
    const files = io.walk(fs, a, dir, built) catch return null;
    for f in files { if (f.ends_with(".bsl")) return io.path.join(a, dir, f); }
    return null;
}

/// 挪文件夹要改哪些：装进来的单元里的，和没装进来的文件（给别的系统的）里的；why 不空是做不了
pub const MovedFolder = struct { why: []const u8 = "", edits: []RenameEdit = &.{}, loose: []const LooseFile = &.{} };

/// 整个文件夹 dir 挪成 to（两个都是文件夹的路径）；同一个上层里的是改名
pub fn relocate_folder_edits(an: *const Analysis, a: mem.Allocator, dir: []const u8, to: []const u8) MovedFolder {
    const from = io.path.absolute(a, dir) catch return .{ .why = "its path can't be read" };
    const dest = io.path.absolute(a, to) catch return .{ .why = "the new path can't be read" };
    if (from == dest) return .{};
    if (io.path.inside(dest, from)) return .{ .why = "a folder can't go inside itself" };
    const fs = io.blocking();
    if (io.exists(fs, dest))
        return .{ .why = fmt.alloc_print(a, $"there's a {io.path.file_name(dest)} there already") };
    if (io.exists(fs, io.path.join(a, from, "package.jsonc")))
        return .{
            .why = "it's a package of its own: the packages that depend on it say where it is in their package.jsonc"
        };
    const name = io.path.file_name(dest);
    if (!(ascii.is_ident_start(name[0]) and name.all(ascii.is_ident)))
        return .{ .why = fmt.alloc_print(a, $"'{name}' can't be written in an import") };
    var unit: ?u32 = null;
    for *u, k in an.prog.units.items, [0 as u32 ..) {
        const at = io.path.absolute(a, u.path) catch continue;
        if (!u.is_c and io.path.inside(at, from)) { unit = k; break; }
    }
    if (unit == null) return .{}; // 里面没有代码
    const pkg = &an.prog.packages.items[an.prog.units.items[unit].package];
    if (pkg.external) return .{ .why = "it isn't in this package" };
    var r = Relocate{
        .an, .a, .unit, .pkg, .root = io.path.absolute(a, pkg.dir) catch pkg.dir, .text = "", .from, .to = dest,
        .old = io.path.file_name(from), .new = name
    };
    if (from == r.root) return .{ .why = "it's the package itself" };
    if (r.elsewhere()) return .{ .why = "that folder is in another package: a folder can only move inside its own" };
    for *u, k in an.prog.units.items, [0 as u32 ..) {
        if (!r.ours(k)) continue;
        r.folder_imports(k, r.folder(u.path), an.text_of(k).bytes, u.module);
        if (r.inside(r.folder(u.path))) r.folder_autos(k);
        r.folder_embedded(k, r.folder(u.path), u.text, u.module);
        if (r.why.len != 0) return .{ .why = r.why };
    }
    const loose = r.unread();
    if (r.why.len != 0) return .{ .why = r.why };
    r.edits.items.sort_by(|x, y| => if (x.at.unit == y.at.unit) x.at.begin < y.at.begin else x.at.unit < y.at.unit);
    return .{ .edits = r.edits.items, .loose };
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
        if (unit as usize >= self.an.prog.units.items.len) return false; // 内建的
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
        const have = self.bound(self.an.prog.units.items[self.unit].module);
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
            if (last != r.use.unit) {
                last = r.use.unit;
                have = self.bound(self.an.prog.units.items[r.use.unit].module);
            }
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
                    // 转出去的名字不变：外面（别的包）照旧；新名字在这个文件里已经有别的意思的也留着旧的
                    if (i.is_pub or has_word(text, self.new)) {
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
            for x in embeds(self.a, u.module) {
                const p = x.data.string_lit;
                var whole: []const u8 = io.path.absolute(self.a, io.path.join(self.a, dir, p)) catch continue;
                const same = whole == me;
                if (k != self.unit and !same) continue;
                if (same) whole = fmt.alloc_print(self.a, $"{self.home()}.bsl");
                const at = x.span;
                const now = io.path.relative(self.a, if (k == self.unit) self.to else dir, whole);
                self.put(k, at.begin, at.end, fmt.alloc_print(self.a, $"\"{now}\""));
            }
        }
    }

    // ---- 整个文件夹（from 是它，to 是它要去的地方）

    fn inside(self: *const Relocate, path: []const u8) bool {
        return path == self.from or io.path.inside(path, self.from);
    }

    // 一个路径挪完以后在哪
    fn after_move(self: *const Relocate, path: []const u8) []const u8 {
        return if (self.inside(path)) fmt.alloc_print(self.a, $"{self.to}{path[self.from.len..]}") else path;
    }

    // 文件夹 dir 里的一条 import 指到哪（不带 .bsl）；别的包的是 null
    fn aimed(self: *const Relocate, dir: []const u8, i: *const ast.Import) ?[]const u8 {
        const path = i.path.join(self.a, "/");
        if (i.dots != 0) return io.path.join(self.a, if (i.dots == 1) dir else io.path.parent(dir), path);
        const own = self.pkg.name.replace(self.a, ".", "/");
        if (self.pkg.implicit) return null;
        if (path == own) return self.root;
        return if (path.strip_prefix(fmt.alloc_print(self.a, $"{own}/"))) |x| io.path.join(self.a, self.root, x)
            else null;
    }

    // 一个文件里的 import：指进来的、从里面指出去的。unit 是 no_unit 的没装进来，没有引用表：模块换了名字的写成 as 旧名字
    fn folder_imports(self: *Relocate, unit: u32, dir: []const u8, t: []const u8, m: ast.Module) void {
        const here = self.inside(dir);
        var renamed = false;
        for d in m.decls {
            const i = if (d.data is .import_decl x) x else continue;
            if (i.path.len == 0) continue;
            const target = self.aimed(dir, i) ?? continue;
            const hits = self.inside(target);
            if (!hits and !here) continue;
            if (hits and here and i.dots != 0 and target != self.from) continue; // 一起挪的，相对的写法照旧
            if (!hits and i.dots == 0) continue; // 从包名写起指到外面的照旧
            const p = path_text(t, i);
            var now = self.written(self.after_move(dir), self.after_move(target), i.dots == 0);
            if (self.why.len != 0) return;
            const names_it = target == self.from and i.items.len == 0 and !i.glob and i.alias.len == 0;
            if (names_it and self.old != self.new) {
                // 转出去的名字不变；新名字在这个文件里已经有别的意思（参数也叫 deep）的留着旧的
                if (i.is_pub or i.is_auto or unit == load.no_unit or has_word(t, self.new))
                    now = fmt.alloc_print(self.a, $"{now} as {self.old}")
                else renamed = true;
            }
            if (now != t[p.0 as usize .. p.1 as usize]) self.put(unit, p.0, p.1, now);
        }
        if (renamed) for *r in self.an.index.refs.items { // shapes.area(…) → solids.area(…)
            if (r.use.unit != unit or r.kind != .module or r.decl.end != 0 or !self.ours(r.decl.unit)) continue;
            if (self.folder_of(r.decl.unit) != self.from or !self.an.prog.units.items[r.decl.unit].is_index) continue;
            if (self.an.span_text(r.use) == self.old and self.bare(r.use))
                self.put(unit, r.use.begin, r.use.end, self.new);
        };
    }

    // 里面的文件用着的、原来上面几层的 index.bsl 自动导入的名字
    fn folder_autos(self: *Relocate, unit: u32) void {
        @allow(.deinit)
        const have = self.bound(self.an.prog.units.items[unit].module);
        const dir = self.folder_of(unit);
        var wants = Wants{};
        for *r in self.an.index.refs.items {
            if (r.use.unit != unit or r.decl.unit == unit or !self.bare(r.use)) continue;
            const word = self.an.span_text(r.use);
            if (have.contains(word) or r.decl.unit < self.an.prog.units.items.len as u32 and self.shared(r.decl, dir))
                continue;
            if (self.auto_line(word, dir, self.from, dir) != null) continue; // 里面自己的 index.bsl 就导入了
            if (self.auto_line(word, io.path.parent(self.from), null, self.after_move(dir))) |line|
                wants.copy(self.a, line);
        }
        var out: RawList(u8) = .{};
        for line in wants.lines.items { out.append_slice(self.a, line); }
        self.add_imports(unit, out.items);
    }

    fn folder_embedded(self: *Relocate, unit: u32, dir: []const u8, t: []const u8, m: ast.Module) void {
        if (!t.contains("#embed_file") and !t.contains("#gpu_module")) return;
        for at in embeds(self.a, m) {
            const p = at.data.string_lit;
            const whole = io.path.absolute(self.a, io.path.join(self.a, dir, p)) catch continue;
            if (self.inside(whole) == self.inside(dir)) continue; // 一起挪，或者都不挪
            const now = io.path.relative(self.a, self.after_move(dir), self.after_move(whole));
            self.put(unit, at.span.begin, at.span.end, fmt.alloc_print(self.a, $"\"{now}\""));
        }
    }

    // 没装进来的文件用着的、原来上面几层自动导入的名字：没有引用表，按字找
    fn loose_autos(self: *Relocate, dir: []const u8, t: []const u8, m: ast.Module) void {
        @allow(.deinit)
        const have = self.bound(m);
        var out: RawList(u8) = .{};
        var up = io.path.parent(self.from);
        while (io.path.inside(up, self.root) and !io.path.inside(self.to, up)) : (up = io.path.parent(up)) {
            for *u in self.an.prog.units.items {
                if (!u.is_index or self.folder(u.path) != up) continue;
                for word in auto_names(self.a, u.module) {
                    if (have.contains(word)
                            or !has_word(t, word)
                            or m.decls.any(|d| => (declared(d) ?? return false).name == word))
                        continue;
                    if (self.auto_line(word, dir, self.from, dir) != null) continue;
                    if (self.auto_line(word, up, null, self.after_move(dir))) |line| {
                        if (!out.items.contains(line)) out.append_slice(self.a, line);
                    }
                }
            }
        }
        self.add_imports_to(load.no_unit, t, m, out.items);
    }

    // 包里没装进来的文件（给别的系统的 x.linux.bsl）：一样改，只是没有引用表
    fn unread(self: *Relocate) []const LooseFile {
        var out: RawList(LooseFile) = .{};
        var seen: Set([]const u8) = .{};
        defer seen.deinit(self.a);
        for *u in self.an.prog.units.items { seen.put(self.a, io.path.absolute(self.a, u.path) catch u.path); }
        const fs = io.blocking();
        const files = io.walk(fs, self.a, self.root, built) catch return &.{};
        for rel in files {
            if (!rel.ends_with(".bsl")) continue;
            const path = io.path.join(self.a, self.root, rel);
            if (seen.contains(path) or !self.owned(path)) continue;
            const t = io.read_file(fs, self.a, path) catch continue;
            var diags = Diags{ .a = self.a };
            const m = parser.parse(self.a, t, &diags);
            const dir = io.path.parent(path);
            const before = self.edits.items.len;
            self.folder_imports(load.no_unit, dir, t, m);
            if (self.inside(dir)) self.loose_autos(dir, t, m);
            self.folder_embedded(load.no_unit, dir, t, m);
            const mine = mem.dupe(self.a, RenameEdit, self.edits.items[before..]);
            self.edits.items = self.edits.items[0..before];
            if (mine.len != 0) out.push(self.a, .{ .path, .text = t, .edits = mine });
        }
        return out.items;
    }

    // path 往上最近的 package.jsonc 是这个包的
    fn owned(self: *const Relocate, path: []const u8) bool {
        var dir = io.path.parent(path);
        while (dir.len > self.root.len) : (dir = io.path.parent(dir)) {
            if (io.exists(io.blocking(), io.path.join(self.a, dir, "package.jsonc"))) return false;
        }
        return true;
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
        return self.auto_line(word, self.from, null, self.to);
    }

    // 从 dir 往上（到 top，不给是到两边都有的那一层）的 index.bsl 里自动导入 word 的那一条，写成放在 home 里的样子
    fn auto_line(self: *Relocate, word: []const u8, from: []const u8, top: ?[]const u8, home: []const u8) ?[]const u8 {
        var dir = from;
        while (io.path.inside(dir, top ?? self.root)) : (dir = io.path.parent(dir)) {
            if (top == null and io.path.inside(self.to, dir)) return null; // 这一层起两边都有
            for *u in self.an.prog.units.items {
                if (!u.is_index or self.folder(u.path) != dir) continue;
                for d in u.module.decls {
                    const i = if (d.data is .import_decl x) x else continue;
                    if (!i.is_auto or i.path.len == 0) continue;
                    const p = path_text(u.text, i);
                    const path = if (i.dots == 0) u.text[p.0 as usize .. p.1 as usize] else self.written(
                        home,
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
    fn bound(self: *const Relocate, m: ast.Module) Set([]const u8) {
        var out: Set([]const u8) = .{};
        for d in m.decls {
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
        self.add_imports_to(unit, self.an.text_of(unit).bytes, self.an.prog.units.items[unit].module, lines);
    }

    fn add_imports_to(self: *Relocate, unit: u32, t: []const u8, m: ast.Module, lines: []const u8) void {
        if (lines.len == 0) return;
        const all = m.decls;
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
            if (above.len == 0 or !(above.starts_with("//") or doc.attributes_only(above)) or above.starts_with("*//"))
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

// 一个 index.bsl 自动导入了哪些名字
fn auto_names(@arena a: mem.Allocator, m: ast.Module) []const []const u8 {
    var out: RawList([]const u8) = .{};
    for d in m.decls {
        const i = if (d.data is .import_decl x) x else continue;
        if (!i.is_auto or i.path.len == 0) continue;
        for *x in i.items { out.push(a, x.bound()); }
        if (i.items.len == 0 and !i.glob) out.push(a, if (i.alias.len != 0) i.alias else i.path[^1]);
    }
    return out.items;
}

// 写着相对路径的 #embed_file("…")、#gpu_module("…")：那几段文字
fn embeds(@arena a: mem.Allocator, m: ast.Module) []const *ast.Node {
    var all: RawList(*ast.Node) = .{};
    for d in m.decls { ast.walk(a, d, &all); }
    var out: RawList(*ast.Node) = .{};
    for n in all.items {
        const c = if (n.data is .builtin_call x) x else continue;
        if (!(c.name in .{ "embed_file", "gpu_module" }) or c.args.len != 1 or c.args[0].data != .string_lit) continue;
        if (!io.path.is_absolute(c.args[0].data.string_lit)) out.push(a, c.args[0]);
    }
    return out.items;
}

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
import builtin;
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
    const fs = io.blocking();
    var edits: []const RenameEdit = &.{};
    if (from.ends_with(".bsl")) {
        edits = switch (relocate_edits(f.an, a, f.unit(from), f.tmp.file(a, to))) {
            .why => |w| return mem.dupe(keep, u8, w),
            .edits => |x| x,
        };
    } else {
        const got = relocate_folder_edits(f.an, a, f.tmp.file(a, from), f.tmp.file(a, to));
        if (got.why.len != 0) return mem.dupe(keep, u8, got.why);
        edits = got.edits;
        for *x in got.loose { try io.write_file(fs, x.path, applied(a, x)); }
    }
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

test fn applied(a: mem.Allocator, x: *const LooseFile) []const u8 {
    var out = x.text;
    var k = x.edits.len;
    while (k > 0) {
        k -= 1;
        const at = x.edits[k].at;
        out = fmt.alloc_print(a, $"{out[0 .. at.begin as usize]}{x.edits[k].text}{out[at.end as usize ..]}");
    }
    return out;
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

test "挪整个文件夹：里面互相的不变；别处写着它的、它写到外面的跟着改；上层自动导入的补上；改名连模块名一起换" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_][2][]const u8{
        app,
        .{ "draw/index.bsl", "auto import std.core.math;\nauto import .shapes;\n" },
        .{ "draw/shapes/index.bsl", "pub import .geo.{area};\npub import .deep.ring;\n" },
        .{
            "draw/shapes/geo.bsl",
            "import ..tone.{Tone};\nimport app.draw.shapes.deep.ring;\nimport app.tools.{twice};\n\npub const Box = struct { w: f32, tone: Tone = .dark };\n\npub fn area(b: Box) f32 {\n    return twice(b.w) * math.pi as f32 + ring.width;\n}\n"
        },
        .{
            "draw/shapes/deep/ring.bsl",
            "import ..geo.{Box};\n\npub const width: f32 = 2;\npub const text = #embed_file(\"../../words.txt\");\npub const inner = #embed_file(\"../here.txt\");\n\npub fn unit() Box {\n    return .{ .w = 1 };\n}\n"
        },
        .{ "draw/shapes/here.txt", "in" },
        .{ "draw/words.txt", "a b" },
        .{
            "draw/tone.bsl",
            "pub const Tone = enum { dark, light };\n\npub fn mean() f32 {\n    return shapes.area(.{ .w = 3 });\n}\n"
        },
        .{ "tools.bsl", "pub fn twice(x: f32) f32 {\n    return x * 2;\n}\n" },
        .{
            "main.bsl",
            "import .draw.shapes;\nimport .draw.shapes.geo.{Box};\nimport .draw.tone;\n\npub fn main() void {\n    const b = Box{ .w = 2 };\n    _ = shapes.area(b) + shapes.ring.unit().w + tone.mean();\n}\n"
        },
    };
    const read = [_][]const u8{
        "solid/geo.bsl", "solid/deep/ring.bsl", "solid/index.bsl", "draw/index.bsl", "main.bsl"
    };
    const got = try moved(a, "relocate-folder", &files, "draw/shapes", "solid", &read);
    try #expect(got.starts_with(
        "import ..draw.tone.{Tone};\nimport app.solid.deep.ring;\nimport app.tools.{twice};\nimport std.core.math;\n"
    ));
    try #expect(got.contains("import ..geo.{Box};\n\npub const width: f32 = 2;\npub const text = #embed_file(\"../../draw/words.txt\");\npub const inner = #embed_file(\"../here.txt\");\n"));
    try #expect(got.contains("pub import .geo.{area};\npub import .deep.ring;\n"));
    try #expect(got.contains("auto import std.core.math;\nauto import ..solid as shapes;\n"));
    try #expect(got.contains("import .solid;\nimport .solid.geo.{Box};\nimport .draw.tone;\n"));
    try #expect(got.contains("_ = solid.area(b) + solid.ring.unit().w + tone.mean();"));
    const same = try moved(a, "relocate-folder-in", &files, "draw/shapes", "draw/kinds/shapes", &.{"main.bsl"});
    try #expect(same.contains("import .draw.kinds.shapes;\nimport .draw.kinds.shapes.geo.{Box};\n"));
    try #expect(same.contains("_ = shapes.area(b)"));
}

test "挪整个文件夹：给别的系统的文件没装进来，一样改" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const here = if (builtin.os == .windows) "windows" else "linux";
    const there = if (builtin.os == .windows) "linux" else "windows";
    const files = [_][2][]const u8{
        app,
        .{ "sys/index.bsl", "auto import std.core.math;\n" },
        .{ fmt.alloc_print(a, $"sys/net/os.{here}.bsl"), "pub fn open() i32 {\n    return 1;\n}\n" },
        .{
            fmt.alloc_print(a, $"sys/net/os.{there}.bsl"),
            "import ..tools.{twice};\n\npub fn open() i32 {\n    return twice(math.max(1, 2));\n}\n"
        },
        .{ "sys/net/index.bsl", "pub import .os.{open};\n" },
        .{ "sys/tools.bsl", "pub fn twice(x: i32) i32 {\n    return x * 2;\n}\n" },
        .{ fmt.alloc_print(a, $"other/os.{here}.bsl"), "pub fn go() void {}\n" },
        .{
            fmt.alloc_print(a, $"other/os.{there}.bsl"),
            "import app.sys.net;\n\npub fn go() void {\n    _ = net.open();\n}\n"
        },
        .{
            "main.bsl",
            "import .sys.net;\nimport .other.os;\n\npub fn main() void {\n    os.go();\n    _ = net.open();\n}\n"
        },
    };
    const got = try moved(a, "relocate-folder-loose", &files, "sys/net", "wire", &.{
        fmt.alloc_print(a, $"wire/os.{there}.bsl"), fmt.alloc_print(a, $"other/os.{there}.bsl"), "main.bsl"
    });
    try #expect(got.starts_with("import ..sys.tools.{twice};\nimport std.core.math;\n\npub fn open()"));
    try #expect(got.contains("import app.wire as net;\n\npub fn go()")
        and got.contains("import .wire;\nimport .other.os;\n"));
}

test "挪整个文件夹：做不了的说为什么；没人 import 的文件照样改得到" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_][2][]const u8{
        app,
        .{ "a/one.bsl", "pub fn go() void {}\n" },
        .{ "b/two.bsl", "pub fn go() void {}\n" },
        .{ "other/lost.bsl", "import app.a.one;\n\npub fn go() void {\n    one.go();\n}\n" }, // 没人 import 的照样改得到
        .{ "sub/package.jsonc", "{ \"name\": \"sub\" }\n" },
        .{ "main.bsl", "import .a.one;\nimport .b.two;\n\npub fn main() void {\n    one.go();\n    two.go();\n}\n" },
    };
    const why: Fn([]const u8, []const u8) []const u8 = |from, to| => moved(
        a,
        "relocate-folder-why",
        &files,
        from,
        to,
        &.{}
    )
        catch "failed";
    try #expect(why("a", "b") == "there's a b there already");
    try #expect(why("a", "a/in") == "a folder can't go inside itself");
    try #expect(why("a", "sub/a").starts_with("that folder is in another package"));
    try #expect(why("a", "two words").starts_with("'two words' can't be written in an import"));
    try #expect((try moved(
        a,
        "relocate-folder-lost",
        &files,
        "a",
        "z",
        &.{"other/lost.bsl"}
    )).starts_with("import app.z.one;"));
    try #expect(why("sub", "c").starts_with("it's a package of its own"));
}

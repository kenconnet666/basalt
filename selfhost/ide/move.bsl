//*
重构：把顶层的声明挪到同一个文件夹里的另一个文件（同 TypeScript 的 Move to a new file / Move to file）。
编辑器里光标在一个声明的名字上时给“挪到新文件”；命令行和 MCP 一次能挪几个、也能挪进已有的文件（`move_names`）。

同一个文件夹里 pub 的名字不写 import 就看得见（build.md 第 1 节），所以别的地方大多不用动：
  挪走的：连着上面的注释、属性；别处用着它就写成 pub；它用到的 import 抄过去（点名的只抄用到的那几个，那边已经有的不抄）；
  原来的文件：它用到的、只有这个文件看得见的声明写成 pub；只有它用的 import 去掉；
  从别的文件夹里经原来的文件用它的（import app.geo.{Vec};、geo.Vec）：原来的文件里留一条 pub import .vec.{Vec};，那边不用改。
拿不准的不做、说为什么：名字要写成 pub、文件夹里别的文件已经有同名的 pub；那边已经有这个名字；按目标分的文件（x.windows.bsl）；
写在一行里的几个声明。
*//

import std.core.mem;
import std.core.fmt;
import std.core.text.{Nearest};
import std.core.collections.{RawList, Set};
import std.io;
import basalt.syntax.ast;
import basalt.syntax.doc;
import basalt.syntax.lexer;
import basalt.front.checker.{Span};
import .actions.{Change};
import .analysis.{Analysis};
import .rename.{RenameEdit};

/// 一起新建的文件
pub const NewFile = struct { path: []const u8, text: []const u8 };

/// 挪几个声明的结果：挪不了时 why 说为什么
pub const MovedNames = struct {
    why: []const u8 = "",
    names: []const []const u8 = &.{}, // 挪走的，照文件里的先后
    edits: []const RenameEdit = &.{},
    create: ?NewFile = null, // 那边还没有这个文件
    reexported: bool = false // 原来的文件里留了一条 pub import
};

/// 光标在一个声明的名字上：挪到以它起名的新文件
pub fn move_action(an: *const Analysis, a: mem.Allocator, unit: u32, at: u32, out: *RawList(Change)) void {
    var m = Move{ .an, .a, .unit, .text = an.text_of(unit).bytes };
    for d in m.decls() {
        const x = named(d) ?? continue;
        if (at < x.name_span.begin or at > x.name_span.end) continue;
        if (!m.pick(d, d)) return;
        m.file = m.fresh_file(snake(a, x.name));
        const r = m.plan();
        if (r.why.len != 0) return;
        out.push(a, .{
            .title = fmt.alloc_print(a, $"Move '{x.name}' to a new file '{m.file}.bsl'"),
            .kind = "refactor.move",
            .edits = r.edits,
            .create = r.create
        });
        return;
    }
}

/// 把几个声明挪到 to（同一个文件夹里的 .bsl，绝对路径；还没有就新建）。names 的一项是一个名字，或者 a..b：文件里从 a 到 b 的都挪
pub fn move_names(
    an: *const Analysis, a: mem.Allocator, unit: u32, names: []const []const u8, to: []const u8
) MovedNames {
    var m = Move{ .an, .a, .unit, .text = an.text_of(unit).bytes };
    if (names.len == 0) return .{ .why = "no names are given" };
    if (io.path.parent(to) != m.folder())
        return .{ .why = "declarations can only be moved to a file in the same folder (then move that file)" };
    m.file = io.path.file_name(to).strip_suffix(".bsl") ?? return .{ .why = "the new place isn't a .bsl file" };
    for u in [0..an.unit_count()) { if (an.path_of(u as u32) == to) m.into = u as u32; }
    if (m.into == unit) return .{ .why = "they are in that file already" };
    if (m.into == null and io.exists(io.blocking(), to))
        return .{ .why = fmt.alloc_print(a, $"{m.file}.bsl isn't part of this package's build here") };
    if (m.file.index_of(".") != null or lexer.keyword_kind(m.file) != .identifier)
        return .{ .why = fmt.alloc_print(a, $"'{m.file}' can't be imported by name") };
    for name in names {
        const dots = name.index_of("..");
        const first = m.find(if (dots) |k| name[0..k] else name) ?? return .{ .why = m.why };
        const last = if (dots) |k| m.find(name[k + 2 ..]) ?? return .{ .why = m.why } else first;
        if (last.span.begin < first.span.begin)
            return .{ .why = fmt.alloc_print(a, $"in '{name}' the second one comes first") };
        if (!m.pick(first, last)) return .{ .why = m.why };
    }
    return m.plan();
}

// 顶层的一个有名字的声明
const Named = struct { name: []const u8, name_span: ast.Span, is_pub: bool, attrs: []const ast.Attr, bound_here: bool };

// bound_here：离不开这个文件的写法（main、extern、只给测试用的）——两边都用着它时挪不了
fn any_named(n: *const ast.Node) ?Named {
    return switch (n.data) {
        .fn_decl => |f| .{ .name = f.name, .name_span = f.name_span, .is_pub = f.is_pub, .attrs = f.attrs,
            .bound_here = f.is_extern or f.is_test or f.name == "main" },
        .var_decl => |v| if (v.pattern != null) null
            else .{ .name = v.name, .name_span = v.name_span, .is_pub = v.is_pub, .attrs = v.attrs,
                .bound_here = v.is_extern or v.is_test },
        else => null
    };
}

fn named(n: *const ast.Node) ?Named {
    const x = any_named(n) ?? return null;
    return if (x.bound_here) null else x;
}

const Piece = struct { begin: u32, end: u32 };

const Move = struct {
    an: *const Analysis, a: mem.Allocator, unit: u32, text: []const u8,
    @allow(.deinit) // 都从 a 分配
    pieces: RawList(Piece) = .{}, // 挪走的几段，整行；排好的，挨着的并成一段
    file: []const u8 = "", // 挪到哪个文件，不带 .bsl
    into: ?u32 = null, // 那个文件已经有了
    @allow(.deinit)
    added: RawList([]const u8) = .{}, // 那边多出来的模块级的名字：挪过去的、抄过去的 import 绑的
    why: []const u8 = "", // 挪不了的原因

    fn decls(self: *const Move) []const *ast.Node {
        return self.decls_of(self.unit);
    }

    fn decls_of(self: *const Move, unit: u32) []const *ast.Node {
        return self.an.prog.units.items[unit].module.decls;
    }

    // 文件名，不带 .bsl
    fn path_name(self: *const Move) []const u8 {
        const name = io.path.file_name(self.an.path_of(self.unit));
        return name.strip_suffix(".bsl") ?? name;
    }

    fn folder(self: *const Move) []const u8 {
        return io.path.parent(self.an.path_of(self.unit));
    }

    fn cant(self: *Move, s: fmt.Interp) bool {
        self.why = fmt.alloc_print(self.a, s);
        return false;
    }

    fn find(self: *Move, name: []const u8) ?*const ast.Node {
        var near = Nearest.to(name);
        for d in self.decls() {
            const x = any_named(d) ?? continue;
            if (x.name == name) return d;
            near.offer(x.name);
        }
        const said = if (near.found()) |x| fmt.alloc_print(self.a, $" (did you mean '{x}'?)") else "";
        _ = self.cant($"there is no '{name}' at the top level of {self.path_name()}.bsl{said}");
        return null;
    }

    // 从 first 到 last 的都挪；中间的 import 留下
    fn pick(self: *Move, first: *const ast.Node, last: *const ast.Node) bool {
        if (self.path_name().index_of(".") != null) // geo.windows.bsl：挪出去的只剩一个目标有
            return self.cant($"{self.path_name()}.bsl is one target's version of a module");
        for d in self.decls() {
            if (d.span.begin < first.span.begin or d.span.begin > last.span.begin or d.data == .import_decl) continue;
            const x = any_named(d);
            if (x) |y| if (y.name == "main") return self.cant($"'main' stays where the program starts");
            const from = self.start_of(d, if (x) |y| y.attrs else &.{});
            const to = self.end_of(d);
            if (from == null or to == null) {
                const line = self.an.lines_of(self.unit).line_of(d.span.begin);
                return self.cant($"line {line} has more than one declaration: put each on its own line");
            }
            // 选中的一段里，两个声明之间的分隔线、单独的注释也跟着走
            const n = self.pieces.items.len;
            if (d != first and n != 0 and self.only_comments(self.pieces.items[n - 1].end, from)) {
                self.pieces.items[n - 1].end = to;
            } else {
                self.pieces.push(self.a, .{ .begin = from, .end = to });
            }
        }
        self.pieces.items.sort_by(|p, q| => p.begin < q.begin);
        var k: usize = 0; // 挨着的、点了两遍的并起来
        for p, i in self.pieces.items, [0..) {
            if (i != 0 and p.begin <= self.pieces.items[k].end) {
                self.pieces.items[k].end = #max(self.pieces.items[k].end, p.end);
                continue;
            }
            if (i != 0) k += 1;
            self.pieces.items[k] = p;
        }
        self.pieces.truncate(k + 1);
        return true;
    }

    fn only_comments(self: *const Move, begin: u32, end: u32) bool {
        if (end < begin) return false;
        for line in self.text[begin..end].split("\n") {
            const x = line.trim();
            if (x.len != 0 and !x.starts_with("//")) return false;
        }
        return true;
    }

    fn moving(self: *const Move, at: u32) bool {
        for p in self.pieces.items { if (at >= p.begin and at < p.end) return true; }
        return false;
    }

    // 挑好的几段挪到 self.file：两个文件各改哪里
    fn plan(self: *Move) MovedNames {
        const a = self.a;
        @allow(.deinit) // 都从 a 分配
        var used: Set([]const u8) = .{}; // 挪走的用到的名字
        @allow(.deinit)
        var kept: Set([]const u8) = .{}; // 留下的用到的
        @allow(.deinit)
        var opened: RawList(u32) = .{}; // 前面要补 pub 的地方
        @allow(.deinit)
        var asked: Set(u32) = .{}; // 查过要不要补的成员
        @allow(.deinit)
        var here: Set(u32) = .{}; // 挪走的里面，别处用着的（名字的位置）
        @allow(.deinit)
        var by_path: Set(u32) = .{}; // 经原来的文件用的：别的文件夹里的，同一个文件夹里写明了 import .geo.{Vec}、geo.Vec 的
        @allow(.deinit)
        var back: Set(u32) = .{}; // 留下的里面，挪走的用着的
        for *r in self.an.index.refs.items {
            const same = r.use.unit == self.unit;
            const inside = same and self.moving(r.use.begin);
            if (r.decl.unit == self.unit) {
                const goes = self.moving(r.decl.begin);
                if (goes and !inside) {
                    here.put(a, r.decl.begin);
                    if (!same and self.through_path(r.use)) by_path.put(a, r.decl.begin);
                }
                if (!goes and inside) back.put(a, r.decl.begin);
                // 两边用着对方的类型里不是 pub 的方法、常量：分到两个文件以后要写成 pub
                if (same and goes != inside and !asked.contains(r.decl.begin)) {
                    asked.put(a, r.decl.begin);
                    if (self.hidden_member(r.decl.begin)) |p| opened.push(a, p);
                }
            }
            if (!same or r.use.end > self.text.len as u32) continue;
            if (r.use.begin > 0 and self.text[r.use.begin - 1] == '.') continue; // 点后面的不是从 import 来的
            const word = self.text[r.use.begin..r.use.end];
            if (inside) { used.put(a, word); } else if (!self.in_import(r.use.begin)) { kept.put(a, word); }
        }
        @allow(.deinit) // 交出去
        var edits: RawList(RenameEdit) = .{};
        @allow(.deinit)
        var head: RawList(u8) = .{}; // 那边要添的 import
        @allow(.deinit)
        var plain: RawList([]const u8) = .{}; // 别的文件也有同名的：那边写明要哪一个
        @allow(.deinit)
        var going: RawList([]const u8) = .{};
        @allow(.deinit)
        var again: RawList([]const u8) = .{}; // 原来的文件里还要转出去的
        const exported = self.exported();
        for n in self.decls() {
            if (n.data is .import_decl i) {
                if (!self.share_import(n, i, &used, &kept, &head, &edits)) return .{ .why = self.why };
                continue;
            }
            const y = any_named(n) ?? continue;
            const at = y.name_span.begin;
            const goes = self.moving(at);
            if (goes) {
                going.push(a, y.name);
                self.added.push(a, y.name);
                if (self.into != null and self.held(y.name) != null) {
                    _ = self.cant($"{self.file}.bsl already has a '{y.name}'");
                    return .{ .why = self.why };
                }
                if (by_path.contains(at) or (y.is_pub and exported)) again.push(a, y.name);
            }
            if (!(if (goes) here else back).contains(at)) continue; // 只有自己那边用
            if (y.is_pub) {
                if (!goes and self.taken(y.name)) plain.push(a, y.name);
                continue;
            }
            if (y.bound_here) {
                _ = self.cant($"'{y.name}' is used by what moves and by what stays, and it can't be made pub");
                return .{ .why = self.why };
            }
            if (self.taken(y.name)) {
                _ = self.cant($"'{y.name}' would have to be pub, and another file of this folder has a pub '{y.name}' already: rename one of them first");
                return .{ .why = self.why };
            }
            opened.push(a, self.word_start(n));
        }
        if (plain.items.len != 0) {
            if (self.path_name() == "index") // 文件夹自己的 index.bsl 没有名字能写
                return .{ .why = fmt.alloc_print(
                    a,
                    $"another file of this folder has a pub '{plain.items[0]}' too, and index.bsl can't be named in an import"
                ) };
            for x in plain.items {
                if (self.into == null or self.held(x) == null) continue;
                _ = self.cant($"'{x}' means something else in {self.file}.bsl");
                return .{ .why = self.why };
            }
            head.append_slice(a, fmt.alloc_print(a, $"import .{self.path_name()}.{{{joined(a, plain.items)}}};\n"));
        }
        if (self.misread(going.items)) |x| {
            _ = self.cant($"'{x}' means something else in {self.file}.bsl");
            return .{ .why = self.why };
        }
        if (self.local_clash()) |x| {
            _ = self.cant($"a local '{x}' would shadow the '{x}' of {self.file}.bsl");
            return .{ .why = self.why };
        }
        opened.items.sort();
        for p in opened.items { if (!self.moving(p)) edits.push(a, self.edit(p, p, "pub ")); }
        const line = if (again.items.len == 0) ""
            else fmt.alloc_print(a, $"pub import .{self.file}.{{{joined(a, again.items)}}};\n");
        const top = self.after_imports(self.unit);
        for p, i in self.pieces.items, [0..) {
            // 没有 import 时，转出的那条就写在挪走的第一段原来的地方：和去掉它合成一处改动
            const put = if (i == 0 and top == null and line.len != 0) fmt.alloc_print(a, $"{line}\n") else "";
            var begin = p.begin;
            if (put.len == 0 and p.end == self.text.len as u32 and self.text[0..begin].ends_with("\n\n")) begin -= 1; // 文件末尾不留空行
            edits.push(a, self.edit(begin, p.end, put));
        }
        if (top) |x| if (line.len != 0) edits.push(a, self.edit(x, x, line));
        const text = self.moved_text(opened.items);
        const create = self.put_there(head.items, text, &edits);
        edits.items.sort_by(|p, q| => p.at.unit < q.at.unit or (p.at.unit == q.at.unit and p.at.begin < q.at.begin));
        return .{ .names = going.items, .edits = edits.items, .create, .reexported = line.len != 0 };
    }

    // 挪走的那几段的字：不挨着的之间空一行
    fn moved_text(self: *const Move, opened: []const u32) []const u8 {
        @allow(.deinit) // 从 a 分配
        var out: RawList(u8) = .{};
        for p, i in self.pieces.items, [0..) {
            if (i != 0) out.append_slice(self.a, "\n\n");
            out.append_slice(self.a, self.with_pubs(p.begin, p.end, opened).trim_end());
        }
        out.push(self.a, '\n');
        return out.items;
    }

    // 写到那边：新文件整个给出来；已有的，import 接在它的后面、声明放到最后（测试块前面）
    fn put_there(self: *const Move, head: []const u8, text: []const u8, edits: *RawList(RenameEdit)) ?NewFile {
        const a = self.a;
        const unit = self.into ?? {
            const gap = if (head.len == 0) "" else "\n";
            return .{
                .path = io.path.join(a, self.folder(), fmt.alloc_print(a, $"{self.file}.bsl")),
                .text = fmt.alloc_print(a, $"{grouped(a, head)}{gap}{text}")
            };
        };
        const there = self.an.text_of(unit).bytes;
        const end = there.len as u32;
        const top = self.after_imports(unit);
        if (head.len != 0) {
            const at = top ?? self.first_decl(unit);
            const gap = if (top == null) "\n" else "";
            edits.push(a, .{ .at = .{ .unit, .begin = at, .end = at }, .text = fmt.alloc_print(a, $"{head}{gap}") });
        }
        const lead = if (end == 0) "" else if (there.ends_with("\n")) "\n" else "\n\n";
        edits.push(a, .{ .at = .{ .unit, .begin = end, .end }, .text = fmt.alloc_print(a, $"{lead}{text}") });
        return null;
    }

    // 那个文件里第一个声明前面（开头的说明后面）；一个也没有是末尾
    fn first_decl(self: *const Move, unit: u32) u32 {
        const t = self.an.text_of(unit).bytes;
        var at = t.len as u32;
        for d in self.decls_of(unit) { at = #min(at, d.span.begin); }
        while (at > 0 and at < t.len as u32) { // 紧挨着的注释、属性是它的
            var bol = at;
            while (bol > 0 and t[bol - 1] != '\n') bol -= 1;
            if (bol == 0) return 0;
            var up = bol - 1;
            while (up > 0 and t[up - 1] != '\n') up -= 1;
            const line = t[up..bol].trim();
            if (!(line.starts_with("//") and line != "*//") and !doc.attributes_only(line)) return bol;
            at = up;
        }
        return at;
    }

    // 那个文件里这个名字是什么：自己的声明是 null 的 path，import 来的带着那条 import；没有这个名字是 null
    fn held(self: *const Move, name: []const u8) ?Held {
        const unit = self.into ?? return null;
        for d in self.decls_of(unit) {
            if (d.data is .import_decl i) {
                if (i.items.len == 0) { if (!i.glob and bound_module(i) == name) return .{ .from = i }; continue; }
                for *x in i.items { if (x.bound() == name) return .{ .from = i, .item = x.name }; }
                continue;
            }
            if (any_named(d)) |x| if (x.name == name) return .{};
        }
        return null;
    }

    // 合到一个文件以后，一个名字会读成别的东西：挪走的用着别处的 Open，那边自己有一个；那边用着别的文件里的，又挪来一个同名的
    fn misread(self: *const Move, going: []const []const u8) ?[]const u8 {
        const into = self.into ?? return null;
        const there = self.an.text_of(into).bytes;
        for *r in self.an.index.refs.items {
            const inside = r.use.unit == self.unit and self.moving(r.use.begin);
            if (!inside and r.use.unit != into) continue;
            if (r.decl.unit == into or (r.decl.unit == self.unit and self.moving(r.decl.begin))) continue;
            const t = if (inside) self.text else there;
            if (r.use.end > t.len as u32 or (r.use.begin > 0 and t[r.use.begin - 1] == '.')) continue;
            const name = t[r.use.begin..r.use.end];
            if (!inside) { if (going.contains(name)) return name; continue; }
            const h = self.held(name) ?? continue;
            // import 来的由 wanted 比；同一个文件夹里直接看得见的，那边写明了从同一个文件来的也行
            const from = h.from ?? return name;
            const home = io.path.file_name(self.an.path_of(r.decl.unit));
            if (!self.imported(name) and (from.path.len == 0 or from.path[^1] != (home.strip_suffix(".bsl") ?? home)))
                return name;
        }
        return null;
    }

    fn imported(self: *const Move, name: []const u8) bool {
        for d in self.decls() {
            const i = if (d.data is .import_decl x) x else continue;
            if (i.items.len == 0 and !i.glob and bound_module(i) == name) return true;
            for *x in i.items { if (x.bound() == name) return true; }
        }
        return false;
    }

    // 合到一个文件以后，一边的局部变量、参数和另一边模块级的名字重了（S003）：是哪个名字
    fn local_clash(self: *const Move) ?[]const u8 {
        const into = self.into ?? return null;
        for *d in self.an.index.decls.items {
            if (d.kind in .{ .field, .method, .enum_member, .module, .operator, .label }) continue;
            const there = d.name.unit == into;
            if (!there and (d.name.unit != self.unit or !self.moving(d.name.begin))) continue;
            const name = self.an.span_text(d.name);
            if (!(if (there) self.added.items.contains(name) else self.held(name) != null)) continue;
            if (!self.at_top(d.name)) return name; // 函数里头的 const Entry = struct { … } 也算
        }
        return null;
    }

    fn at_top(self: *const Move, name: Span) bool {
        for n in self.decls_of(name.unit) { if (any_named(n)) |x| if (x.name_span.begin == name.begin) return true; }
        return false;
    }

    // 要抄过去的一个名字，那边要不要写：已经有同样的不用（false），是别的东西就挪不了
    fn wanted(self: *Move, i: *const ast.Import, name: []const u8, item: []const u8) ?bool {
        const h = self.held(name) ?? { self.added.push(self.a, name); return true; };
        // import .那边.{foo}：本来就是它自己的
        if (h.from == null and i.dots == 1 and i.path.len == 1 and i.path[0] == self.file and item == name)
            return false;
        if (h.from) |x| if (x.dots == i.dots and x.path.eql(i.path) and h.item == item) return false;
        _ = self.cant($"'{name}' means something else in {self.file}.bsl");
        return null;
    }

    fn edit(self: *const Move, begin: u32, end: u32, text: []const u8) RenameEdit {
        return .{ .at = .{ .unit = self.unit, .begin, .end }, .text };
    }

    // 这个文件是不是整个转出去的（index.bsl，或者哪里写着 pub import .geo;）：别的包可能经它用，这里看不见
    fn exported(self: *const Move) bool {
        const me = self.path_name();
        if (me == "index") return true;
        for *u in self.an.prog.units.items {
            for n in u.module.decls {
                const i = if (n.data is .import_decl x) x else continue;
                if (i.is_pub and i.items.len == 0 and i.path.len != 0 and i.path[^1] == me) return true;
            }
        }
        return false;
    }

    // 类型里的一个方法、常量，名字在 at，不是 pub：要补 pub 的地方
    fn hidden_member(self: *const Move, at: u32) ?u32 {
        for d in self.decls() {
            if (at < d.span.begin or at >= d.span.end) continue;
            @allow(.deinit) // 从 a 分配
            var all: RawList(*ast.Node) = .{};
            ast.walk(self.a, d, &all);
            for n in all.items {
                const x = any_named(n) ?? continue;
                if (n != d and x.name_span.begin == at) return if (x.is_pub) null else self.word_start(n);
            }
        }
        return null;
    }

    // [from, to) 的字，pubs 里的几处前面补上 pub
    fn with_pubs(self: *const Move, from: u32, to: u32, pubs: []const u32) []const u8 {
        @allow(.deinit) // 从 a 分配
        var out: RawList(u8) = .{};
        var done = from;
        for p in pubs {
            if (p < from or p >= to) continue;
            out.append_slice(self.a, self.text[done..p]);
            out.append_slice(self.a, "pub ");
            done = p;
        }
        out.append_slice(self.a, self.text[done..to]);
        return out.items;
    }

    // 别的文件里写在 use 的名字是不是经原来的文件找到的
    fn through_path(self: *const Move, use: Span) bool {
        if (io.path.parent(self.an.path_of(use.unit)) != self.folder()) return true;
        const t = self.an.text_of(use.unit).bytes;
        if (use.begin > 0 and t[use.begin - 1] == '.') return true;
        for n in self.an.prog.units.items[use.unit].module.decls {
            if (n.data == .import_decl and use.begin >= n.span.begin and use.begin < n.span.end) return true;
        }
        return false;
    }

    fn in_import(self: *const Move, at: u32) bool {
        for n in self.decls() { if (n.data == .import_decl and at >= n.span.begin and at < n.span.end) return true; }
        return false;
    }

    // 开头那一片 import 的下一行（测试前面那几条不算）；一条也没有是 null
    fn after_imports(self: *const Move, unit: u32) ?u32 {
        const t = self.an.text_of(unit).bytes;
        var at: ?u32 = null;
        for n in self.decls_of(unit) {
            if (n.data != .import_decl) { if (at != null) return at; continue; }
            at = line_end(t, n.span.end);
        }
        return at;
    }

    // 声明自己那几个字（pub、export、fn、const……）从哪起：名字那一行里，属性后面
    fn word_start(self: *const Move, n: *const ast.Node) u32 {
        const name = (any_named(n) ?? return n.span.begin).name_span.begin;
        var bol = name;
        while (bol > 0 and self.text[bol - 1] != '\n') bol -= 1;
        const lead = self.text[bol..name];
        var at = lead.len;
        for w in [_][]const u8{ "pub ", "export ", "threadlocal ", "fn ", "const ", "var " } {
            var from: usize = 0;
            while (lead[from..].index_of(w)) |k| {
                if (from + k == 0 or lead[from + k - 1] == ' ') { at = #min(at, from + k); break; }
                from += k + 1;
            }
        }
        return bol + at as u32;
    }

    // 从哪一行的开头起挪：连着属性、紧挨着的注释。前面同一行还有别的是 null
    fn start_of(self: *const Move, n: *const ast.Node, attrs: []const ast.Attr) ?u32 {
        var at = n.span.begin;
        for x in attrs { at = #min(at, x.span.begin); }
        if (at != 0 and self.text[at - 1] != '\n') return null; // 顶层的都顶格写
        while (at > 0) {
            var bol = at - 1;
            while (bol > 0 and self.text[bol - 1] != '\n') bol -= 1;
            if (!self.text[bol..at].starts_with("//") or self.text[bol..at].starts_with("// ---")) break; // 分隔线不跟着走
            at = bol;
        }
        return at;
    }

    // 到哪：连着行尾的注释、换行和后面的空行。后面同一行还有别的声明是 null
    fn end_of(self: *const Move, n: *const ast.Node) ?u32 {
        var at = n.span.end;
        const t = self.text;
        const n_all = t.len as u32;
        while (at < n_all and (t[at] == ';' or t[at] == ' ' or t[at] == '\t')) at += 1;
        if (t[at..].starts_with("//")) { while (at < n_all and t[at] != '\n') at += 1; }
        if (at < n_all and t[at] == '\r') at += 1;
        if (at < n_all and t[at] != '\n') return null;
        while (at < n_all and (t[at] == '\n' or t[at] == '\r')) at += 1;
        return at;
    }

    // 同一个文件夹里别的文件已经有 pub 的同名声明，或者转出着别的东西叫这个名字
    fn taken(self: *const Move, name: []const u8) bool {
        for *u, i in self.an.prog.units.items, [0..) {
            if (i as u32 == self.unit or io.path.parent(u.path) != self.folder()) continue;
            for n in u.module.decls {
                if (n.data is .import_decl m) {
                    if (!m.is_pub or m.glob) continue;
                    if (m.dots == 1 and m.path.len == 1 and m.path[0] == self.path_name()) continue; // 转出的就是这个文件的
                    if (m.items.len == 0) { if (bound_module(m) == name) return true; continue; }
                    for *x in m.items { if (x.bound() == name) return true; }
                    continue;
                }
                const x = any_named(n) ?? continue;
                if (x.is_pub and x.name == name) return true;
            }
        }
        return false;
    }

    // 文件夹里还没有的文件名
    fn fresh_file(self: *const Move, stem: []const u8) []const u8 {
        var name = if (lexer.keyword_kind(stem) == .identifier) stem else fmt.alloc_print(self.a, $"{stem}_type"); // Import：import.bsl 要写反引号
        var n: u32 = 2;
        while (true) : (n += 1) {
            const path = io.path.join(self.a, self.folder(), name);
            if (!io.exists(io.blocking(), fmt.alloc_print(self.a, $"{path}.bsl")) and !io.exists(io.blocking(), path))
                return name;
            name = fmt.alloc_print(self.a, $"{stem}{n}");
        }
    }

    // 一条 import：挪走的用到的抄过去，留下的不再用的去掉。那边这个名字是别的东西时是 false
    fn share_import(
        self: *Move, n: *const ast.Node, i: *const ast.Import, used: *const Set([]const u8),
        kept: *const Set([]const u8), head: *RawList(u8), edits: *RawList(RenameEdit)
    ) bool {
        const a = self.a;
        const end = line_end(self.text, n.span.end);
        const line = self.text[n.span.begin..end].trim_end();
        const plain = line.strip_prefix("pub ") ?? line;
        if (i.is_auto) return true; // 整个文件夹都有
        if (i.glob and i.dots == 1 and i.path.len == 1) return true; // import .x.*：同一个文件夹里的本来就看得见
        if (i.glob) { // 里面有哪些名字这里不知道：抄一份，多出来的报 S102、一键去掉
            if (self.into) |u| if (self.an.text_of(u).bytes.contains(plain)) return true;
            head.append_slice(a, fmt.alloc_print(a, $"{plain}\n"));
            return true;
        }
        if (i.items.len == 0) {
            const name = bound_module(i);
            if (name.len == 0 or !used.contains(name)) return true;
            if (self.wanted(i, name, "") ?? return false) head.append_slice(a, fmt.alloc_print(a, $"{plain}\n"));
            if (!kept.contains(name) and !i.is_pub) edits.push(a, self.edit(n.span.begin, end, ""));
            return true;
        }
        @allow(.deinit) // 都在区里
        var going: RawList([]const u8) = .{}; // 花括号里抄过去的
        @allow(.deinit)
        var staying: RawList([]const u8) = .{};
        for *x in i.items {
            const text = self.text[x.span.begin..x.end()];
            const goes = used.contains(x.bound());
            if (goes) if (self.wanted(i, x.bound(), x.name) ?? return false) going.push(a, text);
            if (!goes or kept.contains(x.bound()) or i.is_pub) staying.push(a, text);
        }
        if (going.items.len != 0) {
            const lead = plain[0 .. (plain.index_of("{") ?? return true) + 1];
            head.append_slice(a, fmt.alloc_print(a, $"{lead}{joined(a, going.items)}}};\n"));
        }
        if (staying.items.len == i.items.len) return true;
        if (staying.items.len == 0) { edits.push(a, self.edit(n.span.begin, end, "")); return true; }
        const first = n.span.begin + (line.index_of("{") ?? return true) as u32 + 1;
        const last = n.span.begin + (line.last_index_of("}") ?? return true) as u32;
        edits.push(a, self.edit(first, last, joined(a, staying.items)));
        return true;
    }
};

const Held = struct { from: ?*const ast.Import = null, item: []const u8 = "" };

// 一行一条的 import 分三组：标准库、别的包、相对路径；组里照原来的先后（原来散在测试前面的，抄过来不该落在最后）
fn grouped(@arena a: mem.Allocator, head: []const u8) []const u8 {
    var out: RawList(u8) = .{};
    for group in [0..3) {
        for line in head.lines() {
            const path = (line.strip_prefix("pub ") ?? line).strip_prefix("import ") ?? line;
            const own: usize = if (path.starts_with("std.")) 0 else if (path.starts_with(".")) 2 else 1;
            if (line.len != 0 and own == group) out.append_slice(a, fmt.alloc_print(a, $"{line}\n"));
        }
    }
    return out.items;
}

// import a.b; 绑的名字（b，或者 as 后面的）
fn bound_module(i: *const ast.Import) []const u8 {
    return if (i.alias.len != 0) i.alias else if (i.path.len != 0) i.path[^1] else "";
}

// from 那一行到头，连换行
fn line_end(t: []const u8, from: u32) u32 {
    var at = from;
    while (at < t.len as u32 and t[at] != '\n') at += 1;
    return #min(at + 1, t.len as u32);
}

fn joined(a: mem.Allocator, xs: []const []const u8) []const u8 {
    @allow(.deinit) // 交出去
    var out: RawList(u8) = .{};
    for x, i in xs, [0..) {
        if (i != 0) out.append_slice(a, ", ");
        out.append_slice(a, x);
    }
    return out.items;
}

// HTTPServer → http_server，parse_line 不变：文件名的写法
fn snake(a: mem.Allocator, name: []const u8) []const u8 {
    @allow(.deinit) // 交出去
    var out: RawList(u8) = .{};
    for ch, i in name, [0..) {
        const big = ch >= 'A' and ch <= 'Z';
        const after_small = i > 0 and !(name[i - 1] >= 'A' and name[i - 1] <= 'Z') and name[i - 1] != '_';
        const before_small = i > 0
            and i + 1 < name.len
            and name[i + 1] >= 'a'
            and name[i + 1] <= 'z'
            and name[i - 1] != '_';
        if (big and (after_small or before_small)) out.push(a, '_');
        out.push(a, if (big) ch + 32 else ch);
    }
    return out.items;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import .actions.{changes};
import .queries.{Fixture};
import std.core.text.{Edits};

test "挪到新文件的名字：HTTPServer → http_server，Vec2 → vec2，parse_line 不变" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    try #expect(snake(a, "HTTPServer") == "http_server" and snake(a, "Vec2") == "vec2");
    try #expect(snake(a, "parse_line") == "parse_line" and snake(a, "RawList") == "raw_list" and snake(a, "A") == "a");
}

// 套上改动以后的原来那个文件，和新文件；没有这一项是 null
test fn moved(f: *Fixture, file: []const u8, at: []const u8) ?[2][]const u8 {
    const a = f.arena.allocator();
    const u = f.unit(file);
    const p = f.pos(u, at);
    for c in changes(f.an, a, u, p, p) {
        if (c.kind != "refactor.move") continue;
        var text = f.an.text_of(u).bytes;
        var i = c.edits.len;
        while (i > 0) {
            i -= 1;
            const e = c.edits[i];
            text = fmt.alloc_print(a, $"{text[0..e.at.begin]}{e.text}{text[e.at.end..]}");
        }
        return .{ text, c.create.!.text };
    }
    return null;
}

test "挪到新文件：带着注释和用到的 import；用到的私有声明写成 pub；只有它用的 import 去掉；别处用着它就写成 pub" {
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" },
        .{
            "main.bsl",
            "import std.io;\nimport std.core.fmt;\nimport std.core.collections.{HashMap, RawList};\n\nconst limit = 3;\n\n/// 一条\n// 说明\nconst Row = struct { xs: RawList(u32) = .{}, n: usize = limit };\n\nfn show(r: *const Row) void {\n    var b: [32]u8 = undefined;\n    io.println(fmt.buf_print(&b, $\"{r.n}\") catch \"\");\n}\n\npub fn main() void {\n    const m: HashMap(u32, u32) = .{};\n    _ = m;\n    show(&Row{});\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "move", files[0..], "main.bsl");
    defer f.deinit();
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const row = moved(&f, "main.bsl", "Row = struct").!;
    try #expect(row[1]
        == "import std.core.collections.{RawList};\n\n/// 一条\n// 说明\npub const Row = struct { xs: RawList(u32) = .{}, n: usize = limit };\n");
    try #expect(row[0].starts_with(
        "import std.io;\nimport std.core.fmt;\nimport std.core.collections.{HashMap};\n\npub const limit = 3;\n\nfn show("
    ));
    const show = moved(&f, "main.bsl", "show(r").!;
    try #expect(show[1].starts_with("import std.io;\nimport std.core.fmt;\n\npub fn show(r: *const Row) void {\n"));
    try #expect(show[0].starts_with("import std.core.collections.{HashMap, RawList};\n\nconst limit = 3;\n\n/// 一条\n// 说明\npub const Row"));
    try #expect(moved(&f, "main.bsl", "main()") == null and moved(&f, "main.bsl", "println(") == null);
}

test "挪到新文件：抄过去的 import 分组排好——标准库在前、相对路径在后，原来写在测试前面的也是" {
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" }, .{ "near.bsl", "pub fn one() u32 { return 1; }\n" },
        .{
            "main.bsl",
            "import .near;\nimport std.io;\n\npub fn main() void { show(); }\n\nfn show() void { io.println($\"{near.one()} {math.pi as f32}\"); }\n\nimport std.core.math;\n\ntest \"圆周率\" { try #expect(math.pi as f32 > 3); }\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "move-imports", files[0..], "main.bsl");
    defer f.deinit();
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const show = moved(&f, "main.bsl", "show() void").!;
    try #expect(show[1].starts_with("import std.io;\nimport std.core.math;\nimport .near;\n\npub fn show()"));
}

test "挪到新文件：别的文件夹经原来的文件用它的，留一条 pub import；要写成 pub 的名字别的文件已经有了，不给" {
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" },
        .{
            "shapes/geo.bsl",
            "pub const Vec = struct { x: i32 };\n\nfn twice(n: i32) i32 {\n    return n * 2;\n}\n\npub fn wide(v: Vec) i32 {\n    return twice(v.x);\n}\n"
        },
        .{
            "shapes/other.bsl",
            "pub const Vec = u8;\n\npub fn twice(n: u8) u8 {\n    return n;\n}\n\npub fn half(n: Vec) Vec {\n    return n / 2;\n}\n"
        },
        .{
            "main.bsl",
            "import .shapes.geo.{Vec};\nimport .shapes.geo;\nimport .shapes.other;\n\npub fn main() void {\n    _ = geo.wide(Vec{ .x = 1 });\n    _ = other.twice(1);\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "move-out", files[0..], "main.bsl");
    defer f.deinit();
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const vec = moved(&f, "shapes/geo.bsl", "Vec = struct").!;
    try #expect(vec[1] == "pub const Vec = struct { x: i32 };\n"
        and vec[0].starts_with("pub import .vec.{Vec};\n\nfn twice("));
    try #expect(moved(&f, "shapes/geo.bsl", "wide(v") == null); // twice 要写成 pub，other.bsl 里已经有一个
    const half = moved(&f, "shapes/other.bsl", "half(n").!; // Vec 两个文件都有 pub 的：写明要哪一个
    try #expect(half[1].starts_with("import .other.{Vec};\n\npub fn half("));
}

test "挪到新文件：同一个文件夹里写明了 import 的也留转出；带参数的属性后面才写 pub" {
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" },
        .{
            "geo.bsl",
            "@derive(.eq)\nconst Size = struct { w: i32 };\n\npub const Vec = struct { size: Size };\n"
        },
        .{ "main.bsl", "import .geo.{Vec};\n\npub fn main() void {\n    _ = Vec{ .size = .{ .w = 1 } };\n}\n" },
    };
    var f = try Fixture.init(testing.allocator(), "move-beside", files[0..], "main.bsl");
    defer f.deinit();
    const vec = moved(&f, "geo.bsl", "Vec = struct").!;
    try #expect(vec[0].contains("@derive(.eq)\npub const Size = ") and vec[0].contains("pub import .vec.{Vec};\n"));
}

test "挪到新文件：两边用着的、不是 pub 的方法写成 pub；整个转出去的模块里的留转出" {
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" },
        .{ "index.bsl", "pub import .geo;\n" },
        .{
            "geo.bsl",
            "const Side = struct {\n    n: i32,\n\n    fn twice(self: Side) i32 {\n        return self.n * 2;\n    }\n};\n\npub const Box = struct {\n    side: Side,\n\n    fn all(self: Box) i32 {\n        return self.side.twice();\n    }\n};\n\npub fn count(b: Box) i32 {\n    return b.all();\n}\n"
        },
        .{ "main.bsl", "import .geo;\n\npub fn main() void {\n    _ = geo.count(.{ .side = .{ .n = 1 } });\n}\n" },
    };
    var f = try Fixture.init(testing.allocator(), "move-members", files[0..], "main.bsl");
    defer f.deinit();
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const box = moved(&f, "geo.bsl", "Box = struct").!;
    try #expect(box[1].contains("    pub fn all(self: Box)") and box[0].contains("    pub fn twice(self: Side)"));
    try #expect(box[0].starts_with("pub import .box.{Box};\n") == false
        and box[0].contains("pub import .box.{Box};\n"));
}

// 几个声明挪到 to：套上改动以后的原来那个文件和那边那个；不给的时候是说的原因和空的
test fn moved_names(f: *Fixture, file: []const u8, names: []const []const u8, to: []const u8) [2][]const u8 {
    const a = f.arena.allocator();
    const u = f.unit(file);
    const there = io.path.join(a, io.path.parent(f.an.path_of(u)), to);
    const r = move_names(f.an, a, u, names, there);
    if (r.why.len != 0) return .{ r.why, "" };
    const texts = [_][]const u8{ file, to };
    var out = [_][]const u8{ "", if (r.create) |x| x.text else "" };
    for name, k in texts, [0..) {
        if (k == 1 and r.create != null) continue;
        const v = if (k == 0) u else f.unit(name);
        var ed = Edits.init(f.an.text_of(v).bytes);
        for e in r.edits { if (e.at.unit == v) ed.replace(a, e.at.begin, e.at.end, e.text).!; }
        out[k] = ed.apply(a).!;
    }
    return out;
}

test "挪几个声明：a..b 连着中间的分隔线；挪进已有的文件，import 并进去、已经有的不抄；挪不了的说为什么" {
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" },
        .{
            "main.bsl",
            \\import std.io;
            \\import std.core.fmt;
            \\import std.core.mem;
            \\
            \\const limit = 3;
            \\
            \\// 甲
            \\fn first(a: mem.Allocator) []const u8 {
            \\    return fmt.alloc_print(a, $"{limit}");
            \\}
            \\
            \\// ---------------- 分隔线
            \\
            \\fn second() usize { return first(mem.c_allocator()).len; }
            \\
            \\fn third() usize { return second(); }
            \\
            \\fn shown(tally: u32) u32 { return tally; }
            \\
            \\const Row = struct { x: u32 };
            \\
            \\fn wideness(r: Row) u32 { return r.x; }
            \\
            \\fn sorted() usize { const Pair = struct { a: u32 }; return #size_of(Pair); }
            \\
            \\pub fn main() void {
            \\    io.println($"{third()} {shown(1)} {sorted()} {wideness(.{ .x = 1 })}");
            \\}
            \\
        },
        .{
            "other.bsl",
            \\// 说明
            \\import std.core.fmt;
            \\
            \\const third = 1;
            \\pub const tally: u32 = 2;
            \\const Pair = struct { x: u32 };
            \\const Row = struct { y: u32 };
            \\
            \\pub fn height() u32 { return (Row{ .y = 1 }).y; }
            \\
            \\pub fn text(xs: []u8) []const u8 { return fmt.buf_print(xs, $"{third} {Pair{ .x = 1 }.x}") catch ""; }
            \\
        },
    };
    var f = try Fixture.init(testing.allocator(), "move-names", files[0..], "main.bsl");
    defer f.deinit();
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const fresh = moved_names(&f, "main.bsl", &.{"first..second"}, "words.bsl");
    try #expect(fresh[1] ==
        \\import std.core.fmt;
        \\import std.core.mem;
        \\
        \\// 甲
        \\fn first(a: mem.Allocator) []const u8 {
        \\    return fmt.alloc_print(a, $"{limit}");
        \\}
        \\
        \\// ---------------- 分隔线
        \\
        \\pub fn second() usize { return first(mem.c_allocator()).len; }
        \\
    );
    try #expect(fresh[0].starts_with("import std.io;\n\npub const limit = 3;\n\nfn third()"));
    const into = moved_names(&f, "main.bsl", &.{ "second", "first" }, "other.bsl");
    try #expect(into[1].starts_with("// 说明\nimport std.core.fmt;\nimport std.core.mem;\n\nconst third = 1;\npub const tally: u32 = 2;\nconst Pair = "));
    try #expect(into[1].ends_with("}\n\npub fn second() usize { return first(mem.c_allocator()).len; }\n"));
    try #expect(moved_names(&f, "main.bsl", &.{"third"}, "other.bsl")[0] == "other.bsl already has a 'third'");
    try #expect(moved_names(&f, "main.bsl", &.{"shown"}, "other.bsl")[0]
        == "a local 'tally' would shadow the 'tally' of other.bsl");
    try #expect(moved_names(&f, "main.bsl", &.{"sorted"}, "other.bsl")[0].starts_with("a local 'Pair'"));
    try #expect(moved_names(&f, "main.bsl", &.{"wideness"}, "other.bsl")[0]
        == "'Row' means something else in other.bsl");
    try #expect(moved_names(&f, "other.bsl", &.{"tally"}, "main.bsl")[0]
        == "a local 'tally' would shadow the 'tally' of main.bsl");
    try #expect(moved_names(&f, "main.bsl", &.{"secnd"}, "words.bsl")[0].contains("did you mean 'second'?"));
    try #expect(moved_names(&f, "main.bsl", &.{"third..main"}, "words.bsl")[0].starts_with("'main' stays"));
    try #expect(moved_names(&f, "main.bsl", &.{"third..first"}, "words.bsl")[0].contains("comes first"));
    try #expect(moved_names(&f, "main.bsl", &.{"third"}, "sub/words.bsl")[0].contains("same folder"));
}

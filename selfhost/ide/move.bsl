//*
重构：把一个顶层的声明挪到同一个文件夹里的新文件（同 TypeScript 的 Move to a new file）。光标在它的名字上时给。

同一个文件夹里 pub 的名字不写 import 就看得见（build.md 第 1 节），所以别的地方大多不用动：
  挪走的：连着上面的注释、属性；别处用着它就写成 pub；它用到的 import 抄过去（点名的只抄用到的那几个）；
  原来的文件：它用到的、只有这个文件看得见的声明写成 pub；只有它用的 import 去掉；
  从别的文件夹里经原来的文件用它的（import app.geo.{Vec};、geo.Vec）：原来的文件里留一条 pub import .vec.{Vec};，那边不用改。
拿不准的不给：名字要写成 pub、文件夹里别的文件已经有同名的 pub；按目标分的文件（x.windows.bsl）；写在一行里的几个声明。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{RawList, Set};
import std.io;
import basalt.syntax.ast;
import basalt.syntax.lexer;
import basalt.front.checker.{Span};
import .actions.{Change};
import .analysis.{Analysis};
import .rename.{RenameEdit};

/// 一起新建的文件
pub const NewFile = struct { path: []const u8, text: []const u8 };

pub fn move_action(an: *const Analysis, a: mem.Allocator, unit: u32, at: u32, out: *RawList(Change)) void {
    const m = Move{ .an, .a, .unit, .text = an.text_of(unit).bytes };
    const name = m.path_name();
    if (name.index_of(".") != null) return; // geo.windows.bsl：挪出去的只剩一个目标有
    for d in m.decls() {
        const x = named(d) ?? continue;
        if (at < x.name_span.begin or at > x.name_span.end) continue;
        return m.build(d, x, out);
    }
}

// 顶层的一个有名字的声明
const Named = struct { name: []const u8, name_span: ast.Span, is_pub: bool, attrs: []const ast.Attr };

fn named(n: *const ast.Node) ?Named {
    return switch (n.data) {
        .fn_decl => |f| if (f.is_extern or f.is_test or f.name == "main") null
            else .{ .name = f.name, .name_span = f.name_span, .is_pub = f.is_pub, .attrs = f.attrs },
        .var_decl => |v| if (v.is_extern or v.is_test or v.pattern != null) null
            else .{ .name = v.name, .name_span = v.name_span, .is_pub = v.is_pub, .attrs = v.attrs },
        else => null
    };
}

const Move = struct {
    an: *const Analysis, a: mem.Allocator, unit: u32, text: []const u8,

    fn decls(self: *const Move) []const *ast.Node {
        return self.an.prog.units.items[self.unit].module.decls;
    }

    // 文件名，不带 .bsl
    fn path_name(self: *const Move) []const u8 {
        const name = io.path.file_name(self.an.path_of(self.unit));
        return name.strip_suffix(".bsl") ?? name;
    }

    fn folder(self: *const Move) []const u8 {
        return io.path.parent(self.an.path_of(self.unit));
    }

    fn build(self: *const Move, d: *const ast.Node, x: Named, out: *RawList(Change)) void {
        const a = self.a;
        const from = self.start_of(d, x.attrs) ?? return;
        const to = self.end_of(d) ?? return;
        // 它用到的、原来那个文件的名字；别的还有谁在用（原来的文件里的、别处的）
        @allow(.deinit) // 都从 a 分配
        var used: Set([]const u8) = .{};
        @allow(.deinit)
        var kept: Set([]const u8) = .{};
        @allow(.deinit)
        var opened: RawList(u32) = .{}; // 前面要补 pub 的地方
        var here = false; // 别处用着它
        var by_path = false; // 经原来的文件用的：别的文件夹里的，同一个文件夹里写明了 import .geo.{Vec}、geo.Vec 的
        for *r in self.an.index.refs.items {
            const same = r.use.unit == self.unit;
            const inside = same and r.use.begin >= from and r.use.begin < to;
            if (r.decl.unit == self.unit and r.decl.begin == x.name_span.begin and !inside) {
                here = true;
                if (!same and self.through_path(r.use)) by_path = true;
            }
            if (!same or r.use.end > self.text.len as u32) continue;
            // 两边用着对方的类型里不是 pub 的方法、常量：分到两个文件以后要写成 pub
            if (r.decl.unit == self.unit and (r.decl.begin >= from and r.decl.begin < to) != inside) {
                if (self.hidden_member(r.decl.begin)) |p| { if (!opened.items.contains(p)) opened.push(a, p); }
            }
            if (r.use.begin > 0 and self.text[r.use.begin - 1] == '.') continue; // 点后面的不是从 import 来的
            const word = self.text[r.use.begin..r.use.end];
            if (inside) { _ = used.put(a, word); } else if (!self.in_import(r.use.begin)) { _ = kept.put(a, word); }
        }
        @allow(.deinit) // 交出去
        var edits: RawList(RenameEdit) = .{};
        @allow(.deinit)
        var head: RawList(u8) = .{}; // 新文件的 import
        @allow(.deinit)
        var plain: RawList([]const u8) = .{};
        for n in self.decls() {
            if (n.data is .import_decl i) {
                self.share_import(n, i, &used, &kept, &head, &edits);
                continue;
            }
            const y = named(n) ?? continue;
            if (n == d or !used.contains(y.name)) continue;
            if (y.is_pub) {
                if (self.taken(y.name)) plain.push(a, y.name); // 别的文件也有同名的：新文件里写明要哪一个
                continue;
            }
            if (self.taken(y.name)) return;
            const p = self.word_start(n);
            edits.push(a, self.edit(p, p, "pub "));
        }
        const seen = here or x.is_pub;
        if (seen and !x.is_pub and self.taken(x.name)) return;
        if (plain.items.len != 0) {
            if (self.path_name() == "index") return; // 文件夹自己的 index.bsl 没有名字能写
            head.append_slice(a, fmt.alloc_print(a, $"import .{self.path_name()}.{{{joined(a, plain.items)}}};\n"));
        }
        const file = self.fresh_file(snake(a, x.name));
        const reexport = by_path or (x.is_pub and self.exported());
        for p in opened.items { if (p < from or p >= to) edits.push(a, self.edit(p, p, "pub ")); }
        const again = if (reexport) fmt.alloc_print(a, $"pub import .{file}.{{{x.name}}};\n") else "";
        const top = self.after_imports() ?? from; // 没有 import 时就写在它原来的地方：和去掉它合成一处改动
        edits.push(a, self.edit(from, to, if (top == from) again else ""));
        if (reexport and top != from) edits.push(a, self.edit(top, top, again));
        edits.items.sort_by(|p, q| => p.at.begin < q.at.begin);
        if (seen and !x.is_pub) opened.push(a, self.word_start(d));
        opened.items.sort();
        const body = self.with_pubs(from, to, opened.items);
        const gap = if (head.items.len == 0) "" else "\n";
        out.push(a, .{
            .title = fmt.alloc_print(a, $"Move '{x.name}' to a new file '{file}.bsl'"),
            .kind = "refactor.move",
            .edits = edits.items,
            .create = .{
                .path = io.path.join(a, self.folder(), fmt.alloc_print(a, $"{file}.bsl")),
                .text = fmt.alloc_print(a, $"{head.items}{gap}{body.trim_end()}\n")
            }
        });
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
                const x = named(n) ?? continue;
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

    // 最后一条 import 的下一行；一条也没有是 null
    fn after_imports(self: *const Move) ?u32 {
        var at: ?u32 = null;
        for n in self.decls() { if (n.data == .import_decl) at = self.end_of_line(n.span.end); }
        return at;
    }

    // 声明自己那几个字（pub、export、fn、const……）从哪起：名字那一行里，属性后面
    fn word_start(self: *const Move, n: *const ast.Node) u32 {
        const name = (named(n) ?? return n.span.begin).name_span.begin;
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

    // 同一个文件夹里别的文件已经有 pub 的同名声明
    fn taken(self: *const Move, name: []const u8) bool {
        for *u, i in self.an.prog.units.items, [0..) {
            if (i as u32 == self.unit or io.path.parent(u.path) != self.folder()) continue;
            for n in u.module.decls {
                const x = named(n) ?? continue;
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

    // 一条 import：挪走的用到的抄给新文件，留下的不再用的去掉
    fn share_import(
        self: *const Move, n: *const ast.Node, i: *const ast.Import, used: *const Set([]const u8),
        kept: *const Set([]const u8), head: *RawList(u8), edits: *RawList(RenameEdit)
    ) void {
        const a = self.a;
        const end = self.end_of_line(n.span.end);
        const line = self.text[n.span.begin..end].trim_end();
        const plain = line.strip_prefix("pub ") ?? line;
        if (i.is_auto) return; // 整个文件夹都有
        if (i.glob and i.dots == 1 and i.path.len == 1) return; // import .x.*：同一个文件夹里的本来就看得见
        if (i.glob) { // 里面有哪些名字这里不知道：抄一份，多出来的报 S102、一键去掉
            head.append_slice(a, fmt.alloc_print(a, $"{plain}\n"));
            return;
        }
        if (i.items.len == 0) {
            const name = if (i.alias.len != 0) i.alias else if (i.path.len != 0) i.path[^1] else return;
            if (!used.contains(name)) return;
            head.append_slice(a, fmt.alloc_print(a, $"{plain}\n"));
            if (!kept.contains(name) and !i.is_pub) edits.push(a, self.edit(n.span.begin, end, ""));
            return;
        }
        @allow(.deinit) // 都在区里
        var going: RawList([]const u8) = .{}; // 花括号里抄过去的
        @allow(.deinit)
        var staying: RawList([]const u8) = .{};
        for *x in i.items {
            const text = self.text[x.span.begin..if (x.alias.len != 0) x.alias_span.end else x.span.end];
            const goes = used.contains(x.bound());
            if (goes) going.push(a, text);
            if (!goes or kept.contains(x.bound()) or i.is_pub) staying.push(a, text);
        }
        if (going.items.len == 0) return;
        const open = (plain.index_of("{") ?? return) + 1;
        const lead = plain[0..open];
        head.append_slice(a, fmt.alloc_print(a, $"{lead}{joined(a, going.items)}}};\n"));
        if (staying.items.len == i.items.len) return;
        if (staying.items.len == 0) { edits.push(a, self.edit(n.span.begin, end, "")); return; }
        const first = n.span.begin + (line.index_of("{") ?? return) as u32 + 1;
        const last = n.span.begin + (line.last_index_of("}") ?? return) as u32;
        edits.push(a, self.edit(first, last, joined(a, staying.items)));
    }

    // 这一行到头，连换行
    fn end_of_line(self: *const Move, from: u32) u32 {
        var at = from;
        while (at < self.text.len as u32 and self.text[at] != '\n') at += 1;
        return #min(at + 1, self.text.len as u32);
    }
};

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
        and vec[0].starts_with("pub import .vec.{Vec};\nfn twice("));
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

//*
改名：光标处的名字改成新名字——找出它的声明和每一处用到的地方（字段的简写拆开、解构里的名字、import 的那一项），
出一份按文件分的改动；文件改名时别的文件里 import 它的那一段、经模块名用到它的地方跟着改。还有把改动换成
LSP 的 WorkspaceEdit 的那一步。查的是分析时记的索引（同 queries.bsl，别的查询在那里）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{ArrayHashMap, List, RawList, Set};
import std.io;
import std.lsp;
import std.lsp.{Encoding};
import basalt.syntax.lexer;
import basalt.front.checker.{Span};
import basalt.front.code_index.{SymbolKind};
import .move.{NewFile};
import .analysis.{Analysis};
import std.lsp.protocol;

pub const RenameEdit = struct { at: Span, text: []const u8 };

// 改名的结果：改得全时是每一处，改不全时是为什么
pub const Renamed = union(enum) {
    why: []const u8,
    edits: []RenameEdit,
};

/// 没装进来的文件（给别的系统的 x.linux.bsl）要改的：at 里的单元不看，位置照 text
pub const LooseFile = struct { path: []const u8, text: []const u8, edits: []const RenameEdit };

const Renamable = union(enum) {
    why: []const u8,
    ok: Found,
};

const Found = struct { decl: Span, kind: SymbolKind };

// decl 所在的顶层声明是不是 pub（字段、成员、方法看它们所在的类型）
fn top_level_pub(an: *const Analysis, decl: Span) bool {
    for d in an.prog.units.items[decl.unit].module.decls {
        if (d.span.begin <= decl.begin and decl.end <= d.span.end) {
            return switch (d.data) {
                .fn_decl => |f| f.is_pub,
                .var_decl => |v| v.is_pub,
                else => false,
            };
        }
    }
    return false;
}

// 没有包的文件：旁边有没有哪个文件 import 了它、又没在这份分析里（改不到）。文件太多时当有
fn imported_nearby(an: *const Analysis, a: mem.Allocator, unit: u32) bool {
    const path = an.path_of(unit);
    const dir = io.path.parent(path);
    const own = io.path.file_name(path);
    const files = io.blocking().read_dir(a, dir) catch return true;
    var n: usize = 0;
    for f in files {
        if (!f.name.ends_with(".bsl") or f.name == own) continue;
        n += 1;
        if (n > 64) return true;
        const full = io.path.join(a, dir, f.name);
        if (an.unit_of(a, full) != null) continue;
        const text = io.read_file(io.blocking(), a, full) catch continue;
        const line = fmt.alloc_print(a, $"import .{own[0 .. own.len - ".bsl".len]}");
        var rest = text;
        while (rest.index_of(line)) |i| {
            rest = rest[i + line.len ..];
            if (rest.len != 0 and rest[0] in .{ ';', '.', ' ' }) return true;
        }
    }
    return false;
}

/// 和 decl 一起改名的（连它自己）：接口的方法，和真当这个接口用过的类型里的那个方法——一个类型的方法同时满足几个接口的，几个接口一起。
/// 只是按结构刚好满足、从没当它用过的类型不动
pub fn coupled(an: *const Analysis, a: mem.Allocator, decl: Span) []Span {
    var out = List(Span).init(a);
    out.push(decl);
    var k: usize = 0;
    while (k < out.items.len) : (k += 1) {
        const x = out.items[k];
        for i in an.index.impl_methods.items {
            if (!i.used) continue;
            const other = if (span_key(i.want) == span_key(x)) i.have
                else if (span_key(i.have) == span_key(x)) i.want
                else continue;
            if (!out.items.any(|y| => span_key(y) == span_key(other))) out.push(other);
        }
    }
    return out.to_owned_slice();
}

// 声明在标准库、下载的包、C 头文件里：改不了，说在哪
fn elsewhere(an: *const Analysis, decl: Span) ?[]const u8 {
    const u = an.prog.units.items[decl.unit];
    if (u.is_c) return "a C header";
    const pkg = an.prog.packages.items[u.package];
    if (!pkg.external) return null; // std 不是根包时也算 external；在 std 里写代码时能改名
    return if (an.prog.is_std(u.package)) "the standard library" else "a downloaded package";
}

// 光标在 import 里 as 后面另起的名字上（或者用它的地方是模块的：import .lib as l 的 l.twice）：只这个文件里的名字，改得了
fn own_name_at(an: *const Analysis, unit: u32, offset: u32) ?Found {
    const at = ref_at(an, unit, offset);
    if (at) |r| { if (r.renames and covers(r.use, unit, offset)) return .{ .decl = r.use, .kind = r.kind }; }
    for d in an.prog.units.items[unit].module.decls {
        if (d.data != .import_decl) continue;
        const i = d.data.import_decl;
        if (i.alias.len == 0 or i.is_pub) continue; // 转出去的：别的文件也用这个名字，改不全
        const name = Span{ .unit, .begin = i.alias_span.begin, .end = i.alias_span.end };
        if (covers(name, unit, offset)) return .{ .decl = name, .kind = .module };
        if (at) |r| {
            if (r.kind == .module and an.span_text(r.use) == i.alias) return .{ .decl = name, .kind = .module };
        }
    }
    return null;
}

// 模块在这个文件里另起的名字：用它的地方都指着那个文件，按写的字认
fn module_name_edits(an: *const Analysis, a: mem.Allocator, name: Span, new_name: []const u8) []RenameEdit {
    var out = List(RenameEdit).init(a);
    out.push(.{ .at = name, .text = new_name });
    var seen: Set(u32) = .{};
    defer seen.deinit(a);
    seen.put(a, name.begin);
    const old = an.span_text(name);
    for *r in an.index.refs.items {
        if (r.kind != .module or r.use.unit != name.unit or an.span_text(r.use) != old) continue;
        if (seen.put(a, r.use.begin)) out.push(.{ .at = r.use, .text = new_name });
    }
    return out.to_owned_slice();
}

// 光标处的名字改得全时给出它的声明和种类，改不全的给出为什么
fn renamable(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32) Renamable {
    if (own_name_at(an, unit, offset)) |f| return .{ .ok = f };
    const decl = decl_at(an, unit, offset) ?? return .{ .why = "no name here to rename" };
    var found: ?SymbolKind = null;
    for *r in an.index.refs.items {
        if (r.decl.unit == decl.unit and r.decl.begin == decl.begin) { found = r.kind; break; }
    }
    if (found == null) for *d in an.index.decls.items { // 没有地方用到它：看声明那一条
        if (d.name.unit == decl.unit and d.name.begin == decl.begin) { found = d.kind; break; }
    };
    const kind = found ?? return .{ .why = "no name here to rename" };
    const u = an.prog.units.items[decl.unit];
    if (u.is_c) return .{ .why = "the declaration isn't in a basalt file of this program" };
    if (elsewhere(an, decl)) |where|
        return .{ .why = fmt.alloc_print(a, $"'{an.span_text(decl)}' is declared in {where}") };
    const pkg = an.prog.packages.items[u.package];
    switch (kind) {
        .local, .param, .type_param, .label => return .{ .ok = .{ .decl, .kind } },
        .module => return .{
            .why = "a module's name is its file's name; rename the file (or give it another name here: 'import … as name')"
        },
        .operator => return .{ .why = "an operator's name is its symbol" },
        else => {
            if (kind == .method) for x in coupled(an, a, decl) {
                const where = elsewhere(an, x) ?? continue;
                return .{ .why = fmt.alloc_print(
                    a,
                    $"'{an.span_text(decl)}' goes with the interface method of that name in {where}, which can't be renamed"
                ) };
            };
            if (pkg.implicit and top_level_pub(an, decl) and imported_nearby(an, a, decl.unit)) { // 散文件：分析只读了入口 import 到的
                return .{
                    .why = "this file isn't in a package, and a file next to it that imports it wouldn't be changed (add a package.jsonc)"
                };
            }
            return .{ .ok = .{ .decl, .kind } };
        },
    }
}

// prepareRename：改得了时给出名字的范围和现在的名字
pub const Prepared = union(enum) {
    why: []const u8,
    ok: struct { range: protocol.Range, placeholder: []const u8 },
};

pub fn prepare_rename(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, enc: Encoding) Prepared {
    const found = switch (renamable(an, a, unit, offset)) {
        .why => |w| return .{ .why = w },
        .ok => |o| o,
    };
    var at = found.decl;
    if (ref_at(an, unit, offset)) |r| {
        if (covers(r.use, unit, offset)) at = r.use; // 光标在用到的地方：选中那里的名字
    }
    return .{ .ok = .{ .range = an.range(at, enc), .placeholder = an.span_text(at) } };
}

pub fn rename_edits(an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, new_name: []const u8) Renamed {
    const found = switch (renamable(an, a, unit, offset)) {
        .why => |w| return .{ .why = w },
        .ok => |o| o,
    };
    if (!plain_name(a, new_name)) return .{ .why = fmt.alloc_print(a, $"'{new_name}' isn't a name") };
    if (found.kind == .module) return .{ .edits = module_name_edits(an, a, found.decl, new_name) };
    const old = an.span_text(found.decl);
    var shorthand: Set(u64) = .{}; // 解构、结构体字面量的简写 .x：字段名和同名的局部变量是同一个记号
    defer shorthand.deinit(a);
    for r in an.index.refs.items {
        if (r.shorthand) _ = shorthand.put(a, span_key(r.use));
    }
    var out = List(RenameEdit).init(a);
    const all: []const Span = if (found.kind == .method) coupled(an, a, found.decl) else &.{found.decl};
    for d in all { for s in uses_by_name(an, a, d, true) {
        var text: []const u8 = new_name;
        if (shorthand.contains(span_key(s)))
            text = if (found.kind == .field) fmt.alloc_print(a, $"{new_name} = {old}")
                else fmt.alloc_print(a, $"{old} = {new_name}"); // .新名 = x / .x = 新名
        out.push(.{ .at = s, .text });
    } }
    return .{ .edits = out.to_owned_slice() };
}

// 是不是一个普通的名字（切出来只有一个 identifier，不是关键字）
fn plain_name(a: mem.Allocator, name: []const u8) bool {
    var diags = lexer.Diags{ .a };
    defer diags.deinit();
    const toks = lexer.lex(a, name, &diags);
    return toks.len == 2
        and toks[0].kind == .identifier
        and toks[0].begin == 0
        and toks[0].end == name.len
        and diags.list.items.len == 0;
}

/// 文件改名（lib.bsl → name.bsl，还在原来的文件夹里；文件夹改名时 unit 是它的 index.bsl）：别的文件里写着它的名字的地方——
/// import 路径里那一段、表达式里的模块名（lib.twice）——都换成新名字。old / new_name 是不带 .bsl 的名字。
/// 经别名用的（import .lib as l）只换 import 里那一段；这个程序外面的（标准库、下载的包）不动
pub fn file_rename_edits(
    an: *const Analysis, a: mem.Allocator, unit: u32, old: []const u8, new_name: []const u8
) Renamed {
    if (!plain_name(a, new_name))
        return .{ .why = fmt.alloc_print(
            a, $"'{new_name}' can't be a module's name (a file's name without '.bsl' is how it's imported)"
        ) };
    var seen: Set(u64) = .{};
    defer seen.deinit(a);
    var out = List(RenameEdit).init(a);
    for r in an.index.refs.items {
        // 模块名的去处是那个文件的开头（code_index 的 index_import / index_module_use）
        if (r.kind != .module or r.decl.unit != unit or r.decl.begin != 0 or r.decl.end != 0) continue;
        if (an.span_text(r.use) != old) continue;
        const u = an.prog.units.items[r.use.unit];
        if (u.is_c or an.prog.packages.items[u.package].external) continue;
        if (!seen.put(a, span_key(r.use))) continue;
        out.push(.{ .at = r.use, .text = new_name });
    }
    return .{ .edits = out.to_owned_slice() };
}

pub const RenameResult = union(enum) {
    why: []const u8,
    edit: protocol.WorkspaceEdit,
};

// 几份分析里的改动合成一份 WorkspaceEdit：同一个文件的同一处只改一次
pub const EditSet = struct {
    a: mem.Allocator, // 给区
    enc: Encoding,
    files: ArrayHashMap([]const u8, RawList(protocol.TextEdit)) = .{}, // 文件的 URI → 它的改动
    seen: Set([]const u8) = .{}, // 文件 + 偏移

    pub fn init(a: mem.Allocator, enc: Encoding) EditSet { return .{ .a, .enc }; }

    pub fn add(self: *EditSet, an: *const Analysis, edits: []const RenameEdit) void {
        for e in edits {
            const uri = lsp.path_to_uri(self.a, an.path_of(e.at.unit)).!;
            if (!self.seen.put(self.a, fmt.alloc_print(self.a, $"{uri}#{e.at.begin}"))) continue;
            self.files.get_or_put(self.a, uri, .{})
                .push(self.a, .{ .range = an.range(e.at, self.enc), .new_text = e.text });
        }
    }

    pub fn done(self: *EditSet) protocol.WorkspaceEdit {
        var all = ArrayHashMap([]const u8, []const protocol.TextEdit){};
        for f in self.files { all.put(self.a, f.key, f.value.items); }
        return .{ .changes = all };
    }
};

/// 别的分析 other 里同一个声明（an 里 unit、offset 处的名字指的那个）的用处改成 new_name：给 other 里的改动（位置是 other 的）。
/// 声明所在的文件不在 other 里、两份分析里它的文字不一样（偏移对不上）时是空的
pub fn rename_elsewhere(
    an: *const Analysis, other: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, new_name: []const u8
) []RenameEdit {
    const found = switch (renamable(an, a, unit, offset)) {
        .why => return &.{},
        .ok => |o| o,
    };
    if (found.kind == .module) return &.{};
    const decl = found.decl;
    const ou = other.unit_of(a, an.path_of(decl.unit)) ?? return &.{};
    if (other.prog.units.items[ou].text != an.prog.units.items[decl.unit].text) return &.{};
    return renames_of(other, a, .{ .unit = ou, .begin = decl.begin, .end = decl.end }, new_name);
}

/// decl（other 里的声明，声明自己不算）的每一处用处改成 new_name；是接口的方法时，other 里实现它的那些连声明一起
pub fn renames_of(other: *const Analysis, a: mem.Allocator, decl: Span, new_name: []const u8) []RenameEdit {
    var shorthand: Set(u64) = .{};
    defer shorthand.deinit(a);
    for r in other.index.refs.items {
        if (r.shorthand) _ = shorthand.put(a, span_key(r.use));
    }
    const old = other.span_text(decl);
    var field = false;
    for *r in other.index.refs.items {
        if (r.decl.unit == decl.unit and r.decl.begin == decl.begin) { field = r.kind == .field; break; }
    }
    var out = List(RenameEdit).init(a);
    for d in coupled(
        other, a, decl
    ) { for s in uses_by_name(other, a, d, d.begin != decl.begin or d.unit != decl.unit) {
        var text: []const u8 = new_name;
        if (shorthand.contains(span_key(s)))
            text = if (field) fmt.alloc_print(a, $"{new_name} = {old}")
                else fmt.alloc_print(a, $"{old} = {new_name}"); // .新名 = x / .x = 新名（同 rename_edits）
        out.push(.{ .at = s, .text });
    } }
    return out.to_owned_slice();
}

pub fn rename(
    an: *const Analysis, a: mem.Allocator, unit: u32, offset: u32, new_name: []const u8, enc: Encoding
) RenameResult {
    return switch (rename_edits(an, a, unit, offset, new_name)) {
        .why => |w| .{ .why = w },
        .edits => |list| .{ .edit = workspace_edit(an, a, list, enc) },
    };
}

// ---------------------------------------------------------------- 编辑（WorkspaceEdit 的 changes 是 URI → TextEdit[] 的对象）

// 几处改动（可以在几个文件里）→ WorkspaceEdit，文件按第一次出现的先后，没装进来的在后面
pub fn workspace_edit(
    an: *const Analysis, a: mem.Allocator, edits: []const RenameEdit, enc: Encoding, loose: []const LooseFile = &.{}
) protocol.WorkspaceEdit {
    var units = List(u32).init(a);
    defer units.deinit();
    for e in edits {
        if (!units.items.contains(e.at.unit)) units.push(e.at.unit);
    }
    var files = ArrayHashMap([]const u8, []const protocol.TextEdit){};
    for u in units.items {
        var list = List(protocol.TextEdit).init(a);
        for e in edits {
            if (e.at.unit == u) list.push(.{ .range = an.range(e.at, enc), .new_text = e.text });
        }
        files.put(a, lsp.path_to_uri(a, an.path_of(u)).!, list.to_owned_slice());
    }
    for *f in loose {
        const t = lsp.Text.init(a, f.text);
        const list = mem.alloc(a, protocol.TextEdit, f.edits.len);
        for *v, e in list, f.edits {
            v.* = .{
                .new_text = e.text,
                .range = .{ .start = t.position_of(e.at.begin, enc), .end = t.position_of(e.at.end, enc) }
            };
        }
        files.put(a, lsp.path_to_uri(a, f.path).!, list);
    }
    return .{ .changes = files };
}

/// 连着新建一个文件的：documentChanges——先建、写进字，再改别的（建了的在别的改动前面，撤销是一步）
pub fn workspace_edit_with(
    an: *const Analysis, a: mem.Allocator, f: *const NewFile, edits: []const RenameEdit, enc: Encoding
) protocol.WorkspaceEdit {
    const uri = lsp.path_to_uri(a, f.path).!;
    var steps = List(protocol.WorkspaceEditDocumentChangesItem).init(a);
    steps.push(.{ .create_file = .{ .uri } });
    const start = protocol.Position{ .line = 0, .character = 0 };
    const text = protocol.TextEdit{ .range = .{ .start, .end = start }, .new_text = f.text };
    steps.push(.{ .text_document_edit = .{
        .text_document = .{ .uri, .version = null },
        .edits = mem.dupe(a, protocol.TextDocumentEditEditsItem, &.{.{ .text_edit = text }})
    } });
    var units = List(u32).init(a);
    defer units.deinit();
    for e in edits { if (!units.items.contains(e.at.unit)) units.push(e.at.unit); }
    for u in units.items {
        var list = List(protocol.TextDocumentEditEditsItem).init(a);
        for e in edits {
            if (e.at.unit == u) list.push(.{ .text_edit = .{ .range = an.range(e.at, enc), .new_text = e.text } });
        }
        steps.push(.{ .text_document_edit = .{
            .text_document = .{ .uri = lsp.path_to_uri(a, an.path_of(u)).!, .version = null },
            .edits = list.to_owned_slice()
        } });
    }
    return .{ .document_changes = steps.to_owned_slice() };
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "LSP 的查询：改名——类型、字段（解构和结构体字面量的简写拆开）、枚举成员、包里 pub 的函数、绑到简写的局部变量；模块不改" {
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" },
        .{
            "geo.bsl",
            "pub const Vec2 = struct {\n    x: f32,\n    y: f32,\n\n    pub fn zero() Vec2 {\n        return .{ .x = 0, .y = 0 };\n    }\n};\n\npub const Color = enum { red, green };\n\npub fn len2(v: Vec2) f32 {\n    const .{ .x, .y = w } = v;\n    return x * x + w * w;\n}\npub fn make(x: f32, y: f32) Vec2 {\n    return .{ .x, .y };\n}\n"
        },
        .{
            "main.bsl",
            "import .geo.{Vec2, Color};\nimport .geo;\n\npub fn main() void {\n    const v = Vec2{ .x = 1, .y = 2 };\n    const z: Vec2 = Vec2.zero();\n    const c: Color = .red;\n    _ = geo.len2(v) + z.x;\n    _ = c == Color.red;\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "rename", files[0..], "main.bsl");
    defer f.deinit();
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const m = f.unit("main.bsl");
    const g = f.unit("geo.bsl");
    try #expect(f.edits(
        g, f.pos(g, "x: f32"), "px"
    ) == "geo.bsl:13:px = x, geo.bsl:17:px = x, geo.bsl:2:px, geo.bsl:6:px, main.bsl:5:px, main.bsl:8:px");
    try #expect(f.edits(
        m, f.pos(m, "Vec2{"), "Point"
    ) == "geo.bsl:12:Point, geo.bsl:16:Point, geo.bsl:1:Point, geo.bsl:5:Point, main.bsl:1:Point, main.bsl:5:Point, main.bsl:6:Point, main.bsl:6:Point");
    try #expect(f.edits(
        m, f.pos(m, "red;"), "crimson"
    ) == "geo.bsl:10:crimson, main.bsl:7:crimson, main.bsl:9:crimson");
    try #expect(f.edits(g, f.pos(g, "x * x"), "a") == "geo.bsl:13:x = a, geo.bsl:14:a, geo.bsl:14:a");
    try #expect(f.edits(g, f.pos(g, "x: f32, y: f32) Vec2"), "a") == "geo.bsl:16:a, geo.bsl:17:x = a");
    try #expect(f.edits(m, f.pos(m, "len2"), "length2") == "geo.bsl:12:length2, main.bsl:8:length2");
    try #expect(f.edits(m, f.pos(m, "geo.len2"), "g").starts_with("error: a module's name"));
    try #expect(f.edits(m, f.pos(m, "len2"), "has space") == "error: 'has space' isn't a name");
}

test "LSP 的查询：文件改名——别的文件里 import 它的那一段、经模块名用到它的地方跟着换；经别名用的只换 import 里那一段；名字不行的说为什么" {
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" },
        .{ "lib.bsl", "pub fn twice(x: i32) i32 {\n    return x * 2;\n}\n" },
        .{ "other.bsl", "import .lib;\n\npub fn f() i32 {\n    return lib.twice(1);\n}\n" },
        .{
            "main.bsl",
            "import .lib;\nimport .lib.{twice};\nimport .lib as l;\nimport .other;\n\npub fn main() void {\n    _ = lib.twice(1) + twice(2) + l.twice(3) + other.f();\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "rename-file", files[0..], "main.bsl");
    defer f.deinit();
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const lib = f.unit("lib.bsl");
    try #expect(f.file_edits(
        lib, "lib", "util"
    ) == "main.bsl:1:util, main.bsl:2:util, main.bsl:3:util, main.bsl:7:util, other.bsl:1:util, other.bsl:4:util");
    try #expect(f.file_edits(f.unit("other.bsl"), "other", "more") == "main.bsl:4:more, main.bsl:7:more");
    try #expect(f.file_edits(lib, "lib", "my-lib").starts_with("error: 'my-lib' can't be a module's name"));
    try #expect(f.file_edits(f.unit("main.bsl"), "main", "app") == ""); // 没人 import 它
}

test "LSP 的查询：import 里 as 另起的名字——查原来的连着它一起给；改原来的不动它，改它只改这个文件里写着它的；模块另起的名字也能改" {
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" },
        .{ "shapes.bsl", "pub const Box = struct { w: u32 = 1 };\npub fn area(b: Box) u32 {\n    return b.w;\n}\n" },
        .{ "other.bsl", "import .shapes;\n\npub fn f() u32 {\n    return shapes.area(.{});\n}\n" },
        .{
            "main.bsl",
            "import .shapes.{Box as Crate, area as size};\nimport .other as o;\nconst Pair = struct { a: Crate, b: Crate };\npub fn main() void {\n    const p = Pair{ .a = Crate{ .w = 2 }, .b = .{} };\n    _ = size(p.a) + size(p.b) + o.f();\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "rename-as", files[0..], "main.bsl");
    defer f.deinit();
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const m = f.unit("main.bsl");
    const s = f.unit("shapes.bsl");
    const a = f.arena.allocator();
    try #expect(references(f.an, a, s, f.pos(s, "Box = struct"), true, .utf16).len == 7); // 声明、参数、Box、Crate、用 Crate 的三处
    try #expect(references(f.an, a, m, f.pos(m, "Crate, b"), true, .utf16).len == 4);
    try #expect(f.edits(s, f.pos(s, "Box = struct"), "Case")
        == "main.bsl:1:Case, shapes.bsl:1:Case, shapes.bsl:2:Case");
    const crates = "main.bsl:1:Bin, main.bsl:3:Bin, main.bsl:3:Bin, main.bsl:5:Bin";
    try #expect(f.edits(m, f.pos(m, "Crate, area"), "Bin") == crates
        and f.edits(m, f.pos(m, "Crate{"), "Bin") == crates);
    try #expect(f.edits(m, f.pos(m, "size(p.b)"), "volume")
        == "main.bsl:1:volume, main.bsl:6:volume, main.bsl:6:volume");
    try #expect(f.edits(m, f.pos(m, "o.f()"), "more") == "main.bsl:2:more, main.bsl:6:more"
        and f.edits(m, f.pos(m, "o;"), "more") == "main.bsl:2:more, main.bsl:6:more");
}

test "LSP 的查询：接口的方法改名——真当它用过的类型跟着改，刚好满足的不动；从实现那边改也一样；碰着标准库的接口改不了" {
    const files = [_][2][]const u8{
        .{
            "shape.bsl",
            "pub const Shape = interface {\n    fn area(self: *const Self) f32;\n    fn twice(self: *const Self) f32 { return self.area() * 2; }\n};\npub fn total(s: Shape) f32 { return s.area(); }\npub fn grown(s: *const $T) f32 where T: Shape { return s.area() + 1; }\n"
        },
        .{
            "app.bsl",
            "import std.io;\nimport .shape.{Shape, total, grown};\nconst Circle = struct { r: f32, pub fn area(self: *const Circle) f32 { return self.r; } };\nconst Box = struct { w: f32, pub fn area(self: *const Box) f32 { return self.w; } };\nconst Field = struct { h: f32, pub fn area(self: *const Field) f32 { return self.h; } };\nconst Sink = struct { n: usize = 0, pub fn write(self: *Sink, s: []const u8) !void { self.n += s.len; } pub fn flush(self: *Sink) !void { _ = self; } };\npub fn main() !void {\n    const c = Circle{ .r = 1 };\n    const b = Box{ .w = 1 };\n    const f = Field{ .h = 1 };\n    var k = Sink{};\n    try (&k as io.Writer).write(\"x\");\n    _ = total(&c as Shape) + grown(&b) + f.area() + c.area();\n}\n"
        }
    };
    var f = try Fixture.init(testing.allocator(), "rename-iface", files[0..], "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const said = |r: Renamed| => { // 改出来的两份
        var out = List(u8).init(a);
        for name in [_][]const u8{ "shape.bsl", "app.bsl" } {
            const text = f.an.prog.units.items[f.unit(name)].text;
            var at: usize = 0;
            const all = r.edits;
            all.sort_by(|x, y| => x.at.begin < y.at.begin);
            for e in all {
                if (e.at.unit != f.unit(name)) continue;
                out.append_slice(text[at .. e.at.begin as usize]);
                out.append_slice(e.text);
                at = e.at.end as usize;
            }
            out.append_slice(text[at..]);
        }
        return out.items as []const u8;
    };
    const from_iface = said(rename_edits(
        f.an, a, f.unit("shape.bsl"), f.pos(f.unit("shape.bsl"), "area(self"), "size"
    ));
    try #expect(from_iface.contains("fn size(self: *const Self)")
        and from_iface.contains("return self.size() * 2")
        and from_iface.contains("return s.size() + 1"));
    try #expect(from_iface.contains("fn size(self: *const Circle)")
        and from_iface.contains("fn size(self: *const Box)"));
    try #expect(from_iface.contains("fn area(self: *const Field)") and from_iface.contains("f.area() + c.size()"));
    try #expect(said(rename_edits(f.an, a, u, f.pos(u, "area(self: *const Box)"), "size")) == from_iface);
    const alone = said(rename_edits(f.an, a, u, f.pos(u, "area(self: *const Field)"), "size")); // 没当接口用过的：只改自己
    try #expect(alone.contains("f.size() + c.area()") and alone.contains("fn area(self: *const Self)"));
    const why = rename_edits(f.an, a, u, f.pos(u, "write(self: *Sink"), "put");
    try #expect(why is .why w and w.contains("goes with the interface method of that name in the standard library"));
}

test "LSP 的查询：改名连写成字符串的名字一起——#has_field、#has_method 落下了不报错，只会悄悄变成 false" {
    const text =
        \\const Order = struct {
        \\    price: f64,
        \\    pub const limit: u32 = 3;
        \\    pub fn paid(self: Order) bool { return self.price > 0; }
        \\};
        \\const Shape = union(enum) { circle: f64, square: u32 };
        \\
        \\pub fn main() void {
        \\    const o = Order{ .price = 1 };
        \\    _ = .{ #field(o, "price"), #offset_of(Order, "price"), #has_field(Order, "price"), #has_field(Order, "prices") };
        \\    _ = .{ #has_method(Order, "paid"), #has_decl(Order, "limit"), #union_init(Shape, "circle", 2) };
        \\}
        \\
        ;
    var f = try Fixture.init(testing.allocator(), "rename-text", &.{.{ "app.bsl", text }}, "app.bsl");
    defer f.deinit();
    const a = f.arena.allocator();
    const u = f.unit("app.bsl");
    try #expect(f.an.loaded and f.an.w.errors == 0);
    for x in [_].{ []const u8, usize }{
        .{ "price: f64", 6 },
        .{ "paid(self", 2 },
        .{ "limit: u32", 2 },
        .{ "circle: f64", 2 }
    } {
        const was = x.0[0..x.0.index_of_any("(:").!];
        const all = rename_edits(f.an, a, u, f.pos(u, x.0), "other").edits;
        for e in all { try #expect(text[e.at.begin as usize .. e.at.end as usize] == was); }
        if (all.len != x.1) { io.println($"{was}: {all.len} places, want {x.1}"); return error.test_failed; }
    }
}

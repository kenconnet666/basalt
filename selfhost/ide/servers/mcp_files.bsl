//*
给 AI 代理读、改、按文本找代码的工具：read / edit / grep（用户 2026-12-23 要的；MCP 和命令行同一套，分派在 mcp.bsl）。
和通用的读写工具不一样的地方是认得 basalt 的声明（做法自己定的）：
- read 按声明读（`Form.render`、`FormState.fail`、只写 `render`、测试的名字），带上面紧挨着的注释；一次几个声明、几个文件。
  大文件不说读哪时给大纲：每个声明在第几行到第几行。
- edit 按文本换（old 在范围里只能有一处，all 是全换），范围能收到一个声明里（symbol）；不给 old 时整个换掉那个声明、
  删掉它（new 是空的），或者把 new 插在它前面、后面（place）。整个换时 new 没带注释，上面原来的文档注释就留着。
  文件不存在、只给 new 是新建。
  一次调用的几处改动要么都做、要么都不做；写完顺手 check 改过的 .bsl。保留 CRLF 和 BOM。
- grep 按文本（或正则）在文件、文件夹里找：每一处写出在哪个声明里；only 能只要代码里的、注释里的、字符串里的。
  文件夹里跳过 . 开头的、basalt-out、node_modules，还有里面没有直接放着 .bsl 的 build（编出来的东西；叫 build 的源码文件夹
  照常找：2026-12-24 以前一律跳过，selfhost/driver/build 里的一直找不到）、.gitignore 忽略的，默认只看 .bsl（glob 换）。
声明都从语法树上找（outline），不查类型：文件有错、写到一半时一样能用。symbols 工具的大纲也是它。
*//

import std.io;
import std.core.mem;
import std.core.fmt;
import std.core.json;
import std.core.text.ascii;
import std.core.regex;
import std.core.text.{LineIndex, Nearest, Edits, glob_any};
import std.core.collections.{List, RawList};
import basalt.front.phrasebook;
import basalt.syntax.ast;
import basalt.syntax.doc;
import basalt.syntax.lexer;
import basalt.syntax.parser;
import ..dependents.{same_path, skip_folder};

// ---------------------------------------------------------------- 大纲

/// 一个声明：名字（带着外面那几层：Form.render；测试是它的名字）、种类、在文字里的范围（不带上面的注释）、套了几层
pub const Outlined = struct { name: []const u8, kind: []const u8, begin: u32, end: u32, depth: u32 };

/// 文件的大纲，按在文件里的先后：类型里的字段、成员、方法跟在类型后面（depth 多一层）；
/// 类型函数 return 的结构体、函数里写的类型的成员记在那个函数下面
pub fn file_outline(a: mem.Allocator, text: []const u8) []Outlined {
    var diags = lexer.Diags{ .a };
    defer diags.deinit();
    const m = parser.parse(a, text, &diags);
    var out: RawList(Outlined) = .{};
    add_decls(a, m.decls, "", 0, &out);
    out.items.sort_by(before);
    return out.to_owned_slice(a);
}

fn before(x: *const Outlined, y: *const Outlined) bool {
    return if (x.begin != y.begin) x.begin < y.begin else x.depth < y.depth;
}

fn add_decls(a: mem.Allocator, decls: []*ast.Node, prefix: []const u8, depth: u32, out: *RawList(Outlined)) void {
    for n in decls {
        switch (n.data) {
            .fn_decl => |f| {
                const name = dotted(a, prefix, f.name);
                out.push(a, .{ .name, .kind = "fn", .begin = n.span.begin, .end = n.span.end, .depth });
                if (f.body) |b| _ = add_inner(a, b, name, depth + 1, out);
            },
            .test_decl => |t| {
                const kind: []const u8 = if (t.is_bench) "bench" else if (t.is_fuzz) "fuzz" else "test";
                out.push(a, .{ .name = t.name, .kind, .begin = n.span.begin, .end = n.span.end, .depth });
            },
            .var_decl => |v| {
                if (v.name.len == 0) continue;
                const name = dotted(a, prefix, v.name);
                const at = out.items.len;
                out.push(a, .{
                    .name, .kind = if (v.is_const) "const" else "var", .begin = n.span.begin, .end = n.span.end, .depth
                });
                if (v.value) |val| {
                    const kind = add_inner(a, val, name, depth + 1, out);
                    if (kind.len != 0) out.items[at].kind = kind;
                }
            },
            else => {},
        }
    }
}

// n 里面写的类型（n 自己，或者类型函数 return 的那个）：字段、方法记到 name 下面。n 自己就是类型时给它的种类
fn add_inner(a: mem.Allocator, n: *ast.Node, name: []const u8, depth: u32, out: *RawList(Outlined)) []const u8 {
    var nodes: RawList(*ast.Node) = .{};
    defer nodes.deinit(a);
    ast.walk(a, n, &nodes);
    for x in nodes.items {
        // 套在别的类型里面的由那个类型自己的那一层记（它的方法、常量经 add_decls 走到）
        if (x != n and inside_type(nodes.items, x)) continue;
        switch (x.data) {
            .container_type => |c| {
                for f in c.fields {
                    const last = f.value ?? f.ty; // 字段的范围只有名字：算到类型、默认值的结尾
                    out.push(a, .{
                        .name = dotted(a, name, f.name), .kind = if (c.kind == .enum_) "member" else "field",
                        .begin = f.span.begin, .end = if (last) |node| node.span.end else f.span.end, .depth
                    });
                }
                add_decls(a, c.decls, name, depth, out);
            },
            .interface_type => |it| add_decls(a, it.methods, name, depth, out),
            else => {},
        }
    }
    return switch (n.data) {
        .container_type => |c| switch (c.kind) { .struct_ => "struct", .enum_ => "enum", .union_ => "union" },
        .interface_type => "interface",
        else => "",
    };
}

fn inside_type(nodes: []const *ast.Node, x: *const ast.Node) bool {
    for y in nodes {
        if (y == x or (y.data != .container_type and y.data != .interface_type)) continue;
        if (y.span.begin <= x.span.begin and x.span.end <= y.span.end) return true;
    }
    return false;
}

fn dotted(a: mem.Allocator, prefix: []const u8, name: []const u8) []const u8 {
    return if (prefix.len == 0) name else fmt.alloc_print(a, $"{prefix}.{name}");
}

/// 叫 path 的声明：全名一样的；没有就是末尾几段一样的（render 找到 Form.render）
pub fn find_declared(a: mem.Allocator, entries: []const Outlined, path: []const u8) []Outlined {
    var out: RawList(Outlined) = .{};
    for e in entries { if (e.name == path) out.push(a, e); }
    if (out.items.len != 0) return out.to_owned_slice(a);
    for e in entries {
        if (e.kind != "test"
                and e.name.len > path.len
                and e.name.ends_with(path)
                and e.name[e.name.len - path.len - 1] == '.')
            out.push(a, e);
    }
    return out.to_owned_slice(a);
}

// 没找到时提几个名字像的
fn alike(a: mem.Allocator, entries: []const Outlined, path: []const u8) []const u8 {
    const last = if (path.last_index_of(".")) |k| path[k + 1 ..] else path;
    var out: RawList(u8) = .{};
    var n: u32 = 0;
    for e in entries {
        const own = if (e.name.last_index_of(".")) |k| e.name[k + 1 ..] else e.name;
        if (last.len == 0 or n == 8 or !contains_ignore_case(own, last)) continue;
        out.append_slice(a, if (n == 0) "; close names: " else ", ");
        out.append_slice(a, e.name);
        n += 1;
    }
    return out.to_owned_slice(a);
}

// 同一个文件夹里别的 .bsl 文件里叫这个名字的声明：同文件夹的 pub 名字不用 import 就看得见，常常记错写在哪个文件
const Nearby = struct { path: []const u8, text: []const u8, found: []Outlined };

const nearby_files: usize = 200; // 文件夹里的文件比这多就不一个个翻了

fn declared_nearby(t: *Tools, a: mem.Allocator, path: []const u8, name: []const u8) []Nearby {
    var out: RawList(Nearby) = .{};
    const dir = io.path.parent(path);
    const entries = t.fs.read_dir(a, dir) catch return &.{};
    if (entries.len > nearby_files) return &.{};
    const last = if (name.last_index_of(".")) |k| name[k + 1 ..] else name;
    for x in entries {
        if (x.is_dir or !x.name.ends_with(".bsl")) continue;
        const other = io.path.join(a, dir, x.name);
        if (same_path(other, path)) continue;
        const text = io.read_file(t.fs, a, other) catch continue;
        if (!text.contains(last)) continue; // 没提到这个名字的不用解析
        const found = find_declared(a, file_outline(a, text), name);
        if (found.len != 0) out.push(a, .{ .path = other, .text, .found });
    }
    return out.to_owned_slice(a);
}

// 接在“这个文件里没有”后面的那半句：在同文件夹的哪个文件第几行
fn nearby_note(t: *Tools, a: mem.Allocator, others: []const Nearby) []const u8 {
    var out: RawList(u8) = .{};
    for n, i in others, [0..) {
        const ix = LineIndex.init(a, n.text);
        out.append_slice(a, if (i == 0) "; it is declared in " else ", ");
        out.append_slice(a, fmt.alloc_print(a, $"{t.shown(a, n.path)}:{ix.line_of(n.found[0].begin)}"));
    }
    return out.to_owned_slice(a);
}

fn contains_ignore_case(s: []const u8, needle: []const u8) bool {
    var i: usize = 0;
    while (i + needle.len <= s.len) : (i += 1) {
        if (ascii.eql_ignore_case(s[i .. i + needle.len], needle)) return true;
    }
    return false;
}

const Range = struct { begin: u32, end: u32 };

// 声明连着上面紧挨着的注释、属性那几行（声明前面这一行只有空白时：从那几行的行首起），到声明的结尾（后面的 ; 也算）
fn block(ix: *const LineIndex, e: Outlined) Range {
    const text = ix.text;
    var end = e.end;
    if (end < text.len and text[end] == ';') end += 1;
    var line = ix.line_of(e.begin);
    const first = ix.line_start(line);
    if (text[first..e.begin].trim().len != 0) return .{ .begin = e.begin, .end }; // 一行里写了几个（单行结构体的字段）
    while (line > 1) {
        const above = ix.line_text(line - 1).trim();
        if (above.ends_with("*//") and !above.starts_with("//*")) { // 成块的注释：一直到它开头的那一行
            var top = line - 1;
            while (top > 1 and !ix.line_text(top).trim().starts_with("//*")) top -= 1;
            line = top;
            continue;
        }
        if (!above.starts_with("//") and !doc.attributes_only(above)) break;
        line -= 1;
    }
    return .{ .begin = ix.line_start(line), .end };
}

// 有几行：最后的换行后面那个空行不算
fn line_total(ix: *const LineIndex) u32 {
    const n = ix.count();
    return if (n > 1 and ix.line_text(n).len == 0) n - 1 else n;
}

// ---------------------------------------------------------------- symbols

/// 文件的声明，一行一个：行号、种类、名字，成员缩进（symbols 工具）
pub fn symbols_tool(t: *Tools, a: mem.Allocator, file: []const u8, out: *Lines) void {
    const path = t.absolute(a, file);
    const text = io.read_file(t.fs, a, path) catch {
        out.fail($"error: can't read {t.shown(a, path)}");
        return;
    };
    const ix = LineIndex.init(a, text);
    for e in file_outline(a, text) {
        out.add($"{indent(e.depth)}{ix.line_of(e.begin)}: {shown_kind(e.kind)} {shown_name(a, e)}");
    }
}

fn indent(depth: u32) []const u8 {
    const pad = "                                        ";
    return pad[0..#min(depth * 2, pad.len)];
}

// 大纲里显示的名字：只要最后一段（缩进已经说明在谁里面）；测试带上引号
fn shown_name(a: mem.Allocator, e: Outlined) []const u8 {
    if (e.kind == "test" or e.kind == "bench" or e.kind == "fuzz") return fmt.alloc_print(a, $"{e.kind} \"{e.name}\"");
    return if (e.depth == 0) e.name else if (e.name.last_index_of(".")) |k| e.name[k + 1 ..] else e.name;
}

fn shown_kind(kind: []const u8) []const u8 {
    return if (kind == "test" or kind == "bench" or kind == "fuzz") "fn" else kind;
}

// ---------------------------------------------------------------- read

pub const ReadItem = struct {
    file: []const u8,
    symbol: ?[]const u8 = null,
    symbols: ?[]const []const u8 = null,
    line: ?i64 = null,
    end_line: ?i64 = null,
};

pub const ReadArgs = struct {
    file: ?[]const u8 = null,
    symbol: ?[]const u8 = null,
    symbols: ?[]const []const u8 = null,
    line: ?i64 = null,
    end_line: ?i64 = null,
    items: ?[]const ReadItem = null,
};

const whole_file_lines: u32 = 400; // 不说读哪时，比这长的文件只给大纲
const default_span: i64 = 60; // 只给了 line 时读几行

pub fn read_tool(t: *Tools, a: mem.Allocator, args: ReadArgs, out: *Lines) void {
    out.max_lines = 800;
    out.max_bytes = 64 * 1024;
    var items = List(ReadItem).init(a);
    defer items.deinit();
    if (args.file) |file| {
        items.push(.{
            .file,
            .symbol = args.symbol,
            .symbols = args.symbols,
            .line = args.line,
            .end_line = args.end_line
        });
    }
    if (args.items) |xs| items.append_slice(xs);
    if (items.items.len == 0) out.fail($"error: give 'file' (with 'symbol', 'symbols' or 'line'), or 'items'");
    var given = false;
    for it in items.items { given = read_one(t, a, it, out) or given; }
    if (given) out.failed = false; // 有的没找到（那一行留着）、别的读到了：不算整个出错，免得拿到的人全部重来
}

// 一个声明：标题行（哪个文件、哪一种、名字、第几行到第几行）和它的那几行
fn show_declared(out: *Lines, ix: *const LineIndex, shown: []const u8, e: Outlined) void {
    const r = block(ix, e);
    const from = ix.line_of(r.begin);
    const to = ix.line_of(r.end -| 1);
    out.add($"== {shown}  {shown_kind(e.kind)} {e.name}  (lines {from}-{to} of {line_total(ix)})");
    show_lines(out, ix, from, to);
}

// 给出了内容是 true（一个也没读到是 false）
fn read_one(t: *Tools, a: mem.Allocator, it: ReadItem, out: *Lines) bool {
    const path = t.absolute(a, it.file);
    const text = io.read_file(t.fs, a, path) catch {
        out.fail($"error: can't read {t.shown(a, path)}");
        return false;
    };
    const ix = LineIndex.init(a, text);
    const total = line_total(&ix);
    const shown = t.shown(a, path);
    var names = List([]const u8).init(a);
    defer names.deinit();
    if (it.symbol) |s| names.push(s);
    if (it.symbols) |xs| names.append_slice(xs);
    if (names.items.len != 0) {
        const entries = file_outline(a, text);
        var any = false;
        for name in names.items {
            const found = find_declared(a, entries, name);
            for e in found {
                any = true;
                show_declared(out, &ix, shown, e);
            }
            if (found.len != 0) continue;
            // 这个文件里没有：同文件夹别的文件里有就读那里的（标题行写着是哪个文件）
            const others = declared_nearby(t, a, path, name);
            if (others.len == 0) out.fail($"error: no declaration named '{name}' in {shown}{alike(a, entries, name)}");
            for n in others {
                const there = LineIndex.init(a, n.text);
                out.add($"(not in {shown}: '{name}' is declared in {t.shown(a, n.path)})");
                for e in n.found {
                    any = true;
                    show_declared(out, &there, t.shown(a, n.path), e);
                }
            }
        }
        return any;
    }
    if (it.line) |l| {
        const from = #max(1, #min(l, total as i64)) as u32;
        const to = #max(from as i64, #min(it.end_line ?? (l + default_span - 1), total as i64)) as u32;
        out.add($"== {shown}  (lines {from}-{to} of {total})");
        show_lines(out, &ix, from, to);
        return true;
    }
    if (total <= whole_file_lines) {
        out.add($"== {shown}  ({total} lines)");
        show_lines(out, &ix, 1, total);
        return true;
    }
    // 长文件：只给大纲（字段、枚举成员不列：它们在类型的那几行里；要全的用 symbols）
    out.add($"== {shown}  ({total} lines: its declarations with their lines; read them by 'symbol' or a 'line' range)");
    for e in file_outline(a, text) {
        if (e.kind == "field" or e.kind == "member") continue;
        const from = ix.line_of(e.begin);
        const to = ix.line_of(e.end -| 1);
        if (from == to) {
            out.add($"{indent(e.depth)}{from}: {shown_kind(e.kind)} {shown_name(a, e)}");
        } else {
            out.add($"{indent(e.depth)}{from}-{to}: {shown_kind(e.kind)} {shown_name(a, e)}");
        }
    }
    return true;
}

// 第 from～to 行，每行前面是行号
fn show_lines(out: *Lines, ix: *const LineIndex, from: u32, to: u32) void {
    for l in [from .. to + 1) { out.add($"{l:>5}| {ix.line_text(l)}"); }
}

// ---------------------------------------------------------------- edit

pub const EditItem = struct {
    file: []const u8,
    old: ?[]const u8 = null,
    new: []const u8 = "",
    symbol: ?[]const u8 = null,
    place: ?[]const u8 = null, // replace（默认）、before、after
    all: bool = false,
};

pub const EditArgs = struct {
    file: ?[]const u8 = null,
    old: ?[]const u8 = null,
    new: []const u8 = "",
    symbol: ?[]const u8 = null,
    place: ?[]const u8 = null,
    all: bool = false,
    edits: ?[]const EditItem = null,
    dry_run: bool = false,
    check: bool = true,
};

// 一处改动：原文 [begin, end) 换成 text；what 是给人看的说法
const Change = struct { begin: u32, end: u32, text: []const u8, what: []const u8 };

// 一次调用里的一个文件
const Doc = struct {
    path: []const u8,
    text: ?[]const u8, // null：还没有这个文件
    ix: LineIndex,
    crlf: bool,
    entries: ?[]Outlined = null,
    changes: RawList(Change) = .{},
    create: ?[]const u8 = null,

    fn outline_of(self: *Doc, a: mem.Allocator) []Outlined {
        if (self.entries == null) self.entries = file_outline(a, self.text ?? "");
        return self.entries;
    }
};

pub fn edit_tool(t: *Tools, a: mem.Allocator, args: EditArgs, out: *Lines) void {
    var items = List(EditItem).init(a);
    defer items.deinit();
    if (args.file) |file| {
        items.push(.{
            .file,
            .old = args.old,
            .new = args.new,
            .symbol = args.symbol,
            .place = args.place,
            .all = args.all
        });
    }
    if (args.edits) |xs| items.append_slice(xs);
    if (items.items.len == 0) {
        out.fail($"error: give 'file' with 'old' / 'new' / 'symbol', or 'edits' (a list of them)");
        return;
    }
    var docs: RawList(*Doc) = .{};
    defer docs.deinit(a);
    for it in items.items { plan(t, a, doc_of(t, a, &docs, t.absolute(a, it.file)), it, out); }
    // 每个文件的新内容都算出来了才写：一处不对就都不写
    var results: RawList([]const u8) = .{};
    defer results.deinit(a);
    for d in docs.items {
        if (d.create) |text| {
            results.push(a, text);
            continue;
        }
        var ed = Edits.init(d.text ?? "");
        defer ed.deinit(a);
        var done: ?[]const u8 = null;
        var fits = true;
        for c in d.changes.items { ed.replace(a, c.begin, c.end, c.text) catch { fits = false; }; }
        if (fits) done = ed.apply(a) catch null;
        if (done == null) out.fail($"error: two edits of {t.shown(a, d.path)} overlap: send them one after the other");
        results.push(a, done ?? "");
    }
    if (out.failed) {
        out.add($"nothing was written: fix the edit(s) above and send them all again");
        return;
    }
    for d, i in docs.items, [0..) {
        const shown = t.shown(a, d.path);
        if (!args.dry_run) {
            if (d.create != null) t.fs.make_path(io.path.parent(d.path)) catch {};
            io.write_file(t.fs, d.path, results.items[i]) catch {
                out.fail($"error: can't write {shown}");
                continue;
            };
        }
        const verb: []const u8 = if (args.dry_run) "(dry run) " else "";
        if (d.create) |text| out.add($"{shown}: {verb}created ({count_lines(text)} lines)");
        for c in d.changes.items { out.add($"{shown}:{d.ix.line_of(c.begin)}: {verb}{c.what}"); }
    }
    if (args.dry_run or !args.check or out.failed) return;
    // 改过的 .bsl 查一遍：报的问题不算这次调用出错（改动已经写了）
    var seen: RawList([]const u8) = .{};
    defer seen.deinit(a);
    for d in docs.items {
        if (!d.path.ends_with(".bsl")) continue;
        var found = Lines{ .a, .unlimited = true };
        t.check(a, .{ .file = d.path, .hints = false }, &found); // 改完只看错误和警告
        var rest: []const u8 = found.text();
        while (rest.len != 0) {
            const stop = rest.index_of_byte('\n') ?? rest.len;
            const l = rest[0..stop];
            rest = if (stop < rest.len) rest[stop + 1 ..] else rest[rest.len..];
            var again = false;
            for s in seen.items { again = again or s == l; }
            if (again) continue;
            seen.push(a, l);
            out.add($"check: {l}");
        }
    }
}

// 这次调用里叫 path 的文件：头一回用到时读进来
fn doc_of(t: *Tools, a: mem.Allocator, docs: *RawList(*Doc), path: []const u8) *Doc {
    for d in docs.items { if (d.path == path) return d; }
    const d = mem.create(a, Doc);
    const text: ?[]const u8 = io.read_file(t.fs, a, path) catch null;
    d.* = .{ .path, .text, .ix = LineIndex.init(a, text ?? ""), .crlf = (text ?? "").contains("\r\n") };
    docs.push(a, d);
    return d;
}

// 一处改动对到文件上：记进 d.changes / d.create；不对时记下出错
fn plan(t: *Tools, a: mem.Allocator, d: *Doc, it: EditItem, out: *Lines) void {
    const shown = t.shown(a, d.path);
    const text = d.text ?? {
        if (it.old != null or it.symbol != null) {
            out.fail($"error: can't read {shown} (to create a file give only 'new')");
        } else if (d.create != null) {
            out.fail($"error: {shown} is created twice");
        } else {
            d.create = it.new;
        }
        return;
    };
    const new = if (d.crlf) to_crlf(a, it.new) else it.new;
    const place = it.place ?? "replace";
    if (place != "replace" and place != "before" and place != "after") {
        out.fail($"error: 'place' is replace, before or after (got '{place}')");
        return;
    }
    if (it.symbol) |name| {
        const entries = d.outline_of(a);
        const found = find_declared(a, entries, name);
        if (found.len == 0) {
            // 只说在哪，不替着改别的文件
            const where = nearby_note(t, a, declared_nearby(t, a, d.path, name));
            out.fail($"error: no declaration named '{name}' in {shown}{alike(a, entries, name)}{where}");
            return;
        }
        if (found.len > 1) {
            var where: []const u8 = "";
            for e in found { where = fmt.alloc_print(a, $"{where} {e.name} (line {d.ix.line_of(e.begin)})"); }
            out.fail($"error: '{name}' names {found.len} declarations in {shown}:{where}; write more of the path");
            return;
        }
        const r = block(&d.ix, found[0]);
        if (it.old) |old| {
            if (place != "replace") {
                out.fail($"error: 'place' goes with 'symbol' alone, not with 'old'");
                return;
            }
            replace_in(a, d, r, old, new, it.all, fmt.alloc_print(a, $"{shown} in {found[0].name}"), out);
            return;
        }
        const lines = d.ix.line_of(r.end -| 1) - d.ix.line_of(r.begin) + 1;
        const nl: []const u8 = if (d.crlf) "\r\n" else "\n";
        if (place == "before") {
            const with = if (new.ends_with("\n")) new else fmt.alloc_print(a, $"{new}{nl}");
            d.changes.push(a, .{
                .begin = r.begin, .end = r.begin, .text = with,
                .what = fmt.alloc_print(a, $"inserted {count_lines(new)} line(s) before {found[0].name}")
            });
        } else if (place == "after") {
            const eol = line_end_of(text, r.end);
            const body = if (new.ends_with("\n")) new[0 .. new.len - nl.len] else new;
            d.changes.push(a, .{
                .begin = eol, .end = eol, .text = fmt.alloc_print(a, $"{nl}{body}"),
                .what = fmt.alloc_print(a, $"inserted {count_lines(new)} line(s) after {found[0].name}")
            });
        } else if (new.len == 0) {
            // 删掉：连这几行的换行一起；前后都是空行时少留一个
            var begin = r.begin;
            var end = line_end_of(text, r.end);
            if (end < text.len) end = d.ix.line_start(d.ix.line_of(end) + 1);
            const first = d.ix.line_of(begin);
            const whole_lines = begin == d.ix.line_start(first);
            if (!whole_lines) end = r.end;
            if (whole_lines and first > 1 and d.ix.line_text(first - 1).trim().len == 0
                    and (end >= text.len or d.ix.line_text(d.ix.line_of(end)).trim().len == 0))
                begin = d.ix.line_start(first - 1);
            d.changes.push(a, .{
                .begin, .end, .text = "", .what = fmt.alloc_print(a, $"deleted {found[0].name} ({lines} line(s))")
            });
        } else {
            const body = if (new.ends_with("\n")) new[0 .. new.len - nl.len] else new; // 声明后面的换行还在
            // new 没带注释、属性时上面原来的那几行留着（只换声明自己）：改一个函数不必把它的文档再抄一遍
            const head = new.trim_start();
            const own = d.ix.line_start(d.ix.line_of(found[0].begin));
            const keep = r.begin < own and !head.starts_with("//") and !head.starts_with("@");
            d.changes.push(a, .{
                .begin = if (keep) own else r.begin, .end = r.end, .text = body,
                .what = fmt.alloc_print(a, $"replaced {found[0].name} ({lines} line(s) with {count_lines(body)})")
            });
        }
        return;
    }
    const old = it.old ?? "";
    if (old.len == 0) {
        out.fail($"error: {shown} exists: give 'old' (the text to replace) or 'symbol' (a declaration)");
        return;
    }
    replace_in(a, d, .{ .begin = 0, .end = text.len as u32 }, old, new, it.all, shown, out);
}

// 范围 r 里的 old 换成 new：只能有一处，all 时全换
fn replace_in(
    a: mem.Allocator, d: *Doc, r: Range, old_given: []const u8, new: []const u8, all: bool, where: []const u8,
    out: *Lines
) void {
    const text = d.text.!;
    const old = if (d.crlf) to_crlf(a, old_given) else old_given;
    if (old.len == 0) {
        out.fail($"error: 'old' is empty");
        return;
    }
    var spots: RawList(u32) = .{};
    defer spots.deinit(a);
    var at: usize = r.begin;
    while (at + old.len <= r.end) {
        const k = text[at..r.end].index_of(old) ?? break;
        spots.push(a, (at + k) as u32);
        at += k + old.len;
    }
    if (spots.items.len == 0) {
        out.fail($"error: 'old' isn't in {where}{near(a, d, r, old)}");
        return;
    }
    if (spots.items.len > 1 and !all) {
        var lines: []const u8 = "";
        for s, i in spots.items, [0..) {
            if (i < 6) lines = fmt.alloc_print(a, $"{lines} {d.ix.line_of(s)}");
        }
        out.fail($"error: 'old' is in {where} {spots.items.len} times (lines{lines}): give more of the text around it, a 'symbol' to look inside, or all=true");
        return;
    }
    for s in spots.items {
        d.changes.push(a, .{
            .begin = s, .end = s + (old.len as u32), .text = new,
            .what = fmt.alloc_print(a, $"replaced {count_lines(old)} line(s) with {count_lines(new)}")
        });
    }
}

// old 没找到时：它的第一行在不在（缩进不算）
fn near(a: mem.Allocator, d: *const Doc, r: Range, old: []const u8) []const u8 {
    var first = old;
    while (first.len != 0) { // 第一个不是空白的行
        const stop = first.index_of_byte('\n') ?? first.len;
        if (first[0..stop].trim().len != 0) {
            first = first[0..stop].trim();
            break;
        }
        first = if (stop < first.len) first[stop + 1 ..] else first[first.len..];
    }
    if (first.len == 0) return "";
    const to = d.ix.line_of(r.end -| 1);
    for l in [d.ix.line_of(r.begin) .. to + 1) {
        if (d.ix.line_text(l).trim() == first)
            return fmt.alloc_print(
                a,
                $": its first line is on line {l}, but the indentation or the lines after it differ (read those lines again)"
            );
    }
    return ": not even its first line is there (read the place again; the file may have changed)";
}

fn to_crlf(a: mem.Allocator, s: []const u8) []const u8 {
    if (s.index_of_byte('\n') == null or s.contains("\r\n")) return s;
    var out: RawList(u8) = .{};
    for c in s {
        if (c == '\n') out.push(a, '\r');
        out.push(a, c);
    }
    return out.to_owned_slice(a);
}

// off 所在那一行的行尾（换行前面；\r\n 的 \r 前面）
fn line_end_of(text: []const u8, off: u32) u32 {
    var e: usize = off;
    while (e < text.len and text[e] != '\n') e += 1;
    if (e > off and text[e - 1] == '\r') e -= 1;
    return e as u32;
}

fn count_lines(s: []const u8) usize {
    if (s.len == 0) return 0;
    var n: usize = 1;
    for c, i in s, [0..) { if (c == '\n' and i + 1 < s.len) n += 1; }
    return n;
}

// ---------------------------------------------------------------- grep

pub const GrepArgs = struct {
    pattern: ?[]const u8 = null,
    patterns: ?[]const []const u8 = null,
    path: []const u8 = ".",
    paths: ?[]const []const u8 = null,
    regex: bool = false,
    ignore_case: bool = false,
    only: ?[]const u8 = null, // code、comments、strings
    glob: []const u8 = "*.bsl",
    context: i64 = 0,
    files_only: bool = false,
};

const Part = enum { any, code, comments, strings };

// 一个要找的：字面的（不分大小写时两边都换成小写再比）或者编好的正则
const Wanted = struct {
    text: []const u8,
    re: ?*regex.Regex = null,
    fold: bool = false,

    // line 里从 from 起的第一处：[start, end)
    fn next(self: *const Wanted, a: mem.Allocator, line: []const u8, from: usize) ?Range {
        if (self.re) |re| {
            const m = re.find_at(line, from) ?? return null;
            return .{ .begin = m.start as u32, .end = m.end as u32 };
        }
        if (from > line.len) return null;
        const hay = if (self.fold) line.to_lower_ascii(a) else line;
        const k = hay[from..].index_of(self.text) ?? return null;
        return .{ .begin = (from + k) as u32, .end = (from + k + self.text.len) as u32 };
    }
};

const max_file_bytes: usize = 4 * 1024 * 1024;

// ---------------------------------------------------------------- 按名字找声明，不用给文件

const Named = struct {
    rank: u8, far: u8, name: []const u8, line: []const u8,
    small: bool = false, // 字段、枚举成员：同样像的里排在模块、类型、函数后面

    fn less(x: *const Named, y: *const Named) bool {
        if (x.rank != y.rank) return x.rank < y.rank;
        if (x.far != y.far) return x.far < y.far;
        return if (x.small != y.small) y.small else x.name.len < y.name.len;
    }
};

/// where 里（空的：当前目录和标准库）所有 .bsl 里名字对得上 query 的声明。只解析、不分析：整个标准库一眨眼
pub fn search_files(t: *Tools, a: mem.Allocator, where: []const u8, asked: []const u8, out: *Lines) void {
    var query = asked.trim();
    for word in [_][]const u8{ "pub ", "fn ", "const ", "var ", "struct ", "enum ", "union ", "test " } { // 照声明的样子写的：fn parse
        if (query.strip_prefix(word)) |rest| query = rest.trim_start();
    }
    query = query.trim_end("()");
    if (query.len == 0) return out.fail($"error: give 'query' (a name or part of one)");
    var roots = List([]const u8).init(a);
    defer roots.deinit();
    if (where.len == 0) {
        const here = t.absolute(a, ".");
        roots.push(here);
        if (t.folder_of(a, "std")) |std_root| { if (!std_root.starts_with(here)) roots.push(std_root); }
    } else {
        roots.push(t.folder_of(a, where) ?? return out.fail($"error: no file, folder or module '{where}'"));
    }
    var hits: RawList(Named) = .{};
    defer hits.deinit(a);
    var files: usize = 0;
    var like = Nearest.to(query); // 一个都没有时：像不像打错了
    for root, r in roots.items, [0..) {
        var paths = List([]const u8).init(a);
        defer paths.deinit();
        if (io.walk_unignored(t.fs, a, root, |e| => skip_folder(root, e))) |rels| {
            for rel in rels { if (rel.ends_with(".bsl")) paths.push(io.path.join(a, root, rel)); }
        } else |_| paths.push(root); // 一个文件的模块
        for path in paths.items {
            const text = io.read_file(t.fs, a, path) catch continue;
            files += 1;
            const in_std = r != 0 or where.starts_with("std");
            named_module(t, a, path, root, text, query, in_std, &hits);
            if (text.len <= max_file_bytes) named_in(t, a, path, text, query, in_std, &hits, &like);
        }
    }
    hits.items.sort_by(Named.less);
    var shown = hits.items;
    if (shown.len != 0 and shown[0].rank < 4) { // 照词头对上的、夹在词中间的：有更像的就不列
        const most: u8 = if (shown[0].rank < 3) 2 else 3;
        while (shown[shown.len - 1].rank > most) shown = shown[0 .. shown.len - 1];
    }
    // 搜到的里就有叫这个名字的、给人用的：不用说别的。只对上一半、或者那个是自己用的（text 里早有 first_invalid，搜 is_utf8 却只看到一个
    // 不 pub 的，2027-01-01 因此又造了一份）：登记过的写法也说
    const exact = shown.any(|h| => h.rank == 0 and h.far != 3);
    const how = if (exact) &.{} else phrasebook.known_as(a, query);
    for x in how { out.add($"in basalt: {x}"); } // 放在前面：搜 mmap 的人要的是 io.MappedFile，不是底下那几个系统调用
    for *h in shown[0..#min(shown.len, 60)] { out.add($"{h.line}"); }
    if (shown.len > 60) out.add($"(… {shown.len - 60} more; narrow the query)");
    if (shown.len != 0) return;
    const typo = if (how.len != 0) "" else like.pick(); // 说得出这里怎么写的：不用再猜是不是打错了
    out.add($"no declaration matches '{query}' in {files} file(s){if (typo.len == 0) "" else fmt.alloc_print(a, $"; the closest name is '{typo}'")}");
}

// 标准库里垫在底下的：自带的 C 库、各系统的那一份（fs_os.windows.bsl）。写程序用不着直接叫它们
fn behind(path: []const u8) bool {
    return path.contains("/std/crt/") or io.path.file_name(path).contains("_os.");
}

// 模块自己叫这个名字：zstd.bsl、compress/index.bsl。带上它说明的头一句
fn named_module(
    t: *Tools, a: mem.Allocator, path: []const u8, root: []const u8, text: []const u8, query: []const u8, in_std: bool,
    hits: *RawList(Named)
) void {
    const file = io.path.stem(path);
    const folder = io.path.parent(path);
    const name = if (file == "index") io.path.file_name(folder) else file;
    const rank = match_rank(name, query) ?? return;
    if (rank >= 3 or (file == "index" and folder == root)) return;
    const below = (if (file == "index") folder else path[0 .. path.len - ".bsl".len])[#min(root.len + 1, path.len)..];
    const module = below.replace(a, "/", ".").replace(a, "\\", ".");
    var about: []const u8 = "";
    for line in text.lines() {
        about = line.trim().trim("/*! ");
        if (about.len != 0) break;
    }
    if (about.starts_with("import ") or about.starts_with("pub ")) about = ""; // 没写说明
    hits.push(a, .{
        .rank, .far = if (in_std) 2 else 0, .name,
        .line = fmt.alloc_print(
            a, $"{t.shown(a, path)}:1:1: module {if (in_std) "std." else ""}{module}  | {clipped(about)}"
        )
    });
}

// 声明里名字写在第几个字节：前面是空白的头一个（属性里引着的 "name" 不算）
fn name_at(text: []const u8, name: []const u8) u32 {
    var at: usize = 0;
    while (text[at..].index_of(name)) |k| : (at += k + 1) {
        const i = at + k;
        if (i == 0 or ascii.is_space(text[i - 1])) return i as u32;
    }
    return 0;
}

// 名字前面写着的 @also_called("fetch", "download") 里有对得上的：对上的程度（凑巧的不算）
fn also_called(head: []const u8, query: []const u8) ?u8 {
    const .{ .tail = rest } = head.split_once("@also_called(") ?? return null;
    var best: ?u8 = null;
    for part in rest[0 .. rest.index_of(")") ?? rest.len].split(",") {
        const rank = match_rank(part.trim().trim("\""), query) ?? continue;
        if (rank < 3) best = #min(best ?? rank, rank);
    }
    return best;
}

fn named_in(
    t: *Tools, a: mem.Allocator, path: []const u8, text: []const u8, query: []const u8, in_std: bool,
    hits: *RawList(Named), like: *Nearest
) void {
    var ix: ?LineIndex = null;
    for e in file_outline(a, text) {
        if (e.kind in .{ "test", "fuzz" }) continue;
        const last = if (e.name.last_index_of(".")) |dot| e.name[dot + 1 ..] else e.name;
        const own = match_rank(last, query);
        if (own == null) like.offer(last);
        const from = name_at(text[e.begin..e.end], last) + e.begin; // 上面带着 @also_called(…) 的：给写名字的那一行
        const other = if ((own ?? 9) >= 3) also_called(text[e.begin..from], query) else null; // 别处的叫法
        const rank = other ?? own ?? continue;
        if (ix == null) ix = .init(a, text);
        const at = ix.line_of(from);
        const words = ix.line_text(at).trim();
        const hidden = in_std and e.kind not in .{ "field", "member" } and !words.starts_with("pub "); // 标准库里自己用的：排在后面
        hits.push(a, .{
            .rank,
            .far = if (hidden or in_std and behind(path)) 3 else if (in_std) 2 else 0,
            .name = e.name,
            .small = e.kind in .{ "field", "member" },
            .line = fmt.alloc_print(
                a, $"{t.shown(a, path)}:{at}:{ix.col_of(from)}: {e.kind} {e.name}  | {clipped(words)}"
            )
        });
    }
}

pub fn grep_tool(t: *Tools, a: mem.Allocator, args: GrepArgs, out: *Lines) void {
    var texts = List([]const u8).init(a);
    defer texts.deinit();
    if (args.pattern) |p| texts.push(p);
    if (args.patterns) |ps| texts.append_slice(ps);
    var wanted: RawList(Wanted) = .{};
    defer wanted.deinit(a);
    for p in texts.items {
        if (p.len == 0) continue;
        if (args.regex) {
            const re = mem.create(a, regex.Regex);
            re.* = regex.compile(a, if (args.ignore_case) fmt.alloc_print(a, $"(?i){p}") else p) catch |e| {
                out.fail($"error: '{p}' isn't a regular expression this understands ({#error_name(e)}); without regex=true it is searched as plain text");
                return;
            };
            wanted.push(a, .{ .text = p, .re });
        } else {
            // 照 grep 的习惯写了 a\|b 的：几个里对上一个就算
            var rest = p;
            while (rest.len != 0) {
                const k = rest.index_of("\\|") ?? rest.len;
                const one = rest[0..k];
                if (one.len != 0)
                    wanted.push(a, .{
                        .text = if (args.ignore_case) one.to_lower_ascii(a) else one,
                        .fold = args.ignore_case
                    });
                rest = if (k < rest.len) rest[k + 2 ..] else rest[rest.len..];
            }
        }
    }
    if (wanted.items.len == 0) {
        out.fail($"error: give 'pattern' (or 'patterns')");
        return;
    }
    var part = Part.any;
    if (args.only) |o| {
        part = if (o == "code") .code else if (o == "comments") .comments else if (o == "strings") .strings else {
            out.fail($"error: 'only' is code, comments or strings (got '{o}')");
            return;
        };
    }
    var roots = List([]const u8).init(a);
    defer roots.deinit();
    if (args.paths) |ps| { for p in ps { roots.push(t.absolute(a, p)); } }
    if (args.paths == null or args.path != ".") roots.push(t.absolute(a, args.path));
    var files = List([]const u8).init(a);
    defer files.deinit();
    var under: []const u8 = "";
    for root in roots.items {
        under = if (under.len == 0) t.shown(a, root) else fmt.alloc_print(a, $"{under}, {t.shown(a, root)}");
        if (io.walk_unignored(t.fs, a, root, |e| => skip_folder(root, e))) |rels| {
            for rel in rels { if (glob_any(args.glob, rel)) files.push(io.path.join(a, root, rel)); }
        } else |_| {
            // 不是文件夹：当文件
            if (io.exists(t.fs, root)) files.push(root) else out.fail($"error: no file or folder {t.shown(a, root)}");
        }
    }
    var hits: usize = 0;
    var with: usize = 0;
    for path in files.items {
        const text = io.read_file(t.fs, a, path) catch continue;
        if (text.len > max_file_bytes or text[0..#min(text.len, 1024)].index_of_byte(0) != null) continue;
        const n = grep_file(t, a, path, text, wanted.items, part, args, out);
        hits += n;
        if (n != 0) with += 1;
    }
    if (hits != 0) {
        out.add($"{hits} matching line(s) in {with} file(s)");
    } else if (!out.failed) {
        out.add($"no match in {files.items.len} file(s) under {under}");
    }
}

// 一个文件里对上的行：打出来，给有几行
fn grep_file(
    t: *Tools, a: mem.Allocator, path: []const u8, text: []const u8, wanted: []const Wanted, part: Part,
    args: GrepArgs, out: *Lines
) usize {
    const ix = LineIndex.init(a, text);
    const bsl = path.ends_with(".bsl");
    var toks: []const lexer.Token = &.{};
    if (bsl and part != .any) {
        var diags = lexer.Diags{ .a };
        defer diags.deinit();
        toks = lexer.lex(a, text, &diags);
    }
    var lines: RawList(Spot) = .{};
    defer lines.deinit(a);
    for l in [1 .. line_total(&ix) + 1) {
        const line = ix.line_text(l);
        const base = ix.line_start(l);
        var found: ?u32 = null;
        for *w in wanted {
            var from: usize = 0;
            while (found == null) {
                const m = w.next(a, line, from) ?? break;
                if (toks.len == 0 or part_at(toks, base + m.begin) == part) found = base + m.begin;
                from = #max(m.end as usize, m.begin as usize + 1);
            }
            if (found != null) break;
        }
        if (found) |at| lines.push(a, .{ .line = l, .at });
    }
    if (lines.items.len == 0) return 0;
    const shown = t.shown(a, path);
    if (args.files_only) {
        out.add($"{shown} ({lines.items.len})");
        return lines.items.len;
    }
    out.add($"{shown}");
    const entries: []const Outlined = if (bsl) file_outline(a, text) else &.{};
    const around = #max(0, #min(args.context, 10)) as u32;
    const last = line_total(&ix);
    var printed: u32 = 0; // 打到第几行了
    var within: []const u8 = ""; // 上一处在哪个声明里：换了才写一行
    for spot, i in lines.items, [0..) {
        const l = spot.line;
        const now = inside(a, &ix, entries, spot.at);
        if (now != within) {
            out.add($"  in {if (now.len != 0) now else "(no declaration)"}");
            within = now;
        } else if (around != 0 and printed != 0 and l -| around > printed + 1) {
            out.add($"      --");
        }
        for k in [#max(printed + 1, l -| around)..l) { out.add($"{k:>6}-  {clipped(ix.line_text(k))}"); }
        // 不带前后文时去掉缩进（在哪个声明里上面写了）
        out.add($"{l:>6}:  {clipped(if (around == 0) ix.line_text(l).trim_start() else ix.line_text(l))}");
        printed = l;
        // 后面的几行：到下一处对上的行为止（它自己会打）
        const next: u32 = if (i + 1 < lines.items.len) lines.items[i + 1].line else last + 1;
        var k = l + 1;
        while (k <= #min(l + around, last) and k < next) : (k += 1) {
            out.add($"{k:>6}-  {clipped(ix.line_text(k))}");
            printed = k;
        }
    }
    return lines.items.len;
}

// 对上的一行：第几行、对上的地方的偏移
const Spot = struct { line: u32, at: u32 };

// 一行太长时截断
fn clipped(line: []const u8) []const u8 {
    const s = line.trim_end();
    if (s.len <= 240) return s;
    var n: usize = 240;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1; // 不截在一个字的中间
    return s[0..n];
}

// off 在哪个声明里（最里面的那个函数、类型、常量；字段、枚举成员算在它的类型上；声明上面紧挨着的注释算它的）；不在哪个里面是 ""
fn inside(a: mem.Allocator, ix: *const LineIndex, entries: []const Outlined, off: u32) []const u8 {
    var best: ?Outlined = null;
    for e in entries {
        if (e.kind == "field" or e.kind == "member") continue;
        if (off < e.end and (e.begin <= off or block(ix, e).begin <= off)) best = e;
    }
    const e = best ?? return "";
    return if (e.kind == "test" or e.kind == "bench" or e.kind == "fuzz") shown_name(a, e) else e.name;
}

// off 在代码里、注释里还是字符串里：记号之间的是注释（空白对不上要找的字）
fn part_at(toks: []const lexer.Token, off: u32) Part {
    const lo = toks.partition_point(|x| => x.begin <= off);
    if (lo == 0) return .comments;
    const tok = toks[lo - 1];
    if (off >= tok.end) return .comments;
    return switch (tok.kind) {
        .string_lit, .ml_string_line, .istring_text, .char_lit => .strings,
        else => .code,
    };
}

// ---------------------------------------------------------------- 命令行

pub const files_usage =
    \\  basalt read FILE[:LINE[-LINE]] [SYMBOL…] [FILE …]   source with line numbers: declarations by name (Form.render, render),
    \\                                            a line range, or the whole file (its outline when it is long)
    \\  basalt grep PATTERN [PATH…] [--regex] [--ignore-case] [--only=code|comments|strings] [--glob=*.bsl] [--context=N] [--files]
    \\                                            lines with the text (plain; a\|b is either), and the declaration each is in
    \\  basalt edit FILE --old=TEXT --new=TEXT [--symbol=NAME] [--all] [--dry-run] [--no-check]
    \\  basalt edit FILE --symbol=NAME --new=TEXT [--place=before|after]   replace / delete (empty --new) / insert at a declaration
    \\  basalt edit --json=FILE                   several edits at once: {"edits":[{"file","old","new","symbol","place","all"}]} ('-' reads stdin)
    \\
;

// 攒着的声明名记到最后一个文件上；它写了行范围的（FILE:10-20 NAME）两样都要：名字另起一项
fn add_names(items: *List(ReadItem), names: *List([]const u8)) void {
    if (names.items.len == 0) return;
    const last = items.items[^1];
    if (last.line != null) items.push(.{ .file = last.file });
    items.items[^1].symbols = names.to_owned_slice();
}

/// basalt read / grep / edit：实参对到同名工具上。用法不对是 false
pub fn files_cli(t: *Tools, a: mem.Allocator, cmd: []const u8, argv: []const []const u8, out: *Lines) bool {
    var pos = List([]const u8).init(a);
    defer pos.deinit();
    var grep_args = GrepArgs{};
    var edit_args = EditArgs{};
    var from_json: ?[]const u8 = null;
    for x in argv {
        if (x == "--regex") {
            grep_args.regex = true;
        } else if (x == "--ignore-case" or x == "-i") {
            grep_args.ignore_case = true;
        } else if (x == "--files") {
            grep_args.files_only = true;
        } else if (x.starts_with("--only=")) {
            grep_args.only = x["--only=".len..];
        } else if (x.starts_with("--glob=")) {
            grep_args.glob = x["--glob=".len..];
        } else if (x.starts_with("--context=")) {
            grep_args.context = fmt.parse_int(i64, x["--context=".len..], 10) catch return false;
        } else if (x.starts_with("--old=")) {
            edit_args.old = x["--old=".len..];
        } else if (x.starts_with("--new=")) {
            edit_args.new = x["--new=".len..];
        } else if (x.starts_with("--symbol=")) {
            edit_args.symbol = x["--symbol=".len..];
        } else if (x.starts_with("--place=")) {
            edit_args.place = x["--place=".len..];
        } else if (x.starts_with("--json=")) {
            from_json = x["--json=".len..];
        } else if (x == "--all") {
            edit_args.all = true;
        } else if (x == "--dry-run") {
            edit_args.dry_run = true;
        } else if (x == "--no-check") {
            edit_args.check = false;
        } else if (x.starts_with("--")) {
            return false;
        } else {
            pos.push(x);
        }
    }
    if (cmd == "read") {
        if (pos.items.len == 0) return false;
        // 第一个是文件；后面的是它里面的声明名，写的是个在的文件（或者 文件:行）就另起一个
        var items = List(ReadItem).init(a);
        defer items.deinit();
        var names = List([]const u8).init(a);
        defer names.deinit();
        for x, i in pos.items, [0..) {
            const ranged = line_range(x);
            if (i != 0 and !io.exists(t.fs, t.absolute(a, if (ranged) |r| r.file else x))) {
                names.push(x);
                continue;
            }
            add_names(&items, &names);
            items.push(ranged ?? ReadItem{ .file = x });
        }
        add_names(&items, &names);
        read_tool(t, a, .{ .items = items.items }, out);
    } else if (cmd == "grep") {
        if (pos.items.len == 0) return false;
        grep_args.pattern = pos.items[0];
        if (pos.items.len > 1) grep_args.paths = pos.items[1..];
        grep_tool(t, a, grep_args, out);
    } else if (from_json) |file| {
        if (pos.items.len != 0) return false;
        const raw = if (file == "-") stdin_text(a) else io.read_file(t.fs, a, t.absolute(a, file)) catch {
            out.fail($"error: can't read {file}");
            return true;
        };
        var d = json.Diagnostic{};
        const parsed = json.parse_diag(EditArgs, a, raw, .{}, &d) catch |e| {
            out.fail($"error: the edits aren't what edit takes: {#error_name(e)} at {d.path()}");
            return true;
        };
        edit_tool(t, a, parsed, out);
    } else {
        if (pos.items.len != 1) return false;
        edit_args.file = pos.items[0];
        edit_tool(t, a, edit_args, out);
    }
    return true;
}

fn stdin_text(a: mem.Allocator) []const u8 {
    var all: RawList(u8) = .{};
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        const n = io.stdin().read(&chunk) catch 0;
        if (n == 0) break;
        all.append_slice(a, chunk[0..n]);
    }
    return all.to_owned_slice(a);
}

// FILE:LINE[-LINE]（文件名里可以有 :：从后往前认，冒号后面不是数就整个是文件名）
fn line_range(s: []const u8) ?ReadItem {
    const c = s.last_index_of(":") ?? return null;
    const tail = s[c + 1 ..];
    const dash = tail.index_of_byte('-');
    const line = fmt.parse_int(i64, if (dash) |k| tail[0..k] else tail, 10) catch return null;
    var end: ?i64 = null;
    if (dash) |k| end = fmt.parse_int(i64, tail[k + 1 ..], 10) catch return null;
    return .{ .file = s[0..c], .line, .end_line = end };
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

const sample =
    \\// 表单
    \\import std.io;
    \\
    \\/// 一个字段不对
    \\pub const Problem = struct { field: []const u8, message: []const u8 };
    \\
    \\pub const State = struct {
    \\    touched: u64 = 0,
    \\
    \\    /// 收起来
    \\    pub fn clear(self: *State) void {
    \\        self.touched = 0; // clear it
    \\    }
    \\};
    \\
    \\pub fn Form(V: type) type {
    \\    return struct {
    \\        values: *const V,
    \\
    \\        pub fn render(p: *const Form(V)) void {
    \\            io.println("render clear");
    \\        }
    \\    };
    \\}
    \\
    \\test "表单：能画" {
    \\    var s = State{};
    \\    s.clear();
    \\}
    \\
;

test "大纲：类型的成员、类型函数返回的结构体的成员、测试；按名字找声明" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const entries = file_outline(a, sample);
    var names: []const u8 = "";
    for e in entries { names = fmt.alloc_print(a, $"{names}{e.kind} {e.name} {e.depth};"); }
    try #expect(names == "struct Problem 0;field Problem.field 1;field Problem.message 1;struct State 0;"
        ++ "field State.touched 1;fn State.clear 1;fn Form 0;field Form.values 1;fn Form.render 1;test 表单：能画 0;");
    try #expect(find_declared(a, entries, "render").len == 1
        and find_declared(a, entries, "Form.render")[0].kind == "fn");
    try #expect(find_declared(a, entries, "表单：能画").len == 1 and find_declared(a, entries, "nope").len == 0);
    // 声明带着上面的文档注释；一行里的字段只有它自己
    const ix = LineIndex.init(a, sample);
    const clear = block(&ix, find_declared(a, entries, "State.clear")[0]);
    try #expect(ix.line_of(clear.begin) == 10 and ix.line_of(clear.end - 1) == 13);
    const field = block(&ix, find_declared(a, entries, "Problem.message")[0]);
    try #expect(sample[field.begin..field.end] == "message: []const u8");
}

test "read 按声明、按行读；edit 在声明里换、整个换、插在后面、删掉，一处不对就都不写；grep 认注释和字符串" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var tools = try Tools.init(io.blocking(), testing.allocator());
    defer tools.deinit();
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-mcp-files");
    defer tmp.deinit();
    const path = tmp.file(a, "form.bsl");
    try io.write_file(io.blocking(), path, sample);

    var out = Lines{ .a };
    read_tool(&tools, a, .{ .file = path, .symbols = &.{ "State.clear", "render" } }, &out);
    try #expect(!out.failed and out.text().contains("fn State.clear  (lines 10-13 of 29)"));
    try #expect(out.text().contains("   10|     /// 收起来")
        and out.text().contains("fn Form.render  (lines 20-22 of 29)"));
    out = Lines{ .a };
    read_tool(&tools, a, .{ .file = path, .line = 7, .end_line = 8 }, &out);
    try #expect(out.text().ends_with("    7| pub const State = struct {\n    8|     touched: u64 = 0,"));
    out = Lines{ .a };
    read_tool(&tools, a, .{ .file = path, .symbol = "Clear" }, &out);
    try #expect(out.failed and out.text().contains("close names: State.clear"));
    // 有一个没找到、别的读到了：那一行留着，结果不算出错
    out = Lines{ .a };
    read_tool(&tools, a, .{ .file = path, .symbols = &.{ "Clear", "render" } }, &out);
    try #expect(!out.failed and out.text().contains("no declaration named 'Clear'")
        and out.text().contains("fn Form.render"));

    // "clear" 在文件里有好几处：收到一个声明里就只有一处
    out = Lines{ .a };
    edit_tool(&tools, a, .{ .file = path, .old = "clear", .new = "reset", .check = false }, &out);
    try #expect(out.failed and out.text().contains("4 times") and out.text().contains("nothing was written"));
    out = Lines{ .a };
    edit_tool(&tools, a, .{ .check = false, .edits = &.{
        .{ .file = path, .symbol = "Form.render", .old = "clear", .new = "reset" },
        .{
            .file = path,
            .symbol = "State.clear",
            .place = "after",
            .new = "\n    pub fn any(self: *const State) bool {\n        return self.touched != 0;\n    }"
        },
        .{ .file = path, .symbol = "Problem", .new = "pub const Problem = struct { field: []const u8 };" },
        .{ .file = path, .symbol = "表单：能画", .new = "" },
    } }, &out);
    try #expect(!out.failed);
    const now = try io.read_file(io.blocking(), a, path);
    try #expect(now.contains("io.println(\"render reset\");") and now.contains("self.touched = 0; // clear it"));
    try #expect(now.contains("    }\n\n    pub fn any(self: *const State) bool {\n        return self.touched != 0;\n    }\n};"));
    try #expect(now.contains("/// 一个字段不对\npub const Problem = struct { field: []const u8 };\n\npub const State"));
    try #expect(now.ends_with("    };\n}\n") and !now.contains("test "));
    // 一处不对：别的也不写
    out = Lines{ .a };
    edit_tool(&tools, a, .{ .check = false, .edits = &.{
        .{ .file = path, .old = "render reset", .new = "x" },
        .{ .file = path, .old = "  self.touched = 1;", .new = "y" },
    } }, &out);
    try #expect(out.failed and (try io.read_file(io.blocking(), a, path)) == now);

    out = Lines{ .a };
    grep_tool(&tools, a, .{ .pattern = "clear", .path = io.path.parent(path) }, &out);
    try #expect(out.text()
        .contains("  in State.clear\n    11:  pub fn clear(self: *State) void {\n    12:  self.touched = 0; // clear it")
        and out.text().contains("2 matching line(s) in 1 file(s)"));
    out = Lines{ .a };
    grep_tool(&tools, a, .{ .pattern = "clear", .path = path, .only = "comments" }, &out);
    try #expect(out.text().contains("1 matching line(s)") and out.text().contains("// clear it"));
    out = Lines{ .a }; // 声明上面的注释算它的
    grep_tool(&tools, a, .{ .pattern = "收起来", .path = path }, &out);
    try #expect(out.text().contains("  in State.clear\n    10:  /// 收起来"));
    out = Lines{ .a };
    grep_tool(
        &tools,
        a,
        .{ .pattern = "RESET|touched: u\\d+", .path = path, .regex = true, .ignore_case = true, .only = "strings" },
        &out
    );
    try #expect(out.text().contains("render reset") and out.text().contains("1 matching line(s)"));
}

test "read 的名字不在这个文件、在同文件夹别的文件里：读那里的，标题行写着是哪个文件；edit 只说在哪，不替着改" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var tools = try Tools.init(io.blocking(), testing.allocator());
    defer tools.deinit();
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-mcp-nearby");
    defer tmp.deinit();
    const fs = io.blocking();
    const path = tmp.file(a, "form.bsl");
    try io.write_file(fs, path, "pub fn show() void {}\n");
    const other = "// 状态\npub const State = struct {\n    n: u32 = 0,\n\n    pub fn bump(self: *State) void {\n        self.n += 1;\n    }\n};\n";
    try io.write_file(fs, tmp.file(a, "state.bsl"), other);
    try io.write_file(fs, tmp.file(a, "notes.txt"), "State.bump\n"); // 不是源码的不看

    var out = Lines{ .a };
    read_tool(&tools, a, .{ .file = path, .symbol = "State.bump" }, &out);
    try #expect(!out.failed and out.text().contains("'State.bump' is declared in ")
        and out.text().contains("state.bsl  fn State.bump  (lines 5-7 of 8)")
        and out.text().contains("    6|         self.n += 1;"));
    // 哪里都没有的照旧报错
    out = Lines{ .a };
    read_tool(&tools, a, .{ .file = path, .symbol = "State.reset" }, &out);
    try #expect(out.failed and out.text().contains("no declaration named 'State.reset'")
        and !out.text().contains("declared in"));
    out = Lines{ .a };
    edit_tool(&tools, a, .{ .file = path, .symbol = "bump", .old = "+= 1", .new = "+= 2", .check = false }, &out);
    try #expect(out.failed and out.text().contains("state.bsl:5") and out.text().contains("nothing was written"));
    const kept = try io.read_file(fs, a, tmp.file(a, "state.bsl"));
    try #expect(kept == other);
}

test "grep 在文件夹里：叫 build 的源码文件夹照常找，编出来的 build（里面没有直接放着 .bsl）、basalt-out、.gitignore 忽略的跳过" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var tools = try Tools.init(io.blocking(), testing.allocator());
    defer tools.deinit();
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-mcp-grep");
    defer tmp.deinit();
    const fs = io.blocking();
    for dir in ([_][]const u8{ "driver/build", "build/win-debug/rc", "basalt-out" }) {
        try fs.make_path(io.path.join(a, tmp.path, dir));
    }
    try io.write_file(fs, tmp.file(a, "driver/build/index.bsl"), "const needle = 1;\n");
    try io.write_file(fs, tmp.file(a, "build/win-debug/rc/copy.bsl"), "const needle = 2;\n");
    try io.write_file(fs, tmp.file(a, "basalt-out/scratch.bsl"), "const needle = 3;\n");
    try io.write_file(fs, tmp.file(a, ".gitignore"), "/driver/*.tmp.bsl\n");
    try io.write_file(fs, tmp.file(a, "driver/x.tmp.bsl"), "const needle = 4;\n");
    var out = Lines{ .a };
    grep_tool(&tools, a, .{ .pattern = "needle", .path = tmp.path }, &out);
    try #expect(out.text().contains("const needle = 1;") and out.text().contains("1 matching line(s) in 1 file(s)"));
}

test "search 给文件夹、模块：只解析；给写名字的那一行；别处的叫法（@also_called）也算；没有的地方说清楚" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var tools = try Tools.init(io.blocking(), testing.allocator());
    defer tools.deinit();
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-mcp-search");
    defer tmp.deinit();
    const fs = io.blocking();
    const text = "pub const Job = struct {\n    @also_called(\"begin\", \"launch\")\n    pub fn start(self: *Job) void {}\n};\nfn launcher() void {}\n";
    try io.write_file(fs, tmp.file(a, "job.bsl"), text);
    var out = Lines{ .a };
    search_files(&tools, a, tmp.path, "launch", &out);
    const got = out.text();
    try #expect(got.contains("job.bsl:3:12: fn Job.start") and got.contains("job.bsl:5:4: fn launcher"));
    try #expect(got.index_of("Job.start").! < got.index_of("fn launcher").!); // 登记过一样的叫法，比开头对上的像
    var std_out = Lines{ .a };
    search_files(&tools, a, "std.io.process", "on_ctrl_c", &std_out);
    search_files(&tools, a, "std", "zstd", &std_out);
    try #expect(std_out.text().contains("module std.compress.zstd"));
    try #expect(std_out.text().contains("fn catch_stop"));
    var none = Lines{ .a };
    search_files(&tools, a, "no/such/place", "x", &none);
    try #expect(none.failed and none.text().contains("no file, folder or module 'no/such/place'"));
    var deeper = Lines{ .a }; // 从底下转出来的模块名也认：std.core.random 在 math/ 里
    search_files(&tools, a, "std.core.random", "shuffle", &deeper);
    try #expect(!deeper.failed and deeper.text().contains("random.bsl"));
    for word, want in .{ "is_utf8", "valid_utf8", "remove_if" }, .{
        "text.first_invalid(s) == null", "text.first_invalid(s) == null",  "retain("
    } {
        var said = Lines{ .a }; // 别处的叫法：只搜到标准库自己用的、一个也没搜到，都说这里怎么写
        search_files(&tools, a, "std", word, &said);
        try #expect(said.text().contains("in basalt: ") and said.text().contains(want));
    }
    var own = Lines{ .a }; // 有给人用的同名的：不多话
    search_files(&tools, a, "std", "first_invalid", &own);
    try #expect(!own.text().contains("in basalt"));
}

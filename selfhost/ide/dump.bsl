//*
查语言服务自己的问题用的转储：basalt dump index（一个文件的索引）、basalt dump edits（增量检查和从头查对拍）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList, HashMap};
import std.core.text.ascii;
import std.lsp;
import .queries;
import std.io;
import std.core.time;
import basalt.syntax.ast;
import basalt.front.checker.{Span};
import basalt.front.code_index;
import basalt.front.load;
import basalt.front.types;
import .analysis.{Session, Analysis};

fn slashes(al: mem.Allocator, path: []const u8) []const u8 { return path.replace(al, "\\", "/"); }

// path 当入口分析一遍，打出 path 那个模块（是文件夹就是里头的所有模块）的索引（查 LSP 的问题用）：装没装上、诊断数；每个引用一行
// 「行:列-行:列 种类 说明 -> 文件:行:列」、每个声明一行「decl 行:列 种类」、行内提示「hint 行:列 文字」（行列从 1 数，列按 UTF-8 字节）
pub fn dump_index(a: mem.Allocator, path: []const u8, entry_only: bool) u8 {
    var s = Session.init(a);
    defer s.deinit();
    var job = s.begin(path);
    defer job.deinit();
    job.entry_only = entry_only;
    const an = job.run();
    defer an.destroy();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var out: RawList(u8) = .{}; // 攒好一次写出：一行写一次的话几万行比分析本身还慢
    defer out.deinit(al);
    defer { io.stdout().write(out.items) catch {}; }
    const line: Fn([]const u8) void = |text| => {
        out.append_slice(al, text);
        out.push(al, '\n');
    };
    line(fmt.alloc_print(
        al,
        $"loaded {an.loaded}, {an.unit_count()} modules, {an.w.diags.items.len} diagnostics, {an.prog.diags.items.len} load diagnostics, {an.index.refs.items.len} refs"
    ));
    for d in an.prog.diags.items { line(fmt.alloc_print(al, $"! {d.file}: {d.code} {d.message}")); }
    const unit = an.unit_of(al, path);
    const whole = unit == null and load.is_dir(path); // 给的是文件夹：里头的模块都打，每行前面带文件，位置都写全路径
    if (unit == null and !whole) {
        line(fmt.alloc_print(al, $"{path} isn't a module of the analysis"));
        return 1;
    }
    const root = if (whole) slashes(al, io.path.absolute(al, path) catch path).trim_end("/") else "";
    const shown = mem.alloc(al, bool, an.unit_count());
    for *on, i in shown, [0..) {
        const left = if (whole) slashes(al, an.path_of(i as u32)).strip_prefix(root) else null;
        on.* = if (unit) |u| i == u else left != null and left.starts_with("/");
    }
    const file: Fn(u32) []const u8 = |u| => if (whole) an.path_of(u) else io.path.file_name(an.path_of(u));
    const where: Fn(Span) []const u8 = |sp| => if (!an.known(sp)) "-"
        else fmt.alloc_print(
            al,
            $"{file(sp.unit)}:{an.position(sp.unit, sp.begin, .utf8).line + 1}:{an.position(sp.unit, sp.begin, .utf8).character + 1}"
        );
    for *r in an.index.refs.items {
        const u = r.use.unit;
        if (!an.known(r.use) or !shown[u]) continue;
        const b = an.position(u, r.use.begin, .utf8);
        const e = an.position(u, r.use.end, .utf8);
        const at = if (whole) fmt.alloc_print(al, $"{file(u)}:") else "";
        line(fmt.alloc_print(
            al,
            $"{at}{b.line + 1}:{b.character + 1}-{e.line + 1}:{e.character + 1} {#tag_name(r.kind)} {code_index.detail_text(al, r)} -> {where(r.decl)}"
        ));
    }
    for d in an.index.decls.items {
        if (an.known(d.name) and shown[d.name.unit])
            line(fmt.alloc_print(al, $"decl {where(d.name)} {#tag_name(d.kind)}"));
    }
    for h in an.index.hints.items {
        if (an.known(h.at) and shown[h.at.unit])
            line(fmt.alloc_print(al, $"hint {where(h.at)} : {types.type_name(al, h.ty)}"));
    }
    // 接口的实现（转到实现）：接口 / 接口的方法在这个模块里的
    for i in an.index.impls.items {
        if (an.known(i.iface) and shown[i.iface.unit])
            line(fmt.alloc_print(al, $"impl {where(i.iface)} <- {where(i.ty)}"));
    }
    for i in an.index.impl_methods.items {
        if (an.known(i.want) and shown[i.want.unit])
            line(fmt.alloc_print(al, $"impl-method {where(i.want)} <- {where(i.have)}"));
    }
    return 0;
}

// ---------------------------------------------------------------- 增量检查的对拍

// 查出来的东西写成一行一条、排好序：诊断、path 那个模块的引用（连同悬停的话）、声明、提示
fn facts(al: mem.Allocator, an: *Analysis, path: []const u8) [][]const u8 {
    var out = List([]const u8).init(al);
    const unit = an.unit_of(al, path) ?? return out.to_owned_slice();
    for d in an.w.diags.items {
        if (d.code == "S117") continue; // 看全程序才知道的，增量不管（update.bsl）；附注里“第一次在哪里调”跟查的先后走，也不比
        out.push(fmt.alloc_print(al, $"diag {d.code} {d.span.unit}:{d.span.begin}-{d.span.end} {d.message}"));
        for f in d.fixes.items {
            for e in f.edits { out.push(fmt.alloc_print(al, $"fix {d.code} {e.span.begin}-{e.span.end} {e.text}")); }
        }
    }
    for *r in an.index.refs.items {
        if (r.use.unit == unit)
            out.push(fmt.alloc_print(
                al,
                $"ref {r.use.begin}-{r.use.end} {#tag_name(r.kind)} {code_index.detail_text(al, r)} -> {r.decl.unit}:{r.decl.begin}-{r.decl.end} {r.of_type.unit}:{r.of_type.begin}"
            ));
    }
    for x in an.index.decls.items {
        if (x.name.unit == unit) out.push(fmt.alloc_print(al, $"decl {x.name.begin}-{x.name.end} {#tag_name(x.kind)}"));
    }
    for h in an.index.hints.items {
        if (h.at.unit == unit) out.push(fmt.alloc_print(al, $"hint {h.at.begin} {types.type_name(al, h.ty)}"));
    }
    for x in an.index.impls.items {
        if (x.iface.unit == unit) out.push(fmt.alloc_print(al, $"impl {x.iface.begin} {x.ty.unit}:{x.ty.begin}"));
    }
    for x in an.index.impl_methods.items {
        if (x.want.unit == unit)
            out.push(fmt.alloc_print(al, $"impl-method {x.want.begin} {x.have.unit}:{x.have.begin}"));
    }
    var all = out.to_owned_slice();
    all.sort_by(|x, y| => mem.less(x.*, y.*));
    var n: usize = 0; // 泛型的几个实例登记几遍：算一条
    for x in all {
        if (n != 0 and all[n - 1] == x) continue;
        all[n] = x;
        n += 1;
    }
    return all[0..n];
}

// 一处改动：把 [begin, end) 换成 with
const Edit = struct { what: []const u8, begin: usize, end: usize, with: []const u8 };

fn bodies(al: mem.Allocator, decls: []*ast.Node, out: *RawList(ast.Span)) void {
    for n in decls {
        switch (n.data) {
            .fn_decl => |f| if (f.body) |b| {
                if (f.ret != null and f.ret.data == .ident and f.ret.data.ident == "type") made_bodies(al, b, out)
                else out.push(al, b.span);
            },
            .test_decl => |t| if (t.body) |b| out.push(al, b.span),
            .var_decl => |v| {
                const x = v.value ?? continue;
                if (x.data == .container_type) bodies(al, x.data.container_type.decls, out);
            },
            else => {},
        }
    }
}

// 类型函数造的类型的方法
fn made_bodies(al: mem.Allocator, n: *ast.Node, out: *RawList(ast.Span)) void {
    if (n.data is .container_type c) {
        bodies(al, c.decls, out);
        return;
    }
    var kids: RawList(*ast.Node) = .{};
    defer kids.deinit(al);
    ast.children(al, n, &kids);
    for k in kids.items { made_bodies(al, k, out); }
}

// path 的每个函数体（至多 limit 个，均匀挑）里各改几下、再改回来：每一步增量的结果和从头查的逐条比，不一样的打出来。
// 退回整个重查的只数个数。给不一样的步数
pub fn check_edits(a: mem.Allocator, path: []const u8, limit: usize) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const original: []const u8 = io.read_file(io.blocking(), al, path) catch |e| {
        io.eprintln($"can't read {path}: {#error_name(e)}");
        return 1;
    };
    var s = Session.init(a);
    s.share_parses();
    defer s.deinit();
    s.set_file(path, original); // 当编辑器里开着的
    var an = s.analyze(path);
    defer an.release();
    const base = facts(al, an, path);
    var spans: RawList(ast.Span) = .{};
    defer spans.deinit(al);
    bodies(al, an.prog.units.items[an.unit_of(al, path) ?? return 1].module.decls, &spans);
    const step = #max(1, spans.items.len / #max(1, limit));
    var steps: usize = 0;
    var whole: usize = 0;
    var wrong: usize = 0;
    var quick_ns: u64 = 0; // 增量走得通的那些一共用了多久、同样的改动从头查用了多久
    var full_ns: u64 = 0;
    var i: usize = 0;
    while (i < spans.items.len) : (i += step) {
        const b = spans.items[i];
        const open = b.begin as usize + 1;
        const text = original[b.begin..b.end];
        var edits = List(Edit).init(al);
        defer edits.deinit();
        edits.push(.{
            .what = "add an unused local",
            .begin = open,
            .end = open,
            .with = " const added_by_edit = 1; "
        });
        edits.push(.{ // 体外只多了空白和注释
            .what = "add a comment before the body",
            .begin = b.begin as usize,
            .end = b.begin as usize,
            .with = "// why\n"
        });
        edits.push(.{ .what = "add lines at the top", .begin = 0, .end = 0, .with = "// top\n\n" });
        edits.push(.{ .what = "add an unknown name", .begin = open, .end = open, .with = " no_such_name(); " });
        if (text.index_of("\n")) |first| { // 去掉中间的一行
            const rest = text[first + 1 ..];
            if (rest.index_of("\n")) |len|
                edits.push(.{
                    .what = "drop the first line",
                    .begin = b.begin as usize + first + 1,
                    .end = b.begin as usize + first + 1 + len + 1,
                    .with = ""
                });
        }
        for e in edits.items {
            var tmp = mem.Arena.init(a);
            defer tmp.deinit();
            const ta = tmp.allocator();
            const changed = fmt.alloc_print(ta, $"{original[0..e.begin]}{e.with}{original[e.end..]}");
            steps += 1;
            const t0 = time.Instant.now();
            if (!an.edit(path, changed, null)) {
                whole += 1;
                continue;
            }
            quick_ns += t0.elapsed().ns;
            s.set_file(path, changed);
            const t1 = time.Instant.now();
            const full = s.analyze(path);
            full_ns += t1.elapsed().ns;
            defer full.release();
            wrong += differ(path, original, e, facts(ta, an, path), facts(ta, full, path));
            if (!an.edit(path, original, null)) { // 改回来也该走得通；走不通换一份新的接着比
                whole += 1;
                s.set_file(path, original);
                an.release();
                an = s.analyze(path);
                continue;
            }
            wrong += differ(
                path,
                original,
                .{ .what = "undo", .begin = e.begin, .end = e.end, .with = "" },
                facts(ta, an, path),
                base
            );
        }
        s.set_file(path, original);
    }
    const quick = #max(1, steps -| whole) as u64 * 1_000_000;
    io.println($"{path}: {steps} edits in {spans.items.len} functions, {whole} needed a full check, {wrong} differ; {quick_ns / quick} ms incremental, {full_ns / quick} ms full");
    return if (wrong == 0) 0 else 1;
}

// got 和 want（都排好序）不一样的打前几条；一样给 0
fn differ(path: []const u8, text: []const u8, e: Edit, got: []const []const u8, want: []const []const u8) usize {
    var i: usize = 0;
    var j: usize = 0;
    var shown: usize = 0;
    while (i < got.len or j < want.len) {
        if (i < got.len and j < want.len and got[i] == want[j]) {
            i += 1;
            j += 1;
            continue;
        }
        if (shown == 0) {
            var line: usize = 1;
            for ch in text[0..e.begin] { if (ch == '\n') line += 1; }
            io.println($"{path}:{line}: {e.what}");
        }
        const extra = j == want.len or (i < got.len and mem.less(got[i], want[j]));
        if (shown < 6)
            io.println($"  {if (extra) "only incremental" else "only full"}: {if (extra) got[i] else want[j]}");
        shown += 1;
        if (extra) i += 1 else j += 1;
    }
    return if (shown == 0) 0 else 1;
}

// 每个名字都悬停一遍：代码块里写着的类型名（大写开头）没做成链接的，和链接指着的地方再悬停什么都没有的（点进去是空的）。
// 每种只列一处、注明一共几处；行内提示里的类型名同样查
pub fn dump_links(a: mem.Allocator, given: []const u8) u8 {
    const path = io.path.absolute(a, given) catch given; // 链接里的路径是全的
    defer if (path.ptr != given.ptr) mem.free(a, path);
    var s = Session.init(a);
    defer s.deinit();
    const an = s.analyze(path);
    defer an.destroy();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const unit = an.unit_of(al, path) ?? {
        io.eprintln($"{path} isn't a module of the analysis");
        return 1;
    };
    var bad: HashMap([]const u8, Dead) = .{};
    var asked: HashMap([]const u8, bool) = .{}; // 链接的去处：能不能打开
    var hovers: u32 = 0;
    var links: u32 = 0;
    for r in an.index.refs.items {
        if (r.use.unit != unit) continue;
        var each = mem.Arena.init(a);
        defer each.deinit();
        const h = queries.hover(an, each.allocator(), unit, r.use.begin, .utf8) ?? continue;
        hovers += 1;
        const md = h.contents.markup_content.value;
        const names = md.index_of("\n\n[") ?? md.len; // 后面是链接的定义
        const p = an.position(unit, r.use.begin, .utf8);
        var words = md[0..names];
        var code = false;
        var lines = words.split("\n");
        while (lines.next()) |line| {
            if (line.starts_with("```")) {
                code = !code;
                continue;
            }
            if (!code or line.starts_with("//")) continue;
            words = line[0 .. line.index_of("//") ?? line.len];
            var i: usize = 0;
            while (i < words.len) {
                if (!ascii.is_ident(words[i])) {
                    i += if (words[i] == '"') skip_string(words[i..]) else 1;
                    continue;
                }
                const from = i;
                while (i < words.len and ascii.is_ident(words[i])) i += 1;
                const word = words[from..i];
                if (!ascii.is_upper(word[0]) or word == "Fn" or word == an.span_text(r.use)) continue; // 自己不链接到自己
                if (word.len > 1 and shouts(word)) continue; // 说明里的 SQL（WHERE、HAVING）
                const at = link_of(md[names..], word);
                if (at == null) {
                    note_dead(
                        al, &bad, fmt.alloc_print(al, $"no link: {word}"), p.line + 1, p.character + 1,
                        an.span_text(r.use)
                    );
                    continue;
                }
                links += 1;
                if (at == "<>" or asked.contains(at)) continue;
                asked.put(al, mem.dupe(al, u8, at), true);
                if (!opens(an, al, at))
                    note_dead(al, &bad, fmt.alloc_print(al, $"nothing at {at}"), p.line + 1, p.character + 1, word);
            }
        }
    }
    io.println($"{hovers} hovers, {links} type names with a link, {asked.count} places they lead to");
    for e in bad { io.println($"{e.value.n:5}  {e.key}  (first at {e.value.line}:{e.value.col} '{e.value.at}')"); }
    return 0;
}

fn shouts(word: []const u8) bool {
    for c in word { if (ascii.is_lower(c)) return false; }
    return true;
}

const Dead = struct { n: u32 = 0, line: u32, col: u32, at: []const u8 };

fn note_dead(
    a: mem.Allocator, bad: *HashMap([]const u8, Dead), what: []const u8, line: u32, col: u32, at: []const u8
) void {
    if (!bad.contains(what)) bad.put(a, what, .{ .line, .col, .at = mem.dupe(a, u8, at) });
    bad.get_ptr(what).!.n += 1;
}

fn skip_string(s: []const u8) usize {
    var i: usize = 1;
    while (i < s.len and s[i] != '"') i += if (s[i] == '\\') 2 else 1;
    return #min(i + 1, s.len);
}

// 定义那几行里 [name]: 后面的去处
fn link_of(defs: []const u8, name: []const u8) ?[]const u8 {
    var lines = defs.split("\n");
    while (lines.next()) |line| {
        if (!line.starts_with("[")
                or line.len < name.len + 4
                or !line[1..].starts_with(name)
                or line[1 + name.len] != ']')
            continue;
        const rest = line[name.len + 4 ..];
        return rest[0 .. rest.index_of(" ") ?? rest.len];
    }
    return null;
}

// file:///…#L行,列 那里悬停有没有内容
fn opens(an: *Analysis, a: mem.Allocator, at: []const u8) bool {
    const hash = at.index_of("#L") ?? return false;
    const comma = at[hash..].index_of(",") ?? return false;
    const line = fmt.parse_int(u32, at[hash + 2 .. hash + comma], 10) catch return false;
    const col = fmt.parse_int(u32, at[hash + comma + 1 ..], 10) catch return false;
    const path = lsp.uri_to_path(a, at[0..hash]);
    const to = lsp.protocol.Position{ .line = line - 1, .character = col - 1 };
    if (path.ends_with("syntax.md")) return queries.hover_in_docs(an, a, to, .utf8) != null; // 编译器自带的类型
    const unit = an.unit_of(a, path) ?? return false;
    return queries.hover(an, a, unit, an.offset(unit, to, .utf8), .utf8) != null;
}

// at 是 文件:行:列（从 1 数，列按 UTF-8 字节）：那里悬停的原文，连同末尾的链接定义
pub fn dump_hover(a: mem.Allocator, at: []const u8) u8 {
    const c2 = at.last_index_of(":") ?? return 1;
    const c1 = at[0..c2].last_index_of(":") ?? return 1;
    const line = fmt.parse_int(u32, at[c1 + 1 .. c2], 10) catch return 1;
    const col = fmt.parse_int(u32, at[c2 + 1 ..], 10) catch return 1;
    var s = Session.init(a);
    defer s.deinit();
    const path = io.path.absolute(a, at[0..c1]) catch return 1;
    defer mem.free(a, path);
    const an = s.analyze(path);
    defer an.destroy();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const unit = an.unit_of(arena.allocator(), path) ?? return 1;
    const offset = an.offset(unit, .{ .line = line -| 1, .character = col -| 1 }, .utf8);
    const h = queries.hover(an, arena.allocator(), unit, offset, .utf8) ?? {
        io.println("nothing there");
        return 1;
    };
    io.println(h.contents.markup_content.value);
    return 0;
}

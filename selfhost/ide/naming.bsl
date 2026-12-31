//*
不合命名约定的名字（S107：驼峰写的函数、变量、字段……）改成合的，连用到它的地方一起：编辑器里是 S107 上的快速修复（一个名字），
命令行是 basalt fix --names（整个包）。从别的语言搬过来的代码多半满篇驼峰，一个个改不过来。

改不了的留着、说为什么：接口里的方法（实现它的类型不跟着变）、新名字在这里已经有别的意思、改完撞上关键字。
字段名会进 JSON、出现在反射里（#fields(T)）：所以平常的 basalt fix 不带它，要写 --names。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{HashMap, List, RawList, Set};
import std.core.text.{Edits};
import std.io;
import basalt.syntax.ast;
import basalt.syntax.lexer;
import basalt.front.checker.{Diag, Span};
import basalt.front.load;
import basalt.front.module.{name_wanted};
import .analysis.{Analysis, Session};
import .queries.{span_key};
import .rename.{RenameEdit, rename_edits};

/// 一个名字怎么改：改成 want、每一处；或者为什么改不了
pub const Renaming = union(enum) { why: []const u8, ok: struct { want: []const u8, edits: []const RenameEdit } };

/// S107 说的那个名字改成合约定的；d 不是 S107 的是 null
pub fn renaming(an: *const Analysis, @arena a: mem.Allocator, d: *const Diag) ?Renaming {
    if (d.code != "S107" or !an.known(d.span)) return null;
    const want = name_wanted(d.message) ?? return null;
    const old = an.span_text(d.span);
    if (d.message.starts_with("error '")) { // 错误的名字不用声明：写着它的地方都是它（诊断指着整个 error.X）
        const edits = errors_named(an, a, old.strip_prefix("error.") ?? old, want);
        return if (edits.len == 0) null else .{ .ok = .{ .want, .edits } };
    }
    const member = member_here(an, d.span);
    if (if (member) has_member(an, a, d.span, want) else is_written(an, a, want))
        return .{ .why = fmt.alloc_print(a, $"there's a '{want}' already") };
    return switch (rename_edits(an, a, d.span.unit, d.span.begin, want)) {
        .why => |why| .{ .why },
        .edits => |edits| .{ .ok = .{ .want, .edits } }
    };
}

// 这个声明是字段、方法、枚举成员（用的时候前面总有点，不和别的名字撞）
fn member_here(an: *const Analysis, at: Span) bool {
    for *d in an.index.decls.items {
        if (d.name.unit == at.unit and d.name.begin == at.begin) return d.kind in .{ .field, .method, .enum_member };
    }
    return false;
}

// 用户自己的包里每个 .bsl 模块的记号，一个个给 each
fn each_token(an: *const Analysis, a: mem.Allocator, each: Fn(u32, []const lexer.Token, usize) void) void {
    for *u, i in an.prog.units.items, [0..) {
        if (u.is_c or an.prog.packages.items[u.package].external) continue;
        var diags = lexer.Diags{ .a };
        defer diags.deinit();
        const toks = lexer.lex(a, u.text, &diags);
        for k in [0..toks.len) { if (toks[k].kind == .identifier) each(i as u32, toks, k); }
    }
}

fn errors_named(an: *const Analysis, a: mem.Allocator, old: []const u8, want: []const u8) []const RenameEdit {
    var out = List(RenameEdit).init(a);
    each_token(an, a, |unit, toks, k| => {
        const text = an.prog.units.items[unit].text;
        const at = toks[k];
        if (k < 2 or toks[k - 1].kind != .dot or toks[k - 2].kind != .kw_error or text[at.begin..at.end] != old) return;
        out.push(.{ .at = .{ .unit, .begin = at.begin, .end = at.end }, .text = want });
    });
    return out.to_owned_slice();
}

// 用户自己的代码里写着 name 这个名字（不是 .name）：改成它会撞上，或者被它挡住
fn is_written(an: *const Analysis, a: mem.Allocator, name: []const u8) bool {
    var found = false;
    each_token(an, a, |unit, toks, k| => {
        const at = toks[k];
        if (k != 0 and toks[k - 1].kind == .dot) return;
        if (an.prog.units.items[unit].text[at.begin..at.end] == name) found = true;
    });
    return found;
}

// decl 这个成员所在的类型里已经有 name
fn has_member(an: *const Analysis, @arena a: mem.Allocator, decl: Span, name: []const u8) bool {
    var owner: ?ast.Span = null; // 包着它的最里面的花括号类型
    var nodes: RawList(*ast.Node) = .{};
    for d in an.prog.units.items[decl.unit].module.decls {
        if (d.span.begin <= decl.begin and decl.end <= d.span.end) ast.walk(a, d, &nodes);
    }
    for n in nodes.items {
        if (n.data != .container_type) continue;
        if (n.span.begin > decl.begin or decl.end > n.span.end) continue;
        if (owner == null or n.span.begin >= owner.begin) owner = n.span;
    }
    const at = owner ?? return false;
    for d in an.index.decls.items {
        if (d.name.unit != decl.unit or d.name.begin < at.begin or d.name.end > at.end) continue;
        if (d.kind in .{ .field, .method, .enum_member } and an.span_text(d.name) == name) return true;
    }
    return false;
}

pub const Left = struct { at: Span, name: []const u8, why: []const u8 };
pub const Plan = struct { edits: []const RenameEdit, names: usize, left: []const Left };

/// 整个包的 S107 一起改：每一处改动（同一处不重复）、改了几个名字、改不了的
pub fn plan(an: *const Analysis, @arena a: mem.Allocator) Plan {
    var out = List(RenameEdit).init(a);
    var at: HashMap(u64, usize) = .{}; // 哪一处 → out 里第几个
    var met: Set(u64) = .{}; // 泛型的每个实例各报一遍
    var from: HashMap([]const u8, []const u8) = .{}; // 新名字 → 原来叫什么：两个不同的名字改成同一个就分不清了
    var left = List(Left).init(a);
    var names: usize = 0;
    for *d in an.w.diags.items {
        if (d.code != "S107" or !met.put(a, span_key(d.span))) continue;
        const old = an.span_text(d.span);
        const how = renaming(an, a, d) ?? continue;
        const ok = switch (how) {
            .why => |why| { left.push(.{ .at = d.span, .name = old, .why }); continue; },
            .ok => |x| x,
        };
        const other = from.get(ok.want) ?? old;
        if (other != old) {
            left.push(.{ .at = d.span, .name = old, .why = fmt.alloc_print(a, $"'{other}' becomes '{ok.want}' too") });
            continue;
        }
        from.put(a, ok.want, old);
        names += 1;
        for e in ok.edits {
            const i = at.get(span_key(e.at)) ?? {
                at.put(a, span_key(e.at), out.len());
                out.push(e);
                continue;
            };
            // .{ .sideLength }：字段和同名的变量都改，简写照旧
            if (out.items[i].text != e.text) out.items[i].text = ok.want;
        }
    }
    return .{ .edits = out.items, .names, .left = left.items };
}

/// basalt fix --names 的这一步：paths 里的每个包（没有 package.jsonc 的文件夹是里面的每个文件）改名、写回去。check：只列出来
pub fn names_cmd(gpa: mem.Allocator, paths: []const []const u8, check: bool) u8 {
    var arena = mem.Arena.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var failed = false;
    var any = false;
    for p in paths {
        const full: []const u8 = io.path.absolute(a, p) catch p;
        const pkg = load.package_dir_of(a, full);
        var files = List([]const u8).init(a);
        if (load.is_dir(full)) {
            const skip: Fn(io.WalkEntry) bool = |e| => if (e.is_dir) e.name.starts_with(".")
                or e.name in .{ "basalt-out", "node_modules" }
                else !e.name.ends_with(".bsl");
            const inside = io.walk_unignored(io.blocking(), a, full, skip) catch continue;
            for f in inside { files.push(io.path.join(a, full, f)); }
        } else files.push(full);
        for f in files.items {
            const got = rename_in(gpa, a, f, check);
            any = any or got.names != 0;
            failed = failed or got.failed;
            if (pkg.len != 0) break; // 是包：从哪个文件进去都是整个包
        }
    }
    return if (failed or (check and any)) 1 else 0;
}

const Done = struct { names: usize = 0, failed: bool = false };

fn rename_in(gpa: mem.Allocator, @arena a: mem.Allocator, entry: []const u8, check: bool) Done {
    var s = Session.init(gpa);
    defer s.deinit();
    const an = s.analyze(entry);
    defer an.release();
    if (!an.loaded) { io.eprintln($"error: can't load {io.path.display(a, entry)}"); return .{ .failed = true }; }
    var broken: usize = 0;
    for *d in an.w.diags.items { broken += (d.severity == .error_) as usize; }
    if (broken != 0 or an.prog.diags.items.len != 0) { // 没查到的地方改不到，改一半更糟
        io.eprintln($"error: {io.path.display(a, entry)}: names are renamed once the code compiles (basalt check)");
        return .{ .failed = true };
    }
    const p = plan(an, a);
    const where: Fn(Span) []const u8 = |x| => {
        const pos = an.position(x.unit, x.begin, .utf8);
        return fmt.alloc_print(a, $"{io.path.display(a, an.path_of(x.unit))}:{pos.line + 1}:{pos.character + 1}");
    };
    var out = Done{ .names = p.names };
    var files: usize = 0;
    for unit in [0..an.unit_count()) {
        var ed = Edits.init(an.prog.units.items[unit].text);
        var n: usize = 0;
        for e in p.edits {
            if (e.at.unit != unit) continue;
            if (check) io.println($"{where(e.at)}: {an.span_text(e.at)} -> {e.text}");
            ed.replace(a, e.at.begin, e.at.end, e.text) catch continue;
            n += 1;
        }
        if (n == 0) continue;
        files += 1;
        if (check) continue;
        const path = an.path_of(unit);
        const text = ed.apply(a) catch { out.failed = true; continue; };
        io.write_atomic(io.blocking(), a, path, text) catch {
            io.eprintln($"error: can't write {io.path.display(a, path)}");
            out.failed = true;
        };
    }
    for x in p.left { io.println($"{where(x.at)}: '{x.name}' stays as it is: {x.why}"); }
    if (p.names != 0)
        io.println($"{if (check) "would rename" else "renamed"} {p.names} name{if (p.names == 1) "" else "s"} ({p.edits.len} places in {files} file{if (files == 1) "" else "s"})");
    return out;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import .queries.{Fixture};

test "驼峰的名字整包改：字段、方法、枚举成员、变体、函数、变量、错误，连用到的地方；撞上的留着" {
    const files = [_][2][]const u8{
        .{
            "app.bsl",
            \\const maxItems = 3;
            \\const Shape = struct {
            \\    sideLength: f32 = 1,
            \\    side: f32 = 0,
            \\    Side: f32 = 0,
            \\    fn scaleBy(self: *Shape, byHow: f32) void { self.sideLength *= byHow; }
            \\};
            \\const Kind = union(enum) { Point, Circle: f32 };
            \\const Color = enum { Red, DarkBlue };
            \\fn make(sideLength: f32) Shape { return .{ .sideLength }; }
            \\fn mayFail(x: i32) !i32 { return if (x > maxItems) error.TooBig else x; }
            \\fn main() !void {
            \\    var shape = make(2);
            \\    shape.scaleBy(2);
            \\    const k = Kind{ .Circle = shape.sideLength };
            \\    switch (k) { .Point => {}, .Circle => |r| { _ = r; } }
            \\    _ = mayFail(9) catch |e| switch (e) { error.TooBig => 0 };
            \\}
            \\
        },
    };
    var f = try Fixture.init(testing.allocator(), "naming", files[0..], "app.bsl");
    defer f.deinit();
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const p = plan(f.an, a);
    var ed = Edits.init(files[0][1]);
    for e in p.edits { try ed.replace(a, e.at.begin, e.at.end, e.text); }
    const text = try ed.apply(a);
    for want in [_][]const u8{
        "const max_items = 3;", "    side_length: f32 = 1,", "    Side: f32 = 0,",
        "fn scale_by(self: *Shape, by_how: f32) void { self.side_length *= by_how; }", "{ point, circle: f32 }",
        "const Color = enum { red, dark_blue };",
        "fn make(side_length: f32) Shape { return .{ .side_length }; }",
        "fn may_fail(x: i32) !i32 { return if (x > max_items) error.too_big else x; }", "    shape.scale_by(2);",
        "Kind{ .circle = shape.side_length }", ".point => {}, .circle => |r|",
        "may_fail(9) catch |e| switch (e) { error.too_big => 0 }"
    } {
        #expect(text.contains(want)) catch |err| { io.eprintln($"no '{want}' in:\n{text}"); return err; };
    }
    try #expect(p.left.len == 1 and p.left[0].name == "Side" and p.left[0].why == "there's a 'side' already");
}

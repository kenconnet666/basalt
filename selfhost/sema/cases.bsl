//*
检查的用例对照（第十三批“自举”的 ③）：用 basalt 写的检查器查 tests/cases 的用例，诊断和用例里写的期望（`// #error(S007): 说法里的一段`）比，
比法同 C++ 的 test-cases（compiler/build/cases.cpp 的 match_diags）：每条诊断要对上一条期望、每条期望要有诊断，位置按行。
用户 2026-12-12 定重写不必逐行照 C++，所以检查器的验收是用例、不是 C++ 的转储（plan.md 的“自举”一行）。

2026-12-12 起用例里的期望全比上了（sema/ 的 458 条，模板按实例比）。还留着兜底的跳过：碰到了还没移植的写法的函数、模块，记下来的
初值 / 默认值 / 属性，还没移植的检查的诊断编号——那里的诊断和期望都不比，数字里分开记“比了”和“跳过”（对照的测试要它是 0）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, HashMap};
import ..load;
import ..syntax.lexer;
import ..syntax.lexer.{Diags};
import ..syntax.parser;
import std.core.io;

// 用例里的一条期望
const Expect = struct {
    line: u32,
    code: []const u8,
    text: []const u8,
    matched: bool = false,
};

pub const CaseResult = struct {
    loaded: bool = true,
    ok: bool = true,
    why: []const u8 = "", // 对不上的：哪条多了、哪条缺了
    compared: u32 = 0, // 比了的期望
    skipped: u32 = 0, // 在还没移植的地方、跳过的期望
    todo_fns: u32 = 0, // 碰到了还没移植的写法的函数
    checked_fns: u32 = 0, // 查了体的函数
    todo_sites: []const Site = &.{}, // 还没移植的写法碰到的地方（文件:行）和次数
    todo_reasons: []const Reason = &.{}, // 细到原因的
};

pub const Reason = struct { why: []const u8, count: u32 };

pub const Site = struct { at: []const u8, count: u32 };

// 还没移植的检查报的编号：这些诊断和期望先不比（移植一块删一个）
const not_ported = [_][]const u8{
    "C001", // 读 C 头文件要工具链（装模块这一层还没接上）
};

fn ported(code: []const u8) bool {
    for (not_ported) |c| {
        if (c == code) return false;
    }
    return true;
}

fn line_of(text: []const u8, offset: u32) u32 {
    var line: u32 = 1;
    for (text[0..#min(offset as usize, text.len)]) |ch| {
        if (ch == '\n') line += 1;
    }
    return line;
}

// 用例里的期望（一行一条，写在第一个 `// #` 后面）和要不要按测试构建查
fn parse_expects(a: mem.Allocator, text: []const u8, out: *List(Expect), tests: *bool) void {
    var it = text.lines();
    var line: u32 = 0;
    while (it.next()) |l| {
        line += 1;
        const d = directive(l) orelse continue;
        if (d == "test") tests.* = true;
        if (!d.starts_with("error")) continue;
        var rest = d[5..];
        var code: []const u8 = "";
        if (rest.starts_with("(")) {
            const close = rest.index_of_byte(')') orelse rest.len;
            code = rest[1..close];
            rest = if (close < rest.len) rest[close + 1 ..] else "";
        }
        if (rest.starts_with(":")) rest = rest[1..];
        out.push(a, .{ .line, .code, .text = rest.trim() }).!;
    }
}

const Range = struct { unit: u32, begin: u32, end: u32 };

fn inside(ranges: []const Range, s: Span) bool {
    for (ranges) |r| {
        if (r.unit == s.unit and r.begin <= s.begin and s.begin < r.end) return true;
    }
    return false;
}

// basalt dump check <file>：查一个文件（同对照的测试），打出诊断（带附注）、还没移植完的函数和跳过的地方；查对照的差别用
pub fn dump_check(a: mem.Allocator, path: []const u8) mem.Error!void {
    var p = load.Program.init(a);
    defer p.deinit();
    if (!p.load(path)) {
        io.println($"failed to load {path}");
        return;
    }
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var expects: List(Expect) = .{};
    defer expects.deinit(al);
    var tests = false;
    parse_expects(al, p.units.items[0].text, &expects, &tests);
    var tt = TypeTable.init(al);
    defer tt.deinit();
    var w = World{ .a = al, .prog = &p, .types = &tt, .opts = .{ .tests } };
    w.setup();
    check_world(&w);
    w.adjust_warnings();
    for (w.diags.items) |d| {
        io.println($"{place(&p, d.span)}: {d.code} {d.message}");
        for (d.notes.items) |n| io.println($"    note {place(&p, n.span)}: {n.message}");
    }
    for (w.functions.items) |f| {
        if (f.todo and f.body != null) io.println($"todo fn {f.display} ({place(&p, .{ .unit = f.unit, .begin = f.decl.name_span.begin, .end = f.decl.name_span.end })})");
    }
    for (w.mods, 0..) |*m, i| {
        if (m.todo) io.println($"todo module {p.units.items[i].path}");
    }
    // 检查器停在哪（文件:行）、为什么：补哪一块看这里
    var sites = w.todo_sites.iter();
    while (sites.next()) |e| io.println($"todo at {e.key} ({e.value}x)");
    var reasons = w.todo_reasons.iter();
    while (reasons.next()) |e| io.println($"todo why {e.key} ({e.value}x)");
    for (w.skipped.items) |s| io.println($"skipped {place(&p, s)}");
}

fn place(p: *const load.Program, s: Span) []const u8 {
    if (s.unit >= p.units.items.len) return "?";
    const u = p.units.items[s.unit];
    return fmt.alloc_print(mem.c_allocator(), $"{u.path}:{line_of(u.text, s.begin)}").!;
}

// 一个用例：装进来、整个查一遍、和期望比；hints：弱警告也比（跑的用例照 basalt run，不加 --hints 不显示弱警告）
pub fn check_case(a: mem.Allocator, path: []const u8, hints: bool) mem.Error!CaseResult {
    var p = load.Program.init(a);
    defer p.deinit();
    p.tests = marked_test(a, path); // 按测试构建装（文档里的例子也编进来）
    if (!p.load(path)) return .{ .loaded = false, .ok = false, .why = "failed to load" };
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const text = p.units.items[0].text;
    var expects: List(Expect) = .{};
    defer expects.deinit(al);
    var tests = false;
    parse_expects(al, text, &expects, &tests);
    var tt = TypeTable.init(al);
    defer tt.deinit();
    var w = World{ .a = al, .prog = &p, .types = &tt, .opts = .{ .tests } };
    w.setup();
    check_world(&w);
    w.adjust_warnings();

    // 不比的地方：碰到还没移植的写法的（函数、模块、跳过的一段；2026-12-12 起用例里一处都没有了，留着兜底）
    var ranges: List(Range) = .{};
    defer ranges.deinit(al);
    for (w.skipped.items) |s| try ranges.push(al, .{ .unit = s.unit, .begin = s.begin, .end = s.end });
    var r = CaseResult{};
    for (w.functions.items) |f| {
        if (f.body == null) continue;
        r.checked_fns += 1;
        if (!f.todo) continue;
        r.todo_fns += 1;
        const end = if (f.decl.body) |body| body.span.end else f.decl.name_span.end;
        try ranges.push(al, .{ .unit = f.unit, .begin = f.decl.name_span.begin, .end });
    }
    for (w.mods, 0..) |*m, i| {
        if (m.todo) try ranges.push(al, .{ .unit = i as u32, .begin = 0, .end = ~(0 as u32) });
    }

    // 比：诊断对期望（同 C++ 的 match_diags）；装模块时报的（import 找不到、语法错）也算
    var why: List(u8) = .{};
    defer why.deinit(al);
    for (p.diags.items) |d| {
        if (!ported(d.code)) continue;
        if (d.file != p.units.items[0].path) {
            try why.append_slice(al, try fmt.alloc_print(al, $"  unexpected: {d.file}: {d.code} {d.message}\n"));
            continue;
        }
        const line = line_of(text, d.begin);
        if (!match(expects.items, line, d.code, d.message)) try why.append_slice(al, try fmt.alloc_print(al, $"  unexpected: line {line}: {d.code} {d.message}\n"));
    }
    for (w.diags.items) |d| {
        if (!ported(d.code) or inside(ranges.items, d.span) or (!hints and d.severity == .hint)) continue;
        var line: u32 = 0;
        if (in_case(&p, d.span.unit)) {
            line = line_of(text, d.span.begin);
        } else {
            for (d.notes.items) |n| { // 别的模块里报的（泛型实例）：算在附注里第一个落在用例文件里的那行
                if (in_case(&p, n.span.unit)) {
                    if (inside(ranges.items, n.span)) break;
                    line = line_of(text, n.span.begin);
                    break;
                }
            }
            if (line == 0) {
                const other = p.units.items[d.span.unit].path;
                try why.append_slice(al, try fmt.alloc_print(al, $"  unexpected: {other}: {d.code} {d.message}\n"));
                continue;
            }
        }
        if (!match(expects.items, line, d.code, d.message)) try why.append_slice(al, try fmt.alloc_print(al, $"  unexpected: line {line}: {d.code} {d.message}\n"));
    }
    for (expects.items) |e| {
        const skip = (e.code.len != 0 and !ported(e.code)) or line_skipped(text, ranges.items, e.line);
        if (skip) {
            r.skipped += 1;
            continue;
        }
        r.compared += 1;
        if (!e.matched) try why.append_slice(al, try fmt.alloc_print(al, $"  missing: line {e.line}: {e.code} {e.text}\n"));
    }
    var sites: List(Site) = .{};
    var it = w.todo_sites.iter();
    while (it.next()) |e| try sites.push(a, .{ .at = try mem.dupe(a, u8, e.key), .count = e.value });
    r.todo_sites = try sites.to_owned_slice(a);
    var reasons: List(Reason) = .{};
    var rit = w.todo_reasons.iter();
    while (rit.next()) |e| try reasons.push(a, .{ .why = try mem.dupe(a, u8, e.key), .count = e.value });
    r.todo_reasons = try reasons.to_owned_slice(a);
    r.ok = why.items.len == 0;
    r.why = try mem.dupe(a, u8, why.items);
    return r;
}

// lex/、syntax/ 的用例：只切词（parse 是 false）或者切词加语法分析，诊断和期望一条条对上（同 C++ 的 match_diags）
pub fn syntax_case(a: mem.Allocator, path: []const u8, parse: bool) mem.Error!CaseResult {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const text = io.read_file(io.blocking(), al, path) catch return .{ .loaded = false, .ok = false, .why = "  can't read it\n" };
    var expects: List(Expect) = .{};
    defer expects.deinit(al);
    var tests = false;
    parse_expects(al, text, &expects, &tests);
    var diags = Diags{ .a = al };
    defer diags.deinit();
    if (parse) {
        _ = parser.parse(al, text, &diags);
    } else {
        if (lexer.lex(al, text, &diags)) |_| {} else |_| {} // 诊断进 diags
    }
    var why: List(u8) = .{};
    defer why.deinit(al);
    for (diags.list.items) |d| {
        const line = line_of(text, d.begin);
        if (!match(expects.items, line, d.code, d.message)) try why.append_slice(al, try fmt.alloc_print(al, $"  unexpected: line {line}: {d.code} {d.message}\n"));
    }
    for (expects.items) |e| {
        if (!e.matched) try why.append_slice(al, try fmt.alloc_print(al, $"  missing: line {e.line}: {e.code} {e.text}\n"));
    }
    return .{ .ok = why.items.len == 0, .why = try mem.dupe(a, u8, why.items), .compared = expects.items.len as u32 };
}

// 用例写了 // #test（装模块之前要知道：测试构建才把文档里的例子编进来）
fn marked_test(a: mem.Allocator, path: []const u8) bool {
    const text = io.read_file(io.blocking(), a, path) catch return false;
    defer mem.free(a, text);
    var it = text.lines();
    while (it.next()) |l| {
        if (directive(l)) |d| {
            if (d == "test") return true;
        }
    }
    return false;
}

// 一行里第一个 `// #` 后面的指令（去掉两头的空白）
fn directive(l: []const u8) ?[]const u8 {
    const at = l.index_of("// #") orelse return null;
    return l[at + 4 ..].trim();
}

// 落在用例文件里：它自己（第 0 个模块），或者它的文档例子合成的附属模块（位置和原文一样）
fn in_case(p: *const load.Program, unit: u32) bool {
    return unit == 0 or (unit < p.units.items.len and p.units.items[unit].host == 0);
}

// 一条诊断对上一条还没对上的期望（同一行、编号一样或者没写、说法里有写的那段）
fn match(expects: []Expect, line: u32, code: []const u8, message: []const u8) bool {
    for (expects) |*e| {
        if (e.matched or e.line != line) continue;
        if (e.code.len != 0 and e.code != code) continue;
        if (e.text.len != 0 and message.index_of(e.text) == null) continue;
        e.matched = true;
        return true;
    }
    return false;
}

// 用例文件的这一行在不在不比的范围里
fn line_skipped(text: []const u8, ranges: []const Range, line: u32) bool {
    for (ranges) |rg| {
        if (rg.unit != 0) continue;
        const first = line_of(text, rg.begin);
        const last = line_of(text, if (rg.end == ~(0 as u32)) text.len as u32 else rg.end);
        if (first <= line and line <= last) return true;
    }
    return false;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.log;

const Tally = struct { cases: u32 = 0, bad: u32 = 0, compared: u32 = 0, skipped: u32 = 0, fns: u32 = 0, todo_fns: u32 = 0, sites: HashMap([]const u8, u32) = .{}, reasons: HashMap([]const u8, u32) = .{} };

fn more_reasons(x: *const Reason, y: *const Reason) bool {
    return x.count > y.count;
}

fn more_sites(x: *const Site, y: *const Site) bool {
    return x.count > y.count;
}

fn run_cases(dir: []const u8, hints: bool) !Tally {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var t = Tally{};
    for (try io.blocking().read_dir(al, dir)) |e| {
        if (e.name[0] == '_') continue;
        const full = load.path_join(al, dir, e.name);
        const path = if (e.is_dir) load.path_join(al, full, "main.bsl") else if (e.name.ends_with(".bsl")) full else continue;
        if (load.other_platform(al, path)) continue; // // #only: 别的平台
        const r = try check_case(al, path, hints);
        if (!r.loaded) continue;
        t.cases += 1;
        t.compared += r.compared;
        t.skipped += r.skipped;
        t.fns += r.checked_fns;
        t.todo_fns += r.todo_fns;
        for (r.todo_sites) |site| {
            const n = t.sites.get(site.at) orelse 0;
            try t.sites.put(al, site.at, n + site.count);
        }
        for (r.todo_reasons) |why| {
            const n = t.reasons.get(why.why) orelse 0;
            try t.reasons.put(al, why.why, n + why.count);
        }
        if (!r.ok) {
            t.bad += 1;
            log.err($"{path}:\n{r.why}");
        }
    }
    log.info($"{dir}: {t.cases} cases, {t.bad} differ; expectations {t.compared} compared, {t.skipped} skipped; functions {t.fns - t.todo_fns} of {t.fns} fully checked");
    // 还没移植的写法碰到最多的几处（文件:行）：挑下一块补什么
    var top: List(Site) = .{};
    defer top.deinit(al);
    var sit = t.sites.iter();
    while (sit.next()) |e| try top.push(al, .{ .at = e.key, .count = e.value });
    top.items.sort_by(more_sites);
    var line: List(u8) = .{};
    defer line.deinit(al);
    for (top.items[0..#min(top.items.len, 12)]) |site| try line.append_slice(al, try fmt.alloc_print(al, $" {site.at}={site.count}"));
    log.info($"todo sites (file:line=count):{line.items}");
    var rs: List(Reason) = .{};
    defer rs.deinit(al);
    var rit = t.reasons.iter();
    while (rit.next()) |e| try rs.push(al, .{ .why = e.key, .count = e.value });
    rs.items.sort_by(more_reasons);
    var line2: List(u8) = .{};
    defer line2.deinit(al);
    for (rs.items[0..#min(rs.items.len, 16)]) |x| try line2.append_slice(al, try fmt.alloc_print(al, $" {x.why}:{x.count}"));
    log.info($"todo reasons:{line2.items}");
    return t;
}

test "自举的检查器：检查的用例（sema/）报的诊断和用例里的期望一条条对得上（一处不跳过）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const al = arena.allocator();
    const root = load.path_join(al, load.dir_of(#src().file), "../..");
    const t = try run_cases(load.path_join(al, root, "tests/cases/sema"), true);
    try #expect(t.bad == 0);
    try #expect(t.cases > 30);
    try #expect(t.skipped == 0 and t.todo_fns == 0); // 期望全比、函数全查完（2026-12-12 做到的，退回去就报）
}

@slow // 158 个用例、半分钟（长的不进 CI）；改了检查器（这个文件夹）时跑 basalt test --slow
test "自举的检查器：跑的用例（run/）查完没有意外的诊断（一处不跳过）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const al = arena.allocator();
    const root = load.path_join(al, load.dir_of(#src().file), "../..");
    const t = try run_cases(load.path_join(al, root, "tests/cases/run"), false);
    try #expect(t.bad == 0);
    try #expect(t.skipped == 0 and t.todo_fns == 0);
}

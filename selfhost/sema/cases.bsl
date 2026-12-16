//*
检查的用例对照（第十三批“自举”的 ③）：用 basalt 写的检查器查 tests/cases 的用例，诊断和用例里写的期望（`// #error(S007): 说法里的一段`）比，
比法同 C++ 的 test-cases（compiler/build/cases.cpp 的 match_diags）：每条诊断要对上一条期望、每条期望要有诊断，位置按行。
用户 2026-12-12 定重写不必逐行照 C++，所以检查器的验收是用例、不是 C++ 的转储（plan.md 的“自举”一行）。

2026-12-12 起用例里的期望全比上了（sema/ 的 458 条，模板按实例比）。还留着兜底的跳过：碰到了还没移植的写法的函数、模块，记下来的
初值 / 默认值 / 属性，还没移植的检查的诊断编号——那里的诊断和期望都不比，数字里分开记“比了”和“跳过”（对照的测试要它是 0）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import ..load;
import ..platform;
import ..syntax.lexer;
import ..syntax.lexer.{Diags};
import ..syntax.parser;
import std.io;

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
    skipped: u32 = 0, // 跳过的期望（还没接上的检查报的编号，not_ported）
    checked_fns: u32 = 0, // 查了体的函数
};

// 还没移植的检查报的编号：这些诊断和期望先不比（移植一块删一个）
const not_ported = [_][]const u8{
    "C001", // 读 C 头文件要工具链（装模块这一层还没接上）
};

fn ported(code: []const u8) bool {
    for c in not_ported {
        if (c == code) return false;
    }
    return true;
}

fn line_of(text: []const u8, offset: u32) u32 {
    return (text[0..#min(offset as usize, text.len)].count("\n") + 1) as u32;
}

// 按行读取用例里的预期诊断。
fn parse_expects(a: mem.Allocator, text: []const u8, out: *List(Expect)) void {
    var it = text.lines();
    var line: u32 = 0;
    while (it.next()) |l| {
        line += 1;
        const d = directive(l) orelse continue;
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

// 与 build 的测试模式一致。在加载模块前确定入口和运行器，避免只查测试体却缺少快照或断言所需的声明。
fn load_case(p: *load.Program, a: mem.Allocator, path: []const u8) bool {
    p.tests = marked_test(a, path);
    p.test_runner = p.tests;
    p.target = load.package_target(a, path) orelse platform.host;
    return p.load(path);
}

// basalt dump check <file>：查一个文件（同用例的比法），打出诊断（带附注）
pub fn dump_check(a: mem.Allocator, path: []const u8) mem.Error!void {
    var p = load.Program.init(a);
    if (!load_case(&p, a, path)) {
        io.println($"failed to load {path}");
        p.deinit();
        return;
    }
    var arena = mem.Arena.init(a);
    const al = arena.allocator();
    var tt = TypeTable.init(al);
    var w = World{ .a = al, .prog = &p, .types = &tt, .opts = .{ .tests = p.tests, .target = p.target } };
    w.setup();
    check_world(&w);
    w.adjust_warnings();
    for d in w.diags.items {
        io.println($"{place(&p, d.span)}: {d.code} {d.message}");
        for n in d.notes.items { io.println($"    note {place(&p, n.span)}: {n.message}"); }
    }
    tt.deinit();
    arena.deinit();
    p.deinit();
}

fn place(p: *const load.Program, s: Span) []const u8 {
    if (s.unit >= p.units.items.len) return "?";
    const u = p.units.items[s.unit];
    return fmt.alloc_print(mem.c_allocator(), $"{u.path}:{line_of(u.text, s.begin)}").!;
}

// 一个用例：装进来、整个查一遍、和期望比；hints：弱警告也比（跑的用例照 basalt run，不加 --hints 不显示弱警告）
pub fn check_case(a: mem.Allocator, path: []const u8, hints: bool) mem.Error!CaseResult {
    var p = load.Program.init(a);
    if (!load_case(&p, a, path)) {
        p.deinit();
        return .{ .loaded = false, .ok = false, .why = "failed to load" };
    }
    var arena = mem.Arena.init(a);
    const al = arena.allocator();
    const text = p.units.items[0].text;
    var expects: List(Expect) = .{};
    parse_expects(al, text, &expects);
    var tt = TypeTable.init(al);
    var w = World{ .a = al, .prog = &p, .types = &tt, .opts = .{ .tests = p.tests, .target = p.target } };
    w.setup();
    check_world(&w);
    w.adjust_warnings();

    var r = CaseResult{};
    for f in w.functions.items {
        if (f.body != null) r.checked_fns += 1;
    }

    // 比：诊断对期望（同 C++ 的 match_diags）；装模块时报的（import 找不到、语法错）也算
    var why: List(u8) = .{};
    const run_check_case: Fn() mem.Error!CaseResult = || => {
        for d in p.diags.items {
            if (!ported(d.code)) continue;
            if (d.file != p.units.items[0].path) {
                why.append_slice(al, fmt.alloc_print(al, $"  unexpected: {d.file}: {d.code} {d.message}\n") catch |cause| return cause) catch |cause| return cause;
                continue;
            }
            const line = line_of(text, d.begin);
            if (!match(expects.items, line, d.code, d.message)) (why.append_slice(al, fmt.alloc_print(al, $"  unexpected: line {line}: {d.code} {d.message}\n") catch |cause| return cause) catch |cause| return cause);
        }
        for d in w.diags.items {
            if (!ported(d.code) or (!hints and d.severity == .hint)) continue;
            var line: u32 = 0;
            if (d.span.unit == 0) {
                line = line_of(text, d.span.begin);
            } else {
                for n in d.notes.items { // 别的模块里报的（泛型实例）：算在附注里第一个落在用例文件里的那行
                    if (n.span.unit == 0) {
                        line = line_of(text, n.span.begin);
                        break;
                    }
                }
                if (line == 0) {
                    const other = p.units.items[d.span.unit].path;
                    why.append_slice(al, fmt.alloc_print(al, $"  unexpected: {other}: {d.code} {d.message}\n") catch |cause| return cause) catch |cause| return cause;
                    continue;
                }
            }
            if (!match(expects.items, line, d.code, d.message)) (why.append_slice(al, fmt.alloc_print(al, $"  unexpected: line {line}: {d.code} {d.message}\n") catch |cause| return cause) catch |cause| return cause);
        }
        for e in expects.items {
            if (e.code.len != 0 and !ported(e.code)) {
                r.skipped += 1;
                continue;
            }
            r.compared += 1;
            if (!e.matched) (why.append_slice(al, fmt.alloc_print(al, $"  missing: line {e.line}: {e.code} {e.text}\n") catch |cause| return cause) catch |cause| return cause);
        }
        r.ok = why.items.len == 0;
        r.why = mem.dupe(a, u8, why.items) catch |cause| return cause;
        return r;
    };
    const outcome = run_check_case();
    why.deinit(al);
    tt.deinit();
    expects.deinit(al);
    arena.deinit();
    p.deinit();
    return outcome;
}

// lex/、syntax/ 的用例：只切词（parse 是 false）或者切词加语法分析，诊断和期望一条条对上（同 C++ 的 match_diags）
pub fn syntax_case(a: mem.Allocator, path: []const u8, parse: bool) mem.Error!CaseResult {
    var arena = mem.Arena.init(a);
    const al = arena.allocator();
    const text = io.read_file(io.blocking(), al, path) catch { const exit_value: mem.Error!CaseResult = .{ .loaded = false, .ok = false, .why = "  can't read it\n" }; arena.deinit(); return exit_value; };
    var expects: List(Expect) = .{};
    parse_expects(al, text, &expects);
    var diags = Diags{ .a = al };
    if (parse) {
        _ = parser.parse(al, text, &diags);
    } else {
        if (lexer.lex(al, text, &diags)) |_| {} else |_| {} // 诊断进 diags
    }
    var why: List(u8) = .{};
    const run_syntax_case: Fn() mem.Error!CaseResult = || => {
        for d in diags.list.items {
            const line = line_of(text, d.begin);
            if (!match(expects.items, line, d.code, d.message)) (why.append_slice(al, fmt.alloc_print(al, $"  unexpected: line {line}: {d.code} {d.message}\n") catch |cause| return cause) catch |cause| return cause);
        }
        for e in expects.items {
            if (!e.matched) (why.append_slice(al, fmt.alloc_print(al, $"  missing: line {e.line}: {e.code} {e.text}\n") catch |cause| return cause) catch |cause| return cause);
        }
        return .{ .ok = why.items.len == 0, .why = mem.dupe(a, u8, why.items) catch |cause| return cause, .compared = expects.items.len as u32 };
    };
    const outcome = run_syntax_case();
    why.deinit(al);
    diags.deinit();
    expects.deinit(al);
    arena.deinit();
    return outcome;
}

// 用例写了 // #test（装模块之前要知道：测试构建才读进测试要的 std 模块）
fn marked_test(a: mem.Allocator, path: []const u8) bool {
    const text = io.read_file(io.blocking(), a, path) catch return false;
    var it = text.lines();
    while (it.next()) |l| {
        if (directive(l)) |d| {
            if (d == "test") { mem.free(a, text); return true; };
        }
    }
    mem.free(a, text);
    return false;
}

// 一行里第一个 `// #` 后面的指令（去掉两头的空白）
fn directive(l: []const u8) ?[]const u8 {
    const at = l.index_of("// #") orelse return null;
    return l[at + 4 ..].trim();
}

// 一条诊断对上一条还没对上的期望（同一行、编号一样或者没写、说法里有写的那段）
fn match(expects: []Expect, line: u32, code: []const u8, message: []const u8) bool {
    for *e in expects {
        if (e.matched or e.line != line) continue;
        if (e.code.len != 0 and e.code != code) continue;
        if (e.text.len != 0 and message.index_of(e.text) == null) continue;
        e.matched = true;
        return true;
    }
    return false;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.diag.log;

const Tally = struct { cases: u32 = 0, bad: u32 = 0, compared: u32 = 0, skipped: u32 = 0, fns: u32 = 0 };

fn run_cases(dir: []const u8, hints: bool) anyerror!Tally {
    const a = testing.allocator();
    var listing = mem.Arena.init(a);
    const entries = io.blocking().read_dir(listing.allocator(), dir) catch |err| { listing.deinit(); return err; };
    // 目录项要用到整轮结束，源码、语法树和诊断只要活到当前用例打印完。
    var scratch = mem.Arena.init(a);
    const al = scratch.allocator();
    var t = Tally{};
    for e in entries {
        scratch.reset();
        if (e.name[0] == '_') continue;
        const full = io.path.join(al, dir, e.name).!;
        const path = if (e.is_dir) io.path.join(al, full, "main.bsl").! else if (e.name.ends_with(".bsl")) full else continue;
        if (load.other_platform(al, path)) continue; // // #only: 别的平台
        const r = check_case(al, path, hints) catch |cause| {
            scratch.deinit();
            listing.deinit();
            return cause;
        };
        if (!r.loaded) continue;
        t.cases += 1;
        t.compared += r.compared;
        t.skipped += r.skipped;
        t.fns += r.checked_fns;
        if (!r.ok) {
            t.bad += 1;
            log.err($"{path}:\n{r.why}");
        }
    }
    log.info($"{dir}: {t.cases} cases, {t.bad} differ; expectations {t.compared} compared, {t.skipped} skipped; {t.fns} functions checked");
    scratch.deinit();
    listing.deinit();
    return t;
}

test "自举的检查器：检查的用例（sema/）报的诊断和用例里的期望一条条对得上（一处不跳过）" {
    var arena = mem.Arena.init(testing.allocator());
    const run_checks: Fn() anyerror!void = || => {
        const al = arena.allocator();
        const root = io.path.join(al, io.path.parent(#src().file), "../..").!;
        const t = run_cases(io.path.join(al, root, "tests/cases/sema").!, true) catch |cause| return cause;
        #expect(t.bad == 0) catch |cause| return cause;
        #expect(t.cases > 30) catch |cause| return cause;
        #expect(t.skipped == 0) catch |cause| return cause; // 期望全比
    };
    const result = run_checks();
    arena.deinit();
    return result;
}

test "自举的检查器：按测试模式加载快照和断言，检查回显服务的清理路径" {
    var arena = mem.Arena.init(testing.allocator());
    const a = arena.allocator();
    const root = io.path.join(a, io.path.parent(#src().file), "../../tests/cases/run").!;
    for file in ([_][]const u8{ "expect_snapshot.bsl", "power_assert.bsl", "net.bsl" }) {
        const result = check_case(a, io.path.join(a, root, file).!, false) catch |err| { arena.deinit(); return err; };
        if (!result.ok) log.err($"{file}: {result.why}");
        #expect(result.loaded and result.ok and result.skipped == 0) catch |err| { arena.deinit(); return err; };
    }
    arena.deinit();
}

@tag(.slow) // 158 个用例、半分钟（长的不进 CI）；改了检查器（这个文件夹）时跑 basalt test --slow
test "自举的检查器：跑的用例（run/）查完没有意外的诊断（一处不跳过）" {
    var arena = mem.Arena.init(testing.allocator());
    const run_checks: Fn() anyerror!void = || => {
        const al = arena.allocator();
        const root = io.path.join(al, io.path.parent(#src().file), "../..").!;
        const t = run_cases(io.path.join(al, root, "tests/cases/run").!, false) catch |cause| return cause;
        #expect(t.bad == 0) catch |cause| return cause;
        #expect(t.skipped == 0) catch |cause| return cause;
    };
    const result = run_checks();
    arena.deinit();
    return result;
}

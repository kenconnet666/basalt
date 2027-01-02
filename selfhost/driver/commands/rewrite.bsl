//*
改写源码的命令（build.md 第 4.1 节）：

  - fmt [--check] [路径…]：按 syntax/format.bsl 的唯一格式改写 .bsl 文件（只动空白）；语法错的文件报出来、不动。
    路径是文件或文件夹（在文件夹里递归找 .bsl，跳过 basalt-out、node_modules、. 开头的）；不给路径就是当前文件夹。
    --check：不改文件，列出要改的，有就退出码 1（CI 用）。

  - fix [--check] [--only=S102,…] [--guesses] [路径…]：查一遍（同 check：文件夹当包），把诊断里带的改法（只给改了不会变意思的）改进文件；只改用户自己的包；
    --only 只改这几种编号的（批量改写法时用：别的警告的改法——比如没用到的变量加 _——不跟着改）
    （std、下载的包、C 头文件生成的不动）；同一处改法只改一次，和前一处重叠的不改（再跑一遍接着改）。--check：列出要改的、有就退出码 1。
    --guesses：猜的改法（拼错的名字换成最像的那个）也套用；平时这种只在编辑器里给人挑。
    --names：改完再把不合命名约定的名字（S107）连用到的地方一起改（ide/naming.bsl，main.bsl 接着调）。
*//

import std.core.mem;
import std.core.text.{Edits};
import std.core.fmt;
import std.heap;
import std.io;
import std.thread;
import std.core.collections.{List, RawList, Set};
import basalt.syntax.format;
import basalt.front.load;
import ..build;
import basalt.platform.target as platform;
import ..workspace;
import basalt.front.checker.{World};

// fmt / fix 不写路径、或者路径是带 basalt.workspace.jsonc 的文件夹时，换成它的每个成员（同 check）
pub fn expand_workspace(al: mem.Allocator, paths: *RawList([]const u8)) void {
    if (paths.items.len > 1) return;
    const dir: []const u8 = if (paths.items.len == 0) "." else paths.items[0];
    if (paths.items.len == 0) paths.push(al, dir);
    const ms = workspace.members(al, dir) ?? return;
    paths.clear();
    for m in ms { paths.push(al, io.path.join(al, dir, m)); }
}

pub fn fmt_cmd(a: mem.Allocator, args: []const []const u8) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var check = false;
    var paths: RawList([]const u8) = .{};
    defer paths.deinit(al);
    for x in args {
        if (x == "--check") check = true else paths.push(al, x);
    }
    expand_workspace(al, &paths); // 不写路径、或者路径是工作区的根：换成它的每个成员
    var files: RawList([]const u8) = .{};
    defer files.deinit(al);
    for p in paths.items { collect(al, p, &files); }
    files.items.sort();
    var changed: usize = 0;
    var failed: usize = 0;
    var blk = io.blocking();
    for f in files.items {
        const text = io.read_file(blk, al, f) catch {
            io.eprintln($"error: can't read {f}");
            failed += 1;
            continue;
        };
        const r = (format.format(al, text));
        if (r == null) {
            io.eprintln($"error: {f} has syntax errors (basalt build shows them); left as it is");
            failed += 1;
            continue;
        }
        if (r == text) continue;
        changed += 1;
        if (check) {
            io.println(f);
        } else {
            io.write_atomic(blk, al, f, r) catch {
                io.eprintln($"error: can't write {f}");
                failed += 1;
            };
        }
    }
    if (check and changed != 0)
        io.println($"{changed} file{if (changed == 1) "" else "s"} not formatted (run basalt fmt)");
    return if (failed != 0 or (check and changed != 0)) 1 else 0;
}

pub fn fix_cmd(a: mem.Allocator, args: []const []const u8) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var check = false;
    var target = platform.host; // --target=：只在那个平台上编的文件（*.posix.bsl、*.macos.bsl……）也能在这台机器上修
    var paths: RawList([]const u8) = .{};
    defer paths.deinit(al);
    var only: RawList([]const u8) = .{};
    defer only.deinit(al);
    var guesses = false;
    for x in args {
        if (x == "--check") {
            check = true;
        } else if (x == "--guesses") {
            guesses = true;
        } else if (x.strip_prefix("--target=")) |t| {
            target = platform.parse(t) ?? {
                io.eprintln($"error: unknown target '{t}' (known: {platform.known}; or a triple like aarch64-linux-gnu)");
                return 2;
            };
        } else if (x.strip_prefix("--only=")) |codes| {
            for code in codes.split(",") {
                if (code.len != 0) only.push(al, code);
            }
        } else {
            paths.push(al, x);
        }
    }
    expand_workspace(al, &paths); // 不写路径、或者路径是工作区的根：换成它的每个成员
    // 只改给的这些路径底下的文件（文件夹：它里面的；一个文件：它所在的包）。查的时候依赖的包也装进来了，
    // 那些不是这次要改的：以前写了 path 的依赖（另一个仓库里的包、编译器自己的包）会一起被改
    var roots: RawList([]const u8) = .{};
    defer roots.deinit(al);
    for p in paths.items {
        const full: []const u8 = io.path.absolute(al, p) catch p;
        if (load.is_dir(full)) {
            roots.push(al, full);
            continue;
        }
        const pkg = load.package_dir_of(al, full);
        roots.push(al, if (pkg.len != 0) pkg else io.path.parent(full));
    }
    // 改完再查一遍，到没有可改的为止（最多 16 遍）：一条语句的语法错只报第一处，改掉它后面的才报出来；
    // 换了名字以后新露出来的也接着改（Map<string, int>：尖括号、Map、补 import、string 和 int 各要一遍）
    var done: RawList(Fixed) = .{};
    defer done.deinit(al);
    var failed = false;
    var round: usize = 0;
    var got: Fixes = undefined;
    const left = mem.alloc(al, [2]u32, paths.items.len); // 每个入口最后一次查时剩几条、其中几条有猜的改法
    while (round < 16) : (round += 1) {
        const last = got;
        got = .{ .al, .only = only.items, .guesses, .roots = roots.items };
        var jobs: RawList(Job) = .{};
        defer jobs.deinit(al);
        for p, root, i in paths.items, roots.items, [0..) {
            if (round != 0 and !last.touched(root)) continue; // 上一遍这里没改过：不必再查（工作区有几十个包）
            jobs.push(al, .{ .path = p, .target, .arena = mem.Arena.init(heap.gpa()), .got = got, .nth = i });
        }
        check_all(a, jobs.items);
        for *j in jobs.items { // 按给的先后并到一起：和一个个查的一样
            got.take(&j.got);
            left[j.nth] = .{ j.got.left, j.got.guessed };
            j.arena.deinit();
        }
        if (apply_fixes(al, &got, check, &done, &failed) == 0 or check) break;
    }
    var applied: usize = 0;
    for f in done.items {
        applied += f.count;
        if (!check) io.println($"fixed {f.count} in {f.shown}");
    }
    if (check and applied != 0) {
        const files = done.items.len;
        io.println($"{applied} fix{if (applied == 1) "" else "es"} in {files} file{if (files == 1) "" else "s"} (run basalt fix)");
    }
    if (!check) { // 剩下的：一句不说的话，以为都好了
        var many: u32 = 0;
        var guessed: u32 = 0;
        for x in left { many += x[0]; guessed += x[1]; }
        if (many != 0)
            io.eprintln($"{many} left without a sure fix (basalt check shows them){if (guessed == 0) "" else $"; 'basalt fix --guesses' also tries the guessed ones, {guessed} of them"}");
    }
    return if (failed or (check and applied != 0)) 1 else 0;
}

// 查一个入口、收它的改法（几个一起，各用各的内存）
const Job = struct {
    path: []const u8,
    target: platform.Target,
    arena: mem.Arena,
    got: Fixes,
    nth: usize = 0, // 是第几个入口

    fn go(self: *Job) void {
        self.got.al = self.arena.allocator();
        _ = build.build(heap.gpa(), self.path, .{
            .check_only = true,
            .quiet = true,
            .target = self.target,
            .on_checked = .{ .ctx = &self.got, .f = collect_fixes }
        });
    }
};

// 工作区几十个包一起查：各是各的程序，互不相干
fn check_all(a: mem.Allocator, jobs: []Job) void {
    var next: usize = 0;
    const loop: Fn() void = || => {
        while (true) {
            const i = #atomic_rmw(&next, .add, 1, .relaxed);
            if (i >= jobs.len) return;
            jobs[i].go();
        }
    };
    var helpers: RawList(thread.Thread(void)) = .{};
    defer helpers.deinit(a);
    for _ in [1..#min(jobs.len, thread.cpu_count())) {
        helpers.push(a, thread.spawn(a, .{ .name = "fix" }, loop) catch break);
    }
    loop();
    for *t in helpers.items { t.join(); }
}

const Fixed = struct { shown: []const u8, count: usize };

// 一遍收到的改法套到文件上（check：只列出来）；done 里按文件累计改了几处。给这一遍改了几处
fn apply_fixes(al: mem.Allocator, got: *Fixes, check: bool, done: *RawList(Fixed), failed: *bool) usize {
    var applied: usize = 0;
    var blk = io.blocking();
    for *f in got.files.items {
        // 按位置排、同样的只留一处；和前一处重叠的不改。从同一处开始的，长的先来：外面整句换掉的（String s → var s: String）
        // 比里面一个词的（String → []const u8）要紧，词的那条下一遍再说
        f.edits.items.sort_by(|x, y| => x.begin < y.begin
            or (x.begin == y.begin and (x.end > y.end or (x.end == y.end and mem.less(x.text, y.text)))));
        var keep = List(FileEdit).init(al);
        defer keep.deinit();
        for e in f.edits.items {
            if (keep.items.len != 0) {
                const last = keep.items[^1];
                if (last.begin == e.begin and last.end == e.end and last.text == e.text) continue; // 同样的
                if (e.begin < last.end) continue; // 和前一处重叠
                // 挨着前一处的末尾插的（外面整句换成 m.put(…)，里头的 len 后面补 ()）：换掉的那段里已经没有它了，下一遍再说
                if (e.begin == e.end and e.begin == last.end and last.begin != last.end) continue;
            }
            keep.push(if (e.text.len == 0) whole_line(f.text, e) else e);
        }
        if (keep.items.len == 0) continue;
        var ed = Edits.init(f.text); // 一次套上（排好、不重叠的）
        defer ed.deinit(al);
        for e in keep.items { ed.replace(al, e.begin, e.end, e.text).!; }
        const text = ed.apply(al).!;
        const shown = io.path.display(al, f.path);
        if (check) {
            for e in keep.items { io.println($"{shown}: {e.title}"); }
        } else {
            io.write_atomic(blk, al, f.path, text) catch {
                io.eprintln($"error: can't write {shown}");
                failed.* = true;
                continue;
            };
        }
        applied += keep.items.len;
        var seen = false;
        for *d in done.items {
            if (d.shown != shown) continue;
            d.count += keep.items.len;
            seen = true;
        }
        if (!seen) done.push(al, .{ .shown, .count = keep.items.len });
    }
    return applied;
}

// 去掉的正好是整行的内容：连这一行一起去掉；去掉以后上下都是空行的，去掉一条
fn whole_line(text: []const u8, e: FileEdit) FileEdit {
    var begin = e.begin;
    while (begin > 0 and text[begin - 1] in .{ ' ', '\t' }) begin -= 1;
    if (begin > 0 and text[begin - 1] != '\n') return e;
    var out = e;
    out.begin = begin;
    if (e.end == e.begin or text[e.end - 1] != '\n') { // 给的就是整行、连着换行的：别把下一行（空行）也算进来
        const end = e.end + text[e.end..].line_end(0);
        if (text[e.end..end].trim().len != 0 or end >= text.len) return e;
        out.end = end + 1;
    }
    const after = text[out.end..];
    const above = begin == 0 or text[0..begin].ends_with("\n\n");
    if (above and after.starts_with("\n")) out.end += 1;
    return out;
}

const FileEdit = struct { begin: usize, end: usize, text: []const u8, title: []const u8 };
const FileFixes = struct { path: []const u8, text: []const u8, edits: RawList(FileEdit) = .{} };

// 收到的改法：按文件（几个入口查到同一个文件时同样的改动后面去重）
const Fixes = struct {
    al: mem.Allocator,
    only: []const []const u8 = &.{}, // 空的是都要
    guesses: bool = false, // 猜的改法（拼错的名字换成最像的）也套用
    roots: []const []const u8 = &.{}, // 只改这些文件夹底下的文件（绝对路径）；空的是不限
    files: RawList(FileFixes) = .{},
    left: u32 = 0, // 没有改法可套的几条
    guessed: u32 = 0, // 其中有猜的改法、这次不套的

    // path 在不在要改的范围里
    fn within(self: *const Fixes, path: []const u8) bool {
        if (self.roots.len == 0) return true;
        const full: []const u8 = io.path.absolute(self.al, path) catch path;
        for r in self.roots {
            if (io.path.inside(full, r)) return true;
        }
        return false;
    }

    // 改过 root 底下的文件吗
    fn touched(self: *const Fixes, root: []const u8) bool {
        for f in self.files.items { if (io.path.inside(f.path, root)) return true; }
        return false;
    }

    fn wants(self: *const Fixes, code: []const u8) bool {
        return self.only.len == 0 or self.only.contains(code);
    }

    // 别处收的并进来（拷一份）
    fn take(self: *Fixes, other: *const Fixes) void {
        for f in other.files.items {
            const own = self.file(f.path, f.text);
            for e in f.edits.items {
                own.edits.push(self.al, .{
                    ..e,
                    .text = mem.dupe(self.al, u8, e.text),
                    .title = mem.dupe(self.al, u8, e.title)
                });
            }
        }
    }

    fn file(self: *Fixes, path: []const u8, text: []const u8) *FileFixes {
        const full: []const u8 = io.path.absolute(self.al, path) catch path; // 几个入口查到同一个文件时有的是相对路径、有的是绝对的
        for *f in self.files.items {
            if (f.path == full) return f;
        }
        self.files.push(self.al, .{ .path = mem.dupe(self.al, u8, full), .text = mem.dupe(self.al, u8, text) });
        return &self.files.items[^1];
    }

    fn add(
        self: *Fixes, path: []const u8, text: []const u8, begin: u32, end: u32, with: []const u8, title: []const u8
    ) void {
        const f = self.file(path, text);
        for *e in f.edits.items { // 从同一个模块缺了几个名字：并成一条 import
            if (e.begin != begin or e.end != end) continue;
            const both = join_import(self.al, e.text, with) ?? continue;
            e.text = both;
            e.title = fmt.alloc_print(self.al, $"add '{both.trim()}'");
            return;
        }
        f.edits.push(self.al, .{
            .begin,
            .end,
            .text = mem.dupe(self.al, u8, with),
            .title = mem.dupe(self.al, u8, title)
        });
    }
};

// 两条要加的 import 点名的是同一个模块（import .x.{A}; 和 import .x.{B};）：并成 import .x.{A, B};，名字照字母排。
// 不是是 null
fn join_import(al: mem.Allocator, one: []const u8, more: []const u8) ?[]const u8 {
    if (!one.trim().starts_with("import ")) return null;
    const open = (one.index_of(".{") ?? return null) + 2;
    if (!more.starts_with(one[0..open])) return null;
    const close = one.index_of("}") ?? return null;
    const name = more[open .. more.index_of("}") ?? return null];
    var at = close; // 插在头一个该在它后面的名字前面
    var pos = open;
    var names = one[open..close].split(", ");
    while (names.next()) |x| {
        if (x == name) return mem.dupe(al, u8, one);
        if (at == close and mem.less(name, x)) at = pos;
        pos += x.len + ", ".len;
    }
    if (at == close) return fmt.alloc_print(al, $"{one[0..close]}, {name}{one[close..]}");
    return fmt.alloc_print(al, $"{one[0..at]}{name}, {one[at..]}");
}

// build 查完时调：用户自己的包里的文件上的改法收下来（一个改法的几处改动都在用户的文件里才收）
fn collect_fixes(ctx: *anyopaque, p: *load.Program, w: ?*World) void {
    const self = ctx as *Fixes;
    const mine: Fn(u32) bool = |unit| => unit < p.units.items.len
        and !p.units.items[unit].is_c
        and !p.packages.items[p.units.items[unit].package].external
        and self.within(p.units.items[unit].path);
    for d in p.diags.items { // 语法报的（缺的 ';'）
        if (!self.wants(d.code)) continue;
        const f = d.fix ?? {
            if (self.within(d.file)) self.left += 1;
            continue;
        };
        if (f.guess and !self.guesses) {
            if (self.within(d.file)) { self.left += 1; self.guessed += 1; }
            continue;
        }
        if (f.file.len != 0) { // 改的是 package.jsonc
            const text = io.read_file(io.blocking(), self.al, f.file) catch continue;
            if (self.within(f.file)) self.add(f.file, text, f.begin, f.end, f.text, f.title);
            continue;
        }
        for u in p.units.items {
            if (u.path == d.file and !u.is_c and !p.packages.items[u.package].external and self.within(u.path))
                self.add(u.path, u.text, f.begin, f.end, f.text, f.title);
        }
    }
    const world = w ?? return;
    // 还有错误的文件里，警告带的改法先不套：语句坏着时“没用到”“不用 .!”是照残缺的程序推的（用到它的那条语句没解析出来），
    // 套上去把对的代码改坏。错误改完的下一遍再查，那时的警告才作数
    var broken: Set(u32) = .{};
    defer broken.deinit(self.al);
    for d in p.diags.items {
        for u, i in p.units.items, [0..) {
            if (u.path == d.file) _ = broken.put(self.al, i as u32);
        }
    }
    for d in world.diags.items {
        if (d.severity == .error_) _ = broken.put(self.al, d.span.unit);
    }
    for d in world.diags.items {
        if (!self.wants(d.code)) continue;
        if (d.severity != .error_ and broken.contains(d.span.unit)) continue;
        if (mine(d.span.unit) and !d.fixes.items.any(|f| => !f.guess or self.guesses)) {
            self.left += 1;
            if (d.fixes.items.len != 0) self.guessed += 1;
        }
        for f in d.fixes.items {
            var ok = !f.guess or self.guesses;
            for e in f.edits { ok = ok and mine(e.span.unit); }
            if (!ok) continue;
            for e in f.edits {
                const u = &p.units.items[e.span.unit];
                self.add(u.path, u.text, e.span.begin, e.span.end, e.text, f.title);
            }
            break; // 一条诊断上的几条改法是几种里挑一种（?. 还是 .!.）：套排在前面、能套的那条
        }
    }
}

// 路径是文件就是它；是文件夹就递归找 .bsl（跳过产物、依赖、. 开头的文件夹、.gitignore 忽略的）
fn collect(al: mem.Allocator, p: []const u8, out: *RawList([]const u8)) void {
    const files = io.walk_unignored(io.blocking(), al, p, skip_in_tree) catch {
        out.push(al, p); // 不是文件夹：当文件
        return;
    };
    const base = if (p.starts_with("./")) p[2..] else p; // 显示时不带开头的 ./
    for rel in files { out.push(al, if (base == "." or base.len == 0) rel else io.path.join(al, base, rel)); }
}

fn skip_in_tree(e: io.WalkEntry) bool {
    if (e.is_dir) return e.name.starts_with(".") or e.name == "basalt-out" or e.name == "node_modules";
    return !e.name.ends_with(".bsl");
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.time;

// 同一时钟刻度可能有并行用例启动。只使用这次调用亲自创建的目录。
fn fix_test_dir(al: mem.Allocator, stamp: u64) ![]const u8 {
    const fs = io.blocking();
    try fs.make_path("basalt-out");
    var index: usize = 0;
    while (true) : (index += 1) {
        const dir = fmt.alloc_print(al, $"basalt-out/fix-test-{stamp}-{index}");
        fs.make_dir(dir) catch |err| {
            mem.free(al, dir);
            if (err != error.already_exists) return err;
            continue;
        };
        return dir;
    }
}

test "basalt fix：具名函数写出函数体，保留显式字段、类型、下标和 lambda 箭头" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const before =
        \\const P = struct { x: u32 };
        \\fn next(x: u32) u32 => x + 1;
        \\fn save(p: *P, x: u32) void => apply(p, |n| => n + x);
        \\fn apply(p: *P, f: Fn(u32) u32) void { p.x = f(p.x); }
        \\pub fn main() void {
        \\    const xs = [_]u32{ 1, 2 };
        \\    const x = xs[xs.len - 1];
        \\    var p: P = P{ .x = x };
        \\    save(&p, next(x));
        \\}
        \\
    ;
    const after =
        \\const P = struct { x: u32 };
        \\fn next(x: u32) u32 { return x + 1; }
        \\fn save(p: *P, x: u32) void { apply(p, |n| => n + x); }
        \\fn apply(p: *P, f: Fn(u32) u32) void { p.x = f(p.x); }
        \\pub fn main() void {
        \\    const xs = [_]u32{ 1, 2 };
        \\    const x = xs[xs.len - 1];
        \\    var p: P = P{ .x = x };
        \\    save(&p, next(x));
        \\}
        \\
    ;
    const got = try run_fix(testing.allocator(), arena.allocator(), before, true);
    try #expect(got == after);
}

test "basalt fix：一条 import 里几个没用的名字（结尾连着一串、中间夹着用到的）一次删干净" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.core.mem.{Endian, Allocator, align_forward, copy, read, set};
        \\
        \\pub fn main() void {
        \\    const e: Endian = .little;
        \\    _ = e;
        \\    _ = align_forward(3, 4);
        \\}
        \\
    ;
    const after =
        \\import std.core.mem.{Endian, align_forward};
        \\
        \\pub fn main() void {
        \\    const e: Endian = .little;
        \\    _ = e;
        \\    _ = align_forward(3, 4);
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：只给 lambda 补箭头，不改循环、注释和字符串" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\pub fn main() void {
        \\    const f: Fn(u32) u32 = |n| n + 1;
        \\    const zero: Fn() u32 = ||{ return 0; };
        \\    const label = "|x| x"; // |n| n
        \\    for c in label { _ = f(c + zero()); }
        \\}
        \\
    ;
    const after =
        \\pub fn main() void {
        \\    const f: Fn(u32) u32 = |n| => n + 1;
        \\    const zero: Fn() u32 = || => { return 0; };
        \\    const label = "|x| x"; // |n| n
        \\    for c in label { _ = f(c + zero()); }
        \\}
        \\
    ;
    const got = try run_fix(a, arena.allocator(), before, true);
    try #expect(got == after);
}

test "basalt fix：同一时钟刻度的两个用例各有独立目录" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const first = try fix_test_dir(al, 0);
    defer io.blocking().delete(first) catch {};
    const second = try fix_test_dir(al, 0);
    defer io.blocking().delete(second) catch {};
    try #expect(first != second);
}

test "basalt fix：只改给的路径底下的文件——依赖的包（deps 里写了 path 的）里有能改的也不动" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const fs = io.blocking();
    const dir = try fix_test_dir(al, time.Instant.now().ns);
    defer fs.delete_tree(al, dir) catch {};
    const lib = fmt.alloc_print(al, $"{dir}/lib");
    const app = fmt.alloc_print(al, $"{dir}/app");
    try fs.make_path(lib);
    try fs.make_path(app);
    try io.write_file(fs, fmt.alloc_print(al, $"{lib}/package.jsonc"), "{ \"name\": \"lib\" }\n");
    try io.write_file(
        fs, fmt.alloc_print(al, $"{app}/package.jsonc"),
        "{ \"name\": \"app\", \"deps\": { \"lib\": { \"path\": \"../lib\" } } }\n"
    );
    const lib_file = fmt.alloc_print(al, $"{lib}/index.bsl");
    const app_file = fmt.alloc_print(al, $"{app}/main.bsl");
    // 两边各有一条没用的 import（S102，改法是删掉）
    try io.write_file(fs, lib_file, "import std.io;\n\npub fn twice(n: i32) i32 {\n    return n * 2;\n}\n");
    try io.write_file(
        fs, app_file, "import std.io;\nimport lib;\n\npub fn main() void {\n    _ = lib.twice(2);\n}\n"
    );
    try #expect(fix_cmd(a, &.{app}) == 0);
    try #expect(!(try io.read_file(fs, al, app_file)).contains("import std.io;"));
    try #expect((try io.read_file(fs, al, lib_file)).contains("import std.io;")); // 依赖的包没动
    try #expect(fix_cmd(a, &.{ "--check", app }) == 0);
    try #expect(fix_cmd(a, &.{ "--check", lib }) == 1); // 点名要改它时才改
    try #expect(fix_cmd(a, &.{lib}) == 0);
    try #expect(!(try io.read_file(fs, al, lib_file)).contains("import std.io;"));
}

test "basalt fix --guesses：没人用的私有声明整段删掉（S126），连着它的说明；别的说明、分节的横线留着" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const fs = io.blocking();
    const dir = try fix_test_dir(al, time.Instant.now().ns);
    defer fs.delete_tree(al, dir) catch {};
    const file = fmt.alloc_print(al, $"{dir}/main.bsl");
    const text =
        \\// 文件的说明
        \\
        \\// ---- 数 ----
        \\const gone: u32 = 1; // 行尾的
        \\const kept: u32 = 2;
        \\
        \\// 说明一
        \\// 说明二
        \\fn dead(
        \\    a: u32
        \\) u32 {
        \\    return a;
        \\}
        \\
        \\pub fn main() void { _ = kept; }
        \\
    ;
    try io.write_file(fs, file, text);
    try #expect(fix_cmd(a, &.{ "--guesses", "--only=S126", file }) == 0);
    const want = "// 文件的说明\n\n// ---- 数 ----\nconst kept: u32 = 2;\n\npub fn main() void { _ = kept; }\n";
    try #expect((try io.read_file(fs, al, file)) == want);
}

test "basalt fix：去掉没用到的 import，留着它们和下面之间的空行" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const after = try run_fix(
        a,
        arena.allocator(),
        \\import std.core.mem;
        \\import std.io;
        \\import std.core.fmt.{alloc_print, parse_int};
        \\import std.core.math;
        \\
        \\// 说明
        \\pub fn main() void { io.println("x"); _ = parse_int(i32, "1", 10) catch 0; }
        \\
        ,
        true
    );
    try #expect(after.starts_with("import std.io;\nimport std.core.fmt.{parse_int};\n\n// 说明\n"));
}

test "basalt fix：判过空的字段路径上多余的 .! 去掉（S116）；没判过的、判的是别的字段的、& 后面的不动" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const after = try run_fix(
        a,
        al,
        \\const Inner = struct { n: i32 };
        \\const Box = struct { inner: ?Inner = null, count: ?i32 = null };
        \\
        \\pub fn read(b: *const Box, c: Box) i32 {
        \\    if (b.inner != null and b.inner.!.n > 0) return b.inner.!.n;
        \\    if (c.count == null) return 0;
        \\    return c.count.! + b.count.!;
        \\}
        \\
        \\// &x.!、&b.count.! 取的是里面那个值的地址：判过空这里的 .! 也去不得
        \\pub fn addr(b: *Box, x: ?i32) i32 {
        \\    if (b.count != null and x != null) {
        \\        const p = &b.count.!;
        \\        const q = &x.!;
        \\        return p.* + q.*;
        \\    }
        \\    return 0;
        \\}
        \\
        \\pub fn main() void {
        \\    var box = Box{};
        \\    _ = read(&.{}, .{}) + addr(&box, null);
        \\}
        \\
        ,
        true
    );
    try #expect(after.contains("if (b.inner != null and b.inner.n > 0) return b.inner.n;"));
    try #expect(after.contains("return c.count + b.count.!;")); // b.count 没判过：留着
    try #expect(after.contains("const p = &b.count.!;") and after.contains("const q = &x.!;"));
}

test "basalt fix：别处的多行文字改成一行一个 \\\\、有洞的行 $\\\\；这种行后面缺的标点补在下一行；没收尾的 $\"… 不往字里补分号" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const after = try run_fix(
        a,
        al,
        \\import std.io;
        \\pub fn main() void {
        \\    const name = "x";
        \\    const page = $"""
        \\      <b>{name}</b>
        \\        in
        \\      """;
        \\    const js = `hello ${name}
        \\  {there}`;
        \\    const raw =
        \\        \\one
        \\        \\two
        \\    io.println($"{page}{js}{raw}");
        \\}
        \\
        ,
        true
    );
    try #expect(after.contains("        $\\\\<b>{name}</b>\n        \\\\  in\n    ;"));
    try #expect(after.contains("        $\\\\hello {name}\n        \\\\  {there}\n    ;"));
    try #expect(after.contains("        \\\\two\n    ;\n    io."));
    const open = "import std.io;\npub fn main() void {\n    const n = 1;\n    io.println($\"a {n}\n}\n";
    const dir = try fix_test_dir(al, time.Instant.now().ns);
    const file = fmt.alloc_print(al, $"{dir}/app.bsl");
    try io.write_file(io.blocking(), file, open);
    _ = fix_cmd(a, &.{file});
    try #expect((try io.read_file(io.blocking(), al, file)) == open);
    try io.blocking().delete_tree(al, dir);
}

// 用例文件写进临时文件夹：fix --check 有要改的（1）、fix 改好（0）、再 --check 没有要改的（0）；给出改完的文本。
// clean：改完的文件查一遍没有错
fn run_fix(a: mem.Allocator, al: mem.Allocator, before: []const u8, clean: bool) ![]const u8 {
    const dir = try fix_test_dir(al, time.Instant.now().ns);
    const result = fix_in_dir(a, al, dir, before, clean);
    try io.blocking().delete_tree(al, dir);
    return result;
}

fn fix_in_dir(a: mem.Allocator, al: mem.Allocator, dir: []const u8, before: []const u8, clean: bool) ![]const u8 {
    const file = fmt.alloc_print(al, $"{dir}/app.bsl");
    try io.write_file(io.blocking(), file, before);
    try #expect(fix_cmd(a, &.{ "--check", file }) == 1);
    try #expect(fix_cmd(a, &.{file}) == 0);
    const after = try io.read_file(io.blocking(), al, file);
    try #expect(fix_cmd(a, &.{ "--check", file }) == 0); // 改完没有要改的了
    if (clean and !build.build(a, file, .{ .check_only = true, .quiet = true }).ok) {
        _ = build.build(a, file, .{ .check_only = true }); // 还剩什么错：打出来看
        return error.fixed_file_has_errors;
    }
    return after;
}

test "basalt fix：没用的 import 删掉、没用的局部变量改成 _名字、没用的返回值加 _ =；--check 只列出来" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\import std.core.{RawList, mem};
        \\
        \\fn one() u32 {
        \\    return 1;
        \\}
        \\
        \\pub fn main() void {
        \\    const count: u32 = 2;
        \\    one();
        \\    var xs: RawList(u32) = .{};
        \\    _ = &xs;
        \\}
        \\
    ;
    const after =
        \\import std.core.{RawList};
        \\
        \\fn one() u32 {
        \\    return 1;
        \\}
        \\
        \\pub fn main() void {
        \\    const _count: u32 = 2;
        \\    _ = one();
        \\    var xs: RawList(u32) = .{};
        \\    _ = &xs;
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, false)) == after);
}

test "basalt fix：拼错的名字的改法是猜的，平时不套用，--guesses 才换成最像的那个" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const before =
        \\const P = struct { width: u32 };
        \\const Color = enum { red, green };
        \\fn area(p: P) u32 {
        \\    return p.widht * 2;
        \\}
        \\pub fn main() void {
        \\    const c: Color = .gren;
        \\    _ = aera(.{ .width = if (c == .red) 1 else 2 });
        \\}
        \\
    ;
    const after =
        \\const P = struct { width: u32 };
        \\const Color = enum { red, green };
        \\fn area(p: P) u32 {
        \\    return p.width * 2;
        \\}
        \\pub fn main() void {
        \\    const c: Color = .green;
        \\    _ = area(.{ .width = if (c == .red) 1 else 2 });
        \\}
        \\
    ;
    const dir = try fix_test_dir(al, time.Instant.now().ns);
    defer io.blocking().delete_tree(al, dir) catch {};
    const file = fmt.alloc_print(al, $"{dir}/app.bsl");
    try io.write_file(io.blocking(), file, before);
    try #expect(fix_cmd(a, &.{ "--check", file }) == 0 and fix_cmd(a, &.{file}) == 0); // 没有能自己套用的
    try #expect((try io.read_file(io.blocking(), al, file)) == before);
    try #expect(fix_cmd(a, &.{ "--check", "--guesses", file }) == 1 and fix_cmd(a, &.{ "--guesses", file }) == 0);
    try #expect((try io.read_file(io.blocking(), al, file)) == after);
    try #expect(build.build(a, file, .{ .check_only = true, .quiet = true }).ok);
}

test "basalt fix --guesses：给模块里的 const 赋值、for 少了数下标的序列、可空的值后面取成员、void 函数 return 带值、字面量缺的字段" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const before =
        \\import std.io;
        \\
        \\const Size = struct { w: f32, h: f32 };
        \\const Point = struct { x: f32, y: f32, on: bool, name: []const u8, next: ?*Point, size: Size };
        \\
        \\const limit = Size{ .w = 1, .h = 2 };
        \\
        \\fn show(xs: []const i32, p: ?Point) void {
        \\    for k, x in xs {
        \\        io.println($"{k} {x}");
        \\    }
        \\    for x, at in xs {
        \\        io.println($"{at} {x}");
        \\    }
        \\    const name = p.name ?? "-";
        \\    io.println($"{name}");
        \\    return 1;
        \\}
        \\
        \\pub fn main() void {
        \\    const p = Point{ .x = 1 };
        \\    limit.w = 3;
        \\    show(&.{ 1, 2 }, p);
        \\}
        \\
    ;
    const after =
        \\import std.io;
        \\
        \\const Size = struct { w: f32, h: f32 };
        \\const Point = struct { x: f32, y: f32, on: bool, name: []const u8, next: ?*Point, size: Size };
        \\
        \\var limit = Size{ .w = 1, .h = 2 };
        \\
        \\fn show(xs: []const i32, p: ?Point) void {
        \\    for k, x in [0..), xs {
        \\        io.println($"{k} {x}");
        \\    }
        \\    for x, at in xs, [0..) {
        \\        io.println($"{at} {x}");
        \\    }
        \\    const name = p?.name ?? "-";
        \\    io.println($"{name}");
        \\    return;
        \\}
        \\
        \\pub fn main() void {
        \\    const p = Point{ .x = 1, .y = 0, .on = false, .name = "", .next = null, .size = .{ .w = 0, .h = 0 } };
        \\    limit.w = 3;
        \\    show(&.{ 1, 2 }, p);
        \\}
        \\
    ;
    const dir = try fix_test_dir(al, time.Instant.now().ns);
    defer io.blocking().delete_tree(al, dir) catch {};
    const file = fmt.alloc_print(al, $"{dir}/app.bsl");
    try io.write_file(io.blocking(), file, before);
    // 平时只套确定的：xs 是一串，另一个名字只会是下标。别的都是猜的
    const sure = before.replace(al, "for k, x in xs {", "for k, x in [0..), xs {")
        .replace(al, "for x, at in xs {", "for x, at in xs, [0..) {");
    try #expect(fix_cmd(a, &.{file}) == 0 and (try io.read_file(io.blocking(), al, file)) == sure);
    // .size 先补成 .{}，它缺的字段下一遍才报：套两遍
    try #expect(fix_cmd(a, &.{ "--guesses", file }) == 0 and fix_cmd(a, &.{ "--guesses", file }) == 0);
    try #expect((try io.read_file(io.blocking(), al, file)) == after);
    try #expect(build.build(a, file, .{ .check_only = true, .quiet = true }).ok);
}

test "basalt fix：漏了的分号自己补，漏了的括号、全局初值前面的 comptime 是猜的，--guesses 才补" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const before =
        \\import std.core.num;
        \\const most = num.max_of(u8);
        \\fn half(n: u8) u8 {
        \\    if (n > 100) {
        \\        return 50;
        \\    return n / 2
        \\}
        \\pub fn main() void {
        \\    _ = half(most);
        \\}
        \\
    ;
    const sure =
        \\import std.core.num;
        \\const most = num.max_of(u8);
        \\fn half(n: u8) u8 {
        \\    if (n > 100) {
        \\        return 50;
        \\    return n / 2;
        \\}
        \\pub fn main() void {
        \\    _ = half(most);
        \\}
        \\
    ;
    const after =
        \\import std.core.num;
        \\const most = comptime num.max_of(u8);
        \\fn half(n: u8) u8 {
        \\    if (n > 100) {
        \\        return 50;
        \\    }
        \\    return n / 2;
        \\}
        \\pub fn main() void {
        \\    _ = half(most);
        \\}
        \\
    ;
    const dir = try fix_test_dir(al, time.Instant.now().ns);
    defer io.blocking().delete_tree(al, dir) catch {};
    const file = fmt.alloc_print(al, $"{dir}/app.bsl");
    try io.write_file(io.blocking(), file, before);
    try #expect(fix_cmd(a, &.{file}) == 0 and (try io.read_file(io.blocking(), al, file)) == sure);
    try #expect(fix_cmd(a, &.{ "--guesses", file }) == 0 and fix_cmd(a, &.{ "--guesses", file }) == 0);
    try #expect((try io.read_file(io.blocking(), al, file)) == after);
    try #expect(build.build(a, file, .{ .check_only = true, .quiet = true }).ok);
}

test "basalt fix：给 const 的局部变量赋值，声明改成 var；没写类型的常量（const k = 5）连类型一起写是猜的" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\
        \\pub fn main() void {
        \\    const n: i32 = 1;
        \\    n += 2;
        \\    io.println($"{n}");
        \\}
        \\
    ;
    const after =
        \\import std.io;
        \\
        \\pub fn main() void {
        \\    var n: i32 = 1;
        \\    n += 2;
        \\    io.println($"{n}");
        \\}
        \\
    ;
    const al = arena.allocator();
    try #expect((try run_fix(a, al, before, true)) == after);
    const dir = try fix_test_dir(al, time.Instant.now().ns);
    defer io.blocking().delete_tree(al, dir) catch {};
    const file = fmt.alloc_print(al, $"{dir}/app.bsl");
    try io.write_file(
        io.blocking(), file, "pub fn main() void {\n    const k = 5;\n    const h = 0.5;\n    k = 6;\n    h = 1;\n}\n"
    );
    try #expect(fix_cmd(a, &.{file}) == 0 and fix_cmd(a, &.{ "--guesses", file }) == 0);
    try #expect(
        (try io.read_file(io.blocking(), al, file))
            == "pub fn main() void {\n    var k: i32 = 5;\n    var h: f64 = 0.5;\n    k = 6;\n    h = 1;\n}\n"
    );
}

test "basalt fix --guesses：switch 漏的分支补上（先写 #panic(\"todo\")，上一个分支没写逗号的补上）、没类型的字面量写上类型、错误联合的插值写 :?" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const before =
        \\import std.io;
        \\
        \\const Color = enum { red, green, blue };
        \\const Shape = union(enum) { none, circle: f32 };
        \\
        \\fn name(c: Color) []const u8 {
        \\    return switch (c) {
        \\        .red => "r"
        \\    };
        \\}
        \\
        \\fn area(s: Shape) f32 {
        \\    switch (s) {
        \\        .none => return 0,
        \\    }
        \\}
        \\
        \\fn load(n: i32) !i32 {
        \\    if (n < 0) return error.negative;
        \\    return n;
        \\}
        \\
        \\pub fn main() void {
        \\    var n = 3;
        \\    n += 1;
        \\    var x: i32 = 1;
        \\    x += 1;
        \\    io.println($"{name(.red)} {area(.none)} {load(n)} {x}");
        \\}
        \\
    ;
    const after =
        \\import std.io;
        \\
        \\const Color = enum { red, green, blue };
        \\const Shape = union(enum) { none, circle: f32 };
        \\
        \\fn name(c: Color) []const u8 {
        \\    return switch (c) {
        \\        .red => "r",
        \\        .green => #panic("todo"),
        \\        .blue => #panic("todo"),
        \\    };
        \\}
        \\
        \\fn area(s: Shape) f32 {
        \\    switch (s) {
        \\        .none => return 0,
        \\        .circle => #panic("todo"),
        \\    }
        \\}
        \\
        \\fn load(n: i32) !i32 {
        \\    if (n < 0) return error.negative;
        \\    return n;
        \\}
        \\
        \\pub fn main() void {
        \\    var n: i32 = 3;
        \\    n += 1;
        \\    var x: i32 = 1;
        \\    x += 1;
        \\    io.println($"{name(.red)} {area(.none)} {load(n):?} {x}");
        \\}
        \\
    ;
    const dir = try fix_test_dir(al, time.Instant.now().ns);
    defer io.blocking().delete_tree(al, dir) catch {};
    const file = fmt.alloc_print(al, $"{dir}/app.bsl");
    try io.write_file(io.blocking(), file, before);
    try #expect(fix_cmd(a, &.{file}) == 0); // 都是猜的：平时不套用
    try #expect((try io.read_file(io.blocking(), al, file)) == before);
    // 插值那条要等前面的类型定了才报得出来：套两遍
    try #expect(fix_cmd(a, &.{ "--guesses", file }) == 0 and fix_cmd(a, &.{ "--guesses", file }) == 0);
    try #expect((try io.read_file(io.blocking(), al, file)) == after);
    try #expect(build.build(a, file, .{ .check_only = true, .quiet = true }).ok);
}

// 意图明确的错误也带改法：改完这个文件就没有错了（缺 ';' 的放在单独的函数里：语法错恢复时同一个函数里后面的错可能要下一遍才报出来）
test "basalt fix：意图明确的错误的改法（行尾的 ';'、'?.'、|*x|、没用的值、没有载荷的变体、接口值取地址、保留显式字段名）" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\const Shape = interface {
        \\    fn area(self: *const Self) f32;
        \\};
        \\
        \\const Circle = struct {
        \\    r: f32,
        \\
        \\    pub fn area(self: *const Circle) f32 {
        \\        return self.r;
        \\    }
        \\};
        \\
        \\const Kind = union(enum) {
        \\    big: u32,
        \\    none,
        \\};
        \\
        \\const P = struct {
        \\    x: u32,
        \\};
        \\
        \\
        \\fn half(p: ?*u32) u32 {
        \\    if (p) |*q| {
        \\        return q.* / 2;
        \\    }
        \\    return 0;
        \\}
        \\
        \\fn three() u32 {
        \\    const x: u32 = 3
        \\    return x;
        \\}
        \\
        \\pub fn main() void {
        \\    const x = three();
        \\    const p: P = .{ .x = x };
        \\    _ = p?.x;
        \\    x + 1;
        \\    const k = Kind{ .none = 1 };
        \\    _ = k;
        \\    const c = Circle{ .r = 1 };
        \\    const s = c as Shape;
        \\    _ = s.area();
        \\    var n: u32 = 4;
        \\    _ = half(&n);
        \\}
        \\
    ;
    const after =
        \\const Shape = interface {
        \\    fn area(self: *const Self) f32;
        \\};
        \\
        \\const Circle = struct {
        \\    r: f32,
        \\
        \\    pub fn area(self: *const Circle) f32 {
        \\        return self.r;
        \\    }
        \\};
        \\
        \\const Kind = union(enum) {
        \\    big: u32,
        \\    none,
        \\};
        \\
        \\const P = struct {
        \\    x: u32,
        \\};
        \\
        \\
        \\fn half(p: ?*u32) u32 {
        \\    if (p) |q| {
        \\        return q.* / 2;
        \\    }
        \\    return 0;
        \\}
        \\
        \\fn three() u32 {
        \\    const x: u32 = 3;
        \\    return x;
        \\}
        \\
        \\pub fn main() void {
        \\    const x = three();
        \\    const p: P = .{ .x = x };
        \\    _ = p.x;
        \\    _ = x + 1;
        \\    const k = Kind.none;
        \\    _ = k;
        \\    const c = Circle{ .r = 1 };
        \\    const s = &c as Shape;
        \\    _ = s.area();
        \\    var n: u32 = 4;
        \\    _ = half(&n);
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：别的语言的写法（function、->、let、mut、&&、||、===、i++、not、elif、:=、default:、throw、public、static、C 和 Go 的参数、字面量里的 x: 1）改完再查、一次调用改到没有可改的；let 改成 const 以后又去改它的，再改成 var" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\
        \\function twice(a: i32) -> i32 {
        \\    return a * 2;
        \\}
        \\
        \\const P = struct { x: i32 = 0, y: i32 = 0 };
        \\
        \\static fn add(i32 a, b i32) i32 {
        \\    const p = P{ x: a, y = b };
        \\    if (a === b) return 0;
        \\    return p.x + p.y;
        \\}
        \\
        \\public fn main() !void {
        \\    var i: i32 = twice(3) + add(1, 2);
        \\    let yes = i > 1;
        \\    let total = P{};
        \\    total.x = "four".length() as i32;
        \\    mut k: i32 = total.x - 4;
        \\    if (yes && i < 9 || i == 4) i++;
        \\    if (not yes) i--;
        \\    if (i == 1) {
        \\        k = 2;
        \\    } elif (i == 2) {
        \\        k = 3;
        \\    }
        \\    b := i + 1;
        \\    i32 c = b + 1;
        \\    switch (c) {
        \\        1 => k = 5,
        \\        default: k = 6,
        \\    }
        \\    if (c == 0) throw error.zero;
        \\    io.println($"{i} {k} {b} {c}");
        \\}
        \\
    ;
    const after =
        \\import std.io;
        \\
        \\fn twice(a: i32) i32 {
        \\    return a * 2;
        \\}
        \\
        \\const P = struct { x: i32 = 0, y: i32 = 0 };
        \\
        \\fn add(a: i32, b: i32) i32 {
        \\    const p = P{ .x = a, .y = b };
        \\    if (a == b) return 0;
        \\    return p.x + p.y;
        \\}
        \\
        \\pub fn main() !void {
        \\    var i: i32 = twice(3) + add(1, 2);
        \\    const yes = i > 1;
        \\    var total = P{};
        \\    total.x = "four".len as i32;
        \\    var k: i32 = total.x - 4;
        \\    if (yes and i < 9 or i == 4) i += 1;
        \\    if (!yes) i -= 1;
        \\    if (i == 1) {
        \\        k = 2;
        \\    } else if (i == 2) {
        \\        k = 3;
        \\    }
        \\    const b = i + 1;
        \\    var c: i32 = b + 1;
        \\    switch (c) {
        \\        1 => k = 5,
        \\        else => k = 6,
        \\    }
        \\    if (c == 0) return error.zero;
        \\    io.println($"{i} {k} {b} {c}");
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：match、单引号的文本、没 import 的模块和容器、List 上的下标、方法没带括号——一次调用改完；补的几条 import 排在一起、后面空一行，用了两回的只补一条" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\// 开头的说明
        \\
        \\const Shape = enum { circle, square };
        \\
        \\fn area(s: Shape) i32 {
        \\    return match (s) {
        \\        .circle => 3,
        \\        .square => 4,
        \\    };
        \\}
        \\
        \\pub fn main() void {
        \\    var xs = List(i32).init(mem.c_allocator());
        \\    defer xs.deinit();
        \\    xs.push(area(.circle));
        \\    const first = xs[0];
        \\    const n = xs.len;
        \\    const s = 'hello';
        \\    io.println($"{first} {n} {s}");
        \\    io.println("done");
        \\}
        \\
    ;
    const after =
        \\// 开头的说明
        \\
        \\import std.core.collections.{List};
        \\import std.core.mem;
        \\import std.io;
        \\
        \\const Shape = enum { circle, square };
        \\
        \\fn area(s: Shape) i32 {
        \\    return switch (s) {
        \\        .circle => 3,
        \\        .square => 4,
        \\    };
        \\}
        \\
        \\pub fn main() void {
        \\    var xs = List(i32).init(mem.c_allocator());
        \\    defer xs.deinit();
        \\    xs.push(area(.circle));
        \\    const first = xs.items[0];
        \\    const n = xs.len();
        \\    const s = "hello";
        \\    io.println($"{first} {n} {s}");
        \\    io.println("done");
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：已经点名 import 的模块里漏了的名字并进那条 import 的花括号——分几行写的接在最后一个名字后面" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\import std.core.collections.{
        \\    HashMap,
        \\};
        \\import std.core.text.{Nearest};
        \\
        \\pub fn main() void {
        \\    var m = HashMap(i32, i32){};
        \\    var s = Set(i32){};
        \\    var n = Nearest.to("abc");
        \\    io.println($"{m.len()} {s.len()} {n.pick()} {same_loosely("a_b", "aB")}");
        \\}
        \\
    ;
    const after =
        \\import std.io;
        \\import std.core.collections.{
        \\    HashMap, Set,
        \\};
        \\import std.core.text.{Nearest, same_loosely};
        \\
        \\pub fn main() void {
        \\    var m = HashMap(i32, i32){};
        \\    var s = Set(i32){};
        \\    var n = Nearest.to("abc");
        \\    io.println($"{m.len()} {s.len()} {n.pick()} {same_loosely("a_b", "aB")}");
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, false)) == after);
}

test "basalt fix：差一步就对的——if 里的 =、枚举成员没写点、遍历 List、println 给了数，一次调用改完" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\import std.core.mem;
        \\import std.core.collections.{List};
        \\
        \\const Color = enum { red, green };
        \\
        \\fn pick(c: Color) i32 {
        \\    return if (c == .red) 1 else 2;
        \\}
        \\
        \\pub fn main() void {
        \\    const c: Color = green;
        \\    var n: i32 = pick(c) + pick(red);
        \\    var xs = List(i32).init(mem.c_allocator());
        \\    defer xs.deinit();
        \\    xs.push(n);
        \\    for x in xs {
        \\        n += x;
        \\    }
        \\    if (n = 3) {
        \\        io.println(n);
        \\    }
        \\    io.println(c);
        \\}
        \\
    ;
    const after =
        \\import std.io;
        \\import std.core.mem;
        \\import std.core.collections.{List};
        \\
        \\const Color = enum { red, green };
        \\
        \\fn pick(c: Color) i32 {
        \\    return if (c == .red) 1 else 2;
        \\}
        \\
        \\pub fn main() void {
        \\    const c: Color = .green;
        \\    var n: i32 = pick(c) + pick(.red);
        \\    var xs = List(i32).init(mem.c_allocator());
        \\    defer xs.deinit();
        \\    xs.push(n);
        \\    for x in xs.items {
        \\        n += x;
        \\    }
        \\    if (n == 3) {
        \\        io.println($"{n}");
        \\    }
        \\    io.println($"{c}");
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：C 式的数数循环、不带括号的区间、range(n)、len(xs)、sizeof、int(x)、sqrt——一次调用改完" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\const P = struct { x: i32 };
        \\
        \\pub fn main() void {
        \\    const xs = [_]i32{ 1, 2, 3 };
        \\    var n: i32 = sizeof(P) as i32 + int(sqrt(2.0)) + min(1, 2);
        \\    for (var i = 0; i < len(xs); i++) {
        \\        n += xs[i];
        \\    }
        \\    for (int i = 1; i <= 3; i += 1) {
        \\        n += xs[i - 1];
        \\    }
        \\    for i in 0..xs.len {
        \\        n += xs[i];
        \\    }
        \\    for i in range(3) {
        \\        n += xs[i];
        \\    }
        \\    for i in range(1, len(xs)) {
        \\        n += xs[i];
        \\    }
        \\}
        \\
    ;
    const after =
        \\const P = struct { x: i32 };
        \\
        \\pub fn main() void {
        \\    const xs = [_]i32{ 1, 2, 3 };
        \\    var n: i32 = #size_of(P) as i32 + #sqrt(2.0) as i32 + #min(1, 2);
        \\    for i in [0..xs.len) {
        \\        n += xs[i];
        \\    }
        \\    for i in [1..3] {
        \\        n += xs[i - 1];
        \\    }
        \\    for i in [0..xs.len) {
        \\        n += xs[i];
        \\    }
        \\    for i in [0..3) {
        \\        n += xs[i];
        \\    }
        \\    for i in [1..xs.len) {
        \\        n += xs[i];
        \\    }
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：p->x、(*p).x、f()?、orelse——一次调用改完；体里有语法错的函数不被去掉 !" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\const P = struct { x: i32 = 0 };
        \\
        \\fn find(xs: []const i32, v: i32) !usize {
        \\    for x, i in xs, [0..) { if (x == v) return i; }
        \\    return error.not_found;
        \\}
        \\
        \\fn first(xs: []const i32) ?i32 {
        \\    return if (xs.len == 0) null else xs[0];
        \\}
        \\
        \\fn run(p: *P, xs: []const i32) !usize {
        \\    p->x = 2;
        \\    (*p).x = 4;
        \\    const at = find(xs, 2)?;
        \\    const at2 = find(xs, p.x)? + 1;
        \\    const f = first(xs) orelse 0;
        \\    return at + at2 + (f as usize);
        \\}
        \\
        \\pub fn main() void {
        \\    var p = P{};
        \\    _ = run(&p, &.{ 1, 2 }) catch 0;
        \\}
        \\
    ;
    const after =
        \\const P = struct { x: i32 = 0 };
        \\
        \\fn find(xs: []const i32, v: i32) !usize {
        \\    for x, i in xs, [0..) { if (x == v) return i; }
        \\    return error.not_found;
        \\}
        \\
        \\fn first(xs: []const i32) ?i32 {
        \\    return if (xs.len == 0) null else xs[0];
        \\}
        \\
        \\fn run(p: *P, xs: []const i32) !usize {
        \\    p.x = 2;
        \\    p.x = 4;
        \\    const at = try find(xs, 2);
        \\    const at2 = try find(xs, p.x) + 1;
        \\    const f = first(xs) ?? 0;
        \\    return at + at2 + (f as usize);
        \\}
        \\
        \\pub fn main() void {
        \\    var p = P{};
        \\    _ = run(&p, &.{ 1, 2 }) catch 0;
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：C 的 case 值: … break;、default:、Rust 的 _ => 和 .circle(r) =>、Shape.circle(x)、枚举写成文本——一次调用改完" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\const Color = enum { red, green, blue };
        \\const Shape = union(enum) { circle: f64, square: f64, none };
        \\
        \\fn name(c: Color) []const u8 {
        \\    switch (c) {
        \\        case .red: return "r";
        \\        .green => return "g";
        \\        default: return "?";
        \\    }
        \\}
        \\
        \\fn count(n: i32) i32 {
        \\    var total: i32 = 0;
        \\    switch (n) {
        \\        case 1:
        \\        case 2:
        \\            total += 1;
        \\            total += n;
        \\            break;
        \\        case 3: total = 3; break;
        \\        case 4:
        \\            break;
        \\        default:
        \\            total = -1;
        \\    }
        \\    return total;
        \\}
        \\
        \\fn area(s: Shape) f64 {
        \\    return switch (s) {
        \\        .circle(r) => r * r,
        \\        .square => |w| w * w,
        \\        _ => 0,
        \\    };
        \\}
        \\
        \\pub fn main() void {
        \\    const c: Color = "green";
        \\    if (c == "red") return;
        \\    _ = .{ name(c), count(2), area(Shape.circle(2.0)) };
        \\}
        \\
    ;
    const after =
        \\const Color = enum { red, green, blue };
        \\const Shape = union(enum) { circle: f64, square: f64, none };
        \\
        \\fn name(c: Color) []const u8 {
        \\    switch (c) {
        \\        .red => return "r",
        \\        .green => return "g",
        \\        else => return "?",
        \\    }
        \\}
        \\
        \\fn count(n: i32) i32 {
        \\    var total: i32 = 0;
        \\    switch (n) {
        \\        1, 2 => {
        \\            total += 1;
        \\            total += n;
        \\        },
        \\        3 => total = 3,
        \\        4 => {},
        \\        else => total = -1,
        \\    }
        \\    return total;
        \\}
        \\
        \\fn area(s: Shape) f64 {
        \\    return switch (s) {
        \\        .circle => |r| r * r,
        \\        .square => |w| w * w,
        \\        else => 0,
        \\    };
        \\}
        \\
        \\pub fn main() void {
        \\    const c: Color = .green;
        \\    if (c == .red) return;
        \\    _ = .{ name(c), count(2), area(Shape{ .circle = 2.0 }) };
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：返回类型前的 -> 和 :、[1, 2, 3]、s[1:3]、s[-1]、x => …、List<T>、for 的几种写法、then——一次调用改完" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.core.mem;
        \\import std.core.collections.{List};
        \\
        \\fn add(a: i32, b: i32) -> i32 {
        \\    return a + b;
        \\}
        \\
        \\fn sub(a: i32, b: i32): i32 {
        \\    return a - b;
        \\}
        \\
        \\fn apply(f: Fn(i32) i32, x: i32) i32 {
        \\    return f(x);
        \\}
        \\
        \\pub fn main() void {
        \\    const zs = [1, 2, 3];
        \\    const s = "hello";
        \\    var list: List<i32> = List<i32>.init(mem.c_allocator());
        \\    defer list.deinit();
        \\    var n = apply(x => x + 1, 1) + apply((x) => x + 2, 1) + (s[1:3].len as i32) + (s[-1] as i32);
        \\    for x of zs { n += x; }
        \\    for (x in zs) { n += x; }
        \\    for (const x of zs) { n += x; }
        \\    foreach (x in zs) { n += x; }
        \\    const k: i32 = if n > 0 then 1 else 2;
        \\    list.push(add(n, k) + sub(n, k));
        \\}
        \\
    ;
    const after =
        \\import std.core.mem;
        \\import std.core.collections.{List};
        \\
        \\fn add(a: i32, b: i32) i32 {
        \\    return a + b;
        \\}
        \\
        \\fn sub(a: i32, b: i32) i32 {
        \\    return a - b;
        \\}
        \\
        \\fn apply(f: Fn(i32) i32, x: i32) i32 {
        \\    return f(x);
        \\}
        \\
        \\pub fn main() void {
        \\    const zs = [_]i32{ 1, 2, 3 };
        \\    const s = "hello";
        \\    var list: List(i32) = List(i32).init(mem.c_allocator());
        \\    defer list.deinit();
        \\    var n = apply(|x| => x + 1, 1) + apply(|x| => x + 2, 1) + (s[1..3].len as i32) + (s[^1] as i32);
        \\    for x in zs { n += x; }
        \\    for x in zs { n += x; }
        \\    for x in zs { n += x; }
        \\    for x in zs { n += x; }
        \\    const k: i32 = if (n > 0) 1 else 2;
        \\    list.push(add(n, k) + sub(n, k));
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：struct Name { … }、class、字段的分号和 int x;、self / &mut self、static、type 别名、Size(1, 2)、Size{ 1, 2 }——一次调用改完" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\struct Point {
        \\    x: i32,
        \\    y: i32,
        \\}
        \\
        \\class Size {
        \\    w: i32;
        \\    int h;
        \\
        \\    public fn area(self) i32 {
        \\        return self.w * self.h;
        \\    }
        \\
        \\    static fn unit() Size {
        \\        return Size(1, 1);
        \\    }
        \\
        \\    fn scale(&mut self, by: i32) void {
        \\        self.w *= by;
        \\    }
        \\};
        \\
        \\enum Color { red, green }
        \\
        \\type Id = i32;
        \\public static const total: Id = 1;
        \\
        \\pub fn main() void {
        \\    var s = Size{ 1, 2 };
        \\    s.scale(2);
        \\    const p: Point = { .x = 1, .y = 2 };
        \\    const c = Color.red;
        \\    _ = .{ s.area(), Size.unit(), p, c, total };
        \\}
        \\
    ;
    const after =
        \\const Point = struct {
        \\    x: i32,
        \\    y: i32,
        \\};
        \\
        \\const Size = struct {
        \\    w: i32,
        \\    h: i32,
        \\
        \\    pub fn area(self: Self) i32 {
        \\        return self.w * self.h;
        \\    }
        \\
        \\    fn unit() Size {
        \\        return Size{ .w = 1, .h = 1 };
        \\    }
        \\
        \\    fn scale(self: *Self, by: i32) void {
        \\        self.w *= by;
        \\    }
        \\};
        \\
        \\const Color = enum { red, green };
        \\
        \\const Id = i32;
        \\pub const total: Id = 1;
        \\
        \\pub fn main() void {
        \\    var s = Size{ .w = 1, .h = 2 };
        \\    s.scale(2);
        \\    const p: Point = .{ .x = 1, .y = 2 };
        \\    const c = Color.red;
        \\    _ = .{ s.area(), Size.unit(), p, c, total };
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：++i / --i、pass、unless / until、x!、数字的类型后缀、printf 式的打印——一次调用改完" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\
        \\const Point = struct { x: i32, y: i32 };
        \\
        \\fn first(o: ?usize) usize {
        \\    return o! + 1;
        \\}
        \\
        \\fn empty() void {
        \\    pass;
        \\}
        \\
        \\pub fn main() void {
        \\    var y: i32 = 1;
        \\    var p = Point{ .x = 1, .y = 2 };
        \\    ++y;
        \\    --p.x;
        \\    unless (y == 1) { y = 2; }
        \\    until (y > 3) { y += 1; }
        \\    const f: f32 = 1.5f;
        \\    io.println("%d and %s: {}", y, "text", f);
        \\    empty();
        \\    _ = .{ p, first(1) };
        \\}
        \\
    ;
    const after =
        \\import std.io;
        \\
        \\const Point = struct { x: i32, y: i32 };
        \\
        \\fn first(o: ?usize) usize {
        \\    return o.! + 1;
        \\}
        \\
        \\fn empty() void {
        \\}
        \\
        \\pub fn main() void {
        \\    var y: i32 = 1;
        \\    var p = Point{ .x = 1, .y = 2 };
        \\    y += 1;
        \\    p.x -= 1;
        \\    if (!(y == 1)) { y = 2; }
        \\    while (!(y > 3)) { y += 1; }
        \\    const f: f32 = 1.5;
        \\    io.println($"{y} and text: {f}");
        \\    empty();
        \\    _ = .{ p, first(1) };
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：T*、T?、T[]、T[5]、&T / &mut T / &str、const T*、[T; 3]、Fn(..) -> R、Option<T>、Vec<T>、Map<K, V>——一次调用改完" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\const Point = struct { x: i32, y: i32 };
        \\
        \\fn f1(p: Point*, q: void*, r: const Point*) void { _ = .{ p, q, r }; }
        \\fn f2(p: i32[], q: i32[5], r: [i32; 3]) void { _ = .{ p, q, r }; }
        \\fn f3(p: i32?) Option<i32> { return p; }
        \\fn f4(p: &Point, q: &mut Point, r: &str, s: &[i32]) void { _ = .{ p, q, r, s }; }
        \\fn f5(p: Fn(i32) -> i32, mut n: int) i32 { return p(n); }
        \\fn f6(p: Vec<i32>, q: Map<string, int>) void { _ = .{ p, q }; }
        \\
        \\pub fn main() void {
        \\    _ = .{ f1, f2, f3, f4, f5, f6 };
        \\}
        \\
    ;
    const after =
        \\import std.core.collections.{HashMap, List};
        \\
        \\const Point = struct { x: i32, y: i32 };
        \\
        \\fn f1(p: *Point, q: *anyopaque, r: *const Point) void { _ = .{ p, q, r }; }
        \\fn f2(p: []i32, q: [5]i32, r: [3]i32) void { _ = .{ p, q, r }; }
        \\fn f3(p: ?i32) ?i32 { return p; }
        \\fn f4(p: *const Point, q: *Point, r: []const u8, s: []const i32) void { _ = .{ p, q, r, s }; }
        \\fn f5(p: Fn(i32) i32, n: i32) i32 { return p(n); }
        \\fn f6(p: List(i32), q: HashMap([]const u8, i32)) void { _ = .{ p, q }; }
        \\
        \\pub fn main() void {
        \\    _ = .{ f1, f2, f3, f4, f5, f6 };
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：Ok / Some、unwrap / unwrap_or / is_some、x or 默认值、if (可空的值)、if let、反引号模板串、缺的返回类型——一次调用改完" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\
        \\fn parse(s: []const u8) !i32 {
        \\    if (s.len == 0) return error.empty;
        \\    return Ok(1);
        \\}
        \\
        \\fn find(n: i32) ?i32 {
        \\    if (n > 0) return Some(n);
        \\    return null;
        \\}
        \\
        \\fn show(n: i32) {
        \\    io.println(`n = ${n}`);
        \\}
        \\
        \\pub fn main() void {
        \\    const a = parse("1").unwrap();
        \\    const b = parse("").unwrap_or(0);
        \\    const c = find(1).unwrap_or(0) + 1;
        \\    const d = find(1) or 0;
        \\    const v = find(2);
        \\    if (v) {
        \\        show(a + b);
        \\    }
        \\    if (!v) {
        \\        show(c + d);
        \\    }
        \\    if (find(3).is_some()) {
        \\        show(3);
        \\    }
        \\    if let Some(n) = find(4) {
        \\        show(n);
        \\    }
        \\    while (const n = find(0)) {
        \\        show(n);
        \\    }
        \\}
        \\
    ;
    const after =
        \\import std.io;
        \\
        \\fn parse(s: []const u8) !i32 {
        \\    if (s.len == 0) return error.empty;
        \\    return 1;
        \\}
        \\
        \\fn find(n: i32) ?i32 {
        \\    if (n > 0) return n;
        \\    return null;
        \\}
        \\
        \\fn show(n: i32) void {
        \\    io.println($"n = {n}");
        \\}
        \\
        \\pub fn main() void {
        \\    const a = parse("1").!;
        \\    const b = parse("") catch 0;
        \\    const c = (find(1) ?? 0) + 1;
        \\    const d = find(1) ?? 0;
        \\    const v = find(2);
        \\    if (v != null) {
        \\        show(a + b);
        \\    }
        \\    if (v == null) {
        \\        show(c + d);
        \\    }
        \\    if (find(3) != null) {
        \\        show(3);
        \\    }
        \\    if (find(4)) |n| {
        \\        show(n);
        \\    }
        \\    while (find(0)) |n| {
        \\        show(n);
        \\    }
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：this / 直接写的字段名、Color::red、let mut、not(x)——一次调用改完" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\
        \\const Color = enum { red, green };
        \\
        \\const Counter = struct {
        \\    count: i32,
        \\    step: i32,
        \\
        \\    fn next(self: Self) i32 {
        \\        return this.count + step;
        \\    }
        \\};
        \\
        \\fn add(a: i32, b: i32) i32 {
        \\    return a + b;
        \\}
        \\
        \\pub fn main() void {
        \\    const c = Color::red;
        \\    let mut n: i32 = add(1, 2);
        \\    n += 1;
        \\    if (not(c == Color::green)) {
        \\        n += Counter{ .count = 1, .step = 2 }.next();
        \\    }
        \\    io.println($"{n}");
        \\}
        \\
    ;
    const after =
        \\import std.io;
        \\
        \\const Color = enum { red, green };
        \\
        \\const Counter = struct {
        \\    count: i32,
        \\    step: i32,
        \\
        \\    fn next(self: Self) i32 {
        \\        return self.count + self.step;
        \\    }
        \\};
        \\
        \\fn add(a: i32, b: i32) i32 {
        \\    return a + b;
        \\}
        \\
        \\pub fn main() void {
        \\    const c = Color.red;
        \\    var n: i32 = add(1, 2);
        \\    n += 1;
        \\    if (!(c == Color.green)) {
        \\        n += Counter{ .count = 1, .step = 2 }.next();
        \\    }
        \\    io.println($"{n}");
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：函数名当值用（补括号）、sort(&xs) / sum(&xs)、\"{n}\" 没加 $——一次调用改完，补 $ 的名字不再被当成没用到" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\import std.core.mem;
        \\import std.core.collections.{List};
        \\
        \\pub fn main() void {
        \\    var xs = List(i32).init(mem.c_allocator);
        \\    defer xs.deinit();
        \\    xs.push(3);
        \\    var ys = [_]i32{ 3, 1, 2 };
        \\    sort(&ys);
        \\    const total = sum(&ys) + xs.len() as i32;
        \\    io.println("total = {total}");
        \\}
        \\
    ;
    const after =
        \\import std.io;
        \\import std.core.mem;
        \\import std.core.collections.{List};
        \\
        \\pub fn main() void {
        \\    var xs = List(i32).init(mem.c_allocator());
        \\    defer xs.deinit();
        \\    xs.push(3);
        \\    var ys = [_]i32{ 3, 1, 2 };
        \\    ys.sort();
        \\    const total = ys.sum() + xs.len() as i32;
        \\    io.println($"total = {total}");
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：/** … */ 和 /* … */、# 注释、continue outer、async fn、Color(1)、函数末尾的值——一次调用改完" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\
        \\/**
        \\ * Colors by number.
        \\ */
        \\const Color = enum(u8) { red = 1, green };
        \\
        \\# how many steps
        \\fn steps(limit: i32) i32 {
        \\    var n: i32 = 0;
        \\    var i: i32 = 0;
        \\    outer: while (i < limit) {
        \\        i += 1; /* count up */
        \\        for x in [0..3) {
        \\            if (x == 2) continue outer;
        \\            n += 1;
        \\        }
        \\    }
        \\    n
        \\}
        \\
        \\async fn main_color() Color {
        \\    Color(1)
        \\}
        \\
        \\pub fn main() void {
        \\    io.println($"{steps(3)} {main_color() as u8}");
        \\}
        \\
    ;
    const after =
        \\import std.io;
        \\
        \\/// Colors by number.
        \\const Color = enum(u8) { red = 1, green };
        \\
        \\// how many steps
        \\fn steps(limit: i32) i32 {
        \\    var n: i32 = 0;
        \\    var i: i32 = 0;
        \\    outer: while (i < limit) {
        \\        i += 1; // count up
        \\        for x in [0..3) {
        \\            if (x == 2) continue :outer;
        \\            n += 1;
        \\        }
        \\    }
        \\    return n;
        \\}
        \\
        \\fn main_color() Color {
        \\    return 1 as Color;
        \\}
        \\
        \\pub fn main() void {
        \\    io.println($"{steps(3)} {main_color() as u8}");
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：List 上该写在 .items 上的方法、写成文本的一个字符——一次调用改完" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\import std.core.mem;
        \\import std.core.collections.{List};
        \\
        \\pub fn main() void {
        \\    const a = mem.c_allocator();
        \\    var xs = List(i32).init(a);
        \\    defer xs.deinit();
        \\    xs.push(3);
        \\    xs.push(1);
        \\    xs.sort();
        \\    const s: []const u8 = "abc";
        \\    const c: u8 = "c";
        \\    if (xs.contains(3) and s[0] == "a" and s[2] == c) {
        \\        io.println($"{xs.items[0]} {xs.len()}");
        \\    }
        \\}
        \\
    ;
    const after =
        \\import std.io;
        \\import std.core.mem;
        \\import std.core.collections.{List};
        \\
        \\pub fn main() void {
        \\    const a = mem.c_allocator();
        \\    var xs = List(i32).init(a);
        \\    defer xs.deinit();
        \\    xs.push(3);
        \\    xs.push(1);
        \\    xs.items.sort();
        \\    const s: []const u8 = "abc";
        \\    const c: u8 = 'c';
        \\    if (xs.items.contains(3) and s[0] == 'a' and s[2] == c) {
        \\        io.println($"{xs.items[0]} {xs.len()}");
        \\    }
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：照 Zig 写的一整个程序——const Self、a.create / a.free、字段当方法调、错误集、anytype、?? 错误、std.math.maxInt、下标在前的 for、少传多传分配器——一次调用改完" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\import std.core.mem;
        \\import std.core.collections.{HashMap, PriorityQueue};
        \\
        \\const Error = error{ missing, full };
        \\
        \\fn Cache(V: type) type {
        \\    return struct {
        \\        const Self = Cache(V);
        \\        a: mem.Allocator,
        \\        map: HashMap(u32, V) = .{},
        \\
        \\        fn put(self: *Self, k: u32, v: V) Error!void {
        \\            if (self.map.count() == 2) return error.full;
        \\            self.map.put(k, v);
        \\        }
        \\
        \\        fn get(self: *Self, k: u32) Error!V {
        \\            return self.map.get(k) ?? error.missing;
        \\        }
        \\
        \\        fn show(self: *Self, w: anytype) !void {
        \\            for k, v in self.map { try w.print($"{k}={v}\\n"); }
        \\        }
        \\    };
        \\}
        \\
        \\pub fn main() !void {
        \\    const a = mem.c_allocator();
        \\    var c = Cache(u32){ .a };
        \\    defer c.map.deinit();
        \\    try c.put(1, 10);
        \\    try c.show(io.stdout());
        \\    var q = PriorityQueue(u32).init(a, |x, y| => x < y);
        \\    defer q.deinit();
        \\    const p = a.create(u32);
        \\    defer a.destroy(p);
        \\    p.* = std.math.maxInt(u32);
        \\    const xs = try a.alloc(u32, 3);
        \\    defer a.free(xs);
        \\    for i, x in xs { io.println($"{i} {x} {p.*} {try c.get(1)}"); }
        \\}
        \\
    ;
    const after =
        \\import std.io;
        \\import std.core.mem;
        \\import std.core.collections.{HashMap, PriorityQueue};
        \\import std.core.num;
        \\
        \\fn Cache(V: type) type {
        \\    return struct {
        \\        a: mem.Allocator,
        \\        map: HashMap(u32, V) = .{},
        \\
        \\        fn put(self: *Self, k: u32, v: V) !void {
        \\            if (self.map.count == 2) return error.full;
        \\            self.map.put(self.a, k, v);
        \\        }
        \\
        \\        fn get(self: *Self, k: u32) !V {
        \\            return self.map.get(k) ?? return error.missing;
        \\        }
        \\
        \\        fn show(self: *Self, w: $T) !void {
        \\            for k, v in self.map { try w.print($"{k}={v}\\n"); }
        \\        }
        \\    };
        \\}
        \\
        \\pub fn main() !void {
        \\    const a = mem.c_allocator();
        \\    var c = Cache(u32){ .a };
        \\    defer c.map.deinit(c.a);
        \\    try c.put(1, 10);
        \\    try c.show(io.stdout());
        \\    var q = PriorityQueue(u32).init(|x, y| => x.* < y.*);
        \\    defer q.deinit(a);
        \\    const p = mem.create(a, u32);
        \\    defer mem.destroy(a, p);
        \\    p.* = num.max_of(u32);
        \\    const xs = mem.alloc(a, u32, 3);
        \\    defer mem.free(a, xs);
        \\    for i, x in [0..), xs { io.println($"{i} {x} {p.*} {try c.get(1)}"); }
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：接口里的 self、给接口值的地方给了那个东西（&r、r）、运行时的 ++ 写成 fmt.alloc_print——一次调用改完" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const before =
        \\import std.io;
        \\import std.core.mem;
        \\
        \\const Shape = interface {
        \\    fn area(self) f64;
        \\};
        \\
        \\const Rect = struct {
        \\    w: f64,
        \\    h: f64,
        \\
        \\    pub fn area(self: *const Rect) f64 { return self.w * self.h; }
        \\};
        \\
        \\fn hello(a: mem.Allocator, name: []const u8) []const u8 {
        \\    return "hi " ++ name;
        \\}
        \\
        \\pub fn main() void {
        \\    const a = mem.c_allocator();
        \\    const r = Rect{ .w = 2, .h = 3 };
        \\    const all = [_]Shape{ &r, r };
        \\    for s in all { io.println($"{s.area()}"); }
        \\    io.println(hello(a, "you"));
        \\}
        \\
    ;
    const after =
        \\import std.core.fmt;
        \\import std.io;
        \\import std.core.mem;
        \\
        \\const Shape = interface {
        \\    fn area(self: *const Self) f64;
        \\};
        \\
        \\const Rect = struct {
        \\    w: f64,
        \\    h: f64,
        \\
        \\    pub fn area(self: *const Rect) f64 { return self.w * self.h; }
        \\};
        \\
        \\fn hello(a: mem.Allocator, name: []const u8) []const u8 {
        \\    return fmt.alloc_print(a, $"hi {name}");
        \\}
        \\
        \\pub fn main() void {
        \\    const a = mem.c_allocator();
        \\    const r = Rect{ .w = 2, .h = 3 };
        \\    const all = [_]Shape{ &r as Shape, &r as Shape };
        \\    for s in all { io.println($"{s.area()}"); }
        \\    io.println(hello(a, "you"));
        \\}
        \\
    ;
    const dir = try fix_test_dir(al, time.Instant.now().ns);
    defer io.blocking().delete_tree(al, dir) catch {};
    const file = fmt.alloc_print(al, $"{dir}/app.bsl");
    try io.write_file(io.blocking(), file, before);
    try #expect(fix_cmd(a, &.{file}) == 0 and (try io.read_file(io.blocking(), al, file)) == after);
    try #expect(build.build(a, file, .{ .check_only = true, .quiet = true }).ok);
}

test "basalt fix：一句的循环体没加花括号、c.is_digit()、List 的 append、少了 Io、有符号的下标——一次调用改完；json.parse 的选项、parse_int 的进制不写也行" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\import std.core.mem;
        \\import std.core.fmt;
        \\import std.core.json;
        \\import std.core.collections.{List};
        \\
        \\const Item = struct { id: u32, text: []const u8 };
        \\
        \\fn digits(s: []const u8) u32 {
        \\    var n: u32 = 0;
        \\    for c in s if (c.is_digit()) n += 1;
        \\    return n;
        \\}
        \\
        \\pub fn main() !void {
        \\    const a = mem.c_allocator();
        \\    var xs = List(Item).init(a);
        \\    defer xs.deinit();
        \\    const text = io.read_file(a, "items.json") catch return;
        \\    const all = try json.parse([]Item, a, text);
        \\    for x in all xs.append(x);
        \\    const at: i32 = 0;
        \\    io.println($"{digits("a1")} {xs.items[at].id} {try fmt.parse_int(u32, "12")}");
        \\}
        \\
    ;
    const after =
        \\import std.io;
        \\import std.core.mem;
        \\import std.core.fmt;
        \\import std.core.json;
        \\import std.core.collections.{List};
        \\import std.core.text.ascii;
        \\
        \\const Item = struct { id: u32, text: []const u8 };
        \\
        \\fn digits(s: []const u8) u32 {
        \\    var n: u32 = 0;
        \\    for c in s { if (ascii.is_digit(c)) n += 1; }
        \\    return n;
        \\}
        \\
        \\pub fn main() !void {
        \\    const a = mem.c_allocator();
        \\    var xs = List(Item).init(a);
        \\    defer xs.deinit();
        \\    const text = io.read_file(io.blocking(), a, "items.json") catch return;
        \\    const all = try json.parse([]Item, a, text);
        \\    for x in all { xs.push(x); }
        \\    const at: i32 = 0;
        \\    io.println($"{digits("a1")} {xs.items[at as usize].id} {try fmt.parse_int(u32, "12")}");
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：自己包里别的文件夹的名字没 import——只有一处导出它就补上（缺几个并成一条，import 过那个模块的接着用）；两处都有的不猜；改完能过" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const dir = try fix_test_dir(al, time.Instant.now().ns);
    defer io.blocking().delete_tree(al, dir) catch {};
    const fs = io.blocking();
    const put: Fn([]const u8, []const u8) !void = |name, text| => {
        const path = fmt.alloc_print(al, $"{dir}/{name}");
        try fs.make_path(io.path.parent(path));
        try io.write_file(fs, path, text);
    };
    const get: Fn([]const u8) ![]const u8 = |name| => try io.read_file(fs, al, fmt.alloc_print(al, $"{dir}/{name}"));
    try put("package.jsonc", "{ \"name\": \"app\", \"version\": \"0.1.0\" }\n");
    try put("shapes/box.bsl", "pub const Box = struct { w: i32 = 0 };\npub const Ring = struct { r: i32 = 0 };\n");
    try put("tools/deep/use.bsl", "pub fn wide(b: Box, r: Ring, _: Box) i32 {\n    return b.w + r.r;\n}\n"); // 隔着两层：写全名
    try put("tools/near.bsl", "pub fn w(b: Box) i32 {\n    return b.w;\n}\n"); // 上一层底下的：两个点
    try put(
        "tools/whole.bsl", "import ..shapes.box;\n\npub fn w(b: Box, r: box.Ring) i32 {\n    return b.w + r.r;\n}\n"
    );
    try put(
        "tools/some.bsl", "import ..shapes.box.{Ring};\n\npub fn w(b: Box, r: Ring) i32 {\n    return b.w + r.r;\n}\n"
    );
    try put(
        "main.bsl",
        "import .shapes.box;\nimport .tools.{near, some as other, whole};\nimport .tools.deep.use;\n\npub fn main() void {\n    const b: box.Box = .{};\n    _ = use.wide(b, .{}, b) + near.w(b) + whole.w(b, .{}) + other.w(b, .{});\n}\n"
    );
    const main = fmt.alloc_print(al, $"{dir}/main.bsl");
    try #expect(fix_cmd(a, &.{main}) == 0);
    try #expect(build.build(a, main, .{ .check_only = true, .quiet = true }).ok);
    try #expect((try get("main.bsl")).contains("import .tools.near;\nimport .tools.some as other;\nimport .tools.whole;\n")); // tools 没有 index.bsl
    try #expect((try get("tools/deep/use.bsl")).starts_with("import app.shapes.box.{Box, Ring};\n\npub fn wide("));
    try #expect((try get("tools/near.bsl")).starts_with("import ..shapes.box.{Box};\n\npub fn w("));
    try #expect((try get("tools/whole.bsl")).contains("w(b: box.Box, r: box.Ring)"));
    try #expect((try get("tools/some.bsl")).starts_with("import ..shapes.box.{Ring, Box};\n"));

    try put("other.bsl", "pub const Box = struct {};\n");
    try put("tools/near.bsl", "pub fn w(b: Box) i32 {\n    return b.w;\n}\n");
    try put(
        "main.bsl",
        "import .shapes.box;\nimport .other;\nimport .tools.near;\n\npub fn main() void {\n    _ = near.w(.{});\n    _ = box.Box{};\n    _ = other.Box{};\n}\n"
    );
    _ = fix_cmd(a, &.{main});
    try #expect(!(try get("tools/near.bsl")).contains("import"));
}

test "basalt fix：插值里的 if 两支都是单个的字、json.stringify、math.max——x !in …，一次调用改完" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\import std.core.{json, math, mem};
        \\
        \\const Item = struct { id: u32, done: bool };
        \\
        \\pub fn main() !void {
        \\    const a = mem.c_allocator();
        \\    const x = Item{ .id = 3, .done = true };
        \\    io.println($"[{if (x.done) 'x' else ' '}] {math.max(x.id, 7)} {if (x.done) '"' else '\'':>3}");
        \\    if (x.id !in .{ 1, 2 } and x.id!in .{4}) io.println("odd");
        \\    const text = try json.stringify(a, x);
        \\    defer mem.free(a, text);
        \\    io.println(text);
        \\}
        \\
    ;
    const after =
        \\import std.io;
        \\import std.core.{json, mem};
        \\
        \\const Item = struct { id: u32, done: bool };
        \\
        \\pub fn main() !void {
        \\    const a = mem.c_allocator();
        \\    const x = Item{ .id = 3, .done = true };
        \\    io.println($"[{if (x.done) "x" else " "}] {#max(x.id, 7)} {if (x.done) "\"" else "'":>3}");
        \\    if (x.id not in .{ 1, 2 } and x.id not in .{4}) io.println("odd");
        \\    const text = try json.to_text(a, x);
        \\    defer mem.free(a, text);
        \\    io.println(text);
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：切片用 == 比的改成 eql，字符串用 < 比的改成 compare；数组能直接比，不动" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\
        \\fn check(xs: []const u32, a: [3]u32, b: [3]u32, s: []const u8) bool {
        \\    if (xs == &.{ 1, 2 } or xs[1..] != xs) return a == b;
        \\    return a != b and s < "m";
        \\}
        \\
        \\pub fn main() void {
        \\    io.println($"{check(&.{1}, .{ 1, 2, 3 }, .{ 1, 2, 3 }, "a")}");
        \\}
        \\
    ;
    const after =
        \\import std.io;
        \\
        \\fn check(xs: []const u32, a: [3]u32, b: [3]u32, s: []const u8) bool {
        \\    if (xs.eql(&.{ 1, 2 }) or !xs[1..].eql(xs)) return a == b;
        \\    return a != b and s.compare("m") < 0;
        \\}
        \\
        \\pub fn main() void {
        \\    io.println($"{check(&.{1}, .{ 1, 2, 3 }, .{ 1, 2, 3 }, "a")}");
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

test "basalt fix：照 Zig、Rust、Python 的习惯写的一个程序，一次调用改到能编——for (xs, 0..) |x, i|、格式串加元组、[_]T{0} ** n、match、m[k] += 1、m.items()、.iter().map、reduce" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\import std.core.mem;
        \\import std.core.collections.{HashMap, List};
        \\
        \\const Entry = struct { word: []const u8, n: u32, share: f64 = 0 };
        \\
        \\fn Grid(comptime R: usize, comptime C: usize) type {
        \\    return struct {
        \\        cells: [R][C]f64 = [_][C]f64{[_]f64{0} ** C} ** R,
        \\
        \\        pub fn show(self: *const Self) void {
        \\            for (self.cells) |row| {
        \\                for (row, 0..) |x, i| io.print("{s}{d:.1}", .{ if (i == 0) "" else " ", x });
        \\                io.println("", .{});
        \\            }
        \\        }
        \\    };
        \\}
        \\
        \\fn each(xs: []const u32, f: fn(u32) void) void {
        \\    for (0..xs.len) |i| f(xs[i]);
        \\}
        \\
        \\fn kind(n: u32) []const u8 {
        \\    return match n % 3 { 0 => "fizz", _ => "other" };
        \\}
        \\
        \\pub fn main() !void {
        \\    const a = mem.page_allocator;
        \\    var counts: HashMap([]const u8, u32) = .{};
        \\    defer counts.deinit(a);
        \\    for word in "to be or not to be".split(" ").collect(a) {
        \\        counts[word] += 1;
        \\    }
        \\    counts["end"] = 5;
        \\    var all = List(Entry).init(a);
        \\    defer all.deinit();
        \\    for k, v in counts.items() { all.push(.{ .word = k, .n = v }); }
        \\    var total: usize = 0;
        \\    for n in counts.values() { total += n; }
        \\    all.items.sort(|x, y| => x.n > y.n);
        \\    for e, i in all.items[0..1] { io.println("{}: {s} {d:>3} {d:.2}", .{ i, e.word, e.n, 1.5 * total }); }
        \\    var g = Grid(2, 2){};
        \\    g.cells[1][0] = 2.5;
        \\    g.show();
        \\    const xs = [_]u32{ 3, 4 };
        \\    each(xs, |x| => io.print("{s} {x:0>4} {any}\n", .{ kind(x), x, x }));
        \\    const sum = xs.iter().map(|x| => x * 2).reduce(0 as u32, |h, x| => h + x);
        \\    var line: [4]u8 = .{0} ** 4;
        \\    line[0] = 'a';
        \\    io.println($"{sum:#x} {line[0]:c} {if (line[0].is_alphabetic()) "letter" else "?"}");
        \\    for _ in 0..(xs.len - 1) { io.println("end"); }
        \\}
        \\
    ;
    const after =
        \\import std.io;
        \\import std.core.mem;
        \\import std.core.collections.{HashMap, List};
        \\import std.core.seq;
        \\import std.core.text.ascii;
        \\
        \\const Entry = struct { word: []const u8, n: u32, share: f64 = 0 };
        \\
        \\fn Grid(comptime R: usize, comptime C: usize) type {
        \\    return struct {
        \\        cells: [R][C]f64 = #zero([R][C]f64),
        \\
        \\        pub fn show(self: *const Self) void {
        \\            for row in self.cells {
        \\                for x, i in row, [0..) { io.print($"{if (i == 0) "" else " "}{x:.1}"); }
        \\                io.println("");
        \\            }
        \\        }
        \\    };
        \\}
        \\
        \\fn each(xs: []const u32, f: Fn(u32) void) void {
        \\    for i in [0..xs.len) { f(xs[i]); }
        \\}
        \\
        \\fn kind(n: u32) []const u8 {
        \\    return switch (n % 3) { 0 => "fizz", else => "other" };
        \\}
        \\
        \\pub fn main() !void {
        \\    const a = mem.c_allocator();
        \\    var counts: HashMap([]const u8, u32) = .{};
        \\    defer counts.deinit(a);
        \\    for word in "to be or not to be".split(" ").to_slice(a) {
        \\        counts.get_or_put(a, word, 0).* += 1;
        \\    }
        \\    counts.put(a, "end", 5);
        \\    var all = List(Entry).init(a);
        \\    defer all.deinit();
        \\    for k, v in counts { all.push(.{ .word = k, .n = v }); }
        \\    var total: usize = 0;
        \\    for .{ .value = n } in counts { total += n; }
        \\    all.items.sort_by(|x, y| => x.n > y.n);
        \\    for e, i in all.items[0..1], [0..) { io.println($"{i}: {e.word} {e.n:>3} {1.5 * total as f64:.2}"); }
        \\    var g = Grid(2, 2){};
        \\    g.cells[1][0] = 2.5;
        \\    g.show();
        \\    const xs = [_]u32{ 3, 4 };
        \\    each(&xs, |x| => io.print($"{kind(x)} {x:0>4x} {x:?}\n"));
        \\    const sum = seq.items(&xs).map(|x| => x * 2).fold(0 as u32, |h, x| => h + x);
        \\    var line: [4]u8 = #zero([4]u8);
        \\    line[0] = 'a';
        \\    io.println($"0x{sum:x} {line[0]:c} {if (ascii.is_alpha(line[0])) "letter" else "?"}");
        \\    for _ in [0..(xs.len - 1)) { io.println("end"); }
        \\}
        \\
    ;
    try #expect((try run_fix(a, arena.allocator(), before, true)) == after);
}

// 整个的程序：foreign/ 里改之前、改之后各一份（.txt：不当模块读）。改法变了就拿 basalt fix 重新跑一遍、看过再存
const foreign = [_][3][]const u8{
    .{ "csv", #embed_file("foreign/csv.txt"), #embed_file("foreign/csv.fixed.txt") },
    .{ "machine", #embed_file("foreign/machine.txt"), #embed_file("foreign/machine.fixed.txt") },
    .{ "matrix", #embed_file("foreign/matrix.txt"), #embed_file("foreign/matrix.fixed.txt") },
    .{ "account", #embed_file("foreign/account.txt"), #embed_file("foreign/account.fixed.txt") },
    .{ "jobs", #embed_file("foreign/jobs.txt"), #embed_file("foreign/jobs.fixed.txt") },
    .{ "shapes", #embed_file("foreign/shapes.txt"), #embed_file("foreign/shapes.fixed.txt") },
    .{ "cli", #embed_file("foreign/cli.txt"), #embed_file("foreign/cli.fixed.txt") },
    .{ "pq", #embed_file("foreign/pq.txt"), #embed_file("foreign/pq.fixed.txt") },
    .{ "tok", #embed_file("foreign/tok.txt"), #embed_file("foreign/tok.fixed.txt") },
    .{ "list", #embed_file("foreign/list.txt"), #embed_file("foreign/list.fixed.txt") },
    .{ "c", #embed_file("foreign/c.txt"), #embed_file("foreign/c.fixed.txt") },
    .{ "go", #embed_file("foreign/go.txt"), #embed_file("foreign/go.fixed.txt") },
    .{ "bank", #embed_file("foreign/bank.txt"), #embed_file("foreign/bank.fixed.txt") },
    .{ "regex", #embed_file("foreign/regex.txt"), #embed_file("foreign/regex.fixed.txt") },
    .{ "lru", #embed_file("foreign/lru.txt"), #embed_file("foreign/lru.fixed.txt") },
    .{ "stats", #embed_file("foreign/stats.txt"), #embed_file("foreign/stats.fixed.txt") }
};

test "basalt fix：照 Zig、Rust、C、Go 写的十六个程序，一次调用改到能编" {
    const a = testing.allocator();
    for x in foreign {
        var arena = mem.Arena.init(a);
        defer arena.deinit();
        const al = arena.allocator();
        const got = try run_fix(a, al, x[1].replace(al, "\r\n", "\n"), true);
        if (got != x[2].replace(al, "\r\n", "\n")) io.eprintln($"foreign/{x[0]}.txt:\n{got}");
        try #expect(got == x[2].replace(al, "\r\n", "\n"));
    }
}

test "basalt fix：两条改法挨着的（外面整句换成 put、里头 len 后面补括号）不套在一起" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.core.collections.{HashMap, List};
        \\import std.core.mem;
        \\
        \\pub fn count(a: mem.Allocator, needs: *List(u32), left: *HashMap(u32, usize)) void {
        \\    left[1] = needs.len;
        \\}
        \\
    ;
    const got = try run_fix(a, arena.allocator(), before, true);
    try #expect(got.contains("    left.put(a, 1, needs.len());\n"));
}

test "basalt fix：照 Java 写的几句声明，换成这里的写法以后能编" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\import std.core.mem;
        \\import std.core.collections.{List, HashMap};
        \\
        \\pub fn total(a: mem.Allocator) i32 {
        \\    List<Integer> xs = new ArrayList<>();
        \\    xs.push(3);
        \\    final int k = 3;
        \\    int[] ys = {1, 2};
        \\    String s = "x";
        \\    io.println(s);
        \\    return k + ys[0] + xs.items[0];
        \\}
        \\
    ;
    const got = try run_fix(a, arena.allocator(), before, false);
    try #expect(got.contains("    var xs = List(i32).init(a);\n") and got.contains("    const k: i32 = 3;\n"));
    try #expect(got.contains("ys = [_]i32{ 1, 2 };\n") and got.contains("s: []const u8 = \"x\";\n"));
}

test "basalt fix：箭头前面的名字、写在括号外面的 lambda、const 的变量给要写的指针" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.core.collections.{List};
        \\import std.core.seq;
        \\
        \\const Size = union(enum) { px: f32, em: f32, none };
        \\const Counter = struct { n: i32 = 0 };
        \\fn add(c: *Counter) void { c.n += 1; }
        \\
        \\pub fn tall(m: Size) f32 {
        \\    return switch (m) { .px |v| => v, .em |v| => v * 14, else => 0 };
        \\}
        \\
        \\pub fn any_big(xs: *List(i32)) bool {
        \\    const c = Counter{};
        \\    add(&c);
        \\    return seq.items(xs.items).any { it > c.n };
        \\}
        \\
    ;
    const got = try run_fix(a, arena.allocator(), before, false);
    try #expect(got.contains(".px => |v| v, .em => |v| v * 14, else => 0"));
    try #expect(got.contains("    var c = Counter{};\n") and got.contains(".any(|it| => it > c.n);\n"));
}

test "basalt fix：尖括号里的类型参数、接口的方法按值收 self、断言、正好缺一层字段" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.core.mem;
        \\import std.io;
        \\import std.io.process;
        \\
        \\interface Shape {
        \\    fn area(self) f64;
        \\}
        \\
        \\const Circle = struct {
        \\    r: f64,
        \\    pub fn area(self: Circle) f64 { return self.r * self.r * 3; }
        \\};
        \\
        \\pub fn total<T: Shape>(items: []const T) f64 {
        \\    var sum = 0.0;
        \\    for x in items { sum += x.area(); }
        \\    return sum;
        \\}
        \\
        \\pub fn pick<T, K: Copy>(a: T, b: T, key: K) T {
        \\    _ = key;
        \\    return if (a < b) a else b;
        \\}
        \\
        \\pub fn both(c: *const Circle, a: mem.Allocator, argv: []const []const u8) !f64 {
        \\    const out = try process.run(io.blocking(), a, argv);
        \\    _ = out;
        \\    const list = [_]Circle{c.*};
        \\    return (c as Shape).area() + total(&list) + pick(1.0 as f64, 2, 3 as i32);
        \\}
        \\
        \\test "面积" {
        \\    const c = Circle{ .r = 1 };
        \\    assert_eq(c.area(), 3);
        \\    expect(c.area()).toEqual(3);
        \\}
        \\
    ;
    const got = try run_fix(a, arena.allocator(), before, false);
    try #expect(got.contains("pub fn total(items: []const $T) f64 where T: Shape {"));
    try #expect(got.contains("pub fn pick(a: $T, b: T, key: $K) T {"));
    try #expect(got.contains("pub fn area(self: *const Circle) f64"));
    try #expect(got.contains("process.run(io.blocking(), a, .{ .argv = argv })"));
    try #expect(got.contains("    try #expect(c.area() == 3);\n    try #expect(c.area() == 3);\n"));
}

test "basalt fix：登记过的叫法个数对得上就换、只数数的变量是 i32、拼出来要留着的文字、横线、比较写在类型里的优先队列、Zig 的 SIMD" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\import std.core.mem;
        \\import std.core.random;
        \\import std.core.collections.{PriorityQueue, Set, List};
        \\
        \\const Point = struct { x: i32, y: i32 };
        \\const Job = struct { at: u32, p: Point };
        \\
        \\pub fn center(a: mem.Allocator, s: []const u8, width: usize) []const u8 {
        \\    const pad = width - s.len;
        \\    return " ".repeat(pad / 2) + s;
        \\}
        \\
        \\pub fn board(a: mem.Allocator, words: []const u8, width: usize) void {
        \\    io.println($"├{"─" * width}┤");
        \\    var count = 0;
        \\    for ch in words { if (ch in "aeiou") count++; }
        \\    io.println($"{count} vowels, {words.split(" ").len()} words {words.to_upper()}");
        \\    var seen: Set(i32) = .{};
        \\    defer seen.deinit(a);
        \\    seen.add(3);
        \\    if (seen.has(3) and seen.size() == 1) io.println("one");
        \\}
        \\
        \\pub fn soonest(a: mem.Allocator, me: Point) bool {
        \\    var rng = random.Random.init(7);
        \\    var q = PriorityQueue(Job, |x, y| => x.at < y.at).init(a);
        \\    defer q.deinit(a);
        \\    q.push(a, .{ .at = u32.MAX, .p = .{ .x = rng.range(0, 9), .y = 2 } });
        \\    const first = q.pop() ?? return false;
        \\    return first.p == me;
        \\}
        \\
        \\pub fn sum(xs: []const f32) f32 {
        \\    const v: @Vector(8, f32) = xs[0..][0..8].*;
        \\    return @reduce(.Add, v);
        \\}
        \\
    ;
    const got = try run_fix(a, arena.allocator(), before, false);
    for want in [_][]const u8{
        "return fmt.alloc_print(a, $\"{\" \".repeat(a, pad / 2)}{s}\");", "io.println($\"├{\"\":─<{width}}┤\");",
        "var count: i32 = 0;", "{seq.of(words.split(\" \")).count()} words {words.to_upper_ascii(a)}",
        "seen.put(a, 3);", "if (seen.contains(3) and seen.len() == 1)",
        "PriorityQueue(Job).init(|x, y| => x.at < y.at);",
        ".at = num.max_of(u32), .p = .{ .x = rng.range(i32, 0, 9), .y = 2 }",
        "@derive(.eq)\nconst Point = struct", "const v: #Vector(8, f32) = #load(#Vector(8, f32), xs[0..]);",
        "return #reduce_add(v);"
    } { if (!got.contains(want)) { io.println($"missing: {want}\n{got}"); try #expect(false); } }
}

test "basalt fix：照 C++、Rust 写的一个类型和用它的地方——构造、析构、运算符、模板、match 分 Ok / Err" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before =
        \\import std.io;
        \\
        \\const Shape = union(enum) { circle: struct { r: f32 }, rect: struct { w: f32, h: f32 }, unit };
        \\
        \\class Counter {
        \\    int start, count;
        \\    Counter(int s, int c) : start(s), count(c) {}
        \\    void add(int n) { self.count += n; }
        \\    int size() const { return self.count - self.start; }
        \\    Counter operator+(const Counter& o) const { return .{ .start = self.start, .count = self.count + o.count }; }
        \\};
        \\
        \\template <typename T>
        \\class Pair {
        \\    T a;
        \\    T b;
        \\};
        \\
        \\template <typename T>
        \\T larger(T a, T b) {
        \\    return a > b ? a : b;
        \\}
        \\
        \\fn area(s: Shape) f32 {
        \\    match s {
        \\        Shape::Circle { r } => 3 * r * r,
        \\        Shape::Rect { w: wide, h } => wide * h,
        \\        Shape::Unit => 1,
        \\    }
        \\}
        \\
        \\fn half(n: i32) !i32 {
        \\    if (n % 2 != 0) return error.odd;
        \\    return n / 2;
        \\}
        \\
        \\int main() {
        \\    Counter a(1, 5), b(0, 2);
        \\    a.add(3);
        \\    auto c = a + b;
        \\    Pair<int> p = .{ .a = 1, .b = 2 };
        \\    match half(p.b) {
        \\        Ok(n) => io.println($"{n} {larger(p.a, p.b)} {c.size()}"),
        \\        Err(e) => io.println($"{e}"),
        \\    }
        \\    io.println($"{area(.{ .circle = .{ .r = 2 } })}");
        \\    return 0;
        \\}
        \\
    ;
    const got = try run_fix(a, arena.allocator(), before, true);
    try #expect(got.contains("    pub fn init(s: i32, c: i32) Self { return .{ .start = s, .count = c }; }"));
    try #expect(got.contains("fn size(self: *const Self) i32 {")
        and got.contains("pub fn operator+(self: Self, o: Counter) Counter {"));
    try #expect(got.contains("const Pair(T: type) = struct {") and got.contains("fn larger(a: $T, b: T) T {"));
    try #expect(got.contains(".circle => |.{ .r }| 3 * r * r,")
        and got.contains(".rect => |.{ .w = wide, .h }| wide * h,"));
    try #expect(got.contains("    var a = Counter.init(1, 5); var b = Counter.init(0, 2);\n"));
    try #expect(got.contains("if (half(p.b)) |n| io.println("));
}

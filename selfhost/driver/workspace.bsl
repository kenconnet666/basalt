//*
工作区（docs/std.md 第 6 节）：有 basalt.workspace.jsonc 的文件夹，
{ "members": ["std/core", …] }，每个成员是一个包。在它的根上 test / check 每个成员起一个子进程同时跑（用户 2026-12-11：CI 的测试能并行
就并行）：各用各的输出目录（目标文件同名，一起写会互相盖掉）、共用按内容的缓存，CPU 的核数分给它们，输出攒着按成员的先后打；
build 一个个来（成员有 main.bsl 就编它，没有就是测试构建）。
*//

import builtin;
import std.core.mem;
import std.heap;
import std.core.fmt;
import std.io;
import std.io.process;
import std.thread;
import std.core.json;
import std.core.collections.{List, RawList};
import .build;

// dir 是工作区的根时给出成员（相对 dir 的文件夹）；不是工作区是 null；文件写错时报出来、给空的
pub fn members(a: mem.Allocator, dir: []const u8) ?[][]const u8 {
    const file = io.path.join(a, dir, "basalt.workspace.jsonc");
    defer mem.free(a, file);
    const text = io.read_file(io.blocking(), a, file) catch return null;
    defer mem.free(a, text);
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const bad: Fn([]const u8) void = |why| => {
        io.eprintln($"error: {io.path.display(al, file)}: {why}");
    };
    const j = json.parse(json.Value, al, text, .{ .jsonc = true }) catch {
        bad("it isn't valid JSONC");
        return &.{};
    };
    const ms = (if (j == .object) j.get("members") else null);
    if (ms == null) {
        bad("a workspace is { \"members\": [\"path\", …] } with at least one member");
        return &.{};
    }
    if (!(ms == .array) or ms.array.len == 0) {
        bad("a workspace is { \"members\": [\"path\", …] } with at least one member");
        return &.{};
    }
    var out = List([]const u8).init(a);
    for m in ms.array {
        if (!(m == .string)) {
            bad("members are folders (strings)");
            free(a, out.to_owned_slice());
            return &.{};
        }
        const pj = io.path.join(al, io.path.join(al, dir, m.string), "package.jsonc");
        if (!(io.blocking().stat(pj) catch null != null)) {
            bad(fmt.alloc_print(al, $"member '{m.string}' has no package.jsonc"));
            free(a, out.to_owned_slice());
            return &.{};
        }
        out.push(mem.dupe(a, u8, m.string));
    }
    return out.to_owned_slice();
}

pub fn free(a: mem.Allocator, ms: [][]const u8) void {
    for m in ms { mem.free(a, m); }
    mem.free(a, ms);
}

/// 按名字筛测试、一条都没对上时测试程序的退出码（std.diag 的 runner）
pub const no_match: u8 = 5;

// 跑全部成员；args 是命令行里这条命令后面的（去掉工作区的路径、--jobs / --out-dir 换成每个成员的）
pub fn run(
    a: mem.Allocator, what: []const u8, dir: []const u8, ms: [][]const u8, args: []const []const u8, opts: build.Options
) u8 {
    if (ms.len == 0) return 1;
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    if (what == "build") { // 一个个来：有 main.bsl 编它，没有就是测试构建
        var rc: u8 = 0;
        for m in ms {
            io.println($"== {m}");
            const mdir = io.path.join(al, dir, m);
            const main_file = io.path.join(al, mdir, "main.bsl");
            const has_main = io.blocking().stat(main_file) catch null != null;
            var mo = opts;
            mo.tests = !has_main;
            const r = build.build(a, if (has_main) main_file else mdir, mo);
            if (!r.ok) rc = 1;
            build.free_result(a, r);
        }
        return rc;
    }
    const self = (process.exe_path(al) catch null);
    if (self == null) {
        io.eprintln("error: can't find this program's path");
        return 1;
    }
    const per = #max(1, thread.cpu_count() / ms.len);
    var jobs: RawList(Member) = .{};
    defer jobs.deinit(al);
    for m in ms {
        var argv = List([]const u8).init(al);
        argv.append_slice(&.{ self, what, io.path.join(al, dir, m), fmt.alloc_print(al, $"--jobs={per}") });
        // 各用各的输出目录、共用缓存
        const sub = io.path.safe_name(al, m);
        argv.push(fmt.alloc_print(al, $"--out-dir={opts.out_dir}/members/{sub}"));
        argv.push(fmt.alloc_print(al, $"--cache-dir={opts.out_dir}/cache"));
        for x in args {
            if (x == dir or x.starts_with("--jobs=") or x.starts_with("--out-dir=") or x.starts_with("--cache-dir="))
                continue;
            argv.push(x);
        }
        jobs.push(al, .{ .argv = argv.to_owned_slice() });
    }
    var threads = List(?thread.Thread(void)).init(al);
    defer threads.deinit();
    for *j in jobs.items { threads.push(thread.spawn(a, .{ .name = "member" }, Member.go, .{j}) catch null); }
    for *t, k in threads.items, [0..) {
        if (t.*) |*x| x.join() else jobs.items[k].go(); // 起不了线程：在这里跑
    }
    var rc: u8 = 0;
    const missed = jobs.items.all(|j| => j.code == no_match as u32); // 按名字筛：有一个包里对上了就行
    for m, k in ms, [0..) {
        const j = &jobs.items[k];
        if (j.code == no_match as u32) {
            j.out.deinit(heap.gpa());
            j.err.deinit(heap.gpa());
            continue;
        }
        io.println($"== {m}");
        io.print(j.out.items);
        io.eprint(j.err.items);
        if (j.code != 0) {
            rc = 1;
            // 测试程序没打汇总就退出了（被信号杀掉、没接住的崩溃）时上面什么都没有：补一行退出码（POSIX 上 128 以上是 128 + 信号号）
            if (j.code > 128 and builtin.os != .windows)
                io.eprintln($"error: {m}: exit status {j.code} (signal {j.code - 128})")
            else io.eprintln($"error: {m}: exit status {j.code}");
        }
        j.out.deinit(heap.gpa());
        j.err.deinit(heap.gpa());
    }
    if (missed) io.eprintln("error: no test in any of the packages has that in its name");
    return if (missed) no_match else rc;
}

// 一个成员的子进程：输出攒在这里（在工作线程上跑：用线程安全的 gpa）
const Member = struct {
    argv: []const []const u8,
    out: RawList(u8) = .{},
    err: RawList(u8) = .{},
    code: u32 = 0,

    fn go(self: *Member) void {
        const g = heap.gpa();
        var res = process.run(io.blocking(), g, .{ .argv = self.argv }) catch {
            self.err.append_slice(g, "error: running the member failed\n");
            self.code = 1;
            return;
        };
        self.out.append_slice(g, res.stdout);
        self.err.append_slice(g, res.stderr);
        self.code = res.code;
        res.deinit(g);
    }
};

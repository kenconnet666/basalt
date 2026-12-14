//*
测试程序的运行器（docs/build.md 第 3 节）：生成的 main 调这里导出的 bs_test_main；测试构建自动读进来（测试的文件不用 import）。

按名字片段和标签筛选（std.core.test_tags：--tags=ci,!slow）；几个线程同时跑（默认逻辑核数，`--test-threads=n` 改；有调试器挂着时一个个在主线程上跑），
每个测试的输出（io.print、#expect 和 panic 的说明、泄漏的报告）攒着，跑完按测试的先后打出来；serial 标签的等并行的跑完
一个个跑（改全局状态的：环境变量、当前目录、固定的端口）；slow 标签的默认不跑；`--format=json` 时每个测试打
started / ok / failed 事件（编辑器的测试视图读，格式同 Rust 的 libtest）。
在一个线程上跑一个测试、接住 panic、查泄漏、攒输出是运行时做的（basalt_rt.c 的 bs_test_call、bs_capture_*）。
*//

import std.core.mem;
import std.core.io;
import std.core.c;
import std.core.fmt;
import std.core.fmt.json;
import std.core.io.fs;
import std.core.concurrent.thread;
import std.core.concurrent.sync;
import std.core.math.time;
import std.core.io.process;
import std.core.collections.{List};
import std.core.collections.sort;
import std.core.diag.test_tags.{TagFilter, has};

// #expect 失败时打的子表达式的值（power assert，syntax.md 第 11 节）：检查器在失败的那一支里按算的先后调它（泛型：按值的类型展开）
pub fn expect_note(text: []const u8, v: $T) void {
    if (#type_kind(T) == .slice) {
        io.println($"  {text} = \"{v}\"");
    } else {
        io.println($"  {text} = {v}");
    }
}

// ---------------------------------------------------------------- #expect_snapshot（docs/build.md 第 3 节）

var bless = false; // basalt test --bless：快照不对或者还没有时写进去（不算失败）
threadlocal var current_test: []const u8 = ""; // 这个线程上正在跑的测试（快照按它起名）
threadlocal var snapshots_taken: u32 = 0; // 这个测试里第几个 #expect_snapshot

// #expect_snapshot(v)：v 写成文字（{v}）和存着的快照比；快照在测试文件旁边的 __snapshots__/<文件名>/<测试名>-<第几个>.txt。
// 没有、不一样都算失败（打出差在哪），--bless 时写进去；key 是测试文件的绝对路径，shown / line 是报错用的位置
pub fn expect_snapshot(key: []const u8, shown: []const u8, line: u32, v: $T) anyerror!void {
    const a = mem.c_allocator();
    const text = fmt.alloc_print(a, $"{v}").!;
    defer mem.free(a, text);
    snapshots_taken += 1;
    const dir = snapshot_dir(a, key);
    defer mem.free(a, dir);
    const name = safe_name(a, current_test);
    defer mem.free(a, name);
    const path = fmt.alloc_print(a, $"{dir}/{name}-{snapshots_taken}.txt").!;
    defer mem.free(a, path);
    const fsio = io.blocking();
    const old: ?[]u8 = io.read_file(fsio, a, path) catch null;
    defer if (old) |o| mem.free(a, o);
    if (old != null and old.? == text) return;
    if (bless) {
        fsio.make_path(dir) catch {};
        io.write_atomic(fsio, a, path, text) catch |err| {
            io.println($"{shown}:{line}: #expect_snapshot: can't write {path}: {err}");
            return error.expect_failed;
        };
        io.println($"  wrote snapshot {path}");
        return;
    }
    if (old == null) {
        io.println($"{shown}:{line}: #expect_snapshot: there's no snapshot {path} yet (check the value below, then run 'basalt test --bless')");
        print_lines("  + ", text, 0, 20);
        return error.expect_failed;
    }
    io.println($"{shown}:{line}: #expect_snapshot: the value differs from {path} (run 'basalt test --bless' to accept it)");
    print_diff(old.?, text);
    return error.expect_failed;
}

// 测试文件旁边的 __snapshots__/<文件名去掉 .bsl>
fn snapshot_dir(a: mem.Allocator, key: []const u8) []u8 {
    var cut: usize = 0;
    for (key, 0..) |ch, i| {
        if (ch == '/' or ch == '\\') cut = i + 1;
    }
    var stem = key[cut..];
    if (stem.ends_with(".bsl")) stem = stem[0..^4];
    return fmt.alloc_print(a, $"{key[0..cut]}__snapshots__/{stem}").!;
}

// 测试名里文件名放不下的字符换成 _（中文照原样）
fn safe_name(a: mem.Allocator, name: []const u8) []u8 {
    const out = mem.alloc(a, u8, name.len).!;
    for (name, 0..) |ch, i| {
        const bad = ch < 0x20 or ch == '/' or ch == '\\' or ch == ':' or ch == '*' or ch == '?' or ch == '"' or ch == '<' or ch == '>' or ch == '|' or ch == ' ';
        out[i] = if (bad) '_' else ch;
    }
    return out;
}

// 从第一个不一样的行起，各打至多 8 行（- 是存着的、+ 是这次的）
fn print_diff(old: []const u8, new: []const u8) void {
    var first: usize = 0;
    var oi = old.lines();
    var ni = new.lines();
    while (true) {
        const ol = oi.next();
        const nl = ni.next();
        if (ol == null and nl == null) return;
        if (ol == null or nl == null or ol.? != nl.?) break;
        first += 1;
    }
    io.println($"  first difference at line {first + 1}:");
    print_lines("  - ", old, first, 8);
    print_lines("  + ", new, first, 8);
}

fn print_lines(prefix: []const u8, text: []const u8, from: usize, count: usize) void {
    var it = text.lines();
    var i: usize = 0;
    while (it.next()) |l| : (i += 1) {
        if (i < from) continue;
        if (i >= from + count) {
            io.println($"{prefix}…");
            return;
        }
        io.println($"{prefix}{l}");
    }
}

// 生成的测试表的一行（运行时的 BsTest；结构体本来就照 C 的排法；基准表同样，std.core.diag.bench 也用）
pub const Test = struct {
    name: [*:0]const u8,
    run: ?*anyopaque,
    file: [*:0]const u8,
    line: i32,
    each: ?*anyopaque, // 表测试：按组跑
    cases: u32,
    fuzz: ?*anyopaque, // 模糊测试块：语料里的每个文件跑一遍
    corpus: ?[*:0]const u8,
    tags: [*:0]const u8, // 逗号分开的标签（@tag）
};

const panicked_bit: u32 = 1;

extern fn bs_test_init() void;
extern fn bs_test_call(t: *const Test, name: [*:0]const u8, which: usize, data: ?[*]const u8, size: usize, err: *u16) u32;
extern fn bs_debugger_present() bool;
extern fn bs_now_ns() u64;
extern fn bs_capture_begin() void;
extern fn bs_capture_end(len: *usize) ?[*]u8;
extern fn bs_capture_free(p: ?[*]u8) void;
extern fn bs_report_error(e: u16, names: [*]const [*:0]const u8) i32;
extern fn bs_flush_stdout() void;

// 要跑的一个：一个测试、表测试的一组、语料里的一个输入
const Job = struct {
    t: *const Test,
    name: [:0]u8, // 打出来的名字：表测试带 [第几组]、语料带 [文件名]
    which: usize = 0,
    data: []u8 = &.{}, // 语料的内容
    unreadable: []u8 = &.{}, // 语料的文件读不了：这个文件的路径（不跑，算失败）
    serial: bool = false,
    @align(8) started: u64 = 0, // 开始的时刻（纳秒，原子地写；看门狗读；8 字节的原子要 8 对齐，i386 上 u64 只按 4）
    noted: bool = false, // 看门狗说过它跑得久了
    // 跑完填
    done: bool = false,
    ok: bool = false,
    ms: f64 = 0,
    out: Captured = .{}, // 测试自己的输出、#expect 和 panic 的说明、泄漏的报告
    report: Captured = .{}, // 返回的错误（打在 FAIL 那行后面）
};

// 运行时攒下的一段输出
const Captured = struct {
    ptr: ?[*]u8 = null,
    len: usize = 0,

    fn take() Captured {
        var n: usize = 0;
        const p = bs_capture_end(&n);
        return .{ .ptr = p, .len = n };
    }

    fn bytes(self: Captured) []const u8 {
        return if (self.ptr) |p| p[0..self.len] else "";
    }

    fn free(self: *Captured) void {
        bs_capture_free(self.ptr);
        self.* = .{};
    }
};

const Runner = struct {
    jobs: []Job,
    order: []usize, // 打的先后：并行的按测试表的先后，再是 @serial 的
    parallel: usize, // order 的前这么多个并行跑
    next: usize = 0, // 下一个要拿的并行的（原子地加）
    printed: usize = 0, // order 里打到哪了
    mu: sync.Mutex = .{},
    json: bool,
    error_names: [*]const [*:0]const u8,
    passed: u32 = 0,
    failed: u32 = 0,
    timeout_s: u64 = 0, // --timeout=秒数 / BASALT_TEST_TIMEOUT：一个测试跑这么久还没完就整个失败；0 是不限
    stop: bool = false, // 都跑完了：看门狗退出

    // 在这个线程上跑一个
    fn run(self: *Runner, j: *Job) void {
        if (j.unreadable.len > 0) return;
        bs_capture_begin();
        current_test = j.name[0..j.name.len];
        snapshots_taken = 0;
        const t0 = bs_now_ns();
        #atomic_store(&j.started, t0, .release);
        var err: u16 = 0;
        const status = bs_test_call(j.t, j.name.ptr, j.which, if (j.data.len > 0) j.data.ptr else null, j.data.len, &err);
        j.ms = ((bs_now_ns() - t0) as f64) / 1e6;
        j.out = Captured.take();
        j.ok = status == 0 and err == 0;
        // 返回了错误：打错误名和错误返回追踪（追踪是按线程的，要在这个线程上打）；#expect 失败已经打过了
        if (err != 0 and (status & panicked_bit) == 0 and c.span(self.error_names[err]) != "expect_failed") {
            bs_capture_begin();
            _ = bs_report_error(err, self.error_names);
            j.report = Captured.take();
        }
    }

    // 记下跑完了，把前面都跑完了的按先后打出去
    fn finish(self: *Runner, j: *Job) void {
        var g = self.mu.lock();
        defer g.deinit();
        j.done = true;
        while (self.printed < self.order.len and self.jobs[self.order[self.printed]].done) {
            self.print(&self.jobs[self.order[self.printed]]);
            self.printed += 1;
        }
    }

    fn print(self: *Runner, j: *Job) void {
        const w = io.stdout();
        const t = j.t;
        if (self.json) event("started", j.name, t, -1);
        w.write(j.out.bytes()) catch {};
        if (j.unreadable.len > 0) w.print($"can't read {j.unreadable}\n") catch {};
        if (j.ok and j.unreadable.len == 0) {
            self.passed += 1;
            if (self.json) event("ok", j.name, null, j.ms) else w.print($"ok   {j.name}\n") catch {};
        } else {
            self.failed += 1;
            if (self.json) {
                w.write(j.report.bytes()) catch {}; // 返回的错误先打（算这个测试的输出），再报失败
                event("failed", j.name, t, j.ms);
            } else {
                w.print($"FAIL {j.name}  ({c.span(t.file)}:{t.line})\n") catch {};
                w.write(j.report.bytes()) catch {};
            }
        }
        bs_flush_stdout();
        j.out.free();
        j.report.free();
    }

    // 看门狗（2026-12-13 加的：macOS 上 http 的测试卡死，CI 白等了一个多小时、看不出是哪个）：跑了 60 秒还没完的在标准错误打它的名字
    // （一个打一次）；给了超时的，超过的打名字、整个进程失败退出（同 go test -timeout；卡住的测试停不下来，只能整个退）
    fn watch(self: *Runner) void {
        while (!#atomic_load(&self.stop, .acquire)) {
            var naps: u32 = 0; // 每 20 ms 看一下要不要停（测试都跑完时不多等），每 500 ms 扫一遍
            while (naps < 25 and !#atomic_load(&self.stop, .acquire)) : (naps += 1) thread.sleep(time.Duration.from_ms(20));
            if (naps < 25) return;
            const now = bs_now_ns();
            var g = self.mu.lock();
            defer g.deinit();
            for (self.jobs) |*j| {
                const s = #atomic_load(&j.started, .acquire);
                if (s == 0 or j.done or now < s) continue;
                const secs = (now - s) / 1000000000;
                if (secs >= 60 and !j.noted) {
                    j.noted = true;
                    io.eprintln($"note: test '{j.name}' has been running for {secs} s");
                }
                if (self.timeout_s != 0 and secs >= self.timeout_s) {
                    io.eprintln($"error: test '{j.name}' is still running after {secs} s (--timeout / BASALT_TEST_TIMEOUT): stopping");
                    bs_flush_stdout();
                    process.exit(1);
                }
            }
        }
    }

    // 线程池里的一个：一个个拿并行的跑，拿完了就走
    fn work(self: *Runner) void {
        while (true) {
            const k = #atomic_rmw(&self.next, .add, 1, .seq_cst);
            if (k >= self.parallel) return;
            const j = &self.jobs[self.order[k]];
            self.run(j);
            self.finish(j);
        }
    }
};

// 一个测试事件；t 不空时带位置，ms 不小于 0 时带用时
fn event(kind: []const u8, name: []const u8, t: ?*const Test, ms: f64) void {
    const w = io.stdout();
    w.print($"{{\"type\":\"test\",\"event\":\"{kind}\",\"name\":") catch {};
    json.write_string(w, name) catch {};
    if (t) |tt| {
        w.write(",\"file\":") catch {};
        json.write_string(w, c.span(tt.file)) catch {};
        w.print($",\"line\":{tt.line}") catch {};
    }
    if (ms >= 0) w.print($",\"ms\":{ms:.3}") catch {};
    w.write("}\n") catch {};
}

// 名字里含任一个片段才跑（没有片段时全跑）
pub fn selected(name: []const u8, filters: []const []const u8) bool {
    if (filters.len == 0) return true;
    for (filters) |f| {
        if (name.index_of(f) != null) return true;
    }
    return false;
}

// 带结尾 0 的名字（运行时的崩溃处理打它）
fn name0(a: mem.Allocator, s: []const u8) [:0]u8 {
    const buf = mem.alloc(a, u8, s.len + 1).!;
    mem.copy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len] as [:0]u8;
}

fn by_name(x: *const fs.DirEntry, y: *const fs.DirEntry) bool {
    return mem.less(x.name, y.name);
}

// 模糊测试块在 basalt test 里：语料文件夹里的每个文件（不进子文件夹、不要 . 开头的，按名字排）跑一遍；还没有语料时拿空的输入跑一遍
fn add_corpus(a: mem.Allocator, jobs: *List(Job), t: *const Test, name: []const u8, filters: []const []const u8, serial: bool) void {
    const dir = if (t.corpus) |p| c.span(p) else "";
    const entries = fs.read_dir_path(a, dir) catch &.{};
    defer {
        for (entries) |e| mem.free(a, e.name);
        mem.free(a, entries);
    }
    sort.sort_by(a, entries, by_name).!;
    var any = false;
    for (entries) |e| {
        if (e.is_dir or e.name.len == 0 or e.name[0] == '.') continue;
        any = true;
        var buf: [512]u8 = undefined;
        const full = fmt.buf_print(&buf, $"{name}[{e.name}]") catch name;
        if (!selected(full, filters)) continue;
        const path = fmt.alloc_print(a, $"{dir}/{e.name}").!;
        var j = Job{ .t, .name = name0(a, full), .serial };
        if (fs.read_file(fs.blocking(), a, path)) |data| {
            j.data = data;
            mem.free(a, path);
        } else |_| {
            j.unreadable = path;
        }
        jobs.push(a, j).!;
    }
    if (!any and selected(name, filters)) jobs.push(a, .{ .t, .name = name0(a, name), .serial }).!;
}

// 生成的 main 调的：tests 是测试表，error_names 是按编号排的错误名
export fn bs_test_main(tests: [*]const Test, count: u32, argc: i32, argv: [*]const [*:0]const u8, error_names: [*]const [*:0]const u8) i32 {
    bs_test_init();
    const a = mem.c_allocator();
    var as_json = false;
    var by_tag = TagFilter{};
    defer by_tag.deinit(a);
    var threads: usize = 0;
    var timeout_s: u64 = 0;
    if (process.env_var(a, "BASALT_TEST_TIMEOUT") catch null) |v| {
        timeout_s = fmt.parse_int(u64, v, 10) catch 0;
        mem.free(a, v);
    }
    var filters: List([]const u8) = .{};
    defer filters.deinit(a);
    for (1 .. argc as usize) |i| { // 选项以 -- 开头，别的是名字片段
        const arg = c.span(argv[i]);
        if (arg == "--format=json") {
            as_json = true;
        } else if (by_tag.arg(a, arg)) { // --tags=…、--slow
        } else if (arg == "--bless") {
            bless = true;
        } else if (arg.starts_with("--test-threads=")) {
            threads = fmt.parse_int(usize, arg["--test-threads=".len..], 10) catch 0;
        } else if (arg.starts_with("--timeout=")) {
            timeout_s = fmt.parse_int(u64, arg["--timeout=".len..], 10) catch 0;
        } else if (!arg.starts_with("--")) {
            filters.push(a, arg).!;
        }
    }
    var jobs: List(Job) = .{};
    defer {
        for (jobs.items) |j| {
            mem.free(a, j.name.ptr[0 .. j.name.len + 1]); // 带结尾的 0 分配的
            mem.free(a, j.data);
            mem.free(a, j.unreadable);
        }
        jobs.deinit(a);
    }
    var skipped: u32 = 0;
    for (0..count) |i| {
        const t = &tests[i];
        const name = c.span(t.name);
        if (!by_tag.selects(c.span(t.tags))) {
            if (selected(name, filters.items)) skipped += 1;
            continue;
        }
        const serial = has(c.span(t.tags), "serial");
        if (t.fuzz != null) {
            add_corpus(a, &jobs, t, name, filters.items, serial);
            continue;
        }
        const runs: usize = if (t.each != null) t.cases else 1;
        for (0..runs) |k| {
            var buf: [512]u8 = undefined;
            const full = if (t.each != null) fmt.buf_print(&buf, $"{name}[{k}]") catch name else name;
            if (!selected(full, filters.items)) continue;
            jobs.push(a, .{ .t, .name = name0(a, full), .which = k, .serial }).!;
        }
    }
    // 先后：并行的按测试表的先后，再是 @serial 的
    const order = mem.alloc(a, usize, jobs.items.len).!;
    defer mem.free(a, order);
    var n: usize = 0;
    for (jobs.items, 0..) |j, i| {
        if (!j.serial) {
            order[n] = i;
            n += 1;
        }
    }
    const parallel = n;
    for (jobs.items, 0..) |j, i| {
        if (j.serial) {
            order[n] = i;
            n += 1;
        }
    }
    var r = Runner{ .jobs = jobs.items, .order, .parallel, .json = as_json, .error_names, .timeout_s };
    const debugging = bs_debugger_present();
    if (debugging) threads = 1; // 调试器挂着：断点、单步都在主线程上
    var dog: ?thread.Thread(void) = if (debugging) null else (thread.spawn(a, .{ .name = "test watchdog" }, Runner.watch, .{&r}) catch null); // 停在断点上不算卡住
    if (threads == 0) threads = thread.cpu_count();
    var pool: List(thread.Thread(void)) = .{};
    defer pool.deinit(a);
    const want = #min(threads, parallel);
    var spawned: usize = 1; // 主线程也跑
    while (spawned < want) : (spawned += 1) {
        const th = thread.spawn(a, .{ .name = "test" }, Runner.work, .{&r}) catch break;
        pool.push(a, th).!;
    }
    r.work();
    for (pool.items) |*th| th.join();
    for (order[parallel..]) |k| { // @serial 的：并行的都跑完了，一个个在主线程上跑
        r.run(&r.jobs[k]);
        r.finish(&r.jobs[k]);
    }
    #atomic_store(&r.stop, true, .release);
    if (dog) |*d| d.join();
    const w = io.stdout();
    if (as_json) {
        w.print($"{{\"type\":\"suite\",\"event\":\"finished\",\"passed\":{r.passed},\"failed\":{r.failed},\"skipped\":{skipped}}}\n") catch {};
    } else if (skipped > 0) {
        w.print($"{r.passed} passed, {r.failed} failed, {skipped} skipped ({by_tag.hint()})\n") catch {};
    } else {
        w.print($"{r.passed} passed, {r.failed} failed\n") catch {};
    }
    bs_flush_stdout();
    return if (r.failed > 0) 1 else 0;
}

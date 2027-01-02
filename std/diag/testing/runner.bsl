//*
测试程序的运行器（docs/build.md 第 3 节）：生成的 main 调这里导出的 bs_test_main；测试构建自动读进来（测试的文件不用 import）。

按名字片段和标签筛选（std.core.test_tags：--tags=ci,!slow）；几个线程同时跑（默认逻辑核数，`--test-threads=n` 改；有调试器挂着时一个个在主线程上跑），
每个测试的输出（io.print、#expect 和 panic 的说明、泄漏的报告）攒着，跑完按测试的先后打出来；serial 标签的等并行的跑完
一个个跑（改全局状态的：环境变量、当前目录、固定的端口）；slow 标签的默认不跑；`--format=json` 时每个测试打
started / ok / failed 事件（编辑器的测试视图读，格式同 Rust 的 libtest）。
每个测试独立捕获输出、核对分配记录。bs_test_invoke 负责接住 panic，正常返回和异常返回共用清理路径。
*//

import std.core.mem;
import std.core.text.diff;
import std.io;
import std.core.c;
import std.core.fmt;
import std.core.json;
import std.io.fs;
import std.thread;
import std.thread.sync;
import std.core.time;
import std.io.process;
import std.core.collections.{List, RawList, HashMap};
import std.core.sort;
import std.diag.testing.test_tags.{TagFilter, has};
import .test_case.{Test, selected, Options};
import .test_case.exact_names;
import ..runtime;
import ..runtime.test_alloc;
import std.core.co.{Stack};
import std.core.context;
import std.core.text.{first_invalid};

// #expect($"{m}" == "e2e4") 的插值先排成字（检查器调它）：每个线程留着最近八段，够一条断言用
threadlocal var said: [8][]u8 = #splat([8][]u8, &.{});
threadlocal var said_next: usize = 0;

pub fn expect_text(s: fmt.Interp) []const u8 {
    const at = &said[said_next % said.len];
    said_next += 1;
    mem.free(mem.c_allocator(), at.*);
    at.* = fmt.alloc_print(mem.c_allocator(), s);
    return at.*;
}

// #expect 失败时打的值（power assert，syntax.md 第 11 节）：比较的两边、里面的子表达式。检查器在失败的那一支里、标题打完以后
// 按算的先后调它（泛型：按值的类型展开）
pub fn expect_note(text: []const u8, v: $T) void {
    if (T == []const u8 or T == []u8) {
        if (text_like(v)) {
            io.println($"  {text} = {v:?}"); // 转义过的：反斜杠加 n 和真的换行看得出差别
            return;
        }
        // 不是文本的字节（图、压缩过的数据），或者太长：只打开头几个和一共多少
        io.print($"  {text} = {v.len} bytes:");
        for b in v[0..#min(v.len, 16)] { io.print($" {b:02x}"); }
        io.println(if (v.len > 16) " …" else "");
    } else if (#type_kind(T) == .slice) {
        if (v.len <= 64) io.println($"  {text} = {v:?}") else io.println($"  {text} = {v.len} items: {v[0..16]:?} …");
    } else if (#type_kind(T) == .array) {
        expect_note(text, v[0..]);
    } else if (#type_kind(T) == .optional) {
        if (v) |x| expect_note(text, x) else io.println($"  {text} = null");
    } else {
        io.println($"  {text} = {v:?}");
    }
}

// 看着像文本、也不太长：没有控制字符（换行、制表除外），UTF-8 是对的
fn text_like(v: []const u8) bool {
    if (v.len > 2000) return false;
    for x in v { if (x < 32 and !(x in .{ '\n', '\r', '\t', 27 })) return false; }
    return first_invalid(v) == null;
}

// ---------------------------------------------------------------- #expect_snapshot（docs/build.md 第 3 节）

var bless = false; // basalt test --bless：快照不对或者还没有时写进去（不算失败）
threadlocal var current_test: []const u8 = ""; // 这个线程上正在跑的测试（快照按它起名）
threadlocal var snapshots_taken: u32 = 0; // 这个测试里第几个 #expect_snapshot

// #expect_snapshot(v)：v 写成文字（{v}）和存着的快照比；快照在测试文件旁边的 __snapshots__/<文件名>/<测试名>-<第几个>.txt。
// 没有、不一样都算失败（打出差在哪），--bless 时写进去；key 是测试文件的绝对路径，shown / line 是报错用的位置
pub fn expect_snapshot(key: []const u8, shown: []const u8, line: u32, v: $T) !void {
    const a = mem.c_allocator();
    const text = fmt.alloc_print(a, $"{v}");
    defer mem.free(a, text);
    snapshots_taken += 1;
    const dir = snapshot_dir(a, key);
    defer mem.free(a, dir);
    const name = io.path.safe_name(a, current_test);
    defer mem.free(a, name);
    const path = fmt.alloc_print(a, $"{dir}/{name}-{snapshots_taken}.txt");
    defer mem.free(a, path);
    const fsio = io.blocking();
    const old: ?[]u8 = io.read_file(fsio, a, path) catch null;
    defer { if (old != null) mem.free(a, old); }
    if (old != null and old.! == text) return;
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
    print_diff(old.!, text);
    return error.expect_failed;
}

// 测试文件旁边的 __snapshots__/<文件名去掉 .bsl>
fn snapshot_dir(a: mem.Allocator, key: []const u8) []u8 {
    var cut: usize = 0;
    for ch, i in key, [0..) {
        if (ch == '/' or ch == '\\') cut = i + 1;
    }
    var stem = key[cut..];
    if (stem.ends_with(".bsl")) stem = stem[0..^4];
    return fmt.alloc_print(a, $"{key[0..cut]}__snapshots__/{stem}");
}

// 存着的（-）和这次的（+）按行的差异（统一格式，前后带 2 行；超过 40 行的只打前面的）
fn print_diff(old: []const u8, new: []const u8) void {
    const a = mem.c_allocator();
    const d = diff.unified(a, old, new, 2) catch return;
    print_lines("  ", d, 0, 40);
    mem.free(a, d);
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

const panicked_bit: u32 = 1;

extern fn bs_test_init() void;
extern fn bs_trace_reset() void;
extern fn bs_co_after_panic() void;
extern fn bs_stack_alloc(out: *Stack, size: usize, top: usize) bool;
extern fn bs_stack_free(s: *const Stack) void;

// ---------------------------------------------------------------- 接住 panic：测试跑在自己的栈上
// panic（bs_panic）时调 bs_test_abort 切回 bs_test_invoke 的栈：这个测试算失败、别的照跑。不用 setjmp / longjmp
// （panic 可能在有栈协程的栈上：只是换回这一个栈；Windows 上 TEB 里的栈范围跟着切换的帧一起换回来），也就不要各架构一份的汇编。
// 不算有栈协程：std.core.co 的“当前协程”照旧是空的（测试里 co.in_coroutine() 还是 false）。自己定的（2026-12-17）

const test_stack: usize = 8 << 20; // 同主线程的栈：按需提交、用多少占多少
const first_frame: usize = 4096; // 第一次切进去的帧和交接的一块先提交

const Run = struct {
    t: *const Test,
    which: usize,
    data: ?[*]const u8,
    size: usize,
    err: u16 = 0,
    sp: ?*anyopaque = null, // 测试的栈顶
    back: ?*anyopaque = null, // bs_test_invoke 那边的栈顶
    panicked: bool = false,
};

threadlocal var running: ?*Run = null;
threadlocal var running_name: ?[*:0]const u8 = null; // 这个线程上正在跑的测试（崩溃报告打出来）

const Plain = *fn () u16;
const Each = *fn (usize) u16;
const Fuzz = *fn (?[*]const u8, usize) u16;

fn call(r: *Run) u16 {
    const t = r.t;
    if (t.fuzz) |f| return (f as Fuzz)(r.data, r.size);
    if (t.each) |f| return (f as Each)(r.which);
    return (t.run.! as Plain)();
}

// 测试的栈上的第一帧：跑完切回去，不再回来
fn body(p: ?*anyopaque) void {
    const r = p.! as *Run;
    r.err = call(r);
    context.context_switch(&r.sp, r.back.!);
    unreachable;
}

// 跑一个测试；panic 了返回 true（错误码写进 err）
export fn bs_test_invoke(
    t: *const Test, name: [*:0]const u8, which: usize, data: ?[*]const u8, size: usize, err: *u16
) bool {
    bs_trace_reset();
    var r = Run{ .t, .which, .data, .size };
    running_name = name;
    defer running_name = null;
    var stack: Stack = undefined;
    if (!bs_stack_alloc(&stack, test_stack, first_frame)) { // 要不到栈：就在这里跑（panic 不接）
        err.* = call(&r);
        return false;
    }
    r.sp = context.context_make(&stack, stack.lo + stack.size, body, &r);
    running = &r;
    context.context_switch(&r.back, r.sp.!);
    running = null;
    if (context.context_limit(r.sp)) |limit| stack.limit = limit; // Windows：用到哪提交到哪
    // panic 了的跳过了清理：它起的线程可能还在跑、用着这个栈上的东西，栈就留着（同它没还的内存块，test_alloc.bsl）。
    // 收走的话那些线程踩空、整个进程跟着崩，别的测试的结果也没了（2026-12-26 界面库的 IDE 测试撞上）。模糊测试一个输入一次，照收
    if (!r.panicked or data != null) bs_stack_free(&stack);
    if (r.panicked) bs_co_after_panic(); // 那个协程没跑完（跳过了清理）：当前协程清掉
    err.* = r.err;
    return r.panicked;
}

// panic 时调（登记成 runtime.test_abort）：这个线程正在跑测试就切回 bs_test_invoke（不返回），不然返回
fn test_abort() void {
    const r = running ?? return;
    running = null;
    r.panicked = true;
    var dead: ?*anyopaque = null; // panic 的那个栈不再回来
    context.context_switch(&dead, r.back.!);
}

var active: ?*Runner = null; // 正在跑的运行器：崩在别的线程上时列出跑着的几个
var running_list: [512]u8 = #zero([512]u8);

// 这个线程上正在跑的测试的名字（崩溃处理打出来）。崩的是测试起的线程、后台的线程：说不准是谁起的，跑着的几个都列出来
fn test_name() ?[*:0]const u8 {
    if (running_name) |name| return name;
    const r = active ?? return null;
    var n: usize = 0;
    for *j in r.jobs { // 正在出事，不拿锁：名字从头到尾都在，读到刚跑完的只是多列一个
        if (#atomic_load(&j.started, .acquire) == 0 or j.done) continue;
        const sep = if (n == 0) "" else "\" or \"";
        if (n + sep.len + j.name.len >= running_list.len) break;
        mem.copy(running_list[n..][0..sep.len], sep);
        n += sep.len;
        mem.copy(running_list[n..][0..j.name.len], j.name);
        n += j.name.len;
    }
    if (n == 0) return null;
    running_list[n] = 0;
    return &running_list as [*:0]const u8;
}

// 保留 BsTest 的 ABI 和两个状态位。异常跨过了测试体的清理，回收剩余块但不再报泄漏。
export fn bs_test_call(
    t: *const Test, name: [*:0]const u8, which: usize, data: ?[*]const u8, size: usize, err: *u16
) u32 {
    test_alloc.begin();
    const panicked = bs_test_invoke(t, name, which, data, size, err);
    const leaked = test_alloc.finish_test(panicked);
    return (if (panicked) panicked_bit else 0) | (if (leaked) 2 else 0);
}
extern fn bs_debugger_present() bool;
extern fn bs_capture_begin() void;
extern fn bs_capture_end(len: *usize) ?[*]u8;
extern fn bs_capture_free(p: ?[*]u8) void;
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
    skipped: bool = false, // 自己说跳过的：return error.skip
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

// 结果要不要颜色：basalt 命令写明了的（BASALT_COLOR，--color 来的）照它，不然看标准输出
fn colors_on() bool {
    const a = mem.c_allocator();
    if (process.env_var(a, "BASALT_COLOR") catch null) |v| {
        defer mem.free(a, v);
        if (v == "always" or v == "never") return v == "always";
    }
    return io.use_colors(.stdout);
}

const Runner = struct {
    jobs: []Job,
    order: []usize, // 打的先后：并行的按测试表的先后，再是 @serial 的
    run_order: []const usize = &.{}, // 并行的那些按什么先后跑（上次慢的先：LPT，免得慢的排到最后拖着收尾）；打的照旧按 order
    parallel: usize, // order 的前这么多个并行跑
    next: usize = 0, // 下一个要拿的并行的（原子地加）
    printed: usize = 0, // order 里打到哪了
    mu: sync.Mutex = .{},
    json: bool,
    colors: bool, // 结果写颜色
    error_names: [*]const [*:0]const u8,
    passed: u32 = 0,
    failed: u32 = 0,
    skipped: u32 = 0,
    timeout_s: u64 = 0, // --timeout=秒数 / BASALT_TEST_TIMEOUT：一个测试跑这么久还没完就整个失败；0 是不限
    stop: bool = false, // 都跑完了：看门狗退出

    // 在这个线程上跑一个
    fn run(self: *Runner, j: *Job) void {
        if (j.unreadable.len > 0) return;
        bs_capture_begin();
        current_test = j.name[0..j.name.len];
        snapshots_taken = 0;
        // 运行器和看门狗共用真实时钟，测试内的 SimIo 可能临时接管 Instant.now()。
        const t0 = time.monotonic_ns();
        #atomic_store(&j.started, t0, .release);
        var err: u16 = 0;
        const status = bs_test_call(
            j.t, j.name.ptr, j.which, if (j.data.len > 0) j.data.ptr else null, j.data.len, &err
        );
        j.ms = ((time.monotonic_ns() - t0) as f64) / 1e6;
        j.out = Captured.take();
        const why = if (err != 0 and status & panicked_bit == 0) c.span(self.error_names[err]) else "";
        j.skipped = status == 0 and why == "skip"; // 这台机器跑不了它（没有显示器、没装那个字体），不算没过
        j.ok = status == 0 and err == 0;
        // 返回了错误：打错误名和错误返回追踪（追踪是按线程的，要在这个线程上打）；#expect 失败已经打过了
        if (why.len != 0 and why != "expect_failed" and !j.skipped) {
            bs_capture_begin();
            _ = runtime.report_error(err, self.error_names);
            j.report = Captured.take();
        }
    }

    // 记下跑完了，把前面都跑完了的按先后打出去
    fn finish(self: *Runner, j: *Job) void {
        var g = self.mu.lock();
        j.done = true;
        while (self.printed < self.order.len and self.jobs[self.order[self.printed]].done) {
            self.print(&self.jobs[self.order[self.printed]]);
            self.printed += 1;
        }
        g.deinit();
    }

    fn print(self: *Runner, j: *Job) void {
        const w = io.stdout();
        const t = j.t;
        if (self.json) event("started", j.name, t, -1);
        w.write(j.out.bytes()) catch {};
        if (j.unreadable.len > 0) w.print($"can't read {j.unreadable}\n") catch {};
        if (j.ok and j.unreadable.len == 0) {
            self.passed += 1;
            if (self.json) event("ok", j.name, null, j.ms)
            else io.println($"{if (self.colors) "\x1b[32mok\x1b[m" else "ok"}   {j.name}");
        } else if (j.skipped) {
            self.skipped += 1;
            if (self.json) event("ignored", j.name, t, j.ms)
            else io.println($"{if (self.colors) "\x1b[33mskip\x1b[m" else "skip"} {j.name}");
        } else {
            self.failed += 1;
            if (self.json) {
                w.write(j.report.bytes()) catch {}; // 返回的错误先打（算这个测试的输出），再报失败
                event("failed", j.name, t, j.ms);
            } else {
                w.print($"{if (self.colors) "\x1b[1;31mFAIL\x1b[m" else "FAIL"} {j.name}  ({c.span(t.file)}:{t.line})\n")
                    catch {};
                w.write(j.report.bytes()) catch {};
            }
        }
        bs_flush_stdout();
        j.out.free();
        j.report.free();
    }

    // 看门狗（2026-12-13 加的：macOS 上 http 的测试卡死，CI 白等了一个多小时、看不出是哪个）：跑了 20 秒还没完的在标准错误打它的名字
    // 和抓栈的命令（一个打一次；卡住的看一眼栈多半就明白了）；给了超时的，超过的打名字、整个进程失败退出（同 go test -timeout；卡住的测试停不下来，只能整个退）。
    // 退出用 exit_now：卡住的常常是别的线程拿着堆锁不放，exit 的收尾也会等它（2026-12-17 std.diag 测试卡住时看门狗打了名字却退不掉）
    fn watch(self: *Runner) void {
        while (!#atomic_load(&self.stop, .acquire)) {
            var naps: u32 = 0; // 每 20 ms 看一下要不要停（测试都跑完时不多等），每 500 ms 扫一遍
            while (naps < 25 and !#atomic_load(&self.stop, .acquire)) : (naps += 1)
                thread.sleep(time.Duration.from_ms(20));
            if (naps < 25) return;
            const now = time.monotonic_ns();
            var g = self.mu.lock();
            for *j in self.jobs {
                const s = #atomic_load(&j.started, .acquire);
                if (s == 0 or j.done or now < s) continue;
                const secs = (now - s) / 1000000000;
                if (secs >= 20 and !j.noted) {
                    j.noted = true;
                    io.eprintln($"note: test '{j.name}' has been running for {secs} s; where it is now: basalt stacks {process.id()}");
                }
                if (self.timeout_s != 0 and secs >= self.timeout_s) {
                    io.eprintln($"error: test '{j.name}' is still running after {secs} s (--timeout / BASALT_TEST_TIMEOUT): stopping");
                    bs_flush_stdout();
                    process.exit_now(1);
                }
            }
            g.deinit();
        }
    }

    // 线程池里的一个：一个个拿并行的跑（按 run_order：上次慢的先），拿完了就走
    fn work(self: *Runner) void {
        while (true) {
            const k = #atomic_rmw(&self.next, .add, 1, .seq_cst);
            if (k >= self.parallel) return;
            const j = &self.jobs[self.run_order[k]];
            self.run(j);
            self.finish(j);
        }
    }
};

// 上次各测试的用时：一行“毫秒<TAB>名字”；没有、读不了的是空的
fn load_times(a: mem.Allocator, path: []const u8) HashMap([]const u8, u64) {
    var out: HashMap([]const u8, u64) = .{};
    if (path.len == 0) return out;
    const text = fs.read_file(fs.blocking(), a, path) catch return out;
    var lines = text.split("\n");
    while (lines.next()) |line| {
        const tab = line.index_of("\t") ?? continue;
        const ms = fmt.parse_int(u64, line[0..tab], 10) catch continue;
        out.put(a, line[tab + 1 ..], ms); // 名字指着 text：text 跟着表一起放（free_times）
    }
    return out;
}

const Timed = struct { job: usize, ms: u64 };

// 并行的那些按上次的用时从长到短排（没记过的当最长的、排最前，同 test-cases）；@serial 的照旧在最后。返回新分配的先后
fn longest_first(
    a: mem.Allocator, jobs: []const Job, order: []const usize, parallel: usize, times_path: []const u8
) []usize {
    const out = mem.dupe(a, usize, order);
    if (times_path.len == 0 or parallel < 2) return out;
    var times = load_times(a, times_path);
    defer times.deinit(a);
    const xs = mem.alloc(a, Timed, parallel);
    defer mem.free(a, xs);
    for k, i in order[0..parallel], [0..) {
        xs[i] = .{ .job = k, .ms = times.get(jobs[k].name) ?? 0xffffffffffffffff };
    }
    xs.sort_stable(a, |x, y| => x.ms > y.ms);
    for x, i in xs, [0..) { out[i] = x.job; }
    return out;
}

// 这次的用时写回去（整个文件换掉：只留这次跑了的）
fn save_times(a: mem.Allocator, path: []const u8, jobs: []const Job) void {
    var text: RawList(u8) = .{};
    defer text.deinit(a);
    for j in jobs {
        if (!j.done) continue;
        var buf: [32]u8 = undefined;
        text.append_slice(a, fmt.buf_print(&buf, $"{#max(j.ms, 0) as u64}\t") catch continue);
        text.append_slice(a, j.name);
        text.push(a, '\n');
    }
    fs.write_atomic(fs.blocking(), a, path, text.items) catch {};
}

// 一个测试事件；t 不空时带位置，ms 不小于 0 时带用时
fn event(kind: []const u8, name: []const u8, t: ?*const Test, ms: f64) void {
    const w = io.stdout();
    w.print($"{{\"type\":\"test\",\"event\":\"{kind}\",\"name\":") catch {};
    json.write_string(w, name) catch {};
    if (t != null) {
        w.write(",\"file\":") catch {};
        json.write_string(w, c.span(t.file)) catch {};
        w.print($",\"line\":{t.line}") catch {};
    }
    if (ms >= 0) w.print($",\"ms\":{ms:.3}") catch {};
    w.write("}\n") catch {};
}

fn by_name(x: *const fs.DirEntry, y: *const fs.DirEntry) bool {
    return mem.less(x.name, y.name);
}

// 模糊测试块在 basalt test 里：语料文件夹里的每个文件（不进子文件夹、不要 . 开头的，按名字排）跑一遍；还没有语料时拿空的输入跑一遍
fn add_corpus(
    a: mem.Allocator, jobs: *RawList(Job), t: *const Test, name: []const u8, filters: []const []const u8, serial: bool
) void {
    const dir = if (t.corpus) |p| c.span(p) else "";
    const entries = fs.read_dir_path(a, dir) catch &.{};
    defer {
        for e in entries { mem.free(a, e.name); }
        mem.free(a, entries);
    }
    sort.sort_by(a, entries, by_name);
    var any = false;
    for e in entries {
        if (e.is_dir or e.name.len == 0 or e.name[0] == '.') continue;
        any = true;
        var buf: [512]u8 = undefined;
        const full = fmt.buf_print(&buf, $"{name}[{e.name}]") catch name;
        if (!selected(full, filters)) continue;
        const path = fmt.alloc_print(a, $"{dir}/{e.name}");
        var j = Job{ .t, .name = c.dupe_z(a, full), .serial };
        if (fs.read_file(fs.blocking(), a, path)) |data| {
            j.data = data;
            mem.free(a, path);
        } else |_| {
            j.unreadable = path;
        }
        jobs.push(a, j);
    }
    if (!any and selected(name, filters)) jobs.push(a, .{ .t, .name = c.dupe_z(a, name), .serial });
}

// 生成的 main 调的：tests 是测试表，error_names 是按编号排的错误名
export fn bs_test_main(
    tests: [*]const Test, count: u32, argc: i32, argv: [*]const [*:0]const u8, error_names: [*]const [*:0]const u8
) i32 {
    bs_test_init();
    runtime.test_abort = test_abort; // panic 时切回运行器
    runtime.test_name = test_name; // 崩溃报告打出测试名
    const a = mem.c_allocator();
    var as_json = false;
    var by_tag = TagFilter{};
    defer by_tag.deinit(a);
    var list_only = false;
    var threads: usize = 0;
    var times_path: []const u8 = ""; // 上次各测试用了多久（basalt test 给的 --times-file）
    var timeout_s: u64 = 0;
    if (process.env_var(a, "BASALT_TEST_TIMEOUT") catch null) |v| {
        timeout_s = fmt.parse_int(u64, v, 10) catch 0;
        mem.free(a, v);
    }
    var filters = List([]const u8).init(a);
    defer filters.deinit();
    var options = Options.init(a, argc, argv) catch return 1;
    defer options.deinit(a);
    while (options.next()) |arg| { // 选项以 -- 开头，别的是名字片段
        if (arg == "--format=json") {
            as_json = true;
        } else if (by_tag.arg(a, arg)) { // --tags=…、--slow
        } else if (arg == "--bless") {
            bless = true;
        } else if (arg == "--list") { // 只打要跑的测试名（一行一个）
            list_only = true;
        } else if (arg == "--exact") { // 名字片段按整个名字比
            exact_names = true;
        } else if (arg.starts_with("--test-threads=")) {
            threads = fmt.parse_int(usize, arg["--test-threads=".len..], 10) catch 0;
        } else if (arg.starts_with("--times-file=")) {
            times_path = arg["--times-file=".len..];
        } else if (arg.starts_with("--timeout=")) {
            timeout_s = fmt.parse_int(u64, arg["--timeout=".len..], 10) catch 0;
        } else if (!arg.starts_with("--")) {
            filters.push(arg);
        }
    }
    var jobs: RawList(Job) = .{};
    defer jobs.deinit(a);
    defer {
        for j in jobs.items {
            c.free_z(a, j.name);
            mem.free(a, j.data);
            mem.free(a, j.unreadable);
        }
    }
    var skipped: u32 = 0;
    for i in [0..count) {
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
        for k in [0..runs) {
            var buf: [512]u8 = undefined;
            const full = if (t.each != null) fmt.buf_print(&buf, $"{name}[{k}]") catch name else name;
            if (!selected(full, filters.items)) continue;
            jobs.push(a, .{ .t, .name = c.dupe_z(a, full), .which = k, .serial });
        }
    }
    if (list_only) {
        const out = io.stdout();
        for j in jobs.items { out.print($"{j.name}\n") catch {}; }
        bs_flush_stdout();
        return 0;
    }
    // 先后：并行的按测试表的先后，再是 @serial 的
    const order = mem.alloc(a, usize, jobs.items.len);
    defer mem.free(a, order);
    var n: usize = 0;
    for j, i in jobs.items, [0..) {
        if (!j.serial) {
            order[n] = i;
            n += 1;
        }
    }
    const parallel = n;
    for j, i in jobs.items, [0..) {
        if (j.serial) {
            order[n] = i;
            n += 1;
        }
    }
    const run_order = longest_first(a, jobs.items, order, parallel, times_path);
    defer mem.free(a, run_order);
    var r = Runner{
        .jobs = jobs.items,
        .order,
        .run_order,
        .parallel,
        .json = as_json,
        .colors = colors_on(),
        .error_names,
        .timeout_s
    };
    active = &r;
    defer active = null;
    const debugging = bs_debugger_present();
    if (debugging) threads = 1; // 调试器挂着：断点、单步都在主线程上
    var dog: ?thread.Thread(void) = if (debugging) null
        else (thread.spawn(a, .{ .name = "test watchdog" }, Runner.watch, .{&r}) catch null); // 停在断点上不算卡住
    if (threads == 0) threads = thread.cpu_count();
    var pool = List(thread.Thread(void)).init(a);
    defer pool.deinit();
    const want = #min(threads, parallel);
    var spawned: usize = 1; // 主线程也跑
    while (spawned < want) : (spawned += 1) {
        const th = thread.spawn(a, .{ .name = "test" }, Runner.work, .{&r}) catch break;
        pool.push(th);
    }
    r.work();
    for *th in pool.items { th.join(); }
    for k in order[parallel..] { // @serial 的：并行的都跑完了，一个个在主线程上跑
        r.run(&r.jobs[k]);
        r.finish(&r.jobs[k]);
    }
    #atomic_store(&r.stop, true, .release);
    if (dog) |*d| d.join();
    if (times_path.len != 0) save_times(a, times_path, jobs.items);
    const w = io.stdout();
    if (as_json) {
        w.print($"{{\"type\":\"suite\",\"event\":\"finished\",\"passed\":{r.passed},\"failed\":{r.failed},\"skipped\":{skipped + r.skipped}}}\n")
            catch {};
    } else {
        io.println($"{r.passed} passed, {r.failed} failed"
            ++ (if (skipped + r.skipped > 0) $", {skipped + r.skipped} skipped" else "")
            ++ (if (skipped > 0) $" ({by_tag.hint()})" else ""));
    }
    // 给了名字、一条都没对上：多半打错了，不当过了；退出码单独给一个，几个包一起跑时有一个对上就行（2027-01-01 自己定的，同 pytest 的 5）
    const missed = filters.items.len != 0 and jobs.items.len == 0 and skipped == 0;
    if (missed and !as_json)
        io.println($"no test has '{filters.items[0]}' in its name{if (filters.items.len > 1) ", or the others" else ""}");
    bs_flush_stdout();
    return if (r.failed > 0) 1 else if (missed) 5 else 0;
}

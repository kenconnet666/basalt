//*
basalt test-cases [--tags=…] [--slow] [路径里的一段…]（docs/compiler.md 第 5 节）：tests/cases 下一个 .bsl 一个用例，
按子目录分——lex/、syntax/ 只切词 / 语法分析，诊断和 // #error 的期望一条条对上；sema/ 整个检查，同上（sema/cases.bsl）；
run/ 先查一遍（没写 // #error 的诊断、警告都算没过），再编出来跑，退出码和输出对上（// #exit、// #output；消毒器、--profile、覆盖率、fuzz、run --hot 的写法见 Spec）。
_ 开头的文件和目录是给别的用例 import 的，有 package.jsonc 的目录只有 main.bsl 是用例。
按标签选（std.core.test_tags：// #tags: ci, net，每项开头的名字是标签、后面可以接说明；slow 的默认不跑；--tags=ci,!slow 选）；几个用例同时跑（线程数 BASALT_TEST_JOBS，不然逻辑核数），fuzz 和 --hot 的放在最后一个个跑，
结果按名字的顺序打。--o2-again：只把 run/ 的按 release 编、每个模块优化完再过一遍 O2 不该再变小（llvm.md 第 7 节；不跑；
插桩的不查，// #o2-again: skip 原因 的跳过）。
*//

import std.core.mem;
import std.heap;
import std.core.text.ascii;
import std.core.fmt;
import std.io;
import std.gpu;
import std.io.process;
import std.core.time;
import std.thread;
import std.thread.sync;
import std.core.collections.{List, RawList};
import std.diag.test_tags.{TagFilter};
import std.diag.test_tags.has as has_tag;
import basalt.platform.target as platform;
import ..build;
import ..build.cache;
import ..fuzz;
import basalt.platform.toolchain;
import basalt.front.cases;
import basalt.front.load;

pub fn test_cases_cmd(a: mem.Allocator, args: []const []const u8) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var by_tag = TagFilter{};
    defer by_tag.deinit(al);
    var cfg = Config{ .by_tag = &by_tag };
    var filters = List([]const u8).init(al);
    defer filters.deinit();
    for x in args {
        if (by_tag.arg(al, x)) { // --tags=…、--slow
        } else if (x == "--o2-again") {
            cfg.o2 = true;
        } else if (x.starts_with("--runner=")) {
            var parts = List([]const u8).init(al);
            var it = x["--runner=".len..].split(" ");
            while (it.next()) |p| {
                if (p.len != 0) parts.push(p);
            }
            cfg.runner = parts.to_owned_slice(); // 交给 cfg（arena 里，命令跑完一起放）
        } else if (x == "--no-run") {
            cfg.no_run = true;
        } else if (x.starts_with("--target=")) {
            const found_target = platform.parse(x["--target=".len..]);
            if (found_target == null) {
                io.eprintln($"test-cases: unknown target '{x["--target=".len..]}' (x86_64-windows, x86_64-linux, aarch64-linux)");
                return 2;
            }
            cfg.target = found_target;
        } else {
            filters.push(x);
        }
    }
    // 经外部模拟器运行时，不能在内层测试看门狗到期前就按宿主的默认时间杀掉进程。
    if (cfg.runner.len != 0) {
        cfg.run_timeout_s = runner_timeout(process.env_var(al, "BASALT_TEST_TIMEOUT") catch null);
    }
    const root = "tests/cases";
    build.add_toolchain_to_path(al); // 用例的程序找得到 llvm-symbolizer（消毒器的报告翻成 .bsl 的行）
    // 标准库这一轮里不会变：文件、语法树、看过是好的目标文件各记一份，几百个构建共用
    const std_files = mem.create(al, load.Frozen);
    std_files.* = load.Frozen.init(a, io.path.parent(load.std_dir(al)));
    load.frozen = std_files;
    const parsed = mem.create(al, load.SharedParses);
    parsed.* = load.SharedParses.init(a);
    load.parse_cache = parsed;
    cache.trust_seen_objects = true;
    var files: RawList([]const u8) = .{};
    defer files.deinit(al);
    collect_cases(al, root, &files);
    var picked = List([]const u8).init(al);
    defer picked.deinit();
    for f in files.items {
        var hit = filters.items.len == 0;
        for x in filters.items { hit = hit or f.index_of(x) != null; }
        if (hit) picked.push(f);
    }
    picked.items.sort();
    const t = run_all(a, root, picked.items, &cfg);
    io.println($"test-cases: {t.passed} passed, {t.failed} failed, {t.skipped} skipped");
    return if (t.failed == 0) 0 else 1;
}

pub const Tally = struct { passed: u32 = 0, failed: u32 = 0, skipped: u32 = 0 };

const default_run_timeout_s: u64 = 60;

fn runner_timeout(value: ?[]const u8) u64 {
    const seconds = fmt.parse_int(u64, value ?? return default_run_timeout_s, 10) catch return default_run_timeout_s;
    return if (seconds == 0) default_run_timeout_s else seconds;
}

// 一次 test-cases 的设置
pub const Config = struct {
    by_tag: *const TagFilter,
    o2: bool = false, // --o2-again：run/ 的只做 O2 的自查
    // --target=：交叉编译到这个平台再跑（Linux 上装了 qemu-user 的 binfmt、设了 QEMU_LD_PREFIX 时程序直接起得来；GitHub CI 的 aarch64 那一项）
    target: platform.Target = platform.host,
    // --runner="命令 参数"：用例的程序经它跑（命令后面接程序和它的参数；安卓经 adb 的包装，同 Cargo 的 target.runner）
    runner: []const []const u8 = &.{},
    run_timeout_s: u64 = default_run_timeout_s,
    // --no-run：run/ 的只编、只链，不跑（还没有能跑的机器的目标：先看编不编得过）
    no_run: bool = false,
};

// 用例的输出目录：两个平台在同一个工作区里跑（WSL 读 Windows 的目录），各用各的；交叉编译的按目标的短名字
fn cases_out(al: mem.Allocator, cfg: *const Config) []const u8 {
    const t = cfg.target;
    const name = if (!t.eql(platform.host)) t.name() else if (t.is_windows()) "windows" else "linux";
    return fmt.alloc_print(al, $"basalt-out/selfhost-cases-{name}{if (cfg.o2) "-o2" else ""}");
}

// root 下的用例：_ 开头的不算；有 package.jsonc 的目录只有 main.bsl 是用例
fn collect_cases(al: mem.Allocator, dir: []const u8, out: *RawList([]const u8)) void {
    var blk = io.blocking();
    if (blk.stat(io.path.join(al, dir, "package.jsonc"))) |_| {
        const main = io.path.join(al, dir, "main.bsl");
        if (blk.stat(main)) |_| out.push(al, main) else |_| {}
        return;
    } else |_| {}
    for e in (blk.read_dir(al, dir) catch return) {
        if (e.name.starts_with("_")) continue;
        const p = io.path.join(al, dir, e.name);
        if (e.is_dir) {
            collect_cases(al, p, out);
        } else if (e.name.ends_with(".bsl")) {
            out.push(al, p);
        }
    }
}

// 一个用例的结果：要打的那几行（gpa 分配，跑它的线程上做的）
const Kind = enum { pass, fail, skip, none }; // none：这一遍不管它（--o2-again 只查 run/），不算数也不打
const Outcome = struct { kind: Kind, text: []u8, seconds: f64 = 0 };

// 跑这些用例：几个线程同时跑，结果按先后打；fuzz、--hot 的放在最后一个个跑
pub fn run_all(a: mem.Allocator, root: []const u8, files: []const []const u8, cfg: *const Config) Tally {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var pooled = List(usize).init(al);
    defer pooled.deinit();
    var serial = List(usize).init(al);
    defer serial.deinit();
    for f, i in files, [0..) {
        const text = io.read_file(io.blocking(), al, f) catch "";
        const alone = text.index_of("// #fuzz") != null or text.index_of("// #hot:") != null;
        if (alone) serial.push(i) else pooled.push(i);
    }
    var jobs = thread.cpu_count();
    if (process.env_var(al, "BASALT_TEST_JOBS") catch null) |v| jobs = #max(1, fmt.parse_int(usize, v, 10) catch jobs);
    const results = mem.alloc(al, ?Outcome, files.len);
    for *r in results { r.* = null; }
    // 先派上次最慢的（LPT：一个慢的排到最后会拖着整轮收尾）；没记过的当最慢的先派。打的照旧按文件的先后
    const before = load_times(al, root);
    var by_time = List(Took).init(al);
    defer by_time.deinit();
    for i in pooled.items { by_time.push(.{ .seconds = before.took(rel_of(root, files[i])), .i }); }
    by_time.items.sort_by(|x, y| => x.seconds > y.seconds);
    const dispatch = mem.alloc(al, usize, by_time.items.len);
    for t, k in by_time.items, [0..) { dispatch[k] = t.i; }
    var pool = Pool{ .root, .files, .cfg, .order = pooled.items, .dispatch, .results };
    var threads = List(?thread.Thread(void)).init(al);
    defer threads.deinit();
    for _ in [1..#min(jobs, #max(pooled.items.len, 1))) {
        threads.push(thread.spawn(a, .{ .name = "case" }, Pool.work, .{&pool}) catch null);
    }
    pool.work(); // 这个线程也干
    for *t in threads.items {
        if (t.*) |*x| x.join();
    }
    for i in serial.items {
        results[i] = one(root, files[i], cfg);
        pool.show(results[i].!);
    }
    save_times(al, root, before, files, results);
    // 全跑的时候：最慢的几个（两秒以上的；看要不要标 // #slow）
    if (files.len > 20) {
        var order = List(Took).init(al);
        for r, i in results, [0..) { order.push(.{ .seconds = r.!.seconds, .i }); }
        order.items.sort_by(|x, y| => x.seconds > y.seconds);
        for t in order.items[0..#min(10, order.items.len)] {
            if (t.seconds < 2) break;
            const tenths = (t.seconds * 10) as u64;
            io.println($"slow {tenths / 10}.{tenths % 10} s  {rel_of(root, files[t.i])}");
        }
        order.deinit();
    }
    for r in results { mem.free(heap.gpa(), r.!.text); }
    return pool.tally;
}

const Took = struct { seconds: f64, i: usize };

// 上次各用例用了多久：<用例目录>/basalt-out/times.txt，一行“毫秒<TAB>相对路径”（不进 git；没有或读坏了就是都没记过）
const Times = struct {
    lines: []const []const u8 = &.{},

    // 没记过的给一个很大的数：当最慢的先派
    fn took(self: Times, rel: []const u8) f64 {
        for line in self.lines {
            const tab = line.index_of("\t") ?? continue;
            if (line[tab + 1 ..] != rel) continue;
            const ms = fmt.parse_int(u64, line[0..tab], 10) catch return 1e9;
            return (ms as f64) / 1000;
        }
        return 1e9;
    }
};

fn times_file(al: mem.Allocator, root: []const u8) []const u8 {
    return io.path.join(al, root, "basalt-out/times.txt");
}

fn load_times(al: mem.Allocator, root: []const u8) Times {
    const text = io.read_file(io.blocking(), al, times_file(al, root)) catch return .{};
    var lines = List([]const u8).init(al);
    var it = text.split("\n");
    while (it.next()) |line| if (line.len != 0) lines.push(line);
    return .{ .lines = lines.to_owned_slice() };
}

// 这一轮跑了的换成这次的耗时，没跑的（按名字、标签筛掉的）照旧留着
fn save_times(
    al: mem.Allocator, root: []const u8, before: Times, files: []const []const u8, results: []const ?Outcome
) void {
    var out = List(u8).init(al);
    defer out.deinit();
    var ran = List([]const u8).init(al);
    defer ran.deinit();
    for f, i in files, [0..) {
        const r = results[i] ?? continue;
        if (r.kind == .none or r.kind == .skip) continue;
        const rel = rel_of(root, f);
        ran.push(rel);
        out.append_slice(fmt.alloc_print(al, $"{(r.seconds * 1000) as u64}\t{rel}\n"));
    }
    for line in before.lines {
        const tab = line.index_of("\t") ?? continue;
        if (ran.items.contains(line[tab + 1 ..])) continue;
        out.append_slice(line);
        out.push('\n');
    }
    const path = times_file(al, root);
    io.blocking().make_path(io.path.parent(path)) catch return;
    io.write_file(io.blocking(), path, out.items) catch {};
}

const Pool = struct {
    root: []const u8,
    files: []const []const u8,
    cfg: *const Config,
    order: []const usize, // 一起跑的那些（files 的下标），按打的先后
    dispatch: []const usize, // 同一批，按派的先后（上次慢的在前）
    results: []?Outcome,
    next: usize = 0, // 下一个要领的（order 的下标）
    shown: usize = 0, // 下一个要打的
    mu: sync.Mutex = .{},
    tally: Tally = .{},

    fn work(self: *Pool) void {
        while (true) {
            const k = #atomic_rmw(&self.next, .add, 1, .relaxed);
            if (k >= self.dispatch.len) return;
            const i = self.dispatch[k];
            const r = one(self.root, self.files[i], self.cfg);
            var g = self.mu.lock();
            self.results[i] = r;
            while (self.shown < self.order.len and self.results[self.order[self.shown]] != null) : (self.shown += 1)
                self.show(self.results[self.order[self.shown]].!);
            g.deinit();
        }
    }

    fn show(self: *Pool, r: Outcome) void {
        switch (r.kind) {
            .pass => self.tally.passed += 1,
            .fail => self.tally.failed += 1,
            .skip => self.tally.skipped += 1,
            .none => {},
        }
        if (r.text.len != 0) io.print(r.text);
    }
};

// 一个用例自己的输出目录：用例路径里的 / 这些换成 _
fn case_dir(al: mem.Allocator, out_dir: []const u8, file: []const u8) []const u8 {
    return fmt.alloc_print(al, $"{out_dir}/{io.path.safe_name(al, file)}");
}

fn rel_of(root: []const u8, file: []const u8) []const u8 {
    return if (file.starts_with(root) and file.len > root.len) file[root.len + 1 ..] else file;
}

// 一个用例（在跑它的线程上；内存都从线程安全的 gpa 来）
fn one(root: []const u8, file: []const u8, cfg: *const Config) Outcome {
    const g = heap.gpa();
    var arena = mem.Arena.init(g);
    defer arena.deinit();
    const al = arena.allocator();
    const t0 = time.Instant.now();
    const rel = rel_of(root, file);
    const text = io.read_file(io.blocking(), al, file)
        catch return .{ .kind = .fail, .text = fmt.alloc_print(g, $"FAIL {rel}: can't read it\n") };
    const sp = parse_spec(al, text, cfg.target, cfg.runner.len != 0);
    if (!cfg.by_tag.selects(sp.tags.items)) return .{ .kind = .skip, .text = &.{} }; // 标签没选上（slow 的默认不跑）
    if (sp.skip != null) return .{ .kind = .skip, .text = &.{} }; // 别的平台的、TSan 只在 Linux 上、交叉编译还跑不了的
    // GPU 的用例（// #tags: gpu）要能用的 Vulkan 设备：建不起来的机器上跳过（CI 的 Linux 装 Mesa 的 lavapipe；GitHub 的 Windows 机器
    // 有加载器、没有驱动；syntax.md 第 19.2 节）。交叉编译的也跳过：程序在 qemu 里载的是目标架构的 libvulkan，机器上没有
    if (has_tag(sp.tags.items, "gpu") and !cfg.no_run) {
        if (!cfg.target.eql(platform.host))
            return .{
                .kind = .skip,
                .text = fmt.alloc_print(g, $"skip {rel}: cross-compiled (no Vulkan for {cfg.target.name()} here)\n")
            };
        if (!has_gpu())
            return .{
                .kind = .skip,
                .text = fmt.alloc_print(g, $"skip {rel}: no Vulkan device (the loader and a driver)\n")
            };
    }
    const category = rel[0 .. rel.index_of("/") ?? rel.len];
    var why: RawList(u8) = .{};
    defer why.deinit(al);
    var ok = true;
    const out_dir = cases_out(al, cfg);
    if (cfg.o2) { // 自查：run/ 的按 release 编，优化完再过一遍 O2 不该再变小；不跑（release 档不查越界，panic 的用例跑起来没意义）
        if (category != "run" or sp.sanitize != 0 or sp.coverage or sp.fuzz or sp.hot_edits.items.len != 0)
            return .{ .kind = .none, .text = &.{} }; // 查的是插桩后的程序，不做自查
        if (sp.o2_skip) |reason| return .{ .kind = .skip, .text = fmt.alloc_print(g, $"skip {rel}: {reason}\n") };
        const r = build.build(g, file, .{
            .release = true,
            .o2_again = true,
            .compile_only = true,
            .tests = sp.tests,
            .target = cfg.target,
            .out_dir = case_dir(al, out_dir, file),
            .cache_dir = fmt.alloc_print(al, $"{out_dir}/cache")
        });
        build.free_result(g, r);
        const seconds = (t0.elapsed().ns as f64) / 1e9;
        if (r.ok) return .{ .kind = .pass, .text = fmt.alloc_print(g, $"ok   {rel}\n"), .seconds };
        return .{
            .kind = .fail,
            .text = fmt.alloc_print(g, $"FAIL {rel}\n  o2-again: see the error above\n"),
            .seconds
        };
    }
    if (category == "lex" or category == "syntax") {
        const r = cases.syntax_case(g, file, category == "syntax");
        ok = r.ok;
        why.append_slice(al, r.why);
        mem.free(g, r.why);
    } else if (category == "sema") {
        var reader = build.c_reader(al, cfg.target, "");
        const r = cases.check_case(g, file, true, reader.headers(), cfg.target); // 带 --target= 的按那个平台查（不用跑，哪台机器都行）
        ok = r.ok;
        why.append_slice(al, r.why);
    } else if (category == "run") {
        if (cfg.target.eql(platform.host)) { // 先整个查一遍：没写在期望里的警告也算没过（别的目标上报的不一样，不比）
            var reader = build.c_reader(al, platform.host, "");
            const r = cases.check_case(g, file, false, reader.headers());
            ok = r.ok or !r.loaded; // 装不进来的编的时候会说
            if (!ok) why.append_slice(al, r.why);
        }
        if (ok) ok = run_case(g, al, file, &sp, false, cfg, out_dir, &why);
        if (ok and sp.release) ok = run_case(g, al, file, &sp, true, cfg, out_dir, &why);
    } else if (category == "bare") {
        if (!cfg.no_run)
            if (missing_runner(al, &sp)) |prog| return .{
                .kind = .skip,
                .text = fmt.alloc_print(g, $"skip {rel}: no {prog} on PATH\n")
            };
        ok = bare_case(g, al, file, &sp, cfg, out_dir, &why);
    } else {
        ok = false;
        why.append_slice(al, fmt.alloc_print(al, $"  unknown category '{category}' (lex, syntax, sema, run, bare)\n"));
    }
    const seconds = (t0.elapsed().ns as f64) / 1e9;
    if (ok) return .{ .kind = .pass, .text = fmt.alloc_print(g, $"ok   {rel}\n"), .seconds };
    return .{ .kind = .fail, .text = fmt.alloc_print(g, $"FAIL {rel}\n{why.items}"), .seconds };
}

// 这台机器跑得了 GPU 的用例吗：照用例那样建一次设备（载得到加载器、有带计算队列的设备）
fn has_gpu() bool {
    var dev = gpu.Device.init(heap.gpa()) catch return false;
    dev.deinit();
    return true;
}

// 一个用例的期望：// #output: …（可以几行）、// #exit: N、// #release（release 档也跑）、// #test（按测试构建编）、// #args: a b
const Spec = struct {
    outputs: RawList([]const u8) = .{},
    absent: RawList([]const u8) = .{}, // // #not-output: …：输出里不该有的一段（可以几行）
    exit_code: u32 = 0,
    release: bool = false,
    checks: bool = false, // // #checks：release 那一遍带 --checks
    tests: bool = false,
    args: RawList([]const u8) = .{},
    sanitize: u8 = 0, // // #sanitize: address / thread
    profile: bool = false, // // #profile
    fuzz: bool = false, // // #fuzz：按 basalt fuzz 编、交给 libFuzzer 跑（固定的种子、至多一百万轮，语料用输出目录里空的）
    fuzz_minimize: bool = false, // // #fuzz: minimize：跑完再精简语料
    coverage: bool = false, // // #coverage：插计数跑、报告接在输出后面
    pgo: bool = false, // // #pgo：release 档先插计数编、跑一遍，再按跑出来的计数编（build.md 第 4.6 节），跑这一遍查输出
    bench: bool = false, // // #bench：按 basalt bench 编（O2）跑两遍：--save=base 再 --baseline=base（每个 0.02 秒；时间不比，只比不变的几段）
    hot_edits: RawList([2][]const u8) = .{}, // // #hot: 旧 => 新：按 run --hot 跑，程序每多打一行改一处（run_hot_case）
    tags: RawList(u8) = .{}, // // #tags: slow：原因, net——每项开头的名字（长的、压测的、看时间的标 slow，默认不跑）；逗号分开
    o2_skip: ?[]const u8 = null, // // #o2-again: skip 原因——--o2-again 的自查跳过它
    cpu: []const u8 = "", // // #cpu: x86-64——按这个 CPU 档编（build 的 --cpu=）
    targets: RawList([]const u8) = .{}, // // #targets: thumbv6m-none, thumbv7em-none——bare/ 的用例编给哪几个裸机目标（逗号分开）
    // // #only: windows / linux / x86_64 / aarch64 / aarch64-linux……：只在这个平台上跑（行为本来就分平台的，比如 f128 的数学函数要 C 库有、x87 的 f80）
    skip: ?[]const u8 = null, // 这一步还不跑的（别的平台的、thread 的消毒器不在 Linux 上、交叉编译还跑不了的）
};

// #only: / #not: 后面的一个或者几个词（逗号隔开，之后是说明）：系统（windows / linux / macos / android）、架构（x86_64 / aarch64……）、
// 目标的短名字（aarch64-linux）、32bit（指针是 32 位的）、runner（程序经 --runner 起的：模拟器里自己起不了自己）；有一个对上就算对上（#only 对上才跑，#not 对上就不跑）
fn on_platform(t: platform.Target, runner: bool, text: []const u8) bool {
    const arch = t.arch_name();
    const narrow = t.arch in .{ .i686, .armv7, .wasm32, .thumbv6m, .thumbv7m, .thumbv7em, .thumbv8m };
    var rest = text;
    while (true) {
        rest = rest.trim_start();
        var n: usize = 0;
        while (n < rest.len and (ascii.is_ident(rest[n]) or rest[n] == '-')) n += 1;
        const w = rest[0..n];
        if (w.len != 0 and (w == #tag_name(t.os) or w == arch or w == t.name() or (w == "musl" and t.is_musl())
            or (w == "32bit" and narrow) or (runner and w == "runner")))
            return true;
        rest = rest[n..].trim_start();
        if (rest.len == 0 or rest[0] != ',') return false;
        rest = rest[1..];
    }
}

fn parse_spec(al: mem.Allocator, text: []const u8, target: platform.Target, runner: bool) Spec {
    var sp = Spec{};
    var lines = text.lines();
    while (lines.next()) |raw| {
        const ln = raw.trim();
        const at = ln.index_of("// #") ?? continue;
        const d = ln[at + 4 ..];
        if (d.starts_with("output:")) {
            sp.outputs.push(al, d[7..].trim());
        } else if (d.starts_with("not-output:")) {
            sp.absent.push(al, d["not-output:".len..].trim());
        } else if (d.starts_with("exit:")) {
            sp.exit_code = fmt.parse_int(u32, d[5..].trim(), 10) catch 0;
        } else if (d == "release") {
            sp.release = true;
        } else if (d == "checks") { // release 档带着运行时检查（--checks）再跑一遍
            sp.release = true;
            sp.checks = true;
        } else if (d.starts_with("o2-again:")) {
            const rest = d["o2-again:".len..].trim();
            if (rest.starts_with("skip")) {
                const why = rest["skip".len..].trim();
                sp.o2_skip = if (why.len == 0) "(no reason given)" else why;
            }
        } else if (d.starts_with("tags:")) {
            var it = d["tags:".len..].split(",");
            while (it.next()) |item| {
                const t = item.trim();
                var n: usize = 0;
                while (n < t.len and ascii.is_ident(t[n])) n += 1;
                if (n > 0) add_tag(al, &sp.tags, t[0..n]);
            }
        } else if (d.starts_with("cpu:")) {
            sp.cpu = d[4..].trim();
        } else if (d.starts_with("targets:")) {
            var it = d["targets:".len..].split(",");
            while (it.next()) |x| {
                if (x.trim().len != 0) sp.targets.push(al, x.trim());
            }
        } else if (d.starts_with("only:")) {
            if (!on_platform(target, runner, d[5..].trim())) sp.skip = "only on another platform";
        } else if (d.starts_with("not:")) { // // #not: 同 #only 的写法，对上的平台上不跑（之后写原因）
            if (on_platform(target, runner, d[4..].trim())) sp.skip = "not on this platform";
        } else if (d == "test") {
            sp.tests = true;
        } else if (d.starts_with("args:")) {
            var it = d[5..].trim().split(" ");
            while (it.next()) |x| {
                if (x.len != 0) sp.args.push(al, x);
            }
        } else if (d.starts_with("sanitize:")) {
            const which = d[9..].trim();
            sp.sanitize = if (which == "address") 1 else if (which == "thread") 2 else 0;
            if (sp.sanitize == 2 and target.os != .linux) sp.skip = "sanitize: thread"; // TSan 只在 Linux 上
        } else if (d == "profile") {
            sp.profile = true;
        } else if (d == "fuzz" or d == "fuzz: minimize") {
            sp.fuzz = true;
            sp.fuzz_minimize = d != "fuzz";
        } else if (d == "coverage") {
            sp.coverage = true;
        } else if (d == "pgo") {
            sp.pgo = true;
        } else if (d == "bench") {
            sp.bench = true;
        } else if (d.starts_with("hot:")) {
            const e = d[4..];
            if (e.index_of(" => ")) |arrow| sp.hot_edits.push(al, .{ e[0..arrow].trim(), e[arrow + 4 ..].trim() });
        }
    }
    // 交叉编译（自己定的，先这样）：消毒器、覆盖率、模糊测试要目标版的 compiler-rt，剖析（Tracy）要目标版的 libstdc++，工具链里只有宿主的；
    // 热重载、基准在编译器的进程里接着程序跑。这几样跳过，以后工具链带上目标的运行时再开
    if (!target.eql(platform.host)
            and (sp.sanitize != 0
                or sp.coverage
                or sp.pgo
                or sp.fuzz
                or sp.profile
                or sp.bench
                or sp.hot_edits.items.len != 0))
        sp.skip = "not when cross-compiling yet";
    return sp;
}

fn add_tag(al: mem.Allocator, tags: *RawList(u8), name: []const u8) void {
    if (tags.items.len > 0) tags.push(al, ',');
    tags.append_slice(al, name);
}

// // #pgo：插计数编、跑一遍（计数写进 <用例的输出目录>/pgo），返回给 --pgo-use 的文件夹；不行时记下原因、返回 null
fn pgo_train(
    a: mem.Allocator, al: mem.Allocator, path: []const u8, out_dir: []const u8, why: *RawList(u8)
) ?[]const u8 {
    const dir = case_dir(al, out_dir, path);
    const pgo = fmt.alloc_print(al, $"{dir}/pgo");
    io.blocking().delete_tree(al, pgo) catch {}; // 上一次的计数
    const g = build.build(a, path, .{
        .release = true,
        .pgo_gen = true,
        .out_dir = dir,
        .cache_dir = fmt.alloc_print(al, $"{out_dir}/cache")
    });
    if (!g.ok) {
        why.append_slice(al, "  build failed (release, --pgo-gen)\n");
        return null;
    }
    var res = process.run(io.blocking(), al, .{ .argv = &.{g.exe}, .stdout = .pipe, .stderr = .pipe }, .{
        .timeout = time.Duration.from_secs(60)
    }) catch {
        why.append_slice(al, "  can't run the --pgo-gen build\n");
        build.free_result(a, g);
        return null;
    };
    res.deinit(al);
    const outcome: ?[]const u8 = pgo;
    build.free_result(a, g);
    return outcome;
}

// 编出来跑一个档：退出码、输出（标准输出 + 标准错误）里有每一段期望
fn run_case(
    a: mem.Allocator, al: mem.Allocator, path: []const u8, sp: *const Spec, release: bool, cfg: *const Config,
    out_dir: []const u8, why: *RawList(u8)
) bool {
    const target = cfg.target;
    const kind = if (release) "release" else "debug";
    if (sp.hot_edits.items.len != 0) return if (release) true else run_hot_case(a, al, path, sp, out_dir, why); // 热重载只有开发档
    if (sp.bench and release) return true; // 基准本来就按 O2 编：跑一档
    const pgo_dir = if (sp.pgo and release) (pgo_train(a, al, path, out_dir, why) ?? return false) else "";
    const r = build.build(a, path, .{
        .release = release or sp.bench,
        .checks = sp.checks,
        .benches = sp.bench,
        .tests = sp.tests,
        .target,
        .cpu = sp.cpu,
        .out_dir = case_dir(al, out_dir, path),
        .cache_dir = fmt.alloc_print(al, $"{out_dir}/cache"),
        .sanitize = sp.sanitize,
        .profile = sp.profile,
        .coverage = sp.coverage,
        .pgo_use = pgo_dir,
        .fuzz = if (sp.fuzz) "" else null
    });
    if (!r.ok) {
        why.append_slice(al, fmt.alloc_print(al, $"  build failed ({if (release) "release" else "debug"})\n"));
        return false;
    }
    if (cfg.no_run) { build.free_result(a, r); return true; }; // 只看编不编得过
    var text: []const u8 = "";
    var code: i32 = 0;
    if (sp.fuzz) {
        // 语料用输出目录里空的；说明接在程序的输出后面
        var out: RawList(u8) = .{};
        const corpus = fmt.alloc_print(al, $"{out_dir}/fuzz-corpus/{io.path.stem(path)}");
        io.blocking().delete_tree(al, corpus) catch {};
        io.blocking().delete_tree(al, fuzz.found_dir(al, r.fuzz_name, corpus, out_dir)) catch {};
        code = fuzz.run(al, r.exe, r.fuzz_name, corpus, out_dir, &.{ "-seed=1", "-runs=1000000" }, &out);
        if (sp.fuzz_minimize and code == 0) code = fuzz.minimize(al, r.exe, r.fuzz_name, corpus, out_dir, &out);
        text = mem.dupe(al, u8, out.items);
        out.deinit(al);
    } else if (sp.bench) {
        const dir = fmt.alloc_print(al, $"{case_dir(al, out_dir, path)}/bench");
        io.blocking().delete_tree(al, dir) catch {}; // 上一次留下的基线
        const at = fmt.alloc_print(al, $"--bench-dir={dir}");
        for which in ([_][]const u8{ "--save=base", "--baseline=base" }) {
            var res = process.run(
                io.blocking(),
                al,
                .{ .argv = &.{ r.exe, "--time=0.02", at, which }, .stdout = .pipe, .stderr = .pipe },
                .{ .timeout = time.Duration.from_secs(60) }
            ) catch {
                why.append_slice(al, "  can't run it\n");
                build.free_result(a, r);
                return false;
            };
            text = fmt.alloc_print(al, $"{text}{res.stdout}{res.stderr}");
            code = #max(code, res.code as i32);
            res.deinit(al);
        }
    } else {
        var argv = List([]const u8).init(al);
        argv.append_slice(cfg.runner); // --runner：经它跑（adb 的包装这类）
        argv.push(r.exe);
        argv.append_slice(sp.args.items);
        if (sp.coverage) io.blocking().delete(r.profraw) catch {}; // 上一次的计数
        var res = process.run(io.blocking(), al, .{ .argv = argv.items, .stdout = .pipe, .stderr = .pipe }, .{
            .timeout = time.Duration.from_secs(cfg.run_timeout_s)
        }) catch {
            why.append_slice(al, "  can't run it\n");
            argv.deinit();
            build.free_result(a, r);
            return false;
        };
        text = fmt.alloc_print(al, $"{res.stdout}{res.stderr}");
        if (res.timed_out) {
            why.append_slice(al, fmt.alloc_print(al, $"  {kind}: timed out after {cfg.run_timeout_s} s\n{text}"));
            res.deinit(al);
            argv.deinit();
            build.free_result(a, r);
            return false;
        }
        code = res.code as i32;
        if (sp.coverage) {
            const report = build.coverage_report(a, r);
            text = fmt.alloc_print(al, $"{text}{report}");
            mem.free(a, report);
        }
        res.deinit(al);
        argv.deinit();
    }
    if (pgo_dir.len != 0 and !io.exists(io.blocking(), fmt.alloc_print(al, $"{pgo_dir}/merged.profdata"))) {
        why.append_slice(al, fmt.alloc_print(al, $"  pgo: {pgo_dir}/merged.profdata wasn't written\n"));
        build.free_result(a, r);
        return false;
    }
    const outcome: bool = expect_output(al, sp, kind, text, code, why);
    build.free_result(a, r);
    return outcome;
}

// 退出码、输出（标准输出 + 标准错误）里有每一段期望；kind 是报错里的档（debug、release、thumbv6m-none debug）
fn expect_output(
    al: mem.Allocator, sp: *const Spec, kind: []const u8, text: []const u8, code: i32, why: *RawList(u8)
) bool {
    var ok = true;
    if (code != sp.exit_code as i32) {
        ok = false;
        why.append_slice(al, fmt.alloc_print(al, $"  {kind}: exit code {code}, want {sp.exit_code}\n"));
    }
    return right_text(al, sp, kind, text, why, ok);
}

// 该有的都有、不该有的都没有；ok 是前面查过的（退出码），有一样不对就把输出整个贴上
fn right_text(
    al: mem.Allocator, sp: *const Spec, kind: []const u8, text: []const u8, why: *RawList(u8), ok: bool
) bool {
    var right = ok;
    for want in sp.outputs.items {
        if (text.index_of(want) != null) continue;
        right = false;
        why.append_slice(al, fmt.alloc_print(al, $"  {kind}: output lacks: {want}\n"));
    }
    for bad in sp.absent.items {
        if (text.index_of(bad) == null) continue;
        right = false;
        why.append_slice(al, fmt.alloc_print(al, $"  {kind}: output must not have: {bad}\n"));
    }
    if (!right) why.append_slice(al, fmt.alloc_print(al, $"  --- output ---\n{text}  --------------\n"));
    return right;
}

// bare/ 的用例（syntax.md 第 19.3 节）：有 package.jsonc 的目录（Cortex-M 的写 "memory"），// #targets: 列的每个裸机目标各编一遍，
// 经那个目标的宿主跑（bare_argv：Cortex-M 在 qemu-system-arm 的板子上、输出和退出码经 semihosting；裸的 wasm 在 Node 里、经宿主的导入），
// 比法同 run/（#output、#exit、#release）
fn bare_case(
    a: mem.Allocator, al: mem.Allocator, path: []const u8, sp: *const Spec, cfg: *const Config, out_dir: []const u8,
    why: *RawList(u8)
) bool {
    if (sp.targets.items.len == 0) {
        why.append_slice(al, "  a bare case lists its targets: // #targets: thumbv7em-none, thumbv6m-none\n");
        return false;
    }
    var ok = true;
    for name in sp.targets.items {
        const t = platform.parse(name);
        if (t == null) {
            why.append_slice(al, fmt.alloc_print(al, $"  unknown target '{name}'\n"));
            ok = false;
            continue;
        }
        if (bare_argv(al, t, "") == null) {
            why.append_slice(al, fmt.alloc_print(al, $"  no way to run {name}\n"));
            ok = false;
            continue;
        }
        for release in ([_]bool{ false, true }) {
            if (release and !sp.release) continue;
            const kind = fmt.alloc_print(al, $"{name} {if (release) "release" else "debug"}");
            const r = build.build(a, path, .{
                .release,
                .target = t,
                .out_dir = case_dir(al, fmt.alloc_print(al, $"{out_dir}/{t.name()}"), path),
                .cache_dir = fmt.alloc_print(al, $"{out_dir}/cache")
            });
            if (!r.ok) {
                why.append_slice(al, fmt.alloc_print(al, $"  build failed ({kind})\n"));
                ok = false;
                continue;
            }
            if (cfg.no_run) { build.free_result(a, r); continue; };
            const argv = bare_argv(al, t, r.exe).!;
            var res = process.run(io.blocking(), al, .{ .argv = argv, .stdout = .pipe, .stderr = .pipe }, .{
                .timeout = time.Duration.from_secs(30)
            }) catch {
                why.append_slice(al, fmt.alloc_print(al, $"  can't run {argv[0]} ({kind})\n"));
                ok = false;
                build.free_result(a, r);
                continue;
            };
            if (!expect_output(al, sp, kind, fmt.alloc_print(al, $"{res.stdout}{res.stderr}"), res.code as i32, why))
                ok = false;
            res.deinit(al);
            build.free_result(a, r);
        }
    }
    return ok;
}

// 跑裸机目标的程序的命令：Cortex-M 在 qemu-system-arm 的板子上（semihosting），裸的 wasm 在 Node 里（tools/ci/wasm_run.mjs 给宿主的导入；
// 用例从仓库的根跑，路径照仓库里的写）
fn bare_argv(al: mem.Allocator, t: platform.Target, exe: []const u8) ?[]const []const u8 {
    if (t.is_wasm()) return mem.dupe(al, []const u8, &.{ "node", "tools/ci/wasm_run.mjs", exe });
    const board = qemu_board(t) ?? return null;
    return mem.dupe(al, []const u8, &.{
        "qemu-system-arm", "-machine", board, "-nographic", "-semihosting-config", "enable=on,target=native", "-kernel",
        exe
    });
}

// 用例的目标里有跑不起来的（宿主的程序不在 PATH 里）：给出缺的那个
fn missing_runner(al: mem.Allocator, sp: *const Spec) ?[]const u8 {
    for name in sp.targets.items {
        const t = platform.parse(name) ?? continue;
        const prog = (bare_argv(al, t, "") ?? continue)[0];
        if (!on_path(al, prog)) return prog;
    }
    return null;
}

// 裸机的目标在 qemu 上用哪块板子（每档一块：内存的布局见 tests/cases/bare/ 的 package.jsonc）
fn qemu_board(t: platform.Target) ?[]const u8 {
    return switch (t.arch) {
        .thumbv6m => "microbit", // nRF51：Cortex-M0
        .thumbv7m => "lm3s6965evb", // Stellaris：Cortex-M3
        .thumbv7em => "mps2-an386", // ARM 的 MPS2：Cortex-M4F
        .thumbv8m => "mps2-an505", // ARM 的 MPS2：Cortex-M33（代码在 0x1000_0000、RAM 在 0x3800_0000）
        else => null,
    };
}

// PATH 里有没有这个程序
fn on_path(al: mem.Allocator, name: []const u8) bool {
    return (process.find_program(io.blocking(), al, name) catch null) != null;
}

// // #hot 的用例：拷一份用例文件，起 basalt run --hot 它；程序每多打一行改一处（第一行以后改第一处），
// 等它结束（至多 2 分钟）。起的是编译器所在目录的 basalt（build.ps1 / build.sh 编的）：没有时跳过
fn run_hot_case(
    a: mem.Allocator, al: mem.Allocator, path: []const u8, sp: *const Spec, out_dir: []const u8, why: *RawList(u8)
) bool {
    const self_exe = io.path.join(
        al, toolchain.compiler_dir(al) ?? "", fmt.alloc_print(al, $"basalt{io.path.exe_suffix}")
    );
    if (!io.exists(io.blocking(), self_exe)) {
        io.println($"skip {path}: no {self_exe} (build it with build.ps1 / build.sh)");
        return true;
    }
    var blk = io.blocking();
    const dir = fmt.alloc_print(al, $"{out_dir}/hot-cases");
    io.blocking().make_path(dir) catch {};
    const copy = fmt.alloc_print(al, $"{dir}/{io.path.file_name(path)}");
    var text: []const u8 = (io.read_file(blk, al, path) catch {
        why.append_slice(al, "  can't read the case\n");
        return false;
    });
    io.write_atomic(blk, al, copy, text) catch {
        why.append_slice(al, fmt.alloc_print(al, $"  can't write {copy}\n"));
        return false;
    };
    var child = process.spawn(blk, .{
        .argv = &.{ self_exe, "run", "--hot", fmt.alloc_print(al, $"--out-dir={out_dir}"), copy },
        .stdout = .pipe,
        .stderr = .pipe
    }) catch {
        why.append_slice(al, fmt.alloc_print(al, $"  can't start {self_exe}\n"));
        return false;
    };
    // 两个管道各一个线程读（读满了子进程会卡住）；读到的放进 Capture，这里数标准输出的行
    var out = Capture{ .a };
    defer out.deinit();
    var err = Capture{ .a };
    defer err.deinit();
    var t1 = thread.spawn(a, .{ .name = "hot-stdout" }, Capture.drain, .{ &out, child.stdout.! }) catch null;
    var t2 = thread.spawn(a, .{ .name = "hot-stderr" }, Capture.drain, .{ &err, child.stderr.! }) catch null;
    var edits: usize = 0;
    var code: i32 = 0;
    var timed_out = false;
    const t0 = time.Instant.now();
    while (true) {
        if (child.try_wait()) |rc| {
            code = rc as i32;
            break;
        }
        if (t0.elapsed().ms() > 120000) {
            child.kill(blk);
            code = child.wait(blk) as i32;
            timed_out = true;
            break;
        }
        blk.sleep(.from_ms(50)) catch {};
        if (edits == sp.hot_edits.items.len or out.lines() <= edits) continue; // 程序还没多打一行
        text = apply_edit(al, text, sp.hot_edits.items[edits]);
        edits += 1;
        io.write_atomic(blk, al, copy, text) catch {};
    }
    if (t1) |*t| t.join();
    if (t2) |*t| t.join();
    blk.close(child.stdout.!);
    blk.close(child.stderr.!);
    const got = fmt.alloc_print(al, $"{out.text()}{err.text()}");
    var ok = true;
    if (code != sp.exit_code as i32 or timed_out) {
        ok = false;
        why.append_slice(
            al,
            fmt.alloc_print(
                al,
                $"  hot: exit code {code}, want {sp.exit_code}{if (timed_out) " (timed out after 2 minutes)" else ""}\n"
            )
        );
    }
    return right_text(al, sp, "hot", got, why, ok);
}

// 改一处：第一个不在 // #hot 那几行里的“旧”
fn apply_edit(al: mem.Allocator, text: []const u8, e: [2][]const u8) []const u8 {
    var from: usize = 0;
    while (text[from..].index_of(e[0])) |rel| {
        const at = from + rel;
        var bol = at;
        while (bol > 0 and text[bol - 1] != '\n') bol -= 1;
        if (text[bol..at].index_of("// #hot") == null)
            return fmt.alloc_print(al, $"{text[0..at]}{e[1]}{text[at + e[0].len ..]}");
        from = at + 1;
    }
    return text;
}

// 一个管道读到的东西（读的线程写、等的线程看）
const Capture = struct {
    a: mem.Allocator,
    mu: sync.Mutex = .{},
    buf: RawList(u8) = .{},

    fn drain(self: *Capture, f: io.File) void {
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = f.read(io.blocking(), &chunk) catch return;
            if (n == 0) return;
            var g = self.mu.lock();
            self.buf.append_slice(self.a, chunk[0..n]);
            g.deinit();
        }
    }

    fn lines(self: *Capture) usize {
        var g = self.mu.lock();
        defer g.deinit();
        var n: usize = 0;
        for ch in self.buf.items {
            if (ch == '\n') n += 1;
        }
        return n;
    }

    fn text(self: *Capture) []const u8 {
        return self.buf.items; // 读的线程都 join 了以后才调
    }

    fn deinit(self: *Capture) void {
        self.buf.deinit(self.a);
    }
};

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "外部运行器按秒读进程上限，无效输入仍保留宿主的保护时限" {
    try #expect(runner_timeout(null) == 60 and runner_timeout("0") == 60);
    try #expect(runner_timeout("-1") == 60 and runner_timeout("abc") == 60);
    try #expect(runner_timeout("1") == 1 and runner_timeout("600") == 600);
}

@tag(.slow, .serial) // 全部用例（lex / syntax / sema / run）都编、都跑：几分钟；改了检查器、生成或者驱动时跑 basalt test selfhost/driver --slow -- "用例语料"
test "自举的用例语料：tests/cases 全过（同 basalt test-cases）" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const dir = toolchain.compiler_dir(al);
    if (dir == null) return; // 不经 basalt 跑时没有
    const tc = toolchain.find(al, dir) ?? return error.not_found;
    const repo = io.path.parent(tc.runtime); // runtime/ 的上一层是仓库
    // 在仓库根目录跑：panic 打出的位置、调试信息里的文件名照它，期望写的是 tests/cases/run/…
    const here = io.path.normalize(al, process.cwd(al) catch ".").!;
    if (here != io.path.normalize(al, repo).!) return; // 不在仓库根目录：跳过
    var files: RawList([]const u8) = .{};
    defer files.deinit(al);
    collect_cases(al, "tests/cases", &files);
    files.items.sort();
    var every = TagFilter{ .all = true }; // 连 slow 的一起
    defer every.deinit(al);
    const cfg = Config{ .by_tag = &every };
    const t = run_all(a, "tests/cases", files.items, &cfg);
    io.println($"selfhost test-cases: {t.passed} passed, {t.failed} failed, {t.skipped} skipped");
    try #expect(t.failed == 0);
}

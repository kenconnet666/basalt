//*
basalt bench 的运行器（docs/build.md 第 3 节）：生成的 main 调这里导出的 bs_bench_main（basalt bench 的构建自动读进来）。

统计（自己定的，思路同 Criterion、Google Benchmark）：先跑一遍预热（返回了错误就算失败）；再一批批加倍估出一次多久，
按它定每个样本跑几次（一个样本约占时间预算的 1/50）；采样到用完预算（至少 10 个、至多 100 个样本；一次就很慢的至少 3 个）。
打中位数和离散（中位数绝对偏差 MAD 占中位数的比例）、平均、最快、样本数 × 每个样本的次数、离群的个数（四分位距 1.5 倍以外）。

基线：每次的结果按名字合进 <目录>/last.json，下一次和它比（--bench-dir= 给目录，basalt bench 给的是 <输出目录>/bench）；
--save=名字 另外合进 <名字>.json，--baseline=名字 改和那份比。中位数的变化不超过噪声（两边的离散之和，至少 2%）时说没变，
不然打快了 / 慢了多少。--time=秒 是每个的预算（默认 0.5，也能用 BASALT_BENCH_TIME），--format=json 每个打一行 JSON；
按名字片段和标签（--tags=，std.core.test_tags）选，同测试。
*//

import std.core.mem;
import std.core.time.{monotonic_ns};
import std.io;
import std.io.process;
import std.core.c;
import std.core.fmt;
import std.core.json;
import std.core.collections.{List, RawList};
import std.core.sort;
import .test_case.{Test, selected, Options};
import std.diag.testing.test_tags.{TagFilter};

// 一个基准的结果（也是基线文件里的一项）；时间都是一次多少纳秒
pub const Result = struct {
    name: []const u8,
    median: f64,
    mad: f64, // 中位数绝对偏差
    mean: f64,
    min: f64,
    samples: u32,
    runs: u64, // 每个样本跑几次
    outliers: u32,
};

const Baseline = struct {
    benches: []Result = &.{},
};

const Bench = *fn () !void;

// 生成的 main 调的：benches 是基准表，error_names 是按编号排的错误名
export fn bs_bench_main(
    benches: [*]const Test, count: u32, argc: i32, argv: [*]const [*:0]const u8, error_names: [*]const [*:0]const u8
) i32 {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const al = arena.allocator();
    var budget_s: f64 = 0.5;
    if (process.env_var(al, "BASALT_BENCH_TIME") catch null) |s| budget_s = fmt.parse_float(f64, s) catch budget_s;
    var dir: []const u8 = "basalt-out/bench";
    var save: ?[]const u8 = null;
    var against: []const u8 = "last";
    var json_out = false;
    var by_tag = TagFilter{};
    defer by_tag.deinit(al);
    var filters = List([]const u8).init(al);
    defer filters.deinit();
    var options = Options.init(al, argc, argv) catch return 1;
    defer options.deinit(al);
    while (options.next()) |arg| { // 选项以 -- 开头，别的是名字片段
        if (arg.starts_with("--time=")) {
            budget_s = fmt.parse_float(f64, arg["--time=".len..]) catch budget_s;
        } else if (arg.starts_with("--bench-dir=")) {
            dir = arg["--bench-dir=".len..];
        } else if (arg.starts_with("--save=")) {
            save = arg["--save=".len..];
        } else if (arg.starts_with("--baseline=")) {
            against = arg["--baseline=".len..];
        } else if (arg == "--format=json") {
            json_out = true;
        } else if (by_tag.arg(al, arg)) { // --tags=…、--slow（同测试）
        } else if (!arg.starts_with("--")) {
            filters.push(arg);
        }
    }
    if (!(budget_s > 0)) budget_s = 0.5;
    const budget = (budget_s * 1e9) as u64;
    const old = read_baseline(al, dir, against);
    if (old.len == 0 and against != "last")
        io.println($"no baseline '{against}' in {dir} yet (save one with --save={against})");
    var results = List(Result).init(al);
    defer results.deinit();
    var failed = false;
    for i in [0..count) {
        const t = &benches[i];
        const name = c.span(t.name);
        if (!selected(name, filters.items) or !by_tag.selects(c.span(t.tags))) continue;
        const f = t.run.! as Bench;
        f() catch |e| { // 预热
            io.println($"FAIL {name}  ({c.span(t.file)}:{t.line})");
            io.println($"  returned error.{c.span(error_names[#error_code(e)])}");
            failed = true;
            continue;
        };
        const r = measure(al, name, f, budget);
        results.push(r);
        report(al, &r, find(old, name), against, json_out);
    }
    if (results.items.len == 0 and !failed and !json_out) io.println(
        if (count == 0) "no benchmarks here: 'bench \"name\" { … }' is one" else "no benchmark has that in its name"
    );
    if (results.items.len > 0) {
        write_baseline(al, dir, "last", results.items);
        if (save) |s| write_baseline(al, dir, s, results.items);
    }
    return if (failed) 1 else 0;
}

// 采样：先估一次多久，再定每个样本跑几次
fn measure(al: mem.Allocator, name: []const u8, f: Bench, budget: u64) Result {
    var runs: u64 = 0;
    var spent: u64 = 0;
    var batch: u64 = 1;
    while (spent < #min(budget / 10, 1_000_000)) : (batch *= 2) { // 估到至少 1 ms（或者预算的 1/10）
        spent += time(f, batch);
        runs += batch;
        if (batch > (1 as u64) << 40) break;
    }
    const per = (spent as f64) / (runs as f64);
    const each = #max((((budget as f64) / 50.0) / #max(per, 1.0)) as u64, 1);
    var xs = List(f64).init(al);
    defer xs.deinit();
    var total: u64 = 0;
    while (xs.items.len < 100 and (total < budget or xs.items.len < 10)) {
        if (xs.items.len >= 3 and total >= 5 * budget) break; // 一次就很慢的：有 3 个就停
        const dt = time(f, each);
        total += dt;
        xs.push((dt as f64) / (each as f64));
    }
    return stats(al, name, xs.items, each);
}

// 连着跑 n 次的纳秒数（返回的错误不管：预热时查过了）
fn time(f: Bench, n: u64) u64 {
    const t0 = monotonic_ns();
    var k: u64 = 0;
    while (k < n) : (k += 1) f() catch {};
    return monotonic_ns() - t0;
}

fn stats(al: mem.Allocator, name: []const u8, xs: []f64, each: u64) Result {
    sort.sort_by(al, xs, less);
    const n = xs.len;
    const med = quantile(xs, 0.5);
    const dev = mem.alloc(al, f64, n);
    var sum: f64 = 0;
    for x, i in xs, [0..) {
        dev[i] = #abs(x - med);
        sum += x;
    }
    sort.sort_by(al, dev, less);
    const q1 = quantile(xs, 0.25);
    const q3 = quantile(xs, 0.75);
    const fence = 1.5 * (q3 - q1);
    var outliers: u32 = 0;
    for x in xs {
        if (x < q1 - fence or x > q3 + fence) outliers += 1;
    }
    return .{
        .name = mem.dupe(al, u8, name),
        .median = med,
        .mad = quantile(dev, 0.5),
        .mean = sum / (n as f64),
        .min = xs[0],
        .samples = n as u32,
        .runs = each,
        .outliers
    };
}

fn less(x: *const f64, y: *const f64) bool {
    return x.* < y.*;
}

// 排好的样本的分位数（相邻两个按位置线性插）
fn quantile(sorted: []const f64, q: f64) f64 {
    const pos = q * ((sorted.len - 1) as f64);
    const lo = pos as usize;
    const hi = #min(lo + 1, sorted.len - 1);
    return sorted[lo] + (sorted[hi] - sorted[lo]) * (pos - (lo as f64));
}

fn report(al: mem.Allocator, r: *const Result, old: ?*const Result, against: []const u8, json_out: bool) void {
    if (json_out) {
        const w = io.stdout();
        w.write("{\"type\":\"bench\",\"name\":") catch {};
        json.write_string(w, r.name) catch {};
        w.print($",\"median_ns\":{r.median:.3},\"mad_ns\":{r.mad:.3},\"mean_ns\":{r.mean:.3},\"min_ns\":{r.min:.3},\"samples\":{r.samples},\"runs\":{r.runs},\"outliers\":{r.outliers}")
            catch {};
        if (old != null) w.print($",\"baseline\":\"{against}\",\"baseline_median_ns\":{old.median:.3}") catch {};
        w.write("}\n") catch {};
        return;
    }
    const outl = if (r.outliers == 0) ""
        else fmt.alloc_print(al, $", {r.outliers} outlier{if (r.outliers == 1) "" else "s"}");
    io.println($"{r.name}: {dur(al, r.median)} ±{pct(al, r.mad / r.median)} (mean {dur(al, r.mean)}, min {dur(al, r.min)}; {r.samples} samples × {r.runs} runs{outl})");
    const o = old ?? return;
    const change = (r.median - o.median) / o.median;
    const noise = #max(0.02, r.mad / r.median + o.mad / o.median);
    if (#abs(change) <= noise) {
        io.println($"  vs {against}: no change ({dur(al, o.median)} → {dur(al, r.median)}, within ±{pct(al, noise)} noise)");
    } else {
        io.println($"  vs {against}: {pct(al, #abs(change))} {if (change < 0) "faster" else "slower"} ({dur(al, o.median)} → {dur(al, r.median)})");
    }
}

// 时间写成合适的单位
fn dur(al: mem.Allocator, ns: f64) []const u8 {
    if (ns < 1e3) return fmt.alloc_print(al, $"{ns:.1} ns");
    if (ns < 1e6) return fmt.alloc_print(al, $"{ns / 1e3:.2} us");
    if (ns < 1e9) return fmt.alloc_print(al, $"{ns / 1e6:.2} ms");
    return fmt.alloc_print(al, $"{ns / 1e9:.3} s");
}

fn pct(al: mem.Allocator, x: f64) []const u8 {
    return fmt.alloc_print(al, $"{x * 100:.1}%");
}

fn find(xs: []const Result, name: []const u8) ?*const Result {
    for *x in xs {
        if (x.name == name) return x;
    }
    return null;
}

// <目录>/<名字>.json 里的结果；没有、读不了是空的
fn read_baseline(al: mem.Allocator, dir: []const u8, name: []const u8) []Result {
    const text = io.read_file(io.blocking(), al, fmt.alloc_print(al, $"{dir}/{name}.json")) catch return &.{};
    const b = json.parse(Baseline, al, text, .{}) catch return &.{};
    return b.benches;
}

// 这次的结果按名字合进 <目录>/<名字>.json（别的基准的照留）
fn write_baseline(al: mem.Allocator, dir: []const u8, name: []const u8, now: []const Result) void {
    var all = List(Result).init(al);
    defer all.deinit();
    for x in read_baseline(al, dir, name) {
        if (find(now, x.name) == null) all.push(x);
    }
    all.append_slice(now);
    var out: RawList(u8) = .{};
    defer out.deinit(al);
    var lw = io.ListWriter{ .list = &out, .a = al };
    json.write(lw.writer(), Baseline{ .benches = all.items }) catch return;
    const fsio = io.blocking();
    fsio.make_path(dir) catch {};
    const path = fmt.alloc_print(al, $"{dir}/{name}.json");
    io.write_atomic(fsio, al, path, out.items) catch |e| io.println($"can't write {path}: {e}");
}

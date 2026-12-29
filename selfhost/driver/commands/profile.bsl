//*
basalt profile：时间花在哪。每毫秒看一眼正在跑的程序在执行什么（std/diag/debugger/profile.bsl），不用改它、不用重编，发布版一样。

    basalt profile app.bsl [-- 参数…]            // 按发布版编出来跑，从头采到它结束
    basalt profile 1234 [--seconds=10]          // 正在跑的进程
    basalt profile --run app.exe 参数…           // 起一个，从头采到它结束
    basalt profile … --self                     // 按函数自己花的排（默认连它调的一起算）
    basalt profile … --lines                    // 按源码的行
    basalt profile … --tree [--min=1]           // 从 main 往下的调用树，占不到 --min% 的不列
    basalt profile … --under=View.update        // 只看经过它的（名字里带这几个字的函数），百分比按这一部分算；--not=… 是经过它的不看
    basalt profile … --folded=out.txt           // 火焰图的数据（一行一个栈和次数）：speedscope、flamegraph.pl、inferno 都能打开
    basalt profile … --memory[=out.json]        // 顺带记内存：占用的线、占得最多的那一刻是谁要的（4 KB 以上的块）；IDE 的剖析那一页读它
    basalt profile … --cpuprofile=out.cpuprofile // 连时间一起：VS Code 直接打开（表和火焰图，点得到源码）、浏览器的开发者工具、speedscope

按 Ctrl+C 就停下采、把采到的报出来（起的程序在同一个终端里，也收到它）。
.cpuprofile 是 V8 的格式（自己定的：现成的工具最多；VS Code、浏览器都认）：调用树的节点、每次采样落在哪个节点、隔了多少微秒。几个线程的各在
自己名字的节点底下，没有线程在跑的那段是 (idle)。多写了一样别的工具不看的：节点的 lineTotals，这一行（连它调的一起）有几次。
*//
import std.io;
import std.io.process;
import std.core.mem;
import std.core.fmt;
import std.core.json;
import std.core.collections.{List, HashMap, RawList};
import std.diag.log;
import std.lsp;
import std.thread;
import std.thread.sync.{Event};
import std.core.time;
import std.diag.sym.frame.{Frame};
import std.diag.debugger;
import std.diag.debugger.{Debugger};
import std.diag.debugger.profile;
import std.diag.debugger.profile.{Profile};
import basalt.driver.build;
import .help;

const usage =
    \\usage: basalt profile [options] <file.bsl> [-- args...]     build it with --release and run it
    \\       basalt profile [options] --run <program> [args...]
    \\       basalt profile [options] <pid>
    \\options: --seconds=N (5; until it ends for a program it starts) --every=µs (1000) --self | --lines | --tree [--min=percent]
    \\         --under=function --not=function (only the stacks that go / don't go through it)
    \\         --top=N (40) --folded=file (stacks for a flame graph) --cpuprofile=file (VS Code, browser devtools, speedscope)
    \\         --memory[=file.json] (who held the memory when the program held the most of it) --size=file.json (as 'basalt size')
    \\Ctrl+C stops looking and prints what it has.
;

const View = enum { functions, own, lines, tree };
const Options = struct {
    pid: u32 = 0,
    run: []const []const u8 = &.{},
    source: []const u8 = "", // 编它再跑
    seconds: u32 = 0,
    every: u32 = 1000,
    view: View = .functions,
    min: f64 = 1,
    under: []const u8 = "",
    without: []const u8 = "",
    top: usize = 40,
    folded: []const u8 = "",
    cpuprofile: []const u8 = "",
    memory: ?[]const u8 = null, // 写到哪；空的是只报出来
    size: []const u8 = "", // 顺带写一份产物的大小（size.bsl）
};

pub fn profile_cmd(a: mem.Allocator, args: []const []const u8) u8 {
    var o = parse(args) ?? {
        io.eprintln(usage);
        return 1;
    };
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    if (o.source.len != 0) {
        build.add_toolchain_to_path(al);
        const r = build.build(a, o.source, .{ .release = true, .package_target = true });
        defer build.free_result(a, r);
        if (!r.ok) return 1;
        const argv = mem.alloc(al, []const u8, o.run.len + 1);
        argv[0] = mem.dupe(al, u8, r.exe);
        mem.copy_disjoint(argv[1..], o.run);
        o.run = argv;
    }
    const stop = process.catch_stop(); // Ctrl+C：停下来报，不是跟着死
    if (o.run.len == 0) return look(al, &o, o.pid, stop);
    if (!o.run[0].contains("/") and !o.run[0].contains("\\") and io.is_file(io.blocking(), o.run[0])) { // 当前文件夹里的：不写 ./ 也认
        const argv = mem.dupe(al, []const u8, o.run);
        argv[0] = fmt.alloc_print(al, $"./{o.run[0]}");
        o.run = argv;
    }
    var child = process.spawn(io.blocking(), .{ .argv = o.run }) catch |e| {
        log.err($"can't run {o.run[0]}: {#error_name(e)}");
        return 1;
    };
    const code = look(al, &o, child.id(), stop);
    if (stop.is_set() or o.seconds != 0) child.kill(io.blocking()); // 不采了：不等它自己结束
    _ = child.wait(io.blocking());
    if (o.size.len != 0)
        save_sizes(al, o.run[0], o.size) catch |e| log.err($"can't write {o.size}: {#error_name(e)}");
    return code;
}

fn parse(args: []const []const u8) ?Options {
    var o = Options{};
    for x, i in args, [0..) {
        if (x == "--run" or x == "--") {
            if ((x == "--") != (o.source.len != 0)) return null; // -- 后面是给源码编出来的程序的参数
            o.run = args[i + 1 ..];
            break;
        }
        if (number(x, "--seconds=")) |n| o.seconds = n
        else if (number(x, "--every=")) |n| o.every = #max(100, n)
        else if (x.strip_prefix("--min=")) |s| o.min = fmt.parse_float(f64, s) catch return wrong(x)
        else if (x.strip_prefix("--under=")) |s| o.under = s
        else if (x.strip_prefix("--not=")) |s| o.without = s
        else if (number(x, "--top=")) |n| o.top = n as usize
        else if (x.starts_with("--folded=")) o.folded = x["--folded=".len..]
        else if (x.starts_with("--cpuprofile=")) o.cpuprofile = x["--cpuprofile=".len..]
        else if (x == "--memory") o.memory = ""
        else if (x.starts_with("--memory=")) o.memory = x["--memory=".len..]
        else if (x.starts_with("--size=")) o.size = x["--size=".len..]
        else if (x.ends_with(".bsl")) o.source = x
        else if (x == "--self") o.view = .own
        else if (x == "--lines") o.view = .lines
        else if (x == "--tree") o.view = .tree
        else if (x == "--release") {} // 编的本来就是 --release
        else o.pid = fmt.parse_int(u32, x, 10) catch return wrong(x);
    }
    return if (o.pid == 0 and o.run.len == 0 and o.source.len == 0) null else o;
}

// 认不出来的选项，或者它的值不对：说是哪个
fn wrong(x: []const u8) ?Options {
    const key = x[0 .. x.index_of("=") ?? x.len];
    const near = switch (key) {
        "--time", "--duration", "--sec", "--for" => "--seconds",
        "--interval", "--rate", "--freq" => "--every",
        else => help.near_option(key, usage),
    };
    log.err($"don't understand '{x}'{if (near.len != 0) "; did you mean " else ""}{near}");
    return null;
}

fn number(x: []const u8, name: []const u8) ?u32 {
    if (!x.starts_with(name)) return null;
    return fmt.parse_int(u32, x[name.len..], 10) catch null;
}

fn look(a: mem.Allocator, o: *const Options, pid: u32, stop: *Event) u8 {
    var opened = debugger.observe(a, pid);
    for _ in [0..200) { // 刚起的：系统还在装它的模块，看不进去，等一等
        if (o.run.len == 0) break;
        if (opened) |_| break else |_| {}
        thread.sleep(time.Duration.from_ms(2));
        opened = debugger.observe(a, pid);
    }
    var d = opened catch |e| {
        log.err($"can't look into process {pid}: {#error_name(e)}");
        return 1;
    };
    defer d.deinit();
    const seconds: f64 = if (o.seconds != 0) o.seconds as f64 else if (o.run.len != 0) 1e6 else 5;
    var p = profile.record(&d, a, .{ .seconds, .every_us = o.every, .stop, .memory = o.memory != null }) catch |e| {
        log.err($"reading process {pid} failed: {#error_name(e)}");
        return 1;
    };
    defer p.deinit();
    if (o.memory) |path| {
        report_memory(a, &d, &p, path) catch |e| {
            log.err($"can't write {path}: {#error_name(e)}");
            return 1;
        };
    }
    if (p.stacks.items.len == 0) {
        io.println("no thread used the processor");
        return 0;
    }
    var names = Names{ .a, .d = &d, .p = &p };
    if (o.under.len != 0 or o.without.len != 0) {
        const all = p.stacks.items.len;
        @allow(.deinit) // 在区里
        var frames: RawList(*const Frame) = .{};
        p.stacks.retain(|s| => {
            names.stack(p.stack(s), &frames);
            const has: Fn([]const u8) bool = |word| => {
                for f in frames.items { if (f.func.contains(word)) return true; }
                return false;
            };
            return (o.under.len == 0 or has(o.under)) and (o.without.len == 0 or !has(o.without));
        });
        io.println($"{p.stacks.items.len} of {all} stacks are the ones asked for");
        if (p.stacks.items.len == 0) return 0;
    }
    io.println($"{p.stacks.items.len} stacks of running threads in {p.ms as f64 / 1000:.1} s ({p.rounds} looks)");
    switch (o.view) {
        .functions, .own, .lines => table(a, &p, &names, o),
        .tree => tree(a, &p, &names, o),
    }
    if (o.folded.len != 0) {
        write_folded(a, &p, &names, o.folded) catch |e| {
            log.err($"can't write {o.folded}: {#error_name(e)}");
            return 1;
        };
        io.println($"{o.folded}: open it at speedscope.app, or turn it into a flame graph with flamegraph.pl");
    }
    if (o.cpuprofile.len != 0) {
        write_cpuprofile(a, &p, &names, o.every, o.cpuprofile) catch |e| {
            log.err($"can't write {o.cpuprofile}: {#error_name(e)}");
            return 1;
        };
        io.println($"{o.cpuprofile}: open it in VS Code, in the browser's devtools or at speedscope.app");
    }
    return 0;
}

// --memory：占得最多的那一刻是谁要的；path 给了的写成 JSON
fn report_memory(a: mem.Allocator, d: *Debugger, p: *const Profile, path: []const u8) !void {
    const m = if (p.memory) |*x| x else return io.println("no record of its memory: not a basalt program with symbols");
    const best = m.best ?? return io.println("memory: no blocks of 4 KB and more to speak of");
    const v = try debugger.describe_heap(d, a, &best);
    const groups = grouped(a, &v, 5);
    groups.sort_by(|x, y| => x.live > y.live);
    io.println($"memory: {mb(best.held)} MB at the peak, {m.best_ms as f64 / 1000:.2} s in (blocks of 4 KB and more)");
    for *g in groups[0..#min(groups.len, 8)] {
        io.println($"{mb(g.live)} MB in {g.blocks} blocks");
        print_frames(a, g.frames);
    }
    if (path.len == 0) return;
    const line = mem.alloc(a, [2]u64, m.line.points.items.len);
    for *y, x in line, m.line.points.items { y.* = .{ x.ms, x.held }; }
    const sites = mem.alloc(a, SavedSite, v.sites.len);
    for *y, *x in sites, v.sites {
        const from = outside(a, x.frames);
        const frames = mem.alloc(a, SavedFrame, x.frames.len - from);
        for *g, *f in frames, x.frames[from..] {
            g.* = .{ .name = named(a, f) };
            if (f.loc) |*l| { g.file = l.file; g.line = l.line as u32; }
        }
        y.* = .{ .live = x.live, .blocks = x.blocks, .total = x.total, .frames };
    }
    @allow(.deinit) // 在区里
    var out: RawList(u8) = .{};
    var w = io.ListWriter{ .list = &out, .a };
    try json.write(w.writer(), SavedMemory{
        .ms = p.ms, .peak = .{ .ms = m.best_ms, .held = best.held, .missed = best.missed }, .held = line, .sites
    });
    try io.write_file(io.blocking(), path, out.items);
}

const SavedFrame = struct { name: []const u8, file: []const u8 = "", line: u32 = 0 };
const SavedSite = struct { live: u64, blocks: u64, total: u64, frames: []const SavedFrame };
const SavedPeak = struct { ms: u64, held: u64, missed: u64 };
const SavedMemory = struct { ms: u64, peak: SavedPeak, held: []const [2]u64, sites: []const SavedSite };

// 一个地址是哪几个函数（内联的也各算一层，最里层在前）：每个地址只查一次
const Names = struct {
    a: mem.Allocator,
    d: *Debugger,
    p: *const Profile,
    known: HashMap(u64, []const Frame) = .{},

    fn of(self: *Names, pc: u64) []const Frame {
        if (self.known.get(pc)) |x| return x;
        @allow(.deinit) // 在区里
        var frames: RawList(Frame) = .{};
        if (self.p.exports.get(pc)) |name| {
            if (name.len != 0) frames.push(self.a, .{ .func = name });
        } else self.d.frames_of(self.a, pc, &frames);
        if (frames.items.len == 0) frames.push(self.a, .{ .func = fmt.alloc_print(self.a, $"0x{pc:x}") });
        self.known.put(self.a, pc, frames.items);
        return frames.items;
    }

    // 一个栈，最里层在前；外层的地址是返回地址，退一字节才在调用的那一行上
    fn stack(self: *Names, pcs: []const u64, out: *RawList(*const Frame)) void {
        out.clear();
        for pc, i in pcs, [0..) { for *f in self.of(if (i == 0) pc else pc - 1) { out.push(self.a, f); } }
    }
};

const Row = struct { name: []const u8, own: u32 = 0, total: u32 = 0, last: u32 = 0 };

fn table(@arena a: mem.Allocator, p: *const Profile, names: *Names, o: *const Options) void {
    var rows: HashMap([]const u8, *Row) = .{};
    var list = List(*Row).init(a);
    @allow(.deinit)
    var frames: RawList(*const Frame) = .{};
    for s, turn in p.stacks.items, [1..) {
        names.stack(p.stack(s), &frames);
        for f, i in frames.items, [0..) {
            const name = if (o.view != .lines) f.func
                else if (f.file.len == 0) f.func
                else fmt.alloc_print(a, $"{f.file}:{f.line}  {f.func}");
            const row = rows.get(name) ?? added(a, name, &rows, &list);
            if (i == 0) row.own += 1;
            if (row.last != turn as u32) row.total += 1; // 递归的一个栈里算一次
            row.last = turn as u32;
        }
    }
    if (o.view == .functions)
        list.items.sort_by(|x, y| => x.*.total > y.*.total or (x.*.total == y.*.total and x.*.own > y.*.own))
    else list.items.sort_by(|x, y| => x.*.own > y.*.own or (x.*.own == y.*.own and x.*.total > y.*.total));
    const all = p.stacks.items.len as f64;
    io.println(if (o.view == .lines) "  self   total  line" else "  self   total  function");
    for r in list.items[0..#min(list.items.len, o.top)] {
        io.println($"{r.own as f64 / all * 100:5.1}%  {r.total as f64 / all * 100:5.1}%  {r.name}");
    }
}

fn added(a: mem.Allocator, name: []const u8, rows: *HashMap([]const u8, *Row), list: *List(*Row)) *Row {
    const r = mem.create(a, Row);
    r.* = .{ .name };
    rows.put(a, name, r);
    list.push(r);
    return r;
}

const LineHits = struct { line: u32, own: u32 = 0, total: u32 = 0 };

const Node = struct {
    name: []const u8, file: []const u8 = "", id: u32 = 0, own: u32 = 0, total: u32 = 0, kids: RawList(*Node) = .{},
    lines: RawList(LineHits) = .{}, // 在它里面执行到（或者从哪几行调出去）的行

    fn on_line(n: *Node, a: mem.Allocator, line: u32, own: bool) void {
        for *x in n.lines.items {
            if (x.line != line) continue;
            x.total += 1;
            if (own) x.own += 1;
            return;
        }
        n.lines.push(a, .{ .line, .own = if (own) 1 else 0, .total = 1 });
    }
};

// 所有的栈合成一棵调用树；threads：几个线程的各在自己的节点底下。leaves 是每次采样落在的节点
fn grow(a: mem.Allocator, p: *const Profile, names: *Names, threads: bool, leaves: []*Node) *Node {
    const root = mem.create(a, Node);
    root.* = .{ .name = "(root)", .id = 1 };
    var count: u32 = 1;
    @allow(.deinit) // 在区里
    var frames: RawList(*const Frame) = .{};
    for s, *leaf in p.stacks.items, leaves {
        names.stack(p.stack(s), &frames);
        var at = root;
        at.total += 1;
        if (threads and p.names.count > 1) {
            const name = p.names.get(s.tid) ?? "";
            const shown = if (name.len != 0) name
                else if (s.tid == p.stacks.items[0].tid) "main thread" else fmt.alloc_print(a, $"thread {s.tid}");
            at = kid(a, at, shown, "", &count);
            at.total += 1;
        }
        var i = frames.items.len;
        while (i > 0) {
            i -= 1;
            const f = frames.items[i];
            at = kid(a, at, f.func, f.file, &count);
            at.total += 1;
            if (f.line != 0) at.on_line(a, f.line, i == 0);
        }
        at.own += 1;
        leaf.* = at;
    }
    return root;
}

fn tree(a: mem.Allocator, p: *const Profile, names: *Names, o: *const Options) void {
    const root = grow(a, p, names, false, mem.alloc(a, *Node, p.stacks.items.len));
    io.println(" total    self");
    show(root, root.total, 0, o.min);
}

fn kid(a: mem.Allocator, n: *Node, name: []const u8, file: []const u8, count: *u32) *Node {
    for k in n.kids.items { if (k.name == name and k.file == file) return k; }
    const k = mem.create(a, Node);
    count.* += 1;
    k.* = .{ .name, .file, .id = count.* };
    n.kids.push(a, k);
    return k;
}

// 只有一个孩子、自己不花时间的一路连着写，不往右缩
fn show(n: *Node, all: u32, depth: u32, min: f64) void {
    n.kids.items.sort_by(|x, y| => x.*.total > y.*.total);
    var big: usize = 0;
    for k in n.kids.items { if (k.total as f64 * 100 >= all as f64 * min) big += 1; }
    for k in n.kids.items[0..big] {
        const indent = "                                                                                ";
        const shown = indent[0..#min(depth as usize * 2, indent.len)];
        io.println($"{k.total as f64 / all as f64 * 100:5.1}%  {k.own as f64 / all as f64 * 100:5.1}%  {shown}{k.name}");
        show(k, all, if (big > 1) depth + 1 else depth, min);
    }
}

// V8 的 .cpuprofile：字段名照它的（驼峰，行从 0 数）
const CallFrame = struct {
    function_name: []const u8,
    script_id: []const u8,
    url: []const u8,
    line_number: i64,
    column_number: i64
};
const Tick = struct { line: u32, ticks: u32 };
const Saved = struct {
    id: u32, call_frame: CallFrame, hit_count: u32, children: []const u32, position_ticks: []const Tick,
    line_totals: []const Tick
};
const CpuProfile = struct {
    nodes: []const Saved,
    start_time: u64,
    end_time: u64,
    samples: []const u32,
    time_deltas: []const u64
};

fn write_cpuprofile(@arena a: mem.Allocator, p: *const Profile, names: *Names, every_us: u32, path: []const u8) !void {
    const leaves = mem.alloc(a, *Node, p.stacks.items.len);
    const root = grow(a, p, names, true, leaves);
    var last: u32 = 1;
    for x in leaves { last = #max(last, x.id); }
    const idle = mem.create(a, Node);
    idle.* = .{ .name = "(idle)", .id = last + 1 };
    root.kids.push(a, idle);
    var samples: RawList(u32) = .{};
    var deltas: RawList(u64) = .{};
    var at: u64 = 0;
    const step: Fn(u32, u64) void = |id, t| => {
        samples.push(a, id);
        deltas.push(a, t - at);
        at = t;
    };
    for s, x in p.stacks.items, leaves {
        // 隔得久了：中间没有线程在跑
        if (s.at_us > at + every_us as u64 * 4) step(idle.id, if (samples.items.len == 0) 0 else at + every_us as u64);
        step(x.id, #max(at, s.at_us));
    }
    var nodes: RawList(Saved) = .{};
    save(a, root, &nodes);
    @allow(.deinit)
    var out: RawList(u8) = .{};
    var w = io.ListWriter{ .list = &out, .a };
    try json.write_with(w.writer(), CpuProfile{
        .nodes = nodes.items, .start_time = 0, .end_time = p.ms * 1000, .samples = samples.items,
        .time_deltas = deltas.items
    }, .{ .case = .camel });
    try io.write_file(io.blocking(), path, out.items);
}

fn save(a: mem.Allocator, n: *const Node, out: *RawList(Saved)) void {
    const kids = mem.alloc(a, u32, n.kids.items.len);
    for *id, k in kids, n.kids.items { id.* = k.id; }
    const own = mem.alloc(a, Tick, n.lines.items.len);
    const total = mem.alloc(a, Tick, n.lines.items.len);
    var most = LineHits{ .line = 1 }; // 点过去停在它里面最花时间的那一行：调试信息里没有函数从哪一行开始
    for x, i in n.lines.items, [0..) {
        own[i] = .{ .line = x.line, .ticks = x.own };
        total[i] = .{ .line = x.line, .ticks = x.total };
        if (x.total > most.total) most = x;
    }
    const url = if (n.file.len == 0) "" else lsp.path_to_uri(a, n.file) catch "";
    out.push(a, .{
        .id = n.id,
        .call_frame = .{
            .function_name = n.name, .script_id = "0", .url,
            .line_number = if (url.len == 0) -1 else most.line as i64 - 1,
            .column_number = if (url.len == 0) -1 else 0
        },
        .hit_count = n.own, .children = kids, .position_ticks = own, .line_totals = total
    });
    for k in n.kids.items { save(a, k, out); }
}

fn write_folded(@arena a: mem.Allocator, p: *const Profile, names: *Names, path: []const u8) !void {
    var counts: HashMap([]const u8, u32) = .{};
    @allow(.deinit)
    var frames: RawList(*const Frame) = .{};
    for s in p.stacks.items {
        names.stack(p.stack(s), &frames);
        var line: RawList(u8) = .{};
        var i = frames.items.len;
        while (i > 0) {
            i -= 1;
            for c in frames.items[i].func { line.push(a, if (c == ';') ',' else c); } // ; 是层和层的分隔
            if (i != 0) line.push(a, ';');
        }
        counts.get_or_put(a, line.items, 0).* += 1;
    }
    var out: RawList(u8) = .{};
    for e in counts { out.append_slice(a, fmt.alloc_print(a, $"{e.key} {e.value}\n")); }
    try io.write_file(io.blocking(), path, out.items);
}

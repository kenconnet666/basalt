//*
从外面看一个正在跑的进程，不停它、不当它的调试器——卡死了、内存一直涨时先看它在干什么：

    basalt stacks 1234                              // 现在每个线程的调用栈；一样的合在一起，忙的在前
    basalt stacks 1234 --samples=100 --every=10     // 隔 10 毫秒抓一次、抓 100 次：时间花在哪些函数上
    basalt heap 1234                                // 大块内存是哪里要的，占得多的在前（占到 256 MB 以后要的才有）
    basalt snapshot 1234 [x.dmp] [--full]           // 存一份转储（Windows）：线程和栈；--full 带上全部内存。写的时候它停一下
    basalt stacks x.dmp、basalt heap x.dmp          // 回头再看那份转储（heap 要 --full 存的）
*//
import std.io;
import std.core.mem;
import std.core.fmt;
import std.core.time;
import std.core.collections.{List, HashMap, RawList};
import std.diag.log;
import std.thread;
import std.diag.debugger;
import std.diag.minidump;
import std.diag.debugger.{Debugger, SourceFrame};

const Options = struct {
    pid: u32 = 0,
    file: []const u8 = "",
    full: bool = false,
    samples: u32 = 1,
    every: u32 = 10,
    depth: usize = 200,
    top: usize = 15
};

const usage =
    \\usage: basalt stacks <pid | file.dmp> [--samples=N] [--every=ms] [--depth=N]
    \\       basalt heap <pid | file.dmp> [--top=N] [--depth=N]    (stacks alike for N levels count as one; 5)
    \\       basalt snapshot <pid> [file.dmp] [--full]
;

pub fn inspect_cmd(a: mem.Allocator, what: []const u8, args: []const []const u8) u8 {
    const o = parse(what, args) ?? {
        io.eprintln(usage);
        return 1;
    };
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    if (what == "snapshot") return snapshot(arena.allocator(), &o);
    const opened = if (o.pid != 0) debugger.observe(arena.allocator(), o.pid)
        else debugger.open_dump(arena.allocator(), o.file);
    var d = opened catch |e| {
        log.err($"can't look into {target(arena.allocator(), &o)}: {#error_name(e)}");
        return 1;
    };
    defer d.deinit();
    const done = if (what == "heap") heap(&d, arena.allocator(), &o)
        else if (o.samples == 1 or o.pid == 0) once(&d, arena.allocator(), &o)
        else sample(&d, a, &o);
    done catch |e| {
        log.err($"reading {target(arena.allocator(), &o)} failed: {#error_name(e)}");
        return 1;
    };
    return 0;
}

fn parse(what: []const u8, args: []const []const u8) ?Options {
    var o = Options{};
    for x in args {
        if (number(x, "--samples=")) |n| o.samples = #max(1, n)
        else if (number(x, "--every=")) |n| o.every = n
        else if (number(x, "--depth=")) |n| o.depth = #max(1, n) as usize
        else if (number(x, "--top=")) |n| o.top = n as usize
        else if (x == "--full") o.full = true
        else if (x.starts_with("--")) return null
        else if (fmt.parse_int(u32, x, 10) catch null) |n| o.pid = n
        else o.file = x;
    }
    if (o.depth == 0) o.depth = if (what == "heap") 5 else 200;
    return if (o.pid == 0 and o.file.len == 0) null else o;
}

fn target(a: mem.Allocator, o: *const Options) []const u8 {
    return if (o.pid == 0) o.file else fmt.alloc_print(a, $"process {o.pid}");
}

fn snapshot(a: mem.Allocator, o: *const Options) u8 {
    if (o.pid == 0) {
        io.eprintln(usage);
        return 1;
    }
    const path = if (o.file.len != 0) o.file else fmt.alloc_print(a, $"basalt-{o.pid}.dmp");
    const n = minidump.write_process(a, o.pid, path, o.full) catch |e| {
        log.err($"can't write a snapshot of process {o.pid}: {#error_name(e)}");
        return 1;
    };
    const size = if (n < 1 << 20) fmt.alloc_print(a, $"{n / 1024} KB") else fmt.alloc_print(a, $"{mb(n)} MB");
    io.println($"{path}: {size} (basalt stacks {path}{if (o.full) ", basalt heap" else ""})");
    return 0;
}

fn number(x: []const u8, name: []const u8) ?u32 {
    if (!x.starts_with(name)) return null;
    return fmt.parse_int(u32, x[name.len..], 10) catch null;
}

fn once(d: *Debugger, a: mem.Allocator, o: *const Options) !void {
    const all = try debugger.thread_stacks(d, a, o.depth);
    const taken = mem.alloc(a, bool, all.len);
    taken.fill(false);
    while (true) {
        var top: ?usize = null; // 没打过的里面用处理器最多的
        for *t, i in all, [0..) { if (!taken[i] and (top == null or t.info.cpu > all[top].info.cpu)) top = i; }
        const at = top ?? return;
        const t = &all[at];
        taken[at] = true;
        var like: usize = 0;
        for *x, i in all, [0..) {
            if (taken[i] or !same(x.frames, t.frames)) continue;
            taken[i] = true;
            like += 1;
        }
        const name = if (t.info.name.len == 0) "" else fmt.alloc_print(a, $" {t.info.name}");
        const more = if (like == 0) "" else fmt.alloc_print(a, $" and {like} more threads with the same stack");
        const cpu = if (d.dump != null) "" else fmt.alloc_print(a, $", {t.info.cpu:.2} s cpu"); // 转储里没记
        io.println($"thread {t.info.tid}{name}{cpu}{more}");
        print_frames(a, t.frames);
    }
}

fn print_frames(a: mem.Allocator, frames: []const SourceFrame) void {
    for *f, i in frames, [0..) { io.println($"  #{i} {named(a, f)}{place(a, f)}"); }
    io.println("");
}

fn heap(d: *Debugger, a: mem.Allocator, o: *const Options) !void {
    const h = debugger.heap_sites(d, a) catch |e| {
        if (d.dump != null)
            return io.println("the dump doesn't have it: save it with --full (or the program isn't basalt, or has no symbols)");
        if (e != error.not_found) return e;
        return io.println("no record of its memory: not a basalt program with symbols, or one built by another version");
    };
    io.println($"{mb(h.held)} MB held in blocks of 4 KB and more; the call stacks are recorded once that passes {mb(h.from)} MB");
    if (h.missed != 0) io.println($"{mb(h.missed)} MB came from too many different places to record");
    io.println("");
    // 往上数 depth 层一样的合在一起
    @allow(.deinit) // 在区里
    var groups = List(debugger.HeapSite).init(a);
    @allow(.deinit)
    var by_key: HashMap([]const u8, usize) = .{};
    for *s in h.sites {
        var from: usize = 0; // 开头几层是分配器、列表这些自己
        while (from + 1 < s.frames.len and in_allocator(named(a, &s.frames[from]))) from += 1;
        const shown = s.frames[from..#min(s.frames.len, from + o.depth)];
        @allow(.deinit)
        var key: RawList(u8) = .{};
        for *f in shown {
            key.append_slice(a, named(a, f));
            key.append_slice(a, place(a, f));
        }
        if (by_key.get(key.items)) |at| {
            const g = &groups.items[at];
            g.live += s.live;
            g.blocks += s.blocks;
            g.total += s.total;
            continue;
        }
        by_key.put(a, key.items, groups.items.len);
        groups.push(.{ .live = s.live, .blocks = s.blocks, .total = s.total, .frames = shown });
    }
    groups.items.sort_by(|x, y| => x.live > y.live);
    for *g in groups.items[0..#min(groups.items.len, o.top)] {
        io.println($"{mb(g.live)} MB in {g.blocks} blocks ({mb(g.total)} MB asked for in all)");
        print_frames(a, g.frames);
    }
}

fn in_allocator(name: []const u8) bool {
    const inside = [_][]const u8{
        "std.core.mem.", "std.heap.", "std.core.collections.", "std.core.io.", "std.core.fmt.", "std.diag.runtime.",
        "bs_"
    };
    for x in inside { if (name.starts_with(x)) return true; }
    return name == "alloc_print" or name == "try_alloc_print";
}

fn mb(n: u64) f64 {
    return #round(n as f64 / 104857.6) / 10;
}

fn same(x: []const SourceFrame, y: []const SourceFrame) bool {
    if (x.len != y.len) return false;
    for *f, *g in x, y { if (f.state.pc != g.state.pc) return false; }
    return true;
}

fn named(a: mem.Allocator, f: *const SourceFrame) []const u8 {
    if (f.loc) |*l| if (l.func.len != 0) return l.func;
    return fmt.alloc_print(a, $"0x{f.state.pc:x}");
}

fn place(a: mem.Allocator, f: *const SourceFrame) []const u8 {
    if (f.loc) |*l| if (l.file.len != 0) return fmt.alloc_print(a, $"  {l.file}:{l.line}");
    return "";
}

const Tally = struct { self: u32 = 0, total: u32 = 0 };

// 抓很多次：只算这段时间里用过处理器的线程
fn sample(d: *Debugger, a: mem.Allocator, o: *const Options) !void {
    var keep = mem.Arena.init(a); // 函数名
    defer keep.deinit();
    const k = keep.allocator();
    @allow(.deinit) // 在区里
    var tally: HashMap([]const u8, Tally) = .{};
    @allow(.deinit)
    var first: HashMap(u32, f64) = .{};
    var each = mem.Arena.init(a); // 一次的
    defer each.deinit();
    var busy: u32 = 0;
    for turn in [0..o.samples) {
        each.reset();
        const t = each.allocator();
        for *s in try debugger.thread_stacks(d, t, o.depth) {
            const before = first.get(s.info.tid) ?? s.info.cpu;
            if (turn == 0) first.put(k, s.info.tid, s.info.cpu);
            if (s.info.cpu <= before or s.frames.len == 0) continue; // 开始以来一直闲着
            busy += 1;
            @allow(.deinit)
            var seen: RawList([]const u8) = .{};
            for *f, i in s.frames, [0..) {
                const name = named(t, f);
                if (!tally.contains(name)) tally.put(k, mem.dupe(k, u8, name), .{});
                const own = tally.get_ptr(name).!;
                if (i == 0) own.self += 1;
                if (!seen.items.contains(name)) own.total += 1; // 递归的算一次
                seen.push(t, name);
            }
        }
        if (turn + 1 < o.samples) thread.sleep(time.Duration.from_ms(o.every));
    }
    if (busy == 0) return io.println("no thread used the processor");
    @allow(.deinit) // 在区里
    var rows = List(Row).init(k);
    for e in tally { rows.push(.{ .name = e.key, .n = e.value }); }
    rows.items.sort_by(|x, y| => x.n.total > y.n.total or (x.n.total == y.n.total and x.n.self > y.n.self));
    io.println($"{busy} stacks of busy threads in {o.samples} samples\n total   self  function");
    for *r in rows.items[0..#min(rows.items.len, 60)] {
        io.println($"{r.n.total as f64 / busy as f64 * 100:5.1}% {r.n.self as f64 / busy as f64 * 100:5.1}%  {r.name}");
    }
}

const Row = struct { name: []const u8, n: Tally };

//*
从外面看一个正在跑的进程，不停它、不当它的调试器——卡死了、内存一直涨时先看它在干什么（时间花在哪看 profile.bsl）：

    basalt stacks 1234                              // 现在每个线程、每个停着的协程的调用栈；一样的合在一起，忙的在前
    basalt stacks 1234 --locals                     // 每一层的形参和局部变量也打出来；发布版里优化掉的写 <optimized out>
    basalt print 1234 counter app.config.port       // 全局变量现在的值；加 --frame=3 看那一层的局部变量（--thread=号 换线程）
    basalt heap 1234                                // 大块内存是哪里要的，占得多的在前（占到 256 MB 以后要的才有）
    basalt heap 1234 --record                       // 还没到 256 MB 的程序：从现在起就记
    basalt heap 1234 --over=30                      // 隔 30 秒看两次，涨得多的在前：找谁在漏
    basalt heap new.dmp --since=old.dmp             // 两份转储之间涨了多少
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
    depth: usize = 0, // 0：按命令的默认
    top: usize = 0, // 0：按命令的默认
    locals: bool = false,
    record: bool = false,
    over: u32 = 0, // 秒
    since: []const u8 = "",
    thread: u32 = 0,
    frame: ?u32 = null,
    exprs: []const []const u8 = &.{} // print 的：从第一个式子起的参数，里面 -- 开头的不算
};

const usage =
    \\usage: basalt stacks <pid | file.dmp> [--depth=N] [--locals]
    \\       basalt print <pid | file.dmp> <expression>... [--thread=ID] [--frame=N]
    \\       basalt heap <pid | file.dmp> [--over=seconds | --since=file.dmp | --record] [--top=N] [--depth=N]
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
    const done = if (what == "print") print_values(&d, arena.allocator(), &o)
        else if (what == "heap") heap(&d, arena.allocator(), &o)
        else if (o.locals) with_locals(&d, arena.allocator(), &o)
        else once(&d, arena.allocator(), &o);
    if (what == "stacks" and !o.locals) coroutines(&d, arena.allocator(), &o) catch {};
    done catch |e| {
        log.err($"reading {target(arena.allocator(), &o)} failed: {#error_name(e)}");
        return 1;
    };
    return 0;
}

fn parse(what: []const u8, args: []const []const u8) ?Options {
    var o = Options{};
    for x, i in args, [0..) {
        if (number(x, "--depth=")) |n| o.depth = #max(1, n) as usize
        else if (number(x, "--top=")) |n| o.top = n as usize
        else if (number(x, "--over=")) |n| o.over = n
        else if (number(x, "--thread=")) |n| o.thread = n
        else if (number(x, "--frame=")) |n| o.frame = n
        else if (x.starts_with("--since=")) o.since = x["--since=".len..]
        else if (x == "--locals") o.locals = true
        else if (x == "--record") o.record = true
        else if (x == "--full") o.full = true
        else if (x.starts_with("--")) return null
        else if (what == "print" and (o.pid != 0 or o.file.len != 0)) {
            if (o.exprs.len == 0) o.exprs = args[i..];
        } else if (fmt.parse_int(u32, x, 10) catch null) |n| o.pid = n
        else o.file = x;
    }
    if (o.top == 0) o.top = 15;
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
    // 停着的协程（写服务的一个连接一个）的栈也带上：花名册在哪要按符号找
    var fibers: u64 = 0;
    if (!o.full) if (debugger.observe(a, o.pid)) |seen| {
        var d = seen;
        fibers = debugger.roster_of(&d);
        d.deinit();
    } else |_| {};
    const n = minidump.write_process(a, o.pid, path, o.full, fibers as usize) catch |e| {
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

// 停着的协程：停在一样的地方的一起
fn coroutines(d: *Debugger, a: mem.Allocator, o: *const Options) !void {
    for *s in try debugger.fiber_stacks(d, a, o.depth) {
        const many = if (s.count == 1) "1 coroutine" else fmt.alloc_print(a, $"{s.count} coroutines");
        io.println($"{many} {if (s.started) "waiting" else "not started yet"}");
        print_frames(a, s.frames);
    }
}

pub fn print_frames(a: mem.Allocator, frames: []const SourceFrame) void {
    for *f, i in frames, [0..) { io.println($"  #{i} {named(a, f)}{place(a, f)}"); }
    io.println("");
}

// --locals：每个线程、每一层的变量
fn with_locals(d: *Debugger, a: mem.Allocator, o: *const Options) !void {
    for tid in try debugger.thread_ids(d, a) {
        if (o.thread != 0 and tid != o.thread) continue;
        const t = debugger.thread_locals(d, a, tid, o.depth) catch continue;
        io.println($"thread {tid}{if (t.info.name.len == 0) "" else " "}{t.info.name}");
        for *f, i in t.frames, [0..) {
            io.println($"  #{i} {named(a, f)}{place(a, f)}");
            for *v in t.locals[i] { io.println($"       {v.name}: {v.type_name} = {v.text}"); }
        }
        io.println("");
    }
}

// 全局变量，或者一层的局部变量（没写 --thread 就找第一个有这一层的线程）
fn print_values(d: *Debugger, a: mem.Allocator, o: *const Options) !void {
    if (o.exprs.len == 0) return io.eprintln(usage);
    var vars: []const debugger.LocalValue = &.{};
    if (o.frame) |n| {
        for tid in try debugger.thread_ids(d, a) {
            if (o.thread != 0 and tid != o.thread) continue;
            const t = debugger.thread_locals(d, a, tid, 200) catch continue;
            if (n as usize >= t.locals.len) continue;
            io.println($"thread {tid}, frame #{n} {named(a, &t.frames[n as usize])}");
            vars = t.locals[n as usize];
            break;
        }
    }
    for x in o.exprs {
        if (x.starts_with("--")) continue; // 写在式子后面的选项
        if (d.expression(a, vars, x)) |v| io.println($"{x}: {v.type_name} = {v.text}")
        else |e| {
            const why = if (e == error.not_found) "no such variable here (or the optimizer removed it)"
                else #error_name(e);
            io.println($"{x}: {why}");
        }
    }
}

fn heap(d: *Debugger, a: mem.Allocator, o: *const Options) !void {
    if (o.record) {
        start_record(d) catch |e| return if (e == error.not_found) no_record(d) else e;
        return io.println("from now on it records who asks for each block of 4 KB and more: run 'basalt heap' again in a while");
    }
    const now = debugger.heap_sites(d, a) catch |e| return if (d.dump != null or e == error.not_found) no_record(d)
        else e;
    if (o.since.len != 0) {
        var old = try debugger.open_dump(a, o.since);
        defer old.deinit();
        const before = debugger.heap_sites(&old, a) catch return no_record(&old);
        return growth(a, &before, &now, o);
    }
    if (o.over != 0) {
        thread.sleep(time.Duration.from_ms(o.over as u64 * 1000));
        const later = try debugger.heap_sites(d, a);
        return growth(a, &now, &later, o);
    }
    io.println($"{mb(now.held)} MB held in blocks of 4 KB and more; the call stacks are recorded once that passes {mb(now.from)} MB");
    if (now.missed != 0) io.println($"{mb(now.missed)} MB came from too many different places to record");
    if (now.sites.len == 0 and d.dump == null)
        io.println("nothing recorded yet: 'basalt heap <pid> --record' starts it now");
    io.println("");
    const groups = grouped(a, &now, o.depth);
    groups.sort_by(|x, y| => x.live > y.live);
    for *g in groups[0..#min(groups.len, o.top)] {
        io.println($"{mb(g.live)} MB in {g.blocks} blocks ({mb(g.total)} MB asked for in all)");
        print_frames(a, g.frames);
    }
}

fn start_record(d: *Debugger) !void {
    try (try debugger.HeapWatch.open(d)).record(1);
}

fn no_record(d: *const Debugger) void {
    if (d.dump != null)
        io.println("the dump doesn't have it: save it with --full (or the program isn't basalt, or has no symbols)")
    else io.println("no record of its memory: not a basalt program with symbols, or one built by another version");
}

// 两个时刻之间：涨得多的在前，没涨的不列
fn growth(a: mem.Allocator, before: *const debugger.HeapView, now: *const debugger.HeapView, o: *const Options) void {
    io.println($"{mb(before.held)} MB held before, {mb(now.held)} MB now");
    io.println("");
    @allow(.deinit) // 在区里
    var was: HashMap([]const u8, Group) = .{};
    for g in grouped(a, before, o.depth) { was.put(a, g.key, g); }
    const groups = grouped(a, now, o.depth);
    for *g in groups { g.grew = g.live as i64 - (if (was.get(g.key)) |x| x.live as i64 else 0); }
    groups.sort_by(|x, y| => x.grew > y.grew);
    var shown: usize = 0;
    for *g in groups {
        if (g.grew < 52429 or shown == o.top) break; // 不到 0.05 MB 的不说
        shown += 1;
        io.println($"+{mb(g.grew as u64)} MB, now {mb(g.live)} MB in {g.blocks} blocks");
        print_frames(a, g.frames);
    }
    if (shown == 0) io.println("nothing recorded grew");
}

/// 一处要内存的：调用栈前几层一样的合在一起
pub const Group = struct {
    key: []const u8,
    live: u64,
    blocks: u64,
    total: u64,
    grew: i64 = 0,
    frames: []const SourceFrame
};

// 去掉开头的分配器、列表这些自己，再往上数 depth 层一样的合在一起
pub fn grouped(@arena a: mem.Allocator, h: *const debugger.HeapView, depth: usize) []Group {
    var groups = List(Group).init(a);
    var by_key: HashMap([]const u8, usize) = .{};
    for *s in h.sites {
        const from = outside(a, s.frames);
        const frames = s.frames[from..#min(s.frames.len, from + depth)];
        var key: RawList(u8) = .{};
        for *f in frames {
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
        groups.push(.{ .key = key.items, .live = s.live, .blocks = s.blocks, .total = s.total, .frames });
    }
    return groups.items;
}

/// 开头几层是分配器、列表这些自己的：第几层起是要内存的人
pub fn outside(a: mem.Allocator, frames: []const SourceFrame) usize {
    var from: usize = 0;
    while (from + 1 < frames.len and in_allocator(named(a, &frames[from]))) from += 1;
    return from;
}

fn in_allocator(name: []const u8) bool {
    const inside = [_][]const u8{
        "std.core.mem.", "std.heap.", "std.core.collections.", "std.core.io.", "std.core.fmt.", "std.diag.runtime.",
        "bs_"
    };
    for x in inside { if (name.starts_with(x)) return true; }
    return name == "alloc_print" or name == "try_alloc_print";
}

pub fn mb(n: u64) f64 {
    return #round(n as f64 / 104857.6) / 10;
}

fn same(x: []const SourceFrame, y: []const SourceFrame) bool {
    if (x.len != y.len) return false;
    for *f, *g in x, y { if (f.state.pc != g.state.pc) return false; }
    return true;
}

pub fn named(a: mem.Allocator, f: *const SourceFrame) []const u8 {
    if (f.loc) |*l| if (l.func.len != 0) return l.func;
    return fmt.alloc_print(a, $"0x{f.state.pc:x}");
}

fn place(a: mem.Allocator, f: *const SourceFrame) []const u8 {
    if (f.loc) |*l| if (l.file.len != 0) return fmt.alloc_print(a, $"  {l.file}:{l.line}");
    return "";
}

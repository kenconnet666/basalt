//*
basalt profile：时间花在哪。每毫秒看一眼正在跑的程序在执行什么（std/diag/debugger/profile.bsl），不用改它、不用重编，发布版一样。

    basalt profile 1234 [--seconds=10]          // 正在跑的进程
    basalt profile --run app.exe 参数…           // 起一个，从头采到它结束
    basalt profile … --self                     // 按函数自己花的排（默认连它调的一起算）
    basalt profile … --lines                    // 按源码的行
    basalt profile … --tree [--min=1]           // 从 main 往下的调用树，占不到 --min% 的不列
    basalt profile … --folded=out.txt           // 火焰图的数据（一行一个栈和次数）：speedscope、flamegraph.pl、inferno 都能打开
*//
import std.io;
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, HashMap, RawList};
import std.diag.log;
import std.thread;
import std.core.time;
import std.diag.sym.frame.{Frame};
import std.diag.debugger;
import std.diag.debugger.{Debugger};
import std.diag.debugger.profile;
import std.diag.debugger.profile.{Profile};

const usage =
    \\usage: basalt profile <pid> [options]
    \\       basalt profile [options] --run <program> [args...]
    \\options: --seconds=N (5; with --run until it ends) --every=µs (1000) --self | --lines | --tree [--min=percent]
    \\         --top=N (40) --folded=file (stacks for a flame graph)
;

const View = enum { functions, own, lines, tree };
const Options = struct {
    pid: u32 = 0,
    run: []const []const u8 = &.{},
    seconds: u32 = 0,
    every: u32 = 1000,
    view: View = .functions,
    min: u32 = 1,
    top: usize = 40,
    folded: []const u8 = "",
};

pub fn profile_cmd(a: mem.Allocator, args: []const []const u8) u8 {
    const o = parse(args) ?? {
        io.eprintln(usage);
        return 1;
    };
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    if (o.run.len == 0) return look(al, &o, o.pid);
    var child = io.process.spawn(io.blocking(), .{ .argv = o.run }) catch |e| {
        log.err($"can't run {o.run[0]}: {#error_name(e)}");
        return 1;
    };
    const code = look(al, &o, child.id());
    _ = child.wait(io.blocking());
    return code;
}

fn parse(args: []const []const u8) ?Options {
    var o = Options{};
    for x, i in args, [0..) {
        if (x == "--run") {
            o.run = args[i + 1 ..];
            break;
        }
        if (number(x, "--seconds=")) |n| o.seconds = n
        else if (number(x, "--every=")) |n| o.every = #max(100, n)
        else if (number(x, "--min=")) |n| o.min = n
        else if (number(x, "--top=")) |n| o.top = n as usize
        else if (x.starts_with("--folded=")) o.folded = x["--folded=".len..]
        else if (x == "--self") o.view = .own
        else if (x == "--lines") o.view = .lines
        else if (x == "--tree") o.view = .tree
        else o.pid = fmt.parse_int(u32, x, 10) catch return null;
    }
    return if (o.pid == 0 and o.run.len == 0) null else o;
}

fn number(x: []const u8, name: []const u8) ?u32 {
    if (!x.starts_with(name)) return null;
    return fmt.parse_int(u32, x[name.len..], 10) catch null;
}

fn look(a: mem.Allocator, o: *const Options, pid: u32) u8 {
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
    var p = profile.record(&d, a, .{ .seconds, .every_us = o.every }) catch |e| {
        log.err($"reading process {pid} failed: {#error_name(e)}");
        return 1;
    };
    defer p.deinit();
    if (p.stacks.items.len == 0) {
        io.println("no thread used the processor");
        return 0;
    }
    var names = Names{ .a, .d = &d, .p = &p };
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
    return 0;
}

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

fn table(a: mem.Allocator, p: *const Profile, names: *Names, o: *const Options) void {
    @allow(.deinit) // 都在区里
    var rows: HashMap([]const u8, *Row) = .{};
    @allow(.deinit)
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

const Node = struct { name: []const u8, own: u32 = 0, total: u32 = 0, kids: RawList(*Node) = .{} };

fn tree(a: mem.Allocator, p: *const Profile, names: *Names, o: *const Options) void {
    var root = Node{ .name = "" };
    @allow(.deinit) // 在区里
    var frames: RawList(*const Frame) = .{};
    for s in p.stacks.items {
        names.stack(p.stack(s), &frames);
        var at = &root;
        at.total += 1;
        var i = frames.items.len;
        while (i > 0) {
            i -= 1;
            at = kid(a, at, frames.items[i].func);
            at.total += 1;
        }
        at.own += 1;
    }
    io.println(" total    self");
    show(&root, root.total, 0, o.min);
}

fn kid(a: mem.Allocator, n: *Node, name: []const u8) *Node {
    for k in n.kids.items { if (k.name == name) return k; }
    const k = mem.create(a, Node);
    k.* = .{ .name };
    n.kids.push(a, k);
    return k;
}

// 只有一个孩子、自己不花时间的一路连着写，不往右缩
fn show(n: *Node, all: u32, depth: u32, min: u32) void {
    n.kids.items.sort_by(|x, y| => x.*.total > y.*.total);
    var big: usize = 0;
    for k in n.kids.items { if (k.total as u64 * 100 >= all as u64 * min as u64) big += 1; }
    for k in n.kids.items[0..big] {
        const indent = "                                                                                ";
        const shown = indent[0..#min(depth as usize * 2, indent.len)];
        io.println($"{k.total as f64 / all as f64 * 100:5.1}%  {k.own as f64 / all as f64 * 100:5.1}%  {shown}{k.name}");
        show(k, all, if (big > 1) depth + 1 else depth, min);
    }
}

fn write_folded(a: mem.Allocator, p: *const Profile, names: *Names, path: []const u8) !void {
    @allow(.deinit) // 都在区里
    var counts: HashMap([]const u8, u32) = .{};
    @allow(.deinit)
    var frames: RawList(*const Frame) = .{};
    for s in p.stacks.items {
        names.stack(p.stack(s), &frames);
        @allow(.deinit)
        var line: RawList(u8) = .{};
        var i = frames.items.len;
        while (i > 0) {
            i -= 1;
            for c in frames.items[i].func { line.push(a, if (c == ';') ',' else c); } // ; 是层和层的分隔
            if (i != 0) line.push(a, ';');
        }
        counts.put(a, line.items, (counts.get(line.items) ?? 0) + 1);
    }
    @allow(.deinit)
    var out: RawList(u8) = .{};
    for e in counts { out.append_slice(a, fmt.alloc_print(a, $"{e.key} {e.value}\n")); }
    try io.write_file(io.blocking(), path, out.items);
}

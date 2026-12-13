//*
run --hot（syntax.md 第 20 节；同 C++ 版的 HotSession）：按函数打补丁的热重载会话。

1. 按热重载的开发档编出程序（build.Options.hot：函数入口留补丁位、符号都导出、运行时编进热重载的线程），每个模块优化完记下
   外部可见函数的指纹、可变全局变量和结构体的样子（build.Options.on_module；指纹、样子、改成补丁在中间层，同 C++ 版的 hot.cpp），还有错误表；
2. 起程序（环境变量 BASALT_HOT 指到放补丁的文件夹），每 0.2 秒看一次源文件的大小和修改时间；
3. 变了：重新检查、生成整个程序，按指纹挑出和起的那版不一样的函数（含新加的）编成补丁（DLL / .so，链到 exe 上），写请求给程序里的
   热重载线程（运行时的 bs_hot_*），等它装好；以前补过、这次又和起的那版一样的改回去。补丁总是对着起的那版算（来回改也对）；
4. 打不了补丁、提示重起的：加了可变全局变量、改了它的类型、改了结构体的布局、错误表变了（错误码会重新编号）、改了包里的 C。

说明打在标准错误（"hot: …"），程序的输出照常。
*//

import builtin;
import std.core.c;
import std.core.mem;
import std.core.fmt;
import std.core.io;
import std.core.io.process;
import std.core.time;
import std.core.sync;
import std.core.collections.{List, HashMap, Set};
import .build;
import ..codegen.emit;
import ..codegen.llvm;
import ..codegen.toolchain;

pub fn run(a: mem.Allocator, input: []const u8, options: build.Options, args: []const []const u8) u8 {
    if (options.release) {
        io.eprintln("error: --hot works on the development build (drop --release)");
        return 2;
    }
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var s = Session{ .a, .al = arena.allocator(), .input, .opts = options };
    s.opts.hot = true;
    return s.run(args);
}

// 一个文件的大小和修改时间（看不了的是 0）
const Stamp = struct { path: []const u8, size: u64 = 0, modified: i64 = 0 };

const Session = struct {
    a: mem.Allocator,
    al: mem.Allocator, // 会话的 arena：名字、指纹（工作线程经 on_module 写，拿着 mu）
    input: []const u8,
    opts: build.Options,
    exe: []const u8 = "",
    dir: []const u8 = "", // 放补丁的文件夹（exe 旁边的 <exe>.hot）
    watched: [][]const u8 = &.{}, // 源文件（含包里的 C）
    c_sources: [][]const u8 = &.{},
    mu: sync.Mutex = .{},
    base: HashMap([]const u8, []const u8) = .{}, // 起的那版：函数名 → 指纹
    base_shapes: HashMap([]const u8, []const u8) = .{}, // 起的那版：“var 名字” / “struct 名字” → 样子
    base_errors: []const u8 = "",
    changed: Set([]const u8) = .{}, // 这次：和起的那版不一样的函数
    restart: List([]const u8) = .{}, // 这次：打不了补丁的原因
    applied: List([]const u8) = .{}, // 程序里现在换掉了的函数
    patches: u32 = 0,

    fn run(self: *Session, args: []const []const u8) u8 {
        const t0 = time.Instant.now();
        var opts = self.opts;
        opts.on_module = .{ .ctx = self, .f = record_base };
        const r = build.build(self.a, self.input, opts);
        if (!r.ok) return 1;
        defer build.free_result(self.a, r);
        self.exe = mem.dupe(self.al, u8, r.exe).!;
        self.base_errors = mem.dupe(self.al, u8, r.error_names).!;
        self.take_sources(r);
        var files = stamps(self.al, self.watched);
        // 绝对路径（程序可能改了当前目录）；不叫 hot/：Linux 上程序可能就叫 hot
        self.dir = io.path.normalize(self.al, absolute(self.al, fmt.alloc_print(self.al, $"{self.exe}.hot").!)).!;
        io.blocking().delete_tree(self.al, self.dir) catch {};
        io.blocking().make_path(self.dir) catch {};
        process.set_env("BASALT_HOT", self.dir) catch {
            io.eprintln("error: can't set BASALT_HOT");
            return 1;
        };
        var argv: List([]const u8) = .{};
        defer argv.deinit(self.al);
        argv.push(self.al, self.exe).!;
        argv.append_slice(self.al, args).!;
        var blk = io.blocking();
        var child = process.spawn(blk, .{ .argv = argv.items }) catch {
            io.eprintln($"error: running {self.exe} failed");
            return 1;
        };
        note($"watching {files.len} files (built in {since(self.al, t0)}); save a file to patch the running program");
        while (true) {
            if (child.try_wait()) |rc| return #trunc(u8, rc);
            blk.sleep(.from_ms(200)) catch {};
            if (same(files, stamps(self.al, self.watched))) continue;
            blk.sleep(.from_ms(100)) catch {}; // 编辑器可能分几次写完
            const before = files;
            files = stamps(self.al, self.watched);
            var c_changed: ?[]const u8 = null;
            for (self.c_sources) |cs| {
                if (!same_file(before, files, cs)) c_changed = cs;
            }
            if (c_changed) |cs| {
                note($"can't patch C sources ({cs} changed); restart the program");
            } else {
                self.patch();
            }
            // 新 import 的文件也看；已有的以开始编之前的那份为准（编的时候又存了盘的，下一圈接着补）
            var more: List(Stamp) = .{};
            more.append_slice(self.al, files).!;
            for (stamps(self.al, self.watched)) |st| {
                if (find(files, st.path) == null) more.push(self.al, st).!;
            }
            files = more.to_owned_slice(self.al).!;
        }
    }

    fn take_sources(self: *Session, r: build.Result) void {
        var all: List([]const u8) = .{};
        for (r.watched) |w| all.push(self.al, mem.dupe(self.al, u8, w).!).!;
        self.watched = all.to_owned_slice(self.al).!;
        var cs: List([]const u8) = .{};
        for (r.c_sources) |w| cs.push(self.al, mem.dupe(self.al, u8, w).!).!;
        self.c_sources = cs.to_owned_slice(self.al).!;
    }

    // 存盘以后：重新生成整个程序，和起的那版不一样的函数编成补丁，交给程序里的热重载线程
    fn patch(self: *Session) void {
        const t0 = time.Instant.now();
        self.changed.clear();
        self.restart.clear();
        self.patches += 1;
        const no = self.patches;
        var opts = self.opts;
        opts.patch = fmt.alloc_print(self.al, $"{self.dir}/patch-{no}{if (builtin.os == .windows) ".dll" else ".so"}").!;
        opts.base_exe = self.exe;
        opts.on_module = .{ .ctx = self, .f = patch_module };
        const r = build.build(self.a, self.input, opts);
        if (!r.ok) {
            note("not patched (fix the errors and save again)");
            return;
        }
        defer build.free_result(self.a, r);
        self.take_sources(r); // 新 import 的文件
        if (r.error_names != self.base_errors) self.restart.push(self.al, "the set of error names changed (error codes are renumbered)").!;
        if (self.restart.items.len != 0) {
            note($"can't patch the running program; restart it ({join(self.al, self.restart.items, "; ")})");
            return;
        }
        var revert: List([]const u8) = .{};
        defer revert.deinit(self.al);
        for (self.applied.items) |n| {
            if (!self.changed.contains(n) and self.base.contains(n)) revert.push(self.al, n).!;
        }
        const changed = sorted(self.al, &self.changed);
        if (changed.len == 0 and revert.items.len == 0) {
            note("no code changed");
            return;
        }
        var req: List(u8) = .{};
        defer req.deinit(self.al);
        if (r.exe.len != 0) req.append_slice(self.al, fmt.alloc_print(self.al, $"dll {r.exe}\n").!).!;
        for (changed) |n| req.append_slice(self.al, fmt.alloc_print(self.al, $"fn {n}\n").!).!;
        for (revert.items) |n| req.append_slice(self.al, fmt.alloc_print(self.al, $"revert {n}\n").!).!;
        if (r.on_reload.len != 0) req.append_slice(self.al, fmt.alloc_print(self.al, $"reload {r.on_reload}\n").!).!;
        const txt = fmt.alloc_print(self.al, $"{self.dir}/patch-{no}.txt").!;
        const done = fmt.alloc_print(self.al, $"{self.dir}/patch-{no}.done").!;
        var blk = io.blocking();
        io.write_atomic(blk, self.al, txt, req.items) catch {
            note($"can't write {txt}");
            return;
        };
        // 等程序里的热重载线程装好（它每 50 ms 看一次）
        var i: u32 = 0;
        while (i < 200 and !toolchain.exists(done)) : (i += 1) blk.sleep(.from_ms(50)) catch {};
        const reply = io.read_file(blk, self.al, done) catch {
            note("the program didn't take the patch (is it still running?)");
            return;
        };
        if (reply.trim() != "ok") {
            note($"patch failed: {reply.trim()}");
            return;
        }
        self.applied.clear();
        self.applied.append_slice(self.al, changed).!;
        const shown = changed[0..#min(changed.len, 5)];
        const more = if (changed.len > 5) ", …" else "";
        const reverted = if (revert.items.len == 0) "" else fmt.alloc_print(self.al, $" (reverted {revert.items.len})").!;
        const names = if (shown.len == 0) "" else fmt.alloc_print(self.al, $": {join(self.al, shown, ", ")}{more}").!;
        note($"patched {changed.len} function{if (changed.len == 1) "" else "s"}{reverted} in {since(self.al, t0)}{names}");
    }
};

// 起的那版：每个模块优化完记指纹、样子（几个工作线程同时调，拿着 mu 写）
fn record_base(ctx: *anyopaque, unit: u32, l: *const emit.Llvm, m: *llvm.Module) bool {
    _ = unit;
    const self = ctx as *Session;
    l.ext.hot_prepare(m);
    const text = l.ext.hot_fingerprints(m);
    defer l.ext.free(text);
    var g = self.mu.lock();
    defer g.deinit();
    var lines = c.span(text.?).lines();
    while (lines.next()) |line| {
        const row = Row.parse(line) orelse continue;
        if (row.kind == "fn") {
            self.base.put(self.al, mem.dupe(self.al, u8, row.name).!, mem.dupe(self.al, u8, row.value).!).!;
        } else {
            self.base_shapes.put(self.al, fmt.alloc_print(self.al, $"{row.kind} {row.name}").!, mem.dupe(self.al, u8, row.value).!).!;
        }
    }
    return true;
}

// 存盘以后的一个模块：和起的那版比，不一样的函数留下来、模块改成补丁；没有的话这个模块不出目标文件
fn patch_module(ctx: *anyopaque, unit: u32, l: *const emit.Llvm, m: *llvm.Module) bool {
    _ = unit;
    const self = ctx as *Session;
    l.ext.hot_prepare(m);
    const text = l.ext.hot_fingerprints(m);
    defer l.ext.free(text);
    var keep: List(u8) = .{};
    defer keep.deinit(self.al);
    {
        var g = self.mu.lock();
        defer g.deinit();
        var lines = c.span(text.?).lines();
        while (lines.next()) |line| {
            const row = Row.parse(line) orelse continue;
            if (row.kind == "fn") {
                const was = self.base.get(row.name);
                if (was != null and was.? == row.value) continue;
                const name = mem.dupe(self.al, u8, row.name).!;
                _ = self.changed.put(self.al, name).!;
                keep.append_slice(self.al, name).!;
                keep.push(self.al, '\n').!;
                continue;
            }
            const key = fmt.alloc_print(self.al, $"{row.kind} {row.name}").!;
            if (self.base_shapes.get(key)) |was| {
                if (was != row.value) self.restart.push(self.al, fmt.alloc_print(self.al, $"changed the layout of {row.name}").!).!;
            } else if (row.kind == "var") {
                self.restart.push(self.al, fmt.alloc_print(self.al, $"added {row.name}").!).!;
            }
        }
    }
    if (keep.items.len == 0) return false;
    keep.push(self.al, 0).!;
    l.ext.hot_make_patch(m, keep.items.ptr as [*:0]const u8);
    return true;
}

// 中间层给的一行："fn\t名字\t指纹" / "var\t名字\t样子" / "struct\t名字\t样子"
const Row = struct {
    kind: []const u8,
    name: []const u8,
    value: []const u8,

    fn parse(line: []const u8) ?Row {
        const t1 = line.index_of("\t") orelse return null;
        const rest = line[t1 + 1 ..];
        const t2 = rest.index_of("\t") orelse return null;
        return .{ .kind = line[0..t1], .name = rest[0..t2], .value = rest[t2 + 1 ..] };
    }
};

fn stamps(al: mem.Allocator, files: []const []const u8) []Stamp {
    const out = mem.alloc(al, Stamp, files.len).!;
    var blk = io.blocking();
    for (files, 0..) |f, i| {
        out[i] = .{ .path = f };
        if (blk.stat(f)) |st| {
            out[i].size = st.size;
            out[i].modified = st.modified_ns;
        } else |_| {}
    }
    return out;
}

fn find(list: []const Stamp, path: []const u8) ?Stamp {
    for (list) |s| {
        if (s.path == path) return s;
    }
    return null;
}

fn same_file(a: []const Stamp, b: []const Stamp, path: []const u8) bool {
    const x = find(a, path) orelse return false;
    const y = find(b, path) orelse return false;
    return x.size == y.size and x.modified == y.modified;
}

fn same(a: []const Stamp, b: []const Stamp) bool {
    if (a.len != b.len) return false;
    for (a) |s| {
        if (!same_file(a, b, s.path)) return false;
    }
    return true;
}

fn sorted(al: mem.Allocator, set: *const Set([]const u8)) [][]const u8 {
    var out: List([]const u8) = .{};
    var it = set.iter();
    while (it.next()) |n| out.push(al, n).!;
    out.items.sort_by(|x, y| mem.less(x.*, y.*));
    return out.to_owned_slice(al).!;
}

fn join(al: mem.Allocator, items: []const []const u8, sep: []const u8) []const u8 {
    var out: List(u8) = .{};
    for (items, 0..) |x, i| {
        if (i != 0) out.append_slice(al, sep).!;
        out.append_slice(al, x).!;
    }
    return out.to_owned_slice(al).!;
}

fn since(al: mem.Allocator, t0: time.Instant) []const u8 {
    const ms = t0.elapsed().ms();
    if (ms < 1000) return fmt.alloc_print(al, $"{ms} ms").!;
    return fmt.alloc_print(al, $"{ms / 1000}.{ms % 1000 / 100} s").!;
}

fn absolute(al: mem.Allocator, p: []const u8) []const u8 {
    if (p.len != 0 and (p[0] == '/' or (p.len > 1 and p[1] == ':'))) return p;
    return fmt.alloc_print(al, $"{process.cwd(al) catch "."}/{p}").!;
}

// 说明打在标准错误
inline fn note(text: fmt.Interp) void {
    io.eprint("hot: ");
    io.eprintln(text);
}

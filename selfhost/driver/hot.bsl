//*
run --hot（syntax.md 第 20 节）：按函数打补丁的热重载会话。

1. 按热重载的开发档编出程序（build.Options.hot：函数入口留补丁位、符号都导出、运行时编进热重载的线程），每个模块优化完记下
   外部可见函数的指纹、可变全局变量和结构体的样子（build.Options.on_module；指纹、样子、改成补丁在中间层），还有错误表；
2. 起程序（环境变量 BASALT_HOT 指到放补丁的文件夹），按源文件的父目录监听变化（一个线程，整个会话常开），隔一阵补扫；
3. 变了：重新检查、生成整个程序，按指纹挑出和起的那版不一样的函数（含新加的）编成补丁（DLL / .so，链到 exe 上），写请求给程序里的
   热重载线程（std.diag.hot），等它装好；以前补过、这次又和起的那版一样的改回去。补丁总是对着起的那版算（来回改也对）；
4. 打不了补丁、提示重起的：加了可变全局变量、改了它的类型、改了结构体的布局、错误表变了（错误码会重新编号）、改了包里的 C。

说明打在标准错误（"hot: …"），程序的输出照常。
*//

import builtin;
import std.core.text.ascii;
import std.core.c;
import std.core.mem;
import std.core.fmt;
import std.io;
import std.io.process;
import std.core.time;
import std.thread;
import std.thread.sync;
import std.core.collections.{List, HashMap, RawList, Set};
import .build;
import .build.live;
import basalt.front.hir;
import basalt.front.types;
import basalt.front.checker.{World};
import basalt.llvm.emit;
import basalt.llvm.llvm;

pub fn run(a: mem.Allocator, input: []const u8, options: build.Options, args: []const []const u8) u8 {
    if (options.release) {
        io.eprintln("error: --hot works on the development build (drop --release)");
        return 2;
    }
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var s = Session{ .a, .al = arena.allocator(), .input, .opts = options };
    defer {
        mem.free(a, s.last_input);
        s.clear_applied();
        s.applied.deinit(a);
        s.changes.close();
        mem.free(a, s.changes.files);
    }
    s.changes.a = a;
    s.opts.hot = true;
    live.enabled = true; // 每次存盘接着上次查好的程序（build/live.bsl）
    return s.run(args);
}

// 一个被盯着的文件上次看到的样子。notified：目录监视说它动过，还没重新看
const Stamp = struct {
    path: []const u8,
    is_c: bool = false,
    size: u64 = 0,
    modified: i64 = 0,
    exists: bool = false,
    notified: bool = false,

    fn refresh(self: *Stamp) bool {
        const st = io.blocking().stat(self.path) catch null;
        const size = if (st != null) st.size else 0;
        const modified = if (st != null) st.modified_ns else 0;
        const changed = self.notified or self.exists != (st != null) or self.size != size or self.modified != modified;
        self.* = .{ .path = self.path, .is_c = self.is_c, .exists = st != null, .size, .modified };
        return changed;
    }
};

// 整个会话常开的监听。单独一个线程跑事件循环，每个源文件所在的文件夹挂一个目录监视，从会话开始一直开到结束；
// 主线程（编译在它的栈上跑：事件循环的协程只有 1 MB 的栈，放不下编译）只看这里记下的标记。
// 以前每等一轮重开一次监视、开头把所有文件挨个查一遍来盖住“上一轮编译期间存盘”的空档——VTune 看每次热重载里这两样约 120 ms
// （2026-12-24）。现在编译期间的通知照样记着，下一轮直接看到。
// files、wanted 两边都碰，在锁里；几个标记是原子的。监视用不了（别的系统、没有 io_uring、装不上、断了）时 broken：主线程定期全扫。
const Changes = struct {
    a: mem.Allocator,
    mu: sync.Mutex = .{},
    files: []Stamp = &.{},
    wanted: RawList([]const u8) = .{}, // 还没装监视的文件夹：主线程加（take_sources），监听线程取走
    notified: bool = false, // 有文件被通知了
    unsure: bool = false, // 说不准只有被通知的那几个变了：漏了通知、文件夹里多了少了别的源文件——出补丁时照常全查
    broken: bool = false, // 监视用不了：主线程每 100 ms 全扫一遍
    stop: bool = false,
    listener: ?thread.Thread(void) = null,
    swept: time.Instant = undefined, // 上次全扫是什么时候
    // 这一轮的结果（主线程的）
    changed: RawList([]const u8) = .{}, // 变了的文件（路径是 files 里的）：出补丁时只看它们（build/live.bsl 的 only）
    c_changed: ?[]const u8 = null,
    whole: bool = false, // 这一轮说不准：出补丁时照常全查

    fn start(self: *Changes) void {
        self.swept = time.Instant.now();
        if (builtin.os != .windows and builtin.os != .linux) {
            self.broken = true;
            return;
        }
        self.listener = thread.spawn(self.a, .{ .name = "hot watch" }, Changes.serve, .{self}) catch null;
        if (self.listener == null) self.broken = true;
    }

    fn close(self: *Changes) void {
        #atomic_store(&self.stop, true, .release);
        if (self.listener) |*t| t.join();
        self.listener = null;
        self.wanted.deinit(self.a);
        self.changed.deinit(self.a);
    }

    // ---- 监听线程

    fn serve(self: *Changes) void {
        var ev = io.Evented.init(self.a, .{}) catch {
            #atomic_store(&self.broken, true, .release);
            return;
        };
        defer ev.deinit();
        // 没有 io_uring 时阻塞读交给线程池，取消不了：不用
        if (builtin.os == .linux) {
            if (ev.os.ring.fd < 0) {
                #atomic_store(&self.broken, true, .release);
                return;
            }
        }
        ev.run(Changes.listen, .{ self, ev.io() });
    }

    fn listen(self: *Changes, fs: io.Io) void {
        var group = io.Group.init(fs, self.a);
        var seen: Set([]const u8) = .{};
        while (!#atomic_load(&self.stop, .acquire)) {
            var fresh: RawList([]const u8) = .{};
            self.mu.lock_raw();
            for dir in self.wanted.items { if (!seen.put(self.a, dir)) fresh.push(self.a, dir); }
            self.wanted.clear();
            self.mu.unlock();
            for dir in fresh.items {
                group.spawn(Changes.watch_dir, .{ self, fs, dir }) catch {
                    #atomic_store(&self.broken, true, .release);
                };
            }
            fresh.deinit(self.a);
            fs.sleep(.from_ms(50)) catch break;
        }
        group.cancel();
        group.wait();
        seen.deinit(self.a);
    }

    fn watch_dir(self: *Changes, fs: io.Io, dir: []const u8) void {
        var w = io.Watcher.init(fs, self.a, if (dir.len == 0) "." else dir, .{}) catch {
            #atomic_store(&self.broken, true, .release);
            return;
        };
        while (true) {
            const change = w.next(fs) catch {
                if (!#atomic_load(&self.stop, .acquire)) #atomic_store(&self.broken, true, .release);
                break;
            };
            if (change.kind == .overflow or change.path.len == 0) { // 来得太多、系统丢了几条：这一轮全查
                #atomic_store(&self.unsure, true, .release);
                #atomic_store(&self.notified, true, .release);
                continue;
            }
            var known = false;
            self.mu.lock_raw();
            for *file in self.files {
                if (io.path.parent(file.path) != dir) continue;
                const name = io.path.file_name(file.path);
                if (name != change.path and !(builtin.os == .windows and ascii.eql_ignore_case(name, change.path)))
                    continue;
                known = true;
                file.notified = true;
            }
            self.mu.unlock();
            if (known) {
                #atomic_store(&self.notified, true, .release);
            } else if (affects_loading(change.path)) {
                // 不是盯着的文件，又像是源码、包的配置、子文件夹（同一个文件夹里多一个 .bsl 会改变能看见的名字）：下次出补丁全查一遍
                #atomic_store(&self.unsure, true, .release);
            }
        }
        w.deinit(fs);
    }

    // ---- 主线程

    // 所有文件挨个看一遍（几百个文件、Windows 上几十毫秒）：监视用不了时、隔一阵防漏时
    fn scan(self: *Changes) bool {
        var g = self.mu.lock();
        defer g.deinit();
        self.swept = time.Instant.now();
        var any = false;
        for *file in self.files {
            if (!file.refresh()) continue;
            any = true;
            self.changed.push(self.a, file.path);
            if (file.is_c) self.c_changed = file.path;
        }
        return any;
    }

    // 只看被通知的那几个
    fn settle(self: *Changes) bool {
        var g = self.mu.lock();
        defer g.deinit();
        var any = false;
        for *file in self.files {
            if (!file.notified) continue;
            if (!file.refresh()) continue;
            any = true;
            self.changed.push(self.a, file.path);
            if (file.is_c) self.c_changed = file.path;
        }
        return any;
    }

    // 等到有文件变了（null），或者程序退出了（它的退出码）。变了的在 changed 里
    fn wait(self: *Changes, child: *io.Child) ?u32 {
        self.changed.clear();
        self.c_changed = null;
        self.whole = false;
        var blk = io.blocking();
        var ticks: u32 = 0;
        while (true) {
            blk.sleep(.from_ms(10)) catch {};
            ticks += 1;
            if (child.try_wait()) |rc| return rc;
            const broken = #atomic_load(&self.broken, .acquire);
            if (#atomic_load(&self.notified, .acquire)) break;
            // 监视用不了：每 100 ms 全扫；用得了：隔 2 秒扫一遍防漏（扫出来的也算数）
            const due = if (broken) ticks % 10 == 0 else self.swept.elapsed().ms() >= 2000;
            if (!due or !self.scan()) continue;
            if (broken) self.whole = true;
            break;
        }
        // 合并编辑器分段写入、临时文件替换：还有通知接着来就再等一下，最多约 100 ms
        for _ in [0..6) {
            #atomic_store(&self.notified, false, .release);
            blk.sleep(.from_ms(16)) catch {};
            if (!#atomic_load(&self.notified, .acquire)) break;
        }
        #atomic_store(&self.notified, false, .release);
        if (#atomic_load(&self.broken, .acquire)) {
            _ = self.scan();
            self.whole = true;
        } else {
            _ = self.settle();
        }
        if (#atomic_rmw(&self.unsure, .xchg, false, .acq_rel)) self.whole = true;
        return null;
    }
};

// 文件夹里这个名字多了、少了、改了会不会影响装模块：源码、包的配置、C 的文件，没有后缀的当成子文件夹（同 load.stamps 的 names_in）
fn affects_loading(name: []const u8) bool {
    const ext = io.path.extension(name);
    return ext.len == 0
        or ext == ".bsl"
        or ext == ".jsonc"
        or ext == ".h"
        or ext == ".hpp"
        or ext == ".c"
        or ext == ".cpp";
}

const Session = struct {
    a: mem.Allocator,
    al: mem.Allocator, // 会话的 arena：名字、指纹（工作线程经 on_module 写，拿着 mu）
    input: []const u8,
    opts: build.Options,
    exe: []const u8 = "",
    dir: []const u8 = "", // 放补丁的文件夹（exe 旁边的 <exe>.hot）
    changes: Changes = .{ .a = undefined }, // 监听：文件表也在它里面（监听线程要看）
    mu: sync.Mutex = .{},
    base: HashMap([]const u8, []const u8) = .{}, // 起的那版：函数名 → 指纹
    base_shapes: HashMap([]const u8, []const u8) = .{}, // 起的那版：“var 名字” / “struct 名字” → 样子
    base_errors: []const u8 = "",
    applied: HashMap([]const u8, []const u8) = .{}, // 上次成功发布后仍偏离启动版的函数
    patches: u32 = 0,
    last_input: []const u8 = "",
    signatures: HashMap([]const u8, []const u8) = .{},
    // 只重新生成变了的模块（build/live.bsl）：别的模块里和起的那版不一样的函数按上次的算
    world: ?*const World = null, // 换了一份（从头编了一遍）时下面两个作废：每个模块都会再来一次
    changed: HashMap(u32, []Changed) = .{}, // 模块 → 和起的那版不一样的函数
    again: RawList(u32) = .{}, // 上次的补丁没装上：这些模块下次还要生成

    const Changed = struct { name: []const u8, fingerprint: []const u8 };

    fn run(self: *Session, args: []const []const u8) u8 {
        const t0 = time.Instant.now();
        var opts = self.opts;
        opts.on_module = .{ .ctx = self, .before_emit = inspect_base, .f = record_base };
        const r = build.build(self.a, self.input, opts);
        if (!r.ok) return 1;
        self.exe = mem.dupe(self.al, u8, r.exe);
        self.base_errors = mem.dupe(self.al, u8, r.error_names);
        self.take_sources(r);
        // 绝对路径（程序可能改了当前目录）；不叫 hot/：Linux 上程序可能就叫 hot
        self.dir = io.path.absolute(self.al, fmt.alloc_print(self.al, $"{self.exe}.hot")).!;
        io.blocking().delete_tree(self.al, self.dir) catch {};
        io.blocking().make_path(self.dir) catch {};
        process.set_env("BASALT_HOT", self.dir) catch {
            io.eprintln("error: can't set BASALT_HOT");
            build.free_result(self.a, r);
            return 1;
        };
        var argv = List([]const u8).init(self.al);
        argv.push(self.exe);
        argv.append_slice(args);
        var blk = io.blocking();
        var child = process.spawn(blk, .{ .argv = argv.items }) catch {
            io.eprintln($"error: running {self.exe} failed");
            argv.deinit();
            build.free_result(self.a, r);
            return 1;
        };
        note($"watching {self.changes.files.len} files (built in {since(self.al, t0)}); save a file to patch the running program");
        self.changes.start();
        while (true) {
            const changes = &self.changes;
            if (changes.wait(&child)) |rc| {
                argv.deinit();
                build.free_result(self.a, r);
                return #trunc(u8, rc);
            }
            if (changes.c_changed) |cs| {
                note($"can't patch C sources ({cs} changed); restart the program");
            } else {
                // 只有这几个文件变了：留着的构建跟上磁盘时只看它们（说不准的时候照常全查）
                live.only = if (changes.whole) null else changes.changed.items;
                self.patch();
                live.only = null;
            }
        }
    }

    // 沿用已有文件编译前的状态（编译期间又存盘的，监听线程已经记在 notified 上：一起带过来）。删掉不再导入的文件，
    // 新的文件夹交给监听线程去盯。文件表两个线程都碰：在锁里换
    fn take_sources(self: *Session, r: build.Result) void {
        const w = &self.changes;
        var cs: Set([]const u8) = .{};
        for path in r.c_sources { _ = cs.put(self.a, path); }
        const files = mem.alloc(self.a, Stamp, r.watched.len);
        var old: HashMap([]const u8, Stamp) = .{};
        w.mu.lock_raw();
        for file in w.files { old.put(self.a, file.path, file); }
        for path, i in r.watched, [0..) {
            if (old.get(path)) |file| {
                files[i] = file;
            } else {
                files[i] = .{ .path = mem.dupe(self.al, u8, path) };
                _ = files[i].refresh();
            }
            files[i].is_c = cs.contains(path);
            const dir = io.path.parent(files[i].path);
            if (!w.wanted.items.contains(dir)) w.wanted.push(self.a, dir); // 盯过的监听线程自己认得
        }
        const was = w.files;
        w.files = files;
        w.mu.unlock();
        old.deinit(self.a);
        cs.deinit(self.a);
        mem.free(self.a, was);
    }

    fn remember(self: *Session, fp: []const u8) void {
        mem.free(self.a, self.last_input);
        self.last_input = mem.dupe(self.a, u8, fp);
    }

    fn clear_applied(self: *Session) void {
        var it = self.applied.iter();
        while (it.next()) |entry| {
            mem.free(self.a, entry.key);
            mem.free(self.a, entry.value);
        }
        self.applied.clear();
    }

    // 先检查输入和签名，再由模块回调选择本次要发布的函数。
    fn patch(self: *Session) void {
        var scratch = mem.Arena.init(self.a);
        var batch = Patch{ .session = self, .al = scratch.allocator() };
        self.build_patch(&batch);
        scratch.deinit();
    }

    fn build_patch(self: *Session, batch: *Patch) void {
        const t0 = time.Instant.now();
        const no = self.patches + 1;
        var opts = self.opts;
        opts.patch = fmt.alloc_print(batch.al, $"{self.dir}/patch-{no}{io.path.dll_suffix}");
        opts.base_exe = self.exe;
        opts.again = self.again.items;
        opts.on_module = .{ .ctx = batch, .before_emit = inspect_patch, .f = patch_module };
        const r = build.build(self.a, self.input, opts);
        var installed_all = false;
        defer {
            if (installed_all) self.again.clear();
            for u in batch.units.items {
                if (!installed_all and !self.again.items.contains(u)) self.again.push(self.al, u);
            }
        }
        if (!r.ok) {
            note("not patched (fix the errors and save again)");
            return;
        }
        defer build.free_result(self.a, r);
        var known = self.changed.iter();
        while (known.next()) |e| {
            for f in e.value { batch.changed.put(batch.al, f.name, f.fingerprint); }
        }
        self.take_sources(r); // 新 import 的文件
        if (batch.reused) {
            note("no code changed (inputs unchanged)");
            return;
        }
        if (r.error_names != self.base_errors)
            batch.restart.push(batch.al, "the set of error names changed (error codes are renumbered)");
        if (batch.restart.items.len != 0) {
            note($"can't patch the running program; restart it ({batch.restart.items.join(batch.al, "; ")})");
            return;
        }
        // 还原也走启动版的入口。上轮已生效且本轮没变的入口不必再跳一次。
        var identical = batch.changed.count == self.applied.count;
        var revert: RawList([]const u8) = .{};
        defer revert.deinit(batch.al);
        var previous = self.applied.iter();
        while (previous.next()) |f| {
            if (batch.changed.get(f.key)) |fingerprint| {
                if (fingerprint != f.value) identical = false;
            } else {
                identical = false;
                if (self.base.contains(f.key)) revert.push(batch.al, f.key);
            }
        }
        if (identical) {
            installed_all = true;
            self.remember(batch.input);
            note("no code changed");
            return;
        }
        batch.publish.items.sort();
        const changed = batch.publish.items;
        var req = List(u8).init(batch.al);
        defer req.deinit();
        if (r.exe.len != 0) req.append_slice(fmt.alloc_print(batch.al, $"dll {r.exe}\n"));
        for n in changed { req.append_slice(fmt.alloc_print(batch.al, $"fn {n}\n")); }
        for n in revert.items { req.append_slice(fmt.alloc_print(batch.al, $"revert {n}\n")); }
        if (r.on_reload.len != 0) req.append_slice(fmt.alloc_print(batch.al, $"reload {r.on_reload}\n"));
        const txt = fmt.alloc_print(batch.al, $"{self.dir}/patch-{no}.txt");
        const done = fmt.alloc_print(batch.al, $"{self.dir}/patch-{no}.done");
        var blk = io.blocking();
        io.write_atomic(blk, batch.al, txt, req.items) catch {
            note($"can't write {txt}");
            return;
        };
        // 运行时严格按序读取。只有成功发布的请求占用序号，编译失败和空改动不占。
        self.patches = no;
        // 等程序里的热重载线程装好：一般几毫秒，先看得勤些；最多等 10 秒
        const sent = time.Instant.now();
        while (!io.exists(blk, done)) {
            const waited = sent.elapsed().ms();
            if (waited > 10_000) break;
            blk.sleep(.from_ms(if (waited < 100) 1 else 20)) catch {};
        }
        const reply = io.read_file(blk, batch.al, done) catch {
            note("the program didn't take the patch (is it still running?)");
            return;
        };
        if (reply.trim() != "ok") {
            note($"patch failed: {reply.trim()}");
            return;
        }
        installed_all = true;
        self.remember(batch.input);
        var added = batch.added.iter();
        while (added.next()) |e| {
            self.signatures.put(self.al, mem.dupe(self.al, u8, e.key), mem.dupe(self.al, u8, e.value));
        }
        self.clear_applied();
        var installed = batch.changed.iter();
        while (installed.next()) |entry| {
            self.applied.put(self.a, mem.dupe(self.a, u8, entry.key), mem.dupe(self.a, u8, entry.value));
        }
        const shown = changed[0..#min(changed.len, 5)];
        const more = if (changed.len > 5) ", …" else "";
        const reverted = if (revert.items.len == 0) ""
            else fmt.alloc_print(batch.al, $" (reverted {revert.items.len})");
        const names = if (shown.len == 0) "" else fmt.alloc_print(batch.al, $": {shown.join(batch.al, ", ")}{more}");
        note($"patched {changed.len} function{if (changed.len == 1) "" else "s"}{reverted} in {since(batch.al, t0)}{names}");
    }
};

// 旧调用者可能仍在执行，闭包也可能仍持有旧环境。LLVM 的指针类型已经看不出这些差异。
fn signature(a: mem.Allocator, f: *const hir.Function) []const u8 {
    const ty = types.type_key(a, f.ty.!);
    if (!f.is_export and !f.naked and !f.variadic and !f.captured_by_value and f.captured.len == 0) return ty;
    var key = List(u8).init(a);
    defer key.deinit();
    key.append_slice(ty);
    if (f.is_export) key.append_slice(" export");
    if (f.naked) key.append_slice(" naked");
    if (f.variadic) key.append_slice(" variadic");
    if (f.captured_by_value) key.append_slice(" boxed");
    for p in f.captured {
        key.append_slice(" ");
        key.append_slice(p.name);
        key.append_slice(":");
        key.append_slice(types.type_key(a, p.ty));
    }
    return key.to_owned_slice();
}

// 同名函数在补丁里新增后，旧的函数指针也可以一直存活。新签名只在安装成功时记入会话。
fn inspect_functions(session: *Session, patch: ?*Patch, world: *const World) bool {
    const al = if (patch != null) patch.al else session.al;
    for f in world.functions.items {
        if (f.ty == null
                or f.comptime_only
                or f.body_pending
                or hir.compile_time_sig(f)
                or (f.body == null and f.versions.items.len == 0))
            continue;
        const key = signature(al, f);
        if (session.signatures.get(f.symbol)) |old| {
            if (patch != null) {
                if (key != old) {
                    patch.restart.push(al, fmt.alloc_print(al, $"changed the signature of {f.symbol}"));
                    return false;
                }
            }
        } else if (patch != null) {
            patch.added.put(al, mem.dupe(al, u8, f.symbol), key);
        } else {
            session.signatures.put(al, mem.dupe(al, u8, f.symbol), key);
        }
    }
    return true;
}

fn inspect_base(ctx: *anyopaque, world: *const World, fp: []const u8) bool {
    const self = ctx as *Session;
    self.remember(fp);
    self.world = world;
    return inspect_functions(self, null, world);
}

fn inspect_patch(ctx: *anyopaque, world: *const World, fp: []const u8) bool {
    const batch = ctx as *Patch;
    const self = batch.session;
    batch.input = mem.dupe(batch.al, u8, fp);
    if (self.world != world) {
        self.world = world;
        self.changed.clear();
        self.again.clear();
    }
    if (fp.len != 0 and self.last_input == fp) {
        batch.reused = true;
        return false;
    }
    return inspect_functions(self, batch, world);
}

// 起的那版：每个模块优化完记指纹、样子（几个工作线程同时调，拿着 mu 写）
fn record_base(ctx: *anyopaque, unit: u32, l: *const emit.Llvm, m: *llvm.Module) bool {
    _ = unit;
    const self = ctx as *Session;
    l.ext.hot_prepare(m);
    const text = l.ext.hot_fingerprints(m);
    var g = self.mu.lock();
    var lines = c.span(text.!).lines();
    while (lines.next()) |line| {
        const row = Row.parse(line) ?? continue;
        if (row.kind == "fn") {
            self.base.put(self.al, mem.dupe(self.al, u8, row.name), mem.dupe(self.al, u8, row.value));
        } else {
            self.base_shapes.put(
                self.al, fmt.alloc_print(self.al, $"{row.kind} {row.name}"), mem.dupe(self.al, u8, row.value)
            );
        }
    }
    g.deinit();
    l.ext.free(text);
    return true;
}

// 指纹比较产生的临时名称和诊断只活到本轮结束，不能在会话里按模块逐次累积。
const Patch = struct {
    session: *Session,
    added: HashMap([]const u8, []const u8) = .{},
    input: []const u8 = "",
    reused: bool = false,
    al: mem.Allocator, // 回调内由 session.mu 保护，线程私有的符号列表用 session.a
    units: RawList(u32) = .{}, // 这次重新生成的模块
    changed: HashMap([]const u8, []const u8) = .{}, // 这次：和起的那版不一样的函数（没重新生成的模块的也在）
    publish: RawList([]const u8) = .{}, // 本次补丁需要提供的符号
    restart: RawList([]const u8) = .{}, // 这次：打不了补丁的原因
};

// 存盘以后的一个模块：和起的那版比，不一样的函数留下来、模块改成补丁；没有的话这个模块不出目标文件
fn patch_module(ctx: *anyopaque, unit: u32, l: *const emit.Llvm, m: *llvm.Module) bool {
    const batch = ctx as *Patch;
    const self = batch.session;
    l.ext.hot_prepare(m);
    const text = l.ext.hot_fingerprints(m);
    defer l.ext.free(text);
    var keep = List(u8).init(self.a);
    defer keep.deinit();
    var differ: RawList(Session.Changed) = .{};
    defer differ.deinit(self.a);
    var g = self.mu.lock();
    batch.units.push(batch.al, unit);
    var lines = c.span(text.!).lines();
    while (lines.next()) |line| {
        const row = Row.parse(line) ?? continue;
        if (row.kind == "fn") {
            const was = self.base.get(row.name);
            if (was != null and was == row.value) continue;
            const name = mem.dupe(batch.al, u8, row.name);
            differ.push(self.a, .{
                .name = mem.dupe(self.a, u8, row.name),
                .fingerprint = mem.dupe(self.a, u8, row.value)
            });
            // 已有入口仍指向上次装载的版本，其他补丁可经主程序调用它。
            // 新增符号在主程序没有入口，仍须随补丁提供，供同轮其他模块解析。
            if (was != null) {
                if (self.applied.get(name)) |active| {
                    if (active == row.value) continue;
                }
            }
            batch.publish.push(batch.al, name);
            keep.append_slice(name);
            keep.push('\n');
            continue;
        }
        const key = fmt.alloc_print(batch.al, $"{row.kind} {row.name}");
        if (self.base_shapes.get(key)) |was| {
            const moves = row.kind == "struct" and self.world != null and self.world.!.hot_moves.contains(row.name); // 程序说了自己搬
            if (was != row.value and !moves)
                batch.restart.push(batch.al, fmt.alloc_print(batch.al, $"changed the layout of {row.name}"));
        } else if (row.kind == "var") {
            batch.restart.push(batch.al, fmt.alloc_print(batch.al, $"added {row.name}"));
        }
    }
    if (self.changed.get(unit)) |old| {
        for f in old {
            mem.free(self.a, f.name);
            mem.free(self.a, f.fingerprint);
        }
        mem.free(self.a, old);
    }
    self.changed.put(self.a, unit, differ.to_owned_slice(self.a));
    g.deinit();
    if (keep.items.len == 0) return false;
    keep.push(0);
    l.ext.hot_make_patch(m, keep.items.ptr as [*:0]const u8);
    return true;
}

// 中间层给的一行："fn\t名字\t指纹" / "var\t名字\t样子" / "struct\t名字\t样子"
const Row = struct {
    kind: []const u8,
    name: []const u8,
    value: []const u8,

    fn parse(line: []const u8) ?Row {
        const t1 = line.index_of("\t") ?? return null;
        const rest = line[t1 + 1 ..];
        const t2 = rest.index_of("\t") ?? return null;
        return .{ .kind = line[0..t1], .name = rest[0..t2], .value = rest[t2 + 1 ..] };
    }
};

fn since(al: mem.Allocator, t0: time.Instant) []const u8 {
    const ms = t0.elapsed().ms();
    if (ms < 1000) return fmt.alloc_print(al, $"{ms} ms");
    return fmt.alloc_print(al, $"{ms / 1000}.{ms % 1000 / 100} s");
}

// 说明打在标准错误
fn note(text: fmt.Interp) void {
    io.eprint("hot: ");
    io.eprintln(text);
}

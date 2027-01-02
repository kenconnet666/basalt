//*
按内容的缓存（build.md 第 4.3 节）：目标文件的键、清理；整个程序没变时的清单（不生成 IR）、没变就不重链的戳。
*//

import std.core.c;
import std.core.mem;
import std.core.fmt;
import std.io;
import std.io.process;
import std.core.collections.{HashMap, List, RawList, Set};
import basalt.front.load;
import basalt.platform.target as platform;
import basalt.front.checker.{World};
import basalt.llvm.llvm;
import basalt.platform.toolchain;
import std.core.hash;
import std.heap;
import std.core.time;
import std.core.testing;
import std.thread;
import std.thread.sync;

// 目标文件按内容缓存：键是没优化的 IR（bitcode）+ 档、目标、编译器自己；
// 生成 IR 很快，慢的是优化和出目标文件；按 IR 算不用管依赖关系（别的模块改了签名，这个模块的 IR 自然就变了）
pub const Cache = struct {
    dir: []const u8,
    salt: []const u8, // 档、目标、编译器（大小和修改时间）
};

// 工具链：clang 的路径（目录名带着版本；换了工具链，用它的运行时库、lld、LTO 出的东西缓存就不认）
pub fn toolchain_stamp(al: mem.Allocator) []const u8 {
    const cc = toolchain.binary(al, toolchain.install_dir(al), "clang") ?? return "?";
    return cc.path;
}

// 编译器自己：可执行文件的大小和修改时间（换了编译器缓存就不认）
pub fn compiler_stamp(al: mem.Allocator) []const u8 {
    const exe = (process.exe_path(al) catch null) ?? return "?";
    const st = io.blocking().stat(exe) catch return "?";
    return fmt.alloc_print(al, $"{st.size}:{st.modified_ns}");
}

// 清理缓存：最多二十分钟清一次（目录里的 prune.stamp 记着上次），
// 删掉一个星期没用到的（用到时 touch 过）
// 缓存的目标文件至多留这么多（自己定的，同 ccache 的 max_size：编译器自己一改，所有模块的键都变，旧的一夜之间就是几万个；
// 一个文件夹里文件太多时 Windows 上建文件、找文件都慢下来——CI 的工作树一天跑十几遍，攒到五万多个，用例那一步从两分钟拖到四十多分钟）
const cache_max_files: usize = 20000;

const cache_max_bytes: u64 = 4 << 30;

const CacheFile = struct { path: []const u8, modified: i64, size: u64 };

// 至多二十分钟清一次：一周没用过的删掉；还超过上面的个数、大小时从最旧的删起
pub fn prune_cache(al: mem.Allocator, dir: []const u8) void {
    var fs = io.blocking();
    const stamp = fmt.alloc_print(al, $"{dir}/prune.stamp");
    const now = time.unix() * 1000000000; // 和文件的修改时间一样是 Unix 时间（纳秒）
    if (fs.stat(stamp)) |st| {
        if (now - st.modified_ns < 20 * 60 * 1000000000) return;
    } else |_| {}
    io.write_file(fs, stamp, "") catch return;
    const week: i64 = 7 * 24 * 3600 * 1000000000;
    const entries = fs.read_dir(al, dir) catch return;
    var live = List(CacheFile).init(al);
    defer live.deinit();
    var total: u64 = 0;
    for e in entries {
        if (e.is_dir or !(e.name.ends_with(".o") or e.name.ends_with(".cimport") or e.name.ends_with(".deps")))
            continue;
        const path = fmt.alloc_print(al, $"{dir}/{e.name}");
        const st = fs.stat(path) catch continue;
        if (now - st.modified_ns > week) {
            fs.delete(path) catch {};
            continue;
        }
        live.push(.{ .path, .modified = st.modified_ns, .size = st.size });
        total += st.size;
    }
    if (live.items.len <= cache_max_files and total <= cache_max_bytes) return;
    live.items.sort_by(|x, y| => x.modified < y.modified); // 最旧的在前
    var count = live.items.len;
    for f in live.items {
        if (count <= cache_max_files and total <= cache_max_bytes) break;
        fs.delete(f.path) catch {};
        count -= 1;
        total -= f.size;
    }
}

// 模块的键：没优化的 IR 的 bitcode 和 salt 的 BLAKE3，取前 16 个字节写成十六进制
pub fn cache_key(al: mem.Allocator, api: *const llvm.Api, m: *llvm.Module, salt: []const u8) []const u8 {
    const buf = api.write_bitcode_to_memory_buffer(m);
    defer api.dispose_memory_buffer(buf);
    var h = hash.Blake3.init();
    if (api.get_buffer_start(buf)) |p| h.update(p[0..api.get_buffer_size(buf)]);
    h.update(salt);
    var d: [16]u8 = undefined;
    h.final(&d);
    var out = List(u8).init(al);
    for byte in d { out.append_slice(fmt.alloc_print(al, $"{byte:02x}")); }
    return out.to_owned_slice();
}

// 目标文件旁边写一份 IR（x.o → x.ll）
// 缓存里的目标文件能不能用：在、不是空的、开头不全是 0。写缓存是先写临时文件再改名（io.write_atomic），但改名前没刷盘：
// 断电时改名先落了盘、数据没落，留下一个长度对、内容全是 0 的文件，命中缓存就一直链接失败（2026-12-21 重启以后 4000 多个）。
// 每个都刷盘太慢（每个几毫秒），改成用的时候读开头 16 个字节核对，坏的删掉当没命中、重新编
pub fn cache_entry_ok(path: []const u8) bool {
    if (!trust_seen_objects) return object_ok(path);
    if (seen_ok(path)) return true;
    if (!object_ok(path)) return false;
    good.lock.with_lock(|| => {
        if (!good.paths.contains(path)) _ = good.paths.put(mem.c_allocator(), mem.dupe(mem.c_allocator(), u8, path));
    });
    return true;
}

// 一个进程里跑几百个构建的（test-cases）：看过是好的不再看（清理只删一周没用的，不会动它们）
pub var trust_seen_objects = false;
const Good = struct { lock: sync.Mutex = .{}, paths: Set([]const u8) = .{} };
var good = Good{};

pub fn seen_ok(path: []const u8) bool {
    if (!trust_seen_objects) return false;
    var g = good.lock.lock();
    defer g.deinit();
    return good.paths.contains(path);
}

fn object_ok(path: []const u8) bool {
    const fs = io.blocking();
    const f = fs.open(path, .{ .read = true }) catch return false;
    var head: [16]u8 = undefined;
    const n = f.read(fs, &head) catch { f.close(fs); return false; }; // 读不了不等于是坏的：不删
    f.close(fs);
    for b in head[0..n] {
        if (b != 0) return true;
    }
    fs.delete(path) catch {};
    return false;
}

/// 放进缓存。名字由内容定，已经有好的一份就用它、不换：几个进程同时编出同一份时，换掉的那一刻别的进程正好在链接，
/// 会说找不到这个文件（2026-12-29 发版预检碰到；--emit-llvm 的构建不查缓存，每次都来换）
pub fn keep_in_cache(al: mem.Allocator, path: []const u8, bytes: []const u8) bool {
    if (object_ok(path)) return true;
    io.write_atomic(io.blocking(), al, path, bytes) catch return io.exists(io.blocking(), path); // 换不上，可是已经有了：别的构建刚放好
    return true;
}

// 正在编的目标文件（这个进程里）：几个构建同时要同一份时一个编、别的等它编完用它的。用例语料几十个一起编，标准库的模块都一样，
// 换了编译器、标准库以后缓存是空的，原来每个用例各编一遍（2026-12-25 量的，见 build.md 第 4.3 节）
const Making = struct {
    lock: sync.Mutex = .{},
    done: sync.Condition = .{},
    paths: Set([]const u8) = .{}, // 字是在编的那个线程的，它拿掉以前一直在
};

var making = Making{};

// 归这个线程编是 true，编完（没编成也是）要 end_making；别人正在编的等它完，给 false：再看一次缓存，还没有就再来
pub fn begin_making(path: []const u8) bool {
    var g = making.lock.lock();
    defer g.deinit();
    if (making.paths.put(mem.c_allocator(), path)) return true; // 原来没有：归自己
    while (making.paths.contains(path)) making.done.wait(&g);
    return false;
}

pub fn end_making(path: []const u8) void {
    making.lock.with_lock(|| => { making.paths.remove(path); });
    making.done.broadcast();
}

test "同一份目标文件只有一个线程在编，别的等它编完" {
    var inside: u32 = 0;
    var most: u32 = 0;
    var made: u32 = 0;
    const Shared = struct { inside: *u32, most: *u32, made: *u32 };
    const x = Shared{ .inside = &inside, .most = &most, .made = &made };
    const go: *fn (Shared) void = |s| => {
        while (!begin_making("same.o")) {
            if (#atomic_load(s.made, .acquire) != 0) return; // 别人编好了
        }
        defer end_making("same.o");
        if (#atomic_load(s.made, .acquire) != 0) return;
        const n = #atomic_rmw(s.inside, .add, 1, .acq_rel) + 1;
        _ = #atomic_rmw(s.most, .max, n, .acq_rel);
        thread.sleep(.from_ms(5));
        _ = #atomic_rmw(s.inside, .sub, 1, .acq_rel);
        _ = #atomic_rmw(s.made, .add, 1, .acq_rel);
    };
    const a = testing.allocator();
    var all: [8]thread.Thread(void) = undefined;
    for *t in all { t.* = try thread.spawn(a, .{}, go, .{x}); }
    for *t in all { t.join(); }
    try #expect(made == 1 and most == 1);
}

/// 每一份内容的哈希，按第几个记。一直留着的构建（live.bsl）带到下一次：没改的模块不再算——界面库的程序十来 MB 的源码和字体，
/// 没改动的构建原来每次都算一遍。改了哪个用 changed 说
pub const Hashes = struct {
    list: RawList(?[32]u8) = .{},

    fn get(self: *Hashes, al: mem.Allocator, i: usize, data: []const u8) []const u8 {
        while (self.list.items.len <= i) self.list.push(al, null);
        const x = &self.list.items[i];
        if (x.* == null) {
            var h = hash.Blake3.init();
            h.update(data);
            var d: [32]u8 = undefined;
            h.final(&d);
            x.* = d;
        }
        return &x.*.!;
    }

    pub fn changed(self: *Hashes, i: usize) void {
        if (i < self.list.items.len) self.list.items[i] = null;
    }
};

// 整个程序的指纹：缓存的盐（档、目标、编译器）、CPU 档、模糊测试块，每个模块的路径和文字，#embed_file 读进来的文件，每个包的 package.jsonc（大小、修改时间）
pub fn program_fingerprint(
    al: mem.Allocator, p: *const load.Program, w: *const World, salt: []const u8, cpu: []const u8,
    fuzz_part: []const u8,
    texts: *Hashes, embedded: *Hashes
) []const u8 {
    var h = hash.Blake3.init();
    for x in ([_][]const u8{ salt, cpu, fuzz_part }) {
        h.update(x);
        h.update("\x00");
    }
    h.update(if (p.entry_only) "one file\x00" else "package\x00"); // 测试表不一样：只要入口文件的，还是整个包的
    for u, i in p.units.items, [0..) {
        h.update(u.key);
        h.update("\x00");
        h.update(texts.get(al, i, u.text));
    }
    for x, i in w.embedded.items, [0..) {
        h.update(x.path);
        h.update("\x00");
        h.update(embedded.get(al, i, x.data));
    }
    for pk in p.packages.items {
        if (pk.implicit) continue;
        const st = load.stat(io.path.join(al, pk.dir, "package.jsonc")) ?? {
            h.update("?");
            continue;
        };
        h.update(fmt.alloc_print(al, $"{st.size}:{st.modified_ns}"));
    }
    var d: [16]u8 = undefined;
    h.final(&d);
    var out = List(u8).init(al);
    for byte in d { out.append_slice(fmt.alloc_print(al, $"{byte:02x}")); }
    return out.to_owned_slice();
}

// 上次同一个指纹的目标文件（第一行是指纹，下面一行一个）都还在：放进 objs
pub fn reuse_objects(al: mem.Allocator, fp_path: []const u8, fp: []const u8, objs: *RawList([]const u8)) bool {
    const text = io.read_file(io.blocking(), al, fp_path) catch return false;
    var it = text.lines();
    if ((it.next() ?? return false) != fp) return false;
    // 不在这里一个个查在不在（Windows 上 stat 一次 0.3 ms，几十个就是一二十毫秒）：没变的程序多半不用重链，
    // 要重链时 build 再查（缓存清理时删掉了就照常生成一遍）
    var list = List([]const u8).init(al);
    defer list.deinit();
    while (it.next()) |o| list.push(o);
    if (list.items.len == 0) return false;
    objs.append_slice(al, list.items);
    return true;
}

pub fn save_objects(al: mem.Allocator, fp_path: []const u8, fp: []const u8, objs: []const []const u8) void {
    var text = List(u8).init(al);
    defer text.deinit();
    text.append_slice(fp);
    for o in objs {
        text.push('\n');
        text.append_slice(o);
    }
    io.write_file(io.blocking(), fp_path, text.items) catch {};
}

// 链接的指纹：没变就不再链接（2026-12-13 用 VTune 量过：Windows 上缓存都命中的小程序，1.4 s 里链接占 1.2 s，是 clang 驱动和 lld 开关文件、起进程）。
// 缓存目录里按内容起名的目标文件（content_dirs：模块的、包里的 C 的）只看路径——用到时会 touch，修改时间不算数；
// 别的（给的库、预载的桩）看路径、大小、修改时间；加上链接参数、输出的路径、目标、工具链和编译器自己。
// 2026-12-24 以前包里的 C 的目标文件也看修改时间：它每次命中都被 touch，带 C 的程序没改也每次重链（界面库的窗口 0.7 秒）
pub fn link_stamp(
    al: mem.Allocator, tc: toolchain.Toolchain, t: platform.Target, content_dirs: []const []const u8,
    objs: []const []const u8, extra: []const []const u8, exe: []const u8
) []const u8 {
    var h = hash.Blake3.init();
    var blk = io.blocking();
    for o in objs {
        h.update(o);
        h.update("\x00");
        var by_content = false;
        for dir in content_dirs {
            if (o.starts_with(dir)) by_content = true;
        }
        if (by_content) continue;
        const st = blk.stat(o) catch {
            h.update("?");
            continue;
        };
        h.update(fmt.alloc_print(al, $"{st.size}:{st.modified_ns}"));
    }
    for x in extra {
        h.update(x);
        h.update("\x00");
    }
    for x in ([_][]const u8{ exe, tc.clang, c.span(t.triple()), compiler_stamp(al) }) {
        h.update(x);
        h.update("\x00");
    }
    var d: [16]u8 = undefined;
    h.final(&d);
    var out = List(u8).init(al);
    for byte in d { out.append_slice(fmt.alloc_print(al, $"{byte:02x}")); }
    return out.to_owned_slice();
}

/// 链接成品 exe 时的中间文件（上次怎么链的 .link、给 lld 的参数 .rsp）放哪：在缓存里，不丢在成品旁边——
/// basalt build main.bsl -o 我的.exe 以后文件夹里只多出程序自己（2027-01-01；以前在旁边，误提交过）。一个产物一份：同一个文件夹里
/// 几个程序一起编，共用一份的话，甲会照乙写的参数去链（2027-01-02：八个 wasm 一起编，三成的报成功、文件没有）
pub fn link_note(al: mem.Allocator, cache_root: []const u8, exe: []const u8, kind: []const u8) []const u8 {
    const whole = io.path.absolute(al, exe) catch exe;
    const dir = fmt.alloc_print(al, $"{cache_root}/link");
    io.blocking().make_path(dir) catch {}; // 建不了的由写文件的报
    return fmt.alloc_print(al, $"{dir}/{io.path.file_name(exe)}-{hash.rapidhash(whole, 0):x}.{kind}");
}

/// 和 exe 一起链出来的，在它旁边：调试信息、动态库的导入库（Windows；别的系统在 exe 里面）。现在没有的不给
pub fn linked_beside(al: mem.Allocator, exe: []const u8) []const []const u8 {
    var out = List([]const u8).init(al);
    const stem = exe[0 .. exe.len - io.path.extension(exe).len];
    for end in [_][]const u8{ ".pdb", ".lib" } {
        const path = fmt.alloc_print(al, $"{stem}{end}");
        if ((end == ".pdb" or exe.ends_with(".dll")) and io.exists(io.blocking(), path)) out.push(path);
    }
    return out.to_owned_slice();
}

// 链出来的几样现在的大小、修改时间；exe 没有是 null
fn outputs_now(al: mem.Allocator, exe: []const u8) ?[]const u8 {
    const st = io.blocking().stat(exe) catch return null;
    var out = List(u8).init(al);
    out.print($"{st.size}:{st.modified_ns}");
    for path in linked_beside(al, exe) {
        const x = io.blocking().stat(path) catch return null;
        out.print($" {x.size}:{x.modified_ns}");
    }
    return out.to_owned_slice();
}

// 上次链出的几样还在、没被动过（大小、修改时间和记下的一样），指纹也一样：不用再链。note 是 link_note 给的 .link
pub fn same_link(al: mem.Allocator, note: []const u8, exe: []const u8, stamp: []const u8) bool {
    const now = outputs_now(al, exe) ?? return false;
    const saved = io.read_file(io.blocking(), al, note) catch return false;
    return saved == fmt.alloc_print(al, $"{stamp} {now}");
}

pub fn remember_link(al: mem.Allocator, note: []const u8, exe: []const u8, stamp: []const u8) void {
    const now = outputs_now(al, exe) ?? return;
    io.write_file(io.blocking(), note, fmt.alloc_print(al, $"{stamp} {now}")) catch {};
}

// ---------------------------------------------------------------- 包里的 C / C++（同 ccache 的直接模式）

/// 包里的 C / C++ 的目标文件放哪：每个项目自己一份（用户 2026-12-09 定，build.md 第 4.3 节）
pub fn c_cache_dir(al: mem.Allocator, cache_root: []const u8) []const u8 {
    return fmt.alloc_print(al, $"{cache_root}/c");
}

// 编 src（argv 是 clang 和参数，不带 -c / -o）：以前拿同样的参数编过、读过的文件（clang -MD 列的，连系统的头文件）内容都没变的，
// 直接给那时的目标文件。目标文件的名字由参数和这些内容定，几个构建同时跑、来回切分支都不会拿错。编不成是 null（已经报了）。
// 认不出的只有一种：头文件搜索路径靠前的地方后来新放了同名的（ccache 也这样）
pub fn c_object(
    al: mem.Allocator, dir: []const u8, argv: []const []const u8, src: []const u8, what: []const u8
) ?[]const u8 {
    var seen = SeenFiles.init();
    defer seen.deinit();
    return c_cached(al, dir, argv, src, &seen) ?? c_compile(al, dir, argv, src, what, false, &seen);
}

// 它在缓存里的键：参数、源文件的路径
fn c_key(al: mem.Allocator, argv: []const []const u8, src: []const u8) []const u8 {
    var h = hash.Blake3.init();
    h.update("basalt c object 1");
    h.update(toolchain_stamp(al));
    for x in argv { h.update(x); h.update("\x00"); }
    h.update(src);
    return hex16(al, &h);
}

// 以前编过、读过的文件都没变的那个目标文件
fn c_cached(
    al: mem.Allocator, dir: []const u8, argv: []const []const u8, src: []const u8, seen: *SeenFiles
) ?[]const u8 {
    const key = c_key(al, argv, src);
    const list = fmt.alloc_print(al, $"{dir}/{key}.deps");
    const found = old_deps(al, list, seen) ?? return null;
    const obj = fmt.alloc_print(al, $"{dir}/{key}-{found}.o");
    if (!cache_entry_ok(obj)) return null;
    io.blocking().touch(obj) catch {}; // 清理时按最近用到的算
    io.blocking().touch(list) catch {};
    return obj;
}

// alone：clang 起成单独的进程（几个一起编时：进程内的 clang 同时只能跑一个）
fn c_compile(
    al: mem.Allocator, dir: []const u8, argv: []const []const u8, src: []const u8, what: []const u8, alone: bool,
    seen: *SeenFiles
) ?[]const u8 {
    const key = c_key(al, argv, src);
    const list = fmt.alloc_print(al, $"{dir}/{key}.deps");
    io.blocking().make_path(dir) catch {};
    const tmp = fmt.alloc_print(al, $"{dir}/{key}.{time.Instant.now().ns}-{thread.current_id()}");
    const made = fmt.alloc_print(al, $"{tmp}.o");
    const dep = fmt.alloc_print(al, $"{tmp}.d");
    defer io.blocking().delete(dep) catch {};
    var args = RawList([]const u8){};
    defer args.deinit(al);
    args.append_slice(al, argv);
    args.append_slice(al, &.{ "-MD", "-MF", dep, "-c", src, "-o", made });
    if (!(if (alone) run_process(al, args.items, what) else run_tool(al, args.items, what))) return null;
    const text = io.read_file(io.blocking(), al, dep) catch return made; // 没有清单（不是 clang）：用这一次的，不留给以后
    const all = write_deps(al, list, depfile(al, text), seen) ?? return made;
    const obj = fmt.alloc_print(al, $"{dir}/{key}-{all}.o");
    io.blocking().rename(made, obj) catch return if (cache_entry_ok(obj)) obj else made; // 别的构建已经放好了一样的
    return obj;
}

/// 一个要编的 C / C++ 源文件
pub const CJob = struct { argv: []const []const u8, src: []const u8, obj: ?[]const u8 = null };

const CWork = struct {
    dir: []const u8,
    jobs: []*CJob,
    next: usize = 0,
    failed: bool = false,
    alone: bool,
    seen: *SeenFiles
};

// 一批 C / C++ 源文件。以前编过、没变的先挑出来（一个线程、每个头文件只问一次）；剩下的少就一个个在进程内编，
// 多（接一个大的 C++ 库）就几个一起编，各起各的 clang 进程——进程内的 clang 有全局状态，同时只能跑一个
// （Jolt 的一百四十个源文件原来排着队，六分钟，现在三十秒；2026-12-26）。threads 是 0 时照 CPU 的核数。有编不成的给 false（报过了）
pub fn c_objects(al: mem.Allocator, dir: []const u8, jobs: []CJob, threads: usize) bool {
    var seen = SeenFiles.init();
    defer seen.deinit();
    var left: RawList(*CJob) = .{};
    defer left.deinit(al);
    for *j in jobs {
        j.obj = c_cached(al, dir, j.argv, j.src, &seen);
        if (j.obj == null) left.push(al, j);
    }
    if (left.items.len == 0) return true;
    const want = if (threads != 0) threads else #min(thread.cpu_count(), 32);
    const alone = left.items.len >= 4 and want > 1 and io.exists(io.blocking(), left.items[0].argv[0]);
    var work = CWork{ .dir, .jobs = left.items, .alone, .seen = &seen };
    var list = List(thread.Thread(void)).init(al);
    defer list.deinit();
    if (alone) {
        for _ in [1..#min(want, left.items.len)) {
            list.push(thread.spawn(heap.gpa(), .{ .name = "c" }, c_loop, .{&work}) catch break);
        }
    }
    c_loop(&work);
    for *t in list.items { t.join(); }
    for j in left.items { if (j.obj) |x| { j.obj = mem.dupe(al, u8, x); mem.free(heap.gpa(), x); } }
    return !work.failed;
}

fn c_loop(work: *CWork) void {
    while (true) {
        const i = #atomic_rmw(&work.next, .add, 1, .relaxed);
        if (i >= work.jobs.len or #atomic_load(&work.failed, .acquire)) return;
        const j = work.jobs[i];
        var arena = mem.Arena.init(heap.gpa()); // 每个线程用自己的：外面那个区不能几个线程一起用
        defer arena.deinit();
        const al = arena.allocator();
        if (c_compile(
            al, work.dir, j.argv, j.src, fmt.alloc_print(al, $"compiling {j.src}"), work.alone, work.seen
        )) |obj| {
            j.obj = mem.dupe(heap.gpa(), u8, obj);
        } else {
            #atomic_store(&work.failed, true, .release);
        }
    }
}

fn hex16(al: mem.Allocator, h: *hash.Blake3) []const u8 {
    var d: [16]u8 = undefined;
    h.final(&d);
    var out = List(u8).init(al);
    for b in d { out.append_slice(fmt.alloc_print(al, $"{b:02x}")); }
    return out.to_owned_slice();
}

/// 一次核对里问过的文件：几百个源文件 include 同一批头文件，每个文件只问一次系统、只读一次（Jolt 的一百四十个源文件各读四百个头文件，
/// 原来每次构建问五万多遍，十秒；2026-12-26）。几个线程一起用；别留到下一次构建——文件会变
pub const SeenFiles = struct {
    lock: sync.Mutex = .{},
    arena: mem.Arena,
    stats: HashMap([]const u8, ?io.Stat) = .{},
    hashes: HashMap([]const u8, Hashed) = .{},

    const Hashed = struct { size: u64, modified: i64, hash: []const u8 };

    pub fn init() SeenFiles {
        return .{ .arena = mem.Arena.init(heap.gpa()) };
    }

    pub fn deinit(self: *SeenFiles) void {
        self.arena.deinit();
    }

    // 没有这个文件是 null。问系统的时候不占着锁；两个线程同时问同一个也只是多问一遍
    fn stat(self: *SeenFiles, path: []const u8) ?io.Stat {
        var st: ?io.Stat = null;
        if (self.asked(path, &st)) return st;
        st = load.stat(path);
        var g = self.lock.lock();
        defer g.deinit();
        const a = self.arena.allocator();
        if (!self.stats.contains(path)) self.stats.put(a, mem.dupe(a, u8, path), st);
        return st;
    }

    fn asked(self: *SeenFiles, path: []const u8, out: *?io.Stat) bool {
        var g = self.lock.lock();
        defer g.deinit();
        out.* = self.stats.get(path) ?? return false;
        return true;
    }

    // 内容的哈希；大小、修改时间是 st 那样时读过的不重读
    fn hash(self: *SeenFiles, al: mem.Allocator, path: []const u8, st: io.Stat) ?[]const u8 {
        if (self.hashed(path, st)) |x| return x;
        const x = file_hash(al, path) ?? return null;
        var g = self.lock.lock();
        defer g.deinit();
        const a = self.arena.allocator();
        self.hashes.put(a, mem.dupe(a, u8, path), .{
            .size = st.size,
            .modified = st.modified_ns,
            .hash = mem.dupe(a, u8, x)
        });
        return x;
    }

    fn hashed(self: *SeenFiles, path: []const u8, st: io.Stat) ?[]const u8 {
        var g = self.lock.lock();
        defer g.deinit();
        const x = self.hashes.get(path) ?? return null;
        return if (x.size == st.size and x.modified == st.modified_ns) x.hash else null;
    }
};

// 一个文件一行：“大小 修改时间 内容的哈希 路径”。大小、修改时间都没变就信记着的哈希，不然重读
//（构建每次都重写生成的头文件，内容一样时修改时间也变）。给出全部内容合起来的哈希；有文件没了是 null。
// “整个构建没变”的记录（fresh.bsl）也拿它比包里的 C 读过的文件
pub fn old_deps(al: mem.Allocator, list: []const u8, seen: *SeenFiles) ?[]const u8 {
    const text = io.read_file(io.blocking(), al, list) catch return null;
    var h = hash.Blake3.init();
    var it = text.split("\n");
    var any = false;
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var part = line.split(" ");
        const size = fmt.parse_int(u64, part.next() ?? return null, 10) catch return null;
        const modified = fmt.parse_int(i64, part.next() ?? return null, 10) catch return null;
        const old = part.next() ?? return null;
        const path = part.rest ?? return null; // 剩下的都是路径（里面可以有空格）
        const st = seen.stat(path) ?? return null;
        h.update(path);
        h.update(if (st.size == size and st.modified_ns == modified) old else seen.hash(al, path, st) ?? return null);
        any = true;
    }
    return if (any) hex16(al, &h) else null;
}

// 刚编完：大小、修改时间现问（编的这会儿里改过的要认得出来），内容的哈希问过一样的就不重读
fn write_deps(al: mem.Allocator, list: []const u8, paths: []const []const u8, seen: *SeenFiles) ?[]const u8 {
    var h = hash.Blake3.init();
    var out = List(u8).init(al);
    defer out.deinit();
    for p in paths {
        const st = io.blocking().stat(p) catch return null;
        const x = seen.hash(al, p, st) ?? return null;
        h.update(p);
        h.update(x);
        out.append_slice(fmt.alloc_print(al, $"{st.size} {st.modified_ns} {x} {p}\n"));
    }
    if (paths.len == 0) return null;
    io.write_atomic(io.blocking(), al, list, out.items) catch return null;
    return hex16(al, &h);
}

fn file_hash(al: mem.Allocator, path: []const u8) ?[]const u8 {
    const text = io.read_file(io.blocking(), al, path) catch return null;
    return fmt.alloc_print(al, $"{hash.rapidhash(text, 0):016x}{text.len:x}");
}

// clang -MD 写的清单（make 的写法）里冒号后面的文件，各一次：行尾的反斜杠是续行，“反斜杠 空格”是名字里的空格，$$ 是 $
fn depfile(al: mem.Allocator, text: []const u8) []const []const u8 {
    var out = List([]const u8).init(al);
    var name = List(u8).init(al);
    defer name.deinit();
    var i = (text.index_of(": ") ?? return &.{}) + 2;
    while (i <= text.len) : (i += 1) {
        const ch = if (i < text.len) text[i] else ' ';
        const next = if (i + 1 < text.len) text[i + 1] else ' ';
        if (ch == '\\' and (next == ' ' or next == '#')) {
            name.push(next);
            i += 1;
        } else if (ch == '$' and next == '$') {
            name.push('$');
            i += 1;
        } else if (ch == ' '
                or ch == '\t'
                or ch == '\r'
                or ch == '\n'
                or (ch == '\\' and (next == '\n' or next == '\r'))) {
            if (name.items.len != 0 and !out.items.contains(name.items)) out.push(mem.dupe(al, u8, name.items));
            name.clear();
        } else name.push(ch);
    }
    return out.to_owned_slice();
}

test "C 的依赖清单：续行、名字里的空格、Windows 的反斜杠、重复的只算一次" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const xs = depfile(arena.allocator(), "C:/o/a.o: C:\\x\\a.c \\\r\n  C:/my\\ lib/b.h \\\n  c$$.h c$$.h\n");
    try #expect(xs.len == 3 and xs[0] == "C:\\x\\a.c" and xs[1] == "C:/my lib/b.h" and xs[2] == "c$.h");
}

test "C 的目标文件按内容缓存：头文件重写成一样的照用上次的，改了重编，改回来又是原来那个" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const al = arena.allocator();
    const clang = toolchain.binary(al, toolchain.install_dir(al), "clang") ?? return error.skip;
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-c-cache-test");
    defer tmp.deinit();
    const src = tmp.file(al, "a.c");
    const head = tmp.file(al, "a.h");
    try io.write_file(io.blocking(), src, "#include \"a.h\"\nint f(void) { return N; }\n");
    try io.write_file(io.blocking(), head, "#define N 1\n");
    const argv = [_][]const u8{ clang.path, "-O0" };
    const store = tmp.file(al, "c");
    const one = c_object(al, store, &argv, src, "a").!;
    const when = (try io.blocking().stat(one)).modified_ns;
    try io.write_file(io.blocking(), head, "#define N 1\n");
    try #expect(c_object(al, store, &argv, src, "a").! == one and when != 0);
    try io.write_file(io.blocking(), head, "#define N 2\n");
    const two = c_object(al, store, &argv, src, "a").!;
    try #expect(two != one);
    try io.write_file(io.blocking(), head, "#define N 1\n");
    try #expect(c_object(al, store, &argv, src, "a").! == one);
    try #expect(c_object(al, store, &.{ clang.path, "-O1" }, src, "a").! != one);
}

//*
构建（自举 ④ 的驱动，照 C++ 的 compiler/build/driver.cpp 的 build 搭最小的一条）：装模块 → 检查（诊断打出来）→ 每个模块一个 LLVM 模块、
生成、优化、出目标文件 → 运行时（runtime/basalt_rt.c，按时间缓存）→ 用工具链的 clang 当链接的驱动（lld）链成可执行文件。
还没做的（docs/plan.md 的自举一行）：按内容缓存目标文件、几个模块并行生成、包里的 C 源文件和 "libs"、export 的头文件、ThinLTO、
覆盖率、消毒器、热重载、模糊测试。

    var r = build.build(a, "main.bsl", .{});   // r.exe 是产物
*//

import builtin;
import std.core.c;
import std.core.mem;
import std.core.fmt;
import std.core.io;
import std.core.io.process;
import std.core.collections.{List};
import .load;
import .syntax.doc;
import .sema.types;
import .sema.checker.{World, Span, Severity, check_world};
import .codegen.emit;
import .codegen.llvm;
import .codegen.target;
import .codegen.toolchain;
import std.core.thread;
import std.core.hash;
import std.core.time;
import .cinterop.cheader;
import .sema.hir;

pub const Options = struct {
    release: bool = false,
    tests: bool = false, // 测试构建：test 块、生成的 main 跑测试表
    out_dir: []const u8 = "basalt-out/selfhost", // 和 C++ 版的缓存（basalt-out/obj）分开：同名的目标文件会互相盖掉
    hints: bool = false, // 弱警告也打出来
    emit_llvm: bool = false, // 每个目标文件旁边写一份优化后的 IR（.ll），查后端的问题用
    jobs: u32 = 0, // 几个模块同时生成；0 是按 CPU 的核数（最多 16）
    sanitize: u8 = 0, // --sanitize=address / thread：1、2（同 builtin.sanitize）；thread 只在 Linux
    profile: bool = false, // --profile：编进 Tracy 的客户端（std.core.prof 报过去；builtin.profile）
};

pub const Result = struct {
    ok: bool,
    exe: []const u8 = "", // 从 build 收的分配器分配
};

pub fn build(a: mem.Allocator, input: []const u8, opts: Options) Result {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const dir = toolchain.compiler_dir(al) orelse dir_of_exe(al);
    const tc = toolchain.find(al, dir) orelse {
        io.eprintln("error: can't find the toolchain (clang) or runtime/basalt_rt.c; run tools/toolchain.ps1 (Windows) or tools/toolchain.sh (Linux)");
        return .{ .ok = false };
    };
    var reader = load.CReader{ .root = tc.root, .clang_exe = tc.clang, .triple = c.span(target.triple) };
    defer reader.deinit();
    var p = load.Program.init(a);
    defer p.deinit();
    p.tests = opts.tests;
    p.test_runner = opts.tests;
    p.c_reader = &reader;
    const loaded = p.load(input);
    for (p.diags.items) |d| print_load_diag(al, d);
    if (!loaded) {
        io.eprintln($"error: can't load {input}: {p.failure}");
        return .{ .ok = false };
    }
    var tt = types.TypeTable.init(al);
    defer tt.deinit();
    // 测试构建只要根包的 test 块（依赖包的是 lazy 的单元：std 和别的包自己的测试不跑、不查，同 C++ 的驱动）
    var mine: List(bool) = .{};
    defer mine.deinit(al);
    if (opts.tests) for (p.units.items) |u| mine.push(al, !u.lazy).!;
    var w = World{ .a = al, .prog = &p, .types = &tt, .opts = .{ .tests = opts.tests, .release = opts.release, .test_modules = mine.items, .sanitize = opts.sanitize, .profile = opts.profile } };
    w.setup();
    check_world(&w);
    w.adjust_warnings();
    var lines = Lines.init(al, &p);
    var errors: u32 = p.diags.items.len as u32; // 装模块时报的（import 找不到、语法错）都是错误
    for (w.diags.items) |d| {
        if (d.severity == .hint and !opts.hints) continue;
        if (d.severity == .error_) errors += 1;
        print_diag(al, &lines, d.severity, d.code, d.span, d.message);
        for (d.notes.items) |n| print_diag(al, &lines, .note, "", n.span, n.message);
    }
    if (errors != 0) return .{ .ok = false };
    if (!opts.tests and w.main == null) {
        io.eprintln($"error: {input} has no 'pub fn main() void'");
        return .{ .ok = false };
    }

    // 生成：每个模块一个 LLVM 模块、一个目标文件
    var l = emit.Llvm.open(a) catch {
        io.eprintln("error: can't load LLVM (libLLVM next to the compiler)");
        return .{ .ok = false };
    };
    defer l.deinit();
    const api = &l.api;
    target.init(api);
    // 目标在不在（先报清楚；生成的工作线程各自建自己的 TargetMachine）
    const probe = target.machine(api, opts.release) catch {
        io.eprintln("error: no x86-64 target in LLVM");
        return .{ .ok = false };
    };
    api.dispose_target_machine(probe);
    // 插桩的（消毒器）和不插桩的分开放（同 C++ 的驱动）
    const kind = fmt.alloc_print(al, $"{if (opts.release) "release" else "debug"}{san_suffix(opts.sanitize)}{if (opts.profile) "_prof" else ""}").!;
    const suffix = if (opts.tests) "_test" else "";
    const obj_dir = fmt.alloc_print(al, $"{opts.out_dir}/obj/{kind}{suffix}").!;
    make_dirs(al, obj_dir);
    var objs: List([]const u8) = .{};
    defer objs.deinit(al);
    const cache = Cache{ .dir = fmt.alloc_print(al, $"{opts.out_dir}/cache/obj").!, .salt = fmt.alloc_print(al, $"{kind}{suffix}/{c.span(target.triple)}/{compiler_stamp(al)}").! };
    make_dirs(al, cache.dir);
    if (!compile_all(a, api, &w, opts, obj_dir, cache, &objs, al)) return .{ .ok = false };
    prune_cache(al, cache.dir);

    // 运行时、包里的 C / C++、链接
    const rt_dir = fmt.alloc_print(al, $"{opts.out_dir}/rt{san_suffix(opts.sanitize)}").!;
    make_dirs(al, rt_dir);
    if (!runtime_objects(al, tc, rt_dir, opts.sanitize, &objs)) return .{ .ok = false };
    const name = p.units.items[0].prefix; // 入口模块的前缀（包里的是 包名.路径，散文件是文件名；同 C++ 的驱动）
    // 绝对路径：起它的时候不按 PATH 找、也不看当前目录怎么写
    const out = if (is_absolute(opts.out_dir)) opts.out_dir else fmt.alloc_print(al, $"{(process.cwd(al) catch ".")}/{opts.out_dir}").!;
    var link_args: List([]const u8) = .{};
    defer link_args.deinit(al);
    if (!c_side(al, tc, &p, &w, opts, out, obj_dir, &objs, &link_args)) return .{ .ok = false };
    if (san_flag(opts.sanitize)) |f| link_args.push(al, f).!; // clang 驱动链上消毒器的运行时
    if (opts.profile and !profiler_objects(al, tc, rt_dir, &objs, &link_args)) return .{ .ok = false }; // Tracy 的客户端
    const exe = fmt.alloc_print(a, $"{out}/bin/{kind}/{name}{suffix}{if (builtin.os == .windows) ".exe" else ""}").!;
    make_dirs(al, load.dir_of(exe));
    if (!link(al, tc, objs.items, link_args.items, exe)) {
        mem.free(a, exe);
        return .{ .ok = false };
    }
    if (builtin.os == .windows and opts.sanitize == 1) {
        // Windows 的 ASan 是动态库（它又用 llvm-mingw 的 libc++ / libunwind）：拷到 exe 旁边（只装了我们的工具链也能跑；同 C++ 的驱动）
        for ([_][]const u8{ "libclang_rt.asan_dynamic-x86_64.dll", "libc++.dll", "libunwind.dll" }) |dll| {
            const to = fmt.alloc_print(al, $"{load.dir_of(exe)}{dll}").!;
            if (toolchain.exists(to)) continue;
            const bytes = io.read_file(io.blocking(), al, fmt.alloc_print(al, $"{load.dir_of(tc.clang)}{dll}").!) catch {
                io.eprintln($"error: can't read {dll} from the toolchain");
                return .{ .ok = false };
            };
            io.write_file(io.blocking(), to, bytes) catch {
                io.eprintln($"error: can't copy {dll} next to the program");
                return .{ .ok = false };
            };
        }
    }
    return .{ .ok = true, .exe };
}

// 目标文件按内容缓存（同 C++ 的 object_cache_key，build.md 第 4.3 节）：键是没优化的 IR（bitcode）+ 档、目标、编译器自己；
// 生成 IR 很快，慢的是优化和出目标文件；按 IR 算不用管依赖关系（别的模块改了签名，这个模块的 IR 自然就变了）
const Cache = struct {
    dir: []const u8,
    salt: []const u8, // 档、目标、编译器（大小和修改时间）
};

// 编译器自己：可执行文件的大小和修改时间（换了编译器缓存就不认）
fn compiler_stamp(al: mem.Allocator) []const u8 {
    const exe = (process.exe_path(al) catch null) orelse return "?";
    const st = io.blocking().stat(exe) catch return "?";
    return fmt.alloc_print(al, $"{st.size}:{st.modified_ns}").!;
}

// 几个模块同时生成（build.md 第 4.3 节）：工作线程各有自己的 LLVMContext（每个模块一个）、TargetMachine 和 arena，
// 从一个原子的下标里领模块；检查完的 World 只读。结果按模块的顺序排（链接的顺序和串行时一样）
const Work = struct {
    a: mem.Allocator,
    api: *const llvm.Api,
    w: *World,
    opts: Options,
    obj_dir: []const u8,
    cache: Cache,
    next: u32 = 0,
    failed: bool = false,
    results: []?[]const u8, // 每个模块的目标文件（从 a 分配）
};

fn compile_all(a: mem.Allocator, api: *const llvm.Api, w: *World, opts: Options, obj_dir: []const u8, cache: Cache, objs: *List([]const u8), al: mem.Allocator) bool {
    const n = w.prog.units.items.len;
    const results = mem.alloc(al, ?[]const u8, n).!;
    for (results) |*r| r.* = null;
    var work = Work{ .a, .api, .w, .opts, .obj_dir, .cache, .results };
    const want = if (opts.jobs != 0) opts.jobs as usize else #min(thread.cpu_count(), 16);
    const count = #max(1, #min(want, n));
    var threads: List(thread.Thread(void)) = .{};
    defer threads.deinit(al);
    for (1..count) |_| {
        const t = thread.spawn(a, .{ .name = "codegen" }, work_loop, .{&work}) catch break; // 起不了就少几个
        threads.push(al, t).!;
    }
    work_loop(&work); // 这个线程也干
    for (threads.items) |*t| t.join();
    defer for (results) |r| {
        if (r) |x| mem.free(a, x);
    };
    if (#atomic_load(&work.failed, .acquire)) return false;
    for (results) |r| objs.push(al, mem.dupe(al, u8, r.?).!).!;
    return true;
}

fn work_loop(work: *Work) void {
    const tm = target.machine(work.api, work.opts.release) catch {
        #atomic_store(&work.failed, true, .release);
        return;
    };
    defer work.api.dispose_target_machine(tm);
    const n = work.w.prog.units.items.len as u32;
    while (true) {
        const k = #atomic_rmw(&work.next, .add, 1, .relaxed);
        if (k >= n or #atomic_load(&work.failed, .acquire)) break;
        var arena = mem.Arena.init(work.a);
        defer arena.deinit();
        const al = arena.allocator();
        const obj = fmt.alloc_print(al, $"{work.obj_dir}/{work.w.prog.units.items[k].prefix}.o").!;
        if (compile_module(work.a, al, work.api, tm, work.w, k, work.opts, obj, work.cache)) |got| {
            work.results[k] = mem.dupe(work.a, u8, got).!;
        } else {
            #atomic_store(&work.failed, true, .release);
        }
    }
}

// 一个模块：生成、校验，缓存里有就用缓存的目标文件，没有再优化、出目标文件、放进缓存（各自的 LLVMContext）；给出要链的目标文件。
// obj：--emit-llvm 时 IR 写在它旁边（这时不用缓存：要的是优化完的 IR）
fn compile_module(a: mem.Allocator, al: mem.Allocator, api: *const llvm.Api, tm: *llvm.TargetMachine, w: *World, unit: u32, opts: Options, obj: []const u8, cache: Cache) ?[]const u8 {
    const ctx = api.context_create();
    defer api.context_dispose(ctx);
    const path = w.prog.units.items[unit].path;
    const name_z = c.dupe_z(a, path).!;
    defer c.free_z(a, name_z);
    const m = api.module_create_with_name_in_context(name_z.ptr, ctx);
    defer api.dispose_module(m);
    target.prepare(api, m, tm);
    const td = api.create_target_data_layout(tm);
    defer api.dispose_target_data(td);
    var e = emit.Emitter.init(api, a, w, m, td, .{ .checks = !opts.release, .debug_info = true, .sanitize = opts.sanitize });
    defer e.deinit();
    e.emit_unit(unit);
    if (e.unsupported.items.len != 0) {
        for (e.unsupported.items) |u| io.eprintln($"error: {path}: the self-hosted backend can't generate this yet: {u}");
        return null;
    }
    var why: ?[*:0]u8 = null;
    const bad = api.verify_module(m, .return_status, &why) != 0;
    if (why) |x| {
        if (bad) io.eprintln($"error: {path}: invalid IR (a compiler bug): {c.span(x)}");
        api.dispose_message(x);
    }
    if (bad) {
        if (opts.emit_llvm) write_ll(a, api, m, obj); // 校验不过的也写出来（没优化的），查后端的问题正要它
        return null;
    }
    const cached = fmt.alloc_print(al, $"{cache.dir}/{cache_key(al, api, m, cache.salt)}.o").!;
    if (!opts.emit_llvm and toolchain.exists(cached)) {
        io.blocking().touch(cached) catch {}; // 用到了：清理时按最近用到的算
        return cached;
    }
    target.optimize(api, m, tm, .{ .release = opts.release, .sanitize = opts.sanitize }) catch {
        io.eprintln($"error: {path}: the optimizer failed");
        return null;
    };
    if (opts.emit_llvm) write_ll(a, api, m, obj);
    const bytes = target.emit_object(api, a, m, tm) catch {
        io.eprintln($"error: {path}: emitting the object file failed");
        return null;
    };
    defer mem.free(a, bytes);
    io.write_atomic(io.blocking(), al, cached, bytes) catch { // 同目录写临时文件再换掉：几个构建同时跑也读不到写了一半的
        io.eprintln($"error: can't write {cached}");
        return null;
    };
    return cached;
}

// 清理缓存（同 C++ 用的 LLVM pruneCache 的默认策略）：最多二十分钟清一次（目录里的 prune.stamp 记着上次），
// 删掉一个星期没用到的（用到时 touch 过）
fn prune_cache(al: mem.Allocator, dir: []const u8) void {
    var fs = io.blocking();
    const stamp = fmt.alloc_print(al, $"{dir}/prune.stamp").!;
    const now = time.DateTime.now_utc().to_unix() * 1000000000; // 和文件的修改时间一样是 Unix 时间（纳秒）
    if (fs.stat(stamp)) |st| {
        if (now - st.modified_ns < 20 * 60 * 1000000000) return;
    } else |_| {}
    io.write_file(fs, stamp, "") catch return;
    const week: i64 = 7 * 24 * 3600 * 1000000000;
    const entries = fs.read_dir(al, dir) catch return;
    for (entries) |e| {
        if (e.is_dir or !e.name.ends_with(".o")) continue;
        const path = fmt.alloc_print(al, $"{dir}/{e.name}").!;
        const st = fs.stat(path) catch continue;
        if (now - st.modified_ns > week) fs.delete(path) catch {};
    }
}

// 模块的键：没优化的 IR 的 bitcode 和 salt 的 BLAKE3，取前 16 个字节写成十六进制
fn cache_key(al: mem.Allocator, api: *const llvm.Api, m: *llvm.Module, salt: []const u8) []const u8 {
    const buf = api.write_bitcode_to_memory_buffer(m);
    defer api.dispose_memory_buffer(buf);
    var h = hash.Blake3.init();
    if (api.get_buffer_start(buf)) |p| h.update(p[0..api.get_buffer_size(buf)]);
    h.update(salt);
    var d: [16]u8 = undefined;
    h.final(&d);
    var out: List(u8) = .{};
    for (d) |byte| out.append_slice(al, fmt.alloc_print(al, $"{byte:02x}").!).!;
    return out.to_owned_slice(al).!;
}

// 目标文件旁边写一份 IR（x.o → x.ll）
fn write_ll(a: mem.Allocator, api: *const llvm.Api, m: *llvm.Module, obj: []const u8) void {
    const name = fmt.alloc_print(a, $"{obj[0 .. obj.len - 2]}.ll").!;
    defer mem.free(a, name);
    const ll = c.dupe_z(a, name).!;
    defer c.free_z(a, ll);
    var err: ?[*:0]u8 = null;
    if (api.print_module_to_file(m, ll.ptr, &err) != 0) io.eprintln($"warning: can't write {name}");
    if (err) |x| api.dispose_message(x);
}

// 运行时的目标文件（同 C++ 的 runtime_objects 的参数）：源文件比目标文件新才重编
// --profile：Tracy 的客户端（runtime/third_party/tracy，C++；同 C++ 版的 profiler_objects），比目标文件新才重编。
// TRACY_TIMER_FALLBACK：CPU 没有 invariant TSC（WSL 这类虚拟机）时换慢一点的计时器；TRACY_FIBERS：有栈协程切换时报纤程
fn profiler_objects(al: mem.Allocator, tc: toolchain.Toolchain, dir: []const u8, out: *List([]const u8), link_args: *List([]const u8)) bool {
    const src = fmt.alloc_print(al, $"{tc.runtime}/third_party/tracy/TracyClient.cpp").!;
    const obj = fmt.alloc_print(al, $"{dir}/TracyClient.o").!;
    var blk = io.blocking();
    const src_t = (blk.stat(src) catch {
        io.eprintln($"error: can't read {src}");
        return false;
    }).modified_ns;
    const fresh = if (blk.stat(obj)) |st| st.modified_ns >= src_t else |_| false;
    if (!fresh) {
        var argv: List([]const u8) = .{};
        defer argv.deinit(al);
        argv.append_slice(al, &.{ tc.clang, target_flag, "-std=gnu++20", "-O2", "-g", "-w", "-march=x86-64-v3", "-DTRACY_ENABLE", "-DTRACY_TIMER_FALLBACK", "-DTRACY_FIBERS" }).!;
        argv.push(al, fmt.alloc_print(al, $"-I{tc.runtime}/third_party/tracy").!).!;
        argv.push(al, if (builtin.os == .windows) "-gcodeview" else "-fPIC").!;
        argv.append_slice(al, &.{ "-c", src, "-o", obj }).!;
        if (!run_tool(al, argv.items, "compiling Tracy's client")) return false;
    }
    out.push(al, obj).!;
    // Tracy 是 C++：按 C++ 链、运行时静态链进去；它要的系统库
    link_args.append_slice(al, &.{ "--driver-mode=g++", "-static-libstdc++", "-static-libgcc" }).!;
    if (builtin.os == .windows) {
        link_args.append_slice(al, &.{ "-lws2_32", "-ldbghelp", "-ladvapi32", "-luser32", "-lsecur32" }).!;
    } else {
        link_args.append_slice(al, &.{ "-lpthread", "-ldl" }).!;
    }
    return true;
}

// 消毒器的目录后缀、clang 的参数
fn san_suffix(s: u8) []const u8 {
    return if (s == 1) "_asan" else if (s == 2) "_tsan" else "";
}

fn san_flag(s: u8) ?[]const u8 {
    return if (s == 1) "-fsanitize=address" else if (s == 2) "-fsanitize=thread" else null;
}

fn runtime_objects(al: mem.Allocator, tc: toolchain.Toolchain, dir: []const u8, sanitize: u8, out: *List([]const u8)) bool {
    var sources: List([]const u8) = .{};
    defer sources.deinit(al);
    sources.push(al, "basalt_rt.c").!;
    if (builtin.os != .windows) { // Linux 上 panic 的栈回溯读 DWARF 用 libbacktrace（Windows 用系统的 DbgHelp）
        for ([_][]const u8{ "atomic", "backtrace", "dwarf", "elf", "fileline", "mmap", "mmapio", "posix", "print", "simple", "sort", "state" }) |n| sources.push(al, fmt.alloc_print(al, $"third_party/libbacktrace/{n}.c").!).!;
    }
    var blk = io.blocking();
    for (sources.items) |s| {
        const src = fmt.alloc_print(al, $"{tc.runtime}/{s}").!;
        const obj = fmt.alloc_print(al, $"{dir}/{load.name_part(al, s)}.o").!;
        const src_t = (blk.stat(src) catch {
            io.eprintln($"error: can't read {src}");
            return false;
        }).modified_ns;
        const fresh = if (blk.stat(obj)) |st| st.modified_ns >= src_t else |_| false;
        if (!fresh) {
            var argv: List([]const u8) = .{};
            defer argv.deinit(al);
            argv.append_slice(al, &.{ tc.clang, target_flag, "-std=gnu23", "-O2", "-g", "-w", "-march=x86-64-v3", "-ffunction-sections", "-fdata-sections" }).!;
            argv.push(al, fmt.alloc_print(al, $"-I{tc.runtime}").!).!;
            argv.push(al, fmt.alloc_print(al, $"-I{tc.runtime}/third_party/libbacktrace").!).!;
            argv.push(al, if (builtin.os == .windows) "-gcodeview" else "-fPIC").!;
            if (san_flag(sanitize)) |f| argv.push(al, f).!; // 消毒时运行时也插桩
            argv.append_slice(al, &.{ "-c", src, "-o", obj }).!;
            if (!run_tool(al, argv.items, "compiling the runtime")) return false;
        }
        out.push(al, obj).!;
    }
    return true;
}

const target_flag = if (builtin.os == .windows) "--target=x86_64-w64-windows-gnu" else "--target=x86_64-linux-gnu";

// 链接（同 C++ 的 link_exe）：clang 当驱动起 lld；Windows 上调试信息全在 PDB 里
fn link(al: mem.Allocator, tc: toolchain.Toolchain, objs: []const []const u8, extra: []const []const u8, exe: []const u8) bool {
    var argv: List([]const u8) = .{};
    defer argv.deinit(al);
    argv.append_slice(al, &.{ tc.clang, target_flag, "-g", "-o", exe }).!;
    argv.append_slice(al, objs).!;
    argv.append_slice(al, extra).!;
    if (builtin.os == .windows) {
        argv.push(al, fmt.alloc_print(al, $"-Wl,--pdb={exe[0 .. exe.len - 4]}.pdb").!).!;
        // mingw 的 CRT 目标文件带 DWARF，留在 exe 里的话 lldb 只读它、不看 PDB；DbgHelp 读 PDB（panic 的栈回溯）、WaitOnAddress、Winsock、根证书
        argv.append_slice(al, &.{ "-Wl,--strip-debug", "-ldbghelp", "-lsynchronization", "-lws2_32", "-lcrypt32" }).!;
    } else {
        argv.append_slice(al, &.{ "-fuse-ld=lld", "-lm" }).!;
    }
    return run_tool(al, argv.items, "linking");
}

// 包里的 C / C++（syntax.md 第 17.1 节；同 C++ 版的 c_sources）：export 的头文件（out/include/包名.h；"hooks" 时 basalt_std.h 和
// std 的钩子头文件，std.md 第 9 节）先写好，再编包里的源文件、C 头文件模块的包装；"libs"、"lib_dirs"、模块的 "link" 交给链接。
// 有 C++ 的时候按 C++ 链，C++ 的运行时静态链进去（产物只依赖系统的 C 运行时）
fn c_side(al: mem.Allocator, tc: toolchain.Toolchain, p: *load.Program, w: *World, opts: Options, out: []const u8, obj_dir: []const u8, objs: *List([]const u8), link_args: *List([]const u8)) bool {
    const inc = fmt.alloc_print(al, $"{out}/include").!;
    make_dirs(al, inc);
    const std_pkg = p.std_package;
    const in_std: Fn(*const hir.Function) bool = |f| std_pkg >= 0 and p.units.items[f.unit].package == std_pkg as u32;
    const root_pkg = p.packages.items[p.units.items[0].package].prefix;
    var headers: List([2][]const u8) = .{};
    defer headers.deinit(al);
    headers.push(al, .{ fmt.alloc_print(al, $"{root_pkg}.h").!, cheader.export_header(al, w, root_pkg, |f| !in_std(f)) }).!;
    if (p.hooks) {
        // 宏（BS_C_ASSERT、BS_ERR_TRACE、BS_ZONE）在固定的 basalt_hooks.h 里：生成的 basalt_std.h 末尾 include 它
        var std_h = cheader.export_header(al, w, "basalt_std", in_std);
        if (std_h.len != 0) std_h = fmt.alloc_print(al, $"{std_h}#include \"basalt_hooks.h\"\n").!;
        headers.push(al, .{ "basalt_std.h", std_h }).!;
        const src = fmt.alloc_print(al, $"{p.packages.items[std_pkg as usize].source}/hooks").!;
        for ([_][]const u8{ "basalt_hooks.h", "basalt_std.hpp", "basalt_new_delete.hpp" }) |f| {
            const text = io.read_file(io.blocking(), al, fmt.alloc_print(al, $"{src}/{f}").!) catch {
                io.eprintln($"error: can't read {src}/{f} (the std hooks)");
                return false;
            };
            headers.push(al, .{ f, text }).!;
        }
    }
    for (headers.items) |h| {
        if (h[1].len == 0) continue;
        io.write_file(io.blocking(), fmt.alloc_print(al, $"{inc}/{h[0]}").!, h[1]) catch {
            io.eprintln($"error: can't write {inc}/{h[0]}");
            return false;
        };
    }
    var base: List([]const u8) = .{};
    defer base.deinit(al);
    base.append_slice(al, &.{ target_flag, "-std=gnu23", "-g", if (opts.release) "-O2" else "-O0", "-march=x86-64-v3", "-fms-extensions" }).!;
    base.push(al, if (builtin.os == .windows) "-gcodeview" else "-fPIC").!;
    if (san_flag(opts.sanitize)) |f| base.push(al, f).!; // 消毒时包里的 C 也插桩
    if (opts.profile) base.push(al, "-DBS_PROFILE=1").!; // --profile：钩子的 BS_ZONE 接到 Tracy（basalt_hooks.h）
    const c_dir = fmt.alloc_print(al, $"{obj_dir}/c").!;
    var cxx = false;
    for (p.packages.items) |pk| {
        if (pk.c.sources.len == 0 and pk.c.libs.len == 0 and pk.c_modules.items.len == 0) continue;
        make_dirs(al, c_dir);
        // 包里的源文件照下面的参数编（和读头文件的 -I / -D 一样）；C++ 的源文件换成 gnu++23
        var flags: List([]const u8) = .{};
        defer flags.deinit(al);
        flags.append_slice(al, base.items).!;
        flags.push(al, fmt.alloc_print(al, $"-I{inc}").!).!; // 生成的 export 头文件
        for (pk.c.include) |x| flags.push(al, fmt.alloc_print(al, $"-I{x}").!).!;
        for (pk.c.defines) |x| flags.push(al, fmt.alloc_print(al, $"-D{x}").!).!;
        for (pk.c.sources) |src| {
            const is_cxx = src.ends_with(".cpp") or src.ends_with(".cc") or src.ends_with(".cxx") or src.ends_with(".c++");
            cxx = cxx or is_cxx;
            const obj = fmt.alloc_print(al, $"{c_dir}/{pk.prefix}.{load.filename(src)}.o").!;
            var argv: List([]const u8) = .{};
            defer argv.deinit(al);
            argv.push(al, tc.clang).!;
            argv.append_slice(al, flags.items).!;
            if (is_cxx) argv.items[2] = "-std=gnu++23";
            argv.append_slice(al, &.{ "-c", src, "-o", obj }).!;
            if (!run_tool(al, argv.items, fmt.alloc_print(al, $"compiling {src}").!)) return false;
            objs.push(al, obj).!;
        }
        for (pk.c.lib_dirs) |x| link_args.push(al, fmt.alloc_print(al, $"-L{x}").!).!;
        for (pk.c.libs) |x| link_args.push(al, fmt.alloc_print(al, $"-l{x}").!).!;
        for (pk.c_modules.items) |m| {
            for (m.link) |x| link_args.push(al, fmt.alloc_print(al, $"-l{x}").!).!;
        }
    }
    if (cxx) link_args.append_slice(al, &.{ "--driver-mode=g++", "-static-libstdc++", "-static-libgcc" }).!;
    // C 头文件模块的 static inline / 字段读写的包装：写成 .c 再编
    for (p.c_wraps.items) |wr| {
        make_dirs(al, c_dir);
        const src = fmt.alloc_print(al, $"{c_dir}/cwrap-{wr.name}.c").!;
        io.write_file(io.blocking(), src, wr.text) catch {
            io.eprintln($"error: can't write {src}");
            return false;
        };
        const obj = fmt.alloc_print(al, $"{c_dir}/cwrap-{wr.name}.o").!;
        var argv: List([]const u8) = .{};
        defer argv.deinit(al);
        argv.push(al, tc.clang).!;
        argv.append_slice(al, base.items).!;
        argv.push(al, "-w").!;
        argv.append_slice(al, wr.flags).!;
        argv.append_slice(al, &.{ "-c", src, "-o", obj }).!;
        if (!run_tool(al, argv.items, fmt.alloc_print(al, $"compiling the wrappers of C module '{wr.name}' (a compiler bug)").!)) return false;
        objs.push(al, obj).!;
    }
    return true;
}

fn run_tool(al: mem.Allocator, argv: []const []const u8, what: []const u8) bool {
    var res = process.run(io.blocking(), al, .{ .argv, .stdout = .pipe, .stderr = .pipe }) catch {
        io.eprintln($"error: {what}: can't run {argv[0]}");
        return false;
    };
    defer res.deinit(al);
    if (res.code == 0) return true;
    io.eprintln($"error: {what} failed:\n{res.stdout}{res.stderr}");
    return false;
}

fn make_dirs(al: mem.Allocator, dir: []const u8) void {
    var blk = io.blocking();
    var i: usize = 0;
    while (i <= dir.len) : (i += 1) {
        if (i == dir.len or dir[i] == '/' or dir[i] == '\\') {
            if (i > 0) blk.make_dir(dir[0..i]) catch {};
        }
    }
    _ = al;
}

fn dir_of_exe(al: mem.Allocator) []const u8 {
    const exe = (process.exe_path(al) catch null) orelse return ".";
    return load.dir_of(exe);
}

// ---------------------------------------------------------------- 诊断

// 每个模块的行表（按需建）
const Lines = struct {
    al: mem.Allocator,
    p: *load.Program,
    tables: List(?doc.Lines) = .{},

    fn init(al: mem.Allocator, p: *load.Program) Lines {
        var l = Lines{ .al, .p };
        for (p.units.items) |_| l.tables.push(al, null).!;
        return l;
    }

    fn get(self: *Lines, unit: u32) *doc.Lines {
        if (self.tables.items[unit] == null) self.tables.items[unit] = doc.Lines.init(self.al, self.p.units.items[unit].text);
        return &self.tables.items[unit].?;
    }
};

// 文件:行:列: error[S002]: 说明（同 C++ 的格式；附注缩进两格）
fn print_diag(al: mem.Allocator, lines: *Lines, sev: Severity, code: []const u8, s: Span, message: []const u8) void {
    const kind = switch (sev) {
        .error_ => "error",
        .warning => "warning",
        .note => "note",
        .hint => "hint",
    };
    const tag = if (code.len != 0) fmt.alloc_print(al, $"{kind}[{code}]").! else kind;
    const indent = if (sev == .note) "  " else "";
    if (s.unit >= lines.p.units.items.len) {
        io.eprintln($"{indent}{tag}: {message}");
        return;
    }
    const ls = lines.get(s.unit);
    const path = load.display_path(al, lines.p.units.items[s.unit].path);
    io.eprintln($"{indent}{path}:{ls.line_of(s.begin)}:{ls.col_of(s.begin)}: {tag}: {message}");
}

// 装模块时报的：文件和字节位置（行列按那个文件的内容算）
fn print_load_diag(al: mem.Allocator, d: load.Diag) void {
    const path = load.display_path(al, d.file);
    const text = io.read_file(io.blocking(), al, d.file) catch {
        io.eprintln($"{path}: error[{d.code}]: {d.message}");
        return;
    };
    const ls = doc.Lines.init(al, text);
    io.eprintln($"{path}:{ls.line_of(d.begin)}:{ls.col_of(d.begin)}: error[{d.code}]: {d.message}");
}

fn is_absolute(p: []const u8) bool {
    if (p.len > 0 and (p[0] == '/' or p[0] == '\\')) return true;
    return p.len > 2 and p[1] == ':' and (p[2] == '/' or p[2] == '\\');
}

// ---------------------------------------------------------------- run/ 的用例（同 C++ 的 compiler/build/cases.cpp 的 run/ 那部分）

import std.core.testing;

// 一个用例的期望：// #output: …（可以几行）、// #exit: N、// #release（release 档也跑）、// #test（按测试构建编）、// #args: a b
const Spec = struct {
    outputs: List([]const u8) = .{},
    exit_code: u32 = 0,
    release: bool = false,
    tests: bool = false,
    args: List([]const u8) = .{},
    sanitize: u8 = 0, // // #sanitize: address / thread
    profile: bool = false, // // #profile
    skip: ?[]const u8 = null, // 这一步还不跑的（热重载、模糊测试、覆盖率、剖析；thread 的消毒器不在 Linux 上时）
};

fn parse_spec(al: mem.Allocator, text: []const u8) Spec {
    var sp = Spec{};
    var lines = text.lines();
    while (lines.next()) |raw| {
        const ln = raw.trim();
        const at = ln.index_of("// #") orelse continue;
        const d = ln[at + 4 ..];
        if (d.starts_with("output:")) {
            sp.outputs.push(al, d[7..].trim()).!;
        } else if (d.starts_with("exit:")) {
            sp.exit_code = fmt.parse_int(u32, d[5..].trim(), 10) catch 0;
        } else if (d == "release") {
            sp.release = true;
        } else if (d == "test") {
            sp.tests = true;
        } else if (d.starts_with("args:")) {
            var it = d[5..].trim().split(" ");
            while (it.next()) |x| {
                if (x.len != 0) sp.args.push(al, x).!;
            }
        } else if (d.starts_with("sanitize:")) {
            const which = d[9..].trim();
            sp.sanitize = if (which == "address") 1 else if (which == "thread") 2 else 0;
            if (sp.sanitize == 2 and builtin.os != .linux) sp.skip = "sanitize: thread"; // TSan 只在 Linux 上（同 C++ 的 test-cases）
        } else if (d == "profile") {
            sp.profile = true;
        } else {
            for ([_][]const u8{ "hot", "fuzz", "coverage" }) |k| { // #slow 的照跑（这个测试本身就是 @slow）
                if (d.starts_with(k)) sp.skip = k;
            }
        }
    }
    return sp;
}

// 编出来跑一个档：退出码、输出（标准输出 + 标准错误）里有每一段期望
fn run_case(a: mem.Allocator, al: mem.Allocator, path: []const u8, sp: *const Spec, release: bool, out_dir: []const u8, why: *List(u8)) bool {
    const r = build(a, path, .{ .release, .tests = sp.tests, .out_dir, .sanitize = sp.sanitize, .profile = sp.profile });
    if (!r.ok) {
        why.append_slice(al, fmt.alloc_print(al, $"  build failed ({if (release) "release" else "debug"})\n").!).!;
        return false;
    }
    defer mem.free(a, r.exe);
    var argv: List([]const u8) = .{};
    defer argv.deinit(al);
    argv.push(al, r.exe).!;
    argv.append_slice(al, sp.args.items).!;
    var res = process.run_with(io.blocking(), al, .{ .argv = argv.items, .stdout = .pipe, .stderr = .pipe }, .{ .timeout = time.Duration.from_secs(60) }) catch {
        why.append_slice(al, "  can't run it\n").!;
        return false;
    };
    defer res.deinit(al);
    const text = fmt.alloc_print(al, $"{res.stdout}{res.stderr}").!;
    var ok = true;
    const kind = if (release) "release" else "debug";
    if (res.code != sp.exit_code) {
        ok = false;
        why.append_slice(al, fmt.alloc_print(al, $"  {kind}: exit code {res.code}, want {sp.exit_code}\n").!).!;
    }
    for (sp.outputs.items) |want| {
        if (text.index_of(want) == null) {
            ok = false;
            why.append_slice(al, fmt.alloc_print(al, $"  {kind}: output lacks: {want}\n").!).!;
        }
    }
    if (!ok) why.append_slice(al, fmt.alloc_print(al, $"  --- output ---\n{text}  --------------\n").!).!;
    return ok;
}

@slow // 一百多个用例、每个都编一遍 std 用到的部分和链接：几分钟；改了生成（codegen/）或者这个文件时跑 basalt test selfhost --slow -- "run/"
@serial
test "自举的流水线：run/ 的用例编出来跑、输出和退出码对上" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const dir = toolchain.compiler_dir(al) orelse return; // 不经 basalt 跑时没有
    const tc = toolchain.find(al, dir) orelse return error.not_found;
    const root = load.dir_of(tc.runtime[0 .. tc.runtime.len - 1]); // runtime/ 的上一层是仓库
    // 在仓库根目录跑时用相对路径（同 C++ 的 test-cases）：panic 打出的位置、调试信息里的文件名照它，期望写的是 tests/cases/run/…
    const here = toolchain.normalize(al, process.cwd(al) catch ".");
    const at_root = here == toolchain.normalize(al, root);
    const cases_dir = if (at_root) "tests/cases/run" else fmt.alloc_print(al, $"{root}tests/cases/run").!;
    const out_dir = fmt.alloc_print(al, $"{root}basalt-out/selfhost-cases").!;
    var paths: List([]const u8) = .{};
    defer paths.deinit(al);
    var blk = io.blocking();
    const entries = try blk.read_dir(al, cases_dir);
    for (entries) |en| {
        if (en.name.starts_with("_")) continue;
        if (en.is_dir) {
            const main = fmt.alloc_print(al, $"{cases_dir}/{en.name}/main.bsl").!;
            if (toolchain.exists(fmt.alloc_print(al, $"{cases_dir}/{en.name}/package.jsonc").!) and toolchain.exists(main)) paths.push(al, main).!;
        } else if (en.name.ends_with(".bsl")) {
            paths.push(al, fmt.alloc_print(al, $"{cases_dir}/{en.name}").!).!;
        }
    }
    paths.items.sort_by(|x, y| mem.less(x.*, y.*));
    var passed: u32 = 0;
    var failed: u32 = 0;
    var skipped: u32 = 0;
    for (paths.items) |path| {
        const text = io.read_file(blk, al, path) catch continue;
        const sp = parse_spec(al, text);
        const name = path[cases_dir.len + 1 ..];
        if (sp.skip) |k| {
            skipped += 1;
            io.println($"skip {name} (#{k})");
            continue;
        }
        var why: List(u8) = .{};
        defer why.deinit(al);
        var ok = run_case(a, al, path, &sp, false, out_dir, &why);
        if (ok and sp.release) ok = run_case(a, al, path, &sp, true, out_dir, &why);
        if (ok) {
            passed += 1;
            io.println($"ok   {name}");
        } else {
            failed += 1;
            io.println($"FAIL {name}\n{why.items}");
        }
    }
    io.println($"selfhost run/: {passed} passed, {failed} failed, {skipped} skipped");
    try #expect(failed == 0);
}

@slow // 自举的编译器编一遍自己（第一次一分钟左右，按内容缓存以后几秒）；改了检查器、生成或者驱动时跑 basalt test selfhost --slow -- "自己编自己"
@serial
test "自举：自己编自己，编出来的编译器再编一个用例、跑起来对" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const dir = toolchain.compiler_dir(al) orelse return; // 不经 basalt 跑时没有
    const tc = toolchain.find(al, dir) orelse return error.not_found;
    const root = load.dir_of(tc.runtime[0 .. tc.runtime.len - 1]);
    const out_dir = fmt.alloc_print(al, $"{root}basalt-out/selfhost-stage2").!;
    const r = build(a, fmt.alloc_print(al, $"{root}selfhost/main.bsl").!, .{ .out_dir });
    try #expect(r.ok);
    defer mem.free(a, r.exe);
    // 第二级：编、跑 run/concat（编译期拼字符串、数组）；它找 libLLVM 照 BASALT_LIB（basalt 跑测试前设好，子进程照样有）
    const case = fmt.alloc_print(al, $"{root}tests/cases/run/concat.bsl").!;
    var res = try process.run(io.blocking(), al, .{ .argv = &.{ r.exe, "run", case }, .stdout = .pipe, .stderr = .pipe });
    defer res.deinit(al);
    if (res.code != 0) io.eprintln($"{res.stdout}{res.stderr}");
    try #expect(res.code == 0);
    try #expect(res.stdout.index_of("hello, world! 17") != null and res.stdout.index_of("1 2 3 4 5 (5)") != null);
}

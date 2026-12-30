//*
外部工具：找 clang、在进程里或另起进程跑、编包里的 C / C++、读 C 头文件的设置。
*//

import builtin;
import std.core.c;
import std.core.mem;
import std.heap;
import std.core.fmt;
import std.io;
import std.io.process;
import std.thread.sync;
import std.core.collections.{List, RawList, Set};
import basalt.cinterop.reader as c_reader_mod;
import basalt.front.load;
import basalt.platform.target as platform;
import basalt.front.checker.{World};
import basalt.llvm.emit;
import basalt.platform.toolchain;
import std.thread;
import std.core.time;
import basalt.cinterop.cheader;
import basalt.front.hir;

// 安卓：编 C、链接用 NDK 自带的 clang（它带 Bionic 的 sysroot 和安卓版的 compiler-rt，我们的 LLVM 包里没有）。
// NDK 照 ANDROID_NDK_HOME、ANDROID_NDK_LATEST_HOME（GitHub 的 Linux 机器上预装的那份）、ANDROID_NDK_ROOT 找
fn android_clang(al: mem.Allocator) ?[]const u8 {
    const host = if (builtin.os == .windows) "windows-x86_64"
        else if (builtin.os == .macos) "darwin-x86_64"
        else "linux-x86_64";
    for v in ([_][]const u8{ "ANDROID_NDK_HOME", "ANDROID_NDK_LATEST_HOME", "ANDROID_NDK_ROOT" }) {
        const ndk = (process.env_var(al, v) catch null) ?? continue;
        if (ndk.len == 0) continue;
        const exe = fmt.alloc_print(al, $"{ndk}/toolchains/llvm/prebuilt/{host}/bin/clang{io.path.exe_suffix}");
        if (io.exists(io.blocking(), exe)) return exe;
    }
    return null;
}

// NDK 的 clang 资源目录：<llvm>/lib/clang/<版本>（版本号是个数字目录）
fn ndk_resource_dir(al: mem.Allocator, llvm_dir: []const u8) ?[]const u8 {
    const base = fmt.alloc_print(al, $"{llvm_dir}/lib/clang");
    for e in (io.blocking().read_dir(al, base) catch &.{}) {
        if (e.name.len != 0 and e.name[0] >= '0' and e.name[0] <= '9') return fmt.alloc_print(al, $"{base}/{e.name}");
    }
    return null;
}

// 按 C++ 链：C++ 的运行时静态链进去（产物只依赖系统的 C 运行时）；macOS 的 libc++ 是系统库，照常动态链（clang 在那里不认 -static-libgcc）
pub fn cxx_link_args(t: platform.Target) []const []const u8 {
    if (t.os == .macos) return &.{"--driver-mode=g++"};
    return &.{ "--driver-mode=g++", "-static-libstdc++", "-static-libgcc" };
}

// clang 编 C / C++ 时按目标给的参数：三元组、指令集的基线、调试信息的格式（Windows 出 CodeView）/ 位置无关（Linux）
pub fn target_args(
    al: mem.Allocator, tc: toolchain.Toolchain, t: platform.Target, cpu: platform.Cpu, argv: *RawList([]const u8)
) void {
    argv.append_slice(al, &.{ fmt.alloc_print(al, $"--target={c.span(t.triple())}"), cpu.flag, t.c_flag() });
    // 展开表（.eh_frame）写明：clang 在 loongarch64 这些目标上默认不出，panic 时抓栈走到 C 的函数就断了（调用栈是空的，2026-12-14）；
    // 生成的 basalt 代码一直带 uwtable
    argv.push(al, "-fasynchronous-unwind-tables");
    // LoongArch 上 clang 编 C / C++ 默认开链接器松弛（-mrelax），basalt 自己的代码不开：松弛留下的 .Lla-relax-align 在
    // --gc-sections 丢掉的段里时 lld 报“relocation refers to a symbol in a discarded section”（run/package_c 的 C++，2026-12-14）
    if (t.arch == .loongarch64) argv.push(al, "-mno-relax");
    if (toolchain.darwin_sdk(t)) |sdk| argv.append_slice(al, &.{ "-isysroot", sdk });
    argv.append_slice(al, tc.sysroot_flags);
    if (tc.musl) |m| argv.append_slice(al, &.{ "-nostdinc", "-isystem", m.include, "-isystem", m.clang_include }); // 只用 musl 的头文件
}

// 进程内的 clang（薄层的 bs_clang_main；用户 2026-12-19 定 clang 整个进程内）：工具链的 clang 的命令都在这个进程里跑——
// cc1 在本进程里，经驱动的链接转给进程内的 lld（native/clang.cpp）。薄层载一次就留着（同 emit.Llvm，目标载的时候登记好了：clang 不自己登记）。
// 不是 clang 的命令、库里没有 clang、或者 BASALT_CLANG_PROCESS 设了（对比着量、出问题时的退路）给 null（调的人起进程）
var clang_lock: sync.Mutex = .{};

var clang_llvm: ?emit.Llvm = null;

var clang_missing: bool = false;

// 薄层的 bs_clang_main（第一次调时载薄层）；没有时 null
fn clang_entry() ?*fn (i32, [*]const [*:0]const u8, *?[*:0]u8) i32 {
    var g = clang_lock.lock();
    defer g.deinit();
    if (clang_missing) return null;
    if (clang_llvm == null) {
        clang_llvm = emit.Llvm.open(heap.gpa()) catch {
            clang_missing = true;
            return null;
        };
    }
    if (clang_llvm.!.ext.clang_main == null) clang_missing = true;
    return clang_llvm.!.ext.clang_main;
}

fn clang_in_process(al: mem.Allocator, argv: []const []const u8, what: []const u8) ?bool {
    var stem = io.path.file_name(argv[0]);
    if (stem.ends_with(".exe")) stem = stem[0 .. stem.len - 4];
    if (stem != "clang" and stem != "clang++") return null;
    // 只接管工具链自己的 clang：别处的（安卓 NDK 的）资源目录和头文件跟它的版本配套，进程内的找不到，照旧起进程
    const own = toolchain.binary(al, toolchain.install_dir(al), "clang") ?? return null;
    if (io.path.parent(argv[0]) != io.path.parent(own.path)) return null;
    if (process.env_var(al, "BASALT_CLANG_PROCESS") catch null) |v| {
        if (v.len != 0) return null;
    }
    const f = clang_entry() ?? return null;
    var args = List([*:0]const u8).init(al);
    defer args.deinit();
    for x in argv { args.push(c.dupe_z(al, x).ptr); }
    var out: ?[*:0]u8 = null;
    defer clang_llvm.!.ext.free(out);
    const code = f(args.items.len as i32, args.items.ptr, &out);
    if (code == -1 and out == null) { // 库里没编进 clang
        clang_missing = true;
        return null;
    }
    if (code == 0) return true;
    io.eprintln($"error: {what} failed:\n{if (out) |o| c.span(o) else ""}");
    return false;
}

/// 进程内的 clang 读一个 C 文件：语法树（紧凑的，cinterop/translate/tree.bsl 读）、它说的话。没有进程内的 clang 时 null
pub const ClangTree = struct { code: i32, tree: []const u8, says: []const u8 };
pub fn clang_tree(@arena al: mem.Allocator, argv: []const []const u8, only: []const u8) ?ClangTree {
    if (process.env_var(al, "BASALT_CLANG_PROCESS") catch null) |v| { if (v.len != 0) return null; }
    _ = clang_entry() ?? return null;
    const f = clang_llvm.!.ext.clang_ast ?? return null;
    var args = List([*:0]const u8).init(al);
    for x in argv { args.push(c.dupe_z(al, x).ptr); }
    var tree: ?[*:0]u8 = null;
    var size: usize = 0;
    var out: ?[*:0]u8 = null;
    defer clang_llvm.!.ext.free(tree);
    defer clang_llvm.!.ext.free(out);
    const code = f(args.items.len as i32, args.items.ptr, c.dupe_z(al, only).ptr, &tree, &size, &out);
    const bytes = if (tree) |p| mem.dupe(al, u8, (p as [*]const u8)[0..size]) else "";
    const says = if (out) |p| mem.dupe(al, u8, c.span(p)) else "";
    return if (code == -1 and out == null) null else .{ .code, .tree = bytes, .says };
}

pub fn rsp_arg(al: mem.Allocator, out: *RawList(u8), x: []const u8) void {
    out.push(al, '"');
    for ch in x {
        if (builtin.os == .windows) {
            out.push(al, if (ch == '\\') '/' else ch);
        } else {
            if (ch == '\\' or ch == '"') out.push(al, '\\');
            out.push(al, ch);
        }
    }
    out.append_slice(al, "\"\n");
}

// clang -c src 编到 obj：先编进同目录的临时文件再换上去（几个构建同时编同一个时不会读到写了一半的；换不上时别的已经放好了，用它的）
pub fn compile_into(
    al: mem.Allocator, argv: *RawList([]const u8), src: []const u8, obj: []const u8, what: []const u8
) bool {
    const tmp = fmt.alloc_print(al, $"{obj}.tmp-{time.Instant.now().ns}-{thread.current_id()}.o");
    argv.append_slice(al, &.{ "-c", src, "-o", tmp });
    if (!run_tool(al, argv.items, what)) return false;
    var blk = io.blocking();
    blk.rename(tmp, obj) catch {
        blk.delete(tmp) catch {};
        return io.exists(io.blocking(), obj);
    };
    return true;
}

// 包里的 C / C++（syntax.md 第 17.1 节）：export 的头文件（out/include/包名.h；"hooks" 时 basalt_std.h 和
// std 的钩子头文件，std.md 第 9 节）先写好，再编包里的源文件、C 头文件模块的包装；"libs"、"lib_dirs"、模块的 "link" 交给链接。
// 有 C++ 的时候按 C++ 链，C++ 的运行时静态链进去（产物只依赖系统的 C 运行时）
pub fn c_side(
    al: mem.Allocator, tc: toolchain.Toolchain, p: *load.Program, w: *World, opts: Options, out: []const u8,
    obj_dir: []const u8, cache_root: []const u8, objs: *RawList([]const u8), link_args: *RawList([]const u8)
) bool {
    const inc = fmt.alloc_print(al, $"{out}/include");
    io.blocking().make_path(inc) catch {};
    const std_pkg = p.std_package;
    const in_std: Fn(*const hir.Function) bool = |f| => p.is_std(p.units.items[f.unit].package);
    const root_pkg = p.packages.items[p.units.items[0].package].prefix;
    var headers = List([2][]const u8).init(al);
    headers.push(.{ fmt.alloc_print(al, $"{root_pkg}.h"), cheader.export_header(al, w, root_pkg, |f| => !in_std(f)) });
    if (p.hooks) {
        // 宏（BS_C_ASSERT、BS_ERR_TRACE、BS_ZONE）在固定的 basalt_hooks.h 里：生成的 basalt_std.h 末尾 include 它。
        // 只放 std.hooks 的导出（std.md 第 9.1 节）：std 里别的 export（测试运行器的 bs_test_main、soft_f128_abi 的 __addtf3 这些）
        // 是给生成的代码、运行时用的，不进给 C 的头文件（以前都进了：aarch64-windows 的 clang 不认 __float128，2026-12-13）
        const in_hooks: Fn(*const hir.Function) bool = |f| => in_std(f)
            and p.units.items[f.unit].prefix.starts_with("std.hooks");
        var std_h = cheader.export_header(al, w, "basalt_std", in_hooks);
        if (std_h.len != 0) std_h = fmt.alloc_print(al, $"{std_h}#include \"basalt_hooks.h\"\n");
        headers.push(.{ "basalt_std.h", std_h });
        const src = io.path.join(al, io.path.parent(p.packages.items[std_pkg as usize].source), "hooks"); // std/hooks（std.md 第 0.3 节）
        for f in ([_][]const u8{ "basalt_hooks.h", "basalt_std.hpp", "basalt_new_delete.hpp" }) {
            const text = io.read_file(io.blocking(), al, fmt.alloc_print(al, $"{src}/{f}")) catch {
                io.eprintln($"error: can't read {src}/{f} (the std hooks)");
                headers.deinit();
                return false;
            };
            headers.push(.{ f, text });
        }
    }
    for h in headers.items {
        if (h[1].len == 0) continue;
        const path = fmt.alloc_print(al, $"{inc}/{h[0]}");
        // 没变就不写：写了时间就变，引它的每个 C 文件都要把头文件重读一遍才知道没变
        if ((io.read_file(io.blocking(), al, path) catch "") == h[1]) continue;
        io.write_file(io.blocking(), path, h[1]) catch {
            io.eprintln($"error: can't write {inc}/{h[0]}");
            headers.deinit();
            return false;
        };
    }
    var base: RawList([]const u8) = .{};
    defer headers.deinit();
    defer base.deinit(al);
    base.append_slice(al, &.{ "-std=gnu23", "-g", "-fms-extensions" });
    if (opts.release) base.append_slice(al, &.{ "-ffunction-sections", "-fdata-sections" }); // 链接时丢掉没人引用的
    target_args(al, tc, opts.target, resolve_cpu(heap.gpa(), opts) ?? platform.default_cpu(opts.target), &base);
    if (san_flag(opts.sanitize)) |f| base.push(al, f); // 消毒时包里的 C 也插桩
    if (opts.profile) base.push(al, "-DBS_PROFILE=1"); // --profile：钩子的 BS_ZONE 接到 Tracy（basalt_hooks.h）
    const c_dir = fmt.alloc_print(al, $"{obj_dir}/c");
    const c_cache = c_cache_dir(al, cache_root);
    io.blocking().make_path(c_cache) catch {};
    prune_cache(al, c_cache);
    var cxx = false;
    var jobs: RawList(CJob) = .{}; // 各个包的源文件凑成一批
    defer jobs.deinit(al);
    for pk, n in p.packages.items, [0..) {
        if (pk.c.sources.len == 0 and pk.c.libs.len == 0 and pk.c_modules.items.len == 0) continue;
        io.blocking().make_path(c_dir) catch {};
        // 包里的源文件照下面的参数编（和读头文件的 -I / -D 一样）；C++ 的源文件换成 gnu++23
        var flags = List([]const u8).init(al);
        flags.append_slice(base.items);
        flags.push(if (opts.release or load.optimizes_c(p, n as u32)) "-O2" else "-O0");
        flags.push(fmt.alloc_print(al, $"-I{inc}")); // 生成的 export 头文件
        for x in pk.c.include { flags.push(fmt.alloc_print(al, $"-I{x}")); }
        for x in pk.c.defines { flags.push(fmt.alloc_print(al, $"-D{x}")); }
        for src in pk.c.sources {
            const is_cxx = src.ends_with(".cpp")
                or src.ends_with(".cc")
                or src.ends_with(".cxx")
                or src.ends_with(".c++");
            cxx = cxx or is_cxx;
            var argv = List([]const u8).init(al);
            argv.push(tc.clang);
            argv.append_slice(flags.items);
            if (is_cxx) argv.items[2] = "-std=gnu++23";
            jobs.push(al, .{ .argv = argv.to_owned_slice(), .src });
        }
        for x in pk.c.lib_dirs { link_args.push(al, fmt.alloc_print(al, $"-L{x}")); }
        for x in pk.c.libs { link_args.push(al, fmt.alloc_print(al, $"-l{x}")); }
        for m in pk.c_modules.items {
            for x in m.link { link_args.push(al, fmt.alloc_print(al, $"-l{x}")); }
        }
        flags.deinit();
    }
    if (jobs.items.len != 0) {
        if (!c_objects(al, c_cache, jobs.items, opts.jobs as usize)) return false;
        for *j in jobs.items { objs.push(al, j.obj.!); }
    }
    if (cxx) link_args.append_slice(al, cxx_link_args(opts.target));
    // C 头文件模块的 static inline / 字段读写的包装：写成 .c 再编
    var used = used_wrappers(al, w);
    defer used.deinit(al);
    for wr in p.c_wraps.items {
        io.blocking().make_path(c_dir) catch {};
        const src = fmt.alloc_print(al, $"{c_dir}/cwrap-{wr.name}.c");
        io.write_file(io.blocking(), src, only_used(al, wr.text, &used)) catch {
            io.eprintln($"error: can't write {src}");
            return false;
        };
        var argv = List([]const u8).init(al);
        defer argv.deinit();
        argv.push(tc.clang);
        argv.append_slice(base.items);
        argv.push("-w");
        argv.append_slice(wr.flags);
        const what = fmt.alloc_print(al, $"compiling the wrappers of C module '{wr.name}' (a compiler bug)");
        objs.push(al, c_object(al, c_cache, argv.items, src, what) ?? return false);
    }
    return true;
}

// 程序用到的 C 包装：static inline 函数、函数式的宏（__bs_w_…），按值传的结构体（__bs_v_…），字段的读写（__bs_get_…、__bs_set_…）
fn used_wrappers(al: mem.Allocator, w: *const World) Set([]const u8) {
    var used: Set([]const u8) = .{};
    for f in w.functions.items { if (f.is_extern and f.used and f.symbol.starts_with("__bs_")) used.put(al, f.symbol); }
    return used;
}

// 包装的 C 源码里只留用到的：没用到的也编的话，只拿头文件里几个常量、不链那个库的程序会因为它们链不上
fn only_used(al: mem.Allocator, text: []const u8, used: *const Set([]const u8)) []const u8 {
    var out = List(u8).init(al);
    defer out.deinit();
    for line in text.lines() {
        // __attribute__((weak)) 类型 __bs_…(参数) { … }：头一个就是它自己的名字
        if (line.starts_with("__attribute__((weak))")) if (line.index_of("__bs_")) |at| {
            const name = line[at..];
            if (!used.contains(name[0 .. name.index_of("(") ?? name.len])) continue;
        };
        out.append_slice(line);
        out.push('\n');
    }
    return out.to_owned_slice();
}

pub fn run_tool(al: mem.Allocator, argv: []const []const u8, what: []const u8) bool {
    if (argv[0].len == 0) { // 没装 clang（link_toolchain）
        io.eprintln($"error: {what} needs {no_clang}");
        return false;
    }
    if (clang_in_process(al, argv, what)) |ok| return ok;
    return run_process(al, argv, what);
}

/// 起一个进程跑它，跑不成的报出来（连它自己说的）
pub fn run_process(al: mem.Allocator, argv: []const []const u8, what: []const u8) bool {
    var res = process.run(io.blocking(), al, .{ .argv, .stdout = .pipe, .stderr = .pipe }) catch |err| {
        io.eprintln($"error: {what}: can't run {argv[0]} ({err})");
        return false;
    };
    defer res.deinit(al);
    if (res.code == 0) return true;
    io.eprintln($"error: {what} failed:\n{res.stdout}{res.stderr}");
    return false;
}

// 跑编出来的程序以前：编译器的 C 接口库在旁边时设 BASALT_LIB（selfhost 的外壳、它的测试按它找）；
// 工具链的 bin/ 接到 PATH 末尾（消毒器的运行时在 PATH 里找 llvm-symbolizer 把地址翻成 .bsl 的行；接在末尾，不遮住用户自己的同名工具）
pub fn add_toolchain_to_path(al: mem.Allocator) void {
    const exe = (process.exe_path(al) catch null) ?? "";
    const lib = io.path.sibling(al, exe, platform.host.basalt_lib());
    if (io.exists(io.blocking(), lib) and (process.env_var(al, "BASALT_LIB") catch null) == null)
        process.set_env("BASALT_LIB", lib) catch {};
    const cc = toolchain.binary(al, toolchain.install_dir(al), "clang") ?? return;
    const bin = io.path.parent(cc.path);
    const cur = (process.env_var(al, "PATH") catch null) ?? "";
    var it = cur.split(io.path.list_sep);
    while (it.next()) |part| {
        if (io.path.normalize(al, part).! == io.path.normalize(al, bin).!) return; // 已经在里面
    }
    const next = if (cur.len == 0) bin else fmt.alloc_print(al, $"{cur}{io.path.list_sep}{bin}");
    process.set_env("PATH", next) catch {};
}

// 纯 Basalt 检查和编辑器分析只保存目标。遇到第一个实际的 C 模块时才找 clang 和 sysroot。
// 翻好的放在全局的缓存里（没有全局的放 project 下）：构建、检查、编辑器的每次分析共用，头文件没变就不载 libclang
//（分析原来没设缓存：文档每改一次都重新载 libclang、重新翻一遍，用 C 库的包每次多 0.6 s，2026-12-21 量的）。路径和戳从 al 分配
pub fn c_reader(al: mem.Allocator, t: platform.Target, project: []const u8) c_reader_mod.Reader {
    const root = toolchain.cache_home(al) ?? project;
    const dir = if (root.len != 0) fmt.alloc_print(al, $"{root}/cimport") else "";
    return .{
        .triple = c.span(t.triple()),
        .target = t,
        .configure = configure_headers,
        .cache_dir = dir,
        .stamp = compiler_stamp(al)
    };
}

fn configure_headers(r: *c_reader_mod.Reader, al: mem.Allocator) ?[]const u8 {
    const cc = toolchain.binary(al, toolchain.install_dir(al), "clang")
        ?? return "reading C headers needs the clang toolchain (set BASALT_TOOLCHAIN_DIR)";
    r.root = cc.root;
    r.clang_exe = cc.path;
    if (r.target.os == .android) {
        const ndk = android_clang(al)
            ?? return "reading Android C headers needs the Android NDK (set ANDROID_NDK_HOME)";
        const flags = mem.alloc(al, []const u8, 1);
        flags[0] = fmt.alloc_print(al, $"--sysroot={io.path.sibling(al, ndk, "../sysroot")}");
        r.flags = flags;
    }
    return null;
}

pub const no_clang = "the clang toolchain (set BASALT_TOOLCHAIN_DIR or run tools/toolchain/toolchain.ps1 or tools/toolchain/toolchain.sh)";

// 链接才需要驱动。裸机有自己的运行时，热补丁复用已运行程序的符号。
// 没装 clang 也往下走（clang 是空的）：LLVM 加自己的链接器就够的程序（x86_64 的 Windows、Linux 上不链 C 库的）照样编得出来；
// 真要起 clang 时（编包里的 C、退回 lld）run_tool、link 再报。musl、Android、macOS、--profile、模糊测试、消毒器离不开它，这里就报
pub fn link_toolchain(al: mem.Allocator, opts: Options) ?toolchain.Toolchain {
    const dir = toolchain.install_dir(al);
    const cc = toolchain.binary(al, dir, "clang") ?? {
        if (opts.target.is_musl()
                or opts.target.os == .android
                or opts.target.os == .macos
                or opts.profile
                or opts.fuzz != null
                or opts.sanitize != 0) {
            io.eprintln($"error: linking for this target needs {no_clang}");
            return null;
        }
        return .{ .clang = "", .root = "", .runtime = "" };
    };
    var tc = toolchain.Toolchain{ .clang = cc.path, .root = cc.root, .runtime = "" };
    if (opts.target.is_musl()) {
        const found_musl = toolchain.musl(al, opts.target, cc.path);
        if (found_musl == null) {
            io.eprintln($"error: no musl C library for {opts.target.name()} (install musl-dev, or point BASALT_MUSL_SYSROOT at an Alpine root with musl-dev)");
            return null;
        }
        tc.musl = found_musl;
    }
    if (opts.profile) { // 运行时都在 std 里，链接不要 runtime/；只有 --profile 要它带的 Tracy
        const found_runtime = toolchain.runtime_dir(al, dir, "basalt_rt.h");
        if (found_runtime == null) {
            io.eprintln("error: --profile needs runtime/third_party/tracy (set BASALT_HOME)");
            return null;
        }
        tc.runtime = found_runtime;
    }
    if (opts.target.os == .android) {
        // 驱动和链接器是我们自己的 clang / lld（位码是新版 LLVM 的）；只借 NDK 的 Bionic sysroot（头文件、crt、libc）
        // 和资源目录（安卓版的 compiler-rt、libunwind：我们的包里没有）
        const found_clang = android_clang(al);
        if (found_clang == null) {
            io.eprintln("error: linking for Android needs the Android NDK (set ANDROID_NDK_HOME)");
            return null;
        }
        const llvm_dir = io.path.parent(io.path.parent(found_clang)); // <ndk>/toolchains/llvm/prebuilt/<host>
        const resource = ndk_resource_dir(al, llvm_dir) ?? {
            io.eprintln($"error: no clang resource directory (lib/clang/<version>) in {llvm_dir}: is the Android NDK complete?");
            return null;
        };
        tc.sysroot_flags = mem.dupe(al, []const u8, &.{
            fmt.alloc_print(al, $"--sysroot={llvm_dir}/sysroot"), fmt.alloc_print(al, $"-resource-dir={resource}")
        });
    }
    return tc;
}

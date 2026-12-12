//*
构建（自举 ④ 的驱动，同 C++ 的 compiler/build/driver.cpp）：装模块 → 检查（诊断打出来）→ 每个模块一个 LLVM 模块，几个工作线程同时
生成、优化、出目标文件（按内容缓存；release 档出 ThinLTO 的 bitcode）→ 运行时（runtime/basalt_rt.c，按时间缓存）、包里的 C / C++、
export 的头文件 → 用工具链的 clang 当链接的驱动（lld）链成可执行文件。档：消毒器、--profile、--coverage（codegen/coverage.bsl）、
fuzz（fuzz.bsl）、run --hot 和它的补丁（hot.bsl，on_module 钩子）。

    var r = build.build(a, "main.bsl", .{});   // r.exe 是产物
*//

import builtin;
import std.core.c;
import std.core.mem;
import std.core.fmt;
import std.core.io;
import std.core.io.process;
import std.core.collections.{List};
import ..load;
import ..syntax.doc;
import ..sema.types;
import ..sema.checker.{World, Span, Severity, check_world};
import ..codegen.emit;
import ..codegen.llvm;
import ..codegen.target;
import ..codegen.toolchain;
import std.core.thread;
import std.core.hash;
import std.core.time;
import std.core.sync;
import ..cinterop.cheader;
import ..sema.hir;
import .fuzz;

pub const Options = struct {
    release: bool = false,
    tests: bool = false, // 测试构建：test 块、生成的 main 跑测试表
    benches: bool = false, // basalt bench：bench 块（也是测试构建），入口调运行时的 bs_bench_main
    check_only: bool = false, // basalt check：读进整个包（test 块也查）、查完就停，不生成
    deny_warnings: bool = false, // --deny-warnings：有警告就失败
    output: []const u8 = "", // -o：产物放在这（默认 <out_dir>/bin/<档>/<名字>）
    quiet: bool = false, // 不打诊断（basalt fix 自己看诊断带的改法）
    on_checked: ?CheckedHook = null, // 装完模块、查完以后交给它（有错也交；装模块失败时 World 是空的）
    out_dir: []const u8 = "basalt-out/selfhost", // 和 C++ 版的缓存（basalt-out/obj）分开：同名的目标文件会互相盖掉
    cache_dir: []const u8 = "", // 按内容的缓存放哪（空的是 <out_dir>/cache；工作区的成员共用一个）
    hints: bool = false, // 弱警告也打出来
    emit_llvm: bool = false, // 每个目标文件旁边写一份优化后的 IR（.ll），查后端的问题用
    jobs: u32 = 0, // 几个模块同时生成；0 是按 CPU 的核数（最多 16）
    sanitize: u8 = 0, // --sanitize=address / thread：1、2（同 builtin.sanitize）；thread 只在 Linux
    profile: bool = false, // --profile：编进 Tracy 的客户端（std.core.prof 报过去；builtin.profile）
    coverage: bool = false, // --coverage：用户自己的包里的文件插计数（codegen/coverage.bsl），跑完按行报告
    hot: bool = false, // run --hot 的开发档（hot.bsl）：函数入口留补丁位、符号都导出、运行时编进热重载的线程
    patch: []const u8 = "", // 热重载的补丁：这次改了的函数链成 DLL / .so 放在这；没改的、全局变量、运行时用 base_exe 里的
    base_exe: []const u8 = "",
    on_module: ?ModuleHook = null, // 每个模块优化完交给它（热重载记指纹、改成补丁）；返回 false 是这个模块不出目标文件。设了时不用缓存
    fuzz: ?[]const u8 = null, // basalt fuzz：名字里有它的那个模糊测试块按 libFuzzer 的入口编（fuzz.bsl；加 ASan，同 clang 的 -fsanitize=fuzzer,address）
};

// 查完的钩子：(ctx, 装好的程序, 查完的整个程序或者空的)
pub const CheckedHook = struct {
    ctx: *anyopaque,
    f: *fn (*anyopaque, *load.Program, ?*World) void,
};

// 模块优化完的钩子（几个工作线程同时调）：(ctx, 模块的下标, llvm-c 和中间层, 模块)
pub const ModuleHook = struct {
    ctx: *anyopaque,
    f: *fn (*anyopaque, u32, *const emit.Llvm, *llvm.Module) bool,
};

pub const Result = struct {
    ok: bool,
    exe: []const u8 = "", // 从 build 收的分配器分配
    fuzz_name: []const u8 = "", // basalt fuzz：选中的模糊测试块的名字、语料的文件夹（也从 a 分配）
    fuzz_corpus: []const u8 = "",
    profraw: []const u8 = "", // --coverage：程序退出时写的计数、要报告的源文件（也从 a 分配）
    cov_files: [][]const u8 = &.{},
    // --hot（也从 a 分配）：入口模块的 on_reload 的符号（每打一次补丁调一次）、程序用到的错误名（排好序，一行一个：两版比）、
    // 要看的源文件（不含 C 头文件翻成的）和其中包里的 C
    on_reload: []const u8 = "",
    error_names: []const u8 = "",
    watched: [][]const u8 = &.{},
    c_sources: [][]const u8 = &.{},
};

pub fn build(a: mem.Allocator, input: []const u8, options: Options) Result {
    var opts = options;
    const fuzzing = opts.fuzz != null;
    if (fuzzing) opts.sanitize = 1; // libFuzzer 加 ASan（同 clang 的 -fsanitize=fuzzer,address）
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const tc = find_toolchain(al) orelse {
        io.eprintln("error: can't find the toolchain (clang) or runtime/basalt_rt.c; run tools/toolchain.ps1 (Windows) or tools/toolchain.sh (Linux)");
        return .{ .ok = false };
    };
    var reader = load.CReader{ .root = tc.root, .clang_exe = tc.clang, .triple = c.span(target.triple) };
    defer reader.deinit();
    var p = load.Program.init(a);
    defer p.deinit();
    p.tests = opts.tests or opts.benches or fuzzing or opts.check_only; // 基准块、模糊测试块也是 test 块，只是不要测试运行器；check 也查 test 块
    p.test_runner = opts.tests;
    p.c_reader = &reader;
    const loaded = p.load(input);
    if (!opts.quiet) for (p.diags.items) |d| print_load_diag(al, d);
    if (!loaded) {
        if (p.failure.len != 0) io.eprintln($"error: can't load {input}: {p.failure}"); // 没有说法的：诊断已经打过了
        if (opts.on_checked) |h| h.f(h.ctx, &p, null);
        return .{ .ok = false };
    }
    var tt = types.TypeTable.init(al);
    defer tt.deinit();
    // 测试构建只要根包的 test 块（依赖包的是 lazy 的单元：std 和别的包自己的测试不跑、不查，同 C++ 的驱动）
    var mine: List(bool) = .{};
    defer mine.deinit(al);
    if (p.tests) for (p.units.items) |u| mine.push(al, !u.lazy).!;
    var w = World{ .a = al, .prog = &p, .types = &tt, .opts = .{ .tests = p.tests, .release = opts.release, .test_modules = mine.items, .sanitize = opts.sanitize, .profile = opts.profile } };
    w.setup();
    check_world(&w);
    w.adjust_warnings();
    if (opts.on_checked) |h| h.f(h.ctx, &p, &w);
    var lines = Lines.init(al, &p);
    var errors: u32 = p.diags.items.len as u32; // 装模块时报的（import 找不到、语法错）都是错误
    var warnings: u32 = 0;
    for (w.diags.items) |d| {
        if (d.severity == .hint and !opts.hints) continue;
        if (d.severity == .error_) errors += 1;
        if (d.severity == .warning) warnings += 1;
        if (opts.quiet) continue;
        print_diag(al, &lines, d.severity, d.code, d.span, d.message);
        for (d.notes.items) |n| print_diag(al, &lines, .note, "", n.span, n.message);
    }
    if (errors != 0) return .{ .ok = false };
    if (opts.deny_warnings and warnings != 0) {
        io.eprintln($"error: {warnings} warning{if (warnings == 1) "" else "s"}, and --deny-warnings turns them into errors");
        return .{ .ok = false };
    }
    if (opts.check_only) return .{ .ok = true };
    if (!p.tests and w.main == null) {
        io.eprintln($"error: {input} has no 'pub fn main() void'");
        return .{ .ok = false };
    }
    const fuzz_target = if (opts.fuzz) |part| (fuzz.pick(al, &w, part, input) orelse return .{ .ok = false }) else null;
    // 热重载：入口模块的 on_reload 由运行时的热重载线程按名字找、调：没人调也要外部可见
    var on_reload: []const u8 = "";
    if (opts.hot) for (w.functions.items) |f| {
        if (f.unit == 0 and f.display == "on_reload" and f.body != null) {
            f.used_outside = true;
            on_reload = f.symbol;
        }
    };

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
    // release 档交给 lld 做 ThinLTO（同 C++ 的驱动）：每个模块只跑 pre-link 的一半、出带摘要的 bitcode，内联和后半的优化在链接时跨模块做；
    // 插桩的（消毒器）要的是每个模块优化完的样子，照旧一个模块一个目标文件
    const thin = opts.release and opts.sanitize == 0 and !opts.coverage and !opts.hot;
    // 插桩的（消毒器、覆盖率）和不插桩的分开放（同 C++ 的驱动）
    const hot_kind = if (!opts.hot) "" else if (opts.patch.len != 0) "_patch" else "_hot";
    const kind = fmt.alloc_print(al, $"{if (opts.release) "release" else "debug"}{san_suffix(opts.sanitize)}{if (opts.coverage) "_cov" else ""}{if (opts.profile) "_prof" else ""}{hot_kind}").!;
    const suffix = if (opts.benches) "_bench" else if (opts.tests) "_test" else if (fuzzing) "_fuzz" else "";
    // --coverage：插计数的是用户自己的包里的模块（不是 std、下载的包、C 头文件翻成的）；计数写进 <out>/coverage/<名字>.profraw
    var cov = Coverage{};
    if (opts.coverage) cov = coverage_setup(al, &p, opts.out_dir, suffix);
    const obj_dir = fmt.alloc_print(al, $"{opts.out_dir}/obj/{kind}{suffix}").!;
    io.blocking().make_path(obj_dir) catch {};
    var objs: List([]const u8) = .{};
    defer objs.deinit(al);
    const cache_root = if (opts.cache_dir.len != 0) opts.cache_dir else fmt.alloc_print(al, $"{opts.out_dir}/cache").!;
    const cache = Cache{ .dir = fmt.alloc_print(al, $"{cache_root}/obj").!, .salt = fmt.alloc_print(al, $"{kind}{suffix}{if (thin) "/thin" else ""}/{c.span(target.triple)}/{compiler_stamp(al)}").! };
    io.blocking().make_path(cache.dir) catch {};
    var work = Work{ .a, .l = &l, .w = &w, .opts, .thin, .fuzz_target, .cov = &cov, .obj_dir, .cache };
    if (!compile_all(&work, &objs, al)) return .{ .ok = false };
    prune_cache(al, cache.dir);
    if (opts.patch.len != 0) {
        var pr = link_patch(a, al, tc, objs.items, opts);
        if (pr.ok) hot_info(a, &pr, &p, &w, on_reload);
        return pr;
    }

    // 运行时、包里的 C / C++、链接
    const rt_dir = fmt.alloc_print(al, $"{opts.out_dir}/rt{san_suffix(opts.sanitize)}{if (opts.hot) "_hot" else ""}").!;
    io.blocking().make_path(rt_dir) catch {};
    if (!runtime_objects(al, tc, rt_dir, opts.sanitize, opts.hot, &objs)) return .{ .ok = false };
    const name = p.units.items[0].prefix; // 入口模块的前缀（包里的是 包名.路径，散文件是文件名；同 C++ 的驱动）
    // 绝对路径：起它的时候不按 PATH 找、也不看当前目录怎么写
    const out = if (is_absolute(opts.out_dir)) opts.out_dir else fmt.alloc_print(al, $"{(process.cwd(al) catch ".")}/{opts.out_dir}").!;
    var link_args: List([]const u8) = .{};
    defer link_args.deinit(al);
    if (!c_side(al, tc, &p, &w, opts, out, obj_dir, &objs, &link_args)) return .{ .ok = false };
    if (san_flag(opts.sanitize)) |f| link_args.push(al, f).!; // clang 驱动链上消毒器的运行时
    if (opts.profile and !profiler_objects(al, tc, rt_dir, &objs, &link_args)) return .{ .ok = false }; // Tracy 的客户端
    if (fuzzing) fuzz.link_args(al, tc, &link_args); // ……和 libFuzzer（它带 main）
    if (opts.coverage) link_args.push(al, "-fprofile-instr-generate").!; // ……和覆盖率的 profile 运行时
    const exe_path = if (opts.output.len != 0) opts.output else fmt.alloc_print(al, $"{out}/bin/{kind}/{name}{suffix}{if (builtin.os == .windows) ".exe" else ""}").!;
    if (opts.hot) { // 热重载：符号都导出（补丁按名字链到这里、热重载的线程按名字找入口）；Windows 另出导入库给补丁链
        if (builtin.os == .windows) {
            link_args.append_slice(al, &.{ "-Wl,--export-all-symbols", fmt.alloc_print(al, $"-Wl,--out-implib={exe_path}.a").! }).!;
        } else {
            link_args.push(al, "-rdynamic").!;
        }
    }
    if (thin) link_args.push(al, fmt.alloc_print(al, $"-Wl,--thinlto-cache-dir={cache_root}/lto").!).!; // lld 认出 bitcode 自己做 ThinLTO；没改的模块不重新优化、生成，lld 自己清理
    const exe = mem.dupe(a, u8, exe_path).!;
    io.blocking().make_path(load.dir_of(exe)) catch {};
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
    var r = Result{ .ok = true, .exe };
    if (fuzz_target) |f| {
        const t = f.test_decl.?;
        r.fuzz_name = mem.dupe(a, u8, t.name).!;
        r.fuzz_corpus = mem.dupe(a, u8, emit.corpus_of(al, &p, f.unit, t.name)).!;
    }
    if (opts.hot) hot_info(a, &r, &p, &w, on_reload);
    if (opts.coverage) {
        r.profraw = mem.dupe(a, u8, c.span(cov.profraw)).!;
        var files: List([]const u8) = .{};
        for (cov.units, 0..) |on, u| {
            if (on) files.push(a, mem.dupe(a, u8, c.span(cov.files[u])).!).!;
        }
        r.cov_files = files.to_owned_slice(a).!;
    }
    return r;
}

pub fn free_result(a: mem.Allocator, r: Result) void {
    mem.free(a, r.exe);
    mem.free(a, r.fuzz_name);
    mem.free(a, r.fuzz_corpus);
    mem.free(a, r.profraw);
    for (r.cov_files) |f| mem.free(a, f);
    mem.free(a, r.cov_files);
    mem.free(a, r.on_reload);
    mem.free(a, r.error_names);
    for (r.watched) |f| mem.free(a, f);
    mem.free(a, r.watched);
    for (r.c_sources) |f| mem.free(a, f);
    mem.free(a, r.c_sources);
}

// run --hot 要的（起的那版和补丁都给）：on_reload 的符号、错误名、要看的源文件和其中包里的 C
fn hot_info(a: mem.Allocator, r: *Result, p: *const load.Program, w: *const World, on_reload: []const u8) void {
    r.on_reload = mem.dupe(a, u8, on_reload).!;
    r.error_names = sorted_error_names(a, w);
    var watched: List([]const u8) = .{};
    var cs: List([]const u8) = .{};
    for (p.units.items) |u| {
        if (!u.is_c) watched.push(a, mem.dupe(a, u8, u.path).!).!;
    }
    for (p.packages.items) |pk| {
        for (pk.c.sources) |src| {
            const path = fmt.alloc_print(a, $"{pk.dir}/{src}").!;
            watched.push(a, path).!;
            cs.push(a, mem.dupe(a, u8, path).!).!;
        }
    }
    r.watched = watched.to_owned_slice(a).!;
    r.c_sources = cs.to_owned_slice(a).!;
}

// 程序用到的错误名：排好序、一行一个（错误码按它编号：变了的话跑着的程序里的错误码对不上）
fn sorted_error_names(a: mem.Allocator, w: *const World) []const u8 {
    var names: List([]const u8) = .{};
    defer names.deinit(a);
    var it = w.error_names.iter();
    while (it.next()) |n| names.push(a, n).!;
    names.items.sort_by(|x, y| mem.less(x.*, y.*));
    var out: List(u8) = .{};
    for (names.items) |n| {
        out.append_slice(a, n).!;
        out.push(a, '\n').!;
    }
    return out.to_owned_slice(a).!;
}

// 热重载的补丁：这次改了的函数（钩子留下来的模块）链成 DLL / .so；没有改了的函数时不出补丁（exe 是空的）
fn link_patch(a: mem.Allocator, al: mem.Allocator, tc: toolchain.Toolchain, objs: []const []const u8, opts: Options) Result {
    if (objs.len == 0) return .{ .ok = true };
    var extra: List([]const u8) = .{};
    defer extra.deinit(al);
    if (builtin.os == .windows) {
        extra.append_slice(al, &.{ "-shared", fmt.alloc_print(al, $"{opts.base_exe}.a").! }).!; // exe 的导入库（链 exe 时生成的）
    } else {
        extra.append_slice(al, &.{ "-shared", "-Wl,-Bsymbolic" }).!; // 补丁里定义了的绑定到自己，没定义的装的时候到 exe 里找
    }
    io.blocking().make_path(load.dir_of(opts.patch)) catch {};
    if (!link(al, tc, objs, extra.items, opts.patch)) {
        io.eprintln("error: linking the patch failed");
        return .{ .ok = false };
    }
    return .{ .ok = true, .exe = mem.dupe(a, u8, opts.patch).! };
}

// --coverage 的设置：哪些模块插计数、文件表（下标是模块的，绝对路径、斜杠统一成 /：写映射和出报告用同一个）、profraw 的路径
const Coverage = struct {
    units: []const bool = &.{},
    files: [][*:0]const u8 = &.{},
    profraw: [*:0]const u8 = "",
};

fn coverage_setup(al: mem.Allocator, p: *const load.Program, out_dir: []const u8, suffix: []const u8) Coverage {
    const units = mem.alloc(al, bool, p.units.items.len).!;
    const files = mem.alloc(al, [*:0]const u8, p.units.items.len).!;
    for (p.units.items, 0..) |u, i| {
        units[i] = !u.is_c and !p.packages.items[u.package].external; // std 不是根包时也算 external
        files[i] = c.dupe_z(al, cov_path(al, u.path)).!.ptr;
    }
    const raw = cov_path(al, fmt.alloc_print(al, $"{out_dir}/coverage/{p.units.items[0].prefix}{suffix}.profraw").!);
    io.blocking().make_path(load.dir_of(raw)) catch {};
    return .{ .units, .files, .profraw = c.dupe_z(al, raw).!.ptr };
}

fn cov_path(al: mem.Allocator, path: []const u8) []const u8 {
    if (is_absolute(path)) return toolchain.normalize(al, path);
    return toolchain.normalize(al, fmt.alloc_print(al, $"{process.cwd(al) catch "."}/{path}").!);
}

// 跑完插了计数的程序：合并计数、读回 exe 里的映射，按行报告（中间层；同 C++ 的 coverage_report）；出错时报告里写一行
pub fn coverage_report(a: mem.Allocator, r: Result) []u8 {
    var l = emit.Llvm.open(a) catch return mem.dupe(a, u8, "coverage report failed: can't load the compiler's library\n").!;
    defer l.deinit();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const files = mem.alloc(al, [*:0]const u8, r.cov_files.len).!;
    for (r.cov_files, 0..) |f, i| files[i] = c.dupe_z(al, f).!.ptr;
    var why: ?[*:0]u8 = null;
    const text = l.ext.coverage_report(c.dupe_z(al, r.exe).!.ptr, c.dupe_z(al, r.profraw).!.ptr, files.ptr, files.len, &why);
    defer l.ext.free(text);
    defer l.ext.free(why);
    if (text) |t| return mem.dupe(a, u8, c.span(t)).!;
    return fmt.alloc_print(a, $"coverage report failed: {if (why) |w| c.span(w) else "?"}\n").!;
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
    l: *const emit.Llvm, // llvm-c 和中间层
    w: *World,
    opts: Options,
    thin: bool, // 出 ThinLTO 的 bitcode（release 档、不插桩）
    fuzz_target: ?*hir.Function, // basalt fuzz 的模糊测试块
    cov: *const Coverage, // --coverage
    obj_dir: []const u8,
    cache: Cache,
    next: u32 = 0,
    failed: bool = false,
    results: []?[]const u8 = &.{}, // 每个模块的目标文件（从 a 分配）
};

fn compile_all(work: *Work, objs: *List([]const u8), al: mem.Allocator) bool {
    const a = work.a;
    const n = work.w.prog.units.items.len;
    const results = mem.alloc(al, ?[]const u8, n).!;
    for (results) |*r| r.* = null;
    work.results = results;
    const want = if (work.opts.jobs != 0) work.opts.jobs as usize else #min(thread.cpu_count(), 16);
    const count = #max(1, #min(want, n));
    var threads: List(thread.Thread(void)) = .{};
    defer threads.deinit(al);
    for (1..count) |_| {
        const t = thread.spawn(a, .{ .name = "codegen" }, work_loop, .{work}) catch break; // 起不了就少几个
        threads.push(al, t).!;
    }
    work_loop(work); // 这个线程也干
    for (threads.items) |*t| t.join();
    defer for (results) |r| {
        if (r) |x| mem.free(a, x);
    };
    if (#atomic_load(&work.failed, .acquire)) return false;
    for (results) |r| {
        if (r.?.len != 0) objs.push(al, mem.dupe(al, u8, r.?).!).!; // 空的：钩子不要这个模块（热重载的补丁里没有改了的函数）
    }
    return true;
}

fn work_loop(work: *Work) void {
    const api = &work.l.api;
    const tm = target.machine(api, work.opts.release) catch {
        #atomic_store(&work.failed, true, .release);
        return;
    };
    defer api.dispose_target_machine(tm);
    const n = work.w.prog.units.items.len as u32;
    while (true) {
        const k = #atomic_rmw(&work.next, .add, 1, .relaxed);
        if (k >= n or #atomic_load(&work.failed, .acquire)) break;
        var arena = mem.Arena.init(work.a);
        defer arena.deinit();
        const al = arena.allocator();
        const obj = fmt.alloc_print(al, $"{work.obj_dir}/{work.w.prog.units.items[k].prefix}.o").!;
        if (compile_module(work, al, tm, k, obj)) |got| {
            work.results[k] = mem.dupe(work.a, u8, got).!;
        } else {
            #atomic_store(&work.failed, true, .release);
        }
    }
}

// 一个模块：生成、校验，缓存里有就用缓存的目标文件，没有再优化、出目标文件、放进缓存（各自的 LLVMContext）；给出要链的目标文件。
// obj：--emit-llvm 时 IR 写在它旁边（这时不用缓存：要的是优化完的 IR）
fn compile_module(work: *const Work, al: mem.Allocator, tm: *llvm.TargetMachine, unit: u32, obj: []const u8) ?[]const u8 {
    const a = work.a;
    const api = &work.l.api;
    const w = work.w;
    const opts = work.opts;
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
    var e = emit.Emitter.init(api, a, w, m, td, .{ .checks = !opts.release, .debug_info = true, .sanitize = opts.sanitize, .fuzz_target = work.fuzz_target, .coverage = work.cov.units, .hot = opts.hot, .benches = opts.benches });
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
    // --coverage：插了计数的函数写成覆盖映射、计数降成计数器（中间层；同 C++ 版在管线开头做）
    if (opts.coverage) work.l.ext.coverage(m, e.cov_fns.items.ptr, e.cov_fns.items.len, work.cov.files.ptr, work.cov.files.len, work.cov.profraw);
    // 钩子要的是每次优化完的模块（热重载）：不用缓存，目标文件写在 obj
    const cached = if (opts.on_module != null) obj else fmt.alloc_print(al, $"{work.cache.dir}/{cache_key(al, api, m, work.cache.salt)}.o").!;
    if (!opts.emit_llvm and opts.on_module == null and toolchain.exists(cached)) {
        io.blocking().touch(cached) catch {}; // 用到了：清理时按最近用到的算
        return cached;
    }
    const instrument = if (work.fuzz_target != null) work.l.ext.fuzzer_coverage else null;
    target.optimize(api, m, tm, .{ .release = opts.release, .thin_lto = work.thin, .sanitize = opts.sanitize, .instrument }) catch {
        io.eprintln($"error: {path}: the optimizer failed");
        return null;
    };
    if (opts.hot) target.expose_hot(api, m);
    if (opts.on_module) |h| {
        if (!h.f(h.ctx, unit, work.l, m)) return ""; // 这个模块不出目标文件
    }
    if (opts.emit_llvm) write_ll(a, api, m, obj);
    // ThinLTO：“目标文件”是带摘要的 bitcode，后端在链接时（lld）
    const bytes = (if (work.thin) target.take_buffer(api, a, work.l.ext.thin_bitcode(m)) else target.emit_object(api, a, m, tm)) catch {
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

fn runtime_objects(al: mem.Allocator, tc: toolchain.Toolchain, dir: []const u8, sanitize: u8, hot: bool, out: *List([]const u8)) bool {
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
            if (hot) argv.push(al, "-DBS_HOT=1").!; // 热重载的线程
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
    io.blocking().make_path(inc) catch {};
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
        io.blocking().make_path(c_dir) catch {};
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
        io.blocking().make_path(c_dir) catch {};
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

// dump c-import：程序 import 到的 C 模块——头文件翻成的 basalt 源码（末尾列着翻不了的）、static inline 的 C 包装（同 C++ 版）
pub fn dump_c_import(a: mem.Allocator, input: []const u8) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const tc = find_toolchain(al) orelse {
        io.eprintln("error: can't find the toolchain (clang)");
        return 1;
    };
    var reader = load.CReader{ .root = tc.root, .clang_exe = tc.clang, .triple = c.span(target.triple) };
    defer reader.deinit();
    var p = load.Program.init(a);
    defer p.deinit();
    p.c_reader = &reader;
    const loaded = p.load(input);
    for (p.diags.items) |d| print_load_diag(al, d);
    if (!loaded) {
        if (p.failure.len != 0) io.eprintln($"error: can't load {input}: {p.failure}"); // 没有说法的：诊断已经打过了
        return 1;
    }
    var any = false;
    for (p.units.items) |u| {
        if (!u.is_c) continue;
        any = true;
        io.println($"// ---- {u.path}\n{u.text}");
    }
    for (p.c_wraps.items) |w| io.println($"// ---- C wrappers of '{w.name}' (compiled with the program)\n{w.text}");
    if (!any) io.eprintln("note: the program imports no C module (package.jsonc \"c\".\"modules\")");
    return 0;
}

// 工具链：先按 BASALT_LIB（编译器的库）所在的地方找，再按这个程序所在的地方找
pub fn find_toolchain(al: mem.Allocator) ?toolchain.Toolchain {
    return toolchain.find(al, toolchain.compiler_dir(al) orelse dir_of_exe(al));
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
    snippet(al, ls, indent, s.begin, s.end);
}

// 诊断下面的那一行源码和 ^（同 C++ 版的 Diags::render）：^ 对齐到列（按码点数空格；制表符保留），长度按这一行里的部分
fn snippet(al: mem.Allocator, ls: *const doc.Lines, indent: []const u8, begin: u32, end: u32) void {
    const text = ls.text;
    const line = ls.line_of(begin);
    const first = ls.starts[line - 1] as usize;
    var stop = if (line < ls.starts.len) ls.starts[line] as usize else text.len;
    while (stop > first and (text[stop - 1] == '\n' or text[stop - 1] == '\r')) stop -= 1;
    var pad: List(u8) = .{};
    defer pad.deinit(al);
    for (text[first..#min(begin as usize, stop)]) |ch| {
        if (ch & 0xC0 != 0x80) pad.push(al, if (ch == '\t') '\t' else ' ').!;
    }
    const last = #min(#max(end as usize, begin as usize + 1), stop);
    var width: usize = 0;
    if (begin as usize < last) {
        for (text[begin as usize .. last]) |ch| {
            if (ch & 0xC0 != 0x80) width += 1;
        }
    }
    var carets: List(u8) = .{};
    defer carets.deinit(al);
    for (0..#max(width, 1)) |_| carets.push(al, '^').!;
    io.eprintln($"{indent}    {text[first..stop]}");
    io.eprintln($"{indent}    {pad.items}{carets.items}");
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
    snippet(al, &ls, "", d.begin, d.end);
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
    fuzz: bool = false, // // #fuzz：按 basalt fuzz 编、交给 libFuzzer 跑（固定的种子、至多一百万轮，语料用输出目录里空的）
    fuzz_minimize: bool = false, // // #fuzz: minimize：跑完再精简语料
    coverage: bool = false, // // #coverage：插计数跑、报告接在输出后面
    hot_edits: List([2][]const u8) = .{}, // // #hot: 旧 => 新：按 run --hot 跑，程序每多打一行改一处（run_hot_case）
    skip: ?[]const u8 = null, // 这一步还不跑的（thread 的消毒器不在 Linux 上时）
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
        } else if (d == "fuzz" or d == "fuzz: minimize") {
            sp.fuzz = true;
            sp.fuzz_minimize = d != "fuzz";
        } else if (d == "coverage") {
            sp.coverage = true;
        } else if (d.starts_with("hot:")) {
            const e = d[4..];
            if (e.index_of(" => ")) |arrow| sp.hot_edits.push(al, .{ e[0..arrow].trim(), e[arrow + 4 ..].trim() }).!;
        }
    }
    return sp;
}

// 编出来跑一个档：退出码、输出（标准输出 + 标准错误）里有每一段期望
fn run_case(a: mem.Allocator, al: mem.Allocator, path: []const u8, sp: *const Spec, release: bool, out_dir: []const u8, why: *List(u8)) bool {
    if (sp.hot_edits.items.len != 0) return if (release) true else run_hot_case(a, al, path, sp, out_dir, why); // 热重载只有开发档
    const r = build(a, path, .{ .release, .tests = sp.tests, .out_dir, .sanitize = sp.sanitize, .profile = sp.profile, .coverage = sp.coverage, .fuzz = if (sp.fuzz) "" else null });
    if (!r.ok) {
        why.append_slice(al, fmt.alloc_print(al, $"  build failed ({if (release) "release" else "debug"})\n").!).!;
        return false;
    }
    defer free_result(a, r);
    var text: []const u8 = "";
    var code: i32 = 0;
    if (sp.fuzz) {
        // 语料用输出目录里空的（同 C++ 的 test-cases）；说明接在程序的输出后面
        var out: List(u8) = .{};
        defer out.deinit(al);
        const corpus = fmt.alloc_print(al, $"{out_dir}/fuzz-corpus/{load.stem(path)}").!;
        io.blocking().delete_tree(al, corpus) catch {};
        code = fuzz.run(al, r.exe, r.fuzz_name, corpus, out_dir, &.{ "-seed=1", "-runs=1000000" }, &out);
        if (sp.fuzz_minimize and code == 0) code = fuzz.minimize(al, r.exe, r.fuzz_name, corpus, out_dir, &out);
        text = mem.dupe(al, u8, out.items).!;
    } else {
        var argv: List([]const u8) = .{};
        defer argv.deinit(al);
        argv.push(al, r.exe).!;
        argv.append_slice(al, sp.args.items).!;
        if (sp.coverage) io.blocking().delete(r.profraw) catch {}; // 上一次的计数
        var res = process.run_with(io.blocking(), al, .{ .argv = argv.items, .stdout = .pipe, .stderr = .pipe }, .{ .timeout = time.Duration.from_secs(60) }) catch {
            why.append_slice(al, "  can't run it\n").!;
            return false;
        };
        defer res.deinit(al);
        text = fmt.alloc_print(al, $"{res.stdout}{res.stderr}").!;
        code = res.code as i32;
        if (sp.coverage) {
            const report = coverage_report(a, r);
            defer mem.free(a, report);
            text = fmt.alloc_print(al, $"{text}{report}").!;
        }
    }
    var ok = true;
    const kind = if (release) "release" else "debug";
    if (code != sp.exit_code as i32) {
        ok = false;
        why.append_slice(al, fmt.alloc_print(al, $"  {kind}: exit code {code}, want {sp.exit_code}\n").!).!;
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

// // #hot 的用例（同 C++ 的 test-cases）：拷一份用例文件，起 basalt-selfhost run --hot 它；程序每多打一行改一处（第一行以后改第一处），
// 等它结束（至多 2 分钟）。basalt-selfhost 是编译器旁边的那个（build.ps1 / build.sh 编的）：没有时跳过
fn run_hot_case(a: mem.Allocator, al: mem.Allocator, path: []const u8, sp: *const Spec, out_dir: []const u8, why: *List(u8)) bool {
    const self_exe = fmt.alloc_print(al, $"{toolchain.compiler_dir(al) orelse ""}basalt-selfhost{if (builtin.os == .windows) ".exe" else ""}").!;
    if (!toolchain.exists(self_exe)) {
        io.println($"skip {path}: no {self_exe} (build it with build.ps1 / build.sh)");
        return true;
    }
    var blk = io.blocking();
    const dir = fmt.alloc_print(al, $"{out_dir}/hot-cases").!;
    io.blocking().make_path(dir) catch {};
    const copy = fmt.alloc_print(al, $"{dir}/{load.filename(path)}").!;
    var text: []const u8 = (io.read_file(blk, al, path) catch {
        why.append_slice(al, "  can't read the case\n").!;
        return false;
    });
    io.write_atomic(blk, al, copy, text) catch {
        why.append_slice(al, fmt.alloc_print(al, $"  can't write {copy}\n").!).!;
        return false;
    };
    var child = process.spawn(blk, .{ .argv = &.{ self_exe, "run", "--hot", fmt.alloc_print(al, $"--out-dir={out_dir}").!, copy }, .stdout = .pipe, .stderr = .pipe }) catch {
        why.append_slice(al, fmt.alloc_print(al, $"  can't start {self_exe}\n").!).!;
        return false;
    };
    // 两个管道各一个线程读（读满了子进程会卡住）；读到的放进 Capture，这里数标准输出的行
    var out = Capture{ .a };
    var err = Capture{ .a };
    defer out.deinit();
    defer err.deinit();
    var t1 = thread.spawn(a, .{ .name = "hot-stdout" }, Capture.drain, .{ &out, child.stdout.? }) catch null;
    var t2 = thread.spawn(a, .{ .name = "hot-stderr" }, Capture.drain, .{ &err, child.stderr.? }) catch null;
    var edits: usize = 0;
    var code: i32 = 0;
    var timed_out = false;
    const t0 = time.Instant.now();
    while (true) {
        if (child.try_wait()) |rc| {
            code = rc as i32;
            break;
        }
        if (t0.elapsed().ms() > 120000) {
            child.kill(blk);
            code = child.wait(blk) as i32;
            timed_out = true;
            break;
        }
        blk.sleep(.from_ms(50)) catch {};
        if (edits == sp.hot_edits.items.len or out.lines() <= edits) continue; // 程序还没多打一行
        text = apply_edit(al, text, sp.hot_edits.items[edits]);
        edits += 1;
        io.write_atomic(blk, al, copy, text) catch {};
    }
    if (t1) |*t| t.join();
    if (t2) |*t| t.join();
    blk.close(child.stdout.?);
    blk.close(child.stderr.?);
    const got = fmt.alloc_print(al, $"{out.text()}{err.text()}").!;
    var ok = true;
    if (code != sp.exit_code as i32 or timed_out) {
        ok = false;
        why.append_slice(al, fmt.alloc_print(al, $"  hot: exit code {code}, want {sp.exit_code}{if (timed_out) " (timed out after 2 minutes)" else ""}\n").!).!;
    }
    for (sp.outputs.items) |want| {
        if (got.index_of(want) == null) {
            ok = false;
            why.append_slice(al, fmt.alloc_print(al, $"  hot: output lacks: {want}\n").!).!;
        }
    }
    if (!ok) why.append_slice(al, fmt.alloc_print(al, $"  --- output ---\n{got}  --------------\n").!).!;
    return ok;
}

// 改一处：第一个不在 // #hot 那几行里的“旧”
fn apply_edit(al: mem.Allocator, text: []const u8, e: [2][]const u8) []const u8 {
    var from: usize = 0;
    while (text[from..].index_of(e[0])) |rel| {
        const at = from + rel;
        var bol = at;
        while (bol > 0 and text[bol - 1] != '\n') bol -= 1;
        if (text[bol..at].index_of("// #hot") == null) return fmt.alloc_print(al, $"{text[0..at]}{e[1]}{text[at + e[0].len ..]}").!;
        from = at + 1;
    }
    return text;
}

// 一个管道读到的东西（读的线程写、等的线程看）
const Capture = struct {
    a: mem.Allocator,
    mu: sync.Mutex = .{},
    buf: List(u8) = .{},

    fn drain(self: *Capture, f: io.File) void {
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = f.read(io.blocking(), &chunk) catch return;
            if (n == 0) return;
            var g = self.mu.lock();
            defer g.deinit();
            self.buf.append_slice(self.a, chunk[0..n]).!;
        }
    }

    fn lines(self: *Capture) usize {
        var g = self.mu.lock();
        defer g.deinit();
        var n: usize = 0;
        for (self.buf.items) |ch| {
            if (ch == '\n') n += 1;
        }
        return n;
    }

    fn text(self: *Capture) []const u8 {
        return self.buf.items; // 读的线程都 join 了以后才调
    }

    fn deinit(self: *Capture) void {
        self.buf.deinit(self.a);
    }
};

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

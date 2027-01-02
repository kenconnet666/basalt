//*
构建：装模块 → 检查（诊断打出来）→ 每个模块一个 LLVM 模块，几个工作线程同时
生成、优化、出目标文件（按内容缓存；release 档出 ThinLTO 的 bitcode）→ 包里的 C / C++、
export 的头文件 → 用工具链的 clang 当链接的驱动（lld）链成可执行文件。档：消毒器、--profile、--coverage（llvm/coverage.bsl）、
fuzz（fuzz.bsl）、run --hot 和它的补丁（hot.bsl，on_module 钩子）。

    var r = build.build(a, "main.bsl", .{});   // r.exe 是产物
*//

import std.core.c;
import std.core.mem;
import std.heap;
import std.core.fmt;
import std.io;
import std.io.path as paths;
import std.io.process;
import std.thread;
import std.thread.sync;
import std.core.collections.{List, RawList, Set};
import basalt.wgsl as wgsl;
import basalt.cinterop.reader as c_reader_mod;
import basalt.front.load;
import basalt.platform.target as platform;
import basalt.front.types;
import basalt.front.checker.{Said, World, check_world};
import basalt.link.{dress};
import basalt.link.pe as pe_link;
import basalt.llvm.emit;
import basalt.llvm.llvm;
import basalt.llvm.target;
import basalt.platform.toolchain;
import std.core.hash;
import std.core.time;
import basalt.front.hir;
import ..fuzz;
import ..bare;
pub import .tools.{add_toolchain_to_path, c_reader};
pub import .instrument.{coverage_report};
pub import .codegen.{Remark};
pub import .live;
pub import .library.{system_libs};
import .fresh;
import basalt.cinterop.cheader;
// ---------------------------------------------------------------- 测试
import std.core.testing;
import basalt.pkg.packages;

pub const Options = struct {
    release: bool = false,
    checks: bool = false, // --checks：release 档也留着运行时的检查（下标、溢出、切片……，同 debug 档）；编译器自己的发布版带着它
    target: platform.Target = platform.host, // --target=：产物给哪个平台（selfhost/platform/target.bsl）；交叉编译的产物、缓存和本机的分开放
    package_target: bool = false, // 调用的人没挑目标（命令行没写 --target=）：入口的包的 package.jsonc 写了 "target" 就按它（GPU 的计算核、固件的包）
    cpu: []const u8 = "", // --cpu=：CPU 档（x86-64-v4、apple-m1、znver4、native……；空的是目标的默认档，platform.cpu_of）
    name_tag: []const u8 = "", // 几档各编一份时接在产物名字后面的档（"-x86-64-v3"；没写 -o 时用，commands/program.bsl 的 tiers）
    tests: bool = false, // 测试构建：test 块、生成的 main 跑测试表
    benches: bool = false, // basalt bench：bench 块（也是测试构建），入口调 std.core.diag.bench 的 bs_bench_main
    check_only: bool = false, // basalt check：读进整个包（test 块也查）、查完就停，不生成
    deny_warnings: bool = false, // --deny-warnings：有警告就失败
    output: []const u8 = "", // -o：产物放在这（默认 <out_dir>/bin/<档>/<名字>）
    quiet: bool = false, // 不打诊断（basalt fix 自己看诊断带的改法）
    heard: ?*Heard = null, // 已经打过的诊断：GPU 模块、一次给的几个路径用到同一个文件时，里面的错只打头一次
    on_checked: ?CheckedHook = null, // 装完模块、查完以后交给它（有错也交；装模块失败时 World 是空的）
    out_dir: []const u8 = "basalt-out", // 程序在 bin/<档>，缓存在 cache，目标文件在 obj
    cache_dir: []const u8 = "", // 按内容的缓存放哪（空的是 <out_dir>/cache；工作区的成员共用一个）
    hints: bool = false, // 弱警告也打出来
    comptime_profile: bool = false, // --comptime-profile：查完打一张表，编译期求值花在哪些函数、哪些地方（report.bsl）
    json_diags: bool = false, // --format=json：诊断一条一行 JSON（severity、code、file / line / col / end_line / end_col、message、notes、fixes）
    emit_llvm: bool = false, // 每个目标文件旁边写一份优化后的 IR（.ll），查后端的问题用
    // 自己的链接器（selfhost/link，toolchain.md 第 3 节的 ⑥）：x86_64 Linux 上不链 C 库的程序默认用它，碰到不认的退回 lld；--linker=lld 只用 lld
    lld_only: bool = false,
    jobs: u32 = 0, // 几个模块同时生成；0 是按 CPU 的核数（最多 16）
    sanitize: u8 = 0, // --sanitize=address / thread：1、2（同 builtin.sanitize）；thread 只在 Linux
    profile: bool = false, // --profile：编进 Tracy 的客户端（std.core.prof 报过去；builtin.profile）
    coverage: bool = false, // --coverage：用户自己的包里的文件插计数（llvm/coverage.bsl），跑完按行报告
    // PGO（build.md 第 4.6 节）：--pgo-gen 插计数，程序退出时写进 <out>/pgo/<名字>-<进程号>.profraw；
    // --pgo-use=<.profdata、.profraw 或者放它们的文件夹> 按跑出来的计数排冷热（分支的权重、函数的冷热、内联）
    pgo_gen: bool = false,
    pgo_use: []const u8 = "",
    leaks: bool = false, // run --leaks：跑的时候 heap.gpa() 每块记着在哪要的，结束时说还有什么没放
    hot: bool = false, // run --hot 的开发档（hot.bsl）：函数入口留补丁位、符号都导出、运行时编进热重载的线程
    patch: []const u8 = "", // 热重载的补丁：这次改了的函数链成 DLL / .so 放在这；没改的、全局变量、运行时用 base_exe 里的
    base_exe: []const u8 = "",
    again: []const u32 = &.{}, // 没变也要重新生成的模块（热重载：上次的补丁没装上）
    on_module: ?ModuleHook = null, // 每个模块优化完交给它（热重载记指纹、改成补丁）；返回 false 是这个模块不出目标文件。设了时不用缓存
    fuzz: ?[]const u8 = null, // basalt fuzz：名字里有它的那个模糊测试块按 libFuzzer 的入口编（fuzz.bsl；加 ASan，同 clang 的 -fsanitize=fuzzer,address）
    remarks: bool = false, // 收优化备注（--release --remarks、LSP）：Result.remarks；收的时候不用缓存、不做 ThinLTO（备注在模块的管线里出）
    cancel: ?*const bool = null, // 别的线程（原子地）置上：没开始生成的模块不再生成、构建失败（LSP 收备注时文档又改了、要退出）
    compile_only: bool = false, // 出完目标文件就停，不链接（LSP 收备注）
    // --objects=<目录>：出完目标文件就停，把这次的目标文件（在按内容的缓存里）拷到这个目录、不链接——macOS 的种子在 Linux 上交叉编出、
    // 到 macOS 上用系统的 SDK 和运行时一起链（GitHub CI 的 mac-seed 任务）
    objects_to: []const u8 = "",
    // --preload=<库>:<符号>：这个库放在链接输入的最前面（Windows 是导入表的第一个 DLL、Linux 是第一个 DT_NEEDED：进程一起来先载它），
    // 符号记成一定要有的（没人引用时链接器不链它）。编译器自己用它接 mimalloc（build.ps1），程序换整个进程的分配器也能用
    preload: []const u8 = "",
    library: emit.Library = .none, // --shared / --static（-o 写的是动态库的名字时也是）：编成给 C 用的库，旁边放一份头文件（cheader.bsl）
    time_trace: bool = false, // --time-trace（同 clang 的 -ftime-trace）：各阶段和优化的每个 pass 的时间写成 <out_dir>/time-trace.json（Perfetto / chrome://tracing 看）
    dump_ir: bool = false, // basalt dump llvm：每个模块按这一档优化完（不做 ThinLTO）把 IR 打到标准输出，不出目标文件、不链接
    o2_again: bool = false, // release 档：每个模块优化完在拷贝上再过一遍 O2，还能再省 10% 以上的函数报出来、构建失败（llvm.md 第 7 节；不用缓存、不做 ThinLTO）
};

// 查完的钩子：(ctx, 装好的程序, 查完的整个程序或者空的)
// #gpu_module("k.bsl") 的钩子（syntax.md 第 19.2 节）：计算核的模块在这个进程里按 spirv-vulkan 另编一遍（同一个输出目录、缓存，
// 没改的不重新生成），读回 .spv 的字节交给检查器（它当常量嵌进程序、记进指纹）。档跟着宿主（debug / release）。
// basalt check：只按 spirv-vulkan 查一遍（查过是空的字节）
fn gpu_module_hook(ctx: *anyopaque, path: []const u8, target_name: []const u8, a: mem.Allocator) ?[]const u8 {
    return (ctx as *Builder).gpu_module(path, target_name, a, true);
}

pub const CheckedHook = struct {
    ctx: *anyopaque,
    f: *fn (*anyopaque, *load.Program, ?*World) void,
};

// 模块优化完的钩子（几个工作线程同时调）：(ctx, 模块的下标, llvm-c 和中间层, 模块)
pub const ModuleHook = struct {
    ctx: *anyopaque,
    f: *fn (*anyopaque, u32, *const emit.Llvm, *llvm.Module) bool,
    // 仅热重载使用。检查完成后、LLVM 加载前检查会话，补丁返回 false 时交回空对象列表。
    before_emit: ?*fn (*anyopaque, *const World, []const u8) bool = null,
};

/// 打出来的一条诊断；file 是空的没有位置
pub const Told = struct { file: []const u8, at: u32, code: []const u8, message: []const u8, text: []const u8 };

/// 打过的诊断。几个 GPU 模块、一次给的几个路径用到同一个文件，里面的错每编一个就碰到一次：只说头一次
pub const Heard = struct {
    keys: Set([]const u8) = .{},

    pub fn first(
        self: *Heard, a: mem.Allocator, path: []const u8, at: u32, code: []const u8, message: []const u8
    ) bool {
        const key = fmt.alloc_print(a, $"{path}:{at}:{code}:{message}");
        if (self.keys.contains(key)) {
            mem.free(a, key);
            return false;
        }
        self.keys.put(a, key);
        return true;
    }

    pub fn deinit(self: *Heard, a: mem.Allocator) void {
        var it = self.keys.iter();
        while (it.next()) |k| { mem.free(a, k); }
        self.keys.deinit(a);
    }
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
    remarks: []Remark = &.{}, // Options.remarks：用户自己的包里的，按位置排好、去重（也从 a 分配）
};

// a 要线程安全（生成的几个线程同时从它分配：heap.gpa() 这样的，不能是 Arena）；Result 里的从它分配，用完 free_result。
// 一次构建按阶段走（2026-12-14 拆开，用户定的）：准备（工具链、CPU、读 C 头文件的）→ 装模块、检查 → 定输出（目录、缓存、插桩，
// 运行时在另一个线程上编）→ 生成目标文件 → 运行时和包里的 C、链接；阶段之间的状态在 Builder 里，deinit 收尾
pub fn build(a: mem.Allocator, input: []const u8, options: Options) Result {
    var opts = options;
    if (opts.package_target) {
        if (load.package_target(a, input)) |t| opts.target = t;
    }
    if (live.fits(&opts)) return live.build(a, input, opts); // 常驻进程、热重载：上次查好的程序接着用
    return build_alone(a, input, opts);
}

/// 不接着上次查好的程序、从头走一遍的构建（一次一个进程的命令行都是它）。opts 的目标已经定好
pub fn build_alone(a: mem.Allocator, input: []const u8, opts: Options) Result {
    var b = Builder{ .a, .input, .opts, .arena = mem.Arena.init(a), .p = load.Program.init(a), .reader = undefined };
    defer b.deinit();
    // 整个构建没变（读过的文件、选项、编译器都和上次编成时一样，产物还在）：不装模块、不检查，直接交回上次的产物（fresh.bsl）
    const record = fresh.place(b.al(), input, &opts);
    if (record) |r| {
        const old = fresh.still(b.al(), r);
        if (old != null and !(old.told.len != 0 and opts.deny_warnings)) {
            if (!opts.quiet) b.tell(old.told);
            return .{ .ok = true, .exe = mem.dupe(a, u8, old.exe) };
        }
    }
    const read_at = time.unix() * 1_000_000_000;
    if (!b.start() or !b.report()) return .{ .ok = false };
    if (b.opts.check_only) return .{ .ok = true };
    if (b.opts.target.os == .webgpu) return b.wgsl_output(); // WGSL 是文本，从 HIR 直接出（selfhost/wgsl），不经 LLVM
    // null：上次的目标文件被缓存清理删掉了，不再用上次的清单，照常生成一遍
    const out = b.produce(a) ?? return build_alone(a, input, opts);
    if (record) |r| { if (out.ok and out.exe.len != 0) fresh.save(&b, r, out.exe, read_at); }
    return out;
}

// 一次构建的状态（build 按阶段调它的方法）。地址不能变：World、生成的工作、运行时的线程都指着这里的字段
pub const Builder = struct {
    a: mem.Allocator,
    input: []const u8,
    opts: Options,
    arena: mem.Arena,
    p: load.Program,
    // prepare
    fuzzing: bool = false,
    tc: toolchain.Toolchain = undefined,
    cpu: platform.Cpu = undefined,
    reader: c_reader_mod.Reader,
    trace_lib: ?emit.Llvm = null, // --time-trace：记时间的是 LLVM（不放：同以前，载了就留着）
    tr: Trace = .{},
    // load_and_check
    tt: types.TypeTable = undefined,
    tt_ok: bool = false,
    mine: RawList(bool) = .{}, // 测试构建：哪些模块是根包的（它们的 test 块才跑）
    w: World = undefined,
    // plan
    fuzz_target: ?*hir.Function = null,
    on_reload: []const u8 = "",
    thin: bool = false,
    plat: []const u8 = "",
    kind: []const u8 = "",
    suffix: []const u8 = "",
    cov: Coverage = .{},
    obj_dir: []const u8 = "",
    own_dir: []const u8 = "", // 它底下这个程序自己的
    objs: RawList([]const u8) = .{},
    cache_root: []const u8 = "",
    pgo: Pgo = .{},
    cache: Cache = undefined,
    remarks: RemarkList = undefined,
    // 留着接着用的（live.bsl）：每个模块上次的目标文件（null：要重新生成）和那时的样子
    live: bool = false,
    made: []?[]const u8 = &.{},
    shapes: []u64 = &.{},
    // generate
    plain: bool = false,
    fp_path: []const u8 = "",
    fp: []const u8 = "",
    texts: Hashes = .{}, // 每个模块的文字
    embedded: Hashes = .{},
    reused: bool = false,
    inputs: ?pe_link.Inputs = null, // 链接器读进来的目标文件：常驻时留着，下次只读变了的
    llvm_lib: ?emit.Llvm = null, // 载了就留到最后：链接时用它的薄层在进程内跑 lld
    // link_program
    exe: []const u8 = "", // 从 a 分配：链好时交给 Result
    // 整个构建没变的记录要看的（fresh.bsl）
    said: u32 = 0, // 有几条诊断（警告、要求打的提示）
    told: []const Told = &.{}, // 打出来的样子：记在 fresh 的记录里，没改再编时照样打
    subs: RawList([]const u8) = .{}, // #gpu_module 的计算核各自的记录（比的时候连它们一起比）
    unsure: bool = false, // 有计算核的构建留不了记录：宿主也不留
    heard: Heard = .{}, // 各个 GPU 模块打过的

    // #gpu_module 的计算核编出来的字节。first：检查器头一次要；不是的是留着的构建来问变没变（live.bsl）
    pub fn gpu_module(
        self: *Builder, path: []const u8, target_name: []const u8, a: mem.Allocator, first: bool
    ) ?[]const u8 {
        const opts = self.opts;
        const cache = if (opts.cache_dir.len != 0) opts.cache_dir
            else fmt.alloc_print(self.al(), $"{opts.out_dir}/cache");
        const sub = Options{
            .release = opts.release,
            .target = platform.parse(target_name) ?? return null,
            .check_only = opts.check_only,
            .deny_warnings = opts.deny_warnings,
            .out_dir = opts.out_dir,
            .cache_dir = cache,
            .quiet = opts.quiet or !first,
            .json_diags = opts.json_diags,
            .heard = opts.heard ?? &self.heard
        };
        // 计算核自己的“整个构建没变”的记录：宿主的记录指着它；它留不了的，宿主也不留
        if (first) {
            if (fresh.place(self.al(), path, &sub)) |record| self.subs.push(self.al(), record) else self.unsure = true;
        }
        const r = build(self.a, path, sub);
        defer free_result(self.a, r);
        if (!r.ok) return null;
        if (opts.check_only) return "";
        return io.read_file(io.blocking(), a, r.exe) catch null;
    }

    @arena
    pub fn al(self: *Builder) mem.Allocator {
        return self.arena.allocator();
    }

    // Tracy 客户端的目标文件：所有项目共用（build.md 第 4.3 节），工具链、源码、CPU 档不同的分开放
    fn tracy_dir(self: *Builder) []const u8 {
        const al = self.al();
        const root = toolchain.cache_home(al) ?? self.cache_root;
        const key = hash.rapidhash(fmt.alloc_print(al, $"{self.tc.clang}|{self.tc.runtime}|{self.cpu.flag}"), 0);
        return fmt.alloc_print(al, $"{root}/{self.plat}tracy/{key:x}");
    }

    fn ext(self: *Builder) ?*const emit.Ext {
        return if (self.llvm_lib) |*x| &x.ext else null;
    }

    // 准备、装模块、查一遍。false：装不起来（已经报了）
    pub fn start(self: *Builder) bool {
        self.reader = c_reader(
            self.al(), self.opts.target,
            if (self.opts.cache_dir.len != 0) self.opts.cache_dir
                else fmt.alloc_print(self.al(), $"{self.opts.out_dir}/cache")
        );
        return self.prepare() and self.load_and_check();
    }

    // 查完没有错的程序：生成、链接；结果从 a 分配。null：要用的目标文件不在了，得从头生成
    pub fn produce(self: *Builder, a: mem.Allocator) ?Result {
        self.objs.clear();
        if (!self.plan()) return .{ .ok = false };
        live.lap(1);
        if (!self.generate()) return .{ .ok = false };
        live.lap(2);
        defer live.lap(3);
        const al = self.al();
        if (self.opts.objects_to.len != 0) return .{ .ok = copy_objects(al, self.objs.items, self.opts.objects_to) };
        if (self.opts.compile_only or self.opts.dump_ir)
            return .{ .ok = true, .remarks = sorted_remarks(a, self.remarks.list.items) };
        if (self.opts.target.is_gpu()) return self.gpu_output(a);
        if (self.opts.patch.len != 0) {
            var pr = link_patch(a, al, self.tc, self.objs.items, self.opts, self.ext());
            if (pr.ok) hot_info(a, &pr, &self.p, &self.w, self.on_reload);
            return pr;
        }
        return switch (self.link_program()) {
            .linked => self.result(a),
            .failed => .{ .ok = false },
            .stale => null,
        };
    }

    // 收尾：放 LLVM → 各自的内存 → 写时间线
    pub fn deinit(self: *Builder) void {
        if (self.llvm_lib) |*x| x.deinit();
        if (self.inputs) |*x| x.deinit();
        self.objs.deinit(self.al());
        self.mine.deinit(self.al());
        if (self.tt_ok) self.tt.deinit();
        self.p.deinit();
        if (self.tr.ext) |x| write_trace(self.al(), x, self.opts.out_dir);
        self.heard.deinit(self.a);
        self.arena.deinit();
    }

    // 先准备目标和延迟初始化的 C 头读取器。显式的 --time-trace 才在这里开始 LLVM 计时。
    fn prepare(self: *Builder) bool {
        self.fuzzing = self.opts.fuzz != null;
        if (self.fuzzing) self.opts.sanitize = 1; // libFuzzer 加 ASan（同 clang 的 -fsanitize=fuzzer,address）
        self.cpu = resolve_cpu(self.a, self.opts) ?? return false;
        if (self.opts.time_trace) self.trace_lib = emit.Llvm.open(self.a) catch |err| {
            io.eprintln($"error: --time-trace needs LLVM: {emit.failure_text(self.a, err)}");
            return false;
        };
        self.tr = .{ .ext = if (self.trace_lib) |*x| &x.ext else null };
        if (self.tr.ext) |x| _ = x.time_trace_begin(500, "basalt"); // 只记超过 0.5 ms 的段
        return true;
    }

    // 装模块、检查。装不起来（诊断打过了）给 false
    fn load_and_check(self: *Builder) bool {
        const al = self.al();
        const opts = self.opts;
        const p = &self.p;
        p.tests = opts.tests or opts.benches or self.fuzzing or opts.check_only; // 基准块、模糊测试块也是 test 块，只是不要测试运行器；check 也查 test 块
        p.test_runner = opts.tests;
        p.bench_runner = opts.benches;
        // 能自己符号化的目标（PE + PDB、ELF + DWARF、Mach-O 的 dSYM）：运行时的 panic 调用栈走 std.diag.sym（basalt 写的）
        p.hosted_runtime = !opts.check_only and !opts.target.is_bare() and !opts.target.is_gpu();
        p.symbolizer = !opts.check_only and opts.target.symbolizable();
        p.whole = !opts.check_only and !opts.target.is_gpu();
        p.hot = !opts.check_only and opts.hot;
        // Windows、Linux 的 x86_64 不链 C 库（toolchain.md 第 3 节的 ④）：入口、TLS、memcpy、数学函数、Linux 的系统调用都是 std.crt 的。
        // 消毒器、覆盖率、PGO、--profile、热重载照旧链 C 运行时；包里有 C / C++ 的、写了 "libc" / "dlopen" 的，load 读完包以后再关掉
        // 哪些目标：platform.Target.own_crt
        p.nocrt = p.hosted_runtime and opts.target.own_crt() and opts.sanitize == 0 and !opts.coverage and
            !opts.pgo_gen and !opts.profile and !opts.hot and opts.objects_to.len == 0 and opts.patch.len == 0
            and opts.library == .none; // 库：和装它的程序共用一份 C 运行时
        p.object_library = opts.objects_to.len != 0 and p.hosted_runtime and !p.tests;
        p.soft_f16 = (opts.target.soft_f16() or p.nocrt) and !opts.check_only; // 不链 C 运行时也没有 compiler-rt 的半精度转换
        p.soft_f128 = (opts.target.soft_f128() or p.nocrt) and !opts.check_only; // 不链 C 运行时也没有 compiler-rt 的 f128 运算
        p.bare_runtime = opts.target.bare_runtime(); // 裸机：std 的嵌入式包代替 C 运行时（syntax.md 第 19.3 节）
        p.target = opts.target; // 按它挑 名字.标签.bsl 的变体
        p.c_headers = self.reader.headers();
        p.fetcher = packages.fetcher();
        p.editable = self.live;
        // basalt test / bench 给的是一个文件：只要它自己的测试块，包里别的文件用到才读（自己定的，2026-12-23：
        // 改完一处只跑相关的那几条，也不用把整个包都编一遍；给文件夹、不给路径照旧是整个包）
        p.entry_only = (opts.tests or opts.benches) and !load.is_dir(self.input);
        self.tr.begin(al, "load", self.input);
        const loaded = p.load(self.input);
        self.tr.end();
        if (!loaded) {
            self.print_load();
            if (p.failure.len != 0) io.eprintln($"error: can't load {self.input}: {p.failure}"); // 没有说法的：诊断已经打过了
            if (opts.on_checked) |h| h.f(h.ctx, p, null);
            return false;
        }
        self.tt = types.TypeTable.init(al);
        self.tt_ok = true;
        // 测试构建只要根包的 test 块（依赖包的是 lazy 的单元：std 和别的包自己的测试不跑、不查）
        if (p.tests) for u in p.units.items { self.mine.push(al, !u.lazy); }
        self.w = World{
            .a = al,
            .prog = p,
            .types = &self.tt,
            .opts = .{
                .tests = p.tests,
                .release = opts.release,
                .test_modules = self.mine.items,
                .sanitize = opts.sanitize,
                .profile = opts.profile,
                .hot = opts.hot,
                .counters = opts.coverage or opts.pgo_gen,
                .ct_profile = opts.comptime_profile,
                .nocrt = p.nocrt,
                .target = opts.target,
                .cpu = self.cpu, .unused_generics = opts.check_only
            }
        };
        // #gpu_module：只检查时不编计算核；GPU 的模块里不再套 GPU 的模块
        if (!opts.target.is_gpu()) self.w.opts.gpu_build = .{ .ctx = self, .f = gpu_module_hook };
        const w = &self.w;
        w.setup();
        self.tr.begin(al, "check", "");
        check_world(w);
        self.tr.end();
        w.settle_diags();
        if (opts.comptime_profile) print_comptime_profile(al, p, w);
        if (opts.on_checked) |h| h.f(h.ctx, p, w);
        return true;
    }

    // 这一条要不要打：这次运行里打过同一条就不打
    fn news(self: *Builder, file: []const u8, at: u32, code: []const u8, message: []const u8) bool {
        const heard = self.opts.heard ?? return true;
        // 同一个文件，直接给的那次是相对的写法，从同一个文件夹带进来的那次是全路径
        const full = paths.absolute(self.a, file) catch return true;
        defer mem.free(self.a, full);
        return heard.first(self.a, full, at, code, message);
    }

    // 攒着一次打出去；这次运行里打过的同一条不打
    fn tell(self: *Builder, all: []const Told) void {
        const al = self.al();
        var out: RawList(u8) = .{};
        for *x in all {
            if (x.file.len == 0 or self.news(x.file, x.at, x.code, x.message)) out.append_slice(al, x.text);
        }
        if (out.items.len != 0) io.eprint(out.items);
    }

    fn print_load(self: *Builder) void {
        if (self.opts.quiet) return;
        for d in self.p.diags.items {
            if (self.news(d.file, d.begin, d.code, d.message)) print_load_diag(self.al(), d, self.opts.json_diags);
        }
    }

    // 编、跑一个程序时，和它在一个文件夹里、可是它没用到的那些文件（一个文件夹里放着几个小程序）：它们的警告不打，
    // 错照报。check、test 给的是文件夹时看的是整个，不算
    fn strangers(self: *Builder) []const bool {
        const al = self.al();
        const units = self.p.units.items;
        const out = mem.alloc(al, bool, units.len);
        for *x in out { x.* = false; }
        const one = !load.is_dir(self.input); // basalt check 一个文件：同样只说它和它用到的
        if (units.len == 0 or (if (self.opts.check_only) !one else self.p.tests)) return out;
        const reached = mem.alloc(al, bool, units.len);
        for *x in reached { x.* = false; }
        reached[0] = true;
        var next = List(u32).init(al);
        next.push(0);
        while (next.pop()) |k| {
            const u = &units[k];
            const go: Fn(u32) void = |to| => {
                if (to as usize >= units.len or reached[to]) return;
                reached[to] = true;
                next.push(to);
            };
            for i in u.imports.items { go(i.target.unit); }
            for i in u.index_chain.items { go(i); }
            for i in u.siblings.items { if (units[i].called) go(i); }
        }
        for *x, u, i in out, units, [0..) { x.* = !reached[i] and u.package == units[0].package; }
        return out;
    }

    // 打诊断；有错、没有入口的给 false
    pub fn report(self: *Builder) bool {
        const al = self.al();
        const opts = self.opts;
        const p = &self.p;
        const w = &self.w;
        self.print_load();
        var lines = Lines.init(al, p);
        var errors: u32 = p.diags.items.len as u32; // 装模块时报的（import 找不到、语法错）都是错误
        var warnings: u32 = 0;
        var told: RawList(Told) = .{};
        const strange = self.strangers();
        for d in w.diags.items {
            if (d.severity == .hint and !opts.hints) continue;
            if (d.severity != .error_ and d.span.unit < strange.len and strange[d.span.unit]) continue;
            if (d.severity == .error_) errors += 1;
            if (d.severity == .warning) warnings += 1;
            self.said += 1;
            if (!opts.quiet and opts.json_diags) told.push(al, .{
                .file = p.units.items[d.span.unit].path, .at = d.span.begin, .code = d.code, .message = d.message,
                .text = fmt.alloc_print(al, $"{json_diag(al, &lines, &d)}\n")
            });
        }
        if (!opts.quiet and !opts.json_diags) for x in w.said_once(al) {
            const d = x.diag;
            if (d.severity == .hint and !opts.hints) continue;
            if (d.severity != .error_ and d.span.unit < strange.len and strange[d.span.unit]) continue;
            var out: RawList(u8) = .{};
            write_diag(&out, al, &lines, d.severity, d.code, d.span, d.message);
            for n in d.notes.items { write_diag(&out, al, &lines, .note, "", n.span, n.message); }
            if (x.more.items.len != 0) {
                const at = mem.alloc(al, usize, x.more.items.len);
                for *l, y in at, x.more.items { l.* = lines.get(y.unit).line_of(y.begin); }
                out.print(al, $"  {Said.also(al, at)}\n");
            }
            told.push(al, .{
                .file = if (d.span.unit < p.units.items.len) p.units.items[d.span.unit].path else "",
                .at = d.span.begin,
                .code = d.code, .message = d.message, .text = out.items
            });
        }
        self.told = told.items;
        self.tell(told.items);
        if (errors != 0) return false;
        if (opts.deny_warnings and warnings != 0) {
            io.eprintln($"error: {warnings} warning{if (warnings == 1) "" else "s"}, and --deny-warnings turns them into errors");
            return false;
        }
        if (opts.check_only) return true;
        if (opts.target.is_gpu()) { // GPU 的模块：入口是 @kernel，没有 main（syntax.md 第 19.2 节）
            var kernels: usize = 0;
            for f in w.functions.items {
                if (f.kernel != null or f.stage != 0) kernels += 1;
            }
            if (w.main != null) {
                io.eprintln($"error: {self.input}: a GPU module's entry points are '@kernel' functions, not main");
                return false;
            }
            if (kernels == 0) {
                io.eprintln($"error: {self.input} has no '@kernel' function (a GPU module's entry point)");
                return false;
            }
        } else if (!p.tests and w.main == null and opts.objects_to.len == 0) { // --objects 的入口可以由最终链接方提供
            const page = opts.target.is_bare() and opts.target.is_wasm(); // 网页里的模块：有 export fn 给网页调就行，不用 main
            var given = false;
            for f in w.functions.items { given = given or f.is_export and cheader.own(w, f.unit); }
            if ((page or opts.library != .none) and given) return true;
            if (opts.library != .none) {
                io.eprintln($"error: {self.input} has nothing for C to call: a library needs an 'export fn'");
                return false;
            }
            const more = if (page) ", and no 'export fn' for the page to call"
                else if (given) "; to build a library out of its 'export fn's, add --shared or --static" else "";
            io.eprintln($"error: {self.input} has no 'pub fn main() void'{more}");
            return false;
        }
        return true;
    }

    // 网页里的模块：旁边放一份载它的 .js（std/wasm/page.js，里面的文件名换好；用法在它开头）。写不了就算了：自己也能载
    fn page_loader(self: *Builder, exe: []const u8) void {
        const al = self.al();
        const fs = io.blocking();
        const text = io.read_file(fs, al, io.path.join(al, self.p.std_root, "wasm/page.js")) catch return;
        const name = io.path.file_name(exe);
        const js = io.path.sibling(al, exe, fmt.alloc_print(al, $"{io.path.stem(exe)}.js"));
        io.write_file(fs, js, text.replace(al, "NAME.wasm", name)) catch {};
    }

    // 定输出：模糊测试的块、热重载的入口、目标文件的目录和缓存、插桩（覆盖率、PGO）、优化备注；要链接的构建在另一个线程上编运行时
    fn plan(self: *Builder) bool {
        const al = self.al();
        const opts = self.opts;
        const p = &self.p;
        const w = &self.w;
        self.fuzz_target = if (opts.fuzz) |part| (fuzz.pick(al, w, part, self.input) ?? return false) else null;
        // 热重载：入口模块的 on_reload 由运行时的热重载线程按名字找、调：没人调也要外部可见
        if (opts.hot) for f in w.functions.items {
            if (f.unit == 0 and f.display == "on_reload" and f.body != null) {
                if (f.ty == null
                        or f.ty.data.function.params.len != 0
                        or f.ty.data.function.ret.data != .void_
                        or f.variadic
                        or f.naked
                        or f.comptime_only) {
                    io.eprintln("error: --hot requires 'fn on_reload() void'");
                    return false;
                }
                f.used_outside = true;
                self.on_reload = f.symbol;
            }
        };
        // LLVM 的 release 档交给 lld 做 ThinLTO：每个模块只跑 pre-link 的一半、出带摘要的 bitcode，内联和后半的优化在链接时跨模块做；
        // 插桩的（消毒器）要的是每个模块优化完的样子，照旧一个模块一个目标文件
        self.thin = opts.release
            and opts.library != .archive // 静态库里要的是真的目标文件：别人的链接器读不了我们的位码
            and !opts.target.is_wasm()
            and opts.sanitize == 0
            and !opts.coverage
            and !opts.hot
            and !opts.remarks
            and !opts.o2_again
            and !opts.dump_ir
            and !opts.target.is_gpu();
        // 插桩的（消毒器、覆盖率）和不插桩的分开放
        const library_kind = switch (opts.library) { .none => "", .shared => "_shared", .archive => "_static" };
        const hot_kind = if (!opts.hot) "" else if (opts.patch.len != 0) "_patch" else "_hot";
        // 交叉编译的（目标不是宿主）目录名前面加目标的短名字：aarch64-linux-debug
        // 选了 --cpu 的再加上档的名字：x86-64-v4-release
        const plat_t = if (opts.target.eql(platform.host)) "" else fmt.alloc_print(al, $"{opts.target.name()}-");
        self.plat = if (opts.cpu.len == 0) plat_t else fmt.alloc_print(al, $"{plat_t}{self.cpu.name}-");
        self.kind = fmt.alloc_print(
            al,
            $"{self.plat}{if (opts.release) "release" else "debug"}{if (opts.release and opts.checks) "_checks" else ""}{san_suffix(opts.sanitize)}{if (opts.coverage) "_cov" else ""}{if (opts.pgo_gen) "_pgo" else ""}{if (opts.profile) "_prof" else ""}{library_kind}{hot_kind}"
        );
        self.suffix = if (opts.benches) "_bench" else if (opts.tests) "_test" else if (self.fuzzing) "_fuzz" else "";
        // --coverage：插计数的是用户自己的包里的模块（不是 std、下载的包、C 头文件翻成的）；计数写进 <out>/coverage/<名字>.profraw
        if (opts.coverage) self.cov = coverage_setup(al, p, opts.out_dir, self.suffix);
        self.obj_dir = fmt.alloc_print(al, $"{opts.out_dir}/obj/{self.kind}{self.suffix}");
        io.blocking().make_path(self.obj_dir) catch {};
        self.cache_root = if (opts.cache_dir.len != 0) opts.cache_dir else fmt.alloc_print(al, $"{opts.out_dir}/cache");
        // PGO：插桩的 profraw 写在 <out>/pgo；--pgo-use 先合并成一份 .profdata，它的内容进缓存的 salt（整个程序复用的那条快路也看它；
        // 每个模块的键按用过数据的 IR 算，本来就跟着变）
        self.pgo = Pgo{
            .raw = if (opts.pgo_gen) c.dupe_z(
                al,
                cov_path(
                    al, fmt.alloc_print(al, $"{opts.out_dir}/pgo/{p.units.items[0].prefix}{self.suffix}-%p.profraw")
                )
            ).ptr
                else "",
            .data = if (opts.pgo_use.len != 0) (pgo_profile(self.a, al, opts.pgo_use) ?? return false) else "",
        };
        const pgo_salt = if (c.span(self.pgo.data).len == 0) ""
            else fmt.alloc_print(
                al, $"/pgo:{hash.rapidhash(io.read_file(io.blocking(), al, c.span(self.pgo.data)) catch "", 0)}"
            );
        self.cache = Cache{
            .dir = fmt.alloc_print(al, $"{self.cache_root}/obj"),
            .salt = fmt.alloc_print(
                al,
                $"{self.kind}{self.suffix}{if (self.thin) "/thin" else ""}/{c.span(opts.target.triple())}/{compiler_stamp(al)}/{toolchain_stamp(al)}{pgo_salt}"
            )
        };
        io.blocking().make_path(self.cache.dir) catch {};
        // 优化备注：只留用户自己的包里的（不是 std、下载的包、C 头文件翻成的）
        self.remarks = RemarkList{ .a = al };
        if (opts.remarks) {
            for u in p.units.items {
                if (!p.packages.items[u.package].external and !u.is_c) _ = self.remarks.keep.put(al, u.key);
            }
        }
        if (opts.compile_only or opts.dump_ir or opts.objects_to.len != 0 or opts.target.is_gpu()) return true;
        self.tc = link_toolchain(al, opts) ?? return false;
        if (self.tc.root.len != 0) load.watch(self.tc.root); // 链接时找库、C 的源文件读过的系统头文件都在里面
        return true;
    }

    // 生成目标文件：整个程序没变（每个模块的文字、包的设置、编译器、选项都和上次一样）时直接用上次的，不生成 IR、不载 LLVM
    // （2026-12-13 量过：selfhost 热的构建里，只为算缓存的键生成 IR 就要 0.7 s）；要这次生成的过程的（备注、钩子、转储、覆盖率……）不走这条。
    // 不然载 LLVM、每个模块一个 LLVM 模块、一个目标文件（几个线程同时）
    fn generate(self: *Builder) bool {
        const al = self.al();
        const opts = self.opts;
        self.plain = !opts.emit_llvm
            and opts.on_module == null
            and !opts.remarks
            and !opts.o2_again
            and !opts.dump_ir
            and !opts.coverage and
            opts.patch.len == 0
            and opts.objects_to.len == 0
            and !(opts.release and self.w.vectorize_required.items.len != 0);
        // 一个程序一份：同一个包里轮着编几个、同时热重载几个，不互相盖（2027-01-02）
        const input = io.path.absolute(al, self.input) catch self.input;
        self.own_dir = fmt.alloc_print(
            al, $"{self.obj_dir}/{io.path.stem(self.input)}-{#trunc(u32, hash.rapidhash(input, 0)):08x}"
        );
        io.blocking().make_path(self.own_dir) catch {};
        self.fp_path = fmt.alloc_print(al, $"{self.own_dir}/objects.fp");
        // 同一热会话的选项固定。启动版和补丁共用输入指纹，磁盘上的目标缓存仍按构建档隔离。
        const salt: []const u8 = if (opts.hot and opts.on_module != null) c.span(opts.target.triple())
            else self.cache.salt;
        self.fp = program_fingerprint(
            al, &self.p, &self.w, salt, self.cpu.name, opts.fuzz ?? "", &self.texts, &self.embedded
        );
        if (opts.on_module) |hook| {
            if (hook.before_emit) |inspect| {
                const reusable = !opts.emit_llvm
                    and !opts.coverage
                    and !opts.remarks
                    and !opts.pgo_gen
                    and opts.pgo_use.len == 0;
                if (!inspect(hook.ctx, &self.w, if (reusable) self.fp else "")) return opts.patch.len != 0;
            }
        }
        if (self.live) live.stale_units(self);
        self.reused = self.plain and self.made.len == 0 and reuse_objects(al, self.fp_path, self.fp, &self.objs);
        if (self.reused) {
            if (self.live and self.objs.items.len == self.p.units.items.len)
                live.remember(self, as_optional(al, self.objs.items));
            return true;
        }
        var work = Work{
            .a = self.a,
            .w = &self.w,
            .opts,
            .cpu = self.cpu,
            .thin = self.thin,
            .fuzz_target = self.fuzz_target,
            .cov = &self.cov,
            .pgo = self.pgo,
            .obj_dir = self.obj_dir,
            .own_dir = self.own_dir,
            .cache = self.cache,
            .made = self.made,
            .remarks = if (opts.remarks) &self.remarks else null,
            .remarks_only = opts.remarks and opts.compile_only and !opts.emit_llvm, // 语言服务收备注：目标文件没人要
            .tr = self.tr
        };
        if (!compile_all(&work, &self.objs, al, self)) return false;
        prune_cache(al, self.cache.dir);
        prune_cache(al, self.reader.cache_dir);
        if (opts.release and self.w.vectorize_required.items.len != 0 and !vector_check(&work, al)) return false;
        if (self.plain) save_objects(al, self.fp_path, self.fp, self.objs.items);
        return true;
    }

    // 有要生成的模块才载：llvm-c 和中间层，目标在不在先报清楚（生成的工作线程各自建自己的 TargetMachine）
    pub fn load_llvm(self: *Builder) ?*const emit.Llvm {
        if (self.llvm_lib) |*l| return l;
        self.llvm_lib = emit.Llvm.open(self.a) catch |err| {
            io.eprintln($"error: can't load LLVM: {emit.failure_text(self.a, err)}");
            return null;
        };
        const api = &self.llvm_lib.api;
        const probe = target.machine(api, self.opts.target, self.cpu.name.ptr, self.opts.release) catch {
            io.eprintln($"error: no {self.opts.target.name()} target (CPU '{self.cpu.name}') in LLVM");
            return null;
        };
        api.dispose_target_machine(probe);
        return &self.llvm_lib.!;
    }

    // GPU：各模块的 bitcode 链成一个、出 .spv（gpu_link）；没有运行时、C、链接器
    // WebGPU 的 WGSL：从 HIR 出文本、写成 .wgsl（用到的 WGSL 写不出的东西报错、不出文件）
    fn wgsl_output(self: *Builder) Result {
        const al = self.al();
        const opts = self.opts;
        const out_dir = if (is_absolute(opts.out_dir)) opts.out_dir
            else fmt.alloc_print(al, $"{(process.cwd(al) catch ".")}/{opts.out_dir}");
        const path = if (opts.output.len != 0) opts.output
            else fmt.alloc_print(
                al,
                $"{out_dir}/bin/wgsl-webgpu-{if (opts.release) "release" else "debug"}/{self.p.units.items[0].prefix}{opts.target.exe_suffix()}"
            );
        io.blocking().make_path(io.path.parent(path)) catch {};
        const r = wgsl.emit(al, &self.w);
        if (r.errors.len != 0) {
            for e in r.errors { io.eprintln($"error: {self.input}: {e}"); }
            return .{ .ok = false };
        }
        io.write_atomic(io.blocking(), al, path, r.text) catch {
            io.eprintln($"error: can't write {path}");
            return .{ .ok = false };
        };
        return .{ .ok = true, .exe = mem.dupe(self.a, u8, path) };
    }

    fn gpu_output(self: *Builder, a: mem.Allocator) Result {
        const al = self.al();
        const opts = self.opts;
        const out_dir = if (is_absolute(opts.out_dir)) opts.out_dir
            else fmt.alloc_print(al, $"{(process.cwd(al) catch ".")}/{opts.out_dir}");
        const spv = if (opts.output.len != 0) opts.output
            else fmt.alloc_print(
                al, $"{out_dir}/bin/{self.kind}/{self.program_name()}{self.suffix}{opts.target.exe_suffix()}"
            ); // .spv、.hsaco
        if (self.llvm_lib == null) { // 目标文件是上次的（没载 LLVM）
            self.llvm_lib = emit.Llvm.open(self.a) catch |err| {
                io.eprintln($"error: can't load LLVM: {emit.failure_text(self.a, err)}");
                return .{ .ok = false };
            };
        }
        if (!gpu_link(self.a, al, &self.llvm_lib.!, opts, self.objs.items, spv)) return .{ .ok = false };
        return .{ .ok = true, .exe = mem.dupe(a, u8, spv) };
    }

    // 编出来的程序叫什么：入口模块的全名（包里的是 包名.路径，散文件是文件名）；包的根上的 main.bsl 就叫包名——
    // 用法里写着的是它（stockroom <file>，不是 stockroom.main <file>；cargo、go、zig 也这么叫。2026-12-29，自己定的）
    fn program_name(self: *const Builder) []const u8 {
        const u = &self.p.units.items[0];
        const pk = &self.p.packages.items[u.package];
        const root = pk.prefix.len != 0 and u.prefix.strip_prefix(pk.prefix) == ".main";
        return if (root and !pk.implicit and self.suffix.len == 0) pk.name else u.prefix;
    }

    const Linked = enum { linked, failed, stale }; // stale：上次的目标文件被缓存清理删掉了，要从头再来

    // 包里的 C / C++、链接；Windows 的 ASan 的 DLL 拷到程序旁边（运行时都在 std 里，没有要编的 C）
    fn link_program(self: *Builder) Linked {
        const al = self.al();
        const opts = self.opts;
        self.tr.begin(al, "C sources", "");
        const name = self.program_name();
        // 绝对路径：起它的时候不按 PATH 找、也不看当前目录怎么写
        const out = if (is_absolute(opts.out_dir)) opts.out_dir
            else fmt.alloc_print(al, $"{(process.cwd(al) catch ".")}/{opts.out_dir}");
        var link_args: RawList([]const u8) = .{};
        defer link_args.deinit(al);
        if (!c_side(al, self.tc, &self.p, &self.w, opts, out, self.obj_dir, self.cache_root, &self.objs, &link_args))
            return .failed;
        self.tr.end();
        if (opts.target.is_bare() and opts.target.arch == .thumbv6m and self.p.interrupts.items.len > 32) { // ARMv6-M 的 NVIC 至多 32 个外设中断
            io.eprintln($"error: package.jsonc's \"interrupts\" has {self.p.interrupts.items.len} entries; {opts.target.name()} (ARMv6-M) has at most 32");
            return .failed;
        }
        if (opts.target.is_cortex_m()) { // Cortex-M：按 package.jsonc 的 "memory" 生成链接脚本（syntax.md 第 19.3 节）
            if (self.p.memory.items.len == 0) {
                io.eprintln($"error: {opts.target.name()} is a bare-metal target: write where FLASH and RAM are in package.jsonc's \"memory\" (docs/syntax.md 19.3)");
                return .failed;
            }
            // 名字里带内容的哈希：同一个缓存里一起编的，内存排法一样的共用一份、不一样的各是各的
            const text = bare.linker_script(al, opts.target, self.p.memory.items, self.p.interrupts.items);
            const script = fmt.alloc_print(al, $"{self.obj_dir}/link-{hash.rapidhash(text, 0):x}.ld");
            if (!io.exists(io.blocking(), script)) io.write_atomic(io.blocking(), al, script, text) catch {
                io.eprintln($"error: can't write {script}");
                return .failed;
            };
            bare.link_flags(al, script, self.cpu.flag, &link_args);
        }
        if (san_flag(opts.sanitize)) |f| link_args.push(al, f); // clang 驱动链上消毒器的运行时
        if (opts.profile
                and !profiler_objects(al, self.tc, opts.target, self.cpu, self.tracy_dir(), &self.objs, &link_args))
            return .failed; // Tracy 的客户端
        if (self.fuzzing) fuzz.link_args(al, self.tc, &link_args); // ……和 libFuzzer（它带 main）
        if (opts.coverage) link_args.push(al, "-fprofile-instr-generate"); // ……和覆盖率的 profile 运行时
        if (opts.pgo_gen) link_args.push(al, "-fprofile-generate"); // PGO 的计数也是 profile 运行时写
        const file = if (opts.library != .none) opts.target.library_name(
            al, fmt.alloc_print(al, $"{name}{opts.name_tag}"), opts.library == .shared
        )
            else fmt.alloc_print(al, $"{name}{self.suffix}{opts.name_tag}{opts.target.exe_suffix()}");
        const exe_path = if (opts.output.len != 0) opts.output
            else fmt.alloc_print(al, $"{out}/bin/{self.kind}/{file}");
        if (opts.library != .none) {
            io.blocking().make_path(io.path.parent(exe_path)) catch {};
            if (!self.write_header(exe_path)) return .failed;
            if (opts.library == .archive) return self.archive(exe_path);
            library_flags(al, opts.target, exe_path, &link_args);
        }
        if (opts.hot) { // 热重载：符号都导出（补丁按名字链到这里、热重载的线程按名字找入口）；Windows 另出导入库给补丁链
            if (opts.target.is_windows()) {
                link_args.append_slice(al, &.{
                    "-Wl,--export-all-symbols", fmt.alloc_print(al, $"-Wl,--out-implib={exe_path}.a")
                });
            } else {
                link_args.push(al, "-rdynamic");
            }
        }
        // lld 认出 bitcode 自己做 ThinLTO；没改的模块不重新优化、生成，lld 自己清理（Mach-O 的 ld64.lld 照 ld64 的写法）
        // 按工具链分目录：lld 的缓存键只认 LLVM 的版本号，换了同版本的另一份工具链（自己编的包换掉 llvm-mingw）分不出来
        const lto_dir = fmt.alloc_print(al, $"{self.cache_root}/lto/{hash.rapidhash(toolchain_stamp(al), 0):x}");
        // -dead_strip：ThinLTO 以后一个函数也不剩的模块留着空的代码段，ld64.lld 给它的 ltmp0 登记一条“没有展开信息”，地址和后一个函数
        // 相同，排在后面时把那个函数的盖掉、调用栈断在那里（用例 run/stack_capture、run/release_trace；2026-12-22 用 llvm-objdump 看出来的）
        if (self.thin and opts.target.os == .macos) { // LTO 出的目标文件要留在盘上：调试信息在它们里面，dsymutil 按可执行文件记的路径去收；不给目录时 lld 只放在内存里
            const objs_dir = fmt.alloc_print(al, $"{self.cache_root}/lto-objects/{hash.rapidhash(exe_path, 0):x}");
            link_args.append_slice(al, &.{
                fmt.alloc_print(al, $"-Wl,-cache_path_lto,{lto_dir}"),
                fmt.alloc_print(al, $"-Wl,-object_path_lto,{objs_dir}"),
                "-Wl,-dead_strip"
            });
        } else if (self.thin) {
            link_args.push(al, fmt.alloc_print(al, $"-Wl,--thinlto-cache-dir={lto_dir}"));
            // 没人引用的函数不要：C 的数学函数、memcpy 这些名字后端随时可能生成调用，LTO 不敢删，要等链接器看过机器码才知道
            // （2026-12-26：打印一句话的程序 160 → 81 KB，编译器自己 8.55 → 8.10 MB）。热重载的符号都导出，丢不掉也不能丢
            if (!opts.hot) link_args.push(al, "-Wl,--gc-sections");
        }
        const exe = exe_path;
        io.blocking().make_path(io.path.parent(exe)) catch {};
        if (opts.preload.len != 0) {
            const cut = opts.preload.last_index_of(":") ?? 0; // 路径里可能有盘符：按最后一个 : 分
            if (cut <= 1 or cut + 1 >= opts.preload.len) {
                io.eprintln($"error: --preload wants <library>:<symbol>, got {opts.preload}");
                return .failed;
            }
            const sym = opts.preload[cut + 1 ..];
            // lld 按库的成员被拉进来的先后排导入表，--undefined 是读完文件才处理的：最前面放一个引用这个符号的小目标文件、紧跟着库，
            // 处理到库时就把它拉进来（别的库都在目标文件后面）
            const stub = preload_stub(al, self.tc, opts.target, self.cpu, self.cache_root, sym) ?? return .failed;
            self.objs.insert(al, 0, opts.preload[0..cut]);
            self.objs.insert(al, 0, stub);
            link_args.push(al, fmt.alloc_print(al, $"-Wl,--undefined={sym}"));
        }
        const how = pick_linker(al, self.tc, opts, self.p.nocrt, link_args.items);
        var stamp_args: RawList([]const u8) = .{};
        defer stamp_args.deinit(al);
        stamp_args.append_slice(al, link_args.items);
        if (how.own()) stamp_args.push(al, "<basalt-link>"); // 换了链接器要重链
        // 给人双击打开的程序（package.jsonc 的 "app"）：只有优化过的那份——平时编的要看它打印什么
        const look = if (opts.target.is_windows()
            and opts.release
            and opts.library == .none
            and !opts.hot
            and !self.p.tests) self.p.app
            else load.App{};
        const icon = if (look.icon.len == 0) "" else io.read_file(io.blocking(), al, look.icon) catch {
            io.eprintln($"error: can't read {look.icon}");
            return .failed;
        };
        if (look.window or icon.len != 0)
            stamp_args.push(al, fmt.alloc_print(al, $"<app {look.window} {hash.rapidhash(icon, 0):x}>"));
        const stamp = link_stamp(
            al, self.tc, opts.target, &.{ self.cache.dir, c_cache_dir(al, self.cache_root) }, self.objs.items,
            stamp_args.items, exe
        );
        const note = link_note(al, self.cache_root, exe, "link");
        var linked = same_link(al, note, exe, stamp);
        if (!linked and (self.reused or self.live)) {
            for o in self.objs.items {
                if (how.own() and self.inputs != null and self.inputs.holds(o)) continue; // 链接器手里有
                if (io.exists(io.blocking(), o)) continue;
                io.blocking().delete(self.fp_path) catch {}; // 不再用上次的清单
                return .stale;
            }
        }
        if (!linked) {
            self.tr.begin(al, "link", "");
            // 不链 C 运行时：只链系统的导入库（std 用到的那些；link 的 Windows 分支另加同步、套接字、证书的）
            // 后端才生成的引用（main 开头的 __main、TLS 访问的 _tls_index、循环换成的 strlen）IR 里看不见：ThinLTO 会当没人用的删掉，
            // 明说留着（TLS 目录在 bs_tls_directory 的汇编里）
            // 程序自己调的 C 库函数（extern fn strcmp 这些、f80 的数学函数）最后按需从 UCRT 的导入库、mingw 的 libmingwex 找：
            // 不调的程序不导入它们（std 不调）
            if (self.p.nocrt and opts.target.is_windows())
                link_args.append_slice(al, &.{
                    "-nostdlib", "-lkernel32", "-lntdll", "-ladvapi32", "-luser32", "-lucrt", "-lmingwex",
                    "-Wl,--undefined=__main", "-Wl,--undefined=bs_tls_directory", "-Wl,--undefined=strlen",
                    "-Wl,--undefined=wcslen"
                });
            // Linux：静态链接，入口是 std/crt/start/start.linux.bsl 的 _start，C 库的那几样是 std/crt/linux/ 给的
            if (self.p.nocrt and !opts.target.is_windows())
                link_args.append_slice(al, &.{ "-static", "-nostdlib", "-no-pie", "-Wl,--eh-frame-hdr" }); // 栈回溯按 .eh_frame_hdr 找 .eh_frame（-static 时 clang 不加）
            if (self.live and self.inputs == null) self.inputs = .{ .a = self.a, .settled = self.cache.dir };
            if (how.own()) make_way(al, exe); // 正被跑着的（Windows 上写不进去）先改名让开；交给 lld 的在 link 里
            var scratch = mem.Arena.init(self.a); // 自己的链接器一次要几十到上百 MB：不从 al 分（常驻时它一直不放）
            defer scratch.deinit();
            linked = switch (own_link(
                scratch.allocator(), self.tc, how, self.objs.items, exe, if (self.inputs) |*x| x else null
            )) {
                .linked => true,
                .failed => false,
                .fallback => if (how == .wasm) link_wasm(
                    al, self.tc, opts.target, self.objs.items, exe, self.obj_dir, self.cache_root, self.p.nocrt,
                    self.w.main != null or self.p.tests
                )
                    else link(
                        al, self.tc, opts.target, self.objs.items, link_args.items, exe, self.cache_root, self.ext(),
                        self.p.nocrt
                    ),
            };
            self.tr.end();
            if (linked and (look.window or icon.len != 0)) linked = dress_program(al, exe, look.window, icon);
            if (linked) remember_link(al, note, exe, stamp);
        }
        if (!linked) return .failed;
        if (opts.target.is_wasm() and opts.target.is_bare() and !self.p.tests) {
            if (opts.release) split_debug(al, exe);
            self.page_loader(exe);
        }
        if (opts.target.is_windows() and opts.sanitize == 1) {
            // Windows 的 ASan 是动态库（它又用 llvm-mingw 的 libc++ / libunwind）：拷到 exe 旁边（只装了我们的工具链也能跑）
            for dll in ([_][]const u8{ "libclang_rt.asan_dynamic-x86_64.dll", "libc++.dll", "libunwind.dll" }) {
                const to = io.path.sibling(al, exe, dll);
                if (cache_entry_ok(to)) continue; // 拷过了（断电留下的全 0 的重拷）
                const bytes = io.read_file(io.blocking(), al, io.path.sibling(al, self.tc.clang, dll)) catch {
                    io.eprintln($"error: can't read {dll} from the toolchain");
                    return .failed;
                };
                io.write_file(io.blocking(), to, bytes) catch {
                    io.eprintln($"error: can't copy {dll} next to the program");
                    return .failed;
                };
            }
        }
        self.exe = exe;
        return .linked;
    }

    // 链好的再添上窗口程序的记号、图标
    fn dress_program(al: mem.Allocator, exe: []const u8, window: bool, icon: []const u8) bool {
        const path = if (exe.ends_with(".exe")) exe else fmt.alloc_print(al, $"{exe}.exe"); // 同链接：-o 没带后缀的补上
        const was = io.read_file(io.blocking(), al, path) catch {
            io.eprintln($"error: can't read {path}");
            return false;
        };
        const out = dress.dress(al, was, .{ .window, .icon }) catch |e| {
            const why = switch (e) { error.not_an_icon => "the \"icon\" isn't a .ico file", else => #error_name(e) };
            io.eprintln($"error: can't put the icon in {path}: {why}");
            return false;
        };
        io.write_file(io.blocking(), path, out) catch { io.eprintln($"error: can't write {path}"); return false; };
        return true;
    }

    // 库旁边的头文件：shapes.dll、libshapes.a 旁边是 shapes.h
    fn write_header(self: *Builder, lib: []const u8) bool {
        const al = self.al();
        const stem = library_stem(lib);
        const path = io.path.sibling(al, lib, fmt.alloc_print(al, $"{stem}.h")); // -o x.dll 没写文件夹：就在当前文件夹
        const text = cheader.c_header(al, &self.w, .library, stem, io.path.file_name(self.input));
        if (io.read_file(io.blocking(), al, path)) |old| { if (old == text) return true; } else |_| {} // 没变的不动它的时间：用它的 C 不用重编
        io.write_file(io.blocking(), path, text) catch {
            io.eprintln($"error: can't write {path}");
            return false;
        };
        return true;
    }

    // 静态库：目标文件收成一个归档（工具链的 llvm-ar）
    fn archive(self: *Builder, path: []const u8) Linked {
        const al = self.al();
        io.blocking().delete(path) catch {}; // ar 是往里加：旧的成员不能留着
        var argv = List([]const u8).init(al);
        defer argv.deinit();
        const list = link_note(al, self.cache_root, path, "rsp"); // 几百个目标文件的路径，命令行放不下
        var names = List(u8).init(al);
        defer names.deinit();
        for o in self.objs.items { names.append_slice(fmt.alloc_print(al, $"\"{o.replace(al, "\\", "/")}\"\n")); }
        io.write_file(io.blocking(), list, names.items) catch return .failed;
        const kind = if (self.opts.target.os == .macos) "darwin" else "gnu";
        argv.append_slice(&.{
            io.path.sibling(al, self.tc.clang, fmt.alloc_print(al, $"llvm-ar{io.path.exe_suffix}")),
            fmt.alloc_print(al, $"--format={kind}"), "rcs", path, fmt.alloc_print(al, $"@{list}")
        });
        if (!run_tool(al, argv.items, "making the library")) return .failed;
        self.exe = path;
        return .linked;
    }

    // 链好的程序和要交回去的（模糊测试的块、热重载、覆盖率），从 a 分配
    fn result(self: *Builder, a: mem.Allocator) Result {
        var r = Result{
            .ok = true,
            .exe = mem.dupe(a, u8, self.exe),
            .remarks = sorted_remarks(a, self.remarks.list.items)
        };
        if (self.fuzz_target) |f| {
            const t = f.test_decl.!;
            r.fuzz_name = mem.dupe(a, u8, t.name);
            r.fuzz_corpus = mem.dupe(a, u8, self.p.corpus_dir(self.al(), f.unit, t.name));
        }
        if (self.opts.hot) hot_info(a, &r, &self.p, &self.w, self.on_reload);
        if (self.opts.coverage) {
            r.profraw = mem.dupe(a, u8, c.span(self.cov.profraw));
            var files = List([]const u8).init(a);
            for on, u in self.cov.units, [0..) {
                if (on) files.push(mem.dupe(a, u8, c.span(self.cov.files[u])));
            }
            r.cov_files = files.to_owned_slice();
        }
        return r;
    }
};

fn as_optional(al: mem.Allocator, xs: []const []const u8) []const ?[]const u8 {
    const out = mem.alloc(al, ?[]const u8, xs.len);
    for *o, x in out, xs { o.* = x; }
    return out;
}

pub fn free_result(a: mem.Allocator, r: Result) void {
    mem.free(a, r.exe);
    mem.free(a, r.fuzz_name);
    mem.free(a, r.fuzz_corpus);
    mem.free(a, r.profraw);
    for f in r.cov_files { mem.free(a, f); }
    mem.free(a, r.cov_files);
    mem.free(a, r.on_reload);
    mem.free(a, r.error_names);
    for f in r.watched { mem.free(a, f); }
    mem.free(a, r.watched);
    for f in r.c_sources { mem.free(a, f); }
    mem.free(a, r.c_sources);
    for x in r.remarks {
        mem.free(a, x.pass);
        mem.free(a, x.file);
        mem.free(a, x.message);
    }
    mem.free(a, r.remarks);
}

// run --hot 要的（起的那版和补丁都给）：on_reload 的符号、错误名、要看的源文件和其中包里的 C
fn hot_info(a: mem.Allocator, r: *Result, p: *const load.Program, w: *const World, on_reload: []const u8) void {
    r.on_reload = mem.dupe(a, u8, on_reload);
    r.error_names = sorted_error_names(a, w);
    var watched = List([]const u8).init(a);
    var cs = List([]const u8).init(a);
    for u in p.units.items {
        if (!u.is_c) watched.push(mem.dupe(a, u8, u.path));
    }
    for pk in p.packages.items {
        for src in pk.c.sources {
            const path = fmt.alloc_print(a, $"{pk.dir}/{src}");
            watched.push(path);
            cs.push(mem.dupe(a, u8, path));
        }
    }
    for x in w.embedded.items { watched.push(mem.dupe(a, u8, x.path)); } // 资源变动也要唤醒热重载
    r.watched = watched.to_owned_slice();
    r.c_sources = cs.to_owned_slice();
}

// 程序用到的错误名：排好序、一行一个（错误码按它编号：变了的话跑着的程序里的错误码对不上）
fn sorted_error_names(a: mem.Allocator, w: *const World) []const u8 {
    var names = List([]const u8).init(a);
    defer names.deinit();
    var it = w.error_names.iter();
    while (it.next()) |n| names.push(n);
    names.items.sort();
    var out = List(u8).init(a);
    for n in names.items {
        out.append_slice(n);
        out.push('\n');
    }
    return out.to_owned_slice();
}

/// 库叫什么：C:/x/shapes.dll、libshapes.a、libshapes.so 都是 shapes
pub fn library_stem(path: []const u8) []const u8 {
    const stem = io.path.stem(path);
    return if (path.ends_with(".dll")) stem else stem.strip_prefix("lib") ?? stem;
}

// 链成动态库：Windows 另出一份导入库（shapes.lib，MSVC 和 mingw 都认）；macOS 装的时候按 @rpath 找；
// Linux 自己定义的绑定到自己、缺了什么链的时候就报
fn library_flags(al: mem.Allocator, t: platform.Target, path: []const u8, args: *RawList([]const u8)) void {
    args.push(al, "-shared");
    if (t.is_windows()) {
        const lib = io.path.sibling(al, path, fmt.alloc_print(al, $"{library_stem(path)}.lib"));
        args.push(al, fmt.alloc_print(al, $"-Wl,--out-implib={lib}"));
    } else if (t.os == .macos) {
        args.push(al, fmt.alloc_print(al, $"-Wl,-install_name,@rpath/{io.path.file_name(path)}"));
    } else args.append_slice(al, &.{
        "-Wl,-Bsymbolic", "-Wl,-z,defs", fmt.alloc_print(al, $"-Wl,-soname,{io.path.file_name(path)}")
    });
}

// 热重载的补丁：这次改了的函数（钩子留下来的模块）链成 DLL / .so；没有改了的函数时不出补丁（exe 是空的）
fn link_patch(
    a: mem.Allocator, al: mem.Allocator, tc: toolchain.Toolchain, objs: []const []const u8, opts: Options,
    ext: ?*const emit.Ext
) Result {
    if (objs.len == 0) return .{ .ok = true };
    var extra = List([]const u8).init(al);
    defer extra.deinit();
    var inputs = List([]const u8).init(al);
    defer inputs.deinit();
    inputs.append_slice(objs);
    if (opts.target.is_windows()) {
        // exe 的导入库（链 exe 时生成的）跟在目标文件后面当输入，不放进参数：链接命令按“目标文件以外的参数”缓存（link.bsl 的
        // lld_command），参数里带着这次会话的输出目录的话，每个热重载会话第一次出补丁都要起一次 clang 问命令（VTune 看约 0.5 秒）
        extra.push("-shared");
        inputs.push(fmt.alloc_print(al, $"{opts.base_exe}.a"));
    } else {
        extra.append_slice(&.{ "-shared", "-Wl,-Bsymbolic" }); // 补丁里定义了的绑定到自己，没定义的装的时候到 exe 里找
    }
    io.blocking().make_path(io.path.parent(opts.patch)) catch {};
    const cache_root = if (opts.cache_dir.len != 0) opts.cache_dir else fmt.alloc_print(al, $"{opts.out_dir}/cache");
    if (!link(al, tc, opts.target, inputs.items, extra.items, opts.patch, cache_root, ext, false)) {
        io.eprintln("error: linking the patch failed");
        return .{ .ok = false };
    }
    return .{ .ok = true, .exe = mem.dupe(a, u8, opts.patch) };
}

// --cpu= 的档：空的是目标的默认档；native 问 LLVM 这台机器的 CPU 名字和特性（只对宿主）；记下来，几个构建同时跑也只问一次
var native_cpu: ?platform.Cpu = null;
var native_lock: sync.Mutex = .{};

pub fn resolve_cpu(a: mem.Allocator, opts: Options) ?platform.Cpu {
    if (opts.cpu.len == 0) return platform.default_cpu(opts.target);
    if (opts.cpu != "native") {
        const cpu = platform.cpu_of(opts.target, opts.cpu) ?? return null;
        if (!cpu.listed and !llvm_knows_cpu(a, opts.target, opts.cpu)) return null;
        return cpu;
    }
    if (!opts.target.eql(platform.host)) {
        io.eprintln($"error: --cpu=native is this machine's CPU; the target is {opts.target.name()}");
        return null;
    }
    var held = native_lock.lock();
    defer held.deinit();
    if (native_cpu) |n| return n;
    var l = emit.Llvm.open(a) catch |err| {
        io.eprintln($"error: can't load LLVM to ask for this machine's CPU: {emit.failure_text(a, err)}");
        return null;
    };
    defer l.deinit();
    const name = l.api.get_host_cpu_name().!;
    defer l.api.dispose_message(name);
    const feats = l.api.get_host_cpu_features().!;
    defer l.api.dispose_message(feats);
    const n = platform.host_cpu(
        opts.target, mem.dupe(heap.gpa(), u8, c.span(name)), mem.dupe(heap.gpa(), u8, c.span(feats))
    );
    native_cpu = n;
    return n;
}

// 不在我们表里的 CPU 名字：问工具链的 clang 这个目标认不认（--print-supported-cpus，三百毫秒；LLVM 的 C 接口问不了）。
// 不认的报错、给出名字相近的。找不到 clang、问不出来时不拦（照旧交给 LLVM）
fn llvm_knows_cpu(a: mem.Allocator, t: platform.Target, name: []const u8) bool {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const clang = toolchain.binary(al, toolchain.install_dir(al), "clang") ?? return true;
    var res = process.run(io.blocking(), al, .{
        .argv = &.{ clang.path, fmt.alloc_print(al, $"--target={c.span(t.triple())}"), "--print-supported-cpus" },
        .stdout = .pipe,
        .stderr = .pipe
    }) catch return true;
    defer res.deinit(al);
    const near = cpu_listed(al, res.stderr, name);
    if (near.len == 0) return true; // 没列出来：这个 clang 的输出不是这个样子，不拦
    if (near[0] == name) return true;
    io.eprintln($"error: '{name}' is not a CPU that {t.name()} has (--cpu=)");
    if (near[0] != "") io.eprintln($"note: close names: {near.join(al, ", ")}");
    io.eprintln($"note: the list is what 'clang --target={c.span(t.triple())} --print-supported-cpus' prints; 'native' is this machine's");
    return false;
}

// clang 列的 CPU（缩进的那些行）里有 name 就给 [name]；没有就给名字相近的几个（开头几个字一样的；一个都没有时给 [""]）。
// 一个 CPU 都没列出来给空的
fn cpu_listed(al: mem.Allocator, listing: []const u8, name: []const u8) []const []const u8 {
    @allow(.deinit) // 在区里
    var near: RawList([]const u8) = .{};
    var any = false;
    var lines = listing.lines();
    while (lines.next()) |l| {
        if (l.len == 0 or (l[0] != '\t' and l[0] != ' ')) continue;
        const cpu = l.trim();
        if (cpu.len == 0 or cpu.contains(" ")) continue;
        any = true;
        if (cpu == name) return mem.dupe(al, []const u8, &.{name});
        const head = #min(#min(cpu.len, name.len), 4);
        if (near.items.len < 8 and head >= 2 and cpu[0..head] == name[0..head]) near.push(al, cpu);
    }
    if (!any) return &.{};
    if (near.items.len == 0) near.push(al, "");
    return near.items;
}

test "--cpu= 的名字：clang 列的里面有就认，没有给相近的" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const al = arena.allocator();
    const listing = "clang version 23\nAvailable CPUs for this target:\n\n\tznver3\n\tznver4\n\tskylake\n\nUse -mcpu or -mtune to specify the target's processor.\nFor example, clang -mcpu=x\n";
    try #expect(cpu_listed(al, listing, "znver4").len == 1 and cpu_listed(al, listing, "znver4")[0] == "znver4");
    const near = cpu_listed(al, listing, "znver9");
    try #expect(near.len == 2 and near[0] == "znver3" and near[1] == "znver4");
    try #expect(cpu_listed(al, listing, "nosuchcpu")[0] == "");
    try #expect(cpu_listed(al, "something else\n", "znver4").len == 0);
}

// dump c-import：程序 import 到的 C 模块——头文件翻成的 basalt 源码（末尾列着翻不了的）、static inline 的 C 包装
pub fn dump_c_import(a: mem.Allocator, input: []const u8) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var reader = c_reader(al, platform.host, "");
    var p = load.Program.init(a);
    defer p.deinit();
    p.c_headers = reader.headers();
    p.fetcher = packages.fetcher();
    const loaded = p.load(input);
    for d in p.diags.items { print_load_diag(al, d, false); }
    if (!loaded or p.diags.items.len != 0) {
        if (p.failure.len != 0) io.eprintln($"error: can't load {input}: {p.failure}"); // 没有说法的：诊断已经打过了
        return 1;
    }
    var any = false;
    for u in p.units.items {
        if (!u.is_c) continue;
        any = true;
        io.println($"// ---- {u.path}\n{u.text}");
    }
    for w in p.c_wraps.items { io.println($"// ---- C wrappers of '{w.name}' (compiled with the program)\n{w.text}"); }
    if (!any) io.eprintln("note: the program imports no C module (package.jsonc \"c\".\"modules\")");
    return 0;
}

pub fn is_absolute(p: []const u8) bool {
    if (p.len > 0 and (p[0] == '/' or p[0] == '\\')) return true;
    return p.len > 2 and p[1] == ':' and (p[2] == '/' or p[2] == '\\');
}

@tag(.slow, .serial) // 自举的编译器编一遍自己（第一次一分钟左右，按内容缓存以后几秒）；改了检查器、生成或者驱动时跑 basalt test selfhost/driver --slow -- "自己编自己"
test "自举：自己编自己，编出来的编译器再编一个用例、跑起来对" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const dir = toolchain.compiler_dir(al);
    if (dir == null) return; // 不经 basalt 跑时没有
    const tc = toolchain.find(al, dir) ?? return error.not_found;
    const root = io.path.parent(tc.runtime);
    const out_dir = io.path.join(al, root, "basalt-out/selfhost-stage2");
    const r = build(a, io.path.join(al, root, "selfhost/main.bsl"), .{ .out_dir });
    defer mem.free(a, r.exe);
    try #expect(r.ok);
    // 第二级：编、跑 run/concat（编译期拼字符串、数组）；它找 libLLVM 照 BASALT_LIB（basalt 跑测试前设好，子进程照样有）
    const case = io.path.join(al, root, "tests/cases/run/concat.bsl");
    var res = try process.run(io.blocking(), al, .{
        .argv = &.{ r.exe, "run", case },
        .stdout = .pipe,
        .stderr = .pipe
    });
    defer res.deinit(al);
    if (res.code != 0) io.eprintln($"{res.stdout}{res.stderr}");
    try #expect(res.code == 0);
    try #expect(res.stdout.index_of("hello, world! 17") != null and res.stdout.index_of("1 2 3 4 5 (5)") != null);
}

test "构建：#embed_file 读进来的文件改了，不再走“整个程序没变、用上次的目标文件”那条快路" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    if (toolchain.compiler_dir(al) == null) return; // 不经 basalt 跑时没有工具链
    var tmp = try io.TempDir.create(a, "basalt-embed-test");
    defer tmp.deinit();
    const main_path = tmp.file(al, "main.bsl");
    const msg = tmp.file(al, "msg.txt");
    try io.write_file(
        io.blocking(), main_path, "import std.io;\n\npub fn main() void {\n    io.print(#embed_file(\"msg.txt\"));\n}\n"
    );
    const opts = Options{ .out_dir = tmp.file(al, "out"), .quiet = true };
    for text in ([_][]const u8{ "one", "two" }) {
        try io.write_file(io.blocking(), msg, text);
        const r = build(a, main_path, opts);
        defer free_result(a, r);
        try #expect(r.ok);
        var res = try process.run(io.blocking(), al, .{ .argv = &.{r.exe}, .stdout = .pipe, .stderr = .pipe });
        defer res.deinit(al);
        try #expect(res.stdout == text);
    }
}

test "SPIR-V：变量下标取函数里的数组、usize 的循环都按 32 位算，不要设备开 64 位整数" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var dir = try io.TempDir.create(testing.allocator(), "basalt-spirv-index");
    defer dir.deinit();
    const file = dir.file(a, "k.bsl");
    try io.write_file(
        io.blocking(), file,
        \\import std.gpu;
        \\const table = [_]f32{ 1.0, 2.0, 4.0, 8.0, 16.0 };
        \\@kernel(64)
        \\pub fn most(out: gpu.RwBuffer(f32), n: u32) void {
        \\    var share = [_]f32{ 0.0, 0.0, 0.0, 0.0 };
        \\    const id = gpu.global_id().x;
        \\    for k in [0..4) { share[k] = out[id + k as u32]; }
        \\    var best: u32 = 0;
        \\    for k in [1 as u32 .. 4) { if (share[k] > share[best]) best = k; }
        \\    out[id] = share[best] * table[n % 5];
        \\}
        \\
    );
    const r = build(testing.allocator(), file, .{
        .target = platform.parse("spirv-vulkan").!, .out_dir = dir.file(a, "out"), .quiet = true
    });
    defer free_result(testing.allocator(), r);
    try #expect(r.ok);
    const bytes = try io.read_file(io.blocking(), a, r.exe);
    var at: usize = 20; // 头是五个字；OpCapability（17）排在最前面
    while (mem.int_at(u32, bytes, at, .little) == (2 << 16) | 17) : (at += 8) {
        try #expect(mem.int_at(u32, bytes, at + 4, .little) != 11); // Int64
    }
    try #expect(at > 20);
}

test "几个 GPU 模块用到同一个文件：里面的同一条错只打头一次，换个地方、换句话照打" {
    const a = testing.allocator();
    var h = Heard{};
    defer h.deinit(a);
    try #expect(h.first(a, "air.bsl", 10, "S001", "unknown name 'x'"));
    try #expect(!h.first(a, "air.bsl", 10, "S001", "unknown name 'x'"));
    try #expect(h.first(a, "air.bsl", 11, "S001", "unknown name 'x'"));
    try #expect(h.first(a, "glow.bsl", 10, "S001", "unknown name 'x'"));
    try #expect(h.first(a, "air.bsl", 10, "S001", "unknown name 'y'"));
}

test "一个文件夹里放着几个小程序：编其中一个，没用到的邻居的警告不打，用到的照打" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    if (toolchain.compiler_dir(al) == null) return; // 不经 basalt 跑时没有工具链
    var tmp = try io.TempDir.create(a, "basalt-neighbours-test");
    defer tmp.deinit();
    const fs = io.blocking();
    try io.write_file(fs, tmp.file(al, "package.jsonc"), "{ \"name\": \"small\" }\n");
    try io.write_file(fs, tmp.file(al, "one.bsl"), "pub fn main() void { _ = three(); }\n");
    try io.write_file(fs, tmp.file(al, "used.bsl"), "import std.core.mem;\n\npub fn three() i32 { return 3; }\n");
    try io.write_file(fs, tmp.file(al, "other.bsl"), "import std.core.mem;\n\npub fn main() void {}\n");
    var heard = Heard{};
    defer heard.deinit(a);
    const r = build(a, tmp.file(al, "one.bsl"), .{ .out_dir = tmp.file(al, "out"), .heard = &heard });
    defer free_result(a, r);
    const said = "'std.core.mem' is imported but never used";
    try #expect(r.ok and !heard.first(a, tmp.file(al, "used.bsl"), 7, "S102", said));
    try #expect(heard.first(a, tmp.file(al, "other.bsl"), 7, "S102", said));
}

test "构建：几个一起编到同一个缓存里，各链各的——给链接器、归档的清单一个产物一份" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    if (toolchain.compiler_dir(al) == null) return; // 不经 basalt 跑时没有工具链
    var tmp = try io.TempDir.create(a, "basalt-together-test");
    defer tmp.deinit();
    const fs = io.blocking();
    const One = struct { a: mem.Allocator, input: []const u8, out: []const u8, exe: []const u8, ok: bool = false };
    var all: [6]One = undefined;
    for *x, i in &all, [0 as u32 ..) {
        x.* = .{
            .a,
            .input = tmp.file(al, fmt.alloc_print(al, $"part{i}.bsl")),
            .out = tmp.file(al, "out"),
            .exe = tmp.file(al, fmt.alloc_print(al, $"libpart{i}.a"))
        };
        try io.write_file(
            fs, x.input, fmt.alloc_print(al, $"export fn only_in_part{i}(x: i32) i32 {{ return x + {i}; }}\n")
        );
    }
    var threads = List(thread.Thread(void)).init(a);
    defer threads.deinit();
    for *x in &all { threads.push(try thread.spawn(a, .{}, |one: *One| => {
        const r = build_alone(one.a, one.input, .{
            .out_dir = one.out,
            .output = one.exe,
            .library = .archive,
            .quiet = true
        });
        defer free_result(one.a, r);
        one.ok = r.ok;
    }, .{x})); }
    for *t in threads.items { t.join(); }
    for x, i in all, [0 as u32 ..) {
        try #expect(x.ok);
        const lib = try io.read_file(fs, al, x.exe);
        for k in [0 as u32 .. 6) { try #expect(lib.contains(fmt.alloc_print(al, $"only_in_part{k}")) == (k == i)); }
    }
}

test "构建：另一个程序用得上缓存里标准库的目标文件——入口文件的名字、位置不进别的模块的 IR" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    if (toolchain.compiler_dir(al) == null) return; // 不经 basalt 跑时没有工具链
    var tmp = try io.TempDir.create(a, "basalt-share-test");
    defer tmp.deinit();
    const out = tmp.file(al, "out");
    var had: usize = 0;
    for name, i in [_][]const u8{ "one", "another" }, [0..) {
        const dir = tmp.file(al, name);
        try io.blocking().make_path(dir);
        const main_path = io.path.join(al, dir, fmt.alloc_print(al, $"{name}.bsl"));
        try io.write_file(
            io.blocking(), main_path,
            fmt.alloc_print(al, $"import std.io;\n\npub fn main() void {{\n    io.println(\"{name}\");\n}}\n")
        );
        const r = build(a, main_path, .{ .out_dir = out, .quiet = true });
        defer free_result(a, r);
        try #expect(r.ok);
        const objects = try io.blocking().read_dir(al, fmt.alloc_print(al, $"{out}/cache/obj"));
        const now = objects.len;
        if (i == 0) { try #expect(now > 20); } else { try #expect(now - had <= 3); } // 自己那份，至多再带上按用到的泛型实例变的一两个
        had = now;
    }
}

test "构建：LLVM 报的错（内联汇编写错了）算这个模块的错，构建失败，不出可执行文件" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    if (toolchain.compiler_dir(al) == null) return; // 不经 basalt 跑时没有工具链
    var tmp = try io.TempDir.create(a, "basalt-asm-error-test");
    defer tmp.deinit();
    const main_path = tmp.file(al, "main.bsl");
    try io.write_file(
        io.blocking(), main_path,
        "@naked\nfn bad() noreturn {\n    #asm(\"not_an_instruction\");\n}\n\npub fn main() void {\n    const f: *fn () noreturn = bad;\n    _ = f;\n}\n"
    );
    const r = build(a, main_path, .{ .out_dir = tmp.file(al, "out"), .quiet = true });
    defer free_result(a, r);
    try #expect(!r.ok);
}

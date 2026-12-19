//*
构建（自举 ④ 的驱动，同 C++ 的 compiler/build/driver.cpp）：装模块 → 检查（诊断打出来）→ 每个模块一个 LLVM 模块，几个工作线程同时
生成、优化、出目标文件（按内容缓存；release 档出 ThinLTO 的 bitcode）→ 包里的 C / C++、
export 的头文件 → 用工具链的 clang 当链接的驱动（lld）链成可执行文件。档：消毒器、--profile、--coverage（llvm/coverage.bsl）、
fuzz（fuzz.bsl）、run --hot 和它的补丁（hot.bsl，on_module 钩子）。

    var r = build.build(a, "main.bsl", .{});   // r.exe 是产物
*//

import builtin;
import std.core.c;
import std.core.mem;
import std.heap;
import std.core.text.{LineIndex};
import std.core.text.ascii;
import std.core.fmt;
import std.io;
import std.io.process;
import std.core.collections.{List, RawList, Set};
import std.thread.sync;
import basalt.cinterop.reader as c_reader_mod;
import basalt.front.load;
import basalt.platform.target as platform;
import basalt.front.types;
import basalt.front.checker.{World, Span, Severity, Diag, check_world};
import std.core.json;
import basalt.llvm.emit;
import basalt.llvm.llvm;
import basalt.llvm.spirv;
import basalt.llvm.target;
import basalt.platform.toolchain;
import std.thread;
import std.core.hash;
import std.core.time;
import basalt.cinterop.cheader;
import basalt.front.hir;
import basalt.bir.ir.{cache_version};
import basalt.mc.object as mcobject;
import basalt.mc.unit as mcunit;
import basalt.x64.backend as x64backend;
import basalt.a64.backend as a64backend;
import basalt.mc.backend.{Backend};
import basalt.mc.machine.{Machine};
import basalt.link.elf as elf_link;
import basalt.link.pe as pe_link;
import std.core.collections.{HashMap};
import .fuzz;
import .bare;

// 编译器的版本（同 C++ 版 build/driver.h 的 kVersion；语言服务器、MCP 报给客户端）
pub const version = "0.9";

pub const Options = struct {
    release: bool = false,
    target: platform.Target = platform.host, // --target=：产物给哪个平台（selfhost/platform/target.bsl）；交叉编译的产物、缓存和本机的分开放
    package_target: bool = false, // 调用的人没挑目标（命令行没写 --target=）：入口的包的 package.jsonc 写了 "target" 就按它（GPU 的计算核、固件的包）
    cpu: []const u8 = "", // --cpu=：CPU 档（x86-64-v4、apple-m1、znver4、native……；空的是目标的默认档，platform.cpu_of）
    tests: bool = false, // 测试构建：test 块、生成的 main 跑测试表
    benches: bool = false, // basalt bench：bench 块（也是测试构建），入口调 std.core.diag.bench 的 bs_bench_main
    check_only: bool = false, // basalt check：读进整个包（test 块也查）、查完就停，不生成
    deny_warnings: bool = false, // --deny-warnings：有警告就失败
    output: []const u8 = "", // -o：产物放在这（默认 <out_dir>/bin/<档>/<名字>）
    quiet: bool = false, // 不打诊断（basalt fix 自己看诊断带的改法）
    on_checked: ?CheckedHook = null, // 装完模块、查完以后交给它（有错也交；装模块失败时 World 是空的）
    out_dir: []const u8 = "basalt-out/selfhost", // 和 C++ 版的缓存（basalt-out/obj）分开：同名的目标文件会互相盖掉
    cache_dir: []const u8 = "", // 按内容的缓存放哪（空的是 <out_dir>/cache；工作区的成员共用一个）
    hints: bool = false, // 弱警告也打出来
    json_diags: bool = false, // --format=json：诊断一条一行 JSON（同 C++ 版：severity、code、file / line / col / end_line / end_col、message、notes、fixes）
    emit_llvm: bool = false, // 每个目标文件旁边写一份优化后的 IR（.ll），查后端的问题用
    bir: bool = false, // 按函数试走 BIR，打印分流及验证后的指令
    // 自己的后端（selfhost/x64，toolchain.md 第 3 节的 ⑤）：debug 档、x86_64 的 Linux 和 Windows 上默认按函数先试它，收不了的照旧走 LLVM；
    // --backend=llvm 关掉。own_report（--backend=x64）：打出收了多少、退回 LLVM 的原因
    own: bool = true,
    own_report: bool = false,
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
    hot: bool = false, // run --hot 的开发档（hot.bsl）：函数入口留补丁位、符号都导出、运行时编进热重载的线程
    patch: []const u8 = "", // 热重载的补丁：这次改了的函数链成 DLL / .so 放在这；没改的、全局变量、运行时用 base_exe 里的
    base_exe: []const u8 = "",
    on_module: ?ModuleHook = null, // 每个模块优化完交给它（热重载记指纹、改成补丁）；返回 false 是这个模块不出目标文件。设了时不用缓存
    fuzz: ?[]const u8 = null, // basalt fuzz：名字里有它的那个模糊测试块按 libFuzzer 的入口编（fuzz.bsl；加 ASan，同 clang 的 -fsanitize=fuzzer,address）
    remarks: bool = false, // 收优化备注（--release --remarks、LSP）：Result.remarks；收的时候不用缓存、不做 ThinLTO（备注在模块的管线里出）
    compile_only: bool = false, // 出完目标文件就停，不链接（LSP 收备注）
    // --objects=<目录>：出完目标文件就停，把这次的目标文件（在按内容的缓存里）拷到这个目录、不链接——macOS 的种子在 Linux 上交叉编出、
    // 到 macOS 上用系统的 SDK 和运行时一起链（GitHub CI 的 mac-seed 任务）
    objects_to: []const u8 = "",
    // --preload=<库>:<符号>：这个库放在链接输入的最前面（Windows 是导入表的第一个 DLL、Linux 是第一个 DT_NEEDED：进程一起来先载它），
    // 符号记成一定要有的（没人引用时链接器不链它）。编译器自己用它接 mimalloc（build.ps1），程序换整个进程的分配器也能用
    preload: []const u8 = "",
    time_trace: bool = false, // --time-trace（同 clang 的 -ftime-trace）：各阶段和优化的每个 pass 的时间写成 <out_dir>/time-trace.json（Perfetto / chrome://tracing 看）
    dump_ir: bool = false, // basalt dump llvm（同 C++ 版）：每个模块按这一档优化完（不做 ThinLTO）把 IR 打到标准输出，不出目标文件、不链接
    o2_again: bool = false, // release 档：每个模块优化完在拷贝上再过一遍 O2，还能再省 10% 以上的函数报出来、构建失败（llvm.md 第 7 节；不用缓存、不做 ThinLTO）
};

// 查完的钩子：(ctx, 装好的程序, 查完的整个程序或者空的)
// #gpu_module("k.bsl") 的钩子（syntax.md 第 19.2 节）：计算核的模块在这个进程里按 spirv-vulkan 另编一遍（同一个输出目录、缓存，
// 没改的不重新生成），读回 .spv 的字节交给检查器（它当常量嵌进程序、记进指纹）。档跟着宿主（debug / release）。
// basalt check：只按 spirv-vulkan 查一遍（查过是空的字节）
fn gpu_module_hook(ctx: *anyopaque, path: []const u8, a: mem.Allocator) ?[]const u8 {
    const self = ctx as *Builder;
    const opts = self.opts;
    const cache = if (opts.cache_dir.len != 0) opts.cache_dir else fmt.alloc_print(self.al(), $"{opts.out_dir}/cache");
    const r = build(self.a, path, .{ .release = opts.release, .target = platform.parse("spirv-vulkan").!, .check_only = opts.check_only, .deny_warnings = opts.deny_warnings, .out_dir = opts.out_dir, .cache_dir = cache, .quiet = opts.quiet, .json_diags = opts.json_diags, .bir = opts.bir });
    defer free_result(self.a, r);
    if (!r.ok) return null;
    if (opts.check_only) return "";
    return io.read_file(io.blocking(), a, r.exe) catch null;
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

// 一条优化备注（同 C++ 版的 Remark）：位置是调试信息里的 .bsl，行列从 1 数（列按码点）
pub const Remark = struct {
    kind: u8, // 0 做了、1 没做、2 分析
    pass: []const u8, // inline、loop-vectorize、slp-vectorizer、loop-unroll
    file: []const u8,
    line: u32,
    col: u32,
    message: []const u8,
};

// 收备注（几个生成线程同时报）：keep 不空时只留这些文件的（file_key），only 不空时只留这个 pass 的
const RemarkList = struct {
    a: mem.Allocator,
    lock: sync.Mutex = .{},
    keep: Set([]const u8) = .{},
    only: []const u8 = "",
    list: RawList(Remark) = .{},
};

// 一个模块的 LLVM 诊断（emit_module 装到它的 context 上）：错数下来，备注转给 remarks
const LlvmDiag = struct { path: []const u8, remarks: ?*RemarkList, errors: u32 = 0 };

fn on_llvm_error(user: ?*anyopaque, severity: i32, message: [*:0]const u8) void {
    const d = user.! as *LlvmDiag;
    if (severity == 0) d.errors += 1;
    io.eprintln($"{if (severity == 0) "error" else "warning"}: {d.path}: {c.span(message)}");
}

fn on_remark(user: ?*anyopaque, kind: i32, pass: [*:0]const u8, file: [*:0]const u8, line: u32, col: u32, message: [*:0]const u8) void {
    const r = (user.! as *LlvmDiag).remarks.!;
    const p: []const u8 = c.span(pass);
    if (r.only.len != 0 and p != r.only) return;
    var g = r.lock.lock();
    defer g.deinit();
    const f: []const u8 = c.span(file);
    if (r.keep.len() != 0) {
        var tmp = mem.Arena.init(r.a);
        defer tmp.deinit();
        if (!r.keep.contains(io.path.absolute(tmp.allocator(), f).!)) return;
    }
    r.list.push(r.a, .{ .kind = kind as u8, .pass = mem.dupe(r.a, u8, p), .file = mem.dupe(r.a, u8, f), .line, .col, .message = mem.dupe(r.a, u8, c.span(message)) });
}

fn remark_less(x: *const Remark, y: *const Remark) bool {
    if (x.file != y.file) return mem.less(x.file, y.file);
    if (x.line != y.line) return x.line < y.line;
    if (x.col != y.col) return x.col < y.col;
    if (x.pass != y.pass) return mem.less(x.pass, y.pass);
    return mem.less(x.message, y.message);
}

// 排好序、去掉一样的（泛型实例、贴进来的 fn 同一处报几次），拷进 a
fn sorted_remarks(a: mem.Allocator, list: []Remark) []Remark {
    list.sort_by(remark_less);
    var out = List(Remark).init(a);
    for r, i in list, [0..) {
        if (i != 0 and !remark_less(&list[i - 1], &r)) continue;
        out.push(.{ .kind = r.kind, .pass = mem.dupe(a, u8, r.pass), .file = mem.dupe(a, u8, r.file), .line = r.line, .col = r.col, .message = mem.dupe(a, u8, r.message) });
    }
    return out.to_owned_slice();
}

// a 要线程安全（生成的几个线程同时从它分配：heap.gpa() 这样的，不能是 Arena）；Result 里的从它分配，用完 free_result。
// 一次构建按阶段走（2026-12-14 拆开，用户定的）：准备（工具链、CPU、读 C 头文件的）→ 装模块、检查 → 定输出（目录、缓存、插桩，
// 运行时在另一个线程上编）→ 生成目标文件 → 运行时和包里的 C、链接；阶段之间的状态在 Builder 里，deinit 收尾
pub fn build(a: mem.Allocator, input: []const u8, options: Options) Result {
    var opts = options;
    if (opts.package_target) {
        if (load.package_target(a, input)) |t| opts.target = t;
    }
    var b = Builder{ .a, .input, .opts, .arena = mem.Arena.init(a), .p = load.Program.init(a), .reader = c_reader(opts.target) };
    defer b.deinit();
    // 读 C 头文件翻好的缓存（cinterop/reader.bsl）：和目标文件的缓存放一起
    b.reader.cache_dir = fmt.alloc_print(b.al(), $"{if (opts.cache_dir.len != 0) opts.cache_dir else fmt.alloc_print(b.al(), $"{opts.out_dir}/cache")}/cimport");
    b.reader.stamp = compiler_stamp(b.al());
    if (!b.prepare() or !b.load_and_check()) return .{ .ok = false };
    if (b.opts.check_only) return .{ .ok = true };
    if (!b.plan() or !b.generate()) return .{ .ok = false };
    const al = b.al();
    if (b.opts.objects_to.len != 0) return .{ .ok = copy_objects(al, b.objs.items, b.opts.objects_to) };
    if (b.opts.compile_only or b.opts.dump_ir) return .{ .ok = true, .remarks = sorted_remarks(a, b.remarks.list.items) };
    if (b.opts.target.is_gpu()) return b.gpu_output();
    if (b.opts.patch.len != 0) {
        var pr = link_patch(a, al, b.tc, b.objs.items, b.opts, b.ext());
        if (pr.ok) hot_info(a, &pr, &b.p, &b.w, b.on_reload);
        return pr;
    }
    return switch (b.link_program()) {
        .linked => b.result(),
        .failed => .{ .ok = false },
        .stale => build(a, input, options), // 上次的目标文件被缓存清理删掉了：不再用上次的清单，照常生成一遍
    };
}

// 一次构建的状态（build 按阶段调它的方法）。地址不能变：World、生成的工作、运行时的线程都指着这里的字段
const Builder = struct {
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
    own: bool = false, // 这次由自己的后端出（plan 里定）
    plat: []const u8 = "",
    kind: []const u8 = "",
    suffix: []const u8 = "",
    cov: Coverage = .{},
    obj_dir: []const u8 = "",
    objs: RawList([]const u8) = .{},
    cache_root: []const u8 = "",
    pgo: Pgo = .{},
    cache: Cache = undefined,
    remarks: RemarkList = undefined,
    // generate
    plain: bool = false,
    fp_path: []const u8 = "",
    fp: []const u8 = "",
    reused: bool = false,
    llvm_lib: ?emit.Llvm = null, // 载了就留到最后：链接时用它的薄层在进程内跑 lld
    // link_program
    exe: []const u8 = "", // 从 a 分配：链好时交给 Result

    fn al(self: *Builder) mem.Allocator {
        return self.arena.allocator();
    }

    fn ext(self: *Builder) ?*const emit.Ext {
        return if (self.llvm_lib) |*x| &x.ext else null;
    }

    // 收尾：放 LLVM → 各自的内存 → 写时间线
    fn deinit(self: *Builder) void {
        if (self.llvm_lib) |*x| x.deinit();
        self.objs.deinit(self.al());
        self.mine.deinit(self.al());
        if (self.tt_ok) self.tt.deinit();
        self.p.deinit();
        if (self.tr.ext) |x| write_trace(self.al(), x, self.opts.out_dir);
        self.reader.deinit();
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

    // 装模块、检查、报诊断。生成可执行程序才要求入口；测试和 GPU 各自处理。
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
        p.hot = !opts.check_only and opts.hot;
        // Windows、Linux 的 x86_64 不链 C 库（toolchain.md 第 3 节的 ④）：入口、TLS、memcpy、数学函数、Linux 的系统调用都是 std.crt 的。
        // 消毒器、覆盖率、PGO、--profile、热重载照旧链 C 运行时；包里有 C / C++ 的、写了 "libc" / "dlopen" 的，load 读完包以后再关掉
        // 哪些目标：platform.Target.own_crt
        p.nocrt = p.hosted_runtime and opts.target.own_crt() and opts.sanitize == 0 and !opts.coverage and
            !opts.pgo_gen and !opts.profile and !opts.hot and opts.objects_to.len == 0 and opts.patch.len == 0;
        p.object_library = opts.objects_to.len != 0 and p.hosted_runtime and !p.tests;
        p.soft_f16 = (opts.target.soft_f16() or p.nocrt) and !opts.check_only; // 不链 C 运行时也没有 compiler-rt 的半精度转换
        p.soft_f128 = (opts.target.soft_f128() or p.nocrt) and !opts.check_only; // 不链 C 运行时也没有 compiler-rt 的 f128 运算
        p.bare_runtime = opts.target.bare_runtime(); // 裸机：std 的嵌入式包代替 C 运行时（syntax.md 第 19.3 节）
        p.target = opts.target; // 按它挑 名字.标签.bsl 的变体
        p.c_headers = self.reader.headers();
        p.fetcher = packages.fetcher();
        self.tr.begin(al, "load", self.input);
        const loaded = p.load(self.input);
        self.tr.end();
        if (!opts.quiet) for d in p.diags.items { print_load_diag(al, d, opts.json_diags); }
        if (!loaded) {
            if (p.failure.len != 0) io.eprintln($"error: can't load {self.input}: {p.failure}"); // 没有说法的：诊断已经打过了
            if (opts.on_checked) |h| h.f(h.ctx, p, null);
            return false;
        }
        self.tt = types.TypeTable.init(al);
        self.tt_ok = true;
        // 测试构建只要根包的 test 块（依赖包的是 lazy 的单元：std 和别的包自己的测试不跑、不查，同 C++ 的驱动）
        if (p.tests) for u in p.units.items { self.mine.push(al, !u.lazy); }
        self.w = World{ .a = al, .prog = p, .types = &self.tt, .opts = .{ .tests = p.tests, .release = opts.release, .test_modules = self.mine.items, .sanitize = opts.sanitize, .profile = opts.profile, .hot = opts.hot, .counters = opts.coverage or opts.pgo_gen, .nocrt = p.nocrt, .target = opts.target, .cpu = self.cpu } };
        // #gpu_module：只检查时不编计算核；GPU 的模块里不再套 GPU 的模块
        if (!opts.target.is_gpu()) self.w.opts.gpu_build = .{ .ctx = self, .f = gpu_module_hook };
        const w = &self.w;
        w.setup();
        self.tr.begin(al, "check", "");
        check_world(w);
        self.tr.end();
        w.adjust_warnings();
        if (opts.on_checked) |h| h.f(h.ctx, p, w);
        var lines = Lines.init(al, p);
        var errors: u32 = p.diags.items.len as u32; // 装模块时报的（import 找不到、语法错）都是错误
        var warnings: u32 = 0;
        for d in w.diags.items {
            if (d.severity == .hint and !opts.hints) continue;
            if (d.severity == .error_) errors += 1;
            if (d.severity == .warning) warnings += 1;
            if (opts.quiet) continue;
            if (opts.json_diags) {
                io.eprintln(json_diag(al, &lines, &d));
                continue;
            }
            print_diag(al, &lines, d.severity, d.code, d.span, d.message);
            for n in d.notes.items { print_diag(al, &lines, .note, "", n.span, n.message); }
        }
        if (errors != 0) return false;
        if (opts.deny_warnings and warnings != 0) {
            io.eprintln($"error: {warnings} warning{if (warnings == 1) "" else "s"}, and --deny-warnings turns them into errors");
            return false;
        }
        if (opts.check_only) return true;
        if (opts.target.is_gpu()) { // GPU 的模块：入口是 @kernel，没有 main（syntax.md 第 19.2 节）
            var kernels: usize = 0;
            for f in w.functions.items {
                if (f.kernel != null) kernels += 1;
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
            io.eprintln($"error: {self.input} has no 'pub fn main() void'");
            return false;
        }
        return true;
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
                if (f.ty == null or f.ty.!.data.function.params.len != 0 or f.ty.!.data.function.ret.data != .void_ or f.variadic or f.naked or f.comptime_only) {
                    io.eprintln("error: --hot requires 'fn on_reload() void'");
                    return false;
                }
                f.used_outside = true;
                self.on_reload = f.symbol;
            }
        };
        // 自己的后端：x86_64 的 Linux、Windows 上 debug、release 档都默认走它（own_backend；AArch64 的在做）；release 档要求向量化的循环
        // （@vectorize(.require)）只有 LLVM 做得了，这样的程序整个走 LLVM
        self.own = own_backend(opts) and !(opts.release and w.vectorize_required.items.len != 0);
        // LLVM 的 release 档交给 lld 做 ThinLTO（同 C++ 的驱动）：每个模块只跑 pre-link 的一半、出带摘要的 bitcode，内联和后半的优化在链接时跨模块做；
        // 插桩的（消毒器）要的是每个模块优化完的样子，照旧一个模块一个目标文件
        self.thin = opts.release and !self.own and !opts.target.is_wasm() and opts.sanitize == 0 and !opts.coverage and !opts.hot and !opts.remarks and !opts.o2_again and !opts.dump_ir and !opts.target.is_gpu();
        // 插桩的（消毒器、覆盖率）和不插桩的分开放（同 C++ 的驱动）
        const hot_kind = if (!opts.hot) "" else if (opts.patch.len != 0) "_patch" else "_hot";
        // 交叉编译的（目标不是宿主）目录名前面加目标的短名字：aarch64-linux-debug
        // 选了 --cpu 的再加上档的名字：x86-64-v4-release
        const plat_t = if (opts.target.eql(platform.host)) "" else fmt.alloc_print(al, $"{opts.target.name()}-");
        self.plat = if (opts.cpu.len == 0) plat_t else fmt.alloc_print(al, $"{plat_t}{self.cpu.name}-");
        self.kind = fmt.alloc_print(al, $"{self.plat}{if (opts.release) "release" else "debug"}{san_suffix(opts.sanitize)}{if (opts.coverage) "_cov" else ""}{if (opts.pgo_gen) "_pgo" else ""}{if (opts.profile) "_prof" else ""}{hot_kind}");
        self.suffix = if (opts.benches) "_bench" else if (opts.tests) "_test" else if (self.fuzzing) "_fuzz" else "";
        // --coverage：插计数的是用户自己的包里的模块（不是 std、下载的包、C 头文件翻成的）；计数写进 <out>/coverage/<名字>.profraw
        if (opts.coverage) self.cov = coverage_setup(al, p, opts.out_dir, self.suffix);
        self.obj_dir = fmt.alloc_print(al, $"{opts.out_dir}/obj/{self.kind}{self.suffix}");
        io.blocking().make_path(self.obj_dir) catch {};
        self.cache_root = if (opts.cache_dir.len != 0) opts.cache_dir else fmt.alloc_print(al, $"{opts.out_dir}/cache");
        // PGO：插桩的 profraw 写在 <out>/pgo；--pgo-use 先合并成一份 .profdata，它的内容进缓存的 salt（整个程序复用的那条快路也看它；
        // 每个模块的键按用过数据的 IR 算，本来就跟着变）
        self.pgo = Pgo{
            .raw = if (opts.pgo_gen) c.dupe_z(al, cov_path(al, fmt.alloc_print(al, $"{opts.out_dir}/pgo/{p.units.items[0].prefix}{self.suffix}-%p.profraw"))).ptr else "",
            .data = if (opts.pgo_use.len != 0) (pgo_profile(self.a, al, opts.pgo_use) ?? return false) else "",
        };
        const pgo_salt = if (c.span(self.pgo.data).len == 0) "" else fmt.alloc_print(al, $"/pgo:{hash.rapidhash(io.read_file(io.blocking(), al, c.span(self.pgo.data)) catch "", 0)}");
        // --bir 仍逐函数构图和校验。验证后按模块的未优化位码复用目标文件，与原路径分开。
        const bir_salt = if (opts.bir) fmt.alloc_print(al, $"/bir:{cache_version}/{self.cpu.name}") else "";
        // --backend=x64：LLVM 那边的模块只剩一部分函数、程序另链自己的后端的目标文件——和不带它的分开缓存（筛选的环境变量也算进去）
        const own_salt = if (opts.own) fmt.alloc_print(al, $"/x64:{process.env_var(al, "BASALT_X64_ONLY") catch null ?? ""}:{process.env_var(al, "BASALT_X64_SKIP") catch null ?? ""}:{process.env_var(al, "BASALT_X64_LIST") catch null ?? ""}:{process.env_var(al, "BASALT_OPT_OFF") catch null ?? ""}") else ""; // 列函数名（BASALT_X64_LIST）也要真编，不能用缓存；关掉的变换（BASALT_OPT_OFF）产物不同
        self.cache = Cache{ .dir = fmt.alloc_print(al, $"{self.cache_root}/obj"), .salt = fmt.alloc_print(al, $"{self.kind}{self.suffix}{if (self.thin) "/thin" else ""}/{c.span(opts.target.triple())}/{compiler_stamp(al)}{pgo_salt}{bir_salt}{own_salt}") };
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
        return true;
    }

    // 生成目标文件：整个程序没变（每个模块的文字、包的设置、编译器、选项都和上次一样）时直接用上次的，不生成 IR、不载 LLVM
    // （2026-12-13 量过：selfhost 热的构建里，只为算缓存的键生成 IR 就要 0.7 s）；要这次生成的过程的（备注、钩子、转储、覆盖率……）不走这条。
    // 不然载 LLVM、每个模块一个 LLVM 模块、一个目标文件（几个线程同时）
    fn generate(self: *Builder) bool {
        const al = self.al();
        const opts = self.opts;
        self.plain = !opts.bir and !opts.emit_llvm and opts.on_module == null and !opts.remarks and !opts.o2_again and !opts.dump_ir and !opts.coverage and
            opts.patch.len == 0 and opts.objects_to.len == 0 and !(opts.release and self.w.vectorize_required.items.len != 0);
        self.fp_path = fmt.alloc_print(al, $"{self.obj_dir}/objects.fp");
        // 同一热会话的选项固定。启动版和补丁共用输入指纹，磁盘上的目标缓存仍按构建档隔离。
        const salt: []const u8 = if (opts.hot and opts.on_module != null) c.span(opts.target.triple()) else self.cache.salt;
        self.fp = program_fingerprint(al, &self.p, &self.w, salt, self.cpu.name, opts.fuzz ?? "");
        if (opts.on_module) |hook| {
            if (hook.before_emit) |inspect| {
                const reusable = !opts.emit_llvm and !opts.coverage and !opts.remarks and !opts.pgo_gen and opts.pgo_use.len == 0;
                if (!inspect(hook.ctx, &self.w, if (reusable) self.fp else "")) return opts.patch.len != 0;
            }
        }
        self.reused = self.plain and reuse_objects(al, self.fp_path, self.fp, &self.objs);
        if (self.reused) return true;
        const own = self.own;
        var work = Work{ .a = self.a, .w = &self.w, .opts, .cpu = self.cpu, .thin = self.thin, .fuzz_target = self.fuzz_target, .cov = &self.cov, .pgo = self.pgo, .obj_dir = self.obj_dir, .cache = self.cache, .remarks = if (opts.remarks) &self.remarks else null, .tr = self.tr, .own, .own_report = opts.own_report };
        defer {
            for *log in work.bir_logs { log.deinit(work.a); }
        }
        if (!compile_all(&work, &self.objs, al, self)) return false;
        prune_cache(al, self.cache.dir);
        if (opts.release and self.w.vectorize_required.items.len != 0 and !vector_check(&work, al)) return false;
        if (self.plain) save_objects(al, self.fp_path, self.fp, self.objs.items);
        return true;
    }

    // 要 LLVM 生成的模块（不是整个由自己的后端出的）才载：llvm-c 和中间层，目标在不在先报清楚（生成的工作线程各自建自己的 TargetMachine）
    fn load_llvm(self: *Builder) ?*const emit.Llvm {
        if (self.llvm_lib) |*l| return l;
        self.llvm_lib = emit.Llvm.open(self.a) catch |err| {
            io.eprintln($"error: can't load LLVM: {emit.failure_text(self.a, err)}");
            return null;
        };
        const api = &self.llvm_lib.!.api;
        target.init(api);
        const probe = target.machine(api, self.opts.target, self.cpu.name.ptr, self.opts.release) catch {
            io.eprintln($"error: no {self.opts.target.name()} target (CPU '{self.cpu.name}') in LLVM");
            return null;
        };
        api.dispose_target_machine(probe);
        return &self.llvm_lib.!;
    }

    // GPU：各模块的 bitcode 链成一个、出 .spv（gpu_link）；没有运行时、C、链接器
    fn gpu_output(self: *Builder) Result {
        const al = self.al();
        const opts = self.opts;
        const out_dir = if (is_absolute(opts.out_dir)) opts.out_dir else fmt.alloc_print(al, $"{(process.cwd(al) catch ".")}/{opts.out_dir}");
        const spv = if (opts.output.len != 0) opts.output else fmt.alloc_print(al, $"{out_dir}/bin/{self.kind}/{self.p.units.items[0].prefix}{self.suffix}{opts.target.exe_suffix()}"); // .spv、.hsaco
        if (self.llvm_lib == null) { // 目标文件是上次的（没载 LLVM）
            self.llvm_lib = emit.Llvm.open(self.a) catch |err| {
                io.eprintln($"error: can't load LLVM: {emit.failure_text(self.a, err)}");
                return .{ .ok = false };
            };
            target.init(&self.llvm_lib.!.api);
        }
        if (!gpu_link(self.a, al, &self.llvm_lib.!, opts, self.objs.items, spv)) return .{ .ok = false };
        return .{ .ok = true, .exe = mem.dupe(self.a, u8, spv) };
    }

    const Linked = enum { linked, failed, stale }; // stale：上次的目标文件被缓存清理删掉了，要从头再来

    // 包里的 C / C++、链接；Windows 的 ASan 的 DLL 拷到程序旁边（运行时都在 std 里，没有要编的 C）
    fn link_program(self: *Builder) Linked {
        const al = self.al();
        const opts = self.opts;
        self.tr.begin(al, "C sources", "");
        const name = self.p.units.items[0].prefix; // 入口模块的前缀（包里的是 包名.路径，散文件是文件名；同 C++ 的驱动）
        // 绝对路径：起它的时候不按 PATH 找、也不看当前目录怎么写
        const out = if (is_absolute(opts.out_dir)) opts.out_dir else fmt.alloc_print(al, $"{(process.cwd(al) catch ".")}/{opts.out_dir}");
        var link_args: RawList([]const u8) = .{};
        defer link_args.deinit(al);
        if (!c_side(al, self.tc, &self.p, &self.w, opts, out, self.obj_dir, &self.objs, &link_args)) return .failed;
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
            const script = fmt.alloc_print(al, $"{self.obj_dir}/link.ld");
            io.write_file(io.blocking(), script, bare.linker_script(al, opts.target, self.p.memory.items, self.p.interrupts.items)) catch {
                io.eprintln($"error: can't write {script}");
                return .failed;
            };
            bare.link_flags(al, script, self.cpu.flag, &link_args);
        }
        if (san_flag(opts.sanitize)) |f| link_args.push(al, f); // clang 驱动链上消毒器的运行时
        if (opts.profile and !profiler_objects(al, self.tc, opts.target, self.cpu, fmt.alloc_print(al, $"{self.cache_root}/{self.plat}tracy"), &self.objs, &link_args)) return .failed; // Tracy 的客户端
        if (self.fuzzing) fuzz.link_args(al, self.tc, &link_args); // ……和 libFuzzer（它带 main）
        if (opts.coverage) link_args.push(al, "-fprofile-instr-generate"); // ……和覆盖率的 profile 运行时
        if (opts.pgo_gen) link_args.push(al, "-fprofile-generate"); // PGO 的计数也是 profile 运行时写
        const exe_path = if (opts.output.len != 0) opts.output else fmt.alloc_print(al, $"{out}/bin/{self.kind}/{name}{self.suffix}{opts.target.exe_suffix()}");
        if (opts.hot) { // 热重载：符号都导出（补丁按名字链到这里、热重载的线程按名字找入口）；Windows 另出导入库给补丁链
            if (opts.target.is_windows()) {
                link_args.append_slice(al, &.{ "-Wl,--export-all-symbols", fmt.alloc_print(al, $"-Wl,--out-implib={exe_path}.a") });
            } else {
                link_args.push(al, "-rdynamic");
            }
        }
        // lld 认出 bitcode 自己做 ThinLTO；没改的模块不重新优化、生成，lld 自己清理（Mach-O 的 ld64.lld 照 ld64 的写法）
        if (self.thin) link_args.push(al, if (opts.target.os == .macos) fmt.alloc_print(al, $"-Wl,-cache_path_lto,{self.cache_root}/lto") else fmt.alloc_print(al, $"-Wl,--thinlto-cache-dir={self.cache_root}/lto"));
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
        // 自己的链接器：x86_64 的 Linux（ELF）、Windows（PE 和 PDB）上不链 C 库、没有别的链接参数（C 的库、ThinLTO、消毒器这些都会加参数）的程序；
        // 别的照旧 lld，--linker=lld 只用 lld
        const simple = !opts.lld_only and opts.target.arch == .x86_64 and opts.preload.len == 0 and !opts.hot;
        const plain = simple and link_args.items.len == 0 and self.p.nocrt;
        const own_elf = plain and opts.target.os == .linux and !opts.target.is_musl();
        const own_pe = plain and opts.target.is_windows();
        // 链 C 库的（直接调 C 库的、载动态库的、带 C 源码的）：自己的链接器动态链这台机器上的 libc.so.6、libm.so.6（不要开发包），
        // 包的 "libs"（-l）找得到共享库的一起链；别的链接参数（C++ 的运行时、静态库、ThinLTO……）照旧 lld。
        // C 的目标文件里有自己的链接器不认的（重定位、节）时它退回 lld
        const glibc = if (simple and !self.p.nocrt and opts.target.os == .linux and !opts.target.is_musl() and builtin.os == .linux) glibc_dynamic(al, link_args.items) else null;
        // Windows 上链 C 运行时的：mingw 的 crt2.o 这些、静态库照 clang 的驱动给 lld 的（mingw_libs）
        const mingw = if (simple and !self.p.nocrt and opts.target.is_windows()) mingw_libs(al, self.tc, link_args.items) else null;
        const own_link = own_elf or own_pe or glibc != null or mingw != null;
        var stamp_args: RawList([]const u8) = .{};
        defer stamp_args.deinit(al);
        stamp_args.append_slice(al, link_args.items);
        if (own_link) stamp_args.push(al, "<basalt-link>"); // 换了链接器要重链
        const stamp = link_stamp(al, self.tc, opts.target, self.cache.dir, self.objs.items, stamp_args.items, exe);
        var linked = same_link(al, exe, stamp);
        if (!linked and self.reused) {
            for o in self.objs.items {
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
            if (self.p.nocrt and opts.target.is_windows()) link_args.append_slice(al, &.{ "-nostdlib", "-lkernel32", "-lntdll", "-ladvapi32", "-luser32", "-lucrt", "-lmingwex", "-Wl,--undefined=__main", "-Wl,--undefined=bs_tls_directory", "-Wl,--undefined=strlen", "-Wl,--undefined=wcslen" });
            // Linux：静态链接，入口是 std/crt/start/start.linux.bsl 的 _start，C 库的那几样是 std/crt/linux/ 给的
            if (self.p.nocrt and !opts.target.is_windows()) link_args.append_slice(al, &.{ "-static", "-nostdlib", "-no-pie", "-Wl,--eh-frame-hdr" }); // 栈回溯按 .eh_frame_hdr 找 .eh_frame（-static 时 clang 不加）
            var tried = false;
            if (own_link) {
                var why: []const u8 = "";
                const pe_exe = if (exe.ends_with(".exe")) exe else fmt.alloc_print(al, $"{exe}.exe"); // 同 lld 那条路：-o 没带后缀的补上
                const pdb_path = io.path.absolute(al, fmt.alloc_print(al, $"{pe_exe[0 .. pe_exe.len - 4]}.pdb")) catch fmt.alloc_print(al, $"{pe_exe[0 .. pe_exe.len - 4]}.pdb"); // RSDS 里写全路径（同 lld）
                const dlls = if (own_pe) system_dlls(al) else &.{};
                const result = if (mingw) |m| pe_link.link(al, m.objects(al, self.objs.items), pe_exe, .{ .libs = m.libs, .pdb = pdb_path, .mingw = true }, &why)
                    else if (own_pe) pe_link.link(al, self.objs.items, pe_exe, .{ .libs = if (dlls.len == 0) windows_import_libs(al, self.tc) else &.{}, .dlls, .pdb = pdb_path }, &why)
                    else elf_link.link(al, self.objs.items, exe, if (glibc) |g| .{ .libs = g.libs, .archives = g.archives, .libc_start = true } else .{}, &why);
                if (result) |_| {
                    linked = true;
                } else |e| {
                    // 链 C 运行时、带 C 源码、库的是试着链：库找得不全、C 的目标文件认不了都退回 lld（真有错 lld 也会报）
                    const trying = !plain;
                    if (e != error.unsupported and !trying) {
                        io.eprintln($"error: linking failed: {why}");
                        tried = true;
                    } else if (process.env_var(al, "BASALT_LINK_VERBOSE") catch null != null) io.eprintln($"note: the self-hosted linker can't link this yet ({why}); using lld");
                }
            }
            if (opts.target.is_wasm()) { // wasm：wasm-ld 链（不经 clang 的驱动：llvm-mingw 的 clang 没编进 WebAssembly）
                linked = link_wasm(al, self.tc, opts.target, self.objs.items, exe, self.obj_dir, self.p.nocrt);
                tried = true;
            }
            if (!linked and !tried) linked = link(al, self.tc, opts.target, self.objs.items, link_args.items, exe, self.cache_root, self.ext(), self.p.nocrt);
            self.tr.end();
            if (linked) remember_link(al, exe, stamp);
        }
        if (!linked) return .failed;
        if (opts.target.is_windows() and opts.sanitize == 1) {
            // Windows 的 ASan 是动态库（它又用 llvm-mingw 的 libc++ / libunwind）：拷到 exe 旁边（只装了我们的工具链也能跑；同 C++ 的驱动）
            for dll in ([_][]const u8{ "libclang_rt.asan_dynamic-x86_64.dll", "libc++.dll", "libunwind.dll" }) {
                const to = io.path.sibling(al, exe, dll);
                if (io.exists(io.blocking(), to)) continue;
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

    // 链好的程序和要交回去的（模糊测试的块、热重载、覆盖率），从 a 分配
    fn result(self: *Builder) Result {
        const a = self.a;
        var r = Result{ .ok = true, .exe = mem.dupe(a, u8, self.exe), .remarks = sorted_remarks(a, self.remarks.list.items) };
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
    // embedded 交替存放路径和内容，资源变动也需要唤醒热重载。
    for x, i in w.embedded.items, [0..) {
        if (i % 2 == 0) watched.push(mem.dupe(a, u8, x));
    }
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

// 热重载的补丁：这次改了的函数（钩子留下来的模块）链成 DLL / .so；没有改了的函数时不出补丁（exe 是空的）
fn link_patch(a: mem.Allocator, al: mem.Allocator, tc: toolchain.Toolchain, objs: []const []const u8, opts: Options, ext: ?*const emit.Ext) Result {
    if (objs.len == 0) return .{ .ok = true };
    var extra = List([]const u8).init(al);
    defer extra.deinit();
    if (opts.target.is_windows()) {
        extra.append_slice(&.{ "-shared", fmt.alloc_print(al, $"{opts.base_exe}.a") }); // exe 的导入库（链 exe 时生成的）
    } else {
        extra.append_slice(&.{ "-shared", "-Wl,-Bsymbolic" }); // 补丁里定义了的绑定到自己，没定义的装的时候到 exe 里找
    }
    io.blocking().make_path(io.path.parent(opts.patch)) catch {};
    const cache_root = if (opts.cache_dir.len != 0) opts.cache_dir else fmt.alloc_print(al, $"{opts.out_dir}/cache");
    if (!link(al, tc, opts.target, objs, extra.items, opts.patch, cache_root, ext, false)) {
        io.eprintln("error: linking the patch failed");
        return .{ .ok = false };
    }
    return .{ .ok = true, .exe = mem.dupe(a, u8, opts.patch) };
}

// --coverage 的设置：哪些模块插计数、文件表（下标是模块的，绝对路径、斜杠统一成 /：写映射和出报告用同一个）、profraw 的路径
const Coverage = struct {
    units: []const bool = &.{},
    files: [][*:0]const u8 = &.{},
    profraw: [*:0]const u8 = "",
};

fn coverage_setup(al: mem.Allocator, p: *const load.Program, out_dir: []const u8, suffix: []const u8) Coverage {
    const units = mem.alloc(al, bool, p.units.items.len);
    const files = mem.alloc(al, [*:0]const u8, p.units.items.len);
    for u, i in p.units.items, [0..) {
        units[i] = !u.is_c and !p.packages.items[u.package].external; // std 不是根包时也算 external
        files[i] = c.dupe_z(al, cov_path(al, u.path)).ptr;
    }
    const raw = cov_path(al, fmt.alloc_print(al, $"{out_dir}/coverage/{p.units.items[0].prefix}{suffix}.profraw"));
    io.blocking().make_path(io.path.parent(raw)) catch {};
    return .{ .units, .files, .profraw = c.dupe_z(al, raw).ptr };
}

fn cov_path(al: mem.Allocator, path: []const u8) []const u8 {
    if (is_absolute(path)) return io.path.normalize(al, path).!;
    return io.path.normalize(al, fmt.alloc_print(al, $"{process.cwd(al) catch "."}/{path}")).!;
}

// PGO 的两头：插计数的 profraw 写到哪、用的 .profdata（都是以 0 结尾的绝对路径；空的是没开）
const Pgo = struct { raw: [*:0]const u8 = "", data: [*:0]const u8 = "" };

// --pgo-use 给的路径 → 用的 .profdata：.profdata 直接用；.profraw、放 .profraw 的文件夹（--pgo-gen 的 <out>/pgo）先合并成
// 旁边的 .profdata / 文件夹里的 merged.profdata（同 llvm-profdata merge，在进程里做）。报错时返回 null
fn pgo_profile(a: mem.Allocator, al: mem.Allocator, path: []const u8) ?[*:0]const u8 {
    var blk = io.blocking();
    const abs = cov_path(al, path);
    var inputs = List([*:0]const u8).init(al);
    defer inputs.deinit();
    var out = abs;
    if (io.is_dir(blk, abs)) {
        const entries = blk.read_dir(al, abs) catch &.{};
        for e in entries {
            if (!e.is_dir and e.name.ends_with(".profraw")) inputs.push(c.dupe_z(al, fmt.alloc_print(al, $"{abs}/{e.name}")).ptr);
        }
        out = fmt.alloc_print(al, $"{abs}/merged.profdata");
        if (inputs.items.len == 0) {
            if (io.exists(blk, out)) return c.dupe_z(al, out).ptr;
            io.eprintln($"error: --pgo-use: no .profraw in {abs} (run the program built with --pgo-gen first)");
            return null;
        }
    } else if (abs.ends_with(".profraw")) {
        inputs.push(c.dupe_z(al, abs).ptr);
        out = fmt.alloc_print(al, $"{abs[0 .. abs.len - ".profraw".len]}.profdata");
    } else {
        if (!io.exists(blk, abs)) {
            io.eprintln($"error: --pgo-use: no {abs}");
            return null;
        }
        return c.dupe_z(al, abs).ptr;
    }
    var l = emit.Llvm.open(a) catch |err| {
        io.eprintln($"error: --pgo-use: can't load LLVM: {emit.failure_text(a, err)}");
        return null;
    };
    defer l.deinit();
    const out_z = c.dupe_z(al, out);
    var why: ?[*:0]u8 = null;
    if (l.ext.pgo_merge(inputs.items.ptr, inputs.items.len, out_z.ptr, &why) != 0) {
        io.eprintln($"error: --pgo-use: {if (why) |w| c.span(w) else "merging the counts failed"}");
        l.ext.free(why);
        return null;
    }
    return out_z.ptr;
}

// 跑完插了计数的程序：合并计数、读回 exe 里的映射，按行报告（中间层；同 C++ 的 coverage_report）；出错时报告里写一行
pub fn coverage_report(a: mem.Allocator, r: Result) []u8 {
    var l = emit.Llvm.open(a) catch return mem.dupe(a, u8, "coverage report failed: can't load the compiler's library\n");
    defer l.deinit();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const files = mem.alloc(al, [*:0]const u8, r.cov_files.len);
    for f, i in r.cov_files, [0..) { files[i] = c.dupe_z(al, f).ptr; }
    var why: ?[*:0]u8 = null;
    const text = l.ext.coverage_report(c.dupe_z(al, r.exe).ptr, c.dupe_z(al, r.profraw).ptr, files.ptr, files.len, &why);
    defer {
        l.ext.free(why);
        l.ext.free(text);
    }
    if (text != null) return mem.dupe(a, u8, c.span(text));
    return fmt.alloc_print(a, $"coverage report failed: {if (why) |w| c.span(w) else "?"}\n");
}

// 目标文件按内容缓存（同 C++ 的 object_cache_key，build.md 第 4.3 节）：键是没优化的 IR（bitcode）+ 档、目标、编译器自己；
// 生成 IR 很快，慢的是优化和出目标文件；按 IR 算不用管依赖关系（别的模块改了签名，这个模块的 IR 自然就变了）
const Cache = struct {
    dir: []const u8,
    salt: []const u8, // 档、目标、编译器（大小和修改时间）
};

// 编译器自己：可执行文件的大小和修改时间（换了编译器缓存就不认）
fn compiler_stamp(al: mem.Allocator) []const u8 {
    const exe = (process.exe_path(al) catch null) ?? return "?";
    const st = io.blocking().stat(exe) catch return "?";
    return fmt.alloc_print(al, $"{st.size}:{st.modified_ns}");
}

// 几个模块同时生成（build.md 第 4.3 节）：工作线程各有自己的 LLVMContext（每个模块一个）、TargetMachine 和 arena，
// 从一个原子的下标里领模块，大的先领（最长任务先做：大模块最后才开始的话，别的线程早闲了还得等它）；检查完的 World 只读。
// 结果按模块的顺序排（链接的顺序和串行时一样，和领的先后无关）
const Work = struct {
    a: mem.Allocator,
    l: ?*const emit.Llvm = null, // llvm-c 和中间层（有模块要 LLVM 生成时才载，Builder.load_llvm）
    w: *World,
    opts: Options,
    cpu: platform.Cpu, // --cpu= 的档（resolve_cpu 定好的）
    thin: bool, // 出 ThinLTO 的 bitcode（release 档、不插桩）
    fuzz_target: ?*hir.Function, // basalt fuzz 的模糊测试块
    cov: *const Coverage, // --coverage
    pgo: Pgo = .{},
    obj_dir: []const u8,
    cache: Cache,
    remarks: ?*RemarkList = null, // 收优化备注：不用缓存，优化时装上收备注的处理
    remarks_only: bool = false, // 只为收备注优化一遍（S032 的查）：不出目标文件
    tr: Trace = .{}, // --time-trace
    next: u32 = 0,
    order: []const u32 = &.{}, // 领模块的先后：要生成的函数体大的在前
    failed: bool = false,
    results: []?[]const u8 = &.{}, // 每个模块的目标文件（从 a 分配）
    bir_logs: []RawList(u8) = &.{},
    own: bool = false, // 自己的后端（Options.own，且是 debug 档、x86_64 的 Linux / Windows）
    own_report: bool = false,
    own_objs: []?[]const u8 = &.{}, // 每个模块自己的后端出的目标文件（没有收得了的函数时是 null）
    own_counts: []u32 = &.{}, // 每个模块自己的后端收了的函数
    own_reasons: [][]const []const u8 = &.{}, // 每个模块退回 LLVM 的函数的原因（从 a 分配）
};

fn compile_all(work: *Work, objs: *RawList([]const u8), al: mem.Allocator, b: *Builder) bool {
    const a = work.a;
    const n = work.w.prog.units.items.len;
    const results = mem.alloc(al, ?[]const u8, n);
    for *r in results { r.* = null; }
    work.results = results;
    work.own_objs = mem.alloc(al, ?[]const u8, n);
    for *r in work.own_objs { r.* = null; }
    work.own_counts = mem.alloc(al, u32, n);
    for *r in work.own_counts { r.* = 0; }
    work.own_reasons = mem.alloc(al, []const []const u8, n);
    for *r in work.own_reasons { r.* = &.{}; }
    if (work.opts.bir) {
        work.bir_logs = mem.alloc(al, RawList(u8), n);
        for *log in work.bir_logs { log.* = .{}; }
    }
    const want = if (work.opts.dump_ir) 1 else if (work.opts.jobs != 0) work.opts.jobs as usize else #min(thread.cpu_count(), 16); // dump：按模块的先后打
    const count = #max(1, #min(want, n));
    work.order = take_order(al, work.w, n, count > 1);
    // 先整个模块交给自己的后端（不载 LLVM）；收不了的模块再载 LLVM、照旧生成
    if (whole_own(work)) {
        in_parallel(work, count, own_loop);
        const rest = mem.alloc(al, u32, work.order.len);
        var left: usize = 0;
        for k in work.order {
            if (results[k] != null) continue;
            rest[left] = k;
            left += 1;
        }
        work.order = rest[0..left];
        work.next = 0;
    }
    if (work.order.len != 0 and !#atomic_load(&work.failed, .acquire)) {
        work.l = b.load_llvm();
        if (work.l == null) return false;
        in_parallel(work, #min(count, work.order.len), work_loop);
    }
    defer {
        for r in results {
            if (r) |x| mem.free(a, x);
        }
        // 自己的后端：各模块的目标文件的路径、退回 LLVM 的原因（compile_module 从 a 分配）
        for r in work.own_objs {
            if (r) |x| mem.free(a, x);
        }
        for rs in work.own_reasons {
            for r in rs { mem.free(a, r); }
            if (rs.len != 0) mem.free(a, rs);
        }
    }
    for *log in work.bir_logs { io.print(log.items); }
    if (#atomic_load(&work.failed, .acquire)) return false;
    // 自己的后端出的目标文件紧跟在同一个模块的后面：链接的顺序和全走 LLVM 时一样（调试器按名字找函数时先找到排在前面的模块里的）
    for r, unit in results, [0..) {
        if (r.!.len != 0) objs.push(al, mem.dupe(al, u8, r.!)); // 空的：钩子不要这个模块（热重载的补丁里没有改了的函数）
        if (unit < work.own_objs.len) if (work.own_objs[unit]) |x| objs.push(al, mem.dupe(al, u8, x));
    }
    if (work.own and work.own_report) own_summary(work, al);
    return true;
}

// --backend=x64：收了几个函数、退回 LLVM 的几个，最常见的原因
const Reason = struct { why: []const u8, n: u32 };

fn own_summary(work: *Work, al: mem.Allocator) void {
    var counts = HashMap([]const u8, u32){};
    defer counts.deinit(al);
    var taken: u32 = 0;
    var fallback: u32 = 0;
    for k in work.own_counts { taken += k; }
    for rs in work.own_reasons {
        for r in rs {
            fallback += 1;
            const n = counts.get(r) ?? 0;
            counts.put(al, r, n + 1);
        }
    }
    var top = List(Reason).init(al);
    defer top.deinit();
    var it = counts.iter();
    while (it.next()) |e| top.push(.{ .why = e.key, .n = e.value });
    top.items.sort_by(|x, y| => x.n > y.n);
    var text = List(u8).init(al);
    defer text.deinit();
    for e, i in top.items, [0..) {
        if (i == 8) break;
        text.append_slice(fmt.alloc_print(al, $" {e.why} ×{e.n};"));
    }
    io.eprintln($"x64: {taken} functions by the own backend, {fallback} by LLVM;{text.items}");
}

// 领模块的先后：一个线程时照模块的顺序；几个线程时按要生成的函数体（源码的长度，泛型实例各算一份）从大到小，一样大的照模块的顺序
const Ranked = struct { weight: u64, unit: u32 };

fn take_order(al: mem.Allocator, w: *const World, n: usize, by_size: bool) []u32 {
    const order = mem.alloc(al, u32, n);
    for *k, i in order, [0..) { k.* = i as u32; }
    if (!by_size) return order;
    const ranked = mem.alloc(al, Ranked, n);
    for *r, i in ranked, [0..) { r.* = .{ .weight = 0, .unit = i as u32 }; }
    for f in w.functions.items {
        const body = f.decl.body ?? continue;
        const u = hir.emit_unit(f);
        if (u < n) ranked[u].weight += body.span.end - body.span.begin;
    }
    ranked.sort_by(|x, y| => x.weight > y.weight or (x.weight == y.weight and x.unit < y.unit));
    for *k, r in order, ranked { k.* = r.unit; }
    return order;
}

// 起 count - 1 个线程和这个线程一起跑 loop（起不了就少几个）
fn in_parallel(work: *Work, count: usize, loop: *fn (*Work) void) void {
    var threads = List(thread.Thread(void)).init(work.a);
    defer threads.deinit();
    for _ in [1..count) {
        const t = thread.spawn(work.a, .{ .name = "codegen" }, loop, .{work}) catch break;
        threads.push(t);
    }
    loop(work);
    for *t in threads.items { t.join(); }
}

// 第一遍：每个模块整个交给自己的后端（own_module），收了的记进 results
fn own_loop(work: *Work) void {
    const own = if (work.tr.ext) |x| x.time_trace_begin(500, "basalt") == 1 else false; // 新起的线程各记各的，结束时交给主线程的
    while (true) {
        const i = #atomic_rmw(&work.next, .add, 1, .relaxed);
        if (i >= work.order.len or #atomic_load(&work.failed, .acquire)) break;
        const k = work.order[i];
        var arena = mem.Arena.init(work.a);
        const al = arena.allocator();
        work.tr.begin(al, "module", work.w.prog.units.items[k].prefix);
        if (own_module(work, al, k)) |xo| work.results[k] = mem.dupe(work.a, u8, xo);
        work.tr.end();
        arena.deinit();
    }
    if (own) work.tr.ext.!.time_trace_thread_end();
}

fn work_loop(work: *Work) void {
    const own = if (work.tr.ext) |x| x.time_trace_begin(500, "basalt") == 1 else false; // 新起的线程各记各的，结束时交给主线程的
    const api = &work.l.!.api;
    const tm = target.machine(api, work.opts.target, work.cpu.name.ptr, work.opts.release) catch {
        #atomic_store(&work.failed, true, .release);
        if (own) work.tr.ext.!.time_trace_thread_end();
        return;
    };
    while (true) {
        const i = #atomic_rmw(&work.next, .add, 1, .relaxed);
        if (i >= work.order.len or #atomic_load(&work.failed, .acquire)) break;
        const k = work.order[i];
        var arena = mem.Arena.init(work.a);
        const al = arena.allocator();
        const obj = fmt.alloc_print(al, $"{work.obj_dir}/{work.w.prog.units.items[k].prefix}.o");
        work.tr.begin(al, "module", work.w.prog.units.items[k].prefix);
        if (compile_module(work, al, tm, k, obj)) |got| {
            work.results[k] = mem.dupe(work.a, u8, got);
        } else {
            #atomic_store(&work.failed, true, .release);
        }
        work.tr.end();
        arena.deinit();
    }
    api.dispose_target_machine(tm);
    if (own) work.tr.ext.!.time_trace_thread_end();
}

// debug 档的模块整个交给自己的后端（x64/unit.bsl），不建 LLVM 模块：要 LLVM 那边的东西（插桩、覆盖率、PGO、热重载、看 IR / BIR、模糊测试、
// 二分查错的 BASALT_X64_ONLY / SKIP）时不走这条
fn whole_own(work: *const Work) bool {
    const opts = work.opts;
    if (!work.own or opts.emit_llvm or opts.bir or opts.coverage or opts.pgo_gen or c.span(work.pgo.data).len != 0 or opts.hot or opts.dump_ir or opts.o2_again) return false;
    if (opts.on_module != null or work.remarks != null or work.fuzz_target != null or opts.sanitize != 0) return false;
    const al = work.a;
    return (process.env_var(al, "BASALT_X64_ONLY") catch null) == null and (process.env_var(al, "BASALT_X64_SKIP") catch null) == null;
}

// 自己的后端出整个模块的目标文件：收不了的（原因在 BASALT_X64_LIST=1 时打出来）给 null，照旧走 LLVM（按函数混用）
fn own_module(work: *const Work, al: mem.Allocator, unit: u32) ?[]const u8 {
    const opts = work.opts;
    const path = work.w.prog.units.items[unit].path;
    var xarena = mem.Arena.init(work.a);
    defer xarena.deinit();
    var xmod = mcobject.Module.init(&xarena, own_machine(opts.target), opts.target.os == .windows);
    var count: u32 = 0;
    var why: []const u8 = "";
    work.tr.begin(al, "emit x64", "");
    const done = mcunit.emit(&xarena, work.w, unit, .{ .checks = !opts.release, .debug = true, .platform = opts.target, .cpu = work.cpu, .benches = opts.benches, .optimize = opts.release }, &xmod, own_backend_of(opts.target), &count, &why);
    work.tr.end();
    done catch {
        if ((process.env_var(al, "BASALT_X64_LIST") catch null) != null) io.eprintln(fmt.alloc_print(al, $"x64-module: {path}: {why}"));
        return null;
    };
    work.own_counts[unit] = count;
    const xo = fmt.alloc_print(al, $"{work.obj_dir}/{work.w.prog.units.items[unit].prefix}.own.o");
    io.write_atomic(io.blocking(), al, xo, xmod.write()) catch {
        io.eprintln($"error: can't write {xo}");
        return null;
    };
    return xo;
}

// 自己的后端（toolchain.md 第 3 节的 ⑤⑧）：x86_64 的 Linux、Windows 上 debug、release 档都默认走它（release 档在 BIR 上内联、
// 跳转穿透、公共子表达式消除；--backend=llvm 换成 LLVM 的 O2 + ThinLTO，留作对拍和性能的参照）；
// 插桩的（覆盖率、消毒器、模糊测试、PGO）、热重载、再过一遍 O2 的自查、要 LLVM 的优化备注的（--remarks、LSP 的提示）、要看 LLVM 那条路的 IR 的（--emit-llvm、--bir、basalt dump llvm）都要 LLVM 生成全部的函数
// 有自己的后端的目标：x86_64 的 Linux、Windows；AArch64 的 Linux 还在做（plan ⑨），设了 BASALT_A64 才开
fn own_target(t: platform.Target) bool {
    if (t.arch == .x86_64) return t.os == .linux or t.os == .windows;
    if (t.arch == .aarch64 and t.os == .linux) {
        const v = (process.env_var(mem.c_allocator(), "BASALT_A64") catch null) ?? return false;
        mem.free(mem.c_allocator(), v);
        return true;
    }
    return false;
}

// 这个目标的后端、目标文件的机器
fn own_backend_of(t: platform.Target) Backend {
    return if (t.arch == .aarch64) a64backend.backend() else x64backend.backend();
}

fn own_machine(t: platform.Target) Machine {
    return if (t.arch == .aarch64) .aarch64 else .x86_64;
}

fn own_backend(opts: Options) bool {
    if (opts.target.arch == .aarch64 and opts.release) return false; // AArch64 的还在做（plan ⑨）：release 档按函数混用时 export_all 留下别的系统的死函数，先只开 debug 档
    return opts.own and !opts.pgo_gen and opts.pgo_use.len == 0 and !opts.o2_again and !opts.remarks and own_target(opts.target) and !opts.hot and !opts.coverage and opts.sanitize == 0 and opts.fuzz == null and !opts.emit_llvm and !opts.bir and !opts.dump_ir;
}

// 一个模块：生成、校验，缓存里有就用缓存的目标文件，没有再优化、出目标文件、放进缓存（各自的 LLVMContext）；给出要链的目标文件。
// obj：--emit-llvm 时 IR 写在它旁边（这时不用缓存：要的是优化完的 IR）
fn compile_module(work: *const Work, al: mem.Allocator, tm: *llvm.TargetMachine, unit: u32, obj: []const u8) ?[]const u8 {
    const a = work.a;
    const api = &work.l.!.api;
    const w = work.w;
    const opts = work.opts;
    const ctx = api.context_create();
    defer api.context_dispose(ctx);
    const path = w.prog.units.items[unit].path;
    const name_z = c.dupe_z(a, path);
    defer c.free_z(a, name_z);
    const m = api.module_create_with_name_in_context(name_z.ptr, ctx);
    defer api.dispose_module(m);
    target.prepare(api, m, tm);
    const td = api.create_target_data_layout(tm);
    defer api.dispose_target_data(td);
    const gpu = opts.target.is_gpu(); // GPU：不做运行时检查（没地方报）、先不出调试信息
    // 自己的后端：收得了的函数机器码进 xmod，LLVM 那边只留声明（emit.define）
    var xarena = mem.Arena.init(a);
    defer xarena.deinit();
    var xmod = mcobject.Module.init(&xarena, own_machine(opts.target), opts.target.os == .windows);
    var e = emit.Emitter.init(api, a, w, m, td, .{ .bir = if (opts.bir) &work.bir_logs[unit] else null, .checks = !opts.release and !gpu, .debug_info = !gpu, .sanitize = opts.sanitize, .fuzz_target = work.fuzz_target, .coverage = work.cov.units, .hot = opts.hot, .benches = opts.benches, .platform = opts.target, .cpu = work.cpu, .own = if (work.own) &xmod else null, .backend = if (work.own) own_backend_of(opts.target) else null, .export_all = work.own and opts.release });
    defer e.deinit();
    work.tr.begin(al, "emit IR", "");
    e.emit_unit(unit);
    work.tr.end();
    if (work.own) e.finish_own(&xmod);
    if (work.own) {
        work.own_counts[unit] = e.own_count;
        const reasons = mem.alloc(a, []const u8, e.own_reasons.items.len);
        for r, i in e.own_reasons.items, [0..) { reasons[i] = mem.dupe(a, u8, r); }
        work.own_reasons[unit] = reasons;
        if (!xmod.empty()) {
            const xo = fmt.alloc_print(a, $"{work.obj_dir}/{w.prog.units.items[unit].prefix}.own.o");
            io.write_atomic(io.blocking(), al, xo, xmod.write()) catch {
                io.eprintln($"error: can't write {xo}");
                return null;
            };
            work.own_objs[unit] = xo;
        }
    }
    if (e.off_target.items.len != 0 or e.unsupported.items.len != 0) {
        for u in e.off_target.items { io.eprintln($"error[S033]: {path}: {u} (the target is {opts.target.name()})"); }
        for u in e.unsupported.items { io.eprintln($"error: {path}: the self-hosted backend can't generate this yet: {u}"); }
        return null;
    }
    // --coverage：插了计数的函数写成覆盖映射、计数降成计数器（中间层；同 C++ 版在管线开头做）
    if (opts.coverage) work.l.!.ext.coverage(m, e.cov_fns.items.ptr, e.cov_fns.items.len, work.cov.files.ptr, work.cov.files.len, work.cov.profraw);
    // PGO：插计数、按数据标权重都在优化以前、同一份没优化的 IR 上（函数的 CFG 校验和两次对得上）；缓存的键在这以后算
    if (opts.pgo_gen) work.l.!.ext.pgo_generate(m, work.pgo.raw);
    if (c.span(work.pgo.data).len != 0) work.l.!.ext.pgo_use(m, work.pgo.data);
    // 钩子要的是每次优化完的模块（热重载）：不用缓存，目标文件写在 obj
    const fresh = opts.on_module != null or work.remarks != null or opts.o2_again or opts.dump_ir; // 要的是这次优化的过程：不用缓存
    const cached = if (fresh) obj else fmt.alloc_print(al, $"{work.cache.dir}/{cache_key(al, api, m, work.cache.salt)}.o");
    if (!opts.emit_llvm and !fresh and io.exists(io.blocking(), cached)) {
        io.blocking().touch(cached) catch {}; // 用到了：清理时按最近用到的算
        return cached;
    }
    // 校验 IR 放在查缓存后面：键按 IR 的内容算，命中的就是以前校验过、编过的那份（2026-12-13 量过：selfhost 热的构建里校验占 0.5 s）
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
    const instrument = if (work.fuzz_target != null) work.l.!.ext.fuzzer_coverage else null;
    if (gpu) { // GPU：优化、出码在最后链成一个模块以后（gpu_link）；这里存没优化的 bitcode
        const bc = target.take_buffer(api, a, api.write_bitcode_to_memory_buffer(m)) catch {
            io.eprintln($"error: {path}: writing bitcode failed");
            return null;
        };
        defer mem.free(a, bc);
        io.write_atomic(io.blocking(), al, cached, bc) catch {
            if (io.exists(io.blocking(), cached)) return cached;
            io.eprintln($"error: can't write {cached}");
            return null;
        };
        return cached;
    }
    // LLVM 报的错（后端、内联汇编）当这个模块的错：经 io 打出来（常驻进程转给客户端），这个模块不出目标文件
    var diag = LlvmDiag{ .path, .remarks = work.remarks };
    work.l.!.ext.diagnostics(m, if (work.remarks != null) on_remark else null, on_llvm_error, &diag);
    defer work.l.!.ext.diagnostics(m, null, null, null); // 不再引用 diag
    // 不进 ThinLTO 的模块（load.Unit.native）出本机的目标文件
    const thin = work.thin and !w.prog.units.items[unit].native;
    const optimized = target.optimize(api, m, tm, .{ .release = opts.release, .thin_lto = thin, .sanitize = opts.sanitize, .instrument });
    optimized catch {
        io.eprintln($"error: {path}: the optimizer failed");
        return null;
    };
    if (diag.errors != 0) return null;
    if (work.remarks_only) return "";
    if (opts.dump_ir) {
        const text = api.print_module_to_string(m) ?? return "";
        if (w.prog.units.items.len > 1) io.println($"; ---- module {w.prog.units.items[unit].prefix}");
        io.print(c.span(text));
        api.dispose_message(text);
        return "";
    }
    if (opts.o2_again and opts.release) {
        const shrunk = target.o2_again(api, al, m, tm);
        if (shrunk.len != 0) {
            io.eprintln($"error: o2-again: a second -O2 still shrinks {w.prog.units.items[unit].prefix}:\n{shrunk}");
            return null;
        }
    }
    if (opts.hot) target.expose_hot(api, m);
    if (opts.on_module) |h| {
        if (!h.f(h.ctx, unit, work.l.!, m)) return ""; // 这个模块不出目标文件
    }
    if (!thin and (opts.target.os == .linux or opts.target.os == .android)) {
        target.elf_init_arrays(api, m) catch {
            io.eprintln($"error: {path}: emitting ELF initialization arrays failed");
            return null;
        };
    }
    if (opts.emit_llvm) write_ll(a, api, m, obj);
    // ThinLTO：“目标文件”是带摘要的 bitcode，后端在链接时（lld）
    work.tr.begin(al, "emit object", "");
    const bytes = (if (thin) target.take_buffer(api, a, work.l.!.ext.thin_bitcode(m)) else target.emit_object(api, a, m, tm)) catch {
        io.eprintln($"error: {path}: emitting the object file failed");
        work.tr.end();
        return null;
    };
    defer work.tr.end();
    defer mem.free(a, bytes);
    if (diag.errors != 0) return null;
    io.write_atomic(io.blocking(), al, cached, bytes) catch { // 同目录写临时文件再换掉：几个构建同时跑也读不到写了一半的
        // 换不上：别的构建同时放了同样的内容（键按内容算），它正被链接器打开着（Windows 上换不掉打开着的文件）——用那份
        if (opts.on_module == null and io.exists(io.blocking(), cached)) return cached;
        io.eprintln($"error: can't write {cached}");
        return null;
    };
    return cached;
}

// GPU（syntax.md 第 19.2 节）：各模块的 bitcode 在进程里链成一个模块（SPIR-V 没有链接器的说法）；入口（带 hlsl.shader 的）以外的函数、
// 全局变量改成内部的，函数标 alwaysinline（去掉 noinline / optnone）；跑 O2——Vulkan 的逻辑寻址要句柄、指针都是 SSA，
// 内联、SROA 以后 SPIR-V 的后端才收得下（存储缓冲的句柄当参数传给别的函数时后端会崩，2026-12-14 试过）；出 .spv
fn gpu_link(a: mem.Allocator, al: mem.Allocator, lib: *emit.Llvm, opts: Options, objs: []const []const u8, spv: []const u8) bool {
    const api = &lib.api;
    const ctx = api.context_create();
    defer api.context_dispose(ctx);
    var dest: ?*llvm.Module = null;
    defer {
        if (dest) |m| api.dispose_module(m);
    }
    for o in objs {
        const bytes = io.read_file(io.blocking(), al, o) catch {
            io.eprintln($"error: can't read {o}");
            return false;
        };
        const buf = api.create_memory_buffer_with_memory_range_copy(bytes.ptr, bytes.len, "module");
        var m: ?*llvm.Module = null;
        if (api.parse_bitcode_in_context2(ctx, buf, &m) != 0 or m == null) {
            io.eprintln($"error: {o}: can't read the bitcode (a compiler bug)");
            api.dispose_memory_buffer(buf);
            return false;
        }
        if (dest == null) {
            dest = m;
        } else if (api.link_modules2(dest, m) != 0) { // 链完 m 就没了
            io.eprintln($"error: linking the GPU modules failed (a compiler bug)");
            api.dispose_memory_buffer(buf);
            return false;
        }
        api.dispose_memory_buffer(buf);
    }
    const m = dest ?? return false;
    const inline_kind = api.get_enum_attribute_kind_for_name("alwaysinline", 12);
    const noinline_kind = api.get_enum_attribute_kind_for_name("noinline", 8);
    const optnone_kind = api.get_enum_attribute_kind_for_name("optnone", 7);
    const fn_index: u32 = 0xFFFF_FFFF; // LLVMAttributeFunctionIndex
    var f = api.get_first_function(m);
    while (f) |fx| : (f = api.get_next_function(fx)) {
        if (api.is_declaration(fx) != 0) continue;
        if (api.get_string_attribute_at_index(fx, fn_index, "hlsl.shader", 11) != null) continue; // 入口
        if (api.get_function_call_conv(fx) == 91) continue; // AMD 的入口（amdgpu_kernel）
        api.set_linkage(fx, .internal);
        api.remove_enum_attribute_at_index(fx, fn_index, noinline_kind);
        api.remove_enum_attribute_at_index(fx, fn_index, optnone_kind);
        api.add_attribute_at_index(fx, fn_index, api.create_enum_attribute(ctx, inline_kind, 0));
    }
    var g = api.get_first_global(m);
    while (g) |gx| : (g = api.get_next_global(gx)) {
        if (api.is_declaration(gx) == 0) api.set_linkage(gx, .internal);
    }
    const amd = opts.target.arch == .amdgcn;
    const cpu: [*:0]const u8 = if (amd and opts.cpu.len != 0) c.dupe_z(al, opts.cpu).ptr else if (amd) opts.target.cpu() else ""; // AMD：gfx 号
    const tm = target.machine(api, opts.target, cpu, true) catch {
        io.eprintln($"error: no {opts.target.name()} target in LLVM (Windows needs the libLLVM with every target: .github/workflows/llvm-libs.yml)");
        return false;
    };
    target.optimize(api, m, tm, .{ .release = true, .thin_lto = false, .sanitize = 0, .instrument = null }) catch {
        io.eprintln($"error: the optimizer failed on the GPU module");
        return false;
    };
    defer api.dispose_target_machine(tm);
    var why: ?[*:0]u8 = null;
    const bad = api.verify_module(m, .return_status, &why) != 0;
    if (why) |x| {
        if (bad) io.eprintln($"error: invalid GPU IR (a compiler bug): {c.span(x)}");
        api.dispose_message(x);
    }
    if (bad) return false;
    if (opts.emit_llvm) write_ll(a, api, m, spv);
    const raw = target.emit_object(api, a, m, tm) catch {
        io.eprintln($"error: emitting the GPU code failed");
        return false;
    };
    defer mem.free(a, raw);
    if (amd) return amd_code_object(al, raw, spv);
    const bytes = spirv.trim_interfaces(a, raw);
    defer mem.free(a, bytes);
    io.blocking().make_path(io.path.parent(spv)) catch {};
    io.write_atomic(io.blocking(), al, spv, bytes) catch {
        io.eprintln($"error: can't write {spv}");
        return false;
    };
    return true;
}

// AMD 的 GPU：LLVM 出的是可重定位的 ELF，ld.lld -shared 链成 HSA 的代码对象（.hsaco：HIP 的 hipModuleLoad 认的，同 clang --offload-arch）
fn amd_code_object(al: mem.Allocator, obj: []const u8, out: []const u8) bool {
    const cc = toolchain.binary(al, toolchain.install_dir(al), "clang") ?? {
        io.eprintln($"error: linking the AMD GPU code object needs {no_clang}");
        return false;
    };
    const tmp = fmt.alloc_print(al, $"{out}.o");
    io.blocking().make_path(io.path.parent(out)) catch {};
    io.write_atomic(io.blocking(), al, tmp, obj) catch {
        io.eprintln($"error: can't write {tmp}");
        return false;
    };
    defer io.blocking().delete(tmp) catch {};
    const lld = fmt.alloc_print(al, $"{io.path.parent(cc.path)}/ld.lld{io.path.exe_suffix}");
    return run_tool(al, &.{ lld, "-shared", "--no-undefined", "-o", out, tmp }, "linking the AMD GPU code object (ld.lld)");
}

// @vectorize(.require)（release 档）：有这种循环的模块照“一个模块一个目标文件”的管线另外优化一遍（不出目标文件，只为收向量化的备注；
// ThinLTO 的构建在链接时才向量化，那时拿不到备注），这个位置要有“向量化了”的备注，没有的报 S032、附上 LLVM 说的原因（同 C++ 版）
fn vector_check(work: *const Work, al: mem.Allocator) bool {
    const w = work.w;
    var rs = RemarkList{ .a = al, .only = "loop-vectorize" };
    var vw = work.*;
    vw.thin = false;
    vw.remarks = &rs;
    vw.remarks_only = true;
    // 额外的向量化检查复用同一生成路径，诊断只输出主构建的一份。
    for *log in vw.bir_logs { log.clear(); }
    vw.opts.on_module = null;
    vw.opts.emit_llvm = false;
    const api = &work.l.!.api;
    const tm = target.machine(api, work.opts.target, work.cpu.name.ptr, true) catch return false;
    defer api.dispose_target_machine(tm);
    var done_units = List(u32).init(al);
    defer done_units.deinit();
    for s in w.vectorize_required.items {
        if (done_units.items.contains(s.unit)) continue;
        done_units.push(s.unit);
        if (compile_module(&vw, al, tm, s.unit, "") == null) return false;
    }
    var bad = false;
    for s in w.vectorize_required.items {
        const u = w.prog.units.items[s.unit];
        const lines = LineIndex.init(al, u.text);
        const line = lines.line_of(s.begin);
        const col = lines.col_of(s.begin);
        var done = false;
        var missed = false;
        var why = List([]const u8).init(al);
        for r in rs.list.items { // 做成了的备注在循环的位置；原因常在循环里那条指令的位置（同一行）
            if (r.line != line or io.path.absolute(al, r.file).! != u.key) continue;
            if (r.kind == 0 and r.col == col) done = true;
            if (r.kind == 1 and r.col == col) missed = true;
            if (r.kind != 0 and !r.message.starts_with("loop not vectorized (Force") and r.message != "loop not vectorized" and !why.items.contains(r.message)) why.push(r.message);
        }
        if (done or !missed) { why.deinit(); continue; }; // 没有备注：循环整个算掉了、展开没了、函数内联后删了——没有要向量化的循环，不算错
        bad = true;
        var reasons = List(u8).init(al);
        for x in why.items { reasons.append_slice(fmt.alloc_print(al, $"\n  {x}")); }
        io.eprintln($"{u.path}:{line}:{col}: error[S032]: '@vectorize(.require)': this loop wasn't vectorized{reasons.items}");
        reasons.deinit();
        why.deinit();
    }
    return !bad;
}

// --time-trace 的一段（ext 是空的时候什么都不做）
const Trace = struct {
    ext: ?*const emit.Ext = null,

    fn begin(self: Trace, al: mem.Allocator, name: [:0]const u8, detail: []const u8) void {
        const x = self.ext ?? return;
        x.time_trace_scope_begin(name.ptr, (c.dupe_z(al, detail)).ptr);
    }

    fn end(self: Trace) void {
        if (self.ext) |x| x.time_trace_scope_end();
    }
};

// 所有线程记的写成 <out_dir>/time-trace.json（同 C++ 版的说法）
fn write_trace(al: mem.Allocator, x: *const emit.Ext, out_dir: []const u8) void {
    io.blocking().make_path(out_dir) catch {};
    const file = fmt.alloc_print(al, $"{out_dir}/time-trace.json");
    if (x.time_trace_write((c.dupe_z(al, file)).ptr) == 0) {
        io.eprintln($"time trace: {file} (open it in https://ui.perfetto.dev or chrome://tracing)");
    } else {
        io.eprintln($"error: writing {file} failed");
    }
}

// 清理缓存（同 C++ 用的 LLVM pruneCache 的默认策略）：最多二十分钟清一次（目录里的 prune.stamp 记着上次），
// 删掉一个星期没用到的（用到时 touch 过）
// 缓存的目标文件至多留这么多（自己定的，同 ccache 的 max_size：编译器自己一改，所有模块的键都变，旧的一夜之间就是几万个；
// 一个文件夹里文件太多时 Windows 上建文件、找文件都慢下来——CI 的工作树一天跑十几遍，攒到五万多个，用例那一步从两分钟拖到四十多分钟）
const cache_max_files: usize = 20000;
const cache_max_bytes: u64 = 4 << 30;

const CacheFile = struct { path: []const u8, modified: i64, size: u64 };

// 至多二十分钟清一次：一周没用过的删掉；还超过上面的个数、大小时从最旧的删起
fn prune_cache(al: mem.Allocator, dir: []const u8) void {
    var fs = io.blocking();
    const stamp = fmt.alloc_print(al, $"{dir}/prune.stamp");
    const now = time.DateTime.now_utc().to_unix() * 1000000000; // 和文件的修改时间一样是 Unix 时间（纳秒）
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
        if (e.is_dir or !e.name.ends_with(".o")) continue;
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
fn cache_key(al: mem.Allocator, api: *const llvm.Api, m: *llvm.Module, salt: []const u8) []const u8 {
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
fn write_ll(a: mem.Allocator, api: *const llvm.Api, m: *llvm.Module, obj: []const u8) void {
    const name = fmt.alloc_print(a, $"{obj[0 .. ^2]}.ll");
    const ll = c.dupe_z(a, name);
    var err: ?[*:0]u8 = null;
    if (api.print_module_to_file(m, ll.ptr, &err) != 0) io.eprintln($"warning: can't write {name}");
    if (err) |x| api.dispose_message(x);
    c.free_z(a, ll);
    mem.free(a, name);
}

// --profile：Tracy 的客户端（runtime/third_party/tracy，C++；同 C++ 版的 profiler_objects），比目标文件新才重编。
// TRACY_TIMER_FALLBACK：CPU 没有 invariant TSC（WSL 这类虚拟机）时换慢一点的计时器；TRACY_FIBERS：有栈协程切换时报纤程
fn profiler_objects(al: mem.Allocator, tc: toolchain.Toolchain, t: platform.Target, cpu: platform.Cpu, dir: []const u8, out: *RawList([]const u8), link_args: *RawList([]const u8)) bool {
    const src = fmt.alloc_print(al, $"{tc.runtime}/third_party/tracy/TracyClient.cpp");
    const obj = fmt.alloc_print(al, $"{dir}/TracyClient.o");
    var blk = io.blocking();
    blk.make_path(dir) catch {};
    const src_t = (blk.stat(src) catch {
        io.eprintln($"error: can't read {src}");
        return false;
    }).modified_ns;
    const fresh = if (blk.stat(obj)) |st| st.modified_ns >= src_t else |_| false;
    if (!fresh) {
        var argv: RawList([]const u8) = .{};
        defer argv.deinit(al);
        argv.append_slice(al, &.{ tc.clang, "-std=gnu++20", "-O2", "-g", "-w", "-DTRACY_ENABLE", "-DTRACY_TIMER_FALLBACK", "-DTRACY_FIBERS" });
        target_args(al, tc, t, cpu, &argv);
        argv.push(al, fmt.alloc_print(al, $"-I{tc.runtime}/third_party/tracy"));
        if (!compile_into(al, &argv, src, obj, "compiling Tracy's client")) return false;
    }
    out.push(al, obj);
    // Tracy 是 C++：按 C++ 链、运行时静态链进去；它要的系统库
    link_args.append_slice(al, cxx_link_args(t));
    if (t.is_windows()) {
        link_args.append_slice(al, &.{ "-lws2_32", "-ldbghelp", "-ladvapi32", "-luser32", "-lsecur32" }); // DbgHelp：Tracy 的调用栈
    } else {
        link_args.append_slice(al, &.{ "-lpthread", "-ldl" });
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

// --objects：目标文件拷出去（前面加序号：缓存里的名字是内容的哈希，次序照链接的次序）
fn copy_objects(al: mem.Allocator, objs: []const []const u8, dir: []const u8) bool {
    var blk = io.blocking();
    blk.make_path(dir) catch {};
    for o, i in objs, [0..) {
        const bytes = io.read_file(blk, al, o) catch {
            io.eprintln($"error: can't read {o}");
            return false;
        };
        const to = fmt.alloc_print(al, $"{dir}/{i:03}.o");
        io.write_file(blk, to, bytes) catch {
            io.eprintln($"error: can't write {to}");
            return false;
        };
    }
    io.println($"{objs.len} object file{if (objs.len == 1) "" else "s"} in {dir}");
    return true;
}

// 安卓：编 C、链接用 NDK 自带的 clang（它带 Bionic 的 sysroot 和安卓版的 compiler-rt，我们的 LLVM 包里没有）。
// NDK 照 ANDROID_NDK_HOME、ANDROID_NDK_LATEST_HOME（GitHub 的 Linux 机器上预装的那份）、ANDROID_NDK_ROOT 找
fn android_clang(al: mem.Allocator) ?[]const u8 {
    const host = if (builtin.os == .windows) "windows-x86_64" else if (builtin.os == .macos) "darwin-x86_64" else "linux-x86_64";
    for v in ([_][]const u8{ "ANDROID_NDK_HOME", "ANDROID_NDK_LATEST_HOME", "ANDROID_NDK_ROOT" }) {
        const ndk = (process.env_var(al, v) catch null) ?? continue;
        if (ndk.len == 0) continue;
        const exe = fmt.alloc_print(al, $"{ndk}/toolchains/llvm/prebuilt/{host}/bin/clang{io.path.exe_suffix}");
        if (io.exists(io.blocking(), exe)) return exe;
    }
    return null;
}

// --cpu= 的档：空的是目标的默认档；native 问 LLVM 这台机器的 CPU 名字和特性（只对宿主）；记下来，几个构建同时跑也只问一次
var native_cpu: ?platform.Cpu = null;

pub fn resolve_cpu(a: mem.Allocator, opts: Options) ?platform.Cpu {
    if (opts.cpu.len == 0) return platform.default_cpu(opts.target);
    if (opts.cpu != "native") return platform.cpu_of(opts.target, opts.cpu);
    if (!opts.target.eql(platform.host)) {
        io.eprintln($"error: --cpu=native is this machine's CPU; the target is {opts.target.name()}");
        return null;
    }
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
    const n = platform.host_cpu(opts.target, mem.dupe(heap.gpa(), u8, c.span(name)), mem.dupe(heap.gpa(), u8, c.span(feats)));
    native_cpu = n;
    return n;
}

// 按 C++ 链：C++ 的运行时静态链进去（产物只依赖系统的 C 运行时）；macOS 的 libc++ 是系统库，照常动态链（clang 在那里不认 -static-libgcc）
fn cxx_link_args(t: platform.Target) []const []const u8 {
    if (t.os == .macos) return &.{"--driver-mode=g++"};
    return &.{ "--driver-mode=g++", "-static-libstdc++", "-static-libgcc" };
}

// clang 编 C / C++ 时按目标给的参数：三元组、指令集的基线、调试信息的格式（Windows 出 CodeView）/ 位置无关（Linux）
fn target_args(al: mem.Allocator, tc: toolchain.Toolchain, t: platform.Target, cpu: platform.Cpu, argv: *RawList([]const u8)) void {
    argv.append_slice(al, &.{ fmt.alloc_print(al, $"--target={c.span(t.triple())}"), cpu.flag, t.c_flag() });
    // 展开表（.eh_frame）写明：clang 在 loongarch64 这些目标上默认不出，panic 时抓栈走到 C 的函数就断了（调用栈是空的，2026-12-14）；
    // 生成的 basalt 代码一直带 uwtable
    argv.push(al, "-fasynchronous-unwind-tables");
    // LoongArch 上 clang 编 C / C++ 默认开链接器松弛（-mrelax），basalt 自己的代码不开：松弛留下的 .Lla-relax-align 在
    // --gc-sections 丢掉的段里时 lld 报“relocation refers to a symbol in a discarded section”（run/package_c 的 C++，2026-12-14）
    if (t.arch == .loongarch64) argv.push(al, "-mno-relax");
    if (toolchain.darwin_sdk(t)) |sdk| argv.append_slice(al, &.{ "-isysroot", sdk });
    if (tc.musl) |m| argv.append_slice(al, &.{ "-nostdinc", "-isystem", m.include, "-isystem", m.clang_include }); // 只用 musl 的头文件
}

// 命令行里 exe 的替身换回真的路径（拼在别的参数里的也换：--pdb=、--out-implib=、-pdb:）
fn restore(al: mem.Allocator, args: []const []const u8, stand_in: []const u8, real_stem: []const u8) []const []const u8 {
    var out = List([]const u8).init(al);
    for x in args { out.push(if (x.contains(stand_in)) x.replace(al, stand_in, real_stem) else x); }
    return out.to_owned_slice();
}

// clang 驱动会起的 lld 命令（第一个是 lld 自己）：缓存里有就用，没有就跑一次 clang -### 算出来、存下；键是驱动的命令行（目标文件是占位的）
// 和 clang 自己（大小、修改时间）。算不出来（驱动不起 lld、输出看不懂）给 null
fn lld_command(al: mem.Allocator, driver: []const []const u8, cmd_dir: []const u8, placeholder: []const u8) ?[]const []const u8 {
    var blk = io.blocking();
    var h = hash.Blake3.init();
    for x in driver {
        h.update(x);
        h.update("\x00");
    }
    const cst = blk.stat(driver[0]) catch return null;
    h.update(fmt.alloc_print(al, $"{cst.size}:{cst.modified_ns}"));
    var d: [16]u8 = undefined;
    h.final(&d);
    var key = List(u8).init(al);
    defer key.deinit();
    for byte in d { key.append_slice(fmt.alloc_print(al, $"{byte:02x}")); }
    const saved = fmt.alloc_print(al, $"{cmd_dir}/{key.items}.args");
    if (io.read_file(blk, al, saved)) |text| {
        var out = List([]const u8).init(al);
        var it = text.lines();
        while (it.next()) |l| out.push(l);
        if (out.items.len > 1) return out.to_owned_slice();
    } else |_| {}
    blk.make_path(cmd_dir) catch {};
    if (!io.exists(blk, placeholder)) io.write_file(blk, placeholder, "") catch return null; // -### 也查输入在不在
    var probe = List([]const u8).init(al);
    defer probe.deinit();
    probe.append_slice(driver);
    probe.push("-###");
    var res = process.run(blk, al, .{ .argv = probe.items, .stdout = .pipe, .stderr = .pipe }) catch return null;
    defer res.deinit(al);
    if (res.code != 0) return null;
    // 一行一条命令，参数都在引号里（" 和 \ 前面加 \）：要的是起 lld 的那一行
    var cmd: []const []const u8 = &.{};
    var lines = res.stderr.lines();
    while (lines.next()) |l| {
        const line = l.trim();
        if (!line.starts_with("\"")) continue;
        const args = split_quoted(al, line);
        if (args.len > 1 and io.path.file_name(args[0]).contains("lld")) cmd = args;
    }
    if (cmd.len == 0 or !cmd.contains(placeholder)) return null;
    var text = List(u8).init(al);
    defer text.deinit();
    defer text.deinit();
    for x in cmd {
        text.append_slice(x);
        text.push('\n');
    }
    io.write_atomic(blk, al, saved, text.items) catch {};
    return cmd;
}

// clang -### 打的一行切成参数：空格隔开，引号里的是一个，引号里 \ 后面那个字符照原样
fn split_quoted(al: mem.Allocator, line: []const u8) [][]const u8 {
    var out = List([]const u8).init(al);
    var i: usize = 0;
    while (i < line.len) {
        while (i < line.len and line[i] == ' ') i += 1;
        if (i >= line.len) break;
        var cur = List(u8).init(al);
        if (line[i] == '"') {
            i += 1;
            while (i < line.len and line[i] != '"') : (i += 1) {
                if (line[i] == '\\' and i + 1 < line.len) i += 1;
                cur.push(line[i]);
            }
            i += 1;
        } else {
            while (i < line.len and line[i] != ' ') : (i += 1) cur.push(line[i]);
        }
        out.push(cur.to_owned_slice());
    }
    return out.to_owned_slice();
}

// 起 lld：占位的换成目标文件，参数写进响应文件（大程序一百多个目标文件，Windows 的命令行最长 32767）。
// Windows 上 lld 按 Windows 的切法读响应文件（反斜杠只在引号前算数）：路径里的 \ 一律换成 /；别的系统按 GNU 的切法，\ 和 " 前面加 \
fn run_lld(al: mem.Allocator, cmd: []const []const u8, placeholder: []const u8, objs: []const []const u8, exe: []const u8, ext: ?*const emit.Ext) bool {
    if (ext != null) {
        if (lld_in_process(al, ext, cmd, placeholder, objs)) |ok| return ok;
    }
    var text: RawList(u8) = .{};
    defer text.deinit(al);
    for x in cmd[1..] {
        if (x == placeholder) {
            for o in objs { rsp_arg(al, &text, o); }
        } else {
            rsp_arg(al, &text, x);
        }
    }
    const rsp = fmt.alloc_print(al, $"{exe}.rsp");
    io.write_file(io.blocking(), rsp, text.items) catch {
        io.eprintln($"error: can't write {rsp}");
        return false;
    };
    return run_tool(al, &.{ cmd[0], fmt.alloc_print(al, $"@{rsp}") }, "linking");
}

// 进程内的 lld（薄层的 bs_lld_link）：这个进程已经载着 LLVM 时省掉起 lld 进程、再载一遍 LLVM（约 0.19 s）。
// lld 有全局状态：同时只链一个（锁）；崩过一次（can_run_again 是 0）以后这个进程不再用。库里没有 lld、或者
// BASALT_LLD_PROCESS 设了（对比着量、进程内的 lld 出问题时的退路）给 null（调的人起进程）
var lld_lock: sync.Mutex = .{};
var lld_broken: bool = false;

fn lld_in_process(al: mem.Allocator, ext: *const emit.Ext, cmd: []const []const u8, placeholder: []const u8, objs: []const []const u8) ?bool {
    const f = ext.lld_link ?? return null;
    if (process.env_var(al, "BASALT_LLD_PROCESS") catch null) |v| {
        if (v.len != 0) return null;
    }
    var args = List([*:0]const u8).init(al);
    defer args.deinit();
    for x in cmd {
        if (x == placeholder) {
            for o in objs { args.push(c.dupe_z(al, o).ptr); }
        } else {
            args.push(c.dupe_z(al, x).ptr);
        }
    }
    var g = lld_lock.lock();
    defer g.deinit();
    if (lld_broken) return null;
    var out: ?[*:0]u8 = null;
    defer ext.free(out);
    var again: i32 = 1;
    const code = f(args.items.len as i32, args.items.ptr, &out, &again);
    if (code == -1 and out == null) return null; // 库里没编进 lld
    if (again == 0) lld_broken = true;
    if (code == 0) return true;
    io.eprintln($"error: linking failed:\n{if (out) |o| c.span(o) else ""}");
    return false;
}

fn rsp_arg(al: mem.Allocator, out: *RawList(u8), x: []const u8) void {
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

// 整个程序的指纹：缓存的盐（档、目标、编译器）、CPU 档、模糊测试块，每个模块的路径和文字，#embed_file 读进来的文件，每个包的 package.jsonc（大小、修改时间）
fn program_fingerprint(al: mem.Allocator, p: *const load.Program, w: *const World, salt: []const u8, cpu: []const u8, fuzz_part: []const u8) []const u8 {
    var h = hash.Blake3.init();
    for x in ([_][]const u8{ salt, cpu, fuzz_part }) {
        h.update(x);
        h.update("\x00");
    }
    for u in p.units.items {
        h.update(u.key);
        h.update("\x00");
        h.update(u.text);
        h.update("\x00");
    }
    for x in w.embedded.items { // 内嵌的二进制数据可以包含零字节，按长度区分相邻输入。
        h.update(fmt.alloc_print(al, $"{x.len}:"));
        h.update(x);
    }
    var blk = io.blocking();
    for pk in p.packages.items {
        if (pk.implicit) continue;
        if (blk.stat(io.path.join(al, pk.dir, "package.jsonc"))) |st| h.update(fmt.alloc_print(al, $"{st.size}:{st.modified_ns}")) else |_| h.update("?");
    }
    var d: [16]u8 = undefined;
    h.final(&d);
    var out = List(u8).init(al);
    for byte in d { out.append_slice(fmt.alloc_print(al, $"{byte:02x}")); }
    return out.to_owned_slice();
}

// 上次同一个指纹的目标文件（第一行是指纹，下面一行一个）都还在：放进 objs
fn reuse_objects(al: mem.Allocator, fp_path: []const u8, fp: []const u8, objs: *RawList([]const u8)) bool {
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

fn save_objects(al: mem.Allocator, fp_path: []const u8, fp: []const u8, objs: []const []const u8) void {
    var text = List(u8).init(al);
    defer text.deinit();
    text.append_slice(fp);
    for o in objs {
        text.push('\n');
        text.append_slice(o);
    }
    io.write_file(io.blocking(), fp_path, text.items) catch {};
    text.deinit();
}

// 链接的指纹：没变就不再链接（2026-12-13 用 VTune 量过：Windows 上缓存都命中的小程序，1.4 s 里链接占 1.2 s，是 clang 驱动和 lld 开关文件、起进程）。
// 缓存目录里按内容起名的目标文件只看路径（用到时会 touch，修改时间不算数）；别的（运行时、包里的 C）看路径、大小、修改时间；
// 加上链接参数、输出的路径、目标、工具链和编译器自己
fn link_stamp(al: mem.Allocator, tc: toolchain.Toolchain, t: platform.Target, content_dir: []const u8, objs: []const []const u8, extra: []const []const u8, exe: []const u8) []const u8 {
    var h = hash.Blake3.init();
    var blk = io.blocking();
    for o in objs {
        h.update(o);
        h.update("\x00");
        if (o.starts_with(content_dir)) continue;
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

// 上次链出的 exe 还在、没被动过（大小、修改时间和记下的一样），指纹也一样：不用再链
fn same_link(al: mem.Allocator, exe: []const u8, stamp: []const u8) bool {
    const st = io.blocking().stat(exe) catch return false;
    const saved = io.read_file(io.blocking(), al, fmt.alloc_print(al, $"{exe}.link")) catch return false;
    return saved == fmt.alloc_print(al, $"{stamp} {st.size}:{st.modified_ns}");
}

fn remember_link(al: mem.Allocator, exe: []const u8, stamp: []const u8) void {
    const st = io.blocking().stat(exe) catch return;
    io.write_file(io.blocking(), fmt.alloc_print(al, $"{exe}.link"), fmt.alloc_print(al, $"{stamp} {st.size}:{st.modified_ns}")) catch {};
}

// --preload 的小目标文件：只引用 sym（当数据取地址，函数、变量都行），编一次放在 <缓存>/preload/
fn preload_stub(al: mem.Allocator, tc: toolchain.Toolchain, t: platform.Target, cpu: platform.Cpu, cache_root: []const u8, sym: []const u8) ?[]const u8 {
    for ch in sym {
        if (!ascii.is_ident(ch)) {
            io.eprintln($"error: --preload: '{sym}' isn't a symbol name");
            return null;
        }
    }
    const dir = fmt.alloc_print(al, $"{cache_root}/preload");
    const obj = fmt.alloc_print(al, $"{dir}/{t.name()}-{sym}.o");
    if (io.exists(io.blocking(), obj)) return obj;
    io.blocking().make_path(dir) catch {};
    const src = fmt.alloc_print(al, $"{dir}/{t.name()}-{sym}.c");
    io.write_file(io.blocking(), src, fmt.alloc_print(al, $"extern char {sym};\nchar *bs_preload_{sym} = &{sym};\n")) catch {
        io.eprintln($"error: can't write {src}");
        return null;
    };
    var argv: RawList([]const u8) = .{};
    defer argv.deinit(al);
    argv.append_slice(al, &.{ tc.clang, "-O0", "-w" });
    target_args(al, tc, t, cpu, &argv);
    if (!compile_into(al, &argv, src, obj, "compiling the --preload reference")) return null;
    return obj;
}

// clang -c src 编到 obj：先编进同目录的临时文件再换上去（几个构建同时编同一个时不会读到写了一半的；换不上时别的已经放好了，用它的）
fn compile_into(al: mem.Allocator, argv: *RawList([]const u8), src: []const u8, obj: []const u8, what: []const u8) bool {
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

// 链接（同 C++ 的 link_exe）：clang 当驱动起 lld；Windows 上调试信息全在 PDB 里。
// 交叉编译到 Linux 时目标的 C 库、crt 文件 clang 照 Debian 的布局自己找（装 gcc-<三元组> 那套交叉的包，/usr/lib/gcc-cross）
// 驱动的命令行照旧拼，目标文件先用一个占位的：clang 算出的 lld 命令（crt 文件、库的绝对路径）按它缓存，
// 以后直接起 lld（2026-12-13 量过：clang 驱动光探测文件、再起 lld 就要 0.25～0.6 s）；拿不到 lld 的命令时照旧经驱动。
// 算的时候 exe 也用替身（缓存目录里的 program）、命令缓存在用户的缓存目录（io.path.app_dir 的 .cache）：不同的项目、输出目录、
// test-cases 的每个用例共用一份（以前键里有 exe 的路径，换一个输出就要再跑一遍 clang -###；2026-12-14 量的：Windows 上 0.19 s、Linux 上 0.3 s），
// 起 lld 以前替身换回真的路径
// nocrt：不链 C 库（Linux 上不加 libm、libatomic）
// 自己的链接器在 Windows 上找系统函数用的导入库（llvm-mingw 带的，同 lld 那条路链的那几个；mingwex 里是真的代码，自己的链接器还不链，
// 要它的程序退回 lld）。PDB 做好以前链出来的程序没有调试信息：删掉同名的旧 PDB，免得调试器读到对不上的
const lib_dirs = [_][]const u8{ "/lib/x86_64-linux-gnu", "/usr/lib/x86_64-linux-gnu", "/lib64", "/usr/lib64", "/usr/local/lib" };

const Libs = struct { libs: []const []const u8, archives: []const []const u8 };

// 自己的链接器链的库：glibc 的共享库（glibc_libs），加上链接参数里 -l 的——-L 的目录和系统的目录里找 lib<名字>.so（动态链），
// 没有共享库的找 lib<名字>.a（静态库，按需取成员）；glibc 自己的那几个（m、c、pthread、dl、rt、util）已经在里面。
// C++ 的（cxx_link_args：--driver-mode=g++、-static-libstdc++、-static-libgcc）链 gcc 的 libstdc++、libgcc 的静态库。
// 参数里有别的、或者有找不到的：null（照旧 lld）
fn glibc_dynamic(al: mem.Allocator, args: []const []const u8) ?Libs {
    const base = glibc_libs(al) ?? return null;
    var libs = List([]const u8).init(al);
    defer libs.deinit();
    libs.append_slice(base);
    var archives = List([]const u8).init(al);
    defer archives.deinit();
    var dirs = List([]const u8).init(al);
    defer dirs.deinit();
    for a in args {
        if (a.starts_with("-L") and a.len > 2) dirs.push(a[2..]);
    }
    dirs.append_slice(&lib_dirs);
    var cxx = false;
    for a in args {
        if (a.starts_with("-L")) continue;
        if (a == "--driver-mode=g++" or a == "-static-libstdc++" or a == "-static-libgcc") {
            cxx = true;
            continue;
        }
        if (!a.starts_with("-l") or a.len <= 2) return null;
        const name = a[2..];
        if (name == "m" or name == "c" or name == "pthread" or name == "dl" or name == "rt" or name == "util") continue;
        const so = find_in(al, dirs.items, fmt.alloc_print(al, $"lib{name}.so"));
        if (so) |x| {
            libs.push(x);
            continue;
        }
        archives.push(find_in(al, dirs.items, fmt.alloc_print(al, $"lib{name}.a")) ?? return null);
    }
    if (cxx) { // C++ 的运行时：clang 在 Linux 上默认用系统的 libstdc++（同 clang 的 -static-libstdc++ -static-libgcc：gcc 目录里的静态库）
        const dir = gcc_dir(al) ?? return null;
        for name in ([_][]const u8{ "libstdc++.a", "libgcc.a" }) {
            const path = fmt.alloc_print(al, $"{dir}/{name}");
            if (!io.exists(io.blocking(), path)) return null;
            archives.push(path);
        }
    }
    return .{ .libs = mem.dupe(al, []const u8, libs.items), .archives = mem.dupe(al, []const u8, archives.items) };
}

// gcc 的库目录（/usr/lib/gcc/x86_64-linux-gnu/<版本>/，有 libstdc++.a 的；几个版本取最大的）
fn gcc_dir(al: mem.Allocator) ?[]const u8 {
    const root = "/usr/lib/gcc/x86_64-linux-gnu";
    var best: ?[]const u8 = null;
    var best_v: u32 = 0;
    const entries = io.blocking().read_dir(al, root) catch return null;
    for e in entries {
        var v: u32 = 0;
        for ch in e.name {
            if (ch < '0' or ch > '9') break;
            v = v * 10 + (ch - '0');
        }
        if (v == 0 or v <= best_v) continue;
        const dir = fmt.alloc_print(al, $"{root}/{e.name}");
        if (!io.exists(io.blocking(), fmt.alloc_print(al, $"{dir}/libstdc++.a"))) continue;
        best = dir;
        best_v = v;
    }
    return best;
}

// Windows 上链 C 运行时的程序给自己的链接器的：照 llvm-mingw 的 clang 驱动给 lld 的（clang -### 看的）——crt2.o、crtbegin.o 在前，
// crtend.o 在后；库按先后：包的 -l、C++ 的 libc++（-static-libstdc++：静态的）、mingw32、compiler-rt 的内建函数、unwind（-static-libgcc 时静态的）、
// moldname、mingwex、msvcrt（ucrt 版的）、advapi32、shell32、user32、kernel32，再加 link 给 lld 的 synchronization、ws2_32、crypt32。
// 认不了的链接参数（-Wl,…、消毒器这些）、工具链里找不到的是 null：照旧 lld
const Mingw = struct {
    pre: []const []const u8,
    post: []const []const u8,
    libs: []const []const u8,

    fn objects(self: Mingw, al: mem.Allocator, objs: []const []const u8) []const []const u8 {
        const out = mem.alloc(al, []const u8, self.pre.len + objs.len + self.post.len);
        mem.copy_forwards(out[0..self.pre.len], self.pre);
        mem.copy_forwards(out[self.pre.len .. self.pre.len + objs.len], objs);
        mem.copy_forwards(out[self.pre.len + objs.len ..], self.post);
        return out;
    }
};

fn mingw_libs(al: mem.Allocator, tc: toolchain.Toolchain, args: []const []const u8) ?Mingw {
    if (tc.clang.len == 0) return null;
    const root = io.path.parent(io.path.parent(tc.clang));
    const lib = fmt.alloc_print(al, $"{root}/x86_64-w64-mingw32/lib");
    const crt = [_][]const u8{ fmt.alloc_print(al, $"{lib}/crt2.o"), fmt.alloc_print(al, $"{lib}/crtbegin.o"), fmt.alloc_print(al, $"{lib}/crtend.o") };
    for x in crt {
        if (!io.exists(io.blocking(), x)) return null;
    }
    // compiler-rt 的内建函数：<工具链>/lib/clang/<版本>/lib/windows/
    var builtins: ?[]const u8 = null;
    const clang_dir = fmt.alloc_print(al, $"{root}/lib/clang");
    for v in (io.blocking().read_dir(al, clang_dir) catch &.{}) {
        const path = fmt.alloc_print(al, $"{clang_dir}/{v.name}/lib/windows/libclang_rt.builtins-x86_64.a");
        if (io.exists(io.blocking(), path)) builtins = path;
    }
    var dirs = List([]const u8).init(al);
    defer dirs.deinit();
    for a in args {
        if (a.starts_with("-L") and a.len > 2) dirs.push(a[2..]);
    }
    dirs.append_slice(&.{ lib, fmt.alloc_print(al, $"{root}/x86_64-w64-mingw32/mingw/lib"), fmt.alloc_print(al, $"{root}/lib") });
    var libs = List([]const u8).init(al);
    defer libs.deinit();
    var cxx = false;
    for a in args {
        if (a.starts_with("-L")) continue;
        if (a == "--driver-mode=g++" or a == "-static-libstdc++" or a == "-static-libgcc") {
            cxx = true;
            continue;
        }
        if (!a.starts_with("-l") or a.len <= 2) return null;
        libs.push(mingw_lib(al, dirs.items, a[2..], false) ?? return null);
    }
    if (cxx) libs.push(mingw_lib(al, dirs.items, "c++", true) ?? return null);
    libs.push(mingw_lib(al, dirs.items, "mingw32", false) ?? return null);
    libs.push(builtins ?? return null);
    libs.push(mingw_lib(al, dirs.items, "unwind", cxx) ?? return null);
    for name in ([_][]const u8{ "moldname", "mingwex", "msvcrt", "advapi32", "shell32", "user32", "kernel32", "synchronization", "ws2_32", "crypt32" }) {
        libs.push(mingw_lib(al, dirs.items, name, false) ?? return null);
    }
    return .{ .pre = mem.dupe(al, []const u8, crt[0..2]), .post = mem.dupe(al, []const u8, crt[2..]), .libs = mem.dupe(al, []const u8, libs.items) };
}

// -l<name> 找哪个文件：同 lld 的 MinGW（findLibMinGW）——动态的先找导入库 lib<name>.dll.a、<name>.dll.a，再找 lib<name>.a、<name>.lib；
// 静态的（-Bstatic）只找后两种
fn mingw_lib(al: mem.Allocator, dirs: []const []const u8, name: []const u8, static: bool) ?[]const u8 {
    if (!static) {
        if (find_in(al, dirs, fmt.alloc_print(al, $"lib{name}.dll.a"))) |p| return p;
        if (find_in(al, dirs, fmt.alloc_print(al, $"{name}.dll.a"))) |p| return p;
    }
    return find_in(al, dirs, fmt.alloc_print(al, $"lib{name}.a")) ?? find_in(al, dirs, fmt.alloc_print(al, $"{name}.lib"));
}

fn find_in(al: mem.Allocator, dirs: []const []const u8, file: []const u8) ?[]const u8 {
    for d in dirs {
        const path = fmt.alloc_print(al, $"{d}/{file}");
        if (io.exists(io.blocking(), path)) return path;
    }
    return null;
}

// 这台机器上 glibc 的共享库（运行时的那份，不要开发包）：libc.so.6、libm.so.6，和 gcc 的 libgcc_s.so.1（std 的栈回溯调 _Unwind_Backtrace；
// 基本系统都带），按 Debian / Ubuntu 的多架构目录、Fedora 这些的 lib64 找
fn glibc_libs(al: mem.Allocator) ?[]const []const u8 {
    for dir in ([_][]const u8{ "/lib/x86_64-linux-gnu", "/usr/lib/x86_64-linux-gnu", "/lib64", "/usr/lib64" }) {
        var libs: [3][]const u8 = undefined;
        var ok = true;
        for name, i in ([_][]const u8{ "libc.so.6", "libm.so.6", "libgcc_s.so.1" }), [0..) {
            libs[i] = fmt.alloc_print(al, $"{dir}/{name}");
            if (!io.exists(io.blocking(), libs[i])) ok = false;
        }
        if (ok) return mem.dupe(al, []const u8, &libs);
    }
    return null;
}

// wasm：lld 的 wasm 那一套（工具链的 ld.lld 加 -flavor wasm，同 wasm-ld），栈 1 MiB（同 Rust 的 wasm 目标）。
// wasm32-wasi 不链 C 库（nocrt）时入口是 std/crt/start/start.wasi.bsl 的 _start，WASI 的导入由 @wasm_import 标明，不要 sysroot；
// 链 C 库时链 wasi-libc（wasi-sdk 的 sysroot：crt1-command.o、libc.a）。wasm64 是裸的：入口是 std.wasm 的 _start，
// 宿主给的导入（std/wasm/host.bsl 的 host_imports）列在 obj_dir 的文件里、只许它们没定义（别的没定义的照旧报错）
fn link_wasm(al: mem.Allocator, tc: toolchain.Toolchain, t: platform.Target, objs: []const []const u8, exe: []const u8, obj_dir: []const u8, nocrt: bool) bool {
    if (tc.clang.len == 0) {
        io.eprintln($"error: linking for {t.name()} needs {no_clang}");
        return false;
    }
    var argv = List([]const u8).init(al);
    defer argv.deinit();
    argv.append_slice(&.{ fmt.alloc_print(al, $"{io.path.parent(tc.clang)}/ld.lld{io.path.exe_suffix}"), "-flavor", "wasm" });
    argv.append_slice(objs);
    argv.append_slice(&.{ "-z", "stack-size=1048576", "-o", exe });
    if (t.os == .wasi and nocrt) {
        argv.push("--entry=_start");
    } else if (t.os == .wasi) {
        const sysroot = wasi_sysroot(al) ?? {
            io.eprintln("error: linking for wasm32-wasi needs the WASI sysroot (wasi-sdk's wasi-sysroot: set BASALT_WASI_SYSROOT, or put it at <toolchain>/wasi-sysroot)");
            return false;
        };
        const lib = fmt.alloc_print(al, $"{sysroot}/lib/wasm32-wasip1");
        argv.append_slice(&.{ fmt.alloc_print(al, $"{lib}/crt1-command.o"), fmt.alloc_print(al, $"-L{lib}"), "-lc" });
    } else {
        const imports = fmt.alloc_print(al, $"{obj_dir}/wasm-imports.txt");
        io.write_file(io.blocking(), imports, wasm_host_imports) catch {
            io.eprintln($"error: can't write {imports}");
            return false;
        };
        argv.append_slice(&.{ "-mwasm64", "--entry=_start", fmt.alloc_print(al, $"--allow-undefined-file={imports}") });
    }
    return run_tool(al, argv.items, "linking (wasm-ld)");
}

// 裸的 wasm 从宿主导入的函数（std/wasm/host.bsl；tools/ci/wasm_run.mjs 给）：一行一个
const wasm_host_imports = "basalt_write\nbasalt_exit\n";

// wasi-sdk 的 sysroot：BASALT_WASI_SYSROOT，不然工具链目录里的 wasi-sysroot
fn wasi_sysroot(al: mem.Allocator) ?[]const u8 {
    if (process.env_var(al, "BASALT_WASI_SYSROOT") catch null) |s| return s;
    const d = fmt.alloc_print(al, $"{toolchain.install_dir(al)}/wasi-sysroot");
    return if (io.exists(io.blocking(), fmt.alloc_print(al, $"{d}/lib/wasm32-wasip1/libc.a"))) d else null;
}

// 本机是 Windows 时自己的链接器直接读 System32 里这些 DLL 的导出表（干净的机器上只有系统、没有工具链带的导入库也能链；
// WaitOnAddress 这些 libsynchronization 里的在 kernelbase、C 库的在 ucrtbase）；交叉链接、找不到时是空的，照旧用导入库
fn system_dlls(al: mem.Allocator) []const []const u8 {
    if (builtin.os != .windows) return &.{};
    const root = (process.env_var(al, "SystemRoot") catch null) ?? return &.{};
    const names = [_][]const u8{ "kernel32", "ntdll", "kernelbase", "advapi32", "user32", "ws2_32", "crypt32", "ucrtbase" };
    const out = mem.alloc(al, []const u8, names.len);
    for name, i in names, [0..) { out[i] = fmt.alloc_print(al, $"{root}/System32/{name}.dll"); }
    if (!io.exists(io.blocking(), out[0])) return &.{};
    return out;
}

fn windows_import_libs(al: mem.Allocator, tc: toolchain.Toolchain) []const []const u8 {
    if (tc.clang.len == 0) return &.{};
    const dir = fmt.alloc_print(al, $"{io.path.parent(io.path.parent(tc.clang))}/x86_64-w64-mingw32/lib");
    const names = [_][]const u8{ "kernel32", "ntdll", "advapi32", "user32", "synchronization", "ws2_32", "crypt32", "ucrt" };
    const out = mem.alloc(al, []const u8, names.len);
    for name, i in names, [0..) { out[i] = fmt.alloc_print(al, $"{dir}/lib{name}.a"); }
    return out;
}

fn link(al: mem.Allocator, tc: toolchain.Toolchain, t: platform.Target, objs: []const []const u8, extra_args: []const []const u8, exe: []const u8, cache_root: []const u8, ext: ?*const emit.Ext, nocrt: bool) bool {
    if (tc.clang.len == 0) { // 自己的链接器链不了的程序退回 lld，lld 经 clang 的驱动起
        io.eprintln($"error: linking this program needs {no_clang}");
        return false;
    }
    const shared = io.path.app_dir(al, .cache, "basalt");
    const cmd_dir = if (shared != null) fmt.alloc_print(al, $"{shared}/link") else fmt.alloc_print(al, $"{cache_root}/link");
    const placeholder = fmt.alloc_print(al, $"{cmd_dir}/objects.o");
    const sfx = if (exe.ends_with(t.exe_suffix())) t.exe_suffix() else if (exe.ends_with(io.path.dll_suffix)) io.path.dll_suffix else ""; // -o 给的可能不带 .exe；热重载的补丁是 .dll（不带后缀给 clang 它会补 .exe：补丁装不上，装补丁报 126）
    const real_stem = exe[0 .. exe.len - sfx.len];
    const stand_in = fmt.alloc_print(al, $"{cmd_dir}/program"); // 去掉后缀的：PDB、热重载的导入库都按它起名
    var extra: RawList([]const u8) = .{};
    defer extra.deinit(al);
    for x in extra_args { extra.push(al, x.replace(al, real_stem, stand_in)); }
    var argv = List([]const u8).init(al);
    defer argv.deinit();
    argv.append_slice(&.{ tc.clang, fmt.alloc_print(al, $"--target={c.span(t.triple())}"), "-g", "-o", fmt.alloc_print(al, $"{stand_in}{sfx}"), placeholder });
    argv.append_slice(extra.items);
    if (t.os == .macos) { // 我们的 ld64.lld（Xcode 的 ld 经它自己的 libLTO 读 bitcode，版本比我们的 LLVM 旧）、SDK 里的 libSystem
        argv.push("-fuse-ld=lld");
        if (toolchain.darwin_sdk(t)) |sdk| argv.append_slice(&.{ "-isysroot", sdk });
    } else if (t.is_windows()) {
        argv.push(fmt.alloc_print(al, $"-Wl,--pdb={stand_in}.pdb"));
        // mingw 的 CRT 目标文件带 DWARF，留在 exe 里的话 lldb 只读它、不看 PDB；WaitOnAddress、Winsock、根证书
        argv.append_slice(&.{ "-Wl,--strip-debug", "-lsynchronization", "-lws2_32", "-lcrypt32" });
    } else if (t.is_bare()) { // 裸机：不要 C 库、启动文件（std 的嵌入式包代替），链接脚本在 extra 里（driver/bare.bsl）
        argv.append_slice(&.{ "-fuse-ld=lld", "-nostdlib" });
        if (tc.lld) |p| argv.push(fmt.alloc_print(al, $"--ld-path={p}"));
    } else if (t.is_musl()) { // musl：静态链接；C 库、编译器内建的函数（toolchain.musl）按路径给
        const m = tc.musl.!;
        argv.append_slice(&.{ "-fuse-ld=lld", "-static", "-nodefaultlibs", fmt.alloc_print(al, $"-L{m.lib}"), fmt.alloc_print(al, $"-B{m.lib}") });
        if (m.unwind) |u| argv.push(u); // panic 的栈回溯（std.diag.runtime.frames 要 _Unwind_Backtrace）
        argv.push("-lc");
        if (m.builtins) |b| argv.push(b);
        if (tc.lld) |p| argv.push(fmt.alloc_print(al, $"--ld-path={p}"));
    } else {
        argv.push("-fuse-ld=lld");
        if (!nocrt) argv.push("-lm");
        if (tc.lld) |p| argv.push(fmt.alloc_print(al, $"--ld-path={p}"));
        // 16 字节的原子在 libatomic 里（platform.Target.needs_libatomic：riscv64、loongarch64，同 gcc 在这两个架构上自己带的 --as-needed -latomic）
        if (t.needs_libatomic() and !nocrt) argv.push("-Wl,--push-state,--as-needed,-latomic,--pop-state");
        // mips64el：glibc 的 crt 文件把栈标成可执行的（MIPS 以前做浮点模拟要它），lld 要明说才链（GNU ld 默默给出可执行的栈，结果一样）；
        // libgcc.a 里 128 位除法的 .eh_frame 用绝对地址，lld 在 PIE 里不链：链成非 PIE 的（-z notext 加文本重定位也不行：MIPS 的 glibc 加载器
        // 处理它时崩）；lld 里的 ThinLTO 默认跟着按静态模型出不走 abicalls 的代码，调按 PIC 编的 C 运行时 $t9 / $gp 对不上，明说照旧按 PIC 出
        if (t.arch == .mips64el) argv.append_slice(&.{ "-Wl,-z,execstack", "-no-pie", "-Wl,-mllvm,-relocation-model=pic" });
        // 目标机器另要特性的（riscv64 的 RV64GC、loongarch64 的 LA64）：clang 只给 LTO 传 mcpu，lld 里建的目标机器不带 D 扩展、
        // 报“Hard-float 'd' ABI can't be used”，这里把特性传过去（带逗号，用 -Xlinker 不用 -Wl）
        if (c.span(t.features()).len != 0) argv.append_slice(&.{ "-Xlinker", fmt.alloc_print(al, $"-plugin-opt=-mattr={c.span(t.features())}") });
    }
    // 替身换回真的：占位的目标文件换成各个目标文件（run_lld 里），exe 的路径（含 PDB、导入库这些拼出来的）换回去
    var ok: bool = undefined;
    if (lld_command(al, argv.items, cmd_dir, placeholder)) |cmd| ok = run_lld(al, restore(al, cmd, stand_in, real_stem), placeholder, objs, exe, ext) else {
        var whole = List([]const u8).init(al);
        defer whole.deinit();
        for x in restore(al, argv.items, stand_in, real_stem) {
            if (x == placeholder) whole.append_slice(objs) else whole.push(x);
        }
        ok = run_tool(al, whole.items, "linking");
    }
    if (!ok) return false;
    if (t.os == .macos) { // Mach-O 的链接器不拷调试信息（留在目标文件里）：dsymutil 收进旁边的 .dSYM，lldb、ASan、panic 的回溯按它找 .bsl 的行
        const dsymutil = io.path.sibling(al, tc.clang, "dsymutil");
        return run_tool(al, &.{ dsymutil, exe }, "collecting the debug info (dsymutil)");
    }
    return true;
}

// 包里的 C / C++（syntax.md 第 17.1 节；同 C++ 版的 c_sources）：export 的头文件（out/include/包名.h；"hooks" 时 basalt_std.h 和
// std 的钩子头文件，std.md 第 9 节）先写好，再编包里的源文件、C 头文件模块的包装；"libs"、"lib_dirs"、模块的 "link" 交给链接。
// 有 C++ 的时候按 C++ 链，C++ 的运行时静态链进去（产物只依赖系统的 C 运行时）
fn c_side(al: mem.Allocator, tc: toolchain.Toolchain, p: *load.Program, w: *World, opts: Options, out: []const u8, obj_dir: []const u8, objs: *RawList([]const u8), link_args: *RawList([]const u8)) bool {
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
        const in_hooks: Fn(*const hir.Function) bool = |f| => in_std(f) and p.units.items[f.unit].prefix.starts_with("std.hooks");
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
        io.write_file(io.blocking(), fmt.alloc_print(al, $"{inc}/{h[0]}"), h[1]) catch {
            io.eprintln($"error: can't write {inc}/{h[0]}");
            headers.deinit();
            return false;
        };
    }
    var base: RawList([]const u8) = .{};
    defer headers.deinit();
    defer base.deinit(al);
    base.append_slice(al, &.{ "-std=gnu23", "-g", if (opts.release) "-O2" else "-O0", "-fms-extensions" });
    target_args(al, tc, opts.target, resolve_cpu(heap.gpa(), opts) ?? platform.default_cpu(opts.target), &base);
    if (san_flag(opts.sanitize)) |f| base.push(al, f); // 消毒时包里的 C 也插桩
    if (opts.profile) base.push(al, "-DBS_PROFILE=1"); // --profile：钩子的 BS_ZONE 接到 Tracy（basalt_hooks.h）
    const c_dir = fmt.alloc_print(al, $"{obj_dir}/c");
    var cxx = false;
    for pk in p.packages.items {
        if (pk.c.sources.len == 0 and pk.c.libs.len == 0 and pk.c_modules.items.len == 0) continue;
        io.blocking().make_path(c_dir) catch {};
        // 包里的源文件照下面的参数编（和读头文件的 -I / -D 一样）；C++ 的源文件换成 gnu++23
        var flags = List([]const u8).init(al);
        flags.append_slice(base.items);
        flags.push(fmt.alloc_print(al, $"-I{inc}")); // 生成的 export 头文件
        for x in pk.c.include { flags.push(fmt.alloc_print(al, $"-I{x}")); }
        for x in pk.c.defines { flags.push(fmt.alloc_print(al, $"-D{x}")); }
        for src in pk.c.sources {
            const is_cxx = src.ends_with(".cpp") or src.ends_with(".cc") or src.ends_with(".cxx") or src.ends_with(".c++");
            cxx = cxx or is_cxx;
            const obj = fmt.alloc_print(al, $"{c_dir}/{pk.prefix}.{io.path.file_name(src)}.o");
            var argv = List([]const u8).init(al);
            argv.push(tc.clang);
            argv.append_slice(flags.items);
            if (is_cxx) argv.items[2] = "-std=gnu++23";
            argv.append_slice(&.{ "-c", src, "-o", obj });
            if (!run_tool(al, argv.items, fmt.alloc_print(al, $"compiling {src}"))) { argv.deinit(); flags.deinit(); return false; };
            objs.push(al, obj);
            argv.deinit();
        }
        for x in pk.c.lib_dirs { link_args.push(al, fmt.alloc_print(al, $"-L{x}")); }
        for x in pk.c.libs { link_args.push(al, fmt.alloc_print(al, $"-l{x}")); }
        for m in pk.c_modules.items {
            for x in m.link { link_args.push(al, fmt.alloc_print(al, $"-l{x}")); }
        }
        flags.deinit();
    }
    if (cxx) link_args.append_slice(al, cxx_link_args(opts.target));
    // C 头文件模块的 static inline / 字段读写的包装：写成 .c 再编
    for wr in p.c_wraps.items {
        io.blocking().make_path(c_dir) catch {};
        const src = fmt.alloc_print(al, $"{c_dir}/cwrap-{wr.name}.c");
        io.write_file(io.blocking(), src, wr.text) catch {
            io.eprintln($"error: can't write {src}");
            return false;
        };
        const obj = fmt.alloc_print(al, $"{c_dir}/cwrap-{wr.name}.o");
        var argv = List([]const u8).init(al);
        argv.push(tc.clang);
        argv.append_slice(base.items);
        argv.push("-w");
        argv.append_slice(wr.flags);
        argv.append_slice(&.{ "-c", src, "-o", obj });
        if (!run_tool(al, argv.items, fmt.alloc_print(al, $"compiling the wrappers of C module '{wr.name}' (a compiler bug)"))) { argv.deinit(); return false; };
        objs.push(al, obj);
        argv.deinit();
    }
    return true;
}

fn run_tool(al: mem.Allocator, argv: []const []const u8, what: []const u8) bool {
    if (argv[0].len == 0) { // 没装 clang（link_toolchain）
        io.eprintln($"error: {what} needs {no_clang}");
        return false;
    }
    var res = process.run(io.blocking(), al, .{ .argv, .stdout = .pipe, .stderr = .pipe }) catch |err| {
        io.eprintln($"error: {what}: can't run {argv[0]} ({err})");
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
    var reader = c_reader(platform.host);
    defer reader.deinit();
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

// 跑编出来的程序以前（同 C++ 版的 add_toolchain_to_path）：编译器的 C 接口库在旁边时设 BASALT_LIB（selfhost 的外壳、它的测试按它找）；
// 工具链的 bin/ 接到 PATH 末尾（消毒器的运行时在 PATH 里找 llvm-symbolizer 把地址翻成 .bsl 的行；接在末尾，不遮住用户自己的同名工具）
pub fn add_toolchain_to_path(al: mem.Allocator) void {
    const exe = (process.exe_path(al) catch null) ?? "";
    const lib = io.path.sibling(al, exe, platform.host.basalt_lib());
    if (io.exists(io.blocking(), lib) and (process.env_var(al, "BASALT_LIB") catch null) == null) process.set_env("BASALT_LIB", lib) catch {};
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
pub fn c_reader(t: platform.Target) c_reader_mod.Reader {
    return .{ .triple = c.span(t.triple()), .target = t, .configure = configure_headers };
}

fn configure_headers(r: *c_reader_mod.Reader, al: mem.Allocator) ?[]const u8 {
    const cc = toolchain.binary(al, toolchain.install_dir(al), "clang") ?? return "reading C headers needs the clang toolchain (set BASALT_TOOLCHAIN_DIR)";
    r.root = cc.root;
    r.clang_exe = cc.path;
    if (r.target.os == .android) {
        const ndk = android_clang(al) ?? return "reading Android C headers needs the Android NDK (set ANDROID_NDK_HOME)";
        const flags = mem.alloc(al, []const u8, 1);
        flags[0] = fmt.alloc_print(al, $"--sysroot={io.path.sibling(al, ndk, "../sysroot")}");
        r.flags = flags;
    }
    return null;
}

const no_clang = "the clang toolchain (set BASALT_TOOLCHAIN_DIR or run tools/toolchain/toolchain.ps1 or tools/toolchain/toolchain.sh)";

// 链接才需要驱动。裸机有自己的运行时，热补丁复用已运行程序的符号。
// 没装 clang 也往下走（clang 是空的）：自己的后端和链接器就够的程序（debug 档、不链 C 库）照样编得出来（toolchain.md 的 ⑦）；
// 真要起 clang 时（编包里的 C、退回 lld）run_tool、link 再报。musl、Android、macOS、--profile、模糊测试、消毒器离不开它，这里就报
fn link_toolchain(al: mem.Allocator, opts: Options) ?toolchain.Toolchain {
    const dir = toolchain.install_dir(al);
    const cc = toolchain.binary(al, dir, "clang") ?? {
        if (opts.target.is_musl() or opts.target.os == .android or opts.target.os == .macos or opts.profile or opts.fuzz != null or opts.sanitize != 0) {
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
        // NDK 的 clang 提供 Bionic 的 sysroot 和 compiler-rt，位码仍用配套的 ld.lld 链。
        const found_clang = android_clang(al);
        if (found_clang == null) {
            io.eprintln("error: linking for Android needs the Android NDK (set ANDROID_NDK_HOME)");
            return null;
        }
        tc.clang = found_clang;
        tc.lld = io.path.sibling(al, cc.path, fmt.alloc_print(al, $"ld.lld{io.path.exe_suffix}"));
    }
    return tc;
}

// ---------------------------------------------------------------- 诊断

// 每个模块的行表（按需建）
const Lines = struct {
    al: mem.Allocator,
    p: *load.Program,
    tables: RawList(?LineIndex) = .{},

    fn init(al: mem.Allocator, p: *load.Program) Lines {
        var l = Lines{ .al, .p };
        for _ in p.units.items { l.tables.push(al, null); }
        return l;
    }

    fn get(self: *Lines, unit: u32) *LineIndex {
        if (self.tables.items[unit] == null) self.tables.items[unit] = LineIndex.init(self.al, self.p.units.items[unit].text);
        return &self.tables.items[unit].!;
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
    const tag = if (code.len != 0) fmt.alloc_print(al, $"{kind}[{code}]") else kind;
    const indent = if (sev == .note) "  " else "";
    if (s.unit >= lines.p.units.items.len) {
        io.eprintln($"{indent}{tag}: {message}");
        return;
    }
    const ls = lines.get(s.unit);
    const path = io.path.display(al, lines.p.units.items[s.unit].path);
    io.eprintln($"{indent}{path}:{ls.line_of(s.begin)}:{ls.col_of(s.begin)}: {tag}: {message}");
    snippet(al, ls, indent, s.begin, s.end);
}

// 诊断下面的那一行源码和 ^（同 C++ 版的 Diags::render）：^ 对齐到列（按码点数空格；制表符保留），长度按这一行里的部分
fn snippet(al: mem.Allocator, ls: *const LineIndex, indent: []const u8, begin: u32, end: u32) void {
    const text = ls.text;
    const line = ls.line_of(begin);
    const first = ls.starts[line - 1] as usize;
    var stop = if (line < ls.starts.len) ls.starts[line] as usize else text.len;
    while (stop > first and (text[stop - 1] == '\n' or text[stop - 1] == '\r')) stop -= 1;
    var pad = List(u8).init(al);
    for ch in text[first..#min(begin as usize, stop)] {
        if (ch & 0xC0 != 0x80) pad.push(if (ch == '\t') '\t' else ' ');
    }
    const last = #min(#max(end as usize, begin as usize + 1), stop);
    var width: usize = 0;
    if (begin as usize < last) {
        for ch in text[begin as usize .. last] {
            if (ch & 0xC0 != 0x80) width += 1;
        }
    }
    var carets = List(u8).init(al);
    for _ in [0..#max(width, 1)) { carets.push('^'); }
    io.eprintln($"{indent}    {text[first..stop]}");
    io.eprintln($"{indent}    {pad.items}{carets.items}");
    carets.deinit();
    pad.deinit();
}

// 装模块时报的：文件和字节位置（行列按那个文件的内容算）
fn print_load_diag(al: mem.Allocator, d: load.Diag, json_form: bool) void {
    const path = io.path.display(al, d.file);
    const text = io.read_file(io.blocking(), al, d.file) catch {
        if (json_form) {
            io.eprintln($"{{\"severity\":\"error\",\"code\":{json.quote(al, d.code).!},\"file\":{json.quote(al, path).!},\"message\":{json.quote(al, d.message).!}}}");
        } else {
            io.eprintln($"{path}: error[{d.code}]: {d.message}");
        }
        return;
    };
    const ls = LineIndex.init(al, text);
    if (json_form) {
        var out = List(u8).init(al);
        out.append_slice(fmt.alloc_print(al, $"{{\"severity\":\"error\",\"code\":{json.quote(al, d.code).!},{json_span(al, path, &ls, d.begin, d.end)},\"message\":{json.quote(al, d.message).!}"));
        if (d.fix) |f| out.append_slice(fmt.alloc_print(al, $",\"fixes\":[{{\"title\":{json.quote(al, f.title).!},\"edits\":[{{{json_span(al, path, &ls, f.begin, f.end)},\"text\":{json.quote(al, f.text).!}}}]}}]"));
        out.push('}');
        io.eprintln(out.items);
        out.deinit();
        return;
    }
    io.eprintln($"{path}:{ls.line_of(d.begin)}:{ls.col_of(d.begin)}: error[{d.code}]: {d.message}");
    snippet(al, &ls, "", d.begin, d.end);
}

// ---------------------------------------------------------------- 一条一行的 JSON 诊断（--format=json，同 C++ 版的 json_diag）

// "file":…,"line":…,"col":…,"end_line":…,"end_col":…（行列从 1 数，列按码点）
fn json_span(al: mem.Allocator, path: []const u8, ls: *const LineIndex, begin: u32, end0: u32) []const u8 {
    const end = #max(begin, end0);
    return fmt.alloc_print(al, $"\"file\":{json.quote(al, path).!},\"line\":{ls.line_of(begin)},\"col\":{ls.col_of(begin)},\"end_line\":{ls.line_of(end)},\"end_col\":{ls.col_of(end)}");
}

fn json_where(al: mem.Allocator, lines: *Lines, s: Span) []const u8 {
    if (s.unit >= lines.p.units.items.len) return "\"file\":null";
    return json_span(al, io.path.display(al, lines.p.units.items[s.unit].path), lines.get(s.unit), s.begin, s.end);
}

fn severity_word(sev: Severity) []const u8 {
    return switch (sev) {
        .error_ => "error",
        .warning => "warning",
        .note => "note",
        .hint => "hint",
    };
}

fn json_diag(al: mem.Allocator, lines: *Lines, d: *const Diag) []const u8 {
    var out = List(u8).init(al);
    out.append_slice(fmt.alloc_print(al, $"{{\"severity\":\"{severity_word(d.severity)}\""));
    if (d.code.len != 0) out.append_slice(fmt.alloc_print(al, $",\"code\":{json.quote(al, d.code).!}"));
    out.append_slice(fmt.alloc_print(al, $",{json_where(al, lines, d.span)},\"message\":{json.quote(al, d.message).!}"));
    if (d.notes.items.len != 0) {
        out.append_slice(",\"notes\":[");
        for n, i in d.notes.items, [0..) {
            if (i != 0) out.push(',');
            out.append_slice(fmt.alloc_print(al, $"{{\"severity\":\"note\",{json_where(al, lines, n.span)},\"message\":{json.quote(al, n.message).!}}}"));
        }
        out.push(']');
    }
    if (d.fixes.items.len != 0) {
        out.append_slice(",\"fixes\":[");
        for f, i in d.fixes.items, [0..) {
            if (i != 0) out.push(',');
            out.append_slice(fmt.alloc_print(al, $"{{\"title\":{json.quote(al, f.title).!},\"edits\":["));
            for e, k in f.edits, [0..) {
                if (k != 0) out.push(',');
                out.append_slice(fmt.alloc_print(al, $"{{{json_where(al, lines, e.span)},\"text\":{json.quote(al, e.text).!}}}"));
            }
            out.append_slice("]}");
        }
        out.push(']');
    }
    out.push('}');
    return out.to_owned_slice();
}

fn is_absolute(p: []const u8) bool {
    if (p.len > 0 and (p[0] == '/' or p[0] == '\\')) return true;
    return p.len > 2 and p[1] == ':' and (p[2] == '/' or p[2] == '\\');
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import basalt.pkg.packages;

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
    var res = try process.run(io.blocking(), al, .{ .argv = &.{ r.exe, "run", case }, .stdout = .pipe, .stderr = .pipe });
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
    try io.write_file(io.blocking(), main_path, "import std.io;\n\npub fn main() void {\n    io.print(#embed_file(\"msg.txt\"));\n}\n");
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

test "构建：LLVM 报的错（内联汇编写错了）算这个模块的错，构建失败，不出可执行文件" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    if (toolchain.compiler_dir(al) == null) return; // 不经 basalt 跑时没有工具链
    var tmp = try io.TempDir.create(a, "basalt-asm-error-test");
    defer tmp.deinit();
    const main_path = tmp.file(al, "main.bsl");
    try io.write_file(io.blocking(), main_path, "@naked\nfn bad() noreturn {\n    #asm(\"not_an_instruction\");\n}\n\npub fn main() void {\n    const f: *fn () noreturn = bad;\n    _ = f;\n}\n");
    const r = build(a, main_path, .{ .out_dir = tmp.file(al, "out"), .quiet = true });
    defer free_result(a, r);
    try #expect(!r.ok);
}

//*
HIR → LLVM IR。LLVM 经它的 C 接口：llvm.bsl 是 tools/gen/llvm_c.py
照 SDK 的头文件生成的绑定，运行时从库里按名字取函数（同下面载 basalt.dll 的 Ext）。

照 clang -O0 的样子生成（docs/llvm.md 第 7 节）：局部变量都在入口块的栈槽里（SROA / mem2reg 收拾），不造聚合类型的值（结构体、数组按地址处理，
切片是两个标量），bool 和不整字节的整数在内存里扩成整字节。basalt 之间的调用约定（compiler.md 第 4 节）：标量直接传；成对的（切片、
标量的 ?T / !T、接口值、Fn）拆成两个参数；结构体、数组、联合、内存里的 ?T 传调用方拷贝的地址；返回值标量直接返回，成对的返回两个值的
结构体，放在内存里的写进调用方给的 sret。debug 档的检查（溢出、下标、切片、as 装不下、移位）是内联的分支，失败的那路调运行时的 panic。

这个文件：载库、Emitter（类型、常量和全局变量、栈槽和读写、函数）；函数体在 body.bsl，运算的辅助在 ops.bsl。
生成不了的写法记进 Emitter.unsupported，生成照常往下走，最后报错。

    var e = Emitter.init(api, a, &world, module, data_layout, .{});
    e.emit_unit(0); // 模块 0 的函数和全局变量；用到的别的模块的只声明
    e.deinit();
*//

import builtin;
import std.core.c;
import std.sys;
import std.core.mem;
import std.core.text.{LineIndex};
import std.core.fmt;
import std.core.collections.{List, HashMap, RawList};
import std.core.hash.{crc32_update};
import std.io.process;
import std.core.math;
import basalt.front.hir;
import basalt.front.types;
import basalt.front.checker.{World, Span};
import .llvm;
import basalt.abi.cconv;
import .cabi;
import .debug;
import .body as fn_body; // 函数体（body 常用作局部变量名）
import .intrinsics;
import .coverage;
import basalt.platform.target as platform;

const Type = types.Type;

// ---------------------------------------------------------------- 载库

// LLVM 的 C 接口所在的库：Windows 是 libLLVM-<版本>.dll（和 basalt.dll 放在一起）；
// Linux 的官方包没有 libLLVM.so：LLVM 静态链在 libbasalt.so 里，从它取（它露出绑定用到的 LLVM*，见 CMakeLists.txt）。
// llvm-c 没有的几样（Ext）在编译器的 C 接口库里：Windows 另外载 basalt.dll，Linux 就是同一个 libbasalt.so
pub const Llvm = struct {
    lib: sys.Library,
    api: llvm.Api,
    ext_lib: ?sys.Library = null, // Windows 的 basalt.dll
    ext: Ext,

    // 缺函数是 missing_symbol
    pub fn open(a: mem.Allocator) !Llvm {
        const name = if (builtin.os == .windows) fmt.alloc_print(a, $"libLLVM-{llvm.version_major}.dll")
            else mem.dupe(a, u8, platform.host.basalt_lib());
        defer mem.free(a, name);
        var l = try find_lib(a, name);
        errdefer l.deinit(); // 成功时交给返回值
        const api = llvm.Api.load(&l) catch return error.missing_symbol;
        var ext_lib: ?sys.Library = null;
        if (builtin.os == .windows) ext_lib = try find_lib(a, "basalt.dll");
        errdefer { if (ext_lib) |*x| x.deinit(); }
        const ext = Ext.load(ext_lib ?? l) catch return error.missing_symbol;
        target.register(&l, &api);
        return .{ .lib = l, .api, .ext_lib, .ext };
    }

    // 库不卸下（自己定的）：进程里载一次就一直留着。卸下以后再载是一份新的 LLVM，注册过的目标没了，
    // 而登记只做一次（几个构建在几个线程里同时跑）；LLVM 也不支持在进程中途卸下再载
    pub fn deinit(self: *Llvm) void {
        _ = self;
    }
};

// C++ 的薄层（native/basalt.h 的“LLVM 的补充”，native/）：llvm-c 没有的几样
pub const Ext = struct {
    thin_bitcode: *fn (*llvm.Module) ?*llvm.MemoryBuffer, // ThinLTO 的“目标文件”：带摘要的 bitcode
    fuzzer_coverage: *fn (*llvm.Module) void, // libFuzzer 要的 SanitizerCoverage
    // --coverage：写覆盖映射、计数降成计数器（模块, 函数, 个数, 文件表, 个数, profraw）；跑完的报告（exe, profraw, 文件, 个数, 出错的说明）
    coverage: *fn (*llvm.Module, [*]const coverage.Function, usize, [*]const [*:0]const u8, usize, [*:0]const u8) void,
    coverage_report: *fn ([*:0]const u8, [*:0]const u8, [*]const [*:0]const u8, usize, *?[*:0]u8) ?[*:0]u8,
    // PGO（build.md 第 4.6 节）：插计数（模块, profraw 的路径）、按 .profdata 标权重（模块, 路径）、合并（输入, 个数, 输出, 出错的说明 → 0 是好了）
    pgo_generate: *fn (*llvm.Module, [*:0]const u8) void,
    pgo_use: *fn (*llvm.Module, [*:0]const u8) void,
    pgo_merge: *fn ([*]const [*:0]const u8, usize, [*:0]const u8, *?[*:0]u8) i32,
    free: *fn (?[*:0]u8) void, // bs_free：库返回的字符串
    // run --hot：优化完先 prepare；每个外部可见函数的指纹和模块的样子（一行一个）；模块改成补丁（留下的函数一行一个）
    hot_prepare: *fn (*llvm.Module) void,
    hot_fingerprints: *fn (*llvm.Module) ?[*:0]u8,
    hot_make_patch: *fn (*llvm.Module, [*:0]const u8) void,
    // 模块的 context 上的诊断处理：收优化备注（remark）、LLVM 报的错和警告（error，后端、内联汇编）；都为 null 时换回默认的（native/basalt.h）
    diagnostics: *fn (*llvm.Module, ?RemarkSink, ?ErrorSink, ?*anyopaque) void,
    // --time-trace（LLVM 的 time trace；native/basalt.h）：每个线程 begin（1：这个线程是这次开始记的）、成对的 scope、线程退出前 thread_end、主线程 write
    time_trace_begin: *fn (u32, [*:0]const u8) i32,
    time_trace_scope_begin: *fn ([*:0]const u8, ?[*:0]const u8) void,
    time_trace_scope_end: *fn () void,
    time_trace_thread_end: *fn () void,
    time_trace_write: *fn ([*:0]const u8) i32,
    // 进程内的 lld（argc, argv, 输出, 还能不能再调 → 退出码，-1 是库里没编进 lld）；旧的薄层没有这个函数时是 null
    lld_link: ?*fn (i32, [*]const [*:0]const u8, *?[*:0]u8, *i32) i32,
    // 进程内的 clang（argc, argv, 输出 → 退出码，-1 是库里没编进 clang；native/clang.cpp）；旧的薄层没有这个函数时是 null
    clang_main: ?*fn (i32, [*]const [*:0]const u8, *?[*:0]u8) i32,
    clang_ast: ?*fn (i32, [*]const [*:0]const u8, [*:0]const u8, *?[*:0]u8, *usize, *?[*:0]u8) i32,

    fn load(lib: sys.Library) !Ext {
        return .{
            .thin_bitcode = try llvm.need(&lib, *fn (*llvm.Module) ?*llvm.MemoryBuffer, "bs_llvm_thin_bitcode"),
            .fuzzer_coverage = try llvm.need(&lib, *fn (*llvm.Module) void, "bs_llvm_fuzzer_coverage"),
            .coverage = try llvm.need(
                &lib,
                *fn (
                    *llvm.Module, [*]const coverage.Function, usize, [*]const [*:0]const u8, usize, [*:0]const u8
                ) void,
                "bs_llvm_coverage"
            ),
            .coverage_report = try llvm.need(
                &lib, *fn ([*:0]const u8, [*:0]const u8, [*]const [*:0]const u8, usize, *?[*:0]u8) ?[*:0]u8,
                "bs_coverage_report"
            ),
            .pgo_generate = try llvm.need(&lib, *fn (*llvm.Module, [*:0]const u8) void, "bs_llvm_pgo_generate"),
            .pgo_use = try llvm.need(&lib, *fn (*llvm.Module, [*:0]const u8) void, "bs_llvm_pgo_use"),
            .pgo_merge = try llvm.need(
                &lib, *fn ([*]const [*:0]const u8, usize, [*:0]const u8, *?[*:0]u8) i32, "bs_pgo_merge"
            ),
            .free = try llvm.need(&lib, *fn (?[*:0]u8) void, "bs_free"),
            .hot_prepare = try llvm.need(&lib, *fn (*llvm.Module) void, "bs_hot_prepare"),
            .hot_fingerprints = try llvm.need(&lib, *fn (*llvm.Module) ?[*:0]u8, "bs_hot_fingerprints"),
            .hot_make_patch = try llvm.need(&lib, *fn (*llvm.Module, [*:0]const u8) void, "bs_hot_make_patch"),
            .diagnostics = try llvm.need(
                &lib, *fn (*llvm.Module, ?RemarkSink, ?ErrorSink, ?*anyopaque) void, "bs_llvm_diagnostics"
            ),
            .lld_link = lib.symbol(*fn (i32, [*]const [*:0]const u8, *?[*:0]u8, *i32) i32, "bs_lld_link"),
            .clang_main = lib.symbol(*fn (i32, [*]const [*:0]const u8, *?[*:0]u8) i32, "bs_clang_main"),
            .clang_ast = lib.symbol(
                *fn (i32, [*]const [*:0]const u8, [*:0]const u8, *?[*:0]u8, *usize, *?[*:0]u8) i32, "bs_clang_ast"
            ),
            .time_trace_begin = try llvm.need(&lib, *fn (u32, [*:0]const u8) i32, "bs_time_trace_begin"),
            .time_trace_scope_begin = try llvm.need(
                &lib, *fn ([*:0]const u8, ?[*:0]const u8) void, "bs_time_trace_scope_begin"
            ),
            .time_trace_scope_end = try llvm.need(&lib, *fn () void, "bs_time_trace_scope_end"),
            .time_trace_thread_end = try llvm.need(&lib, *fn () void, "bs_time_trace_thread_end"),
            .time_trace_write = try llvm.need(&lib, *fn ([*:0]const u8) i32, "bs_time_trace_write"),
        };
    }
};

// 优化备注的接收（user, kind：0 做了、1 没做、2 分析, pass, 文件, 行, 列, 说明；字符串只在调用里有效；几个线程同时调）
pub const RemarkSink = *fn (?*anyopaque, i32, [*:0]const u8, [*:0]const u8, u32, u32, [*:0]const u8) void;
pub const ErrorSink = *fn (?*anyopaque, i32, [*:0]const u8) void; // 严重程度（0 错、1 警告）、带位置的消息

// 载 LLVM 失败的原因（报错时打）：试过的路径和系统给的说明，或者缺的函数
pub var load_failure: []const u8 = "";
var load_failure_buf: [1024]u8 = undefined;

pub fn failure_text(a: mem.Allocator, err: anyerror) []const u8 {
    if (err == error.missing_symbol)
        return fmt.alloc_print(a, $"the library has no '{llvm.missing_symbol}' (built against another LLVM version?)");
    return if (load_failure.len != 0) load_failure else "not found";
}

// 找库载进来：先 BASALT_LIB 指的库旁边的，再这个程序旁边的，最后按名字找（找 basalt.dll）
fn find_lib(a: mem.Allocator, name: []const u8) !sys.Library {
    // Windows 上 libLLVM 先按名字载：进程里已经有同名的（C 的导入读头文件载的工具链里的 libclang.dll 会把它自己旁边的那份 libLLVM 先载进来）
    // 就用它，没有时在程序所在的目录找。按全路径载会得到第二份 LLVM：这边建的模块、浮点常量指着这份的数据（fltSemantics 的地址），
    // basalt.dll 的 C++（按名字导入、用的是第一份）去写 bitcode 时认不出来，浮点常量的指数位被写成最小值（2026-12-19，Windows CI 上
    // 几个带浮点的用例挂：调试过程在 docs/plan.md）
    if (builtin.os == .windows and name.starts_with("libLLVM")) {
        if (sys.Library.open(name)) |lib| { return lib; } else |_| {}
    }
    const near = process.env_var(a, "BASALT_LIB") catch return error.out_of_memory;
    defer { if (near != null) mem.free(a, near); }
    const self = process.exe_path(a) catch return error.out_of_memory;
    defer { if (self != null) mem.free(a, self); }
    const bases = [_]?[]u8{ near, self };
    for base in bases {
        const bp = base ?? continue;
        const path = io.path.sibling(a, bp, name);
        defer mem.free(a, path);
        if (sys.Library.open(path)) |lib| { return lib; } else |_| note_failure(path);
    }
    return sys.Library.open(name) catch {
        note_failure(name);
        return error.not_found;
    };
}

// 载不进来的那个路径和原因记进 load_failure（第一个：程序旁边的那个最有用；后面的只是按名字再找一遍）
fn note_failure(path: []const u8) void {
    if (load_failure.len != 0) return;
    var buf: [64]u8 = undefined;
    const why = sys.Library.open_error(&buf);
    load_failure = fmt.buf_print(&load_failure_buf, $"{path}: {if (why.len != 0) why else "can't load it"}") catch path;
}

// ---------------------------------------------------------------- Emitter

// 值的类别：标量（一个 IR 值）、成对（两个：切片的指针 + 长度、标量 ?T 的值 + 有没有）、放在内存里的（结构体、数组、联合……）
pub const Cat = enum { none, scalar, pair, aggregate };

// 一个值：标量是 a；成对的是 a、b；放在内存里的是 a = 地址
pub const Val = struct { a: ?*llvm.Value = null, b: ?*llvm.Value = null };

// 成对的值的一半：内存里的类型、值的类型（bool 在内存里是 i8、不整字节的整数扩到整字节）
pub const Part = struct { mem: *llvm.Type, val: *llvm.Type, sext: bool = false, is_bool: bool = false };

pub const FnInfo = struct {
    func: *llvm.Value,
    ty: *llvm.Type,
    sret: bool,
    first: []u32, // 每个参数占的第一个 IR 参数
    c: ?*cabi.Lower = null, // extern 的 C 函数：按 C 的约定调
};

// break / continue 跳到哪：按 HIR 的 While 找；depth 是进循环时的作用域层数（跳出时跑它里面登记的 清理操作）

/// 编成库：动态的、静态的
pub const Library = enum { none, shared, archive };

pub const Options = struct {
    checks: bool = true, // 运行时的检查（溢出、下标、切片、as 装不下、移位、走到 unreachable）：debug 档，release 档写 --checks
    optimized: bool = false, // release 档：调试信息里标明优化过（调试器就知道变量可能没有值、行会跳）
    err_trace: bool = true, // 错误返回追踪：return error.x、try 往上交时记下位置（release 档也记：都在出错的冷路上）
    all_external: bool = false, // 定义的都外部可见（测试里 LLJIT 按名字取函数；热重载）
    platform: platform.Target = platform.host, // 目标平台：C 的调用约定、调试信息的格式
    cpu: ?platform.Cpu = null, // --cpu= 的档：函数的 target-cpu（空的是目标的默认档）
    debug_info: bool = false, // 调试信息（debug.bsl）
    benches: bool = false, // 测试构建里跑的是 bench 块（basalt bench）：入口调 bs_bench_main
    library: Library = .none, // 编成动态库、静态库：没有 main，装进来时跑 bs_rt_library；只露出程序自己的 export
    sanitize: u8 = 0, // --sanitize：1 address、2 thread，函数标上 sanitize_*（消毒器的 pass 只插标了的）
    fuzz_target: ?*hir.Function = null, // basalt fuzz：入口是 libFuzzer 要的两个函数，调这个模糊测试块（没有 main）
    coverage: []const bool = &.{}, // --coverage：哪些模块插计数（按模块的下标；用户自己的包里的，coverage.bsl）
    hot: bool = false, // run --hot：函数入口留补丁位、可变全局变量外部可见（函数优化完再改成外部可见：target.expose_hot）
};

pub const Emitter = struct {
    api: *const llvm.Api,
    a: mem.Allocator,
    w: *World,
    ctx: *llvm.Context,
    m: *llvm.Module,
    b: *llvm.Builder,
    dl: *llvm.TargetData,
    opts: Options,
    names: mem.Arena, // 交给 LLVM 的以 0 结尾的名字、FnInfo.first 这些跟着 Emitter 走的
    fns: HashMap(*hir.Function, FnInfo) = .{},
    named: HashMap(*Type, *llvm.Type) = .{}, // 结构体、联合的命名类型
    slots: HashMap(*Type, []u32) = .{}, // 有 @align 的结构体：字段 → IR 里的元素下标
    globals: HashMap(*hir.Global, *llvm.Value) = .{},
    strings: HashMap([]const u8, *llvm.Value) = .{},
    const_arrays: HashMap(*hir.Expr, *llvm.Value) = .{}, // 编译期算出来的切片的元素（同一个节点一份）
    error_codes: HashMap([]const u8, u16) = .{},
    error_list: [][]const u8 = &.{}, // 按编号排的错误名（[0] 是空的）
    lines: HashMap(u32, LineIndex) = .{}, // 每个模块的行表（panic 的行号）
    low_align: HashMap(*llvm.Value, u32) = .{}, // 实际的对齐比类型小的地址（@layout(.packed) 的字段）：读写按它
    unsupported: RawList([]const u8) = .{}, // 碰到的生成不了的写法
    off_target: RawList([]const u8) = .{}, // 目标上没有的东西（aarch64 上的 f80）：报 S033，不交给 LLVM（选不了指令时整个进程中止）
    c_sigs: HashMap(*Type, *cabi.Lower) = .{}, // 签名按 C 的约定排出来的样子
    thunks: HashMap(*hir.Function, *llvm.Value) = .{}, // *fn 取地址时的转接函数
    dbg: ?*debug.Debug = null, // 开着调试信息时
    final_wrappers: HashMap(*Type, *llvm.Value) = .{},
    cov_fns: RawList(coverage.Function) = .{}, // 插了计数的函数（驱动交给中间层写覆盖映射）
    // 正在生成的函数
    cov: ?coverage.State = null, // 插计数的函数生成时
    unit: u32 = 0, // 在生成哪个模块：别的模块的函数、全局变量只声明
    func: ?*llvm.Value = null,
    cur: ?*hir.Function = null,
    sret: ?*llvm.Value = null, // 放在内存里的返回值写到这里
    alloca_point: ?*llvm.Value = null, // 栈槽都插在它前面，生成完删掉
    frame_point: ?*llvm.Value = null, // 参数都放好了的地方：进函数时做一次的插在它前面，生成完删掉
    locals: HashMap(*hir.Local, *llvm.Value) = .{},
    // 栈槽的生存期（release 档）：函数体里面的块（nested 不是 0）里开的槽标 lifetime.start，离开块时标 end——
    // 不同时活着的（switch 的各支、前后两个块）LLVM 让它们用同一段栈。debug 档 LLVM 不并（它的栈着色不跑），这里自己来：
    // 离开块时把槽放进 spare，后面的块要一样大的先从里面拿。一个几十支的 switch（解释器的求值函数）一层栈从几 KB 降下来，递归深得多
    nested: u32 = 0,
    live: RawList(*llvm.Value) = .{},
    spare: RawList(Spare) = .{},
    fast: bool = false, // 浮点运算标 fast（@float_mode(.fast)：函数上的，循环上的只管循环里）
    strict: bool = false, // 写了 @float_mode(.strict)：只有着色器分得出来（见 fp）
    last_call: ?*llvm.Value = null, // 刚生成的调用（return #tail 要给它标 musttail）
    vol: bool = false, // load_as / store_as 读写经 *volatile 的位置的那一段：这一段出的 load、store、memcpy 都标 volatile（syntax.md 第 19.3 节）

    pub fn init(
        api: *const llvm.Api, a: mem.Allocator, w: *World, m: *llvm.Module, dl: *llvm.TargetData, opts: Options
    ) Emitter {
        const ctx = api.get_module_context(m);
        var e = Emitter{
            .api,
            .a,
            .w,
            .ctx,
            .m,
            .b = api.create_builder_in_context(ctx),
            .dl,
            .opts,
            .names = mem.Arena.init(a)
        };
        e.number_errors();
        return e;
    }

    pub fn deinit(self: *Emitter) void {
        self.api.dispose_builder(self.b);
        self.cov_fns.deinit(self.a);
        self.fns.deinit(self.a);
        self.named.deinit(self.a);
        self.slots.deinit(self.a);
        self.globals.deinit(self.a);
        self.strings.deinit(self.a);
        self.const_arrays.deinit(self.a);
        self.error_codes.deinit(self.a);
        self.lines.deinit(self.a);
        self.low_align.deinit(self.a);
        self.unsupported.deinit(self.a);
        self.c_sigs.deinit(self.a);
        self.thunks.deinit(self.a);
        self.final_wrappers.deinit(self.a);
        self.locals.deinit(self.a);
        self.live.deinit(self.a);
        self.spare.deinit(self.a);
        self.names.deinit();
    }

    // 整个程序（所有模块用到的函数和全局变量）放进一个 LLVM 模块：测试里交给 LLJIT 直接跑
    pub fn emit_all(self: *Emitter) void {
        if (self.opts.debug_info) debug.begin(self, 0);
        for u in [0..self.w.prog.units.items.len) { self.emit_defs(u as u32); }
        self.entry(0);
        self.stamp_cpu();
        debug.finish(self);
    }

    // 模块 unit 的函数（有体的、跑的时候用得到的）和全局变量；@target 的多版本函数生成分派
    pub fn emit_unit(self: *Emitter, unit: u32) void {
        if (self.opts.debug_info) debug.begin(self, unit);
        self.emit_defs(unit);
        self.entry(unit);
        self.stamp_cpu();
        debug.finish(self);
    }

    // 指令集标在模块里每个定义上（同 clang 的 -march）：ThinLTO 的后端在 lld 里，它的 TargetMachine 是默认的 CPU，靠这个属性出 AVX2——
    // 漏标的函数（C 的 main、测试 / 模糊测试的入口、转接函数）按 SSE 传 <16 x float> 这类参数，和按 AVX2 收的一边对不上（2026-12-12 run/math 的崩溃）
    // riscv64、loongarch64 另外标 target-features（CPU 本身不带全：RV64GC / LA64 加上 @target 的）和模块的 target-abi（lp64d）：
    // 同 clang，ThinLTO 在 lld 里生成时只看它们，漏了就按软浮点出、lld 不链浮点 ABI 不一样的目标文件（2026-12-13 移植 riscv64）
    fn stamp_cpu(self: *Emitter) void {
        const api = self.api;
        const key = "target-cpu";
        const fkey = "target-features";
        const cpu = (self.opts.cpu ?? platform.default_cpu(self.opts.platform)).name;
        const base: []const u8 = c.span(self.opts.platform.features(cpu));
        var f = api.get_first_function(self.m);
        while (f) |func| : (f = api.get_next_function(func)) {
            if (api.is_declaration(func) != 0) continue;
            if (api.get_string_attribute_at_index(func, attribute_function_index, key.ptr, key.len as u32) == null)
                self.str_attr(func, key, cpu);
            if (base.len == 0) continue;
            if (api.get_string_attribute_at_index(func, attribute_function_index, fkey.ptr, fkey.len as u32)) |old| {
                var n: u32 = 0;
                const extra = api.get_string_attribute_value(old, &n).![0..n];
                self.str_attr(func, fkey, fmt.alloc_print(self.names.allocator(), $"{base},{extra}"));
            } else {
                self.str_attr(func, fkey, base);
            }
        }
        const abi: []const u8 = c.span(self.opts.platform.abi());
        if (abi.len != 0)
            api.add_module_flag(
                self.m, .error_, "target-abi", 10, api.md_string_in_context2(self.ctx, abi.ptr, abi.len)
            );
        // 不链 C 库的 Linux 程序静态链成一个可执行文件：线程局部变量按 local-exec 访问（同 clang 的 -fPIE），不经 __tls_get_addr
        if (self.w.prog.nocrt and self.opts.platform.os == .linux)
            api.add_module_flag(self.m, .error_, "PIE Level", 9, api.value_as_metadata(self.i32_const(2)));
    }

    // 入口模块（0）：C 的 main（测试构建的入口表是下一步）、debug 档的调试表
    fn entry(self: *Emitter, unit: u32) void {
        if (unit != 0) return;
        if (self.opts.fuzz_target) |t| {
            self.fuzz_main(t);
        } else if (self.w.opts.tests) {
            self.test_main();
        } else if (self.opts.library != .none) {
            self.library_start();
        } else if (self.w.main) |m| {
            self.main_wrapper(m);
        }
        if (self.opts.debug_info and !self.w.prog.object_library) self.debug_tables();
    }

    // 库的开头：登记成构造函数（llvm.global_ctors），别人装这个库、起带它的程序时先跑
    fn library_start(self: *Emitter) void {
        const api = self.api;
        const p = self.ptr_t();
        const fty = api.function_type(self.void_t(), null, 0, 0);
        const f = api.add_function(self.m, "bs.library_start", fty);
        api.set_linkage(f, .internal);
        self.common_attrs(f);
        self.func = f;
        self.at_end(self.new_block("entry"));
        debug.wrapper(self, f, "library start");
        const init = self.runtime("bs_rt_library", self.void_t(), &.{}, false);
        _ = self.call_rt(init, &.{});
        _ = api.build_ret_void(self.b);
        debug.end_function(self);
        self.func = null;
        const i32_t = self.int_t(32);
        var fields = [_]?*llvm.Type{ i32_t, p, p };
        const row_t = api.struct_type_in_context(self.ctx, &fields, 3, 0);
        var row = [_]?*llvm.Value{ self.i32_const(65535), f, self.null_ptr() };
        var rows = [_]?*llvm.Value{api.const_struct_in_context(self.ctx, &row, 3, 0)};
        const table = api.const_array2(row_t, &rows, 1);
        const g = api.add_global(self.m, api.type_of(table), "llvm.global_ctors");
        api.set_initializer(g, table);
        api.set_linkage(g, .appending);
    }

    // 编成库时：程序自己的 export 露出去，标准库、运行时那些 bs_…… 藏起来（一个进程里装两个 basalt 写的库，各用各的）
    fn expose(self: *Emitter, v: *llvm.Value, unit: u32) void {
        if (self.opts.library == .none) return;
        const u = &self.w.prog.units.items[unit];
        const ours = !u.runtime and !self.w.prog.is_std(u.package);
        if (self.opts.platform.os == .windows) {
            if (ours and self.opts.library == .shared) self.api.set_dll_storage_class(v, .dll_export);
        } else if (!ours) self.api.set_visibility(v, .hidden);
    }

    fn emit_defs(self: *Emitter, unit: u32) void {
        self.unit = unit;
        const gpu = self.opts.platform.is_gpu(); // GPU：只生成从 @kernel 走得到的函数，全局变量用到才生成（reach.bsl 的 gpu_live）
        for g in self.w.globals.items {
            // 没写类型的数常量（const page = 4096; const ratio = 0.5;）不生成变量：读到的地方直接是它的值
            if (!gpu and g.unit == unit and g.ty != null and !g.ty.is_untyped()) _ = self.global(g);
        }
        for f in self.w.functions.items {
            if (hir.emit_unit(f) != unit) continue;
            if (gpu and !self.w.gpu_live.contains(f)) continue;
            if (f.versions.items.len != 0) { // @target(.{ … }) 的多版本：fn 本身是分派，各版本是各自的函数
                self.dispatch(f);
                continue;
            }
            if (f.body == null or f.comptime_only or f.body_pending or hir.compile_time_sig(f)) continue; // body_pending 还在：只在编译期求值时查过、跑的时候没人用
            if (f.made and !f.used) continue;
            if (f.thunk_of) |t| { // 转给的函数只在编译期用过（依赖包里、没生成）：转接函数也没人用
                if (t.body_pending) continue;
            }
            if (f.has_errors) { // 报过错（构建在检查完有错时就停了，这里兜底）：HIR 不完整，生成不了
                self.todo(fmt.alloc_print(self.names.allocator(), $"'{f.display}' has errors"));
                continue;
            }
            self.define(f);
            if (f.kernel != null) {
                if (self.opts.platform.arch == .amdgcn) self.amd_kernel_entry(f) else self.kernel_entry(f);
            }
            if (f.stage != 0) self.shader_entry(f);
            if (f.is_export and !f.naked) { // 导出的名字给按 C 约定的转接函数，体叫 名字.impl（裸函数本身就叫这个名字）
                if (cabi.lower(self, f.ty.!)) |l| {
                    const out = cabi.c_thunk(self, f, l, self.c_symbol(f), false);
                    self.expose(out, f.unit);
                    // 网页里的模块：程序自己的 export fn 是 wasm 的导出（运行时那些 bs_panic 只在里面用）
                    if (self.for_page(f)) self.str_attr(out, "wasm-export-name", f.symbol);
                } else self.todo("the signature of an export fn can't be written in C");
            }
        }
    }

    // @kernel 的入口（syntax.md 第 19.2 节）：没有参数的 void 名字()，带 hlsl.shader / hlsl.numthreads（SPIR-V 的后端照它出 OpEntryPoint、LocalSize，
    // 同 clang 的 HLSL）；缓冲参数按缓冲的先后在描述符集 0 的绑定 0、1……上造句柄（llvm.spv.resource.handlefrombinding），
    // 数参数按数的先后是一个 push constant 块的字段（addrspace(13) 的全局变量“名字.push”，同 clang 的 [[vk::push_constant]]：
    // 后端照数据布局出 Offset、Block），读出来再调体（链接时内联进来）
    fn kernel_entry(self: *Emitter, f: *hir.Function) void {
        const api = self.api;
        const sig = f.ty.!.data.function;
        const saved = self.func;
        const ef = api.add_function(self.m, self.z(f.decl.name), api.function_type(self.void_t(), null, 0, 0));
        const k = f.kernel.!;
        self.str_attr(ef, "hlsl.shader", "compute");
        self.str_attr(ef, "no-jump-tables", "true"); // 体内联进来以后看的是入口的属性（common_attrs 里说了为什么）
        self.str_attr(ef, "hlsl.numthreads", fmt.alloc_print(self.names.allocator(), $"{k[0]},{k[1]},{k[2]}"));
        self.func = ef;
        self.at_end(self.new_block("entry"));
        var args = List(?*llvm.Value).init(self.a);
        // 缓冲以外的参数：push constant 块的字段。位置照类型自己的大小、对齐算（同宿主排字节的规矩；GPU 模块里 LLVM 的向量、
        // 结构体都只按 4 对齐，三个 f32 占 12），中间空着的塞上
        var fields = List(?*llvm.Type).init(self.a);
        defer fields.deinit();
        var places = List(u32).init(self.a); // 第几个参数是块里的第几个字段
        defer places.deinit();
        const lay = &self.w.types.layout;
        var used: u64 = 0;
        var filled: u64 = 0; // LLVM 那边排到哪了
        for p in sig.params {
            if (p.data == .gpu_buffer) continue;
            const at = used.next_multiple_of(types.type_align(lay, p));
            if (at > filled) fields.push(api.array_type2(self.int_t(32), (at - filled) / 4));
            places.push(fields.items.len as u32);
            fields.push(self.mem_type(p));
            used = at + types.type_size(lay, p);
            filled = at + self.size_of(p);
        }
        var block: ?*llvm.Value = null;
        var block_t: ?*llvm.Type = null;
        if (fields.items.len != 0) {
            block_t = api.struct_type_in_context(self.ctx, fields.items.ptr, fields.items.len as u32, 0);
            const g = api.add_global_in_address_space(
                self.m, block_t, self.z(fmt.alloc_print(self.names.allocator(), $"{f.decl.name}.push")), 13
            ); // PushConstant
            api.set_linkage(g, .external);
            api.set_visibility(g, .hidden);
            api.set_externally_initialized(g, 1);
            block = g;
        }
        var buffers: u32 = 0;
        var numbers: u32 = 0;
        for p, i in sig.params, [0..) {
            const pname = if (i < f.params.len) f.params[i].name else "param";
            if (p.data != .gpu_buffer) {
                const at = api.build_struct_gep2(self.b, block_t, block, places.items[numbers], self.z(pname));
                numbers += 1;
                const v = self.load(at, p);
                if (self.abi_cat(p) == .aggregate) { // 向量、结构体按地址传：拷一份
                    const own = api.build_alloca(self.b, self.mem_type(p), "");
                    api.set_alignment(own, self.align_of(p));
                    self.store(own, p, v);
                    args.push(own);
                } else {
                    args.push(v.a);
                    if (v.b) |second| args.push(second);
                }
                continue;
            }
            const ht = self.value_type(p);
            // 名字带上核的：LLVM 的后端按名字找资源的变量，两个核各有一个叫 src 的缓冲、绑定号或元素不一样时会当成同一个
            const own = fmt.alloc_print(self.names.allocator(), $"{f.decl.name}.{pname}");
            const name_ptr = api.build_global_string_ptr(self.b, self.z(own), "");
            const h = self.call_intrinsic("llvm.spv.resource.handlefrombinding", &.{ht}, &.{
                self.i32_const(0), self.i32_const(buffers), self.i32_const(1), self.i32_const(0), name_ptr
            });
            args.push(h);
            buffers += 1;
        }
        const info = self.declare(f);
        _ = api.build_call2(self.b, info.ty, info.func, args.items.ptr, args.items.len as u32, "");
        _ = api.build_ret_void(self.b);
        fields.deinit();
        args.deinit();
        self.func = saved;
    }

    // 着色器的接口变量（Vulkan 的 SPIR-V）：Input（地址空间 7）、Output（8）的全局变量，带 Location 或者 BuiltIn 的装饰
    // （!spirv.Decorations !{!{i32 30, i32 位置}} / !{!{i32 11, i32 内建的号}}，同 clang 的 HLSL）；同名的只建一次
    pub fn io_global(
        self: *Emitter, name: []const u8, t: *llvm.Type, space: u32, decoration: u32, value: u32, flat: bool
    ) *llvm.Value {
        const api = self.api;
        const z = self.z(name);
        if (api.get_named_global(self.m, z)) |g| return g;
        const g = api.add_global_in_address_space(self.m, t, z, space);
        api.set_linkage(g, .external);
        api.set_visibility(g, .hidden);
        api.set_thread_local(g, 1);
        var pair = [_]?*llvm.Metadata{
            api.value_as_metadata(self.i32_const(decoration)), api.value_as_metadata(self.i32_const(value))
        };
        // flat：整数的片元输入、顶点输出要 Flat 装饰（SPIR-V 的 14，没有操作数；Vulkan 的 VUID-StandaloneSpirv-Flat-04744）
        var flat_dec = [_]?*llvm.Metadata{api.value_as_metadata(self.i32_const(14))};
        var inner = [_]?*llvm.Metadata{
            api.md_node_in_context2(self.ctx, &pair, 2), api.md_node_in_context2(self.ctx, &flat_dec, 1)
        };
        const outer = api.md_node_in_context2(self.ctx, &inner, if (flat) 2 else 1);
        const kind = "spirv.Decorations";
        api.global_set_metadata(g, api.get_md_kind_id_in_context(self.ctx, kind.ptr, kind.len as u32), outer);
        return g;
    }

    // @vertex / @fragment 的入口（syntax.md 第 19.2 节）：没有参数的 void 名字()，带 hlsl.shader；参数从 Input 变量（Location 按先后）读，
    // 返回值写进 Output 变量（结构体的每个字段一个位置，标量 / 向量是位置 0）再调体
    fn shader_entry(self: *Emitter, f: *hir.Function) void {
        const api = self.api;
        const sig = f.ty.!.data.function;
        const saved = self.func;
        const ef = api.add_function(self.m, self.z(f.decl.name), api.function_type(self.void_t(), null, 0, 0));
        self.str_attr(ef, "hlsl.shader", if (f.stage == 1) "vertex" else "pixel");
        self.str_attr(ef, "no-jump-tables", "true"); // 同 kernel_entry
        self.func = ef;
        self.at_end(self.new_block("entry"));
        const info = self.declare(f).*;
        var args = List(?*llvm.Value).init(self.a);
        defer args.deinit();
        const has_ret = sig.ret.data != .void_;
        var slot: ?*llvm.Value = null;
        if (info.sret) {
            slot = api.build_alloca(self.b, self.mem_type(sig.ret), "ret");
            args.push(slot);
        }
        for p, i in sig.params, [0..) {
            const t = self.mem_type(p);
            const g = self.io_global(
                fmt.alloc_print(self.names.allocator(), $"{f.decl.name}.in{i}"), t, 7, 30, i as u32,
                f.stage != 1 and is_int_io(p)
            );
            const v = api.build_load2(self.b, t, g, "");
            if (p.data == .vector) { // 向量按聚合传（basalt 之间的调用约定）：放进栈槽、传地址
                const tmp = api.build_alloca(self.b, t, "");
                _ = api.build_store(self.b, v, tmp);
                args.push(tmp);
            } else {
                args.push(v);
            }
        }
        const call = api.build_call2(self.b, info.ty, info.func, args.items.ptr, args.items.len as u32, "");
        self.mark_bools(call, args.items);
        if (info.sret) self.mark_sret(call, sig.ret);
        if (has_ret) {
            const rt = self.mem_type(sig.ret);
            if (sig.ret.data == .struct_) {
                for fd, j in sig.ret.data.struct_.fields.items, [0..) {
                    const ft = self.mem_type(fd.ty);
                    const v = if (info.sret) api.build_load2(
                        self.b, ft, api.build_struct_gep2(self.b, rt, slot, j as u32, ""), ""
                    )
                        else api.build_extract_value(self.b, call, j as u32, "");
                    const g = self.io_global(
                        fmt.alloc_print(self.names.allocator(), $"{f.decl.name}.out{j}"), ft, 8, 30, j as u32,
                        f.stage == 1 and is_int_io(fd.ty)
                    );
                    _ = api.build_store(self.b, v, g);
                }
            } else {
                const v = if (info.sret) api.build_load2(self.b, rt, slot, "") else call;
                const g = self.io_global(
                    fmt.alloc_print(self.names.allocator(), $"{f.decl.name}.out0"), rt, 8, 30, 0,
                    f.stage == 1 and is_int_io(sig.ret)
                );
                _ = api.build_store(self.b, v, g);
            }
        }
        _ = api.build_ret_void(self.b);
        self.func = saved;
    }

    // AMD 的 GPU 的 @kernel 入口：amdgpu_kernel 约定（91）、名字同 @kernel 的函数，参数照原样从 kernarg 段收（缓冲是 global 里的地址、
    // 数就是数）再调体；组的大小照 @kernel 写的定成 amdgpu-flat-work-group-size（同 HIP 的 __launch_bounds__）
    fn amd_kernel_entry(self: *Emitter, f: *hir.Function) void {
        const api = self.api;
        const sig = f.ty.!.data.function;
        const saved = self.func;
        var ps = List(?*llvm.Type).init(self.a);
        defer ps.deinit();
        for p in sig.params {
            if (p.data != .gpu_buffer and self.abi_cat(p) == .aggregate)
                self.todo("a struct or a vector as a kernel's parameter (AMD)");
            ps.push(self.value_type(p));
        }
        const ef = api.add_function(
            self.m, self.z(f.decl.name), api.function_type(self.void_t(), ps.items.ptr, ps.items.len as u32, 0)
        );
        api.set_function_call_conv(ef, 91); // amdgpu_kernel
        const k = f.kernel.!;
        const n = k[0] * k[1] * k[2];
        self.str_attr(ef, "amdgpu-flat-work-group-size", fmt.alloc_print(self.names.allocator(), $"{n},{n}"));
        self.func = ef;
        self.at_end(self.new_block("entry"));
        var args = List(?*llvm.Value).init(self.a);
        defer args.deinit();
        for i in [0..ps.items.len) { args.push(api.get_param(ef, i as u32)); }
        const info = self.declare(f);
        _ = api.build_call2(self.b, info.ty, info.func, args.items.ptr, args.items.len as u32, "");
        _ = api.build_ret_void(self.b);
        self.func = saved;
    }

    // 生成不了的写法：记下来（生成照常往下走，产物不能用）
    pub fn todo(self: *Emitter, what: []const u8) void {
        if (!self.unsupported.items.contains(what)) self.unsupported.push(self.a, what);
    }

    pub fn not_on_target(self: *Emitter, what: []const u8) void {
        if (!self.off_target.items.contains(what)) self.off_target.push(self.a, what);
    }

    // 以 0 结尾的一份（交给 LLVM 的名字）
    pub fn z(self: *Emitter, s: []const u8) [*:0]const u8 {
        return c.dupe_z(self.names.allocator(), s).ptr;
    }

    // 错误的编号（World.numbered_errors：按名字排好序从 1 起，0 是没错）
    fn number_errors(self: *Emitter) void {
        self.error_list = self.w.numbered_errors(self.names.allocator());
        for n, i in self.error_list, [0..) {
            if (i != 0) self.error_codes.put(self.a, n, i as u16);
        }
    }

    pub fn error_code(self: *Emitter, name: []const u8) u16 {
        return self.error_codes.get(name) ?? 0;
    }

    // ------------------------------------------------------------ 类型

    pub fn cat(self: *Emitter, t: *Type) Cat {
        return switch (t.data) {
            .void_, .noreturn, .error_ => .none,
            .slice, .interface_, .closure => .pair, // 接口值：（上下文, 函数表）；Fn：（函数, 上下文）
            .optional => |e| if (e.data == .pointer) .scalar else if (self.cat(e) == .scalar) .pair else .aggregate, // ?*T 是可以为空的指针
            .error_union => |u| if (u.payload.data in .{ .void_, .noreturn }) .scalar
                else if (self.cat(u.payload) == .scalar) .pair
                else .aggregate, // !void 就是错误编号
            .struct_ => |s| if (s.backing != null) .scalar else .aggregate, // packed struct：就是它底下的整数
            .array, .union_ => .aggregate,
            else => .scalar,
        };
    }

    // basalt 之间的调用约定里的类别：同 cat，只是比 128 位宽的整数（i512 这些）按聚合传——传一份副本的地址、返回走 sret。
    // 不依赖 LLVM 把 i512 拆成 8 个 i64 的规矩（SysV 和 Win64 还不一样）
    pub fn abi_cat(self: *Emitter, t: *Type) Cat {
        const k = self.cat(t);
        if (k == .scalar and self.by_ref(t)) return .aggregate;
        if (k == .pair) { // ?u128、!i512：{ 载荷, 标志 } 按聚合传（载荷自己占两个寄存器时，三个格的传法各个约定不一样）
            const payload: ?*Type = switch (t.data) {
                .optional => |o| o,
                .error_union => |u| u.payload,
                else => null,
            };
            if (payload) |p| {
                if (self.by_ref(p)) return .aggregate; // ?f128、?#Vector：载荷自己就按地址传
                if (types.int_repr(p)) |r| if (r.data == .int and r.data.int.bits >= 128) return .aggregate;
            }
        }
        return k;
    }

    // basalt 之间按地址传的：比 128 位宽的整数（各个目标），Windows 上 128 位的也是（LLVM 在 Win64 上把 i128 传地址、
    // 返回在 xmm0，SysV 上是一对寄存器：两边不一样，自己定成一种）；f16 / bf16 / f80 / f128 也是
    // （2026-12-18 自己定的：各平台的 C 约定不一样——half 在 xmm、fp128 在 SysV 的 xmm 和 Win64 的内存、x87 的 f80——用得少，
    // 定成一种传地址；导出给 C 的照旧按 C 的约定，由转接函数换）；向量和矩阵也是（同一天自己定的，理由同上）
    pub fn by_ref(self: *Emitter, t: *Type) bool {
        if (t.data == .float and t.data.float != .f32 and t.data.float != .f64) return true;
        if (t.data == .vector) return true; // 向量、矩阵：各平台按 xmm / ymm / 内存传的规矩不一样（看 CPU 特性）
        const r = types.int_repr(t) ?? return false;
        if (r.data != .int) return false;
        const bits = r.data.int.bits;
        return bits > 128 or (bits == 128 and self.opts.platform.os == .windows);
    }

    pub fn ptr_t(self: *Emitter) *llvm.Type {
        return self.api.pointer_type_in_context(self.ctx, 0);
    }

    // usize：按目标的指针宽度（用户 2026-12-14 定 usize 跟着指针宽度；32 位目标上是 i32）
    pub fn usize_t(self: *Emitter) *llvm.Type {
        return self.api.int_type_in_context(self.ctx, self.api.pointer_size(self.dl) * 8);
    }

    pub fn int_t(self: *Emitter, bits: u32) *llvm.Type {
        return self.api.int_type_in_context(self.ctx, bits);
    }

    pub fn void_t(self: *Emitter) *llvm.Type {
        return self.api.void_type_in_context(self.ctx);
    }

    // 值的类型（标量）：iN、i1、float、ptr
    pub fn value_type(self: *Emitter, t: *Type) *llvm.Type {
        return switch (t.data) {
            .bool_ => self.int_t(1),
            .int, .enum_ => self.int_t(types.int_repr(t).!.data.int.bits),
            .float => |k| switch (k) {
                .f16 => self.api.half_type_in_context(self.ctx),
                .bf16 => self.api.b_float_type_in_context(self.ctx),
                .f32 => self.api.float_type_in_context(self.ctx),
                .f64 => self.api.double_type_in_context(self.ctx),
                .f80 => { // x87 的 80 位：只有 x86 有（类型比较 T == f80 照常能写，碰到这个类型的值才报）
                    if (!self.opts.platform.is_x86())
                        self.not_on_target("f80 (x87's 80-bit float) exists only on x86_64; use f64 or f128");
                    return self.api.x86_fp80_type_in_context(self.ctx);
                },
                .f128 => self.api.fp128_type_in_context(self.ctx),
            },
            .decimal => |k| self.int_t(k.bits()),
            .fixed => |f| self.value_type(f.int),
            .pointer => self.ptr_t(),
            .optional => |e| if (e.data == .pointer) self.ptr_t() else self.mem_type(t),
            .struct_ => |s| if (s.backing) |bt| self.value_type(bt) else self.mem_type(t),
            .vector => |v| self.api.vector_type(self.value_type(v.elem), v.len), // 矩阵也是 <R*C x T>
            .gpu_buffer => |g| self.gpu_buffer_type(g),
            .gpu_tex => |g| self.gpu_tex_type(g),
            else => self.mem_type(t),
        };
    }

    // 内存里的 bool：i8。着色器里是 i1（占的大小一样）：8 位的整数要声明 Int8 的能力，Vulkan 要设备开了才收——
    // 循环里改的 bool 局部变量优化完还是 i8 的 phi，没法事后删掉
    fn bool_mem_t(self: *Emitter) *llvm.Type {
        return self.int_t(if (self.opts.platform.arch == .spirv) 1 else 8);
    }

    // 内存里的类型：bool 是 i8，u3 这种扩成整字节（同 clang 的 _BitInt）
    pub fn mem_type(self: *Emitter, t: *Type) *llvm.Type {
        return switch (t.data) {
            .bool_ => self.bool_mem_t(),
            .int, .enum_ => self.int_t((types.int_repr(t).!.data.int.bits + 7) / 8 * 8),
            .float, .pointer, .decimal => self.value_type(t),
            .fixed => |f| self.mem_type(f.int),
            .slice, .interface_, .closure => self.pair_mem_t(t),
            .array => |r| self.api.array_type2(self.mem_type(r.elem), r.len),
            // 向量是 <N x T>（bool 在内存里是 <N x i8>）；矩阵在内存里是按列主序的数组（同 clang 的 matrix_type）
            .vector => |v| if (v.rows > 0) self.api.array_type2(self.mem_type(v.elem), v.len)
                else self.api.vector_type(self.mem_type(v.elem), v.len),
            .struct_ => |s| if (s.backing) |bt| self.mem_type(bt) else self.struct_type(t),
            .union_ => self.union_type(t),
            .optional => |e| if (e.data == .pointer) self.ptr_t() else self.pair2(self.mem_type(e), self.bool_mem_t()), // { T, 有没有 }
            .error_set => self.int_t(16),
            .error_union => |u| if (u.payload.data in .{ .void_, .noreturn }) self.int_t(16)
                else self.pair2(self.mem_type(u.payload), self.int_t(16)), // { T, 错误编号 }
            .gpu_buffer => |g| self.gpu_buffer_type(g),
            .gpu_tex => |g| self.gpu_tex_type(g),
            else => self.int_t(8),
        };
    }

    // GPU 的存储缓冲的句柄：target("spirv.VulkanBuffer", [0 x T], 12（StorageBuffer）, 可写)（同 clang 的 HLSL 的 RWStructuredBuffer）
    pub fn gpu_buffer_type(self: *Emitter, g: types.GpuBufferInfo) *llvm.Type {
        if (self.opts.platform.arch == .amdgcn) return self.api.pointer_type_in_context(self.ctx, 1); // AMD：global（addrspace(1)）里的地址
        // uniform 块：Uniform（2），内容是一个 T（[1 x T]：getpointer 下标 0 取它；std140 的布局由后端按成员对齐出）
        var tps = [_]?*llvm.Type{self.api.array_type2(self.unnamed(self.mem_type(g.elem)), if (g.uniform) 1 else 0)};
        var ints = [_]u32{ if (g.uniform) 2 else 12, if (g.writable) 1 else 0 };
        const name = "spirv.VulkanBuffer";
        return self.api.target_ext_type_in_context(self.ctx, name.ptr, &tps, 1, &ints, 2);
    }

    // 去掉名字的同一个结构体。缓冲的句柄用它：LLVM 链接几个模块时把样子一样的两个具名结构体（两种都是三个 vec4 的）并成一个，
    // 句柄的内建函数名里带着类型名，改名撞上就崩（IRMover，23.1.7；2026-12-26 引擎的着色器分成两个文件时撞到的）
    fn unnamed(self: *Emitter, t: *llvm.Type) *llvm.Type {
        const api = self.api;
        switch (api.get_type_kind(t)) {
            .array => return api.array_type2(self.unnamed(api.get_element_type(t).!), api.get_array_length2(t)),
            .struct_ => {},
            else => return t
        }
        var parts = List(?*llvm.Type).init(self.a);
        defer parts.deinit();
        for i in [0 as u32 .. api.count_struct_element_types(t)) {
            parts.push(self.unnamed(api.struct_get_type_at_index(t, i)));
        }
        return api.struct_type_in_context(self.ctx, parts.items.ptr, parts.items.len as u32, api.is_packed_struct(t));
    }

    // 纹理、采样器的句柄类型：target("spirv.Image", float, 1（2D）, 2（深度未知）, 0, 0, 1（采样的）, 0) / target("spirv.Sampler")（同 clang 的 HLSL 的 Texture2D、SamplerState）
    pub fn gpu_tex_type(self: *Emitter, g: types.GpuTexInfo) *llvm.Type {
        if (g.elem) |e| {
            var tps = [_]?*llvm.Type{self.value_type(e)};
            // Dim（1 = 2D、2 = 3D）、Depth（2 = 未知）、Arrayed、MS、Sampled（1）、Format（0 = 未知）
            var ints = [_]u32{
                if (g.dim == 1) 2 else if (g.dim == 3) 0 else if (g.dim == 4) 3 else 1, 2, if (g.dim == 2) 1 else 0, 0,
                1, 0
            };
            // 有符号整数的纹理是 spirv.SignedImage（像素类型 i32，同 clang 的 HLSL 的 Texture2D<int>），无符号的和浮点的是 spirv.Image
            const name = if (e.is_int() and e.data.int.is_signed) "spirv.SignedImage" else "spirv.Image";
            return self.api.target_ext_type_in_context(self.ctx, name.ptr, &tps, 1, &ints, 6);
        }
        const name = "spirv.Sampler";
        return self.api.target_ext_type_in_context(self.ctx, name.ptr, null, 0, null, 0);
    }

    // 着色器资源（模块变量 @group(g) @binding(b) var x: gpu.Buffer(T) / Uniform(T)）的句柄：用到的地方现造（同计算核入口里造参数的句柄）
    pub fn resource_handle(self: *Emitter, g: *hir.Global) *llvm.Value {
        if (self.opts.platform.arch != .spirv)
            self.todo("shader resources (@group / @binding) are for the SPIR-V target");
        const b = g.binding.!;
        const ht = self.value_type(g.ty.!);
        const name_ptr = self.api.build_global_string_ptr(self.b, self.z(g.symbol), ""); // 整个程序里不重的名字，理由同 kernel_entry
        return self.call_intrinsic("llvm.spv.resource.handlefrombinding", &.{ht}, &.{
            self.i32_const(b[0]), self.i32_const(b[1]), self.i32_const(1), self.i32_const(0), name_ptr
        });
    }

    pub fn pair2(self: *Emitter, x: *llvm.Type, y: *llvm.Type) *llvm.Type {
        var xs = [_]?*llvm.Type{ x, y };
        return self.api.struct_type_in_context(self.ctx, &xs, 2, 0);
    }

    // 切片是（指针, 长度），标量的 ?T 是（值, 有没有），标量的 !T 是（值, 错误编号），接口值和 Fn 是两个指针
    pub fn pair_parts(self: *Emitter, t: *Type) [2]Part {
        const p = self.ptr_t();
        return switch (t.data) {
            .slice => .{ .{ .mem = p, .val = p }, .{ .mem = self.usize_t(), .val = self.usize_t() } },
            .interface_, .closure => .{ .{ .mem = p, .val = p }, .{ .mem = p, .val = p } },
            .error_union => |u| .{ self.part_of(u.payload), .{ .mem = self.int_t(16), .val = self.int_t(16) } },
            else => .{ self.part_of(t.data.optional), self.has_part() },
        };
    }

    // ?T 里的“有没有”：内存里 i8、值是 i1
    pub fn has_part(self: *Emitter) Part {
        return .{ .mem = self.bool_mem_t(), .val = self.int_t(1), .is_bool = true };
    }

    fn part_of(self: *Emitter, t: *Type) Part {
        const it = types.int_repr(t);
        return .{
            .mem = self.mem_type(t),
            .val = self.value_type(t),
            .sext = it != null and it.data.int.is_signed,
            .is_bool = t.data == .bool_
        };
    }

    pub fn pair_mem_t(self: *Emitter, t: *Type) *llvm.Type {
        const ps = self.pair_parts(t);
        return self.pair2(ps[0].mem, ps[1].mem);
    }

    // 成对的值作为返回值：两个值放寄存器返回
    pub fn pair_val_t(self: *Emitter, t: *Type) *llvm.Type {
        const ps = self.pair_parts(t);
        return self.pair2(ps[0].val, ps[1].val);
    }

    // 结构体：字段照声明的顺序。@align：在要对齐的字段前面（类型上的写在最前面）放一个零长的 [0 x <n x i8>]——大小是 0、对齐是 n，
    // LLVM 自己的布局（字段的偏移、整体的对齐和大小）就和 types.bsl 算的一样；字段在 IR 里的下标跟着挪（field_slot）
    pub fn struct_type(self: *Emitter, t: *Type) *llvm.Type {
        if (self.named.get(t)) |s| return s;
        const st = t.data.struct_;
        const s = self.api.struct_create_named(self.ctx, self.z(st.named.name));
        self.named.put(self.a, t, s);
        var fields = List(?*llvm.Type).init(self.a);
        defer fields.deinit();
        var slots = List(u32).init(self.a);
        defer slots.deinit();
        if (st.gpu != 0) { // @layout(.std430 / .std140 / .scalar)：在算好的偏移上放字段，前面补字节
            const lay = types.gpu_layout(st, null);
            // GPU 的模块里不撑对齐：偏移由 SPIR-V 的后端按字段出（Offset 修饰），[0 x …] 在 SPIR-V 里也写不出来
            const gpu_target = self.opts.platform.is_gpu();
            if (lay.align > 1 and !gpu_target) fields.push(self.aligner(lay.align as u32));
            var at: u64 = 0;
            for f, i in st.fields.items, [0..) {
                const off = types.gpu_layout(st, i).offset;
                if (off > at) fields.push(self.gpu_pad(off - at, gpu_target));
                slots.push(fields.items.len as u32);
                const storage = self.gpu_storage(f.ty, st.gpu);
                fields.push(storage);
                at = off + self.alloc_size(storage);
            }
            if (lay.size > at) fields.push(self.gpu_pad(lay.size - at, gpu_target));
            self.slots.put(self.a, t, mem.dupe(self.names.allocator(), u32, slots.items));
            self.api.struct_set_body(s, fields.items.ptr, fields.items.len as u32, 0);
            return s;
        }
        if (st.align > 1) fields.push(self.aligner(st.align));
        for f in st.fields.items {
            if (f.align > 1) fields.push(self.aligner(f.align));
            slots.push(fields.items.len as u32);
            // void 的字段不占地方（按编译档选成 void 的字段：std.core.sync 的锁 release 档里的持有者）
            fields.push(if (f.ty.data == .void_) self.pair0() else self.mem_type(f.ty));
        }
        if (fields.items.len != st.fields.items.len)
            self.slots.put(self.a, t, mem.dupe(self.names.allocator(), u32, slots.items));
        self.api.struct_set_body(s, fields.items.ptr, fields.items.len as u32, if (st.byte_packed) 1 else 0); // @layout(.packed)：按字节紧排
        return s;
    }

    // GPU 布局的结构体里字段的存放类型：三个分量的向量是 [3 x T]（<3 x T> 按 16 字节占地方）；按 <3 x T> 读写只碰 12 字节。
    // 标量块布局（.scalar）里向量、矩阵只按分量对齐：都按分量的数组放（<4 x float> 的 16 字节对齐会让 LLVM 在前面补空）
    fn gpu_storage(self: *Emitter, t: *Type, rule: u8) *llvm.Type {
        if (t.data is .vector v) {
            const et = self.mem_type(v.elem);
            if (rule == 3)
                return self.api.array_type2(
                    et,
                    self.api.store_size_of_type(self.dl, self.mem_type(t)) / self.api.store_size_of_type(self.dl, et)
                );
            if (v.rows == 0 and v.len == 3) return self.api.array_type2(et, 3);
        }
        return self.mem_type(t);
    }

    // GPU 布局里补的 n 个空字节：宿主上是 [n x i8]；GPU 的模块里按 [n/4 x i32]（8 位的存储要 Int8 能力和设备的特性，GPU 布局的偏移都按 4 对齐）
    fn gpu_pad(self: *Emitter, n: u64, gpu_target: bool) *llvm.Type {
        if (gpu_target and n % 4 == 0) return self.api.array_type2(self.int_t(32), n / 4);
        return self.api.array_type2(self.int_t(8), n);
    }

    pub fn pair0(self: *Emitter) *llvm.Type {
        return self.api.struct_type_in_context(self.ctx, null, 0, 0);
    }

    // 大小是 0、对齐是 n 的元素：[0 x <n x i8>]。目标的 datalayout 给 n 字节的向量写了别的对齐时（s390x 的 128 位向量按 8 对齐），
    // 换成没写明的长度 <3n/4 x i8>（没写明的按自然对齐：存放大小向上取到 2 的幂，正好是 n）
    pub fn aligner(self: *Emitter, n: u32) *llvm.Type {
        const api = self.api;
        var v = api.vector_type(self.int_t(8), n);
        if (api.abi_alignment_of_type(self.dl, v) != n and n >= 4) v = api.vector_type(self.int_t(8), n / 4 * 3);
        if (api.abi_alignment_of_type(self.dl, v) != n)
            self.todo(fmt.alloc_print(self.names.allocator(), $"an alignment of {n} on {self.opts.platform.name()}"));
        return api.array_type2(v, 0);
    }

    // 结构体 t 的第 i 个字段在 IR 里是第几个元素
    pub fn field_slot(self: *Emitter, t: *Type, i: usize) u32 {
        if (self.slots.get(t)) |s| return s[i];
        return i as u32;
    }

    // 联合：{ 标签, 载荷 }。载荷放对齐要求最高的那个变体的类型（一样高的取大的），再补到最大的载荷那么大（同 clang 放 C 的 union）；
    // 读写载荷都是在第 1 个元素的地址上按变体自己的类型读写
    pub fn union_type(self: *Emitter, t: *Type) *llvm.Type {
        if (self.named.get(t)) |s| return s;
        const ut = t.data.union_;
        const s = self.api.struct_create_named(self.ctx, self.z(ut.named.name));
        self.named.put(self.a, t, s);
        var best: ?*llvm.Type = null;
        var max_size: u64 = 0;
        for v in ut.variants.items {
            if (v.payload.data == .void_ or v.payload.data == .error_) continue;
            const pt = self.mem_type(v.payload);
            const sz = self.alloc_size(pt);
            max_size = #max(max_size, sz);
            if (best) |bt| {
                const al = self.api.abi_alignment_of_type(self.dl, pt);
                const bal = self.api.abi_alignment_of_type(self.dl, bt);
                if (al > bal or (al == bal and sz > self.alloc_size(bt))) best = pt;
            } else {
                best = pt;
            }
        }
        var members = List(?*llvm.Type).init(self.a);
        defer members.deinit();
        members.push(self.mem_type(ut.tag.!));
        if (best) |bt| {
            members.push(bt);
            const extra = max_size - self.alloc_size(bt);
            if (extra != 0) members.push(self.api.array_type2(self.int_t(8), extra));
        }
        self.api.struct_set_body(s, members.items.ptr, members.items.len as u32, 0);
        return s;
    }

    pub fn alloc_size(self: *Emitter, t: *llvm.Type) u64 {
        return self.api.abi_size_of_type(self.dl, t);
    }

    pub fn size_of(self: *Emitter, t: *Type) u64 {
        return self.alloc_size(self.mem_type(t));
    }

    pub fn align_of(self: *Emitter, t: *Type) u32 {
        return self.api.abi_alignment_of_type(self.dl, self.mem_type(t));
    }

    // ------------------------------------------------------------ 常量

    // 整数常量：v 截到 ty 的位宽（宽的拆成 64 位的字，512 位以上按符号补）。
    // 窄的要先截掉多出来的位：LLVMConstInt 不带符号扩展时不清高位（LLVM 23 的 APInt 不再隐式截断），
    // 留着的话常量折叠会按 64 位算（#pop_count(-1 as i8) 折成 64、#clz 折成 200）
    pub fn int_const(self: *Emitter, ty: *llvm.Type, v: i512) *llvm.Value {
        const bits = self.api.get_int_type_width(ty);
        if (bits < 64) return self.api.const_int(ty, #trunc(u64, v) & ((1 as u64) << (bits as u6)) - 1, 0);
        if (bits == 64) return self.api.const_int(ty, #trunc(u64, v), 0);
        const n = (bits + 63) / 64;
        const words = mem.alloc(self.names.allocator(), u64, n);
        for *w, k in words, [0..) {
            w.* = if (k < 8) #trunc(u64, v >> ((64 * k) as u9)) else if (v < 0) ~(0 as u64) else 0;
        }
        return self.api.const_int_of_arbitrary_precision(ty, n, words.ptr);
    }

    // usize 的常量（长度、大小、下标）
    pub fn usize_const(self: *Emitter, v: u64) *llvm.Value {
        return self.api.const_int(self.usize_t(), v, 0);
    }

    pub fn i32_const(self: *Emitter, v: u32) *llvm.Value {
        return self.api.const_int(self.int_t(32), v, 0);
    }

    pub fn bool_const(self: *Emitter, v: bool) *llvm.Value {
        return self.api.const_int(self.int_t(1), if (v) 1 else 0, 0);
    }

    pub fn null_ptr(self: *Emitter) *llvm.Value {
        return self.api.const_pointer_null(self.ptr_t());
    }

    // 整数 / 枚举 / packed struct 的常量在内存里的样子（扩到整字节；v 是类型的位宽里的值，截断就是按符号扩）
    pub fn mem_int(self: *Emitter, t: *Type, v: i512) *llvm.Value {
        return self.int_const(self.mem_type(t), v);
    }

    // 字符串字面量：末尾带 0 的私有常量（给 C 也能用），一样的只放一份
    pub fn string_global(self: *Emitter, s: []const u8) *llvm.Value {
        if (self.strings.get(s)) |g| return g;
        const init = self.api.const_string_in_context2(self.ctx, s.ptr, s.len, 0);
        const g = self.private_const(init, ".str", 1);
        self.strings.put(self.a, s, g);
        return g;
    }

    fn private_const(self: *Emitter, init: *llvm.Value, name: [*:0]const u8, align: u32) *llvm.Value {
        const g = self.api.add_global(self.m, self.api.type_of(init), name);
        self.api.set_initializer(g, init);
        self.api.set_global_constant(g, 1);
        self.api.set_linkage(g, .private);
        self.api.set_unnamed_address(g, .global);
        self.api.set_alignment(g, align);
        return g;
    }

    // 切片的底层数组也是独立全局，必须和具名全局一样按实际载荷布局。
    // 否则含联合的元素会把 packed 常量塞进不匹配的 LLVM 结构体，ThinLTO 读回时拒绝。
    pub fn const_array(self: *Emitter, cs: *hir.Expr) *llvm.Value {
        if (self.const_arrays.get(cs)) |g| return g;
        const g = self.private_const(self.laid_out(cs, cs.ty), "slice", self.align_of(cs.ty));
        self.const_arrays.put(self.a, cs, g);
        return g;
    }

    fn const_struct(self: *Emitter, xs: []?*llvm.Value) *llvm.Value {
        return self.api.const_struct_in_context(self.ctx, xs.ptr, xs.len as u32, 0);
    }

    // f80 / f128 的常量：位模式的整数按位转成浮点（f64 装不下的值，const_real 给不了）
    pub fn const_float_bits(self: *Emitter, ty: *llvm.Type, bits: u128) *llvm.Value {
        const width: u32 = if (self.api.get_type_kind(ty) == .x86_fp80) 80 else 128;
        const words = [2]u64{ #trunc(u64, bits), #trunc(u64, bits >> 64) };
        return self.api.const_bit_cast(self.api.const_int_of_arbitrary_precision(self.int_t(width), 2, &words), ty);
    }

    // 有理数字面量转 f64：RatBig 的运算从自己绑的 arena 分配临时的大整数，字面量绑在世界的常量区（World.consts，几个出码的线程共用、
    // 不是线程安全的）：拷一份到这个线程自己的 arena 上再算，不碰共用的（Windows CI 上浮点常量的指数位被清成 1；2026-12-19）
    pub fn rat_to_f64(r: *const math.RatBig) f64 {
        var local = mem.Arena.init(mem.c_allocator());
        defer local.deinit();
        const copy = math.RatBig{
            .num = math.IntBig.from_slice(&local, r.num.mag, r.num.neg),
            .den = math.IntBig.from_slice(&local, r.den.mag, false)
        };
        return copy.to_f64();
    }

    // 编译期常量 → 内存里的样子（全局变量的初值）
    pub fn constant(self: *Emitter, e: *hir.Expr, t: *Type) *llvm.Value {
        switch (e.data) {
            .int => |v| return self.mem_int(t, v),
            .float => |v| return self.api.const_real(self.mem_type(t), v),
            .float_bits => |v| return self.const_float_bits(self.mem_type(t), v),
            .rat => |r| return self.api.const_real(self.mem_type(t), Emitter.rat_to_f64(r)),
            .bool_ => |v| return self.api.const_int(self.bool_mem_t(), if (v) 1 else 0, 0),
            .str => |s| {
                var xs = [_]?*llvm.Value{ self.string_global(s), self.usize_const(s.len) };
                return self.const_struct(&xs);
            },
            .const_slice => |arr| {
                var xs = [_]?*llvm.Value{ self.const_array(arr), self.usize_const(arr.ty.data.array.len) };
                return self.const_struct(&xs);
            },
            .error_const => |name| return self.api.const_int(self.int_t(16), self.error_code(name), 0),
            .opt_wrap => |x| {
                const inner = self.constant(x, t.data.optional);
                if (t.data.optional.data == .pointer) return inner;
                var xs = [_]?*llvm.Value{ inner, self.api.const_int(self.bool_mem_t(), 1, 0) };
                return self.const_struct(&xs);
            },
            .err_wrap_ok, .err_wrap_err => { // {载荷, 错误码}，码是 0 就是没错；载荷是 void 的只有码
                const u = t.data.error_union.payload;
                const failed = e.data is .err_wrap_err;
                const code = if (e.data is .err_wrap_err x) self.constant(x, x.ty)
                    else self.api.const_int(self.int_t(16), 0, 0);
                if (u.data in .{ .void_, .noreturn }) return code;
                const held = if (failed) self.api.const_null(self.mem_type(u))
                    else self.constant(e.data.err_wrap_ok.!, u);
                var xs = [_]?*llvm.Value{ held, code };
                return self.const_struct(&xs);
            },
            .fn_ref => |f| { // 全局的 *fn：按 C 约定的转接函数的地址
                if (e.ty.data == .closure) { // Fn 是一对：函数、空的上下文
                    var xs = [_]?*llvm.Value{ self.declare(f).func, self.null_ptr() };
                    return self.const_struct(&xs);
                }
                if (fn_sig(e.ty)) |sig| return cabi.c_fn_ptr(self, f, sig);
                return self.declare(f).func;
            },
            .addr_of => |x| return self.const_address(x),
            .slice => |x| { // 全局数组的一段
                const arr = x.base.ty.data.array;
                const lo = hir.const_int(x.lo).! as u64;
                const hi = if (x.hi) |h| hir.const_int(h).! as u64 else arr.len;
                const at = self.offset_address(self.const_address(x.base), lo * self.size_of(arr.elem));
                var xs = [_]?*llvm.Value{ at, self.usize_const(hi - lo) };
                return self.const_struct(&xs);
            },
            .global => return self.laid_out(e, t),
            .intrinsic => |it| // #ptr_from_int(常量)
                return self.api.const_int_to_ptr(
                    self.int_const(self.usize_t(), hir.const_int(it.args[0]).!), self.ptr_t()
                ),
            .cast => |x| {
                if (x.kind == .slice_ptr and x.value.data == .str) return self.string_global(x.value.data.str); // "…" 当 [*:0]const u8：字面量的地址
                if (x.kind == .slice_ptr and x.value.data == .const_slice)
                    return self.const_array(x.value.data.const_slice); // 编译期算出的 *const T：常量数组的地址
                if (x.kind == .slice_ptr)
                    return self.api.get_aggregate_element(self.constant(x.value, x.value.ty), 0); // arr[1..].ptr
                if (x.kind == .array_ptr_to_slice) { // &arr 当切片
                    const n = x.value.ty.data.pointer.elem.data.array.len;
                    var xs = [_]?*llvm.Value{ self.constant(x.value, x.value.ty), self.usize_const(n) };
                    return self.const_struct(&xs);
                }
                return self.constant(x.value, t);
            },
            .struct_init => |fields| {
                const lt = self.struct_type(t);
                const n = self.api.count_struct_element_types(lt);
                const elems = mem.alloc(self.names.allocator(), ?*llvm.Value, n);
                for *x in elems { x.* = null; }
                for x, i in fields, [0..) {
                    const slot = self.field_slot(t, i);
                    var c1 = self.constant(x, t.data.struct_.fields.items[i].ty);
                    const at = self.api.struct_get_type_at_index(lt, slot);
                    // GPU 布局里按 [3 x T] 放的向量：常量也拆成数组
                    if (self.api.get_type_kind(at) == .array
                            and self.api.get_type_kind(self.api.type_of(c1)) == .vector) {
                        const lanes_n = self.api.get_array_length2(at);
                        const lanes = mem.alloc(self.names.allocator(), ?*llvm.Value, lanes_n as usize);
                        for *l, k in lanes, [0..) { l.* = self.api.get_aggregate_element(c1, k as u32); }
                        c1 = self.api.const_array2(self.api.get_element_type(at).!, lanes.ptr, lanes_n);
                    }
                    elems[slot] = c1;
                }
                for *x, j in elems, [0..) {
                    if (x.* == null) x.* = self.api.const_null(self.api.struct_get_type_at_index(lt, j as u32)); // @align 的对齐元素
                }
                return self.api.const_named_struct(lt, elems.ptr, n);
            },
            .array_init => |xs| {
                const et = switch (t.data) {
                    .vector => |v| v.elem,
                    else => t.data.array.elem,
                };
                const elems = mem.alloc(self.names.allocator(), ?*llvm.Value, xs.len);
                for x, i in xs, [0..) { elems[i] = self.constant(x, et); }
                if (t.data == .vector and t.data.vector.rows == 0)
                    return self.api.const_vector(elems.ptr, xs.len as u32);
                return self.api.const_array2(self.mem_type(et), elems.ptr, xs.len);
            },
            .union_init => return self.laid_out(e, t),
            else => return self.api.const_null(self.mem_type(t)), // undefined、opt_none：全 0
        }
    }

    // 地址常量（全局的初值里的 &g、&g.f、&g[2]；检查器的 hir.static_place 认过）：全局变量的地址加上按字节算的偏移——
    // 含联合的全局定义时换成按偏移拼的类型（retype_global），按字节算不受它影响
    fn const_address(self: *Emitter, x: *hir.Expr) *llvm.Value {
        var off: u64 = 0;
        var at = x;
        while (at.data != .global) {
            if (at.data is .field f) {
                const lt = self.struct_type(f.base.ty);
                off += self.api.offset_of_element(self.dl, lt, self.field_slot(f.base.ty, f.index));
                at = f.base;
            } else {
                const ix = at.data.index;
                off += (hir.const_int(ix.index).! as u64) * self.size_of(ix.base.ty.data.array.elem);
                at = ix.base;
            }
        }
        return self.offset_address(self.global(at.data.global), off);
    }

    // 常量地址往后 off 个字节
    fn offset_address(self: *Emitter, base: *llvm.Value, off: u64) *llvm.Value {
        if (off == 0) return base;
        var idx = [_]?*llvm.Value{self.usize_const(off)};
        return self.api.const_in_bounds_gep2(self.int_t(8), base, &idx, 1);
    }

    // 错误名的切片表：按编号排的 { 指针, 长度 }（[0] 空着），#error_name 按编号取；一个模块一份
    pub fn error_slices(self: *Emitter) *llvm.Value {
        if (self.api.get_named_global(self.m, "bs.error_slices")) |g| return g;
        const rows = mem.alloc(self.names.allocator(), ?*llvm.Value, self.error_list.len);
        for n, i in self.error_list, [0..) {
            var xs = [_]?*llvm.Value{ self.string_global(n), self.usize_const(n.len) };
            rows[i] = self.const_struct(&xs);
        }
        const st = self.pair2(self.ptr_t(), self.usize_t());
        const init = self.api.const_array2(st, rows.ptr, rows.len);
        const g = self.api.add_global(self.m, self.api.type_of(init), "bs.error_slices");
        self.api.set_initializer(g, init);
        self.api.set_global_constant(g, 1);
        self.api.set_linkage(g, .internal);
        return g;
    }

    // 错误名字表：按编号排的 C 字符串（[0] 空着），给运行时打错误名；一个模块一份
    pub fn error_names(self: *Emitter) *llvm.Value {
        if (self.api.get_named_global(self.m, "bs.error_names")) |g| return g;
        const names = mem.alloc(self.names.allocator(), ?*llvm.Value, self.error_list.len);
        for n, i in self.error_list, [0..) { names[i] = self.string_global(n); }
        const init = self.api.const_array2(self.ptr_t(), names.ptr, names.len);
        const g = self.api.add_global(self.m, self.api.type_of(init), "bs.error_names");
        self.api.set_initializer(g, init);
        self.api.set_global_constant(g, 1);
        self.api.set_linkage(g, .internal);
        return g;
    }

    // ------------------------------------------------------------ 入口

    // C 的 main：初始化运行时，调 basalt 的 main；返回 u8 的就是退出码（用户 2026-12-26 定）；main 返回了错误：打出错误名和错误返回追踪，退出码 1（运行时的 bs_report_error）。
    // 裸机（syntax.md 第 19.3 节）是 int bs_main(void)：没有命令行、没有 C 的运行时，std 的嵌入式包的复位处理拷好 .data、清好 .bss 以后调它，
    // bs_report_error 也是那个包给的
    // 生成的 C 的入口（main / bs_main）：入口模块里已经有同名的声明时（测 std.crt 本身：crt.windows.bsl 的 extern fn main
    // 正好在入口模块里）给那个声明补上函数体，不另加一个（LLVM 会把新的改名成 main.1，main 就没有定义了）
    // C 的 main(argc, argv) 的符号名：wasm 上同 clang 叫 __main_argc_argv（wasi-libc 的 _start 调它；只叫 main 的是不带参数的那种）
    fn main_symbol(self: *Emitter) [*:0]const u8 {
        return if (self.opts.platform.os == .wasi) "__main_argc_argv" else "main";
    }

    fn c_entry(self: *Emitter, name: [*:0]const u8, fty: *llvm.Type) *llvm.Value {
        if (self.api.get_named_function(self.m, name)) |f| return f;
        return self.api.add_function(self.m, name, fty);
    }

    fn main_wrapper(self: *Emitter, main: *hir.Function) void {
        const api = self.api;
        const i32_t = self.int_t(32);
        const bare = self.opts.platform.is_bare();
        var ps = [_]?*llvm.Type{ i32_t, self.ptr_t() };
        const fty = api.function_type(i32_t, &ps, if (bare) 0 else 2, 0);
        const f = self.c_entry(if (bare) "bs_main" else self.main_symbol(), fty);
        self.common_attrs(f);
        self.func = f;
        if (bare) self.interrupt_table();
        self.at_end(self.new_block("entry"));
        debug.wrapper(self, f, "main");
        if (!bare) {
            const init = self.runtime("bs_rt_init", self.void_t(), &.{ i32_t, self.ptr_t() }, false);
            _ = self.call_rt(init, &.{ api.get_param(f, 0), api.get_param(f, 1) });
        }
        const info = self.declare(main);
        const ret = main.ty.!.data.function.ret;
        const r = api.build_call2(self.b, info.ty, info.func, null, 0, "");
        var status: ?*llvm.Value = if (ret.data == .int) r else null; // main 返回的退出码（u8）
        if (ret.data is .error_union u) {
            const pair = u.payload.data == .int; // !u8：{ 值, 错误编号 }；!void 就是错误编号
            const code = if (pair) api.build_extract_value(self.b, r, 1, "") else r;
            const bad = self.new_block("error");
            const ok = self.new_block("ok");
            _ = self.cond_br(api.build_i_cmp(self.b, .ne, code, api.const_int(self.int_t(16), 0, 0), ""), bad, ok);
            self.at_end(bad);
            self.report_main_error(code, self.error_names());
            self.at_end(ok);
            if (pair) status = api.build_extract_value(self.b, r, 0, "");
        }
        _ = api.build_ret(self.b, if (status) |v| api.build_z_ext(self.b, v, i32_t, "") else self.i32_const(0));
        debug.end_function(self);
        self.func = null;
    }
    fn report_main_error(self: *Emitter, code: *llvm.Value, names: *llvm.Value) void {
        const report = self.runtime("bs_report_error", self.int_t(32), &.{ self.int_t(16), self.ptr_t() }, false);
        self.zext_param(report.func, 0);
        const status = self.call_rt(report, &.{ code, names });
        self.zext_arg(status, 0);
        _ = self.api.build_ret(self.b, status);
    }

    // 裸机：外设中断那段向量表（syntax.md 第 19.3 节）——根包 "interrupts" 按编号排的名字，每格是那个处理函数（@interrupt(.名字) 导出的；
    // 没写的由链接脚本 PROVIDE 到 DefaultHandler，空着的编号直接是 DefaultHandler）。放在 .vector_table.interrupts，接在内核的异常后面；
    // 外部可见、名字 __INTERRUPTS（链接脚本 EXTERN 它，LTO 不删）
    fn interrupt_table(self: *Emitter) void {
        const api = self.api;
        const names = self.w.prog.interrupts.items;
        if (names.len == 0) return;
        const fty = api.function_type(self.void_t(), null, 0, 0);
        var slots = mem.alloc(self.a, ?*llvm.Value, names.len);
        for n, i in names, [0..) {
            const name = if (n.len == 0) "DefaultHandler" else n;
            slots[i] = api.get_named_function(self.m, self.z(name)) ?? api.add_function(self.m, self.z(name), fty);
        }
        const arr_t = api.array_type2(self.ptr_t(), names.len as u64);
        const g = api.add_global(self.m, arr_t, "__INTERRUPTS");
        api.set_initializer(g, api.const_array2(self.ptr_t(), slots.ptr, names.len as u64));
        api.set_global_constant(g, 1);
        api.set_section(g, ".vector_table.interrupts");
        api.set_alignment(g, 4);
        mem.free(self.a, slots);
    }

    // 测试构建的 C main（build.md 第 3 节）：测试表（运行时的 BsTest：名字、函数、文件、行、表测试的函数、组数、模糊测试块的函数、
    // 语料文件夹、标签）交给 bs_test_main（std.diag.runner 里 basalt 写的运行器：筛选、几个线程并行跑、按先后打结果）
    // 或 bs_bench_main（std.core.diag.bench：采样、统计、和基线比）
    fn test_main(self: *Emitter) void {
        const rows = self.test_rows();
        const api = self.api;
        const p = self.ptr_t();
        const i32_t = self.int_t(32);
        var fields = [_]?*llvm.Type{ p, p, p, i32_t, p, i32_t, p, p, p };
        const row_t = api.struct_type_in_context(self.ctx, &fields, 9, 0);
        var vals = List(?*llvm.Value).init(self.a);
        defer vals.deinit();
        const none = self.null_ptr();
        for r in rows {
            var row = [_]?*llvm.Value{
                self.string_global(r.name), self.fn_or_null(r.plain), self.string_global(r.file),
                self.i32_const(r.line), self.fn_or_null(r.table), self.i32_const(r.cases), self.fn_or_null(r.fuzz),
                if (r.corpus) |dir| self.string_global(dir) else none, self.string_global(r.tags)
            };
            vals.push(api.const_struct_in_context(self.ctx, &row, 9, 0));
        }
        const init = api.const_array2(row_t, vals.items.ptr, vals.items.len);
        const table = api.add_global(self.m, api.type_of(init), "bs.tests");
        api.set_initializer(table, init);
        api.set_global_constant(table, 1);
        api.set_linkage(table, .internal);
        const bare = self.opts.platform.is_bare(); // 裸机：int bs_main(void)，没有命令行（裸的 wasm 的运行器自己问宿主要）、没有 bs_rt_init
        var ps = [_]?*llvm.Type{ i32_t, p };
        const f = self.c_entry(
            if (bare) "bs_main" else self.main_symbol(), api.function_type(i32_t, &ps, if (bare) 0 else 2, 0)
        );
        self.common_attrs(f);
        self.func = f;
        self.at_end(self.new_block("entry"));
        debug.wrapper(self, f, "main");
        if (!bare) {
            const init_rt = self.runtime("bs_rt_init", self.void_t(), &.{ i32_t, p }, false);
            _ = self.call_rt(init_rt, &.{ api.get_param(f, 0), api.get_param(f, 1) });
        }
        const run = self.runtime(
            if (self.opts.benches) "bs_bench_main" else "bs_test_main",
            i32_t,
            &.{ p, i32_t, i32_t, p, p },
            false
        );
        const argc = if (bare) self.i32_const(0) else api.get_param(f, 0);
        const argv = if (bare) self.null_ptr() else api.get_param(f, 1);
        _ = api.build_ret(
            self.b,
            self.call_rt(run, &.{ table, self.i32_const(rows.len as u32), argc, argv, self.error_names() })
        );
        debug.end_function(self);
        self.func = null;
    }

    // 测试表的行：按函数的先后，只收这次跑的（test 或 bench）；标签是 @tag 的名字，逗号分开
    fn test_rows(self: *Emitter) []const TestRow {
        var rows = self.names.list(TestRow);
        for f in self.w.functions.items {
            const t = f.test_decl ?? continue;
            if (t.is_bench != self.opts.benches) continue;
            const plain = t.table == null and !t.is_fuzz;
            var tags = self.names.list(u8);
            for at in t.attrs {
                if (at.name != "tag") continue;
                for x in at.args {
                    if (x.data != .enum_lit) continue;
                    if (tags.len() > 0) tags.push(',');
                    tags.append_slice(x.data.enum_lit);
                }
            }
            const at: Span = .{ .unit = f.unit, .begin = t.name_span.begin, .end = t.name_span.end };
            const corpus = if (t.is_fuzz) self.corpus_dir(f.unit, t.name) else null;
            rows.push(.{
                .name = t.name,
                .plain = if (plain) f else null,
                .file = self.path_of(at),
                .line = self.line(at),
                .table = if (t.table != null) f else null,
                .cases = f.test_cases,
                .fuzz = if (t.is_fuzz) f else null,
                .corpus,
                .tags = tags.items()
            });
        }
        return rows.items();
    }

    fn fn_or_null(self: *Emitter, f: ?*hir.Function) *llvm.Value {
        return if (f) |g| self.declare(g).func else self.null_ptr();
    }

    fn corpus_dir(self: *Emitter, unit: u32, name: []const u8) []const u8 {
        return self.w.prog.corpus_dir(self.names.allocator(), unit, name);
    }

    // basalt fuzz：没有 main（libFuzzer 自己带），生成它要的两个函数——
    //   int LLVMFuzzerInitialize(int *argc, char ***argv)：运行时初始化
    //   int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)：调这个模糊测试块（返回了错误、漏了内存在运行时里按崩溃算）
    fn fuzz_main(self: *Emitter, block: *hir.Function) void {
        const api = self.api;
        const p = self.ptr_t();
        const i32_t = self.int_t(32);
        var init_ps = [_]?*llvm.Type{ p, p };
        const init = api.add_function(self.m, "LLVMFuzzerInitialize", api.function_type(i32_t, &init_ps, 2, 0));
        self.common_attrs(init);
        self.func = init;
        self.at_end(self.new_block("entry"));
        debug.no_location(self);
        const rt_init = self.runtime("bs_fuzz_init", i32_t, &.{ p, p }, false);
        _ = api.build_ret(self.b, self.call_rt(rt_init, &.{ api.get_param(init, 0), api.get_param(init, 1) }));
        var one_ps = [_]?*llvm.Type{ p, self.usize_t() };
        const one = api.add_function(self.m, "LLVMFuzzerTestOneInput", api.function_type(i32_t, &one_ps, 2, 0));
        self.common_attrs(one);
        self.func = one;
        self.at_end(self.new_block("entry"));
        debug.no_location(self);
        const run = self.runtime("bs_fuzz_one", i32_t, &.{ p, p, self.usize_t(), p }, false);
        _ = api.build_ret(
            self.b,
            self.call_rt(run, &.{
                self.declare(block).func, api.get_param(one, 0), api.get_param(one, 1), self.error_names()
            })
        );
        self.func = null;
    }

    // 调试器用的（runtime/basalt_lldb.py 按名字找）：错误名字表的地址，错误联合里的编号显示成 error.名字；debug 档、入口模块一份，
    // 没人引用也留着（llvm.used）
    fn debug_tables(self: *Emitter) void {
        const api = self.api;
        const g = api.add_global(self.m, self.ptr_t(), "bs_debug_error_names");
        api.set_initializer(g, self.error_names());
        api.set_global_constant(g, 1);
        var used = [_]?*llvm.Value{g};
        const init = api.const_array2(self.ptr_t(), &used, 1);
        const u = api.add_global(self.m, api.type_of(init), "llvm.used");
        api.set_initializer(u, init);
        api.set_linkage(u, .appending);
        api.set_section(u, "llvm.metadata");
    }

    // ------------------------------------------------------------ 全局变量

    // 全局变量：别的模块的、C 里定义的只声明（同一个名字已经有了就用它）；这个模块的定义出来。
    // 整个程序一起生成时（emit_all）先被别的模块用到的、到它自己的模块时再补上定义
    pub fn global(self: *Emitter, g: *hir.Global) *llvm.Value {
        const defines = g.unit == self.unit and !g.is_extern;
        if (self.globals.get(g)) |gv| {
            if (defines and self.api.get_initializer(gv) == null) self.define_global(g, gv);
            return gv;
        }
        const t = g.ty.!;
        if (g.shared) { // GPU 的工作组共享内存：addrspace(3)，没有初值（同 clang 的 HLSL 的 groupshared）
            const sv = self.api.add_global_in_address_space(self.m, self.mem_type(t), self.z(g.symbol), 3);
            self.api.set_initializer(sv, self.api.get_poison(self.mem_type(t)));
            self.api.set_linkage(sv, .internal);
            self.globals.put(self.a, g, sv);
            return sv;
        }
        const gv = self.api.get_named_global(self.m, self.z(g.symbol))
            ?? self.api.add_global(self.m, self.mem_type(t), self.z(g.symbol));
        if (!g.is_extern and !g.is_export) self.hide_symbol(gv); // 定义时改成 internal 的，LLVM 换回 default
        self.api.set_global_constant(gv, if (g.is_mut) 0 else 1);
        // 本模块定义的按偏好对齐放（同 C 的编译器对变量：i386 上 u64 / f64 的 ABI 对齐是 4、变量按 8，8 字节的原子才不会跨开）；
        // 别处定义的（extern 的、别的模块的）只按 ABI 对齐假设（C 的库只保证 ABI 对齐），AArch64 的
        // 读写的低 12 位重定位要求按访问的宽度对齐，多假设了链接不过。@align(64) 照写的来
        const natural = if (g.is_extern or !defines) self.align_of(t)
            else self.api.preferred_alignment_of_type(self.dl, self.mem_type(t));
        self.api.set_alignment(gv, #max(natural, g.align));
        if (g.is_threadlocal) self.api.set_thread_local(gv, 1);
        self.globals.put(self.a, g, gv);
        if (defines) {
            self.define_global(g, gv);
        } else if (self.opts.hot
                and !g.is_mut
                and !g.is_extern
                and !g.is_export
                and !g.is_threadlocal
                and g.init != null) {
            // 热重载：别的模块的常量在这里自带一份内容——只声明的话，表改了用它的函数看不出来（指纹没变），补丁里也还指着程序里旧的那份
            const init = self.laid_out(g.init, t);
            const own = if (self.api.type_of(init) != self.api.global_get_value_type(gv)) self.retype_global(
                g, gv, self.api.type_of(init)
            )
                else gv;
            self.api.set_initializer(own, init);
            self.api.set_linkage(own, .internal);
            return own;
        }
        return gv;
    }

    // 这个模块定义的全局变量：初值（为空是全 0）、链接、段、调试信息。先放一个全 0 的：初值里取自己的地址（var x = &x）时不再进来。
    // 含联合的初值是按偏移拼的 packed 结构体（类型和声明时的不一样）：换一个这个类型的全局变量，用到旧的地方都换成它
    fn define_global(self: *Emitter, g: *hir.Global, gv0: *llvm.Value) void {
        const t = g.ty.!;
        var gv = gv0;
        self.api.set_initializer(gv, self.api.const_null(self.mem_type(t)));
        if (g.init) |x| {
            const init = self.laid_out(x, t);
            if (self.api.type_of(init) != self.api.global_get_value_type(gv))
                gv = self.retype_global(g, gv, self.api.type_of(init));
            self.api.set_initializer(gv, init);
        }
        if (!g.is_export and !g.used_outside and !self.opts.all_external and !self.opts.hot)
            self.api.set_linkage(gv, .internal);
        if (g.is_export) self.expose(gv, g.unit);
        if (g.section.len != 0) self.api.set_section(gv, self.z(g.section));
        // Windows LLJIT 用模拟 TLS，CodeView 的全局变量记录仍会引用原来的 TLS 符号。
        // 只排除这条路径上运行时内部的 TLS 记录，用户源码、AOT 的调试信息照旧。
        const runtime_tls = self.opts.all_external
            and self.opts.platform.os == .windows
            and g.is_threadlocal
            and self.w.prog.units.items[g.unit].runtime;
        if (!runtime_tls) debug.global(self, g, gv);
    }

    fn retype_global(self: *Emitter, g: *hir.Global, old: *llvm.Value, t: *llvm.Type) *llvm.Value {
        const api = self.api;
        const ng = api.add_global(self.m, t, "");
        api.set_global_constant(ng, if (g.is_mut) 0 else 1);
        api.set_alignment(ng, api.get_alignment(old));
        if (g.is_threadlocal) api.set_thread_local(ng, 1);
        api.replace_all_uses_with(old, ng);
        api.delete_global(old);
        api.set_value_name2(ng, g.symbol.ptr, g.symbol.len);
        self.globals.put(self.a, g, ng);
        return ng;
    }

    // 含联合的常量：变体的载荷类型各不一样，没法用联合的 LLVM 类型造常量，就按 DataLayout 的偏移拼成 packed 的结构体
    // （大小和每个字节的位置都和类型一样；全局变量的对齐另外设）
    pub fn laid_out(self: *Emitter, x: *hir.Expr, t: *Type) *llvm.Value {
        if (x.data is .global g) return self.laid_out(g.init.!, t); // 初值里读别的常量全局（它的初值里有地址，检查器没折开）：再放一份
        if (!contains_union(t) or x.data == .undef) return self.constant(x, t);
        const api = self.api;
        var parts: RawList(?*llvm.Value) = .{};
        defer parts.deinit(self.a);
        var at: u64 = 0;
        switch (t.data) {
            .union_ => |ut| {
                const u = x.data.union_init;
                const tag = ut.tag.!;
                self.put_part(&parts, &at, 0, self.mem_int(tag, tag.data.enum_.members.items[u.variant].value));
                if (u.payload) |p|
                    self.put_part(
                        &parts, &at, api.offset_of_element(self.dl, self.union_type(t), 1),
                        self.laid_out(p, ut.variants.items[u.variant].payload)
                    );
            },
            .optional => |o| {
                if (x.data == .opt_wrap) {
                    self.put_part(&parts, &at, 0, self.laid_out(x.data.opt_wrap, o));
                    self.put_part(
                        &parts, &at, api.offset_of_element(self.dl, self.mem_type(t), 1),
                        api.const_int(self.bool_mem_t(), 1, 0)
                    );
                }
            },
            .error_union => |u| {
                if (x.data is .err_wrap_ok v)
                    if (v) |item| self.put_part(&parts, &at, 0, self.laid_out(item, u.payload));
                if (x.data is .err_wrap_err code)
                    self.put_part(
                        &parts, &at, api.offset_of_element(self.dl, self.mem_type(t), 1), self.constant(code, code.ty)
                    );
            },
            .struct_ => |st| {
                const lt = self.struct_type(t);
                for f, i in x.data.struct_init, [0..) {
                    self.put_part(
                        &parts, &at, api.offset_of_element(self.dl, lt, self.field_slot(t, i)),
                        self.laid_out(f, st.fields.items[i].ty)
                    );
                }
            },
            else => {
                const a = t.data.array;
                for el, i in x.data.array_init, [0..) {
                    self.put_part(&parts, &at, i * self.size_of(a.elem), self.laid_out(el, a.elem));
                }
            },
        }
        const size = self.size_of(t);
        if (size > at) parts.push(self.a, api.const_null(api.array_type2(self.int_t(8), size - at)));
        return api.const_struct_in_context(self.ctx, parts.items.ptr, parts.items.len as u32, 1);
    }

    // 在 off 处放 c：前面空着的补 0 字节
    fn put_part(self: *Emitter, parts: *RawList(?*llvm.Value), at: *u64, off: u64, part: *llvm.Value) void {
        if (off > at.*) parts.push(self.a, self.api.const_null(self.api.array_type2(self.int_t(8), off - at.*)));
        parts.push(self.a, part);
        // 占多少，不是写多少：紧凑的结构体里 LLVM 照样给 <3 x float> 留 16 字节（写 12）、给 x86_fp80 留 16（写 10）
        at.* = off + self.api.abi_size_of_type(self.dl, self.api.type_of(part));
    }

    // 浮点运算标 fast（@float_mode(.fast) 的函数、循环里）。着色器里没写 .strict 的标 contract：显卡的编译器可以把乘加合成一步、
    // 换结合的次序（GLSL、HLSL 默认也这样）；没标的出代码前加上 NoContraction（spirv/ops.bsl）——.strict 的和编译器自己展开的取整这些
    pub fn fp(self: *Emitter, inst: *llvm.Value) *llvm.Value {
        const flags = if (self.fast) fast_math_all
            else if (self.opts.platform.arch == .spirv and !self.strict) fast_math_contract else return inst;
        if (self.api.can_value_use_fast_math_flags(inst) != 0) self.api.set_fast_math_flags(inst, flags);
        return inst;
    }

    // @target(.{ … }) 的分派（syntax.md 第 6.2 节）：第一次调时按写的先后挑第一个这台机器支持的版本（#cpu_supports，都不支持用默认的）、
    // 存进 <符号>.impl，之后直接跳过去；参数原样转（musttail，签名和各版本一样）。两个线程同时第一次调各挑各的，挑出来的是同一个
    fn dispatch(self: *Emitter, f: *hir.Function) void {
        const api = self.api;
        const info = self.declare(f).*;
        const p = self.ptr_t();
        const slot = api.add_global(self.m, p, self.z(fmt.alloc_print(self.names.allocator(), $"{f.symbol}.impl")));
        api.set_initializer(slot, self.null_ptr());
        api.set_linkage(slot, .internal);
        self.func = info.func;
        const entry = self.new_block("entry");
        const pick = self.new_block("pick");
        const go = self.new_block("go");
        self.at_end(entry);
        debug.no_location(self);
        const cur = api.build_load2(self.b, p, slot, "");
        api.set_alignment(cur, 8);
        api.set_ordering(cur, .monotonic);
        _ = self.cond_br(api.build_is_null(self.b, cur, ""), pick, go);
        self.at_end(pick);
        const vs = f.versions.items;
        var chosen = self.declare(vs[^1]).func; // 默认的
        var i = vs.len - 1;
        while (i > 0) { // 从后往前套：写在前面的先查
            i -= 1;
            var ok: ?*llvm.Value = null;
            for x in f.version_checks[i] {
                const c1 = intrinsics.cpu_supports(self, x);
                ok = if (ok) |o| api.build_and(self.b, o, c1, "") else c1;
            }
            chosen = api.build_select(self.b, ok ?? self.bool_const(true), self.declare(vs[i]).func, chosen, "");
        }
        const st = api.build_store(self.b, chosen, slot);
        api.set_alignment(st, 8);
        api.set_ordering(st, .monotonic);
        self.br(go);
        self.at_end(go);
        const pick_fn = self.phi(p, &.{ cur, chosen }, &.{ entry, pick });
        var args = List(?*llvm.Value).init(self.a);
        for k in [0..api.count_params(info.func)) { args.push(api.get_param(info.func, k as u32)); }
        const call = api.build_call2(self.b, info.ty, pick_fn, args.items.ptr, args.items.len as u32, "");
        self.mark_bools(call, args.items);
        if (info.sret) self.mark_sret(call, f.ty.!.data.function.ret); // must_tail：sret 两边要一样
        api.set_tail_call_kind(call, if (self.opts.platform.indirect_musttail()) .must_tail else .tail); // ppc64le：普通的调用再返回
        if (api.get_type_kind(api.get_return_type(info.ty)) == .void) _ = api.build_ret_void(self.b)
        else _ = api.build_ret(self.b, call);
        self.func = null;
        args.deinit();
    }

    // ------------------------------------------------------------ 栈槽、读写

    pub fn new_slot(self: *Emitter, t: *Type, name: []const u8) *llvm.Value {
        return self.alloca(self.mem_type(t), self.align_of(t), name);
    }

    // 函数开头的栈槽（alloca 都放在 alloca_point 前面）。把构建器挪过去再挪回来会换掉当前的调试位置（LLVM 按插入点的指令定），
    // 这里存下、挪回来以后接着用；栈槽本身不带位置
    pub fn alloca(self: *Emitter, lt: *llvm.Type, al: u32, name: []const u8) *llvm.Value {
        // 只给块里的：函数最外面那层的、活到函数结束的（nested 是 0）要是拿了循环里用过的，转回来时那个块又写它
        const shares = self.nested != 0 and !self.opts.optimized and !self.opts.platform.is_gpu();
        const size = self.api.abi_size_of_type(self.dl, lt);
        if (shares)
            if (self.spare.items.index_where(|x| => x.size == size and x.al >= al)) |i| {
                const old = self.spare.swap_remove(i);
                self.live.push(self.a, old.slot);
                return old.slot;
            }
        const here = self.api.get_insert_block(self.b);
        const loc = if (self.dbg != null) self.api.get_current_debug_location2(self.b) else null;
        debug.no_location(self);
        self.api.position_builder_before(self.b, self.alloca_point.!);
        var slot = self.api.build_alloca(self.b, lt, self.z(name));
        self.api.set_alignment(slot, al);
        // AMD 的 GPU：栈槽在 private（addrspace(5)）里，别处的指针都是通用的（0）：同 clang 马上转成通用的地址
        if (self.opts.platform.arch == .amdgcn) slot = self.api.build_addr_space_cast(self.b, slot, self.ptr_t(), "");
        if (here != null) self.api.position_builder_at_end(self.b, here);
        if (loc != null) self.api.set_current_debug_location2(self.b, loc);
        if (self.nested != 0 and self.marks_life() and !self.terminated()) {
            self.life("llvm.lifetime.start", slot);
            self.live.push(self.a, slot);
        } else if (shares) self.live.push(self.a, slot);
        return slot;
    }

    const Spare = struct { slot: *llvm.Value, size: u64, al: u32 };

    fn marks_life(self: *const Emitter) bool {
        return self.opts.optimized and !self.opts.platform.is_gpu();
    }

    fn life(self: *Emitter, name: []const u8, slot: *llvm.Value) void {
        _ = self.call_intrinsic(name, &.{self.ptr_t()}, &.{slot});
    }

    // 临时的槽 s 用完了：刚开的那个才标（中间又开了别的，等块结束）
    pub fn end_temp(self: *Emitter, s: *llvm.Value, reachable: bool) void {
        const n = self.live.items.len;
        if (n != 0 and self.live.items[n - 1] == s) self.end_life(n - 1, reachable);
    }

    // live 里从 from 起的槽到这里为止（走不到这里的不用标：没标结束的当一直活着）
    pub fn end_life(self: *Emitter, from: usize, reachable: bool) void {
        if (!self.marks_life()) {
            for s in self.live.items[from..] {
                const size = self.api.abi_size_of_type(self.dl, self.api.get_allocated_type(s));
                self.spare.push(self.a, .{ .slot = s, .size, .al = self.api.get_alignment(s) });
            }
        } else if (reachable) for s in self.live.items[from..] { self.life("llvm.lifetime.end", s); }
        self.live.items = self.live.items[0..from];
    }

    // 按 LLVM 类型开的栈槽（#hash 的宽整数这些）
    pub fn new_slot_of(self: *Emitter, t: *llvm.Type, name: []const u8) *llvm.Value {
        return self.alloca(t, self.api.abi_alignment_of_type(self.dl, t), name);
    }

    // 在 addr 上按 t 读写的对齐：类型自己的，地址实际的对齐更小时取它
    pub fn align_at(self: *Emitter, addr: *llvm.Value, t: *Type) u32 {
        const al = self.align_of(t);
        if (self.low_align.get(addr)) |low| return #min(low, al);
        return al;
    }

    // 结构体 base 的第 i 个字段的地址；@layout(.packed) 的字段只按 1 字节对齐（记下），base 本身没对齐的也传下去
    pub fn field_addr(self: *Emitter, t: *Type, base: *llvm.Value, i: usize) *llvm.Value {
        const p = self.api.build_struct_gep2(self.b, self.struct_type(t), base, self.field_slot(t, i), "");
        const st = t.data.struct_;
        var low: ?u32 = if (st.byte_packed) 1 else null;
        if (st.gpu != 0) { // GPU 布局：.scalar 里的 Vec4 只按 4 字节对齐，按 16 字节读写会用要求对齐的指令
            const fa = types.gpu_slot(st.fields.items[i].ty, st.gpu).align as u32;
            if (fa < self.align_of(st.fields.items[i].ty)) low = fa;
        }
        if (self.low_align.get(base)) |bl| low = if (low) |x| #min(x, bl) else bl;
        if (low) |x| self.low_align.put(self.a, p, x);
        return p;
    }

    // 内存的读写都经这两个：对齐、volatile 一处给。
    // 软 bf16 的目标上 bf16 按 i16 读再换成 bfloat：直接读 bfloat 时 LLVM 把读和后面的扩展并成“从 bf16 扩展的读”，
    // ppc64le、s390x、mips64el 选不了指令（2026-12-18：export 的 __trunctfbf2 的转接函数从返回值的槽里读）
    pub fn ld(self: *Emitter, t: *llvm.Type, addr: *llvm.Value, al: u32) *llvm.Value {
        const et = if (self.api.get_type_kind(t) == .vector) self.api.get_element_type(t).! else t;
        const bf16 = self.api.get_type_kind(et) == .b_float and self.opts.platform.soft_bf16();
        const l = self.api.build_load2(self.b, if (bf16) self.same_shape(t, self.int_t(16)) else t, addr, "");
        self.api.set_alignment(l, al);
        if (self.vol) self.api.set_volatile(l, 1);
        return if (bf16) self.api.build_bit_cast(self.b, l, t, "") else l;
    }

    fn st(self: *Emitter, x: *llvm.Value, addr: *llvm.Value, al: u32) void {
        const s = self.api.build_store(self.b, x, addr);
        self.api.set_alignment(s, al);
        if (self.vol) self.api.set_volatile(s, 1);
    }

    // 成对值和内存里的可选、错误联合都按字段访问。紧排结构中的起始地址可能只有 1 字节对齐。
    pub fn part_addr(self: *Emitter, t: *Type, base: *llvm.Value, index: u32) *llvm.Value {
        const ptr = self.api.build_struct_gep2(self.b, self.mem_type(t), base, index, "");
        if (self.low_align.get(base)) |low| self.low_align.put(self.a, ptr, low);
        return ptr;
    }

    fn part_align(self: *Emitter, addr: *llvm.Value, p: Part) u32 {
        const natural = self.api.abi_alignment_of_type(self.dl, p.mem);
        return #min(natural, self.low_align.get(addr) ?? natural);
    }

    fn status_part(self: *Emitter, t: *Type) Part {
        if (t.data == .optional) return self.has_part();
        return .{ .mem = self.int_t(16), .val = self.int_t(16) };
    }

    pub fn read_status(self: *Emitter, t: *Type, base: *llvm.Value, vol: bool) *llvm.Value {
        const saved = self.vol;
        self.vol = vol;
        const tag = self.load_part(self.part_addr(t, base, 1), self.status_part(t));
        self.vol = saved;
        return tag;
    }

    pub fn write_status(self: *Emitter, t: *Type, dst: *llvm.Value, tag: *llvm.Value) void {
        self.store_part(self.part_addr(t, dst, 1), self.status_part(t), tag);
    }

    pub fn load_part(self: *Emitter, addr: *llvm.Value, p: Part) *llvm.Value {
        // 矩阵：内存里是 [N x T]、值是 <N x T>，布局一样，直接按向量读（?Mat4 这样的可选、错误联合里的）
        if (self.api.get_type_kind(p.mem) == .array and self.api.get_type_kind(p.val) == .vector)
            return self.ld(p.val, addr, self.part_align(addr, p));
        const l = self.ld(p.mem, addr, self.part_align(addr, p));
        if (p.mem == p.val) return l;
        return self.api.build_trunc(self.b, l, p.val, "");
    }

    pub fn store_part(self: *Emitter, addr: *llvm.Value, p: Part, x0: *llvm.Value) void {
        var x = x0;
        if (self.api.get_type_kind(p.mem) == .array and self.api.get_type_kind(self.api.type_of(x)) == .vector) { // 矩阵：按向量写进数组的地方
            self.st(x, addr, self.part_align(addr, p));
            return;
        }
        if (self.api.type_of(x) != p.mem)
            x = if (p.sext) self.api.build_s_ext(self.b, x, p.mem, "") else self.api.build_z_ext(self.b, x, p.mem, "");
        self.st(x, addr, self.part_align(addr, p));
    }

    pub fn load(self: *Emitter, addr: *llvm.Value, t: *Type) Val {
        return self.load_as(addr, t, false);
    }

    // vol：读经 *volatile 的位置（hir.is_volatile）；结构体、数组用 volatile 的 memcpy 整个拷进临时的
    pub fn load_as(self: *Emitter, addr: *llvm.Value, t: *Type, vol: bool) Val {
        const outer = self.vol;
        defer self.vol = outer;
        self.vol = vol;
        switch (self.cat(t)) {
            .scalar => {
                if (t.data == .vector) return .{ .a = self.load_vector(addr, t, self.align_at(addr, t)) };
                const mt = self.mem_type(t);
                const vt = self.value_type(t);
                const l = self.ld(mt, addr, self.align_at(addr, t));
                if (mt == vt) return .{ .a = l };
                return .{ .a = self.api.build_trunc(self.b, l, vt, "") };
            },
            .pair => {
                const ps = self.pair_parts(t);
                const x = self.load_part(self.part_addr(t, addr, 0), ps[0]);
                return .{ .a = x, .b = self.load_part(self.part_addr(t, addr, 1), ps[1]) };
            },
            .aggregate => {
                if (!vol) return .{ .a = addr };
                const tmp = self.new_slot(t, "tmp");
                self.copy(tmp, addr, t);
                return .{ .a = tmp };
            },
            .none => return .{},
        }
    }

    pub fn store(self: *Emitter, addr: *llvm.Value, t: *Type, v: Val) void {
        self.store_as(addr, t, v, false);
    }

    // vol：写经 *volatile 的位置
    pub fn store_as(self: *Emitter, addr: *llvm.Value, t: *Type, v: Val, vol: bool) void {
        const outer = self.vol;
        self.vol = vol;
        switch (self.cat(t)) {
            .scalar => {
                if (t.data == .vector) {
                    self.store_vector(addr, t, v.a.!, self.align_at(addr, t));
                    self.vol = outer;
                    return;
                }
                const mt = self.mem_type(t);
                var x = v.a.!;
                if (self.api.type_of(x) != mt) {
                    const it = types.int_repr(t);
                    x = if (it != null and it.data.int.is_signed) self.api.build_s_ext(self.b, x, mt, "")
                        else self.api.build_z_ext(self.b, x, mt, "");
                }
                self.st(x, addr, self.align_at(addr, t));
            },
            .pair => {
                const ps = self.pair_parts(t);
                self.store_part(self.part_addr(t, addr, 0), ps[0], v.a.!);
                self.store_part(self.part_addr(t, addr, 1), ps[1], v.b.!);
            },
            .aggregate => {
                if (v.a.! != addr) self.copy(addr, v.a.!, t);
            },
            .none => {},
        }
        self.vol = outer;
    }

    // 向量按 <N x 内存里的分量> 读写（矩阵在内存里是数组，也按向量整个读写）；bool、不整字节的整数再截 / 扩成值的类型
    pub fn access_type(self: *Emitter, t: *Type) *llvm.Type {
        const v = t.data.vector;
        return self.api.vector_type(self.mem_type(v.elem), v.len);
    }

    pub fn load_vector(self: *Emitter, addr: *llvm.Value, t: *Type, al: u32) *llvm.Value {
        const l = self.ld(self.access_type(t), addr, al);
        const vt = self.value_type(t);
        return if (self.api.type_of(l) == vt) l else self.api.build_trunc(self.b, l, vt, "");
    }

    pub fn store_vector(self: *Emitter, addr: *llvm.Value, t: *Type, x0: *llvm.Value, al: u32) void {
        const mt = self.access_type(t);
        var x = x0;
        if (self.api.type_of(x) != mt) {
            const it = types.int_repr(t.data.vector.elem);
            x = if (it != null and it.data.int.is_signed) self.api.build_s_ext(self.b, x, mt, "")
                else self.api.build_z_ext(self.b, x, mt, "");
        }
        self.st(x, addr, al);
    }

    // 和 like 一样形状的整数常量 n：like 是向量时每个分量都是 n
    pub fn const_like(self: *Emitter, like: *llvm.Type, n: u64) *llvm.Value {
        if (self.api.get_type_kind(like) != .vector) return self.api.const_int(like, n, 0);
        return self.splat(self.api.const_int(self.api.get_element_type(like).!, n, 0), self.api.get_vector_size(like));
    }

    // 和 like 一样形状的常量：like 是向量时每个分量都是 k（k 是标量的常量）
    pub fn splat_like(self: *Emitter, like: *llvm.Type, k: *llvm.Value) *llvm.Value {
        if (self.api.get_type_kind(like) != .vector) return k;
        return self.splat(k, self.api.get_vector_size(like));
    }

    // 和 like 一样的形状：like 是向量时分量换成 scalar，不是就是 scalar（向量的检查、转换用）
    pub fn same_shape(self: *Emitter, like: *llvm.Type, scalar: *llvm.Type) *llvm.Type {
        if (self.api.get_type_kind(like) != .vector) return scalar;
        return self.api.vector_type(scalar, self.api.get_vector_size(like));
    }

    // n 个分量都是 x 的向量（常量的是常量向量）
    pub fn splat(self: *Emitter, x: *llvm.Value, n: u32) *llvm.Value {
        if (self.api.is_constant(x) != 0) {
            const xs = mem.alloc(self.names.allocator(), ?*llvm.Value, n);
            for *p in xs { p.* = x; }
            return self.api.const_vector(xs.ptr, n);
        }
        const vt = self.api.vector_type(self.api.type_of(x), n);
        const one = self.api.build_insert_element(self.b, self.api.get_poison(vt), x, self.usize_const(0), "");
        return self.api.build_shuffle_vector(
            self.b, one, self.api.get_poison(vt), self.api.const_null(self.api.vector_type(self.int_t(32), n)), ""
        );
    }

    pub fn copy(self: *Emitter, dst: *llvm.Value, src: *llvm.Value, t: *Type) void {
        if (self.opts.platform.arch == .spirv and !self.vol and small_parts(t) <= 256)
            return self.copy_parts(dst, src, t);
        const call = self.api.build_mem_cpy(
            self.b, dst, self.align_at(dst, t), src, self.align_at(src, t), self.usize_const(self.size_of(t))
        );
        if (self.vol) self.api.set_operand(call, 3, self.bool_const(true)); // llvm.memcpy 的第 4 个参数 isvolatile
    }

    // SPIR-V：结构体、数组一个个字段、元素地拷。整块的 memcpy 优化以后会拆成几个字节一条的小拷贝（结构里有数组时），
    // 后端选不出指令——着色器里 fn f(x: Frame)，Frame 有 [N]Vec4 就编不出来（2026-12-27）
    fn copy_parts(self: *Emitter, dst: *llvm.Value, src: *llvm.Value, t: *Type) void {
        switch (t.data) {
            .struct_ => |st| for *f, i in st.fields.items, [0..) {
                if (self.size_of(f.ty) == 0) continue;
                self.copy_part(self.field_addr(t, dst, i), self.field_addr(t, src, i), f.ty);
            },
            .array => |x| for i in [0..x.len) {
                const part: Fn(*llvm.Value) *llvm.Value = |base| => {
                    var at = [_]?*llvm.Value{ self.i32_const(0), self.i32_const(i as u32) }; // 不用 usize：显卡不一定有 64 位整数
                    const p = self.api.build_in_bounds_gep2(self.b, self.mem_type(t), base, &at, 2, "");
                    if (self.low_align.get(base)) |low| self.low_align.put(self.a, p, low);
                    return p;
                };
                self.copy_part(part(dst), part(src), x.elem);
            },
            else => unreachable,
        }
    }

    fn copy_part(self: *Emitter, dst: *llvm.Value, src: *llvm.Value, t: *Type) void {
        if (self.cat(t) == .aggregate) return self.copy(dst, src, t);
        self.store(dst, t, self.load(src, t));
    }

    pub fn fill(self: *Emitter, dst: *llvm.Value, byte: u8, t: *Type) void {
        _ = self.api.build_mem_set(
            self.b, dst, self.api.const_int(self.int_t(8), byte, 0), self.usize_const(self.size_of(t)),
            self.align_at(dst, t)
        );
    }

    pub fn terminated(self: *Emitter) bool {
        const bb = self.api.get_insert_block(self.b) ?? return true;
        return self.api.get_basic_block_terminator(bb) != null;
    }

    pub fn new_block(self: *Emitter, name: [*:0]const u8) *llvm.BasicBlock {
        return self.api.append_basic_block_in_context(self.ctx, self.func.!, name);
    }

    pub fn at_end(self: *Emitter, bb: *llvm.BasicBlock) void {
        self.api.position_builder_at_end(self.b, bb);
    }

    pub fn br(self: *Emitter, to: *llvm.BasicBlock) void {
        _ = self.api.build_br(self.b, to);
    }

    // !prof !{"branch_weights", …}：每个去处一个（switch 的是默认分支在前）
    pub fn branch_weights(self: *Emitter, inst: *llvm.Value, ws: []const u32) void {
        var ops = List(?*llvm.Metadata).init(self.a);
        const tag = "branch_weights";
        ops.push(self.api.md_string_in_context2(self.ctx, tag.ptr, tag.len));
        for w in ws { ops.push(self.api.value_as_metadata(self.i32_const(w))); }
        self.set_md(inst, "prof", self.api.md_node_in_context2(self.ctx, ops.items.ptr, ops.items.len));
        ops.deinit();
    }

    // !unpredictable !{}：走哪边猜不准（#unpredictable、#branch_hint(.unpredictable)），后端少用跳转、SimplifyCFG 倾向换成 select
    pub fn mark_unpredictable(self: *Emitter, inst: *llvm.Value) void {
        self.set_md(inst, "unpredictable", self.api.md_node_in_context2(self.ctx, null, 0));
    }

    pub fn set_md(self: *Emitter, inst: *llvm.Value, kind: []const u8, md: *llvm.Metadata) void {
        self.api.set_metadata(
            inst, self.api.get_md_kind_id_in_context(self.ctx, kind.ptr, kind.len as u32),
            self.api.metadata_as_value(self.ctx, md)
        );
    }

    pub fn cond_br(self: *Emitter, cond: *llvm.Value, yes: *llvm.BasicBlock, no: *llvm.BasicBlock) *llvm.Value {
        return self.api.build_cond_br(self.b, cond, yes, no);
    }

    pub fn phi(self: *Emitter, t: *llvm.Type, xs: []const ?*llvm.Value, from: []const ?*llvm.BasicBlock) *llvm.Value {
        const p = self.api.build_phi(self.b, t, "");
        self.api.add_incoming(p, #const_cast(xs.ptr), #const_cast(from.ptr), xs.len as u32);
        return p;
    }

    pub fn add_incoming(self: *Emitter, merge: *llvm.Value, x: ?*llvm.Value, from: ?*llvm.BasicBlock) void {
        var xs = [_]?*llvm.Value{x};
        var bbs = [_]?*llvm.BasicBlock{from};
        self.api.add_incoming(merge, &xs, &bbs, 1);
    }

    // ------------------------------------------------------------ LLVM 的内建、运行时、检查

    // 调 LLVM 的内建（llvm.sadd.with.overflow 这些）：tys 是重载的类型
    pub fn call_intrinsic(
        self: *Emitter, name: []const u8, tys: []const ?*llvm.Type, args: []const ?*llvm.Value
    ) *llvm.Value {
        const id = self.api.lookup_intrinsic_id(name.ptr, name.len);
        const decl = self.api.get_intrinsic_declaration(self.m, id, #const_cast(tys.ptr), tys.len);
        const fty = self.api.intrinsic_get_type(self.ctx, id, #const_cast(tys.ptr), tys.len);
        return self.api.build_call2(self.b, fty, decl, #const_cast(args.ptr), args.len as u32, "");
    }

    // 运行时的函数（bs_panic 这些）：没有就声明；noreturn 的标上 noreturn、cold
    pub fn runtime(
        self: *Emitter, name: []const u8, ret: *llvm.Type, params: []const ?*llvm.Type, noreturn: bool
    ) RtFn {
        const fty = self.api.function_type(ret, #const_cast(params.ptr), params.len as u32, 0);
        if (self.api.get_named_function(self.m, self.z(name))) |f| return .{ .func = f, .ty = fty };
        const f = self.api.add_function(self.m, self.z(name), fty);
        self.fn_attr(f, "nounwind");
        if (noreturn) {
            self.fn_attr(f, "noreturn");
            self.fn_attr(f, "cold");
        }
        return .{ .func = f, .ty = fty };
    }

    // 调 basalt 的函数、结果走 sret 时：调用上也标 sret（被调的定义上标着）。AArch64 上 sret 的地址走 x8、不占参数寄存器，
    // 只有一边标着参数就全错位了；x86-64 上它走第一个参数寄存器，碰巧对得上（2026-12-13 aarch64 上经接口调用崩溃查出来的）
    pub fn mark_sret(self: *Emitter, call: *llvm.Value, ret: *Type) void {
        self.api.add_call_site_attribute(call, 1, self.type_attr("sret", self.mem_type(ret)));
    }

    // 实参里的 bool 在调用上标 zeroext：被调的定义上标着（param_attrs），拿它当高位清零的用（当下标、?T 的“有没有”）。
    // 调用处不标，寄存器里上面的位是什么就是什么——经接口、函数指针调的以前漏了：Windows 发布版读到野数据，
    // WebAssembly 上 null 变成有值（2027-01-02）。直接调、间接调、包装里的调用都经这里
    pub fn mark_bools(self: *Emitter, call: *llvm.Value, args: []const ?*llvm.Value) void {
        const one = self.int_t(1);
        for x, k in args, [0 as u32 ..) {
            if (x) |v|
                if (self.api.type_of(v) == one) self.api.add_call_site_attribute(
                    call, k + 1, self.enum_attr("zeroext")
                );
        }
    }

    // basalt 之间的调用约定给优化器的保证：sret 不和别的重叠；标量都有值（noundef）、指针不为空且指着整个值、bool 是 zext；
    // 传地址的结构体等是调用方拷的一份——只读、不重叠、不被存起来
    // on_call：标在调用上（优化器有的地方只看调用上的）
    pub fn param_attrs(
        self: *Emitter, subject: *llvm.Value, on_call: bool, callee: *const hir.Function, sret: bool, first: []const u32
    ) void {
        const ft = callee.ty.!.data.function;
        const put: Fn(
            u32, *llvm.Attribute
        ) void = |at, attr| => if (on_call) self.api.add_call_site_attribute(subject, at, attr)
            else self.api.add_attribute_at_index(subject, at, attr);
        if (sret) {
            put(1, self.type_attr("sret", self.mem_type(ft.ret)));
            put(1, self.enum_attr("noalias"));
            put(1, self.int_attr("align", self.align_of(ft.ret)));
        }
        // 写了 noalias 的参数（fn axpy(noalias dst: []f32, …)：调用方保证它指着的和别的参数不重叠）：指针、切片的那个指针带
        // noalias。声明里的参数和签名里的对得上时才认（有编译期的参数时个数不一样，那就不标：只是少一条优化的依据）。
        // 2026-12-24 补的：语法一直认，自举以后的后端没生成过，循环里的拷贝认不成 memcpy
        const written = callee.decl.params;
        const named = written.len == ft.params.len;
        for pt, i in ft.params, [0..) {
            const at = first[i] + 1; // 属性的下标：0 是返回值，参数从 1 起
            if (named and written[i].is_noalias and (pt.data == .slice or pt.data == .pointer))
                put(at, self.enum_attr("noalias"));
            switch (self.abi_cat(pt)) {
                .scalar => {
                    put(at, self.enum_attr("noundef"));
                    if (i == 0 and callee.nullable_context) continue;
                    if (pt.data == .pointer and !pt.data.pointer.many and self.cat(pt.data.pointer.elem) != .none) {
                        const elem = pt.data.pointer.elem;
                        put(at, self.enum_attr("nonnull"));
                        // *anyopaque 仍非空，但没有可承诺的字节数。LLVM 的文本语法拒绝 0。
                        const bytes = self.size_of(elem);
                        if (bytes != 0) put(at, self.int_attr("dereferenceable", bytes));
                        put(at, self.int_attr("align", self.align_of(elem)));
                    }
                    if (pt.data == .bool_) put(at, self.enum_attr("zeroext"));
                },
                .pair => { // 没有值的 ?T 里的值是 0（不是 undef），所以两半都能标 noundef
                    const parts = self.pair_parts(pt);
                    put(at, self.enum_attr("noundef"));
                    put(at + 1, self.enum_attr("noundef"));
                    if (parts[0].is_bool) put(at, self.enum_attr("zeroext"));
                    if (parts[1].is_bool) put(at + 1, self.enum_attr("zeroext"));
                },
                .aggregate => { // 参数不能改：调用方拷一份传地址
                    for name in ([_][]const u8{ "noundef", "noalias", "readonly", "nonnull" }) {
                        put(at, self.enum_attr(name));
                    }
                    put(at, self.int_attr("captures", 0)); // captures(none)
                    const bytes = self.size_of(pt);
                    if (bytes != 0) put(at, self.int_attr("dereferenceable", bytes));
                    put(at, self.int_attr("align", self.align_of(pt)));
                },
                .none => {},
            }
        }
    }

    pub fn call_rt(self: *Emitter, f: RtFn, args: []const ?*llvm.Value) *llvm.Value {
        return self.api.build_call2(self.b, f.ty, f.func, #const_cast(args.ptr), args.len as u32, "");
    }

    pub fn fn_attr(self: *Emitter, f: *llvm.Value, name: []const u8) void {
        self.api.add_attribute_at_index(f, attribute_function_index, self.enum_attr(name));
    }

    pub fn str_attr(self: *Emitter, f: *llvm.Value, key: []const u8, v: []const u8) void {
        self.api.add_attribute_at_index(
            f, attribute_function_index,
            self.api.create_string_attribute(self.ctx, key.ptr, key.len as u32, v.ptr, v.len as u32)
        );
    }

    // 每个函数都有的属性：没有异常（nounwind）；带展开表（uwtable，同 clang：panic 的栈回溯、调试器靠它走栈；
    // Windows 上没有它 .pdata 里没有这个函数，栈走到这里就断了）；debug 档留帧指针（同 clang -O0）
    pub fn common_attrs(self: *Emitter, f: *llvm.Value) void {
        self.fn_attr(f, "nounwind");
        // Apple ARM64 优化档与 clang 一样用同步展开表。异步表会让转接函数退回 DWARF，
        // ThinLTO 后 ld64.lld 丢掉其 FDE，最终的 compact unwind 编码为 0。
        const arm64 = self.opts.platform.arch == .aarch64;
        const apple = self.opts.platform.os == .macos;
        const compact = !self.opts.checks and arm64 and apple;
        self.api.add_attribute_at_index(f, attribute_function_index, self.int_attr("uwtable", if (compact) 1 else 2));
        if (self.opts.checks) {
            self.str_attr(f, "frame-pointer", "all");
        } else if ((arm64 and (self.opts.platform.os == .windows or apple or self.opts.platform.os == .linux))
                or ((self.opts.platform.arch == .riscv64
                    or self.opts.platform.arch == .loongarch64
                    or self.opts.platform.arch == .armv7
                    or self.opts.platform.arch == .i686)
                    and self.opts.platform.os == .linux)) {
            // Windows 的快速抓栈、Apple 的帧式展开、Linux 上不链 C 库时的栈回溯（std/crt/linux/unwind.bsl）都顺着帧指针读上一帧的
            // 帧指针和返回地址（同 clang 在 aarch64 上的默认）
            self.str_attr(f, "frame-pointer", "non-leaf");
        }
        // s390x 的 Linux：留 back chain（不链 C 库时的栈回溯顺着它走，std/crt/linux/unwind.bsl）
        if (self.opts.platform.arch == .s390x and self.opts.platform.os == .linux) self.str_attr(f, "backchain", "");
        // SPIR-V：switch 不变成查表（SimplifyCFG 看这个属性）——表是一个 i8 的全局数组、下标是 i64，着色器的模块就得声明
        // Int8 / Int64 的能力，Vulkan 要设备开了才收
        if (self.opts.platform.arch == .spirv) self.str_attr(f, "no-jump-tables", "true");
        if (self.opts.sanitize == 1) self.fn_attr(f, "sanitize_address");
        if (self.opts.sanitize == 2) self.fn_attr(f, "sanitize_thread");
    }

    pub fn enum_attr(self: *Emitter, name: []const u8) *llvm.Attribute {
        return self.int_attr(name, 0);
    }

    // 带整数值的属性（align(8)）
    pub fn int_attr(self: *Emitter, name: []const u8, v: u64) *llvm.Attribute {
        return self.api.create_enum_attribute(
            self.ctx, self.api.get_enum_attribute_kind_for_name(name.ptr, name.len), v
        );
    }

    // 带类型的属性（sret(T)、byval(T)）
    pub fn type_attr(self: *Emitter, name: []const u8, t: *llvm.Type) *llvm.Attribute {
        return self.api.create_type_attribute(
            self.ctx, self.api.get_enum_attribute_kind_for_name(name.ptr, name.len), t
        );
    }

    // C 的 bool、uint16_t 参数同 clang 标 zeroext（k 从 0 数）：声明上、调用上各标一次
    pub fn zext_param(self: *Emitter, f: *llvm.Value, k: u32) void {
        self.api.add_attribute_at_index(f, k + 1, self.enum_attr("zeroext"));
    }

    pub fn zext_arg(self: *Emitter, call: *llvm.Value, k: u32) void {
        self.api.add_call_site_attribute(call, k + 1, self.enum_attr("zeroext"));
    }

    // ok 成立就继续；不成立的那路（冷的）跑 fail（调 panic），然后是 unreachable
    pub fn require(self: *Emitter, ok0: *llvm.Value, fail: Fn() void) void {
        var ok = ok0;
        if (self.api.get_type_kind(self.api.type_of(ok)) == .vector)
            ok = self.call_intrinsic("llvm.vector.reduce.and", &.{self.api.type_of(ok)}, &.{ok});
        const pass = self.new_block("check.ok");
        const bad = self.new_block("check.fail");
        const br = self.api.build_cond_br(self.b, ok, pass, bad);
        self.branch_weights(br, &.{ (1 << 20) - 1, 1 }); // 检查几乎总是过
        self.at_end(bad);
        fail();
        _ = self.api.build_unreachable(self.b);
        self.at_end(pass);
    }

    pub fn file_name(self: *Emitter, s: Span) *llvm.Value {
        return self.string_global(self.path_of(s));
    }

    // 源码位置所在的文件（不在任何文件里的是 ?）
    fn path_of(self: *Emitter, s: Span) []const u8 {
        return if (s.unit < self.w.prog.units.items.len) self.w.prog.units.items[s.unit].path else "?";
    }

    pub fn line(self: *Emitter, s: Span) u32 {
        if (s.unit >= self.w.prog.units.items.len) return 0;
        if (self.lines.get_ptr(s.unit)) |ls| return ls.line_of(s.begin);
        self.lines.put(self.a, s.unit, LineIndex.init(self.names.allocator(), self.w.prog.units.items[s.unit].text));
        return self.lines.get_ptr(s.unit).!.line_of(s.begin);
    }

    // bs_panic(消息, 文件, 行)
    pub fn panic(self: *Emitter, msg: []const u8, s: Span) void {
        if (self.opts.platform.is_gpu()) return; // GPU：没有运行时可报（syntax.md 第 19.2 节）——失败的那一路只剩 unreachable，同 release 档的未定义行为
        debug.at(self, s);
        const p = self.ptr_t();
        const f = self.runtime("bs_panic", self.void_t(), &.{ p, p, self.int_t(32) }, true);
        _ = self.call_rt(f, &.{ self.string_global(msg), self.file_name(s), self.i32_const(self.line(s)) });
    }

    // ------------------------------------------------------------ 函数

    // basalt 之间的调用约定：标量直接传、成对的拆成两个、结构体等传地址、返回大的走 sret
    pub fn lower_fn(self: *Emitter, ft: types.FnInfo, sret: *bool, first: ?*RawList(u32)) *llvm.Type {
        var params = List(?*llvm.Type).init(self.a);
        defer params.deinit();
        var ret = self.void_t();
        sret.* = false;
        switch (self.abi_cat(ft.ret)) {
            .scalar => ret = self.value_type(ft.ret),
            .pair => ret = self.pair_val_t(ft.ret), // 两个值放寄存器返回（{ ptr, i64 }、{ T, i1 }）
            .aggregate => {
                sret.* = true;
                params.push(self.ptr_t());
            },
            .none => {},
        }
        for pt in ft.params {
            if (first != null) first.push(self.names.allocator(), params.items.len as u32);
            switch (self.abi_cat(pt)) {
                .scalar => params.push(self.value_type(pt)),
                .pair => {
                    const ps = self.pair_parts(pt);
                    params.push(ps[0].val);
                    params.push(ps[1].val);
                },
                .aggregate => params.push(self.ptr_t()),
                .none => {},
            }
        }
        return self.api.function_type(ret, params.items.ptr, params.items.len as u32, 0);
    }

    // 外部链接：C 的（extern / export）、别的模块的（这里只声明）；其余是 internal（优化器能内联、删掉）
    // 我们自己的、外部可见的符号（别的模块要用的，不是 C 的、不是 export 的名字）：hidden（同 -fvisibility=hidden）——LLVM 当它在这个产物里（dso_local），
    // 调用不经 PLT、取地址不经 GOT，ppc64le 上同模块的调用才共用 TOC（#tail）；编出的动态库也不再导出它们。热重载（补丁按名字链回来）、
    // 测试的 JIT（按名字取）照旧；Windows 不用（COFF 本来都当在本模块里）。链接改成本地的时候 LLVM 自己换回 default（本地的不能带可见性）
    pub fn hide_symbol(self: *Emitter, v: *llvm.Value) void {
        if (self.opts.hot or self.opts.all_external or self.opts.platform.os == .windows) return;
        const l = self.api.get_linkage(v);
        if (l == .internal or l == .private) return;
        self.api.set_visibility(v, .hidden);
    }

    // 要外部可见的：C 的、导出的、别的模块的、别的模块用到的、测试、全都外部可见的构建
    fn external(self: *Emitter, f: *hir.Function) bool {
        return f.is_extern
            or f.is_export
            or hir.emit_unit(f) != self.unit
            or f.used_outside
            or f.test_decl != null
            or self.opts.all_external;
    }

    // 裸的 wasm（wasm32-none）上程序自己写的 extern / export：和网页之间的导入、导出（标准库的不算）
    fn for_page(self: *const Emitter, f: *const hir.Function) bool {
        const t = self.opts.platform;
        return t.is_wasm() and t.is_bare() and !self.w.prog.is_std(self.w.prog.units.items[f.unit].package);
    }

    // C 的名字。网页里的模块：和网页之间的换个前缀，不和里面的撞（网页给的 log、标准库自己写的对数 log）；
    // 导入、导出叫的还是原来的名字（wasm-import-name、wasm-export-name）
    fn c_symbol(self: *Emitter, f: *const hir.Function) []const u8 {
        if (f.wasm_module.len != 0 or !self.for_page(f)) return f.symbol;
        return fmt.alloc_print(self.names.allocator(), $"page.{f.symbol}");
    }

    pub fn declare(self: *Emitter, f: *hir.Function) *FnInfo {
        if (self.fns.get_ptr(f)) |info| return info;
        const ft = f.ty.!.data.function;
        if (f.is_extern) { // C 的函数：照 C 的约定声明
            if (cabi.lower(self, f.ty.!)) |l| {
                // 几个模块各声明了同一个 C 函数（std 里的 CloseHandle 这些）：放进同一个 LLVM 模块时用同一个声明，不然后来的被改名
                const symbol = self.c_symbol(f);
                if (self.api.get_named_function(self.m, self.z(symbol))) |cf| {
                    self.fns.put(self.a, f, .{ .func = cf, .ty = l.fty, .sret = l.sret, .first = l.first, .c = l });
                    return self.fns.get_ptr(f).!;
                }
                const cf = self.api.add_function(self.m, self.z(symbol), l.fty);
                self.common_attrs(cf);
                cabi.apply_attrs(self, l, ft, cf, false);
                if (ft.ret.data == .noreturn) self.fn_attr(cf, "noreturn");
                // C 的 setjmp 会回来两次：不说的话，优化档把跨着它的局部变量留在寄存器里，longjmp 回来就是乱的（同 clang 照名字认）
                if (symbol in .{ "setjmp", "_setjmp", "sigsetjmp", "__sigsetjmp", "_setjmpex", "savectx", "vfork" })
                    self.fn_attr(cf, "returns_twice");
                if (f.wasm_module.len == 0 and self.for_page(f)) { // 网页里的模块：程序自己的 extern fn 由网页给（env）
                    self.str_attr(cf, "wasm-import-module", "env");
                    self.str_attr(cf, "wasm-import-name", f.symbol);
                } else if (f.wasm_module.len != 0) { // @wasm_import：wasm-ld 把它当作这个模块的这个导入（不是 env 里同名的）
                    self.str_attr(cf, "wasm-import-module", f.wasm_module);
                    self.str_attr(cf, "wasm-import-name", f.wasm_name);
                }
                self.fns.put(self.a, f, .{ .func = cf, .ty = l.fty, .sret = l.sret, .first = l.first, .c = l });
                return self.fns.get_ptr(f).!;
            }
            self.todo("the signature of an extern fn can't be written in C");
        }
        var sret = false;
        var first: RawList(u32) = .{};
        const fty = self.lower_fn(ft, &sret, &first);
        // export 的函数：体按 basalt 之间的约定叫 名字.impl，导出的名字给按 C 约定的转接函数（emit_unit 里造）
        const name = if (f.is_export and !f.naked) fmt.alloc_print(self.names.allocator(), $"{f.symbol}.impl")
            else f.symbol;
        const func = self.api.add_function(self.m, self.z(name), fty);
        self.common_attrs(func);
        if (!self.external(f)) self.api.set_linkage(func, .internal) else self.hide_symbol(func);
        if (ft.ret.data == .noreturn) self.fn_attr(func, "noreturn");
        // 属性（syntax.md 第 4.1 节）
        if (f.inline_always) self.fn_attr(func, "alwaysinline");
        if (f.inline_never) self.fn_attr(func, "noinline");
        if (f.cold) self.fn_attr(func, "cold");
        if (f.hot) self.fn_attr(func, "hot");
        if (f.naked) self.fn_attr(func, "naked");
        if (self.w.prog.units.items[f.unit].runtime) self.str_attr(func, "no-builtins", ""); // 运行时的模块：循环不换成调库函数（load.Unit.runtime）
        if (f.section.len != 0) self.api.set_section(func, self.z(f.section));
        if (f.target_features.len != 0) self.str_attr(func, "target-features", f.target_features); // @target("avx512f")：已经是 +avx512f 的样子
        if (f.allocator_alloc) {
            // allockind 允许 LLVM 把有限容量的分配替换成始终成功的虚拟分配。
            // 只描述非空结果的大小和对齐。allocsize 的低 32 位全 1 表示没有个数参数。
            self.api.add_attribute_at_index(
                func, attribute_function_index, self.int_attr("allocsize", (first.items[1] as u64) << 32 | 0xFFFF_FFFF)
            );
            self.api.add_attribute_at_index(func, first.items[2] + 1, self.enum_attr("allocalign"));
        }
        self.param_attrs(func, false, f, sret, first.items);
        self.fns.put(self.a, f, .{ .func, .ty = fty, .sret, .first = first.to_owned_slice(self.names.allocator()) });
        return self.fns.get_ptr(f).!;
    }

    pub fn define(self: *Emitter, f: *hir.Function) void {
        const info = self.declare(f).*;
        self.func = info.func;
        self.cur = f;
        if (self.opts.hot and !f.naked) { // 热重载的补丁位：入口前 16 字节（绝对跳转）、入口 2 字节（短跳转到前面），std.diag.hot 的 jump 改
            self.str_attr(info.func, "patchable-function-prefix", "16");
            self.str_attr(info.func, "patchable-function-entry", "2");
            self.str_attr(info.func, "basalt-hot", ""); // 优化完留下来的改成外部可见（target.expose_hot）
        }
        self.at_end(self.new_block("entry"));
        debug.no_location(self); // 序言不带位置
        self.alloca_point = self.api.build_alloca(self.b, self.int_t(8), "alloca.point"); // 栈槽都插在它前面，最后删掉
        debug.function(self, f, self.external(f));
        self.sret = if (info.sret) self.api.get_param(info.func, 0) else null;
        self.fast = f.fast_math ?? false;
        self.strict = !(f.fast_math ?? true);
        // 参数：标量、成对的存进栈槽（和局部变量一样处理）；结构体、数组直接用调用方给的地址。
        // 裸函数没有栈帧：参数留在约定的寄存器里由汇编读（体里引用不到，sema 查）
        if (!f.naked) for p, i in f.params, [0..) {
            const k = info.first[i];
            const slot: ?*llvm.Value = switch (self.abi_cat(p.ty)) {
                .scalar => self.param_slot(p, .{ .a = self.api.get_param(info.func, k) }),
                .pair => self.param_slot(p, .{
                    .a = self.api.get_param(info.func, k),
                    .b = self.api.get_param(info.func, k + 1)
                }),
                .aggregate => self.api.get_param(info.func, k),
                .none => null,
            };
            if (slot != null) {
                self.locals.put(self.a, p, slot);
                if (self.abi_cat(p.ty) == .aggregate) debug.by_address(self, p, slot, (i + 1) as u32)
                else debug.variable(self, p, slot, (i + 1) as u32);
            }
        }
        if (f.captured.len != 0) debug.captured_vars(self, f); // lambda 抓到的变量按原名看
        debug.no_location(self);
        self.frame_point = self.api.build_alloca(self.b, self.int_t(8), "frame.point");
        coverage.begin(self, f);
        coverage.count_at(self, f.body.!, f.body.!.span);
        fn_body.generate(self, f);
        if (!self.terminated()) {
            const ret = f.ty.!.data.function.ret;
            if (self.cat(ret) == .none and ret.data != .noreturn and !f.naked) { // 裸函数：汇编自己返回，末尾是 unreachable（同 clang）
                _ = self.api.build_ret_void(self.b);
            } else {
                _ = self.api.build_unreachable(self.b);
            }
        }
        coverage.end(self);
        self.api.instruction_erase_from_parent(self.alloca_point);
        self.api.instruction_erase_from_parent(self.frame_point);
        self.alloca_point = null;
        self.frame_point = null;
        debug.end_function(self);
        self.locals.clear();
        self.live.clear();
        self.spare.clear();
        self.nested = 0;
        self.low_align.clear();
        self.func = null;
        self.cur = null;
    }

    fn param_slot(self: *Emitter, p: *hir.Local, v: Val) *llvm.Value {
        const slot = self.new_slot(p.ty, p.name);
        self.store(slot, p.ty, v);
        return slot;
    }
};

// 测试表的一行（运行时的 BsTest）
const TestRow = struct {
    name: []const u8,
    plain: ?*hir.Function = null,
    file: []const u8,
    line: u32,
    table: ?*hir.Function = null,
    cases: u32 = 0,
    fuzz: ?*hir.Function = null,
    corpus: ?[]const u8 = null,
    tags: []const u8
};

// 运行时函数：调用时要它的类型
pub const RtFn = struct { func: *llvm.Value, ty: *llvm.Type };

const attribute_function_index: u32 = ~(0 as u32); // LLVMAttributeFunctionIndex
const fast_math_all: u32 = 0x7F; // LLVMFastMathAll（C 头文件里是没有名字的枚举，生成器不收）
pub const fast_math_contract: u32 = 1 << 5; // LLVMFastMathAllowContract

// *fn 类型（或者 ?*fn）指着的签名：按 C 的约定调
pub fn fn_sig(t: *Type) ?*Type {
    const p = switch (t.data) {
        .optional => |e| e,
        else => t,
    };
    if (p.data == .pointer and p.data.pointer.elem.data == .function) return p.data.pointer.elem;
    return null;
}

// 这里只递归内嵌的值；切片指向的底层数组由 const_array 单独布局。
fn contains_union(t: *Type) bool {
    return switch (t.data) {
        .union_ => true,
        .array => |a| contains_union(a.elem),
        .optional => |o| contains_union(o),
        .error_union => |u| contains_union(u.payload),
        .struct_ => |s| {
            for f in s.fields.items {
                if (contains_union(f.ty)) return true;
            }
            return false;
        },
        else => false,
    };
}

// 逐字段拷要拷几块；里头有联合、可选这些不好拆的，给一个大数
fn small_parts(t: *Type) usize {
    const no: usize = 1 << 20;
    switch (t.data) {
        .struct_ => |st| {
            var sum: usize = 0;
            for *f in st.fields.items { sum += small_parts(f.ty); }
            return #min(sum, no);
        },
        .array => |x| return if (x.len > 4096) no else #min(x.len as usize * small_parts(x.elem), no),
        .int, .float, .bool_, .vector, .enum_, .pointer => return 1,
        else => return no,
    }
}

import std.core.testing;
import std.io;
import basalt.front.load;
import basalt.front.checker;
import .target;
import basalt.platform.toolchain;

// 测试用：在 ctx 里建一个模块，里面是 fn answer() i32 { return 42; }
fn answer_module(api: *const llvm.Api, ctx: *llvm.Context) *llvm.Module {
    const m = api.module_create_with_name_in_context("smoke", ctx);
    const i32_t = api.int32_type_in_context(ctx);
    const f = api.add_function(m, "answer", api.function_type(i32_t, null, 0, 0));
    const b = api.create_builder_in_context(ctx);
    defer api.dispose_builder(b);
    api.position_builder_at_end(b, api.append_basic_block_in_context(ctx, f, "entry"));
    _ = api.build_ret(b, api.const_int(i32_t, 42, 0));
    return m;
}

test "llvm-c：载入 libLLVM，建一个返回 42 的函数，校验过，打出的 IR 里有它" {
    const a = testing.allocator();
    var l = try Llvm.open(a);
    defer l.deinit();
    const api = &l.api;
    const ctx = api.context_create();
    defer api.context_dispose(ctx);
    const m = answer_module(api, ctx);
    defer api.dispose_module(m);
    var why: ?[*:0]u8 = null;
    try #expect(api.verify_module(m, .return_status, &why) == 0);
    if (why) |w| api.dispose_message(w);
    const ir = api.print_module_to_string(m).!;
    defer api.dispose_message(ir);
    const text = c.span(ir);
    try #expect(text.index_of("define i32 @answer()") != null);
    try #expect(text.index_of("ret i32 42") != null);
}

test "llvm-c：LLJIT 把生成的函数编成机器码、直接调（生成的测试以后这样跑）" {
    const a = testing.allocator();
    var l = try Llvm.open(a);
    defer l.deinit();
    const api = &l.api;
    var jit: ?*llvm.OrcLljit = null;
    if (api.orc_create_lljit(&jit, null)) |err| {
        const msg = api.get_error_message(err);
        io.eprintln($"LLJIT: {if (msg) |m| c.span(m) else "?"}");
        if (msg) |m| api.dispose_error_message(m);
        return error.lljit;
    }
    const ctx = api.context_create();
    const tsc = api.orc_create_new_thread_safe_context_from_llvm_context(ctx); // 上下文交给它管
    defer _ = api.orc_dispose_lljit(jit);
    defer api.orc_dispose_thread_safe_context(tsc);
    const tsm = api.orc_create_new_thread_safe_module(answer_module(api, ctx), tsc);
    try #expect(api.orc_lljit_add_llvmir_module(jit, api.orc_lljit_get_main_jit_dylib(jit), tsm) == null);
    var addr: u64 = 0;
    try #expect(api.orc_lljit_lookup(jit, &addr, "answer") == null);
    const f = #ptr_from_int(*fn () i32, addr as usize);
    try #expect(f() == 42);
}

// 测试用：一段源码写成临时目录里的 <name>.bsl、装进来、查完（查出错的打出来、返回错误）。放在堆上：World 指着它自己的 Program 和类型表
const Case = struct {
    arena: mem.Arena,
    tmp: io.TempDir,
    p: load.Program,
    tt: types.TypeTable,
    w: World,

    fn open(a: mem.Allocator, name: []const u8, src: []const u8, tests: bool) !*Case {
        const self = mem.create(a, Case);
        errdefer mem.destroy(a, self); // 成功时这些都交给返回的 Case（它的 close 放）
        self.arena = mem.Arena.init(a);
        errdefer self.arena.deinit();
        const al = self.arena.allocator();
        self.tmp = try io.TempDir.create(a, "basalt-emit-test");
        errdefer self.tmp.deinit();
        const path = self.tmp.file(al, fmt.alloc_print(al, $"{name}.bsl"));
        try io.write_file(io.blocking(), path, src);
        self.p = load.Program.init(a);
        errdefer self.p.deinit();
        self.p.tests = tests;
        self.p.hosted_runtime = true; // LLJIT 和普通程序共用同一组 Basalt 运行时入口
        if (!self.p.load(path)) return error.not_found;
        self.tt = types.TypeTable.init(al);
        errdefer self.tt.deinit();
        // 这里用例只有一个入口文件，和驱动一致，依赖模块的测试不属于被测程序。
        self.w = World{ .a = al, .prog = &self.p, .types = &self.tt, .opts = .{ .tests, .test_modules = &.{true} } };
        self.w.setup();
        checker.check_world(&self.w);
        for d in self.w.diags.items {
            if (d.severity == .error_) io.println($"{d.code} {d.message}");
        }
        if (self.w.errors != 0) return error.not_found;
        return self;
    }

    fn deinit(self: *Case, a: mem.Allocator) void {
        self.tt.deinit();
        self.p.deinit();
        self.tmp.deinit();
        self.arena.deinit();
        mem.destroy(a, self);
    }

    // 模块 0 里叫 name 的函数
    fn find(self: *Case, name: []const u8) ?*hir.Function {
        for f in self.w.functions.items {
            if (f.unit == 0 and f.display == name) return f;
        }
        return null;
    }
};

// 测试的 JIT 跑整个程序要的：查不到的符号化（jit_stubs，用工具链的 clang 编成目标文件，按内容缓存在临时目录）、
// 编译器内建库（___chkstk_ms、emutls 的 __emutls_get_address）按静态库挂上，Windows 另外挂 mingw 的 libmingwex、libucrt（sincosf 这些静态的实现；
// Linux 上 libc 的函数从测试程序自己里找，LLJIT 默认链进程的符号）。
// ORC 没有平台的运行时、不认 TLS 的重定位，生成的代码用模拟的 TLS（JITTargetMachineBuilder 的默认）：运行时也按 -femulated-tls 编
fn attach_runtime(a: mem.Allocator, api: *const llvm.Api, jit: *llvm.OrcLljit) !void {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var blk = io.blocking();
    const tc = toolchain.find(al, toolchain.install_dir(al)) ?? return error.not_found;
    const rt_dir = tc.runtime;
    const tmp = try process.temp_dir(al);
    const dir = fmt.alloc_print(al, $"{tmp}/basalt-emit-test");
    blk.make_dir(dir) catch {};
    const inc = fmt.alloc_print(al, $"-I{rt_dir}");
    // 运行时都在 std 里；JIT 的程序不读 std.diag.sym.rt（它拖进线程局部变量这些，JIT 吃不下）：jit_stubs.c 给一个查不到的 bs_symbolize_frames，回溯里都是 ?
    var argv = List([]const u8).init(al);
    defer argv.deinit();
    argv.append_slice(&.{
        tc.clang, fmt.alloc_print(al, $"--target={c.span(platform.host.triple())}"), "-std=gnu23", "-O2", "-w",
        platform.host.march(), "-femulated-tls"
    });
    if (builtin.os != .windows) (argv.push("-fPIC"));
    if (toolchain.darwin_sdk(platform.host)) |sdk| (argv.append_slice(&.{ "-isysroot", sdk }));
    // 缓存的目标文件名带上编译命令、空实现的头文件、运行时源码（含头文件）的哈希：临时目录是各工作树共用的，
    // 按修改时间比会拿到别的工作树刚编的另一版（2026-12-17 的 CI：③ 的工作树去掉了 C 的 bs_panic，主分支的测试链上了它的目标文件）
    var key: u32 = 0;
    for x in argv.items { key = crc32_update(key, x); }
    key = crc32_update(key, jit_stubs);
    key = crc32_update(key, try io.read_file(blk, al, fmt.alloc_print(al, $"{rt_dir}/basalt_rt.h")));
    const obj = fmt.alloc_print(al, $"{dir}/jit_stubs.{key:x}.o");
    const fresh = if (blk.stat(obj)) |_| true else |_| false;
    if (!fresh) {
        // 在自己独占的临时文件夹里写源文件、编，编好了改名搬进共用的缓存（改名是原子的：同时跑的测试要么看不到、要么看到完整的）
        var work = try io.TempDir.create(al, "basalt-jit-stub");
        defer work.deinit();
        const stub = work.file(al, "jit_stubs.c");
        const built = work.file(al, "jit_stubs.o");
        try io.write_file(blk, stub, jit_stubs);
        argv.append_slice(&.{ inc, "-c", stub, "-o", built });
        var res = try process.run(blk, al, .{ .argv = argv.items, .stdout = .pipe, .stderr = .pipe });
        defer res.deinit(al);
        if (res.code != 0) {
            io.println(res.stderr);
            return error.not_found;
        }
        blk.rename(built, obj) catch {
            if (!io.exists(blk, obj)) return error.not_found; // 别的测试先搬进去了（Windows 上换不掉正在读的）就用它的
        };
    }
    var buf: ?*llvm.MemoryBuffer = null;
    var why: ?[*:0]u8 = null;
    if (api.create_memory_buffer_with_contents_of_file((c.dupe_z(al, obj)).ptr, &buf, &why) != 0)
        return error.not_found;
    const jd = api.orc_lljit_get_main_jit_dylib(jit);
    if (api.orc_lljit_add_object_file(jit, jd, buf) != null) return error.not_found;
    // 静态库：问 clang 在哪（-print-libgcc-file-name 是编译器内建库，-print-file-name 按它的库目录找）
    const target_flag = fmt.alloc_print(al, $"--target={c.span(platform.host.triple())}");
    const all = [_][]const []const u8{
        &.{ tc.clang, target_flag, "--rtlib=compiler-rt", "-print-libgcc-file-name" },
        &.{ tc.clang, target_flag, "-print-file-name=libmingwex.a" },
        &.{ tc.clang, target_flag, "-print-file-name=libucrt.a" }
    };
    const libs = if (builtin.os == .windows) all[0..] else all[0..1];
    for lib_argv in libs {
        var res = try process.run(blk, al, .{ .argv = lib_argv, .stdout = .pipe, .stderr = .pipe });
        const path = res.stdout.trim();
        var gen: ?*llvm.OrcDefinitionGenerator = null;
        if (api.orc_create_static_library_search_generator_for_path(
            &gen, api.orc_lljit_get_obj_linking_layer(jit), (c.dupe_z(al, path)).ptr
        )) |err| {
            if (api.get_error_message(err)) |m| {
                io.println($"{path}: {c.span(m)}");
                api.dispose_error_message(m);
            }
            res.deinit(al);
            return error.not_found;
        }
        api.orc_jit_dylib_add_generator(jd, gen);
        res.deinit(al);
    }
}

const jit_stubs =
    \\#include "basalt_rt.h"
    \\uint32_t bs_symbolize_frames(void *pc, BsFrameInfo *out, uint32_t max) {
    \\    (void)pc;
    \\    if (!max) return 0;
    \\    *out = (BsFrameInfo){ .func = "?" };
    \\    return 1;
    \\}
    \\
;

fn jit_noop() void {}

// 编译器内建库（compiler-rt / libgcc）的模拟 TLS：一个变量的控制块 → 这个线程的那一份
extern fn __emutls_get_address(control: *anyopaque) *anyopaque;

// 测试用：LLVM 和一个 LLJIT。几个测试可以同时跑（2026-12-17 起不标 @serial 了）：各开各的 LLJIT 和 LLVM 上下文，
// 编好的运行时目标文件先在独占的临时文件夹里编、再改名搬进共用的缓存；
// compile 把一段源码查完、生成、交给 LLJIT，按名字取函数的地址
const TestJit = struct {
    l: Llvm,
    jit: *llvm.OrcLljit,
    tm: *llvm.TargetMachine, // 跑 O0 的管线（AlwaysInliner、协程的 pass）
    debug_info: bool = false, // 生成时带调试信息
    keep_ir: bool = false, // 留一份交给 JIT 之前的 IR（测试里查）
    tests: bool = false, // 按测试构建查（有 test 块、生成测试表）
    ir: ?[]u8 = null,

    fn open(a: mem.Allocator) !TestJit {
        var l = try Llvm.open(a);
        errdefer l.deinit();
        const api = &l.api;
        var jit: ?*llvm.OrcLljit = null;
        if (api.orc_create_lljit(&jit, null) != null) return error.not_found;
        // C 的库（ucrt 的 malloc、memcmp 这些）从进程里已经载入的库找
        var gen: ?*llvm.OrcDefinitionGenerator = null;
        if (api.orc_create_dynamic_library_search_generator_for_process(
            &gen, api.orc_lljit_get_global_prefix(jit), null, null
        ) != null)
            return error.not_found;
        api.orc_jit_dylib_add_generator(api.orc_lljit_get_main_jit_dylib(jit), gen);
        try attach_runtime(a, api, jit.!);
        const tm = target.machine(api, platform.host, platform.host.cpu(), false) catch return error.not_found; // JIT 在编译器的进程里跑：总是宿主
        var self = TestJit{ .l, .jit = jit.!, .tm };
        // MinGW 的目标上 LLVM 在 main 开头插 __main（跑全局构造函数，链接时 mingw 的 crt 给）：JIT 里给一个空的
        const noop: *fn () void = jit_noop;
        try self.define("__main", #int_from_ptr(noop));
        // 模拟的 TLS 的入口用测试程序自己链进来的那份（编译器内建库 / C 库的 emutls）：它第一次用时登记“线程退出时放掉这个线程的变量”
        // （pthread_key_create 的析构函数），登记了就一直在。进程里找不到它时 JIT 会从静态库链一份进自己的内存，LLJIT 关掉以后
        // 析构函数还登记着，跑过 JIT 代码的线程退出时跳到已经放掉的地址上。Windows 的那份不登记线程退出的事（TlsAlloc），测试程序也不链内建库：照旧
        if (builtin.os != .windows) {
            const tls: *fn (*anyopaque) *anyopaque = __emutls_get_address;
            try self.define("__emutls_get_address", #int_from_ptr(tls));
        }
        return self;
    }

    fn deinit(self: *TestJit, a: mem.Allocator) void {
        if (self.ir) |x| mem.free(a, x);
        self.l.api.dispose_target_machine(self.tm);
        _ = self.l.api.orc_dispose_lljit(self.jit);
        self.l.deinit();
    }

    // JIT 报的错打出来（缺哪个符号这些），算失败
    fn jit_failed(api: *const llvm.Api, err: *llvm.Error) anyerror {
        if (api.get_error_message(err)) |m| {
            io.println($"jit: {c.span(m)}");
            api.dispose_error_message(m);
        }
        return error.not_found;
    }

    // 宿主进程里的函数交给 JIT：生成的代码里 extern 的 name 指到 addr
    fn define(self: *TestJit, name: [*:0]const u8, addr: usize) !void {
        const api = &self.l.api;
        const flags = llvm.JitSymbolFlags{ .generic_flags = 3, .target_flags = 0 }; // exported | callable
        var pairs = [_]llvm.OrcCSymbolMapPair{.{
            .name = api.orc_lljit_mangle_and_intern(self.jit, name),
            .sym = .{ .address = addr as u64, .flags }
        }};
        if (api.orc_jit_dylib_define(
            api.orc_lljit_get_main_jit_dylib(self.jit), api.orc_absolute_symbols(&pairs, 1)
        ) != null)
            return error.not_found;
    }

    // 编译临时源码和依赖，交给 LLJIT，返回入口函数地址。
    // 查出错、碰到生成不了的写法、IR 校验不过的，打出原因、返回错误
    fn compile(self: *TestJit, a: mem.Allocator, name: []const u8, src: []const u8) !u64 {
        const api = &self.l.api;
        var cs = try Case.open(a, name, src, self.tests);
        defer cs.deinit(a);
        const al = cs.arena.allocator();
        const w = &cs.w;
        const ctx = api.context_create();
        const tsc = api.orc_create_new_thread_safe_context_from_llvm_context(ctx); // 上下文交给它管
        defer api.orc_dispose_thread_safe_context(tsc);
        const m = api.module_create_with_name_in_context((c.dupe_z(al, name)).ptr, ctx);
        var owns = true; // 交给 JIT 以后由它放
        errdefer if (owns) api.dispose_module(m);
        const layout = api.orc_lljit_get_data_layout_str(self.jit);
        api.set_data_layout(m, layout);
        api.set_target(m, api.orc_lljit_get_triple_string(self.jit));
        const td = api.create_target_data(layout);
        defer api.dispose_target_data(td);
        var e = Emitter.init(api, a, w, m, td, .{
            .checks = false,
            .all_external = true,
            .debug_info = self.debug_info
        });
        defer e.deinit();
        e.emit_all();
        for u in e.unsupported.items { io.println($"unsupported: {u}"); }
        var why: ?[*:0]u8 = null;
        const bad = api.verify_module(m, .return_status, &why) != 0;
        if (why) |x| {
            if (bad) io.println($"invalid IR: {c.span(x)}");
            api.dispose_message(x);
        }
        if (bad) {
            const ir = api.print_module_to_string(m).!;
            io.println(c.span(ir));
            api.dispose_message(ir);
        }
        if (bad or e.unsupported.items.len != 0) {
            return error.not_found;
        }
        target.optimize(api, m, self.tm, .{ .release = false }) catch {
            return error.not_found;
        };
        const symbol = if (cs.find(name)) |f| f.symbol else ""; // 没有这个函数：只交给 JIT、不取地址
        if (self.keep_ir) {
            const ir = api.print_module_to_string(m).!;
            if (self.ir) |x| mem.free(a, x);
            self.ir = mem.dupe(a, u8, c.span(ir));
            api.dispose_message(ir);
        }
        const tsm = api.orc_create_new_thread_safe_module(m, tsc);
        owns = false;
        if (api.orc_lljit_add_llvmir_module(self.jit, api.orc_lljit_get_main_jit_dylib(self.jit), tsm)) |err|
            return jit_failed(api, err);
        if (symbol.len == 0) return 0;
        var addr: u64 = 0;
        if (api.orc_lljit_lookup(self.jit, &addr, (c.dupe_z(al, symbol)).ptr)) |err| return jit_failed(api, err);
        return addr;
    }
};

test "生成：LLJIT 在独立片段和已导入 mem 的片段中都只定义一份系统分配入口" {
    const a = testing.allocator();
    const body =
        \\pub fn alloc_check(n: usize) usize {
        \\    const p = bs_sys_alloc(n, 64) ?? return 0;
        \\    p[n - 1] = 42;
        \\    const value: usize = if (#int_from_ptr(p) % 64 == 0) p[n - 1] as usize else 0;
        \\    bs_sys_free(p, n, 64);
        \\    return value;
        \\}
        \\
    ;
    for prefix in ([_][]const u8{ "", "import std.core.mem;\n" }) {
        var j = try TestJit.open(a);
        defer j.deinit(a);
        const src = fmt.alloc_print(
            a,
            $"{prefix}extern fn bs_sys_alloc(n: usize, align: usize) ?[*]u8;\nextern fn bs_sys_free(p: ?[*]u8, n: usize, align: usize) void;\n{body}"
        );
        defer mem.free(a, src);
        const run = #ptr_from_int(*fn (usize) usize, (try j.compile(a, "alloc_check", src)) as usize);
        try #expect(run(33) == 42 and run(~(0 as usize)) == 0);
    }
}

test "生成：整数运算、局部变量、调用" {
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit(a);
    const f = #ptr_from_int(*fn (i32, i32) i32, (try j.compile(a, "add",
        \\fn twice(x: i32) i32 {
        \\    const y = x;
        \\    return y * 2;
        \\}
        \\
        \\pub fn add(x: i32, y: i32) i32 {
        \\    var s = twice(x);
        \\    s += y;
        \\    return s - 1 + (x / 3) % 2;
        \\}
        \\
    )) as usize);
    try #expect(f(20, 3) == 42);
    try #expect(f(-6, 0) == -13);
}

test "生成：窄整数保留完整移位量，单比特指数不执行越界右移" {
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit(a);
    const f = #ptr_from_int(*fn (u32) u32, (try j.compile(a, "edges",
        \\pub fn edges(n: u32) u32 {
        \\    const left = (1 as u7) << n;
        \\    const right = (64 as u7) >> n;
        \\    const sat = (3 as u8) <<| n;
        \\    const power = (3 as u32) ** #trunc(u1, n);
        \\    return (left as u32) + (right as u32) * 100 + (sat as u32) * 10000 + power * 10000000;
        \\}
        \\
    )) as usize);
    try #expect(f(0) == 10036401);
    try #expect(f(1) == 30063202);
    try #expect(f(128) == 12551604);
    try #expect(f(256) == 12550416);
}

test "生成：循环、if、break / continue" {
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit(a);
    const f = #ptr_from_int(*fn (u32) u64, (try j.compile(a, "sum_odd",
        \\pub fn sum_odd(n: u32) u64 {
        \\    var s: u64 = 0;
        \\    var i: u32 = 0;
        \\    while (i < n) : (i += 1) {
        \\        s += 1000;
        \\        if (i % 2 == 0) continue;
        \\        if (i > 10) break;
        \\        s += i;
        \\    }
        \\    return s;
        \\}
        \\
    )) as usize);
    try #expect(f(0) == 0);
    try #expect(f(4) == 4004); // 1 + 3，转了 4 圈
    try #expect(f(100) == 12025); // 1 + 3 + 5 + 7 + 9，i = 11 时 break，一共 12 圈
}

test "生成：结构体、数组、切片、字符串" {
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit(a);
    const f = #ptr_from_int(*fn (i32) i64, (try j.compile(a, "shapes",
        \\const P = struct { x: i32, y: i32 };
        \\
        \\fn swap(p: P) P {
        \\    return .{ .x = p.y, .y = p.x };
        \\}
        \\
        \\fn count(s: []const u8, ch: u8) i64 {
        \\    var n: i64 = 0;
        \\    for x in s {
        \\        if (x == ch) n += 1;
        \\    }
        \\    return n;
        \\}
        \\
        \\pub fn shapes(k: i32) i64 {
        \\    var p = P{ .x = k, .y = 2 };
        \\    p = swap(p);
        \\    var arr = [_]i64{ 1, 2, 3, 4 };
        \\    arr[1] = p.x;
        \\    var t: i64 = 0;
        \\    for v in arr[1..3] { t += v; }
        \\    if ("abc" == "abc") t += 100;
        \\    return t * 1000 + count("hello world", 'o') * 10 + p.y;
        \\}
        \\
    )) as usize);
    try #expect(f(7) == 105027); // arr[1..3] = { 2, 3 }，+100；两个 'o'；p.y = 7
}

test "生成：可选值、错误联合、switch、枚举、联合" {
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit(a);
    const f = #ptr_from_int(*fn (i32) i32, (try j.compile(a, "pick",
        \\const Color = enum { red, green, blue };
        \\const Shape = union(enum) { dot, square: i32, rect: struct { w: i32, h: i32 } };
        \\
        \\fn half(x: i32) ?i32 {
        \\    if (x % 2 != 0) return null;
        \\    return x / 2;
        \\}
        \\
        \\fn check(x: i32) !i32 {
        \\    if (x < 0) return error.negative;
        \\    return x + 1;
        \\}
        \\
        \\fn area(s: Shape) i32 {
        \\    return switch (s) {
        \\        .dot => 0,
        \\        .square => |n| n * n,
        \\        .rect => |r| r.w * r.h,
        \\    };
        \\}
        \\
        \\fn weight(c: Color) i32 {
        \\    return switch (c) {
        \\        .red => 1,
        \\        .green => 10,
        \\        .blue => 100,
        \\    };
        \\}
        \\
        \\pub fn pick(x: i32) i32 {
        \\    const h = half(x) ?? -1;
        \\    const c = check(x) catch 0;
        \\    const s: Shape = if (x > 5) .{ .rect = .{ .w = x, .h = 2 } } else .{ .square = x };
        \\    return h * 10000 + c * 100 + area(s) + weight(if (x > 0) .blue else .green);
        \\}
        \\
    )) as usize);
    try #expect(f(8) == 40000 + 900 + 16 + 100);
    try #expect(f(3) == -10000 + 400 + 9 + 100);
    try #expect(f(-4) == -20000 + 0 + 16 + 10);
}

test "生成：内建（带溢出的运算、位运算、数学、原子、#bit_cast）" {
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit(a);
    const f = #ptr_from_int(*fn (u32, i32) i64, (try j.compile(a, "bits",
        \\pub fn bits(x: u32, y: i32) i64 {
        \\    var t: i64 = 0;
        \\    t += #ctz(x) + #clz(x) * 100 + #pop_count(x) * 10000; // x = 0b1100：2、28、2
        \\    t += #min(y, 3) + #max(y, -3) * 10 + #abs(y) * 1000; // y = -7：-7、-3、7
        \\    const big = #checked_add(x, 0xFFFFFFF4) ?? 0; // 0xC + 0xFFFFFFF4 溢出
        \\    const small = #checked_add(x, 1) ?? 0;
        \\    t += (big + small) as i64 * 1000000;
        \\    t += #rotl(x, 30) as i64 * 100000000; // 0b1100 转 30 位 = 0b11
        \\    var n: u32 = 5;
        \\    _ = #atomic_rmw(&n, .add, 2, .seq_cst);
        \\    const old = #atomic_cmpxchg(&n, 7, 9, .seq_cst, .seq_cst); // 成功：null
        \\    if (old == null and #atomic_load(&n, .acquire) == 9) t += 1000000000;
        \\    const r = #sqrt(16.0 as f64);
        \\    if (r == 4.0 and #bit_cast(u32, 1.0 as f32) == 0x3F800000) t += 10000000000;
        \\    return t;
        \\}
        \\
    )) as usize);
    try #expect(f(12, -7) == 10000000000
        + 1000000000
        + 3 * 100000000
        + 13 * 1000000
        + 2
        + 2800
        + 20000
        + (-7)
        + (-3) * 10
        + 7000);
}

test "生成：向量（运算、比较、读写、shuffle、归约、掩码、gather）" {
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit(a);
    const f = #ptr_from_int(*fn (f32) i64, (try j.compile(a, "lanes",
        \\const F4 = #Vector(4, f32);
        \\const I4 = #Vector(4, i32);
        \\
        \\pub fn lanes(k: f32) i64 {
        \\    var xs = [_]f32{ 1, 2, 3, 4, 5, 6, 7, 8 };
        \\    const v = #load(F4, xs[2..]); // 3 4 5 6
        \\    const w = v * #splat(F4, k) + F4{ 1, 1, 1, 1 }; // k = 2：7 9 11 13
        \\    #store(xs[0..], w);
        \\    var t: i64 = (#reduce_add(w) as i64) * 1000; // 40
        \\    const m = w > #splat(F4, 10.0); // f f t t
        \\    t += #bitmask(m) as i64 * 100; // 0b1100 = 12
        \\    const r = #shuffle(w, .{ 3, 2, 1, 0 });
        \\    t += r[0] as i64 * 10; // 13
        \\    const ints = v as I4; // 3 4 5 6
        \\    const idx = I4{ 7, 0, 1, 7 };
        \\    const g = #gather(F4, xs[0..], idx); // 8 7 9 8
        \\    t += (#reduce_max(ints) + #reduce_min(g as I4)) as i64; // 6 + 7
        \\    var arr = w as [4]f32;
        \\    arr[1] = xs[0];
        \\    t += arr[1] as i64 * 100000; // 7
        \\    return t;
        \\}
        \\
    )) as usize);
    try #expect(f(2.0) == 700000 + 40000 + 1200 + 130 + 13);
}

// C 的调用约定的测试：宿主这边（种子编的，传法照 clang）的函数和生成的代码互相调
const Pair = struct { a: i32, b: i32 }; // 8 字节：Win64 按 i64、SysV 按 i64
const Big = struct { x: i64, y: i64, z: i64 }; // 24 字节：Win64 传地址、SysV 按值压栈
const Mix = struct { f: f32, d: f64 }; // SysV：{ float, double }

fn host_mix(p: Pair, b: Big, x: u8, flag: bool, s: []const u8, m: Mix) Big {
    return .{
        .x = p.a * 10 + p.b,
        .y = b.x + b.y + b.z + x as i64,
        .z = (if (flag) s.len as i64 else 100) + ((m.f * 2.0) as f64 + m.d) as i64
    };
}

fn host_neg(x: i32) i32 {
    return -x;
}

test "生成：C 的调用约定（extern、export、*fn 两边互相调）" {
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit(a);
    const hm: *fn (Pair, Big, u8, bool, []const u8, Mix) Big = host_mix;
    try j.define("host_mix", #int_from_ptr(hm));
    const f = #ptr_from_int(*fn (Pair, Big, u8, bool, []const u8, Mix, *fn (i32) i32) Big, (try j.compile(a, "jit_mix",
        \\const Pair = struct { a: i32, b: i32 };
        \\const Big = struct { x: i64, y: i64, z: i64 };
        \\const Mix = struct { f: f32, d: f64 };
        \\
        \\extern fn host_mix(p: Pair, b: Big, x: u8, flag: bool, s: []const u8, m: Mix) Big;
        \\
        \\fn twice(x: i32) i32 {
        \\    return x * 2;
        \\}
        \\
        \\fn apply(g: *fn (i32) i32, x: i32) i32 {
        \\    return g(x);
        \\}
        \\
        \\export fn jit_mix(p: Pair, b: Big, x: u8, flag: bool, s: []const u8, m: Mix, cb: *fn (i32) i32) Big {
        \\    var r = host_mix(.{ .a = p.b, .b = p.a }, b, x + 1, !flag, s, .{ .f = m.f + 1.0, .d = m.d });
        \\    r.x += cb(5) * 1000 + apply(twice, 7) * 100000;
        \\    return r;
        \\}
        \\
    )) as usize);
    const r = f(.{ .a = 1, .b = 2 }, .{ .x = 3, .y = 4, .z = 5 }, 7, false, "hello", .{ .f = 1.5, .d = 0.5 }, host_neg);
    try #expect(r.x == 21 + (-5) * 1000 + 14 * 100000); // host_mix 收到 a = 2、b = 1
    try #expect(r.y == 3 + 4 + 5 + 8);
    try #expect(r.z == 5 + 5); // flag 取反以后是 true：s.len；(1.5 + 1) * 2 + 0.5 = 5.5 → 5
}

// 同一批签名的 basalt 写法和 C 写法：C 的交给工具链的 clang 编，和 cabi.bsl 排的比
const abi_bsl =
    \\const S1 = struct { a: u8 };
    \\const S3 = struct { a: u8, b: u8, c: u8 };
    \\const S8 = struct { a: i32, b: i32 };
    \\const S12 = struct { a: i32, b: i32, c: i32 };
    \\const S16 = struct { a: i64, b: i64 };
    \\const FF = struct { a: f32, b: f32 };
    \\const FFF = struct { a: f32, b: f32, c: f32 };
    \\const DD = struct { a: f64, b: f64 };
    \\const DI = struct { a: f64, b: i32 };
    \\const IF = struct { a: i32, b: f32 };
    \\const FD = struct { a: f32, b: f64 };
    \\const Big = struct { a: i64, b: i64, c: i64 };
    \\const F4 = #Vector(4, f32);
    \\const V4 = struct { v: F4 };
    \\const Arr = struct { a: [3]f32 };
    \\const Ptrs = struct { p: *u8, q: ?*u8 };
    \\@layout(.packed)
    \\const Pk = struct { a: u8, b: i32 };
    \\const Bits = packed struct(u16) { a: u7, b: u9 };
    \\const Kind = enum(u8) { num, text, empty };
    \\const Value = union(Kind) { num: i64, text: []const u8, empty };
    \\const Small = union(Kind) { num: i32, text: f32, empty };
    \\const Color = enum(i16) { red, green };
    \\const BE = struct { a: bool, b: Kind, c: u16 };
    \\
    \\extern fn c_ints(a: bool, b: i8, c: u16, d: i16, e: u32, f: i64) u8;
    \\extern fn c_i128(a: i128, b: u128) i128;
    \\extern fn c_floats(a: f32, b: f64) f32;
    \\extern fn c_s1(a: S1) S1;
    \\extern fn c_s3(a: S3) S3;
    \\extern fn c_s8(a: S8) S8;
    \\extern fn c_s12(a: S12) S12;
    \\extern fn c_s16(a: S16) S16;
    \\extern fn c_ff(a: FF) FF;
    \\extern fn c_fff(a: FFF) FFF;
    \\extern fn c_dd(a: DD) DD;
    \\extern fn c_di(a: DI) DI;
    \\extern fn c_if(a: IF) IF;
    \\extern fn c_fd(a: FD) FD;
    \\extern fn c_big(a: Big) Big;
    \\extern fn c_v4s(a: V4) V4;
    \\extern fn c_arr(a: Arr) Arr;
    \\extern fn c_ptrs(a: Ptrs) Ptrs;
    \\extern fn c_pk(a: Pk) Pk;
    \\extern fn c_bits(a: Bits) Bits;
    \\extern fn c_value(a: Value) Value;
    \\extern fn c_small(a: Small) Small;
    \\extern fn c_color(a: Color) Color;
    \\extern fn c_be(a: BE) BE;
    \\extern fn c_slice(a: []const u8) []const u8;
    \\extern fn c_opt(a: ?i32) ?i32;
    \\extern fn c_optp(a: ?*u8) ?*u8;
    \\extern fn c_eu(a: !i32) !i32;
    \\extern fn c_ev(a: !void, b: anyerror) !void;
    \\extern fn c_vec2(a: #Vector(2, f32)) #Vector(2, f32);
    \\extern fn c_vec4(a: F4) F4;
    \\extern fn c_vec8(a: #Vector(8, f32)) #Vector(8, f32);
    \\extern fn c_vec4d(a: #Vector(4, f64)) #Vector(4, f64);
    \\extern fn c_vec16(a: #Vector(16, f32)) #Vector(16, f32);
    \\extern fn c_vec32b(a: #Vector(32, u8)) #Vector(32, u8);
    \\extern fn c_many(a: i64, b: i64, c: i64, d: i64, e: i64, f: i64, g: S16, h: DD, i: S8) void;
    \\extern fn c_manyf(a: f64, b: f64, c: f64, d: f64, e: f64, f: f64, g: f64, h: f64, i: DD, j: FF, k: f32) void;
    \\extern fn c_sret_regs(a: i64, b: i64, c: i64, d: i64, e: i64, f: S8) Big;
    \\extern fn c_var(f: [*:0]const u8, ...) i32;
    \\extern fn c_void() void;
    \\
;

const abi_c =
    \\typedef float v2f __attribute__((ext_vector_type(2)));
    \\typedef float v4f __attribute__((ext_vector_type(4)));
    \\typedef float v8f __attribute__((ext_vector_type(8)));
    \\typedef double v4d __attribute__((ext_vector_type(4)));
    \\typedef float v16f __attribute__((ext_vector_type(16)));
    \\typedef unsigned char v32b __attribute__((ext_vector_type(32)));
    \\struct S1 { unsigned char a; };
    \\struct S3 { unsigned char a, b, c; };
    \\struct S8 { int a, b; };
    \\struct S12 { int a, b, c; };
    \\struct S16 { long long a, b; };
    \\struct FF { float a, b; };
    \\struct FFF { float a, b, c; };
    \\struct DD { double a, b; };
    \\struct DI { double a; int b; };
    \\struct IF { int a; float b; };
    \\struct FD { float a; double b; };
    \\struct Big { long long a, b, c; };
    \\struct V4 { v4f v; };
    \\struct Arr { float a[3]; };
    \\struct Ptrs { void *p; void *q; };
    \\struct Pk { unsigned char a; int b; } __attribute__((packed));
    \\struct Slice { void *ptr; __SIZE_TYPE__ len; }; // 切片的长度是 usize（size_t）
    \\struct Value { unsigned char tag; union { long long v0; struct Slice v1; } payload; };
    \\struct Small { unsigned char tag; union { int v0; float v1; } payload; };
    \\struct BE { _Bool a; unsigned char b; unsigned short c; };
    \\struct Opt { int value; unsigned char has; };
    \\struct EU { int value; unsigned short err; };
    \\unsigned char c_ints(_Bool a, signed char b, unsigned short c, short d, unsigned int e, long long f);
    \\#ifdef __SIZEOF_INT128__
    \\typedef __int128 i128; typedef unsigned __int128 u128;
    \\#else
    \\typedef _BitInt(128) i128; typedef unsigned _BitInt(128) u128; // 32 位的目标没有 __int128：basalt 的 i128 照 _BitInt(128) 的传法
    \\#endif
    \\i128 c_i128(i128 a, u128 b);
    \\float c_floats(float a, double b);
    \\struct S1 c_s1(struct S1 a);
    \\struct S3 c_s3(struct S3 a);
    \\struct S8 c_s8(struct S8 a);
    \\struct S12 c_s12(struct S12 a);
    \\struct S16 c_s16(struct S16 a);
    \\struct FF c_ff(struct FF a);
    \\struct FFF c_fff(struct FFF a);
    \\struct DD c_dd(struct DD a);
    \\struct DI c_di(struct DI a);
    \\struct IF c_if(struct IF a);
    \\struct FD c_fd(struct FD a);
    \\struct Big c_big(struct Big a);
    \\struct V4 c_v4s(struct V4 a);
    \\struct Arr c_arr(struct Arr a);
    \\struct Ptrs c_ptrs(struct Ptrs a);
    \\struct Pk c_pk(struct Pk a);
    \\unsigned short c_bits(unsigned short a);
    \\struct Value c_value(struct Value a);
    \\struct Small c_small(struct Small a);
    \\short c_color(short a);
    \\struct BE c_be(struct BE a);
    \\struct Slice c_slice(struct Slice a);
    \\struct Opt c_opt(struct Opt a);
    \\void *c_optp(void *a);
    \\struct EU c_eu(struct EU a);
    \\unsigned short c_ev(unsigned short a, unsigned short b);
    \\v2f c_vec2(v2f a);
    \\v4f c_vec4(v4f a);
    \\v8f c_vec8(v8f a);
    \\v4d c_vec4d(v4d a);
    \\v16f c_vec16(v16f a);
    \\v32b c_vec32b(v32b a);
    \\void c_many(long long a, long long b, long long c, long long d, long long e, long long f, struct S16 g, struct DD h, struct S8 i);
    \\void c_manyf(double a, double b, double c, double d, double e, double f, double g, double h, struct DD i, struct FF j, float k);
    \\struct Big c_sret_regs(long long a, long long b, long long c, long long d, long long e, struct S8 f);
    \\int c_var(const char *f, ...);
    \\void c_void(void);
    \\void *refs[] = { (void *)c_ints, (void *)c_i128, (void *)c_floats, (void *)c_s1, (void *)c_s3, (void *)c_s8, (void *)c_s12, (void *)c_s16,
    \\    (void *)c_ff, (void *)c_fff, (void *)c_dd, (void *)c_di, (void *)c_if, (void *)c_fd, (void *)c_big, (void *)c_v4s, (void *)c_arr,
    \\    (void *)c_ptrs, (void *)c_pk, (void *)c_bits, (void *)c_value, (void *)c_small, (void *)c_color, (void *)c_be, (void *)c_slice,
    \\    (void *)c_opt, (void *)c_optp, (void *)c_eu, (void *)c_ev, (void *)c_vec2, (void *)c_vec4, (void *)c_vec8, (void *)c_vec4d,
    \\    (void *)c_vec16, (void *)c_vec32b, (void *)c_many, (void *)c_manyf, (void *)c_sret_regs, (void *)c_var, (void *)c_void };
    \\
;

// cabi.bsl 排的传法写成一行，和 clang 打的 IR 比得上的部分（类型、signext / zeroext、sret、byval、变参）：zeroext i8 (i1 zeroext, ptr byval, ...)
fn render(e: *Emitter, l: *const cabi.Lower, variadic: bool, out: *RawList(u8)) void {
    const al = e.names.allocator();
    if (l.ret.sext) out.append_slice(al, "signext ");
    if (l.ret.zext) out.append_slice(al, "zeroext ");
    if (l.ret.inreg) out.append_slice(al, "inreg ");
    type_text(
        e, if (l.ret.kind == .direct or l.ret.kind == .extend) cabi.to_llvm(e, l.ret.coerce.!) else e.void_t(), out
    );
    out.append_slice(al, " (");
    var n: usize = 0;
    if (l.sret) {
        out.append_slice(al, "ptr sret");
        n += 1;
    }
    for x in l.args {
        if (x.pad) |pt| { // 空参数
            if (n > 0) out.append_slice(al, ", ");
            n += 1;
            type_text(e, cabi.to_llvm(e, pt), out);
        }
        switch (x.kind) {
            .direct, .extend => {
                const ct = cabi.to_llvm(e, x.coerce.!);
                const pieces = cconv.pieces(x.coerce.!);
                const parts = if (x.flatten) pieces.len else 1;
                for j in [0..parts) {
                    if (x.flatten and cconv.is_padding(x.padded, pieces[j])) continue;
                    if (n > 0) out.append_slice(al, ", ");
                    n += 1;
                    type_text(e, if (x.flatten) e.api.struct_get_type_at_index(ct, j as u32) else ct, out);
                    if (x.stack_align != 0) out.append_slice(al, fmt.alloc_print(al, $" alignstack({x.stack_align})"));
                    if (x.sext) out.append_slice(al, " signext");
                    if (x.zext) out.append_slice(al, " zeroext");
                    if (x.inreg) out.append_slice(al, " inreg");
                }
            },
            .indirect => {
                if (n > 0) out.append_slice(al, ", ");
                n += 1;
                out.append_slice(al, if (x.byval) "ptr byval" else "ptr");
            },
            .ignore => {},
        }
    }
    if (variadic) out.append_slice(al, if (n > 0) ", ..." else "...");
    out.append_slice(al, ")");
}

fn type_text(e: *Emitter, t: *llvm.Type, out: *RawList(u8)) void {
    const s = e.api.print_type_to_string(t).!;
    out.append_slice(e.names.allocator(), c.span(s));
    e.api.dispose_message(s);
}

// s 里的 from 都换成 to（%struct.X 后面紧跟着名字里能有的字符时不算）
fn replace_all(a: mem.Allocator, s: []const u8, from: []const u8, to: []const u8) []const u8 {
    var out = List(u8).init(a);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i..].starts_with(from)) {
            const j = i + from.len;
            const more = j < s.len
                and (s[j] == '.'
                    or s[j] == '_'
                    or (s[j] >= '0' and s[j] <= '9')
                    or (s[j] >= 'a' and s[j] <= 'z')
                    or (s[j] >= 'A' and s[j] <= 'Z'));
            if (!more) {
                out.append_slice(to);
                i = j;
                continue;
            }
        }
        out.push(s[i]);
        i += 1;
    }
    return out.to_owned_slice();
}

// clang 打的一行 declare 写成 render 的样子；返回（名字, 那一行）
fn clang_line(a: mem.Allocator, line: []const u8) ?[2][]const u8 {
    const at = line.index_of("@") ?? return null;
    const open = line[at..].index_of("(") ?? return null;
    const name = line[at + 1 .. at + open];
    var out = List(u8).init(a);
    var words = line[0..at].split(" ");
    var first = true;
    while (words.next()) |w| {
        if (w.len == 0 or w == "declare" or w == "define" or w == "dso_local" or w == "noundef" or w == "dllimport")
            continue;
        if (!first) out.push(' ');
        out.append_slice(w);
        first = false;
    }
    out.append_slice(" (");
    // 参数：按顶层的逗号分开；每个取类型（<…>、{…} 整个）和 signext / zeroext / sret / byval
    const close = line.last_index_of(")") ?? return null;
    const ps = line[at + open + 1 .. close];
    var depth: i32 = 0;
    var start: usize = 0;
    var n: usize = 0;
    for i in [0 .. ps.len + 1) {
        if (i < ps.len) {
            const ch = ps[i];
            if (ch == '<' or ch == '{' or ch == '(') depth += 1;
            if (ch == '>' or ch == '}' or ch == ')') depth -= 1;
            if (ch != ',' or depth != 0) continue;
        }
        const p = ps[start..i].trim();
        start = i + 1;
        if (p.len == 0) continue;
        if (n > 0) out.append_slice(", ");
        n += 1;
        var tlen: usize = p.index_of(" ") ?? p.len;
        if (p[0] == '<' or p[0] == '{' or p[0] == '[')
            tlen = (p.index_of(if (p[0] == '<') ">" else if (p[0] == '[') "]" else "}") ?? p.len - 1) + 1;
        out.append_slice(p[0..tlen]);
        const rest = p[tlen..];
        if (rest.index_of(" alignstack(")) |k|
            out.append_slice(fmt.alloc_print(
                a, $" alignstack({rest[k + 12 .. k + 12 + (rest[k + 12 ..].index_of(")") ?? 0)]})"
            ));
        if (rest.index_of(" signext") != null) out.append_slice(" signext");
        if (rest.index_of(" zeroext") != null) out.append_slice(" zeroext");
        if (rest.index_of(" inreg") != null) out.append_slice(" inreg");
        if (rest.index_of(" sret(") != null) out.append_slice(" sret");
        if (rest.index_of(" byval(") != null) out.append_slice(" byval");
    }
    out.append_slice(")");
    return .{ name, out.to_owned_slice() };
}

test "生成：C 的调用约定和 clang 算的一样（Win64、SysV、SysV 没有 AVX、AAPCS64、LP64D、ELFv2、s390x、N64、i386、AAPCS-VFP）" {
    const a = testing.allocator();
    var l = try Llvm.open(a);
    defer l.deinit();
    const api = &l.api;
    var cs = try Case.open(a, "abi_cases", abi_bsl, false);
    defer cs.deinit(a);
    const al = cs.arena.allocator();
    const c_path = fmt.alloc_print(al, $"{cs.p.units.items[0].path}.c");
    try io.write_file(io.blocking(), c_path, abi_c);
    const targets = [_]platform.Target{
        .{ .arch = .x86_64, .os = .windows },
        .{ .arch = .x86_64, .os = .linux },
        .{ .arch = .x86_64, .os = .android }, // 基线是 x86-64-v2（没有 AVX）：256 位的向量走内存
        .{ .arch = .aarch64, .os = .linux }, // 不是宿主的也比（只比传法，不要设备）
        .{ .arch = .aarch64, .os = .macos },
        .{ .arch = .riscv64, .os = .linux }, // clang 出 IR 不要那个后端（Windows 的 llvm-mingw 没带也能比）
        .{ .arch = .loongarch64, .os = .linux },
        .{ .arch = .powerpc64le, .os = .linux },
        .{ .arch = .s390x, .os = .linux },
        .{ .arch = .mips64el, .os = .linux },
        .{ .arch = .i686, .os = .linux },
        .{ .arch = .armv7, .os = .linux },
    };
    const clang = (toolchain.find(al, toolchain.install_dir(al)) ?? return error.not_found).clang;
    var bad: usize = 0;
    for t in targets {
        // clang 的：编成 IR，取每个 declare
        const triple = fmt.alloc_print(al, $"--target={c.span(t.triple())}");
        var res = try process.run(io.blocking(), a, .{
            .argv = &.{ clang, triple, t.march(), "-S", "-emit-llvm", "-O0", "-w", "-o", "-", c_path },
            .stdout = .pipe,
            .stderr = .pipe
        });
        defer res.deinit(a);
        if (res.code != 0) io.println(res.stderr);
        try #expect(res.code == 0);
        var theirs: HashMap([]const u8, []const u8) = .{};
        var layout: []const u8 = "";
        var named = List([2][]const u8).init(al); // %struct.X = type { … }：比之前换成字面的（我们这边按字面的结构体写）
        var lines = res.stdout.lines();
        while (lines.next()) |ln| {
            if (ln.starts_with("target datalayout = \"")) layout = ln[21..^1];
            if (ln.starts_with("%") and ln.index_of(" = type ") != null) {
                const eq = ln.index_of(" = type ").!;
                named.push(.{ ln[0..eq], ln[eq + 8 ..] });
            }
            if (!ln.starts_with("declare ")) continue;
            if (clang_line(al, ln)) |x| {
                var text = x[1];
                for nt in named.items { text = replace_all(al, text, nt[0], nt[1]); }
                theirs.put(al, x[0], text);
            }
        }
        // 我们的：同一个 datalayout
        const ctx = api.context_create();
        const m = api.module_create_with_name_in_context("abi", ctx);
        const lz = c.dupe_z(al, layout);
        api.set_data_layout(m, lz.ptr);
        const td = api.create_target_data(lz.ptr);
        var e = Emitter.init(api, a, &cs.w, m, td, .{ .platform = t });
        const lay = t.layout();
        for f in cs.w.functions.items {
            if (f.unit != 0 or !f.is_extern) continue;
            // i686 的 i128 参数照 LLVM 调库函数的传法按值传（C 那边没有 __int128，_BitInt(128) 传地址：不照它，cabi.bsl 的 x86_32）
            if ((t.arch == .i686 or t.arch == .armv7) and f.symbol == "c_i128") continue; // 32 位的 C 没有 __int128
            // sema 自己的布局（编译期的 #size_of 用）和这个目标的 DataLayout 对得上
            for pt in f.ty.!.data.function.params {
                if (types.type_size(&lay, pt) != e.size_of(pt) or types.type_align(&lay, pt) != e.align_of(pt)) {
                    io.println($"{t.name()} {f.symbol}: {types.type_key(e.names.allocator(), pt)} is {types.type_size(&lay, pt)} / {types.type_align(&lay, pt)} in sema, {e.size_of(pt)} / {e.align_of(pt)} in LLVM");
                    bad += 1;
                }
            }
            var mine: RawList(u8) = .{};
            const low = cabi.lower(&e, f.ty.!);
            if (low == null) {
                io.println($"{t.name()} {f.symbol}: no C plan");
                bad += 1;
                mine.deinit(e.names.allocator());
                continue;
            }
            render(&e, low, f.variadic, &mine);
            const want = theirs.get(f.symbol) ?? "(clang didn't declare it)";
            if (want != mine.items) {
                io.println($"{t.name()} {f.symbol}:\n  clang: {want}\n  ours:  {mine.items}");
                bad += 1;
            }
            mine.deinit(e.names.allocator());
        }
        for u in e.unsupported.items { io.println($"unsupported: {u}"); }
        e.deinit();
        api.dispose_target_data(td);
        api.dispose_module(m);
        api.context_dispose(ctx);
        named.deinit();
        theirs.deinit(al);
    }
    try #expect(bad == 0);
}

test "生成：调试信息（函数、变量、类型、内联的位置）能过校验、照样能跑" {
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit(a);
    j.debug_info = true;
    j.keep_ir = true;
    const f = #ptr_from_int(*fn (i32) i32, (try j.compile(a, "dbg_main",
        \\const Point = struct { x: i32, y: i32, next: ?*Point };
        \\const Shape = union(enum) { dot, square: i32 };
        \\
        \\fn twice(v: i32, calc: Fn($X) i32) i32 {
        \\    return calc(v);
        \\}
        \\
        \\fn each_twice(xs: []const u8, body: Fn(i32) void) void {
        \\    for x in xs { body(x as i32 * 2); }
        \\}
        \\
        \\fn area(s: Shape) i32 {
        \\    return switch (s) {
        \\        .dot => 0,
        \\        .square => |n| n * n,
        \\    };
        \\}
        \\
        \\pub fn dbg_main(k: i32) i32 {
        \\    var p = Point{ .x = k, .y = twice(k, |v| => v * 2), .next = null };
        \\    const items = [_]u8{ 1, 2, 3 };
        \\    const view: []const u8 = items[0..];
        \\    var total: i32 = area(.{ .square = p.x }) + p.y;
        \\    for b in view { total += b; }
        \\    each_twice(view, |v| => {
        \\        total += v;
        \\    });
        \\    p.next = &p;
        \\    if (p.next) |q| total += q.x;
        \\    return total;
        \\}
        \\
    )) as usize);
    try #expect(f(3) == 9 + 6 + 6 + 12 + 3);
    const ir = j.ir.!;
    try #expect(ir.index_of("!DICompileUnit(") != null);
    try #expect(ir.index_of("!DISubprogram(name: \"dbg_main.dbg_main\"") != null
        or ir.index_of("!DISubprogram(name: \"dbg_main") != null);
    try #expect(ir.index_of("!DILocalVariable(name: \"total\"") != null);
    try #expect(ir.index_of("!DILocalVariable(name: \"k\", arg: 1") != null);
    try #expect(ir.index_of("name: \"dbg_main.Point\"") != null); // 类型按符号名
    try #expect(ir.index_of("!DISubprogram(name: \"dbg_main.twice(") != null); // 名字带着模块；按回调参数特化的函数保留调用处的内联位置
    try #expect(ir.index_of("inlinedAt:") != null);
}

test "生成：经 *volatile 的读写是 volatile 的（字段、复合赋值、取地址、整个结构体的拷贝），照样能跑" {
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit(a);
    j.keep_ir = true;
    const f = #ptr_from_int(*fn (u32) u32, (try j.compile(a, "vol_main",
        \\const Regs = struct { data: u32, dir: u32, buf: [4]u8 };
        \\
        \\fn poke(r: *volatile Regs, n: u32) u32 {
        \\    r.dir = 1;
        \\    r.data |= n;
        \\    const p = &r.data;
        \\    p.* += 1;
        \\    var copy = r.*;
        \\    copy.dir += 1;
        \\    r.* = copy;
        \\    return r.data + r.dir;
        \\}
        \\
        \\pub fn vol_main(n: u32) u32 {
        \\    var regs = Regs{ .data = 0, .dir = 0, .buf = .{ 0, 0, 0, 0 } };
        \\    return poke(&regs, n);
        \\}
        \\
    )) as usize);
    try #expect(f(4) == 7);
    const ir = j.ir.!;
    try #expect(ir.index_of("store volatile i32 1") != null);
    try #expect(ir.index_of("load volatile i32") != null);
    const whole = ir.index_of("i64 12, i1 true)");
    if (whole == null) return error.not_found; // 整个结构体：volatile 的 memcpy
    try #expect(ir[whole + 1 ..].index_of("i64 12, i1 true)") != null); // 整个读一次、整个写一次
}

test "生成：#asm（输出、输入、绑到输出的输入、clobber、没输出的屏障），照样能跑" {
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit(a);
    j.keep_ir = true;
    // JIT 跑在宿主上：x86-64 是 AT&T 的两操作数（add 的输入绑到输出上），aarch64（macOS 的 CI）是三操作数
    const x86 = builtin.arch == "x86_64";
    const src = if (x86)
        \\pub fn asm_main(x: u32) u32 {
        \\    const y = #asm("mov {1}, {0}", .{ .out = .{ "=r", u32 }, .in = .{.{ "r", x }}, .pure = true });
        \\    #asm("", .{ .clobber = .{"memory"} });
        \\    return #asm("add {2}, {0}", .{ .out = .{ "=r", u32 }, .in = .{ .{ "0", y }, .{ "r", x } }, .clobber = .{"cc"} });
        \\}
        \\
    else
        \\pub fn asm_main(x: u32) u32 {
        \\    const y = #asm("mov {0}, {1}", .{ .out = .{ "=r", u32 }, .in = .{.{ "r", x }}, .pure = true });
        \\    #asm("", .{ .clobber = .{"memory"} });
        \\    return #asm("add {0}, {1}, {2}", .{ .out = .{ "=r", u32 }, .in = .{ .{ "r", y }, .{ "r", x } }, .clobber = .{"cc"} });
        \\}
        \\
    ;
    const f = #ptr_from_int(*fn (u32) u32, (try j.compile(a, "asm_main", src)) as usize);
    try #expect(f(21) == 42);
    const ir = j.ir.!;
    try #expect(ir.index_of(if (x86) "asm \"mov $1, $0\", \"=r,r,~{dirflag},~{fpsr},~{flags}\""
        else "asm \"mov $0, $1\", \"=r,r\"") != null);
    try #expect(ir.index_of("asm sideeffect \"\", \"~{memory}") != null);
    try #expect(ir.index_of(if (x86) "asm sideeffect \"add $2, $0\", \"=r,0,r,~{cc},~{dirflag},~{fpsr},~{flags}\""
        else "asm sideeffect \"add $0, $1, $2\", \"=r,r,r,~{cc}\"") != null);
}

test "生成：@naked（没有序言尾声、导出的名字就是它自己、末尾 unreachable），按约定从寄存器返回照样能跑" {
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit(a);
    j.keep_ir = true;
    // 汇编自己把结果放进返回值的寄存器、自己返回（x86-64：eax、ret；aarch64：w0、ret）
    const src = if (builtin.arch == "x86_64")
        \\@naked
        \\export fn naked_answer() void {
        \\    #asm("movl $42, %eax");
        \\    #asm("ret");
        \\}
        \\
    else
        \\@naked
        \\export fn naked_answer() void {
        \\    #asm("mov w0, #42");
        \\    #asm("ret");
        \\}
        \\
    ;
    const f = #ptr_from_int(*fn () u32, (try j.compile(a, "naked_answer", src)) as usize);
    try #expect(f() == 42);
    const ir = j.ir.!;
    try #expect(ir.index_of("@naked_answer()") != null and ir.index_of("naked_answer.impl") == null); // 没有 .impl 和转接函数
    try #expect(ir.index_of(" naked ") != null and ir.index_of(" noinline ") != null);
    try #expect(ir.index_of("unreachable") != null);
}

test "生成：@naked 带参数（不建参数的栈槽），汇编按 C 的约定从寄存器读" {
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit(a);
    j.keep_ir = true;
    // 两个 u32 相加放进返回值的寄存器：Win64 在 ecx、edx，System V 在 edi、esi，aarch64 在 w0、w1
    const src = if (builtin.arch != "x86_64")
        \\@naked
        \\export fn naked_add(x: u32, y: u32) void {
        \\    #asm("add w0, w0, w1");
        \\    #asm("ret");
        \\}
        \\
    else if (builtin.os == .windows)
        \\@naked
        \\export fn naked_add(x: u32, y: u32) void {
        \\    #asm("leal (%rcx,%rdx), %eax");
        \\    #asm("ret");
        \\}
        \\
    else
        \\@naked
        \\export fn naked_add(x: u32, y: u32) void {
        \\    #asm("leal (%rdi,%rsi), %eax");
        \\    #asm("ret");
        \\}
        \\
    ;
    const f = #ptr_from_int(*fn (u32, u32) u32, (try j.compile(a, "naked_add", src)) as usize);
    try #expect(f(40, 2) == 42);
    const ir = j.ir.!;
    const at = ir.index_of("@naked_add(") ?? return error.missing;
    const body = ir[at..][0 .. ir[at..].index_of("\n}") ?? return error.missing];
    try #expect(body.index_of("alloca") == null and body.index_of("store") == null); // 参数没有栈槽
}

test "生成：C 的 main（初始化运行时、main 返回错误时交给 bs_report_error）" {
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit(a);
    j.keep_ir = true;
    _ = try j.compile(a, "main",
        \\
        \\fn work(x: i32) !i32 {
        \\    if (x < 0) return error.bad;
        \\    return x;
        \\}
        \\
        \\pub fn main() !void {
        \\    _ = work(1) catch |err| return err;
        \\}
        \\
    );
    const ir = j.ir.!;
    try #expect(ir.index_of("define i32 @main(i32 %0, ptr %1)") != null);
    try #expect(ir.index_of("call void @bs_rt_init(i32 %0, ptr %1)") != null);
    try #expect(ir.index_of("@bs_report_error(i16 zeroext") != null);
    try #expect(ir.index_of("@bs.error_names") != null);
}

test "生成：@target 的分派、循环的属性、含联合的常量、#hash" {
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit(a);
    j.keep_ir = true;
    // @target 的特性按宿主的架构写（另一个架构的检查器报 S002）
    const feats = if (builtin.arch == "aarch64") "@target(.{ \"sve2\", \"dotprod\" })"
        else "@target(.{ \"avx512f\", \"avx2\" })";
    const src = fmt.alloc_print(a, $"{misc_head}{feats}\n{misc_tail}");
    defer mem.free(a, src);
    const f = #ptr_from_int(*fn (i32) i64, (try j.compile(a, "misc", src)) as usize);
    try #expect(f(7) == 21 + (9 + 0 + 10) * 10 + 16 * 1000 + 100000);
    const ir = j.ir.!;
    try #expect(ir.index_of("misc.scale.impl") != null); // 分派存挑出来的版本的地方
    try #expect(ir.index_of("llvm.loop.unroll.count") != null);
}

const misc_head =
    \\const Shape = union(enum) { dot, square: i32, rect: struct { w: i32, h: i32 } };
    \\
    \\const shapes = [_]Shape{ .{ .square = 3 }, .dot, .{ .rect = .{ .w = 2, .h = 5 } } };
    \\var picked: ?Shape = .{ .square = 4 };
    \\
    \\
;

const misc_tail =
    \\fn scale(x: i32) i32 {
    \\    return x * 3;
    \\}
    \\
    \\fn area(s: Shape) i32 {
    \\    return switch (s) {
    \\        .dot => 0,
    \\        .square => |n| n * n,
    \\        .rect => |r| r.w * r.h,
    \\    };
    \\}
    \\
    \\pub fn misc(k: i32) i64 {
    \\    var t: i64 = scale(k); // 分派挑哪个版本结果都一样
    \\    @unroll(4)
    \\    for sh in shapes { t += area(sh) * 10; }
    \\    if (picked) |p| t += area(p) * 1000;
    \\    const h1 = #hash(k as u64);
    \\    const h2 = #hash(k as u64);
    \\    const h3 = #hash((k + 1) as u64);
    \\    if (h1 == h2 and h1 != h3 and #hash("abc") == #hash("abc")) t += 100000;
    \\    return t;
    \\}
    \\
;

test "生成：分支的提示（#branch_hint 换算到条件上、switch 的权重、#unpredictable、显式转交错误的路径）" {
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit(a);
    j.keep_ir = true;
    const f = #ptr_from_int(*fn (i32) i32, (try j.compile(a, "hints",
        \\
        \\fn half(x: i32) !i32 {
        \\    if (x < 0) {
        \\        #branch_hint(.cold);
        \\        return error.bad;
        \\    }
        \\    return x / 2;
        \\}
        \\
        \\fn twice(x: i32) !i32 {
        \\    const h = half(x) catch |err| return err;
        \\    return h * 2;
        \\}
        \\
        \\fn kind(x: i32) i32 {
        \\    var r: i32 = 0;
        \\    switch (x) {
        \\        0 => {
        \\            #branch_hint(.likely);
        \\            r = 1;
        \\        },
        \\        1 => r = 2,
        \\        else => {
        \\            #branch_hint(.unlikely);
        \\            r = 3;
        \\        },
        \\    }
        \\    return r;
        \\}
        \\
        \\fn smaller(x: i32, y: i32) i32 {
        \\    return if (#unpredictable(x < y)) x else y;
        \\}
        \\
        \\pub fn hints(x: i32) i32 {
        \\    const t = twice(x) catch return -1;
        \\    return t + kind(x) * 100 + smaller(x, 3) * 1000;
        \\}
        \\
    )) as usize);
    try #expect(f(4) == 4 + 300 + 3000);
    try #expect(f(0) == 100);
    try #expect(f(-2) == -1);
    const ir = j.ir.!;
    try #expect(ir.index_of("llvm.expect.with.probability") != null); // cold 的那边
    try #expect(ir.index_of("@llvm.expect.i1") != null); // catch 中直接返回的错误分支
    try #expect(ir.index_of("!\"branch_weights\", i32 0, i32 2000, i32 1") != null); // switch：默认分支（else，unlikely）0、likely 2000、不标的 1
    try #expect(ir.index_of("!unpredictable") != null);
}

test "生成：测试构建的入口（测试表、bs_test_main）" {
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit(a);
    j.keep_ir = true;
    j.tests = true;
    _ = try j.compile(a, "tests_entry",
        \\test "plain" {
        \\    #expect(1 + 1 == 2) catch |err| return err;
        \\}
        \\
        \\@tag(.slow, .ci)
        \\test "table" for x in ([_]i32{ 1, 2, 3 }) {
        \\    #expect(x > 0) catch |err| return err;
        \\}
        \\
        \\@tag(.serial)
        \\test "strings" {
        \\    #expect("a" == "a") catch |err| return err;
        \\}
        \\
    );
    const ir = j.ir.!;
    try #expect(ir.index_of("@bs.tests = internal constant [3 x { ptr, ptr, ptr, i32, ptr, i32, ptr, ptr, ptr }]") != null);
    try #expect(ir.index_of("i32 3, ptr null, ptr null, ptr @") != null); // 表测试：3 组，最后是标签
    try #expect(ir.index_of("c\"slow,ci\\00\"") != null and ir.index_of("c\"serial\\00\"") != null); // 标签逗号分开
    try #expect(ir.index_of("call i32 @bs_test_main(ptr @bs.tests, i32 3") != null);
    try #expect(ir.index_of("@bs_expect_str(") != null); // #expect 的两边：字符串
}

// GPU 布局（std430）：Vec3 只占 12 字节、后面的 f32 接上，Vec2 按 8 字节对齐；宿主这边（种子编的）同样的结构体当对照
@layout(.std430)
const HostGpu = struct { a: #Vector(3, f32), b: f32, c: #Vector(2, f32) };

test "生成：GPU 布局（std430 的 Vec3 后面接 f32、常量、读写字段）" {
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit(a);
    const f = #ptr_from_int(*fn (f32) f32, (try j.compile(a, "gpu",
        \\@layout(.std430)
        \\const U = struct { a: #Vector(3, f32), b: f32, c: #Vector(2, f32) };
        \\
        \\const init = U{ .a = .{ 1, 2, 3 }, .b = 4, .c = .{ 5, 6 } };
        \\
        \\pub fn gpu(k: f32) f32 {
        \\    var u = init;
        \\    u.b += k;
        \\    u.a[0] = 10;
        \\    const bytes = #size_of(U);
        \\    return u.a[0] + u.a[2] + u.b + u.c[1] + (bytes as f32) * 100 + (#offset_of(U, "b") as f32) * 10000;
        \\}
        \\
    )) as usize);
    const want = 10 + 3 + 5 + 6 + (#size_of(HostGpu) as f32) * 100 + (#offset_of(HostGpu, "b") as f32) * 10000;
    try #expect(f(1) == want);
}

// 着色器接口变量的类型是整数（或整数的向量）：跨阶段传的要 flat 插值
fn is_int_io(t: *types.Type) bool {
    return switch (t.data) {
        .int => true,
        .vector => |v| v.elem.data == .int,
        else => false,
    };
}

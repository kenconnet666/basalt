//*
目标机器、优化管线、出目标文件（照 C++ 的 compiler/codegen/target.cpp；做法和数字见 docs/daemon.md 第 2.2 节）。
目标按 selfhost/platform.bsl 的 Target（三元组、CPU 的基线）：默认是宿主，`--target=` 交叉编译。
管线经 llvm-c 的 LLVMRunPasses 按文字给：debug 档也跑 O0 的管线（AlwaysInliner、协程的 pass 在里面），最后再去一次没人用的内部函数。
ELF 的启动和退出记录在出目标文件前由 Basalt 降级。插桩、优化备注和覆盖率中 llvm-c 缺少的接口仍经 native。
*//

import std.core.c;
import std.core.mem;
import std.core.fmt;
import std.thread.sync;
import std.io;
import std.io.process;
import std.core.collections.{List};
import .llvm;
import ..platform.{Target};

pub const Error = error{ no_target, passes_failed, emit_failed, out_of_memory };

// 登记 LLVM 的目标（编码、汇编、内联汇编的解析）：做了的几个架构都登记（platform.Arch），进程里只做一次
// （LLVM 登记目标不是线程安全的：test-cases 同时跑几个构建）
var init_lock = sync.Mutex{};
var inited = false;

pub fn init(api: *const llvm.Api) void {
    var g = init_lock.lock();
    if (inited) { g.deinit(); return; };
    inited = true;
    api.initialize_x86_target_info();
    api.initialize_x86_target();
    api.initialize_x86_target_mc();
    api.initialize_x86_asm_printer();
    api.initialize_x86_asm_parser();
    api.initialize_aarch64_target_info();
    api.initialize_aarch64_target();
    api.initialize_aarch64_target_mc();
    api.initialize_aarch64_asm_printer();
    api.initialize_aarch64_asm_parser();
    // riscv64（移植中）：Windows 的 llvm-mingw 的 libLLVM 没带 RISCV，有才初始化（没有时 --target=riscv64-linux 报“没有这个目标”）
    if (api.initialize_riscv_target_info) |f| f();
    if (api.initialize_riscv_target) |f| f();
    if (api.initialize_riscv_target_mc) |f| f();
    if (api.initialize_riscv_asm_printer) |f| f();
    if (api.initialize_riscv_asm_parser) |f| f();
    if (api.initialize_loong_arch_target_info) |f| f(); // loongarch64（移植中）：同上
    if (api.initialize_loong_arch_target) |f| f();
    if (api.initialize_loong_arch_target_mc) |f| f();
    if (api.initialize_loong_arch_asm_printer) |f| f();
    if (api.initialize_loong_arch_asm_parser) |f| f();
    if (api.initialize_power_pc_target_info) |f| f(); // powerpc64le（移植中）：同上
    if (api.initialize_power_pc_target) |f| f();
    if (api.initialize_power_pc_target_mc) |f| f();
    if (api.initialize_power_pc_asm_printer) |f| f();
    if (api.initialize_power_pc_asm_parser) |f| f();
    if (api.initialize_system_z_target_info) |f| f(); // s390x（移植中）：同上
    if (api.initialize_system_z_target) |f| f();
    if (api.initialize_system_z_target_mc) |f| f();
    if (api.initialize_system_z_asm_printer) |f| f();
    if (api.initialize_system_z_asm_parser) |f| f();
    if (api.initialize_mips_target_info) |f| f(); // mips64el（移植中）：同上
    if (api.initialize_mips_target) |f| f();
    if (api.initialize_mips_target_mc) |f| f();
    if (api.initialize_mips_asm_printer) |f| f();
    if (api.initialize_mips_asm_parser) |f| f();
    if (api.initialize_arm_target_info) |f| f(); // armv7（移植中）：同上
    if (api.initialize_arm_target) |f| f();
    if (api.initialize_arm_target_mc) |f| f();
    if (api.initialize_arm_asm_printer) |f| f();
    if (api.initialize_arm_asm_parser) |f| f();
    if (api.initialize_spirv_target_info) |f| f(); // GPU 的 SPIR-V（syntax.md 第 19.2 节）：同上；Windows 上要 CI 编的带全部目标的 libLLVM
    if (api.initialize_spirv_target) |f| f();
    if (api.initialize_spirv_target_mc) |f| f();
    if (api.initialize_spirv_asm_printer) |f| f();
    g.deinit();
}

// 目标机器：按 CPU 档（cpu 是 LLVM 的 target-cpu，空的是目标的默认档）、PIC；release 档按 O2 选指令
pub fn machine(api: *const llvm.Api, t: Target, cpu: [*:0]const u8, release: bool) Error!*llvm.TargetMachine {
    // 先 normalize：x86_64-linux-gnu 的第二段会被当成 vendor（C++ 版第八批踩过）
    const norm = api.normalize_target_triple(t.triple()).?;
    var lt: ?*llvm.Target = null;
    var why: ?[*:0]u8 = null;
    if (api.get_target_from_triple(norm, &lt, &why) != 0) {
        if (why) |w| api.dispose_message(w);
        api.dispose_message(norm);
        return error.no_target;
    }
    const o = api.create_target_machine_options();
    api.target_machine_options_set_cpu(o, cpu);
    api.target_machine_options_set_features(o, t.features()); // riscv64 的 RV64GC、loongarch64 的 LA64（CPU 本身不带全）
    api.target_machine_options_set_abi(o, t.abi());
    api.target_machine_options_set_code_gen_opt_level(o, if (release) .default else .none);
    api.target_machine_options_set_reloc_mode(o, .pic);
    const exit_value: Error!*llvm.TargetMachine = api.create_target_machine_with_options(lt, norm, o);
    api.dispose_target_machine_options(o);
    api.dispose_message(norm);
    return exit_value;
}

// run --hot：优化完留下来的、标了 basalt-hot 的内部函数改成外部可见（补丁按名字链到它们、热重载的线程按名字找）。
// 先按内部链接生成、GlobalDCE 删过再改：只在别的平台的分支里用到的函数（引用着那个平台的符号）先删掉了（同 C++ 版）
pub fn expose_hot(api: *const llvm.Api, m: *llvm.Module) void {
    const key = "basalt-hot";
    var f = api.get_first_function(m);
    while (f) |func| : (f = api.get_next_function(func)) {
        if (api.is_declaration(func) != 0) continue;
        const l = api.get_linkage(func);
        if ((l == .internal or l == .private) and api.get_string_attribute_at_index(func, 0xFFFFFFFF, key.ptr, key.len as u32) != null) api.set_linkage(func, .external); // 0xFFFFFFFF：函数自己的属性
    }
}

// 模块按目标机器定数据布局和三元组（生成之前设：类型的大小、对齐照它算）
pub fn prepare(api: *const llvm.Api, m: *llvm.Module, tm: *llvm.TargetMachine) void {
    const td = api.create_target_data_layout(tm);
    const s = api.copy_string_rep_of_target_data(td).?;
    api.set_data_layout(m, s);
    const norm = api.get_target_machine_triple(tm).?; // 建目标机器时 normalize 过的
    api.set_target(m, norm);
    api.dispose_message(norm);
    api.dispose_message(s);
    api.dispose_target_data(td);
}

// 优化管线：debug 档 O0（AlwaysInliner、协程），release 档 O2（thin_lto 时只跑 ThinLTO 的前一半，内联和后半的优化在链接时跨模块做）；
// 最后再去一次没人用的内部函数和全局变量（只在另一个平台的分支里用的辅助函数引用着那个平台的符号，留着就链接不上）
pub const Passes = struct {
    release: bool,
    thin_lto: bool = false,
    sanitize: u8 = 0, // 1 address、2 thread（同 builtin.sanitize）
    instrument: ?*fn (*llvm.Module) void = null, // 消毒器之前的插桩（basalt fuzz：libFuzzer 要的 SanitizerCoverage，中间层的）
};

// 优化管线；插桩和消毒器（--sanitize=address / thread）同 clang 放在管线的后面（先插桩、再消毒器），只插标了 sanitize_* 的函数；
// 最后再去一次没人用的内部函数和全局变量（同 C++ 版）
pub fn optimize(api: *const llvm.Api, m: *llvm.Module, tm: *llvm.TargetMachine, p: Passes) Error!void {
    const base = if (p.release and p.thin_lto) "thinlto-pre-link<O2>" else if (p.release) "default<O2>" else "default<O0>";
    const san = if (p.sanitize == 1) "asan," else if (p.sanitize == 2) "tsan-module,function(tsan)," else "";
    var buf: [96]u8 = undefined;
    if (p.instrument) |f| {
        run_pipeline(api, m, tm, base) catch |cause| return cause;
        f(m);
        return run_pipeline(api, m, tm, fmt.buf_print(&buf, $"{san}globaldce") catch return error.passes_failed);
    }
    return run_pipeline(api, m, tm, fmt.buf_print(&buf, $"{base},{san}globaldce") catch return error.passes_failed);
}

fn run_pipeline(api: *const llvm.Api, m: *llvm.Module, tm: *llvm.TargetMachine, text: []const u8) Error!void {
    var buf: [128]u8 = undefined;
    const pipeline = fmt.buf_print(&buf, $"{text}\x00") catch return error.passes_failed;
    const o = api.create_pass_builder_options();
    if (api.run_passes(m, pipeline.ptr as [*:0]const u8, tm, o)) |err| {
        const msg = api.get_error_message(err);
        if (msg) |x| api.dispose_error_message(x);
        api.dispose_pass_builder_options(o);
        return error.passes_failed;
    }
    api.dispose_pass_builder_options(o);
}

// “优化完再过一遍 -O2”的自查（llvm.md 第 7 节，同 C++ 版的 o2_again）：在一份拷贝上再跑 O2，还能再省 10% 以上的函数列出来
// （前后的指令数），没有时为空。变小说明生成的 IR 有 O2 一遍收拾不完的写法，要查生成器；BASALT_O2_DUMP=文件夹 时把这些函数
// 两遍以后的 IR 写成 名字.1.ll / 名字.2.ll。从 a 分配
pub fn o2_again(api: *const llvm.Api, a: mem.Allocator, m: *llvm.Module, tm: *llvm.TargetMachine) []u8 {
    const twice = api.clone_module(m);
    const outcome: []u8 = finish: {
        var report: List(u8) = .{};
        run_pipeline(api, twice, tm, "default<O2>,globaldce") catch break :finish report.to_owned_slice(a).!;
        const dump = (process.env_var(a, "BASALT_O2_DUMP") catch null) orelse "";
        var f = api.get_first_function(m);
        while (f) |fv| : (f = api.get_next_function(fv)) {
            if (api.is_declaration(fv) != 0) continue;
            var len: usize = 0;
            const raw = api.get_value_name2(fv, &len) orelse continue;
            const name = raw[0..len];
            // 协程拆出来的函数（ramp 和它的 .resume / .destroy / .cleanup / .noalloc）不算：第一遍的 CoroSplit 以后才看得出能把帧
            // 放进调用方（CoroAnnotationElide），第二遍接着消——LLVM 协程管线本来的先后（clang 一样），不是我们漏了 pass
            if (name.ends_with(".resume") or name.ends_with(".destroy") or name.ends_with(".cleanup") or name.ends_with(".noalloc")) continue;
            const resume_z = c.dupe_z(a, fmt.alloc_print(a, $"{name}.resume").!).!;
            if (api.get_named_function(m, resume_z.ptr) != null) continue;
            const name_z = c.dupe_z(a, name).!;
            const before = instructions(api, fv);
            const g = api.get_named_function(twice, name_z.ptr);
            const after = if (g != null and api.is_declaration(g) == 0) instructions(api, g.?) else 0;
            // 第二遍把它内联进了所有调用处、整个没了：第一遍推出的属性（nofree、writeonly……）让内联的代价变小，LLVM 的内联本来不保证一遍到位；
            // 第一遍以后没人用却还留着的才是漏了（GlobalDCE 跑早了这类），照报
            if (after == 0 and api.get_first_use(fv) != null) continue;
            // 第二遍删了参数（跨函数的常量传播、死参数消除把它特化了）：第一遍后半的内联改了调用点（把传别的值的那处内联掉）以后，
            // 剩下的调用点才都传同一个常量——IPSCCP 排在内联前面，是 LLVM 管线本来的先后（clang 一样），不是生成的写法收拾不完。
            // 内联的代价按目标算：aarch64 上日期解析的 DateParser.digits 就是这样（2026-12-13 macOS 的 CI）
            if (after != 0 and api.count_params(g) != api.count_params(fv)) continue;
            // 第二遍给参数推出了取值范围（range）、按它删了分支：同上，内联以后剩下的调用点才都传那个范围里的值（IPSCCP 在内联前面）。
            // 测试运行器调 io.fs.free_dir 的地方都先判过空，第二遍推出 len ≥ 1、删掉了空切片的那支（2026-12-14 拆包以后）
            if (after != 0 and new_param_range(api, fv, g.?)) continue;
            // 再省超过 10% 才报（自己定的）：O2 本来就不保证再过一遍不变——循环展开以后留下的一串 gep、阶段先后的小便宜；漏了 pass 的会省一大截
            if (after < before and (before - after) as u64 * 10 > before) {
                report.append_slice(a, fmt.alloc_print(a, $"    {name}: {before} -> {after} instructions\n").!).!;
                if (dump.len != 0) {
                    for ([_]?*llvm.Value{ fv, g }, 1..) |which, k| {
                        const text = api.print_value_to_string(which orelse continue) orelse continue;
                        io.write_file(io.blocking(), fmt.alloc_print(a, $"{dump}/{name}.{k}.ll").!, c.span(text)) catch {};
                        api.dispose_message(text);
                    }
                }
            }
        }
        break :finish report.to_owned_slice(a).!;
    };
    api.dispose_module(twice);
    return outcome;
}

// g（第二遍以后的）有参数带 range 属性、第一遍以后的 f 那个参数没有
fn new_param_range(api: *const llvm.Api, f: *llvm.Value, g: *llvm.Value) bool {
    const kind = api.get_enum_attribute_kind_for_name("range".ptr, 5);
    if (kind == 0) return false;
    for (0..api.count_params(f)) |i| {
        const at = (i + 1) as u32; // 属性的下标：0 是返回值、1 起是参数
        if (api.get_enum_attribute_at_index(g, at, kind) != null and api.get_enum_attribute_at_index(f, at, kind) == null) return true;
    }
    return false;
}

fn instructions(api: *const llvm.Api, f: *llvm.Value) u32 {
    var n: u32 = 0;
    var bb = api.get_first_basic_block(f);
    while (bb) |b| : (bb = api.get_next_basic_block(b)) {
        var i = api.get_first_instruction(b);
        while (i) |x| : (i = api.get_next_instruction(x)) n += 1;
    }
    return n;
}

// LLVM C 接口没有 UseInitArray，默认生成的 .ctors / .dtors 在当前 ELF 启动链里不会执行。
// 优化和插桩结束后、直接出目标文件之前，按系统 ABI 发出注册表。保留优先级和关联的 COMDAT，
// 同一插桩函数在多个编译单元里的记录必须一起去重。ThinLTO 的位码留给链接器处理。
pub fn elf_init_arrays(api: *const llvm.Api, m: *llvm.Module) Error!void {
    init_array(api, m, "llvm.global_ctors", ".init_array") catch |cause| return cause;
    init_array(api, m, "llvm.global_dtors", ".fini_array") catch |cause| return cause;
}

fn init_array(api: *const llvm.Api, m: *llvm.Module, name: [*:0]const u8, section: []const u8) Error!void {
    const table = api.get_named_global(m, name) orelse return;
    const entries = api.get_initializer(table) orelse return;
    const count = api.get_num_operands(entries);
    for (0 .. count as usize) |i| {
        const row = api.get_operand(entries, i as u32);
        const priority = api.const_int_get_z_ext_value(api.get_operand(row, 0));
        const func = api.get_operand(row, 1);
        if (api.is_null(func) != 0) continue;
        const record = api.add_global(m, api.type_of(func), "basalt.init");
        api.set_initializer(record, func);
        api.set_linkage(record, .internal);
        var buf: [48]u8 = undefined;
        const label = fmt.buf_print(&buf, $"{section}.{priority}\x00") catch return error.emit_failed;
        api.set_section(record, label.ptr as [*:0]const u8);
        const key = api.get_operand(row, 2);
        if (api.is_null(key) == 0) {
            const kind = api.get_value_kind(key);
            if (kind != .function and kind != .global_variable) return error.emit_failed;
            api.set_comdat(record, api.get_comdat(key));
        }
    }
    api.delete_global(table);
}

// 出目标文件（.o），放进 a 分配的内存
pub fn emit_object(api: *const llvm.Api, a: mem.Allocator, m: *llvm.Module, tm: *llvm.TargetMachine) Error![]u8 {
    var why: ?[*:0]u8 = null;
    var buf: ?*llvm.MemoryBuffer = null;
    if (api.target_machine_emit_to_memory_buffer(tm, m, .object, &why, &buf) != 0) {
        if (why) |w| api.dispose_message(w);
        return error.emit_failed;
    }
    return take_buffer(api, a, buf);
}

// LLVM 的内存缓冲拷一份出来、放掉它（null 是出错）；ThinLTO 的 bitcode（中间层的 Ext.thin_bitcode）也经这里
pub fn take_buffer(api: *const llvm.Api, a: mem.Allocator, buf: ?*llvm.MemoryBuffer) Error![]u8 {
    if (buf == null) return error.emit_failed;
    const outcome: Error![]u8 = finish: {
        const n = api.get_buffer_size(buf);
        const p = api.get_buffer_start(buf).? as [*]const u8;
        break :finish mem.dupe(a, u8, p[0..n]) catch break :finish error.out_of_memory;
    };
    api.dispose_memory_buffer(buf);
    return outcome;
}

import std.core.testing;
import .emit;
import ..platform;

import std.diag.sym.elf;

@tag(.serial)
test "目标：Linux 插桩初始化和清理按优先级进入 ELF 数组，保留去重分组" {
    const a = testing.allocator();
    var l = emit.Llvm.open(a) catch |cause| return cause;
    const api = &l.api;
    init(api);
    const t = Target{ .arch = .x86_64, .os = .linux };
    const tm = machine(api, t, t.cpu(), false) catch |cause| { l.deinit(); return cause; };
    const ctx = api.context_create();
    const m = api.module_create_with_name_in_context("arrays", ctx);
    prepare(api, m, tm);
    // ASan 有全局对象要注销时才生成清理函数。
    const word = api.int32_type_in_context(ctx);
    const g = api.add_global(m, word, "data");
    api.set_initializer(g, api.const_null(word));
    const f = api.add_function(m, "probe", api.function_type(api.void_type_in_context(ctx), null, 0, 0));
    const builder = api.create_builder_in_context(ctx);
    api.position_builder_at_end(builder, api.append_basic_block_in_context(ctx, f, "entry"));
    _ = api.build_ret_void(builder);
    optimize(api, m, tm, .{ .release = false, .sanitize = 1, .instrument = l.ext.fuzzer_coverage }) catch |cause| { api.dispose_builder(builder); api.dispose_module(m); api.context_dispose(ctx); api.dispose_target_machine(tm); l.deinit(); return cause; };
    elf_init_arrays(api, m) catch |cause| { api.dispose_builder(builder); api.dispose_module(m); api.context_dispose(ctx); api.dispose_target_machine(tm); l.deinit(); return cause; };
    const ir = api.print_module_to_string(m).?;
    #expect(c.span(ir).index_of("section \".init_array.2\", comdat") != null) catch |cause| { api.dispose_message(ir); api.dispose_builder(builder); api.dispose_module(m); api.context_dispose(ctx); api.dispose_target_machine(tm); l.deinit(); return cause; };
    const obj = emit_object(api, a, m, tm) catch |cause| { api.dispose_message(ir); api.dispose_builder(builder); api.dispose_module(m); api.context_dispose(ctx); api.dispose_target_machine(tm); l.deinit(); return cause; };
    const failed_with: ?anyerror = finish: {
        const img = elf.parse(obj) catch |cause| break :finish cause;
        #expect((img.section(".init_array.1") catch |cause| break :finish cause).len == 8) catch |cause| break :finish cause;
        #expect((img.section(".init_array.2") catch |cause| break :finish cause).len == 8) catch |cause| break :finish cause;
        #expect((img.section(".fini_array.1") catch |cause| break :finish cause).len == 8) catch |cause| break :finish cause;
        #expect((img.section(".ctors.65533") catch |cause| break :finish cause).len == 0) catch |cause| break :finish cause;
        break :finish null;
    };
    mem.free(a, obj);
    api.dispose_message(ir);
    api.dispose_builder(builder);
    api.dispose_module(m);
    api.context_dispose(ctx);
    api.dispose_target_machine(tm);
    l.deinit();
    if (failed_with) |failure| return failure;
}

@tag(.serial) // LLVM 登记目标不是线程安全的（同 emit.bsl 的 TestJit）
test "目标：宿主的目标机器、O2 的管线、出目标文件" {
    const a = testing.allocator();
    var l = emit.Llvm.open(a) catch |cause| return cause;
    const api = &l.api;
    init(api);
    const tm = machine(api, platform.host, platform.host.cpu(), true) catch |cause| { l.deinit(); return cause; };
    const ctx = api.context_create();
    const m = api.module_create_with_name_in_context("obj", ctx);
    prepare(api, m, tm);
    // fn keep(x: i64) i64：经一个栈槽（O2 的 mem2reg 把它消掉）
    const i64_t = api.int64_type_in_context(ctx);
    var ps = [_]?*llvm.Type{i64_t};
    const f = api.add_function(m, "keep", api.function_type(i64_t, &ps, 1, 0));
    const b = api.create_builder_in_context(ctx);
    api.position_builder_at_end(b, api.append_basic_block_in_context(ctx, f, "entry"));
    const slot = api.build_alloca(b, i64_t, "x");
    _ = api.build_store(b, api.get_param(f, 0), slot);
    _ = api.build_ret(b, api.build_load2(b, i64_t, slot, ""));
    optimize(api, m, tm, .{ .release = true }) catch |cause| { api.dispose_builder(b); api.dispose_module(m); api.context_dispose(ctx); api.dispose_target_machine(tm); l.deinit(); return cause; };
    const ir = api.print_module_to_string(m).?;
    #expect(c.span(ir).index_of("alloca") == null) catch |cause| { api.dispose_message(ir); api.dispose_builder(b); api.dispose_module(m); api.context_dispose(ctx); api.dispose_target_machine(tm); l.deinit(); return cause; }; // 栈槽消掉了
    const obj = emit_object(api, a, m, tm) catch |cause| { api.dispose_message(ir); api.dispose_builder(b); api.dispose_module(m); api.context_dispose(ctx); api.dispose_target_machine(tm); l.deinit(); return cause; };
    const failed_with: ?anyerror = finish: {
        const arm = platform.host.arch == .aarch64;
        switch (platform.host.os) {
            .windows => #expect(obj.len > 4 and obj[0] == 0x64 and obj[1] == (if (arm) 0xaa else 0x86)) catch |cause| break :finish cause, // COFF 的 Machine：ARM64 0xaa64、AMD64 0x8664
            .macos => #expect(obj.len > 8 and obj[0..4] == "\xcf\xfa\xed\xfe" and obj[4] == (if (arm) 0x0c else 0x07)) catch |cause| break :finish cause, // 64 位 Mach-O；cputype：ARM64 12、X86_64 7
            else => {
                const e_machine: u16 = switch (platform.host.arch) {
                    .x86_64 => 62, // EM_X86_64
                    .aarch64 => 183, // EM_AARCH64
                    .riscv64 => 243, // EM_RISCV
                    .loongarch64 => 258, // EM_LOONGARCH：两个字节（小端）
                    .powerpc64le => 21, // EM_PPC64
                    .s390x => 22, // EM_S390
                    .mips64el => 8, // EM_MIPS
                    .i686 => 3, // EM_386
                    .armv7 => 40, // EM_ARM
                    .spirv, .thumbv6m, .thumbv7m, .thumbv7em, .thumbv8m => 0, // 编译器不跑在 GPU、Cortex-M 上
                };
                const big = obj.len > 6 and obj[5] == 2; // EI_DATA：2 是大端
                const at = obj[18..20].ptr;
                const got = if (big) mem.read(u16, at, .big) else mem.read(u16, at, .little);
                #expect(obj.len > 20 and obj[0..4] == "\x7fELF" and got == e_machine) catch |cause| break :finish cause;
            },
        }
        break :finish null;
    };
    mem.free(a, obj);
    api.dispose_message(ir);
    api.dispose_builder(b);
    api.dispose_module(m);
    api.context_dispose(ctx);
    api.dispose_target_machine(tm);
    l.deinit();
    if (failed_with) |failure| return failure;
}

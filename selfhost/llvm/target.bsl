//*
目标机器、优化管线、出目标文件（做法和数字见 docs/daemon.md 第 2.2 节）。
目标按 selfhost/platform/target.bsl 的 Target（三元组、CPU 的基线）：默认是宿主，`--target=` 交叉编译。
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
import basalt.platform.toolchain;
import .llvm;
import basalt.platform.target.{Target};

// 登记 LLVM 的目标（编码、汇编、内联汇编的解析）：做了的几个架构都登记（platform.Arch），进程里只做一次
// （LLVM 登记目标不是线程安全的：test-cases 同时跑几个构建）
var init_lock = sync.Mutex{};
var inited = false;

pub fn init(api: *const llvm.Api) void {
    var g = init_lock.lock();
    defer g.deinit();
    if (inited) return;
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
    if (api.initialize_web_assembly_target_info) |f| f(); // WebAssembly（wasm32-wasi、wasm64）：同上
    if (api.initialize_web_assembly_target) |f| f();
    if (api.initialize_web_assembly_target_mc) |f| f();
    if (api.initialize_web_assembly_asm_printer) |f| f();
    if (api.initialize_web_assembly_asm_parser) |f| f();
    if (api.initialize_amdgpu_target_info) |f| f(); // AMD 的 GPU（amdgcn-amd-amdhsa）：同上
    if (api.initialize_amdgpu_target) |f| f();
    if (api.initialize_amdgpu_target_mc) |f| f();
    if (api.initialize_amdgpu_asm_printer) |f| f();
    if (api.initialize_amdgpu_asm_parser) |f| f();
    // SPIR-V 的后端里“把选择式认成 FaceForward”的那条合并规则（LLVM 23 的 SPIRVCombinerHelper::matchSelectToFaceForward）有两处错：
    // 把别处还在用的指令一起删了（出来的模块里有没定义的 id，spirv-val 报 has not been defined，显卡驱动当场崩）；
    // 选中的那边是取负的那个时符号反了。if (x < 0) -y else y（x 是个乘积）这种平常的写法就碰上，所以关掉它。
    // 发布版的 LLVM 里规则只认序号：1 是 SPIRVCombine.td 里的第二条；换 LLVM 的版本时由 tests/spirv/flow.bsl 守着
    if (api.initialize_spirv_target != null) {
        const args = [_]?[*:0]const u8{ "basalt", "--spirvprelegalizercombiner-disable-rule=1" };
        api.parse_command_line_options(2, &args[0], null);
    }
}

// 目标机器：按 CPU 档（cpu 是 LLVM 的 target-cpu，空的是目标的默认档）、PIC；release 档按 O2 选指令
pub fn machine(api: *const llvm.Api, t: Target, cpu: [*:0]const u8, release: bool) !*llvm.TargetMachine {
    // 先 normalize：x86_64-linux-gnu 的第二段会被当成 vendor（第八批踩过）
    const norm = api.normalize_target_triple(t.triple()).!;
    defer api.dispose_message(norm);
    var lt: ?*llvm.Target = null;
    var why: ?[*:0]u8 = null;
    if (api.get_target_from_triple(norm, &lt, &why) != 0) {
        if (why) |w| api.dispose_message(w);
        return error.no_target;
    }
    const o = api.create_target_machine_options();
    defer api.dispose_target_machine_options(o);
    api.target_machine_options_set_cpu(o, cpu);
    api.target_machine_options_set_features(o, t.features()); // riscv64 的 RV64GC、loongarch64 的 LA64（CPU 本身不带全）
    api.target_machine_options_set_abi(o, t.abi());
    // wasm 的 debug 档按 O1 选指令：O0 的快速选指令（FastISel）在带 SIMD 的函数里出不合法的 wasm（std.core.text.str.index_of：
    // wasmtime 报 expected i32, found v128；同一份 IR 按 release 选就对）
    const debug_level: llvm.CodeGenOptLevel = if (t.is_wasm()) .less else .none;
    api.target_machine_options_set_code_gen_opt_level(o, if (release) .default else debug_level);
    api.target_machine_options_set_reloc_mode(o, .pic);
    return api.create_target_machine_with_options(lt, norm, o);
}

// run --hot：优化完留下来的、标了 basalt-hot 的内部函数改成外部可见（补丁按名字链到它们、热重载的线程按名字找）。
// 先按内部链接生成、GlobalDCE 删过再改：只在别的平台的分支里用到的函数（引用着那个平台的符号）先删掉了
pub fn expose_hot(api: *const llvm.Api, m: *llvm.Module) void {
    const key = "basalt-hot";
    var f = api.get_first_function(m);
    while (f) |func| : (f = api.get_next_function(func)) {
        if (api.is_declaration(func) != 0) continue;
        const l = api.get_linkage(func);
        if ((l == .internal or l == .private)
                and api.get_string_attribute_at_index(func, 0xFFFFFFFF, key.ptr, key.len as u32) != null)
            api.set_linkage(func, .external); // 0xFFFFFFFF：函数自己的属性
    }
}

// 模块按目标机器定数据布局和三元组（生成之前设：类型的大小、对齐照它算）
pub fn prepare(api: *const llvm.Api, m: *llvm.Module, tm: *llvm.TargetMachine) void {
    const td = api.create_target_data_layout(tm);
    const s = api.copy_string_rep_of_target_data(td).!;
    api.set_data_layout(m, s);
    const norm = api.get_target_machine_triple(tm).!; // 建目标机器时 normalize 过的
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
// 最后再去一次没人用的内部函数和全局变量
pub fn optimize(api: *const llvm.Api, m: *llvm.Module, tm: *llvm.TargetMachine, p: Passes) !void {
    const base = if (p.release and p.thin_lto) "thinlto-pre-link<O2>"
        else if (p.release) "default<O2>"
        else "default<O0>";
    const san = if (p.sanitize == 1) "asan," else if (p.sanitize == 2) "tsan-module,function(tsan)," else "";
    var buf: [96]u8 = undefined;
    if (p.instrument) |f| {
        try run_pipeline(api, m, tm, base, p.release);
        f(m);
        return run_pipeline(api, m, tm, fmt.buf_print(&buf, $"{san}globaldce") catch return error.passes_failed, false);
    }
    return run_pipeline(
        api, m, tm, fmt.buf_print(&buf, $"{base},{san}globaldce") catch return error.passes_failed, p.release
    );
}

// SPIR-V 要结构化的控制流（分支、循环都有明说的汇合点）。LLVM 的 SPIR-V 后端自己会整理，但优化完的形状它有整理错的
//（内联进几层 if 里的提前 return：spirv-val 报 exits the selection … but not via a structured exit；显卡驱动不一定挑出来），
// 所以先用 LLVM 通用的那几遍（AMD 的后端也这么用）把控制流整理成只有“单进单出”的块，它再转就只是照抄
pub fn structure(api: *const llvm.Api, m: *llvm.Module, tm: *llvm.TargetMachine) !void {
    widen_switches(api, m);
    // dce：widen_switches 换下来的 trunc 没人用了，收掉（不然窄的整数类型还在模块里）
    return run_pipeline(
        api, m, tm, "function(dce,lower-switch,fix-irreducible,unify-loop-exits,structurizecfg)", false
    );
}

// 优化器把 switch 的条件缩成窄的整数（InstCombine：switch (x & 255) 变成 switch (trunc x to i8)；8、16 位它一律当“合适的宽度”，
// 不看目标），接着 lower-switch 出的就是 i8 的比较，着色器的模块于是声明 Int8 的能力——Vulkan 要设备开 shaderInt8 才收。
// 条件是“从 32 位截出来的”放回 32 位：switch (x & 掩码)，各个 case 的值跟着变宽
fn widen_switches(api: *const llvm.Api, m: *llvm.Module) void {
    const ctx = api.get_module_context(m);
    const wide = api.int32_type_in_context(ctx);
    const b = api.create_builder_in_context(ctx);
    defer api.dispose_builder(b);
    var f = api.get_first_function(m);
    while (f != null) {
        var block = api.get_first_basic_block(f);
        while (block != null) {
            widen_switch(api, b, wide, api.get_basic_block_terminator(block));
            block = api.get_next_basic_block(block);
        }
        f = api.get_next_function(f);
    }
}

// 第 0 个去处是默认的，第 1 个起各有一个 case 的值（LLVM 23 里值不在操作数里，经 LLVMGet / SetSwitchCaseValue 读写）
fn widen_switch(api: *const llvm.Api, b: *llvm.Builder, wide: *llvm.Type, end: ?*llvm.Value) void {
    const sw = end ?? return;
    if (api.get_instruction_opcode(sw) != .switch_) return;
    const cond = api.get_operand(sw, 0);
    const width = api.get_int_type_width(api.type_of(cond));
    if (width >= 32 or api.get_instruction_opcode(cond) != .trunc) return;
    const from = api.get_operand(cond, 0);
    if (api.get_int_type_width(api.type_of(from)) != 32) return;
    api.position_builder_before(b, sw);
    const mask = api.const_int(wide, ((1 as u64) << (width as u64)) - 1, 0);
    api.set_operand(sw, 0, api.build_and(b, from, mask, ""));
    const count = api.get_num_successors(sw);
    var i: u32 = 1;
    while (i < count) {
        const value = api.const_int_get_z_ext_value(api.get_switch_case_value(sw, i));
        api.set_switch_case_value(sw, i, api.const_int(wide, value, 0));
        i += 1;
    }
}

// merge：release 档合并机器码一样的函数（LLVM 的 MergeFunctions；泛型实例里只看元素大小的那些，自举的编译器里量过占 1～2%）。
// 被合掉的留一个跳过去的入口、符号照旧；调用栈停在合并后的函数体里时显示留下的那个实例的名字（只在 release 档，debug 档不合）
fn run_pipeline(api: *const llvm.Api, m: *llvm.Module, tm: *llvm.TargetMachine, text: []const u8, merge: bool) !void {
    var buf: [128]u8 = undefined;
    const pipeline = fmt.buf_print(&buf, $"{text}\x00") catch return error.passes_failed;
    const o = api.create_pass_builder_options();
    if (merge) api.pass_builder_options_set_merge_functions(o, 1);
    if (api.run_passes(m, pipeline.ptr as [*:0]const u8, tm, o)) |err| {
        const msg = api.get_error_message(err);
        if (msg != null) api.dispose_error_message(msg);
        api.dispose_pass_builder_options(o);
        return error.passes_failed;
    }
    api.dispose_pass_builder_options(o);
}

// “优化完再过一遍 -O2”的自查（llvm.md 第 7 节）：在一份拷贝上再跑 O2，还能再省 10% 以上的函数列出来
// （前后的指令数），没有时为空。变小说明生成的 IR 有 O2 一遍收拾不完的写法，要查生成器；BASALT_O2_DUMP=文件夹 时把这些函数
// 两遍以后的 IR 写成 名字.1.ll / 名字.2.ll。从 a 分配
pub fn o2_again(api: *const llvm.Api, a: mem.Allocator, m: *llvm.Module, tm: *llvm.TargetMachine) []u8 {
    const twice = api.clone_module(m);
    defer api.dispose_module(twice);
    var report = List(u8).init(a);
    run_pipeline(api, twice, tm, "default<O2>,globaldce", false) catch return report.to_owned_slice();
    const dump = (process.env_var(a, "BASALT_O2_DUMP") catch null) ?? "";
    var f = api.get_first_function(m);
    while (f) |fv| : (f = api.get_next_function(fv)) {
        if (api.is_declaration(fv) != 0) continue;
        var len: usize = 0;
        const raw = api.get_value_name2(fv, &len) ?? continue;
        const name = raw[0..len];
        const name_z = c.dupe_z(a, name);
        const before = instructions(api, fv);
        const g = api.get_named_function(twice, name_z.ptr);
        const after = if (g != null and api.is_declaration(g) == 0) instructions(api, g) else 0;
        // 第二遍把它内联进了所有调用处、整个没了：第一遍推出的属性（nofree、writeonly……）让内联的代价变小，LLVM 的内联本来不保证一遍到位；
        // 第一遍以后没人用却还留着的才是漏了（GlobalDCE 跑早了这类），照报
        if (after == 0 and api.get_first_use(fv) != null) continue;
        // 第二遍删了参数（跨函数的常量传播、死参数消除把它特化了）：第一遍后半的内联改了调用点（把传别的值的那处内联掉）以后，
        // 剩下的调用点才都传同一个常量——IPSCCP 排在内联前面，是 LLVM 管线本来的先后（clang 一样），不是生成的写法收拾不完。
        // 内联的代价按目标算：aarch64 上日期解析的 DateParser.digits 就是这样（2026-12-13 macOS 的 CI）
        if (after != 0 and api.count_params(g) != api.count_params(fv)) continue;
        // 第二遍给参数推出了取值范围（range）、按它删了分支：同上，内联以后剩下的调用点才都传那个范围里的值（IPSCCP 在内联前面）。
        // 测试运行器调 io.fs.free_dir 的地方都先判过空，第二遍推出 len ≥ 1、删掉了空切片的那支（2026-12-14 拆包以后）
        if (after != 0 and new_param_range(api, fv, g.!)) continue;
        // 再省超过 10% 才报（自己定的）：O2 本来就不保证再过一遍不变——循环展开以后留下的一串 gep、阶段先后的小便宜；漏了 pass 的会省一大截
        if (after < before and (before - after) as u64 * 10 > before) {
            report.append_slice(fmt.alloc_print(a, $"    {name}: {before} -> {after} instructions\n"));
            if (dump.len != 0) {
                for which, k in ([_]?*llvm.Value{ fv, g }), [1..) {
                    const text = api.print_value_to_string(which ?? continue) ?? continue;
                    io.write_file(io.blocking(), fmt.alloc_print(a, $"{dump}/{name}.{k}.ll"), c.span(text)) catch {};
                    api.dispose_message(text);
                }
            }
        }
    }
    return report.to_owned_slice();
}

// g（第二遍以后的）有参数带 range 属性、第一遍以后的 f 那个参数没有
fn new_param_range(api: *const llvm.Api, f: *llvm.Value, g: *llvm.Value) bool {
    const kind = api.get_enum_attribute_kind_for_name("range".ptr, 5);
    if (kind == 0) return false;
    for i in [0..api.count_params(f)) {
        const at = (i + 1) as u32; // 属性的下标：0 是返回值、1 起是参数
        if (api.get_enum_attribute_at_index(g, at, kind) != null
                and api.get_enum_attribute_at_index(f, at, kind) == null)
            return true;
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
pub fn elf_init_arrays(api: *const llvm.Api, m: *llvm.Module) !void {
    try init_array(api, m, "llvm.global_ctors", ".init_array");
    try init_array(api, m, "llvm.global_dtors", ".fini_array");
}

fn init_array(api: *const llvm.Api, m: *llvm.Module, name: [*:0]const u8, section: []const u8) !void {
    const table = api.get_named_global(m, name) ?? return;
    const entries = api.get_initializer(table) ?? return;
    const count = api.get_num_operands(entries);
    for i in [0 .. count as usize) {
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
pub fn emit_object(api: *const llvm.Api, a: mem.Allocator, m: *llvm.Module, tm: *llvm.TargetMachine) ![]u8 {
    var why: ?[*:0]u8 = null;
    var buf: ?*llvm.MemoryBuffer = null;
    if (api.target_machine_emit_to_memory_buffer(tm, m, .object, &why, &buf) != 0) {
        if (why) |w| api.dispose_message(w);
        return error.emit_failed;
    }
    return take_buffer(api, a, buf);
}

// LLVM 的内存缓冲拷一份出来、放掉它（null 是出错）；ThinLTO 的 bitcode（中间层的 Ext.thin_bitcode）也经这里
pub fn take_buffer(api: *const llvm.Api, a: mem.Allocator, buf: ?*llvm.MemoryBuffer) ![]u8 {
    if (buf == null) return error.emit_failed;
    const n = api.get_buffer_size(buf);
    const p = api.get_buffer_start(buf).! as [*]const u8;
    const outcome: ![]u8 = mem.dupe(a, u8, p[0..n]);
    api.dispose_memory_buffer(buf);
    return outcome;
}

import std.core.testing;
import .emit;
import basalt.platform.target as platform;

import std.diag.sym.elf;

test "目标：Linux 插桩初始化和清理按优先级进入 ELF 数组，保留去重分组" {
    const a = testing.allocator();
    var l = try emit.Llvm.open(a);
    defer l.deinit();
    const api = &l.api;
    init(api);
    const t = Target{ .arch = .x86_64, .os = .linux };
    const tm = try machine(api, t, t.cpu(), false);
    defer api.dispose_target_machine(tm);
    const ctx = api.context_create();
    defer api.context_dispose(ctx);
    const m = api.module_create_with_name_in_context("arrays", ctx);
    defer api.dispose_module(m);
    prepare(api, m, tm);
    // ASan 有全局对象要注销时才生成清理函数。
    const word = api.int32_type_in_context(ctx);
    const g = api.add_global(m, word, "data");
    api.set_initializer(g, api.const_null(word));
    const f = api.add_function(m, "probe", api.function_type(api.void_type_in_context(ctx), null, 0, 0));
    const builder = api.create_builder_in_context(ctx);
    defer api.dispose_builder(builder);
    api.position_builder_at_end(builder, api.append_basic_block_in_context(ctx, f, "entry"));
    _ = api.build_ret_void(builder);
    try optimize(api, m, tm, .{ .release = false, .sanitize = 1, .instrument = l.ext.fuzzer_coverage });
    try elf_init_arrays(api, m);
    const ir = api.print_module_to_string(m).!;
    defer api.dispose_message(ir);
    try #expect(c.span(ir).index_of("section \".init_array.2\", comdat") != null);
    const obj = try emit_object(api, a, m, tm);
    defer mem.free(a, obj);
    const img = try elf.parse(obj);
    try #expect((try img.section(".init_array.1")).len == 8);
    try #expect((try img.section(".init_array.2")).len == 8);
    try #expect((try img.section(".fini_array.1")).len == 8);
    try #expect((try img.section(".ctors.65533")).len == 0);
}

test "目标：宿主的目标机器、O2 的管线、出目标文件" {
    const a = testing.allocator();
    var l = try emit.Llvm.open(a);
    defer l.deinit();
    const api = &l.api;
    init(api);
    const tm = try machine(api, platform.host, platform.host.cpu(), true);
    defer api.dispose_target_machine(tm);
    const ctx = api.context_create();
    defer api.context_dispose(ctx);
    const m = api.module_create_with_name_in_context("obj", ctx);
    defer api.dispose_module(m);
    prepare(api, m, tm);
    // fn keep(x: i64) i64：经一个栈槽（O2 的 mem2reg 把它消掉）
    const i64_t = api.int64_type_in_context(ctx);
    var ps = [_]?*llvm.Type{i64_t};
    const f = api.add_function(m, "keep", api.function_type(i64_t, &ps, 1, 0));
    const b = api.create_builder_in_context(ctx);
    defer api.dispose_builder(b);
    api.position_builder_at_end(b, api.append_basic_block_in_context(ctx, f, "entry"));
    const slot = api.build_alloca(b, i64_t, "x");
    _ = api.build_store(b, api.get_param(f, 0), slot);
    _ = api.build_ret(b, api.build_load2(b, i64_t, slot, ""));
    try optimize(api, m, tm, .{ .release = true });
    const ir = api.print_module_to_string(m).!;
    defer api.dispose_message(ir);
    try #expect(c.span(ir).index_of("alloca") == null); // 栈槽消掉了
    const obj = try emit_object(api, a, m, tm);
    defer mem.free(a, obj);
    const arm = platform.host.arch == .aarch64;
    switch (platform.host.os) {
        .windows => try #expect(obj.len > 4 and obj[0] == 0x64 and obj[1] == (if (arm) 0xaa else 0x86)), // COFF 的 Machine：ARM64 0xaa64、AMD64 0x8664
        .macos => try #expect(obj.len > 8 and obj[0..4] == "\xcf\xfa\xed\xfe" and obj[4] == (if (arm) 0x0c else 0x07)), // 64 位 Mach-O；cputype：ARM64 12、X86_64 7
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
                .wasm32, .wasm64, .spirv, .amdgcn, .thumbv6m, .thumbv7m, .thumbv7em, .thumbv8m => 0, // 编译器不跑在 wasm、GPU、Cortex-M 上
            };
            const big = obj.len > 6 and obj[5] == 2; // EI_DATA：2 是大端
            const at = obj[18..20].ptr;
            const got = if (big) mem.read(u16, at, .big) else mem.read(u16, at, .little);
            try #expect(obj.len > 20 and obj[0..4] == "\x7fELF" and got == e_machine);
        },
    }
}

test "工具链的 LLVM 主版本号和 llvm-c 的绑定一致（toolchain.llvm_major）" {
    try #expect(toolchain.llvm_major == llvm.version_major);
}

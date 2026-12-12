//*
目标机器、优化管线、出目标文件（照 C++ 的 compiler/codegen/target.cpp；做法和数字见 docs/daemon.md 第 2.2 节）。
目标是 x86-64-v3（Broadwell 的 AVX2，AGENTS.md），Windows 是 x86_64-w64-windows-gnu、Linux 是 x86_64-linux-gnu。
管线经 llvm-c 的 LLVMRunPasses 按文字给：debug 档也跑 O0 的管线（AlwaysInliner、协程的 pass 在里面），最后再去一次没人用的内部函数。
llvm-c 没有的（TargetOptions 的 FunctionSections / DataSections / UseInitArray、优化备注的位置、消毒器、覆盖率的降级）归 C++ 的薄层，
做到链接、驱动那一步再补（docs/plan.md 的自举一行）。
*//

import builtin;
import std.core.c;
import std.core.mem;
import std.core.fmt;
import std.core.sync;
import .llvm;

pub const triple: [*:0]const u8 = if (builtin.os == .windows) "x86_64-w64-windows-gnu" else "x86_64-linux-gnu";
pub const cpu: [*:0]const u8 = "x86-64-v3";

pub const Error = error{ no_target, passes_failed, emit_failed, out_of_memory };

// LLVM 的 X86 目标（编码、汇编、内联汇编的解析）；可以重复调（LLVM 那边只登记一次）
// 登记 x86 的目标：进程里只做一次（LLVM 登记目标不是线程安全的：test-cases 同时跑几个构建）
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
}

// 目标机器：x86-64-v3、PIC；release 档按 O2 选指令
pub fn machine(api: *const llvm.Api, release: bool) Error!*llvm.TargetMachine {
    // 先 normalize：x86_64-linux-gnu 的第二段会被当成 vendor（C++ 版第八批踩过）
    const norm = api.normalize_target_triple(triple).?;
    defer api.dispose_message(norm);
    var t: ?*llvm.Target = null;
    var why: ?[*:0]u8 = null;
    if (api.get_target_from_triple(norm, &t, &why) != 0) {
        if (why) |w| api.dispose_message(w);
        return error.no_target;
    }
    const o = api.create_target_machine_options();
    defer api.dispose_target_machine_options(o);
    api.target_machine_options_set_cpu(o, cpu);
    api.target_machine_options_set_code_gen_opt_level(o, if (release) .default else .none);
    api.target_machine_options_set_reloc_mode(o, .pic);
    return api.create_target_machine_with_options(t, norm, o);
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
    defer api.dispose_target_data(td);
    const s = api.copy_string_rep_of_target_data(td).?;
    defer api.dispose_message(s);
    api.set_data_layout(m, s);
    const norm = api.normalize_target_triple(triple).?;
    defer api.dispose_message(norm);
    api.set_target(m, norm);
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
        try run_pipeline(api, m, tm, base);
        f(m);
        return run_pipeline(api, m, tm, fmt.buf_print(&buf, $"{san}globaldce") catch return error.passes_failed);
    }
    return run_pipeline(api, m, tm, fmt.buf_print(&buf, $"{base},{san}globaldce") catch return error.passes_failed);
}

fn run_pipeline(api: *const llvm.Api, m: *llvm.Module, tm: *llvm.TargetMachine, text: []const u8) Error!void {
    var buf: [128]u8 = undefined;
    const pipeline = fmt.buf_print(&buf, $"{text}\x00") catch return error.passes_failed;
    const o = api.create_pass_builder_options();
    defer api.dispose_pass_builder_options(o);
    if (api.run_passes(m, pipeline.ptr as [*:0]const u8, tm, o)) |err| {
        const msg = api.get_error_message(err);
        if (msg) |x| api.dispose_error_message(x);
        return error.passes_failed;
    }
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
    defer api.dispose_memory_buffer(buf);
    const n = api.get_buffer_size(buf);
    const p = api.get_buffer_start(buf).? as [*]const u8;
    return mem.dupe(a, u8, p[0..n]) catch return error.out_of_memory;
}

import std.core.testing;
import .emit;

@serial // LLVM 登记目标不是线程安全的（同 emit.bsl 的 TestJit）
test "目标：x86-64-v3 的目标机器、O2 的管线、出目标文件" {
    const a = testing.allocator();
    var l = try emit.Llvm.open(a);
    defer l.deinit();
    const api = &l.api;
    init(api);
    const tm = try machine(api, true);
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
    const ir = api.print_module_to_string(m).?;
    defer api.dispose_message(ir);
    try #expect(c.span(ir).index_of("alloca") == null); // 栈槽消掉了
    const obj = try emit_object(api, a, m, tm);
    defer mem.free(a, obj);
    if (builtin.os == .windows) {
        try #expect(obj.len > 4 and obj[0] == 0x64 and obj[1] == 0x86); // COFF 的 IMAGE_FILE_MACHINE_AMD64
    } else {
        try #expect(obj.len > 20 and obj[0..4] == "\x7fELF" and obj[18] == 62); // ELF 的 e_machine：EM_X86_64
    }
}

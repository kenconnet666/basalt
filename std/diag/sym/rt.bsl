// 给 C 运行时（runtime/basalt_rt.c）调的符号化入口：panic 的调用栈、崩溃报告、分配器泄漏的位置。
// 编译器在能符号化的目标上（Windows 的 PE + PDB、Linux / 安卓的 ELF + DWARF）总把这个模块读进来；
// 运行时那边把它当可选的（弱引用）：没有它、或者查不到，退回运行时自带的 DbgHelp / libbacktrace。
// 调用方自己加锁（运行时的 bs_sym_lock）：这里的全局状态不是线程安全的。

import std.core.mem;
import std.core.collections.{List};
import .frame.{Frame};
import .symbolizer.{Symbolizer};

var global: ?Symbolizer = null;

// 往 C 的缓冲区里拷一个字符串（以 0 结束，放不下的截断）
fn put(dst: [*]u8, cap: usize, s: []const u8) void {
    if (cap == 0) return;
    const n = #min(s.len, cap - 1);
    for (0..n) |i| dst[i] = s[i];
    dst[n] = 0;
}

// 返回地址 pc 对应几层帧（内联的函数每层一帧，最里面的是 0）；idx 那一层的函数、文件、行拷进缓冲区。查不到是 0
export fn bs_sym_lookup(pc: usize, idx: u32, func: [*]u8, func_cap: usize, file: [*]u8, file_cap: usize, line: *i32) u32 {
    if (global == null) global = Symbolizer.init(mem.c_allocator());
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var frames: List(Frame) = .{};
    defer frames.deinit(a);
    if (!global.?.lookup(a, pc, &frames) or frames.items.len == 0) return 0;
    const n = frames.items.len as u32;
    const f = frames.items[#min(idx, n - 1)];
    put(func, func_cap, f.func);
    put(file, file_cap, f.file);
    line.* = f.line as i32;
    return n;
}

// Windows x64：从 CONTEXT 展开调用栈（pcs 里放每一帧的指令地址，返回帧数，0 是不能展开）；别的目标上返回 0，运行时用自己的
export fn bs_sym_unwind(ctx: [*]const u8, pcs: [*]usize, max: u32) u32 {
    return os_unwind(ctx, pcs, max);
}

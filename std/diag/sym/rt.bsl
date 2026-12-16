// 给 C 运行时（runtime/basalt_rt.c）调的符号化入口：panic 的调用栈、崩溃报告、分配器泄漏的位置。
// 编译器在能符号化的目标上（Windows 的 PE + PDB、Linux / 安卓的 ELF + DWARF）总把这个模块读进来；
// 运行时用 BS_SYM_BSL 选择自研查询；没有它或查不到时退回 DbgHelp / libbacktrace。
// 调用方自己加锁（运行时的 bs_sym_lock）：这里的全局状态不是线程安全的。

import std.core.mem;
import std.core.collections.{List};
import .frame.{Frame};
import std.diag.runtime.frames.{FrameInfo};
import .symbolizer.{Symbolizer};

var global: ?Symbolizer = null;

// 往 C 的缓冲区里拷一个字符串（以 0 结束，放不下的截断）
fn put(dst: [*]u8, cap: usize, s: []const u8) void {
    if (cap == 0) return;
    const n = #min(s.len, cap - 1);
    for (0..n) |i| dst[i] = s[i];
    dst[n] = 0;
}

// 调用方持有符号锁，帧表和字符串都只活到本次查询的 arena 释放。
fn lookup(a: mem.Allocator, pc: usize) List(Frame) {
    if (global == null) global = Symbolizer.init(mem.c_allocator());
    var frames: List(Frame) = .{};
    if (!global.?.lookup(a, pc, &frames)) frames.clear();
    return frames;
}

// 一次读取该地址的全部内联层，最内层在前。返回实际写入数，零表示需要平台后备。
export fn bs_sym_lookup_frames(pc: usize, out: [*]FrameInfo, max: u32) u32 {
    if (max == 0) return 0;
    var arena = mem.Arena.init(mem.c_allocator());
    var found = lookup(arena.allocator(), pc);
    const frames = found.items;
    const n = #min(frames.len, max as usize);
    for (frames[0..n], 0..) |f, i| {
        const dst = &out[i];
        dst.* = #zero(FrameInfo);
        put(&dst.func, dst.func.len, f.func);
        put(&dst.file, dst.file.len, f.file);
        for (dst.file[0..]) |*ch| {
            if (ch.* == 0) break;
            if (ch.* == '\\') ch.* = '/';
        }
        dst.line = f.line as i32;
    }
    const exit_value: u32 = n as u32;
    found.deinit(arena.allocator());
    arena.deinit();
    return exit_value;
}

// 旧的按层查询入口保留原始路径和总层数。idx 超过末尾时取最外层。
export fn bs_sym_lookup(pc: usize, idx: u32, func: [*]u8, func_cap: usize, file: [*]u8, file_cap: usize, line: *i32) u32 {
    var arena = mem.Arena.init(mem.c_allocator());
    var found = lookup(arena.allocator(), pc);
    const outcome: u32 = finish: {
        const frames = found.items;
        if (frames.len == 0) break :finish 0;
        const n = frames.len as u32;
        const f = frames[#min(idx, n - 1)];
        put(func, func_cap, f.func);
        put(file, file_cap, f.file);
        line.* = f.line as i32;
        break :finish n;
    };
    found.deinit(arena.allocator());
    arena.deinit();
    return outcome;
}

// Windows x64：从 CONTEXT 展开调用栈（pcs 里放每一帧的指令地址，返回帧数，0 是不能展开）；别的目标上返回 0，运行时用自己的
export fn bs_sym_unwind(ctx: [*]const u8, pcs: [*]usize, max: u32) u32 {
    return os_unwind(ctx, pcs, max);
}

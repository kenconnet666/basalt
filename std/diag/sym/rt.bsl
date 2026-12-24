// 符号化的入口：panic 的调用栈、崩溃报告、分配器泄漏的位置（std.diag.runtime.frames 和运行时调 bs_symbolize_frames）。
// 编译器在能符号化的目标上（Windows 的 PE + PDB、Linux / 安卓的 ELF + DWARF）总把这个模块读进来，
// 不用 DbgHelp、libbacktrace；宿主的系统都走这里（PE + PDB、ELF + DWARF、macOS 的 dSYM）。
// 全局的状态不是线程安全的：都经 bs_symbolize_frames 的锁。

import builtin;
import std.core.mem;
import std.core.collections.{RawList};
import std.thread.sync.{SpinLock};
import std.io.process;
import .frame.{Frame};
import std.diag.runtime.frames.{FrameInfo};
import .symbolizer.{Symbolizer};

var global: ?Symbolizer = null;

// 往 C 的缓冲区里拷一个字符串（以 0 结束，放不下的截断）
fn put(dst: [*]u8, cap: usize, s: []const u8) void {
    if (cap == 0) return;
    const n = #min(s.len, cap - 1);
    for i in [0..n) { dst[i] = s[i]; }
    dst[n] = 0;
}

// 调用方持有符号锁，帧表和字符串都只活到本次查询的 arena 释放。
fn lookup(a: mem.Allocator, pc: usize) RawList(Frame) {
    if (global == null) global = Symbolizer.init(mem.c_allocator());
    var frames: RawList(Frame) = .{};
    if (!global.!.lookup(a, pc, &frames)) frames.clear();
    return frames;
}

// 一次读取该地址的全部内联层，最内层在前。返回实际写入数，零表示需要平台后备。
export fn bs_sym_lookup_frames(pc: usize, out: [*]FrameInfo, max: u32) u32 {
    if (max == 0) return 0;
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var found = lookup(arena.allocator(), pc);
    defer found.deinit(arena.allocator());
    const frames = found.items;
    const n = #min(frames.len, max as usize);
    for f, i in frames[0..n], [0..) {
        const dst = &out[i];
        dst.* = #zero(FrameInfo);
        put(&dst.func, dst.func.len, f.func);
        put(&dst.file, dst.file.len, f.file);
        for *ch in dst.file[0..] {
            if (ch.* == 0) break;
            if (ch.* == '\\') ch.* = '/';
        }
        dst.line = f.line as i32;
    }
    return n as u32;
}

// 整个进程一把锁：测试并行跑时一个测试 panic 打调用栈、别的测试报泄漏会同时进来
var lock: SpinLock = .{};
var cwd_buf: [512]u8 = undefined;
var cwd_len: usize = 0;

// 一个返回地址的全部内联层（最内层在前）；查不到的给一层 "?"。路径在当前目录下面的显示成相对的（同 panic 报的位置）
export fn bs_symbolize_frames(pc: *const anyopaque, out: [*]FrameInfo, max: u32) u32 {
    if (max == 0) return 0;
    var held = lock.lock();
    defer held.deinit();
    var n = bs_sym_lookup_frames(#int_from_ptr(pc), out, max);
    if (n == 0) {
        // 没有调试信息的地址（系统库、别人的动态库）：问系统它在哪个映像、最近的导出符号是谁（"ntdll.dll!RtlUserThreadStart"）；
        // 哪个映像都不在的（JIT 的代码、卸掉的库、坏地址）是 "?"
        out[0] = #zero(FrameInfo);
        if (!os_describe(mem.c_allocator(), #int_from_ptr(pc) -% 1, &out[0].func))
            put(&out[0].func, out[0].func.len, "?");
        n = 1;
    }
    for i in [0..n) { trim_cwd(&out[i]); }
    return n;
}

// 调试信息里的路径是绝对的（CodeView 拼上了目录）：去掉当前目录的前缀（Windows 上不分大小写）
fn trim_cwd(f: *FrameInfo) void {
    if (cwd_len == 0) {
        const dir = process.cwd(mem.c_allocator()) catch return;
        defer mem.free(mem.c_allocator(), dir);
        if (dir.len >= cwd_buf.len) return;
        for c, i in dir, [0..) { cwd_buf[i] = if (c == '\\') '/' else c; }
        cwd_len = dir.len;
    }
    const cwd = cwd_buf[0..cwd_len];
    const path = f.path();
    if (path.len <= cwd.len or path[cwd.len] != '/') return;
    for c, i in cwd, [0..) {
        const p = path[i];
        const same = if (builtin.os == .windows) lower(p) == lower(c) else p == c;
        if (!same) return;
    }
    const rest = path.len - cwd.len - 1;
    for i in [0..rest) { f.file[i] = f.file[cwd.len + 1 + i]; }
    f.file[rest] = 0;
}

fn lower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

// 旧的按层查询入口保留原始路径和总层数。idx 超过末尾时取最外层。
export fn bs_sym_lookup(
    pc: usize, idx: u32, func: [*]u8, func_cap: usize, file: [*]u8, file_cap: usize, line: *i32
) u32 {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var found = lookup(arena.allocator(), pc);
    defer found.deinit(arena.allocator());
    const frames = found.items;
    if (frames.len == 0) return 0;
    const n = frames.len as u32;
    const f = frames[#min(idx, n - 1)];
    put(func, func_cap, f.func);
    put(file, file_cap, f.file);
    line.* = f.line as i32;
    return n;
}

// rt.bsl 的系统部分：Windows x64 的进程内栈展开（运行时的 panic / 崩溃回溯用，代替 DbgHelp 的 StackWalk64）
// 读进程自己的内存用 ReadProcessMemory（读不到返回失败、不会引发新的异常）；各模块的 .pdata 按需读进来缓存

import std.core.mem;
import std.core.collections.{List};
import .unwind;

extern fn GetModuleHandleExW(flags: u32, addr: usize, out: *?*anyopaque) i32;
extern fn ReadProcessMemory(proc: isize, addr: *const u8, buf: [*]u8, n: usize, got: *usize) i32;

var modules: List(unwind.Module) = .{};

fn read_self(ctx: ?*anyopaque, addr: u64, buf: []u8) bool {
    _ = ctx;
    var got: usize = 0;
    return ReadProcessMemory(-1, #ptr_from_int(*const u8, addr as usize), buf.ptr, buf.len, &got) != 0 and got == buf.len;
}

fn rd64(b: [*]const u8, at: usize) u64 {
    return mem.read(u64, (b + at), .little);
}

// 包含 addr 的模块读进缓存（已经有了就不读）
fn ensure_module(addr: u64, m: unwind.Mem) void {
    var h: ?*anyopaque = null;
    if (GetModuleHandleExW(0x6, addr as usize, &h) == 0) return; // FROM_ADDRESS | UNCHANGED_REFCOUNT
    const base = #int_from_ptr(h.?) as u64;
    for md in modules.items {
        if (md.base == base) return;
    }
    const loaded = unwind.load_module(mem.c_allocator(), m, base) orelse unwind.Module{ .base, .size = 0, .pdata = &.{} };
    modules.push(mem.c_allocator(), loaded) catch {};
}

// ctx 是 x64 的 CONTEXT；从它的寄存器展开，每一帧的指令地址写进 pcs，返回帧数（0 是不能展开）
pub fn os_unwind(ctx: [*]const u8, pcs: [*]usize, max: u32) u32 {
    const m = unwind.Mem{ .ctx = null, .read = read_self };
    var regs = unwind.Regs.init();
    regs.rip = rd64(ctx, 0xf8);
    // CONTEXT 里 rax 起依次是 rax rcx rdx rbx rsp rbp rsi rdi r8…r15，每个 8 字节，从 0x78 起：正好是硬件编号的顺序
    for i in [0..16) { regs.r[i] = rd64(ctx, 0x78 + i * 8); }
    var n: u32 = 0;
    while (n < max) {
        pcs[n] = regs.rip as usize;
        n += 1;
        ensure_module(if (n > 1) regs.rip - 1 else regs.rip, m);
        if (!unwind.step(modules.items, m, &regs)) break;
    }
    return n;
}

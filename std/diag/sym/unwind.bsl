//*
x64 Windows 的栈展开（读映像里的 .pdata 异常表和 UNWIND_INFO，同系统的 RtlVirtualUnwind）。
用户 2026-12-15 定的“调试工具换成 basalt”：调试器的调用栈用它走，以后运行时的 panic 回溯也能用它换掉 StackWalk64。
内存从一个 Mem（读别的进程或者自己的地址空间）读，所以调试器和进程内的用法是同一份；没有展开信息的地址当叶子函数（返回地址就在栈顶）。
只做 x64：寄存器按硬件编号 rax=0 rcx=1 rdx=2 rbx=3 rsp=4 rbp=5 rsi=6 rdi=7 r8…r15=8…15。
没做：ARM64、异常处理函数（UNW_FLAG_EHANDLER / UHANDLER 的处理函数不调用——这里只展开不派发异常）、xmm 的保存（展开时不需要它们的值）。
*//

import std.core.mem;

pub const Regs = struct {
    rip: u64 = 0,
    r: [16]u64 = undefined,

    pub fn init() Regs {
        var x = Regs{};
        for i in [0..16) { x.r[i] = 0; }
        return x;
    }
};

// 读一块内存：ctx 是读的人带着的状态（调试器是进程句柄）
pub const Mem = struct {
    ctx: ?*anyopaque,
    read: *fn (?*anyopaque, u64, []u8) bool,

    fn u16_at(self: Mem, addr: u64) ?u16 {
        var b: [2]u8 = undefined;
        if (!self.read(self.ctx, addr, &b)) return null;
        return mem.read(u16, &b, .little);
    }

    fn u32_at(self: Mem, addr: u64) ?u32 {
        var b: [4]u8 = undefined;
        if (!self.read(self.ctx, addr, &b)) return null;
        return mem.read(u32, &b, .little);
    }

    fn u64_at(self: Mem, addr: u64) ?u64 {
        var b: [8]u8 = undefined;
        if (!self.read(self.ctx, addr, &b)) return null;
        return mem.read(u64, &b, .little);
    }
};

pub const Module = struct {
    base: u64,
    size: u32,
    pdata: []u8, // 异常表（RUNTIME_FUNCTION 数组：起、止、展开信息的 rva，各 4 字节；按起排好）

    pub fn deinit(self: *Module, a: mem.Allocator) void {
        mem.free(a, self.pdata);
    }
};

// 从进程里读一个模块的头和异常表；没有异常表（别的架构、被截了）返回空表的模块
pub fn load_module(a: mem.Allocator, m: Mem, base: u64) ?Module {
    const nt = m.u32_at(base + 0x3c) ?? return null;
    if ((m.u32_at(base + nt) ?? return null) != 0x4550) return null;
    const opt = base + nt + 24;
    if ((m.u16_at(opt) ?? return null) != 0x20b) return null; // PE32+
    const size = m.u32_at(opt + 56);
    if (size == null) return null; // SizeOfImage
    const exc_rva = m.u32_at(opt + 112 + 3 * 8);
    if (exc_rva == null) return null; // 数据目录第 4 项：异常表
    const exc_size = m.u32_at(opt + 112 + 3 * 8 + 4) ?? return null;
    var pdata: []u8 = &.{};
    if (exc_rva != 0 and exc_size >= 12 and exc_size < 64 * 1024 * 1024) {
        pdata = mem.alloc(a, u8, exc_size);
        if (!m.read(m.ctx, base + exc_rva, pdata)) {
            mem.free(a, pdata);
            return null;
        }
    }
    return .{ .base, .size, .pdata };
}

/// 没有调试信息的模块（系统库）里 addr 在哪个导出的函数里："ntdll.dll!NtDelayExecution"；前面没有导出的函数是 null。
/// 没导出的内部函数会算到它前面那个导出的头上：离得太远（64 KB 以上）的不说
pub fn export_name(a: mem.Allocator, m: Mem, base: u64, addr: u64) ?[]u8 {
    const rva = (addr - base) as u32;
    const opt = base + (m.u32_at(base + 0x3c) ?? return null) + 24;
    const dir_rva = m.u32_at(opt + 112) ?? return null; // 数据目录第 1 项：导出表
    if (dir_rva == 0) return null;
    const dir = read_table(a, m, base + dir_rva, 40) ?? return null;
    defer mem.free(a, dir);
    const funcs = mem.int_at(u32, dir, 20, .little);
    const names = mem.int_at(u32, dir, 24, .little);
    if (names == 0 or funcs > 1 << 20 or names > funcs) return null;
    const addrs = read_table(a, m, base + mem.int_at(u32, dir, 28, .little), funcs as usize * 4) ?? return null;
    defer mem.free(a, addrs);
    const name_at = read_table(a, m, base + mem.int_at(u32, dir, 32, .little), names as usize * 4) ?? return null;
    defer mem.free(a, name_at);
    const ords = read_table(a, m, base + mem.int_at(u32, dir, 36, .little), names as usize * 2) ?? return null;
    defer mem.free(a, ords);
    var best: ?u32 = null;
    var best_name: u32 = 0;
    for i in [0 .. names as usize) {
        const ord = mem.int_at(u16, ords, i * 2, .little) as usize;
        if (ord >= funcs as usize) continue;
        const f = mem.int_at(u32, addrs, ord * 4, .little);
        if (f > rva or rva - f > 0x10000 or (best != null and f <= best)) continue;
        best = f;
        best_name = mem.int_at(u32, name_at, i * 4, .little);
    }
    if (best == null) return null;
    var lib: [64]u8 = undefined;
    var func: [256]u8 = undefined;
    const x = short_string(m, base + mem.int_at(u32, dir, 12, .little), &lib) ?? return null;
    const y = short_string(m, base + best_name, &func) ?? return null;
    const out = mem.alloc(a, u8, x.len + 1 + y.len);
    mem.copy(out[0..x.len], x);
    out[x.len] = '!';
    mem.copy(out[x.len + 1 ..], y);
    return out;
}

fn read_table(a: mem.Allocator, m: Mem, addr: u64, n: usize) ?[]u8 {
    const b = mem.alloc(a, u8, n);
    if (m.read(m.ctx, addr, b)) return b;
    mem.free(a, b);
    return null;
}

// 0 结尾的字符串，太长的截断
fn short_string(m: Mem, addr: u64, buf: []u8) ?[]u8 {
    for *c, i in buf, [0..) {
        if (!m.read(m.ctx, addr + i as u64, buf[i .. i + 1])) return null;
        if (c.* == 0) return buf[0..i];
    }
    return buf;
}

/// 异常表里管着 rva 的那个函数从哪到哪（都是 rva）；没有是 null（叶子函数可以不写）
pub fn function_at(mod: *const Module, rva: u32) ?[2]u32 {
    const f = find_func(mod, rva) ?? return null;
    return .{ f.begin, f.end };
}

const Func = struct { begin: u32, end: u32, info: u32 };

fn find_func(mod: *const Module, rva: u32) ?Func {
    const n = mod.pdata.len / 12;
    var lo: usize = 0;
    var hi: usize = n;
    while (lo < hi) { // 找最后一个 begin <= rva 的
        const mid = (lo + hi) / 2;
        if (mem.read(u32, mod.pdata[mid * 12 ..].ptr, .little) <= rva) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return null;
    const at = (lo - 1) * 12;
    const f = Func{
        .begin = mem.read(u32, mod.pdata[at..].ptr, .little),
        .end = mem.read(u32, mod.pdata[at + 4 ..].ptr, .little),
        .info = mem.read(u32, mod.pdata[at + 8 ..].ptr, .little)
    };
    if (rva >= f.end) return null;
    return f;
}

// 展开一层：regs 是这一帧的寄存器（rip、rsp、被保存的非易失寄存器），改成调用者的；没有可展开的（走到头、栈读不到）返回 false
pub fn step(mods: []const Module, m: Mem, regs: *Regs) bool {
    var found: ?*const Module = null;
    for *md in mods {
        if (regs.rip >= md.base and regs.rip - md.base < md.size) found = md;
    }
    if (found) |md| {
        if (find_func(md, #trunc(u32, regs.rip - md.base))) |f| {
            if (!apply(md, m, regs, f, #trunc(u32, regs.rip - md.base))) return false;
            return true;
        }
    }
    return pop_return(m, regs); // 叶子函数：返回地址就在栈顶
}

fn pop_return(m: Mem, regs: *Regs) bool {
    const ra = m.u64_at(regs.r[4]) ?? return false;
    regs.rip = ra;
    regs.r[4] +%= 8;
    return ra != 0;
}

// 按 UNWIND_INFO 的展开码撤销序言做的事，最后弹返回地址。寄存器的值来自别的进程，可能是乱的（停在没有展开信息的代码里）：
// 回绕着加，读不到就停
fn apply(md: *const Module, m: Mem, regs: *Regs, f0: Func, rva: u32) bool {
    var f = f0;
    var chained = false;
    var depth: u32 = 0;
    while (depth < 8) : (depth += 1) {
        const at = md.base + f.info;
        const head = m.u32_at(at) ?? return false;
        const flags = (head & 0xff) >> 3;
        const prolog = (head >> 8) & 0xff;
        const ncodes = (head >> 16) & 0xff;
        const frame_reg = (head >> 24) & 0xf;
        const frame_off = ((head >> 24) >> 4) as u64 * 16;
        const off = rva - f0.begin; // 在函数里的偏移（序言没走完的，只撤销走过的那几步）
        var i: u32 = 0;
        while (i < ncodes) : (i += 1) {
            const code = m.u16_at(at + 4 + i * 2) ?? return false;
            const code_off = (code & 0xff) as u32;
            const op = (code >> 8) & 0xf;
            const info = (code >> 12) as u32;
            const executed = chained or off >= code_off or off >= prolog; // 序言里这一步已经做过了吗
            switch (op) {
                0 => { // UWOP_PUSH_NONVOL
                    if (executed) {
                        regs.r[info] = m.u64_at(regs.r[4]) ?? return false;
                        regs.r[4] +%= 8;
                    }
                },
                1 => { // UWOP_ALLOC_LARGE
                    var size: u64 = 0;
                    if (info == 0) {
                        size = (m.u16_at(at + 4 + (i + 1) * 2) ?? return false) as u64 * 8;
                        i += 1;
                    } else {
                        const lo = m.u16_at(at + 4 + (i + 1) * 2) ?? return false;
                        const hi = m.u16_at(at + 4 + (i + 2) * 2) ?? return false;
                        size = (lo as u64) | ((hi as u64) << 16);
                        i += 2;
                    }
                    if (executed) regs.r[4] +%= size;
                },
                2 => { // UWOP_ALLOC_SMALL
                    if (executed) regs.r[4] +%= (info as u64) * 8 + 8;
                },
                3 => { // UWOP_SET_FPREG：rsp = 帧寄存器 - 偏移
                    if (executed) regs.r[4] = regs.r[frame_reg] -% frame_off;
                },
                4 => { // UWOP_SAVE_NONVOL：寄存器存在 rsp + 偏移
                    const o = (m.u16_at(at + 4 + (i + 1) * 2) ?? return false) as u64 * 8;
                    i += 1;
                    if (executed) regs.r[info] = m.u64_at(regs.r[4] +% o) ?? return false;
                },
                5 => { // UWOP_SAVE_NONVOL_FAR
                    const lo = m.u16_at(at + 4 + (i + 1) * 2) ?? return false;
                    const hi = m.u16_at(at + 4 + (i + 2) * 2) ?? return false;
                    i += 2;
                    if (executed)
                        regs.r[info] = m.u64_at(regs.r[4] +% ((lo as u64) | ((hi as u64) << 16))) ?? return false;
                },
                8 => i += 1, // UWOP_SAVE_XMM128
                9 => i += 2, // UWOP_SAVE_XMM128_FAR
                10 => { // UWOP_PUSH_MACHFRAME：中断 / 异常的帧
                    const base = regs.r[4] +% (if (info != 0) 8 else 0) as u64;
                    regs.rip = m.u64_at(base) ?? return false;
                    regs.r[4] = m.u64_at(base +% 24) ?? return false;
                    return regs.rip != 0;
                },
                else => {},
            }
        }
        if ((flags & 4) == 0) return pop_return(m, regs);
        // 带链的：后面（展开码数凑成偶数以后）跟着父函数的 RUNTIME_FUNCTION，接着展开它的码
        const after = at + 4 + ((ncodes as u64 + 1) & ~(1 as u64)) * 2;
        f = .{
            .begin = m.u32_at(after) ?? return false,
            .end = m.u32_at(after + 4) ?? return false,
            .info = m.u32_at(after + 8) ?? return false
        };
        chained = true;
    }
    return false;
}

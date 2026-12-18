//! 栈回溯（libgcc 的 _Unwind_Backtrace / _Unwind_GetIPInfo，std.diag.runtime.frames 调）：按程序的 .eh_frame 一帧帧往上算
//! （std.diag.sym.eh_frame：调试器也用它）。.eh_frame 经 PT_GNU_EH_FRAME 指着的 .eh_frame_hdr 找（链接时带 --eh-frame-hdr）。
//! 跨过信号帧：返回地址是 arch 的 restore_rt 时，被打断时的寄存器在栈上的 ucontext 里。x86_64 的；aarch64 的在 unwind.aarch64.bsl。

import std.diag.sym.eh_frame;
import std.diag.sym.unwind.{Mem};
import .sys.{Phdr, phdrs, phdr_count, load_bias, pt_gnu_eh_frame};
import .arch.{restorer_addr};

const Context = struct { regs: eh_frame.Regs, signal: bool = false };

const end_of_stack: i32 = 5; // _URC_END_OF_STACK

fn read_self(ctx: ?*anyopaque, addr: u64, out: []u8) bool {
    _ = ctx;
    if (addr == 0) return false;
    const src: [*]const u8 = #ptr_from_int([*]const u8, addr);
    for i in [0..out.len) { out[i] = src[i]; }
    return true;
}

// .eh_frame_hdr 里的数按 4 字节对齐，还是逐字节读（小端）
fn u32_at(at: usize) u32 {
    const b: [*]const u8 = #ptr_from_int([*]const u8, at);
    return b[0] as u32 | (b[1] as u32) << 8 | (b[2] as u32) << 16 | (b[3] as u32) << 24;
}

fn i32_at(at: usize) i64 {
    return #bit_cast(i32, u32_at(at)) as i64;
}

// 程序的 .eh_frame：起点从 .eh_frame_hdr 读（编码是常见的 pcrel / datarel 的 sdata4），终点是表里最后一个 FDE 的末尾；
// 只算一次（程序是静态链接的，不会再载别的映像）
var cached: ?eh_frame.Section = null;
var cached_ready: u32 = 0; // 0 还没算、1 算好了（几个线程同时第一次算也没关系：结果一样）

fn section() ?eh_frame.Section {
    if (#atomic_load(&cached_ready, .acquire) == 1) return cached;
    cached = find_section();
    #atomic_store(&cached_ready, 1, .release);
    return cached;
}

fn find_section() ?eh_frame.Section {
    const ph: [*]const Phdr = #ptr_from_int([*]const Phdr, phdrs);
    var hdr: usize = 0;
    for i in [0..phdr_count) {
        if (ph[i].kind == pt_gnu_eh_frame) hdr = load_bias + ph[i].vaddr as usize;
    }
    if (hdr == 0) return null;
    const b: [*]const u8 = #ptr_from_int([*]const u8, hdr);
    if (b[0] != 1 or b[1] != 0x1b or b[2] != 0x03 or b[3] != 0x3b) return null; // 版本、pcrel|sdata4、udata4、datarel|sdata4
    const start = #bit_cast(usize, #bit_cast(i64, hdr + 4) + i32_at(hdr + 4));
    const count = u32_at(hdr + 8) as usize;
    var end = start;
    for i in [0..count) {
        const fde = #bit_cast(usize, #bit_cast(i64, hdr) + i32_at(hdr + 12 + i * 8 + 4));
        const len = u32_at(fde) as usize;
        if (len == 0xffffffff) return null;
        end = #max(end, fde + 4 + len);
    }
    return .{
        .data = #ptr_from_int([*]const u8, start)[0 .. (end - start)],
        .addr = (start - load_bias) as u64,
        .bias = load_bias as u64,
        .index = #ptr_from_int([*]const u8, hdr + 12)[0 .. (count * 8)], // 二分查找表（每次分配都抓栈：不能线性扫）
        .index_base = hdr as u64,
    };
}

const mcontext: usize = 40; // ucontext 里 uc_flags、uc_link、uc_stack 以后
const sig_rbp: usize = mcontext + 10 * 8;
const sig_rsp: usize = mcontext + 15 * 8;
const sig_rip: usize = mcontext + 16 * 8;

// 往上一帧；跨过信号帧时直接换成被打断时的寄存器
fn up(s: eh_frame.Section, m: Mem, c: *Context, is_return_addr: bool) bool {
    if (!eh_frame.step(s, m, &c.regs, is_return_addr)) return false;
    c.signal = false;
    if (c.regs.rip == restorer_addr() as u64) {
        const uc = c.regs.rsp as usize;
        c.regs = .{
            .rip = #ptr_from_int(*const u64, uc + sig_rip).*,
            .rsp = #ptr_from_int(*const u64, uc + sig_rsp).*,
            .rbp = #ptr_from_int(*const u64, uc + sig_rbp).*,
        };
        c.signal = true;
    }
    return c.regs.rip != 0;
}

// 第一帧报的是调 _Unwind_Backtrace 的那个函数里的返回地址（同 libgcc）：从这里起先走过自己（.impl）和导出的转接层
export fn _Unwind_Backtrace(callback: *fn (*Context, ?*anyopaque) i32, data: ?*anyopaque) i32 {
    const s = section() ?? return end_of_stack;
    const m = Mem{ .ctx = null, .read = read_self };
    var c = Context{ .regs = .{
        .rip = #asm("leaq 0(%rip), {0}", .{ .out = .{ "=r", u64 } }),
        .rsp = #asm("movq %rsp, {0}", .{ .out = .{ "=r", u64 } }),
        .rbp = #asm("movq %rbp, {0}", .{ .out = .{ "=r", u64 } }),
    } };
    if (!up(s, m, &c, false) or !up(s, m, &c, true)) return end_of_stack;
    while (true) {
        if (callback(&c, data) != 0) return end_of_stack;
        if (!up(s, m, &c, !c.signal)) return end_of_stack;
    }
}

// 信号帧里的是出事的那条指令本身（before = 1），别的是返回地址
export fn _Unwind_GetIPInfo(c: *Context, before: *i32) usize {
    before.* = if (c.signal) 1 else 0;
    return c.regs.rip as usize;
}

export fn _Unwind_GetIP(c: *Context) usize {
    return c.regs.rip as usize;
}

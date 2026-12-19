// x86-64 的展开信息：序言（Prologue）、@naked 的伪指令（NakedUnwind）算成目标文件要的字节（object.Frame）：
// .eh_frame 里 FDE 的 CFI 指令（Linux），UNWIND_INFO（Windows 的 .xdata），变量在调试信息里相对哪个寄存器。
// 从 object.bsl 挪出来：目标文件的写出不管是哪个架构
import std.core.mem;
import std.core.io.{BytesWriter};
import .encode.{Reg, Xmm};
import basalt.mc.object.{Frame, SehHandler, cfi_advance};

// @naked 的函数的展开信息（assembler.Whole 记下的）：.seh_stackalloc（在哪条指令后面、多少）、.seh_endprologue、.seh_handler 的处理函数（符号号）；
// .cfi_undefined %rip（展开到这里停）
pub const SehAlloc = struct { at: u32, size: u32 };
pub const NakedUnwind = struct { seh: bool = false, allocs: []const SehAlloc = &.{}, prolog_end: u32 = 0, handler: ?u32 = null, cfi_undefined_rip: bool = false };

// 序言里几条指令结束的位置（相对函数开头）：push rbp、mov rbp, rsp、sub rsp, N（Windows 的展开码要）；epilogue 是尾声的开头，
// restore 是尾声里弹回 rbp 的那条（leave / pop rbp）结束的位置（CFA 从这里起按 rsp 算）。
// realign 不是 0：帧重新对齐过（select.realigned_prologue）：存的寄存器是 push 的，Windows 上 rbp 是帧寄存器，变量按 rsp 算
pub const Prologue = struct { push_end: u8, frame_end: u8, alloc_end: u8, stack: u32, saves: []const Save = &.{}, xsaves: []const XSave = &.{}, realign: u32 = 0, restore: u32 = 0 };

// 序言里存的被调用方保存的寄存器（寄存器分配用到的）：存在 rbp - off（Windows 上重新对齐的帧在 push 的位置），那条指令在 end 结束
pub const Save = struct { reg: Reg, off: u32, end: u8 };
// Windows 上被调用方保存的 xmm6～15：整个 128 位存在 rbp - off（16 对齐），end 是存完的位置（UWOP_SAVE_XMM128）
pub const XSave = struct { reg: Xmm, off: u32, end: u8 };

// 普通函数（有序言：push rbp; mov rbp, rsp; sub rsp, N; 存寄存器）的帧；body 是函数体开始的位置
pub fn frame(a: mem.Allocator, p: Prologue, epilogue: u32, body: u32, windows: bool) Frame {
    const by_rsp = p.realign != 0; // 重新对齐的帧：变量相对 rsp（DW_OP_breg7、CV_AMD64_RSP），别的相对 CFA（= rbp + 16）、CV_AMD64_RBP
    var f = Frame{ .var_bias = if (by_rsp) 0 else -16, .var_dwarf_reg = if (by_rsp) 7 else null, .var_cv_reg = if (by_rsp) 335 else 334, .dbg_start = #max(body, p.alloc_end), .epilogue };
    if (windows) { // 只算这个目标的目标文件要的那份（Windows 的序言布局和 Linux 的不一样：Linux 的 CFI 按它算会溢出）
        var x = BytesWriter.init(a);
        unwind_info(&x, p);
        f.seh = x.data();
        return f;
    }
    var cfi = BytesWriter.init(a);
    cfi.byte(0x40 | p.push_end); // DW_CFA_advance_loc
    cfi.add(&.{ 0x0e, 16 }); // def_cfa_offset 16
    cfi.add(&.{ 0x86, 2 }); // offset rbp, 2 * -8
    cfi.byte(0x40 | (p.frame_end - p.push_end));
    cfi.add(&.{ 0x0d, 6 }); // def_cfa_register rbp
    var at_pos: u32 = p.frame_end;
    if (p.saves.len != 0) { // 存的寄存器：在 CFA - (16 + off)（rbx、r12～r15 的 DWARF 编号和硬件编号一样）
        const last = p.saves[p.saves.len - 1].end;
        cfi_advance(&cfi, last - at_pos);
        at_pos = last;
        for s in p.saves {
            cfi.byte(0x80 | (s.reg as u8)); // DW_CFA_offset
            cfi.uleb((16 + s.off) / 8); // 大帧里离 rbp 超过 1 KB 的要几个字节
        }
    }
    // 尾声：弹回 rbp（leave / pop rbp）以后 CFA = rsp + 8
    cfi_advance(&cfi, p.restore - at_pos);
    cfi.add(&.{ 0x0c, 7, 8 });
    f.cfi = cfi.data();
    return f;
}

// @naked 的函数：CFA 一直是 rsp + 8（同 clang 给 naked 的）；.cfi_undefined %rip 的展开到这里停；
// Windows 上有 .seh_proc 的照 .seh_* 写 UNWIND_INFO，没有的当叶子函数（不进 .pdata）
pub fn naked_frame(a: mem.Allocator, n: NakedUnwind, windows: bool) Frame {
    var f = Frame{ .var_bias = -16, .var_cv_reg = 334 };
    if (n.cfi_undefined_rip) f.cfi = mem.dupe(a, u8, &.{ 0x07, 16 }); // DW_CFA_undefined rip
    if (windows and n.seh) {
        var x = BytesWriter.init(a);
        f.seh_handler = naked_unwind(&x, n);
        f.seh = x.data();
    }
    return f;
}

fn unwind_info(x: *BytesWriter, p: Prologue) void {
    if (p.realign != 0) return realigned_unwind(x, p);
    var codes: [56]u16 = undefined; // 存 7 个寄存器（Windows 上 rbx、r12～r15、rsi、rdi）、10 个 xmm（各至多 3 格）+ 分配（至多 3 格）
    var count: usize = 0;
    // 展开码按在序言里的位置从后往前：先是存 xmm 的（UWOP_SAVE_XMM128：下一格是相对分配以后的 rsp 的偏移 / 16），
    // 再是存寄存器的 mov（UWOP_SAVE_NONVOL：下一格是偏移 / 8），再分配、push rbp
    var kx = p.xsaves.len;
    while (kx > 0) {
        kx -= 1;
        const s = p.xsaves[kx];
        const off = p.stack - s.off;
        if (off / 16 <= 0xffff) {
            codes[count] = (s.end as u16) | ((8 | (((s.reg as u8) as u16) << 4)) << 8);
            codes[count + 1] = (off / 16) as u16;
            count += 2;
        } else { // UWOP_SAVE_XMM128_FAR：后两格是不缩放的 32 位偏移
            codes[count] = (s.end as u16) | ((9 | (((s.reg as u8) as u16) << 4)) << 8);
            codes[count + 1] = #trunc(u16, off);
            codes[count + 2] = #trunc(u16, off >> 16);
            count += 3;
        }
    }
    var k = p.saves.len;
    while (k > 0) {
        k -= 1;
        const s = p.saves[k];
        const off = p.stack - s.off; // 相对分配以后的 rsp
        if (off / 8 <= 0xffff) { // UWOP_SAVE_NONVOL：下一格是偏移 / 8
            codes[count] = (s.end as u16) | ((4 | (((s.reg as u8) as u16) << 4)) << 8);
            codes[count + 1] = (off / 8) as u16;
            count += 2;
        } else { // UWOP_SAVE_NONVOL_FAR：后两格是不缩放的 32 位偏移（512 KB 以上的帧）
            codes[count] = (s.end as u16) | ((5 | (((s.reg as u8) as u16) << 4)) << 8);
            codes[count + 1] = #trunc(u16, off);
            codes[count + 2] = #trunc(u16, off >> 16);
            count += 3;
        }
    }
    if (p.stack != 0) {
        if (p.stack <= 128) {
            codes[count] = (p.alloc_end as u16) | (((2 | (((p.stack / 8 - 1) as u16) << 4))) << 8); // UWOP_ALLOC_SMALL
            count += 1;
        } else if (p.stack <= 512 * 1024 - 8) {
            codes[count] = (p.alloc_end as u16) | (1 << 8); // UWOP_ALLOC_LARGE，下一格是大小 / 8
            codes[count + 1] = (p.stack / 8) as u16;
            // 下一格在数组里排在操作码后面：先记操作码再记大小（倒着写出时按这个顺序）
            count += 2;
        } else {
            codes[count] = (p.alloc_end as u16) | ((1 | (1 << 4)) << 8); // 大小占两格
            codes[count + 1] = #trunc(u16, p.stack);
            codes[count + 2] = #trunc(u16, p.stack >> 16);
            count += 3;
        }
    }
    x.byte(1); // 版本 1、没有处理函数
    x.byte(if (p.xsaves.len != 0) p.xsaves[p.xsaves.len - 1].end else if (p.saves.len != 0) p.saves[p.saves.len - 1].end else p.alloc_end); // 序言多长
    const slots = count + 1;
    x.byte(slots as u8);
    x.byte(0); // 没有帧寄存器
    for c in codes[0..count] { x.word(c); }
    x.word((p.push_end as u16) | ((0 | (5 << 4)) << 8)); // UWOP_PUSH_NONVOL rbp
    if (slots % 2 != 0) x.word(0); // 展开码的格数补成偶数
}

// 裸函数的 UNWIND_INFO（照 .seh_* 伪指令）：分配（倒着），带 @except 的处理函数时 UNW_FLAG_EHANDLER，码后面是处理函数的 RVA
fn naked_unwind(x: *BytesWriter, n: NakedUnwind) ?SehHandler {
    var codes: [16]u16 = undefined;
    var count: usize = 0;
    var k = n.allocs.len;
    while (k > 0) {
        k -= 1;
        const al = n.allocs[k];
        if (al.size <= 128) {
            codes[count] = (al.at as u16) | ((2 | (((al.size / 8 - 1) as u16) << 4)) << 8); // UWOP_ALLOC_SMALL
            count += 1;
        } else {
            codes[count] = (al.at as u16) | (1 << 8); // UWOP_ALLOC_LARGE，下一格是大小 / 8
            codes[count + 1] = (al.size / 8) as u16;
            count += 2;
        }
    }
    x.byte(1 | (if (n.handler != null) (1 << 3) else 0)); // 版本 1；UNW_FLAG_EHANDLER
    x.byte(#trunc(u8, n.prolog_end));
    x.byte(count as u8);
    x.byte(0); // 没有帧寄存器
    for c in codes[0..count] { x.word(c); }
    if (count % 2 != 0) x.word(0);
    const h = n.handler ?? return null;
    const at = x.pos(); // 处理函数的 RVA（目标文件写出时填：ADDR32NB）
    x.dword(0);
    return .{ .at, .symbol = h };
}

// 重新对齐的帧（select.realigned_prologue）：push rbp；push 存的；sub rsp, N；mov rbp, rsp。展开码倒着：UWOP_SET_FPREG（帧寄存器 rbp、
// 偏移 0：体里展开时 rsp = rbp，后面的 and 不用管）、分配、push 存的、push rbp
fn realigned_unwind(x: *BytesWriter, p: Prologue) void {
    var codes: [16]u16 = undefined;
    var count: usize = 0;
    codes[count] = (p.frame_end as u16) | (3 << 8); // UWOP_SET_FPREG
    count += 1;
    if (p.stack <= 128) {
        codes[count] = (p.alloc_end as u16) | ((2 | (((p.stack / 8 - 1) as u16) << 4)) << 8); // UWOP_ALLOC_SMALL
        count += 1;
    } else if (p.stack <= 512 * 1024 - 8) {
        codes[count] = (p.alloc_end as u16) | (1 << 8); // UWOP_ALLOC_LARGE，下一格是大小 / 8
        codes[count + 1] = (p.stack / 8) as u16;
        count += 2;
    } else {
        codes[count] = (p.alloc_end as u16) | ((1 | (1 << 4)) << 8);
        codes[count + 1] = #trunc(u16, p.stack);
        codes[count + 2] = #trunc(u16, p.stack >> 16);
        count += 3;
    }
    var k = p.saves.len;
    while (k > 0) {
        k -= 1;
        codes[count] = (p.saves[k].end as u16) | ((0 | (((p.saves[k].reg as u8) as u16) << 4)) << 8); // UWOP_PUSH_NONVOL
        count += 1;
    }
    codes[count] = (p.push_end as u16) | ((0 | (5 << 4)) << 8); // UWOP_PUSH_NONVOL rbp
    count += 1;
    x.byte(1); // 版本 1、没有处理函数
    x.byte(p.frame_end); // 序言到设好帧寄存器为止
    x.byte(count as u8);
    x.byte(5); // 帧寄存器 rbp，偏移 0
    for c in codes[0..count] { x.word(c); }
    if (count % 2 != 0) x.word(0);
}

// 目标文件里随 CPU 变的那几样（各架构的后端共用 object.bsl，这里查表）：ELF / COFF 的机器号、重定位的编号、COFF 写在指令里的加数、
// .eh_frame 的 CIE、.text 里函数之间补的字节。重定位的种类是各架构的编码器共用的一份（x64 用前五个，a64 用后面的）。
import std.core.mem;
import std.core.io.{BytesWriter};

pub const Machine = enum { x86_64, aarch64 };

// 重定位（编码器记下、目标文件写出时换成 ELF 的 R_* / COFF 的 IMAGE_REL_* 编号）：
// x86-64：pc32 是 S + A - P（rip 相对的数据），plt32 同（调用），abs64 是 S + A（数据里的地址），
//   tpoff32 是 S + A - TP（Linux 的 local-exec 线程局部变量），secrel32 是相对节开头（Windows 的线程局部变量、调试信息）；
// AArch64：call26 / jump26 是 BL / B 的 26 位（S + A - P）>> 2，page21 是 ADRP 的页（Page(S + A) - Page(P)），
//   lo12_add 是 ADD 的低 12 位，lo12_ldst 是读写的低 12 位（再按 scale 右移：log2(宽度)）
pub const RelocKind = enum { pc32, plt32, abs64, tpoff32, secrel32, call26, jump26, page21, lo12_add, lo12_ldst, tprel_hi12, tprel_lo12 }; // tprel_*：AArch64 local-exec 的线程局部变量
pub const Reloc = struct { offset: u32, symbol: u32, kind: RelocKind, addend: i64, scale: u8 = 0 };

pub fn elf_machine(m: Machine) u16 {
    return switch (m) {
        .x86_64 => 62, // EM_X86_64
        .aarch64 => 183, // EM_AARCH64
    };
}

pub fn coff_machine(m: Machine) u16 {
    return switch (m) {
        .x86_64 => 0x8664,
        .aarch64 => 0xAA64,
    };
}

// R_X86_64_* / R_AARCH64_*（RELA：加数在重定位里）
pub fn elf_reloc(m: Machine, r: Reloc) u32 {
    return switch (m) {
        .x86_64 => switch (r.kind) {
            .abs64 => 1,
            .pc32 => 2,
            .plt32 => 4,
            .tpoff32 => 23,
            else => 0,
        },
        .aarch64 => switch (r.kind) {
            .abs64 => 257,
            .call26 => 283,
            .jump26 => 282,
            .page21 => 275, // ADR_PREL_PG_HI21
            .lo12_add => 277, // ADD_ABS_LO12_NC
            .lo12_ldst => switch (r.scale) {
                0 => 278,
                1 => 284,
                2 => 285,
                3 => 286,
                else => 299, // LDST128
            },
            .tprel_hi12 => 549, // TLSLE_ADD_TPREL_HI12
            .tprel_lo12 => 551, // TLSLE_ADD_TPREL_LO12_NC
            else => 0,
        },
    };
}

// 数据、调试信息、.eh_frame 里的几种（不经编码器）：64 位的地址、32 位的地址（调试节之间的偏移）、线程局部变量相对 TLS 块的偏移、32 位的 PC 相对
pub const PlainReloc = enum { abs64, abs32, dtpoff64, pc32 };

pub fn elf_data(m: Machine, k: PlainReloc) u32 {
    return switch (m) {
        .x86_64 => switch (k) {
            .abs64 => 1, // R_X86_64_64
            .abs32 => 10, // R_X86_64_32
            .dtpoff64 => 17, // R_X86_64_DTPOFF64
            .pc32 => 2, // R_X86_64_PC32
        },
        .aarch64 => switch (k) {
            .abs64 => 257, // R_AARCH64_ABS64
            .abs32 => 258, // R_AARCH64_ABS32
            .dtpoff64 => 1029, // R_AARCH64_TLS_DTPREL64（0x405）
            .pc32 => 261, // R_AARCH64_PREL32
        },
    };
}

// IMAGE_REL_AMD64_* / IMAGE_REL_ARM64_*（COFF 的重定位不带加数：加数写在要改的位置上，见 coff_addend）
pub fn coff_reloc(m: Machine, r: Reloc) u16 {
    return switch (m) {
        .x86_64 => switch (r.kind) {
            .abs64 => 1, // ADDR64
            .pc32, .plt32 => 4, // REL32
            .secrel32, .tpoff32 => 0xB, // SECREL（tpoff32 在 Windows 上不会有：线程局部变量走 tls_windows）
            else => 0,
        },
        .aarch64 => switch (r.kind) {
            .abs64 => 0xE, // ADDR64
            .call26, .jump26 => 3, // BRANCH26
            .page21 => 4, // PAGEBASE_REL21
            .lo12_add => 6, // PAGEOFFSET_12A
            .lo12_ldst => 7, // PAGEOFFSET_12L
            .secrel32 => 8, // SECREL
            else => 0,
        },
    };
}

// COFF 的加数写进 code 里 r.offset 处（x86-64 的 REL32 相对字段后面，ELF 的 pc32 相对字段本身，差 4）
pub fn coff_addend(m: Machine, code: []u8, r: Reloc, addend: i64) void {
    const p = code.ptr + r.offset;
    switch (m) {
        .x86_64 => switch (r.kind) {
            .abs64 => mem.write(u64, p, #bit_cast(u64, addend), .little),
            .pc32, .plt32 => mem.write(u32, p, #trunc(u32, #bit_cast(u64, addend + 4)), .little),
            else => mem.write(u32, p, #trunc(u32, #bit_cast(u64, addend)), .little),
        },
        .aarch64 => switch (r.kind) {
            .abs64 => mem.write(u64, p, #bit_cast(u64, addend), .little),
            .secrel32 => mem.write(u32, p, #trunc(u32, #bit_cast(u64, addend)), .little),
            else => if (addend != 0) #panic("a64 COFF: addends in instructions aren't written yet"), // 临时：plan ⑨ 记着
        },
    }
}

// .text 里函数之间补到 16 字节对齐用的字节（x86-64 是 int3）
pub fn text_fill(m: Machine) u8 {
    return switch (m) {
        .x86_64 => 0xCC,
        .aarch64 => 0,
    };
}

// .eh_frame 的节类型（x86-64 的 ELF 是 SHT_X86_64_UNWIND，别的是 SHT_PROGBITS）
pub fn eh_frame_kind(m: Machine) u32 {
    return switch (m) {
        .x86_64 => 0x70000001,
        .aarch64 => 1,
    };
}

// CIE 里代码对齐以后的部分：数据对齐 -8、返回地址的寄存器、增强数据（FDE 的地址 pcrel | sdata4）、开头的 CFA 规则
pub fn cie(m: Machine, eh: *BytesWriter) void {
    switch (m) {
        .x86_64 => {
            eh.byte(1); // 代码对齐
            eh.byte(0x78); // 数据对齐 -8（sleb）
            eh.byte(16); // 返回地址是 16 号（rip）
            eh.byte(1); // 增强数据的长度
            eh.byte(0x1b);
            eh.add(&.{ 0x0c, 7, 8 }); // DW_CFA_def_cfa rsp, 8
            eh.add(&.{ 0x90, 1 }); // DW_CFA_offset rip, 1 * -8
        },
        .aarch64 => {
            eh.byte(4); // 代码对齐（指令都是 4 字节）
            eh.byte(0x78); // 数据对齐 -8
            eh.byte(30); // 返回地址是 x30
            eh.byte(1);
            eh.byte(0x1b);
            eh.add(&.{ 0x0c, 31, 0 }); // DW_CFA_def_cfa sp, 0
        },
    }
}

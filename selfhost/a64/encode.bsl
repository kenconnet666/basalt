// AArch64 的指令编码（toolchain.md 第 3 节：其他架构的自己的后端，照 x86_64 的路子）。一段函数的机器码：字（指令都是 4 字节）、
// 标签和跳转的回填、给目标文件的重定位。只做后端用到的那些：通用寄存器的传送和立即数、加减、逻辑、移位、扩展、乘除、条件选择，
// 跳转和调用，读写内存（含 LDP / STP），标量浮点和整数浮点的转换。
// 编码照 Arm ARM（A64 指令集的 C4 章）；逻辑立即数照 LLVM 的 AArch64AddressingModes.h；测试的字节对着 clang 汇编的结果。
import std.core.mem;
import std.core.collections.{ArenaList};

// x0 … x30；zr 是 31 号当零寄存器读（xzr / wzr），sp 也是 31 号、只在认栈指针的指令里（加减立即数、扩展寄存器的加减、读写的基址）
pub const Reg = enum(u8) {
    x0 = 0,
    x1 = 1,
    x2 = 2,
    x3 = 3,
    x4 = 4,
    x5 = 5,
    x6 = 6,
    x7 = 7,
    x8 = 8,
    x9 = 9,
    x10 = 10,
    x11 = 11,
    x12 = 12,
    x13 = 13,
    x14 = 14,
    x15 = 15,
    x16 = 16,
    x17 = 17,
    x18 = 18,
    x19 = 19,
    x20 = 20,
    x21 = 21,
    x22 = 22,
    x23 = 23,
    x24 = 24,
    x25 = 25,
    x26 = 26,
    x27 = 27,
    x28 = 28,
    x29 = 29, // 帧指针
    x30 = 30, // 返回地址
    zr = 31,
    sp = 32,

    // 指令里的 5 位编号
    pub fn n(self: Reg) u32 {
        return if (self == .sp) 31 else self as u32;
    }
};

// v0 … v31（标量浮点用低位：s / d / h）
pub const Vreg = enum(u8) {
    v0 = 0,
    v1 = 1,
    v2 = 2,
    v3 = 3,
    v4 = 4,
    v5 = 5,
    v6 = 6,
    v7 = 7,
    v8 = 8,
    v9 = 9,
    v10 = 10,
    v11 = 11,
    v12 = 12,
    v13 = 13,
    v14 = 14,
    v15 = 15,
    v16 = 16,
    v17 = 17,
    v18 = 18,
    v19 = 19,
    v20 = 20,
    v21 = 21,
    v22 = 22,
    v23 = 23,
    v24 = 24,
    v25 = 25,
    v26 = 26,
    v27 = 27,
    v28 = 28,
    v29 = 29,
    v30 = 30,
    v31 = 31,

    pub fn n(self: Vreg) u32 {
        return self as u32;
    }
};

// 通用寄存器的宽度：w 是 32 位，x 是 64 位（指令的 sf 位）
pub const Size = enum(u8) {
    w = 0,
    x = 1,

    fn sf(self: Size) u32 {
        return (self as u32) << 31;
    }

    fn bits(self: Size) u32 {
        return if (self == .x) 64 else 32;
    }
};

// 标量浮点的类型（指令的 type 字段）：s 单精度、d 双精度、h 半精度
pub const Fp = enum(u8) {
    s = 0,
    d = 1,
    h = 3,

    fn ty(self: Fp) u32 {
        return (self as u32) << 22;
    }
};

// 条件码（B.cond、CSEL 这些的 4 位）
pub const Cond = enum(u8) {
    eq = 0,
    ne = 1,
    hs = 2, // 无符号大于等于（进位）
    lo = 3, // 无符号小于
    mi = 4,
    pl = 5,
    vs = 6,
    vc = 7,
    hi = 8, // 无符号大于
    ls = 9,
    ge = 10, // 有符号
    lt = 11,
    gt = 12,
    le = 13,
    al = 14,

    pub fn invert(self: Cond) Cond {
        return ((self as u8) ^ 1) as Cond;
    }
};

// 读写内存的宽度（字节）
pub const Width = enum(u8) {
    b = 0, // 1 字节
    h = 1,
    w = 2,
    x = 3, // 8 字节

    pub fn of(bytes: u32) Width {
        return switch (bytes) {
            1 => .b,
            2 => .h,
            4 => .w,
            else => .x,
        };
    }

    fn scale(self: Width) u32 {
        return self as u32;
    }
};

// 浮点取整的方式（frintn 就近偶、p 向上、m 向下、z 向零、a 就近远离零、x 当前方式带不精确、i 当前方式）
pub const Round = enum(u8) { n = 0, p = 1, m = 2, z = 3, a = 4, x = 6, i = 7 };

// 移位寄存器操作数的移位
pub const Shift = enum(u8) { lsl = 0, lsr = 1, asr = 2, ror = 3 };

// LDP / STP、带写回的单个读写的寻址：偏移、先加再访问（写回）、访问后再加（写回）
pub const Index = enum(u8) { offset, pre, post };

// 重定位的种类和各架构共用（basalt.mc.machine）：AArch64 用 call26、jump26、page21、lo12_add、lo12_ldst、abs64
pub import basalt.mc.machine.{Reloc, RelocKind};

pub const Label = u32;
const FixKind = enum { b26, b19, b14, adr21 };
const Fixup = struct { at: u32, label: Label, kind: FixKind };
const Diff = struct { at: u32, label: Label, base: Label }; // 跳转表的一项：label - base（32 位）

pub const Asm = struct {
    bound_at: u32 = 0xffffffff, // 最后一个标签绑在哪
    code: ArenaList(u8),
    labels: ArenaList(?u32),
    fixups: ArenaList(Fixup),
    diffs: ArenaList(Diff),
    relocs: ArenaList(Reloc),

    pub fn init(arena: *mem.Arena) Asm {
        return .{ .code = arena.list(u8), .labels = arena.list(?u32), .fixups = arena.list(Fixup), .diffs = arena.list(Diff), .relocs = arena.list(Reloc) };
    }

    pub fn pos(self: *const Asm) u32 {
        return self.code.len() as u32;
    }

    pub fn bytes(self: *const Asm) []u8 {
        return self.code.items();
    }

    // 一条指令
    pub fn emit(self: *Asm, word: u32) void {
        self.code.append_int(u32, word, .little);
    }

    // ------------------------------------------------------------ 标签

    pub fn label(self: *Asm) Label {
        self.labels.push(null);
        return (self.labels.len() - 1) as u32;
    }

    pub fn bind(self: *Asm, l: Label) void {
        self.labels.items()[l] = self.pos();
        self.bound_at = self.pos();
    }

    // 所有标签都绑定以后回填跳转；有没绑定的、跳不到的是后端的错
    pub fn finish(self: *Asm) !void {
        for f in self.fixups.items() {
            const target = self.labels.items()[f.label] ?? return error.unbound_label;
            const rel = (target as i64) - (f.at as i64);
            const p = self.code.items().ptr + f.at;
            var w = mem.read(u32, p, .little);
            switch (f.kind) {
                .b26 => {
                    if (rel < -(1 << 27) or rel >= (1 << 27)) return error.branch_range;
                    w |= #trunc(u32, #bit_cast(u64, rel >> 2)) & 0x3ffffff;
                },
                .b19 => {
                    if (rel < -(1 << 20) or rel >= (1 << 20)) return error.branch_range;
                    w |= (#trunc(u32, #bit_cast(u64, rel >> 2)) & 0x7ffff) << 5;
                },
                .b14 => {
                    if (rel < -(1 << 15) or rel >= (1 << 15)) return error.branch_range;
                    w |= (#trunc(u32, #bit_cast(u64, rel >> 2)) & 0x3fff) << 5;
                },
                .adr21 => {
                    if (rel < -(1 << 20) or rel >= (1 << 20)) return error.branch_range;
                    const v = #trunc(u32, #bit_cast(u64, rel)) & 0x1fffff;
                    w |= ((v & 3) << 29) | ((v >> 2) << 5);
                },
            }
            mem.write(u32, p, w, .little);
        }
        for d in self.diffs.items() {
            const target = self.labels.items()[d.label] ?? return error.unbound_label;
            const base = self.labels.items()[d.base] ?? return error.unbound_label;
            mem.write(u32, self.code.items().ptr + d.at, #trunc(u32, #bit_cast(u64, (target as i64) - (base as i64))), .little);
        }
    }

    fn fix(self: *Asm, l: Label, kind: FixKind, word: u32) void {
        self.fixups.push(.{ .at = self.pos(), .label = l, .kind });
        self.emit(word);
    }

    // 跳转表的一项（放在机器码里）：label - base 的 32 位
    pub fn label_diff(self: *Asm, l: Label, base: Label) void {
        self.diffs.push(.{ .at = self.pos(), .label = l, .base });
        self.emit(0);
    }

    // 补到 n 字节对齐（机器码里放的数据）：补 brk #0
    pub fn align_code(self: *Asm, n: u32) void {
        while (self.pos() % n != 0) self.brk(0);
    }

    // ------------------------------------------------------------ 传送和立即数

    // mov rd, rm（ORR rd, zr, rm；有 sp 的一边改成 ADD #0）
    pub fn mov_rr(self: *Asm, sz: Size, rd: Reg, rm: Reg) void {
        if (rd == .sp or rm == .sp) return self.add_ri(sz, rd, rm, 0);
        self.emit(sz.sf() | 0x2A000000 | (rm.n() << 16) | (31 << 5) | rd.n());
    }

    pub fn movz(self: *Asm, sz: Size, rd: Reg, imm16: u16, hw: u32) void {
        self.emit(sz.sf() | 0x52800000 | (hw << 21) | ((imm16 as u32) << 5) | rd.n());
    }

    pub fn movn(self: *Asm, sz: Size, rd: Reg, imm16: u16, hw: u32) void {
        self.emit(sz.sf() | 0x12800000 | (hw << 21) | ((imm16 as u32) << 5) | rd.n());
    }

    pub fn movk(self: *Asm, sz: Size, rd: Reg, imm16: u16, hw: u32) void {
        self.emit(sz.sf() | 0x72800000 | (hw << 21) | ((imm16 as u32) << 5) | rd.n());
    }

    // 任意立即数放进 rd：一条能放下的（MOVZ、MOVN、ORR 逻辑立即数）用一条，不然 MOVZ / MOVN 再补 MOVK（挑要补的少的那个）
    pub fn mov_imm(self: *Asm, sz: Size, rd: Reg, value: u64) void {
        const halves = sz.bits() / 16;
        const v = if (sz == .x) value else value & 0xffffffff;
        var zeros: u32 = 0;
        var ones: u32 = 0;
        for i in [0..halves) {
            const h = (v >> ((i * 16) as u6)) & 0xffff;
            if (h == 0) zeros += 1;
            if (h == 0xffff) ones += 1;
        }
        if (zeros == halves) return self.movz(sz, rd, 0, 0);
        if (ones == halves) return self.movn(sz, rd, 0, 0);
        if (zeros < halves - 1 and ones < halves - 1) {
            if (logical_imm(v, sz)) |enc| {
                return self.emit(sz.sf() | 0x32000000 | (enc << 10) | (31 << 5) | rd.n()); // orr rd, zr, #imm
            }
        }
        const inverted = ones > zeros;
        var first = true;
        for i in [0..halves) {
            const h = #trunc(u16, (v >> ((i * 16) as u6)) & 0xffff);
            const skip: u16 = if (inverted) 0xffff else 0;
            if (h == skip) continue;
            if (first) {
                if (inverted) self.movn(sz, rd, ~h, i) else self.movz(sz, rd, h, i);
                first = false;
            } else {
                self.movk(sz, rd, h, i);
            }
        }
    }

    // ------------------------------------------------------------ 加减

    // add / sub rd, rn, rm{, shift #amount}；碰到 sp 用扩展寄存器的写法（UXTX / UXTW）
    pub fn add_rr(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg) void {
        self.addsub_rr(sz, 0x0B000000, rd, rn, rm, .lsl, 0);
    }

    pub fn sub_rr(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg) void {
        self.addsub_rr(sz, 0x4B000000, rd, rn, rm, .lsl, 0);
    }

    pub fn adds_rr(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg) void {
        self.addsub_rr(sz, 0x2B000000, rd, rn, rm, .lsl, 0);
    }

    pub fn subs_rr(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg) void {
        self.addsub_rr(sz, 0x6B000000, rd, rn, rm, .lsl, 0);
    }

    pub fn add_shifted(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg, shift: Shift, amount: u32) void {
        self.addsub_rr(sz, 0x0B000000, rd, rn, rm, shift, amount);
    }

    pub fn sub_shifted(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg, shift: Shift, amount: u32) void {
        self.addsub_rr(sz, 0x4B000000, rd, rn, rm, shift, amount);
    }

    // cmp rn, rm（SUBS zr, rn, rm）
    pub fn cmp_rr(self: *Asm, sz: Size, rn: Reg, rm: Reg) void {
        self.subs_rr(sz, .zr, rn, rm);
    }

    pub fn cmn_rr(self: *Asm, sz: Size, rn: Reg, rm: Reg) void {
        self.adds_rr(sz, .zr, rn, rm);
    }

    fn addsub_rr(self: *Asm, sz: Size, op: u32, rd: Reg, rn: Reg, rm: Reg, shift: Shift, amount: u32) void {
        if ((rd == .sp or rn == .sp) and shift == .lsl and amount <= 4) {
            const option: u32 = if (sz == .x) 3 else 2; // UXTX / UXTW
            return self.emit(sz.sf() | op | 0x00200000 | (rm.n() << 16) | (option << 13) | (amount << 10) | (rn.n() << 5) | rd.n());
        }
        self.emit(sz.sf() | op | ((shift as u32) << 22) | (rm.n() << 16) | (amount << 10) | (rn.n() << 5) | rd.n());
    }

    // add / sub rd, rn, #imm：0..4095，或者 4096 的倍数到 0xfff000（LSL #12）；放不下是 false（调用方先放进寄存器）
    pub fn add_imm(self: *Asm, sz: Size, rd: Reg, rn: Reg, imm: u64) bool {
        return self.addsub_ri(sz, 0x11000000, rd, rn, imm);
    }

    pub fn sub_imm(self: *Asm, sz: Size, rd: Reg, rn: Reg, imm: u64) bool {
        return self.addsub_ri(sz, 0x51000000, rd, rn, imm);
    }

    pub fn adds_imm(self: *Asm, sz: Size, rd: Reg, rn: Reg, imm: u64) bool {
        return self.addsub_ri(sz, 0x31000000, rd, rn, imm);
    }

    pub fn subs_imm(self: *Asm, sz: Size, rd: Reg, rn: Reg, imm: u64) bool {
        return self.addsub_ri(sz, 0x71000000, rd, rn, imm);
    }

    pub fn cmp_imm(self: *Asm, sz: Size, rn: Reg, imm: u64) bool {
        return self.subs_imm(sz, .zr, rn, imm);
    }

    pub fn cmn_imm(self: *Asm, sz: Size, rn: Reg, imm: u64) bool {
        return self.adds_imm(sz, .zr, rn, imm);
    }

    // 后端知道放得下时用（栈帧的调整、加 0 当 mov）：放不下是后端的错
    pub fn add_ri(self: *Asm, sz: Size, rd: Reg, rn: Reg, imm: u64) void {
        if (!self.add_imm(sz, rd, rn, imm)) #panic("a64: add immediate out of range");
    }

    pub fn sub_ri(self: *Asm, sz: Size, rd: Reg, rn: Reg, imm: u64) void {
        if (!self.sub_imm(sz, rd, rn, imm)) #panic("a64: sub immediate out of range");
    }

    fn addsub_ri(self: *Asm, sz: Size, op: u32, rd: Reg, rn: Reg, imm: u64) bool {
        if (imm < 4096) {
            self.emit(sz.sf() | op | ((imm as u32) << 10) | (rn.n() << 5) | rd.n());
            return true;
        }
        if (imm & 0xfff == 0 and imm < (1 << 24)) {
            self.emit(sz.sf() | op | (1 << 22) | (((imm >> 12) as u32) << 10) | (rn.n() << 5) | rd.n());
            return true;
        }
        return false;
    }

    // neg rd, rm（SUB rd, zr, rm）
    pub fn neg(self: *Asm, sz: Size, rd: Reg, rm: Reg) void {
        self.sub_rr(sz, rd, .zr, rm);
    }

    // 带进位的加减（128 位整数的高半）：adc / adcs / sbc / sbcs rd, rn, rm
    pub fn adc(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg) void {
        self.emit(sz.sf() | 0x1A000000 | (rm.n() << 16) | (rn.n() << 5) | rd.n());
    }

    pub fn adcs(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg) void {
        self.emit(sz.sf() | 0x3A000000 | (rm.n() << 16) | (rn.n() << 5) | rd.n());
    }

    pub fn sbc(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg) void {
        self.emit(sz.sf() | 0x5A000000 | (rm.n() << 16) | (rn.n() << 5) | rd.n());
    }

    pub fn sbcs(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg) void {
        self.emit(sz.sf() | 0x7A000000 | (rm.n() << 16) | (rn.n() << 5) | rd.n());
    }

    // ------------------------------------------------------------ 逻辑

    pub fn and_rr(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg) void {
        self.logic_rr(sz, 0x0A000000, rd, rn, rm, .lsl, 0);
    }

    pub fn orr_rr(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg) void {
        self.logic_rr(sz, 0x2A000000, rd, rn, rm, .lsl, 0);
    }

    pub fn eor_rr(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg) void {
        self.logic_rr(sz, 0x4A000000, rd, rn, rm, .lsl, 0);
    }

    pub fn ands_rr(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg) void {
        self.logic_rr(sz, 0x6A000000, rd, rn, rm, .lsl, 0);
    }

    pub fn bic_rr(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg) void {
        self.logic_rr(sz, 0x0A200000, rd, rn, rm, .lsl, 0);
    }

    pub fn orn_rr(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg) void {
        self.logic_rr(sz, 0x2A200000, rd, rn, rm, .lsl, 0);
    }

    // mvn rd, rm（ORN rd, zr, rm）
    pub fn mvn(self: *Asm, sz: Size, rd: Reg, rm: Reg) void {
        self.orn_rr(sz, rd, .zr, rm);
    }

    // tst rn, rm（ANDS zr, rn, rm）
    pub fn tst_rr(self: *Asm, sz: Size, rn: Reg, rm: Reg) void {
        self.ands_rr(sz, .zr, rn, rm);
    }

    fn logic_rr(self: *Asm, sz: Size, op: u32, rd: Reg, rn: Reg, rm: Reg, shift: Shift, amount: u32) void {
        self.emit(sz.sf() | op | ((shift as u32) << 22) | (rm.n() << 16) | (amount << 10) | (rn.n() << 5) | rd.n());
    }

    // and / orr / eor / ands rd, rn, #imm（逻辑立即数）：放不下是 false
    pub fn and_imm(self: *Asm, sz: Size, rd: Reg, rn: Reg, imm: u64) bool {
        return self.logic_ri(sz, 0x12000000, rd, rn, imm);
    }

    pub fn orr_imm(self: *Asm, sz: Size, rd: Reg, rn: Reg, imm: u64) bool {
        return self.logic_ri(sz, 0x32000000, rd, rn, imm);
    }

    pub fn eor_imm(self: *Asm, sz: Size, rd: Reg, rn: Reg, imm: u64) bool {
        return self.logic_ri(sz, 0x52000000, rd, rn, imm);
    }

    pub fn ands_imm(self: *Asm, sz: Size, rd: Reg, rn: Reg, imm: u64) bool {
        return self.logic_ri(sz, 0x72000000, rd, rn, imm);
    }

    pub fn tst_imm(self: *Asm, sz: Size, rn: Reg, imm: u64) bool {
        return self.ands_imm(sz, .zr, rn, imm);
    }

    fn logic_ri(self: *Asm, sz: Size, op: u32, rd: Reg, rn: Reg, imm: u64) bool {
        const enc = logical_imm(imm, sz) ?? return false;
        self.emit(sz.sf() | op | (enc << 10) | (rn.n() << 5) | rd.n());
        return true;
    }

    // ------------------------------------------------------------ 移位、扩展、位段

    // 按寄存器的移位（LSLV / LSRV / ASRV / RORV）
    pub fn shift_rr(self: *Asm, sz: Size, s: Shift, rd: Reg, rn: Reg, rm: Reg) void {
        self.emit(sz.sf() | 0x1AC02000 | ((s as u32) << 10) | (rm.n() << 16) | (rn.n() << 5) | rd.n());
    }

    // 按立即数的移位：LSL 是 UBFM、LSR 是 UBFM、ASR 是 SBFM、ROR 是 EXTR
    pub fn shift_ri(self: *Asm, sz: Size, s: Shift, rd: Reg, rn: Reg, amount: u32) void {
        const bits = sz.bits();
        const a = amount & (bits - 1);
        switch (s) {
            .lsl => self.ubfm(sz, rd, rn, (bits - a) & (bits - 1), bits - 1 - a),
            .lsr => self.ubfm(sz, rd, rn, a, bits - 1),
            .asr => self.sbfm(sz, rd, rn, a, bits - 1),
            .ror => self.emit(sz.sf() | 0x13800000 | ((sz as u32) << 22) | (rn.n() << 16) | (a << 10) | (rn.n() << 5) | rd.n()),
        }
    }

    pub fn ubfm(self: *Asm, sz: Size, rd: Reg, rn: Reg, immr: u32, imms: u32) void {
        self.emit(sz.sf() | 0x53000000 | ((sz as u32) << 22) | (immr << 16) | (imms << 10) | (rn.n() << 5) | rd.n());
    }

    pub fn sbfm(self: *Asm, sz: Size, rd: Reg, rn: Reg, immr: u32, imms: u32) void {
        self.emit(sz.sf() | 0x13000000 | ((sz as u32) << 22) | (immr << 16) | (imms << 10) | (rn.n() << 5) | rd.n());
    }

    pub fn bfm(self: *Asm, sz: Size, rd: Reg, rn: Reg, immr: u32, imms: u32) void {
        self.emit(sz.sf() | 0x33000000 | ((sz as u32) << 22) | (immr << 16) | (imms << 10) | (rn.n() << 5) | rd.n());
    }

    // 低 from 位按有符号扩展到 sz（sxtb / sxth / sxtw）
    pub fn sext(self: *Asm, sz: Size, rd: Reg, rn: Reg, from: Width) void {
        self.sbfm(sz, rd, rn, 0, (8 << from.scale()) - 1);
    }

    // 低 from 位按无符号扩展（uxtb / uxth；32 位的是 mov wd, wn）
    pub fn zext(self: *Asm, rd: Reg, rn: Reg, from: Width) void {
        if (from == .w) return self.mov_rr(.w, rd, rn);
        self.ubfm(.w, rd, rn, 0, (8 << from.scale()) - 1);
    }

    // ubfx rd, rn, #lsb, #width / sbfx
    pub fn ubfx(self: *Asm, sz: Size, rd: Reg, rn: Reg, lsb: u32, width: u32) void {
        self.ubfm(sz, rd, rn, lsb, lsb + width - 1);
    }

    pub fn sbfx(self: *Asm, sz: Size, rd: Reg, rn: Reg, lsb: u32, width: u32) void {
        self.sbfm(sz, rd, rn, lsb, lsb + width - 1);
    }

    // bfi rd, rn, #lsb, #width：rn 的低 width 位放进 rd 的 lsb 起
    pub fn bfi(self: *Asm, sz: Size, rd: Reg, rn: Reg, lsb: u32, width: u32) void {
        const bits = sz.bits();
        self.bfm(sz, rd, rn, (bits - lsb) & (bits - 1), width - 1);
    }

    // ------------------------------------------------------------ 乘除、位运算

    pub fn madd(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg, ra: Reg) void {
        self.emit(sz.sf() | 0x1B000000 | (rm.n() << 16) | (ra.n() << 10) | (rn.n() << 5) | rd.n());
    }

    pub fn msub(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg, ra: Reg) void {
        self.emit(sz.sf() | 0x1B008000 | (rm.n() << 16) | (ra.n() << 10) | (rn.n() << 5) | rd.n());
    }

    pub fn mul(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg) void {
        self.madd(sz, rd, rn, rm, .zr);
    }

    // 64 × 64 的高 64 位
    pub fn smulh(self: *Asm, rd: Reg, rn: Reg, rm: Reg) void {
        self.emit(0x9B407C00 | (rm.n() << 16) | (rn.n() << 5) | rd.n());
    }

    pub fn umulh(self: *Asm, rd: Reg, rn: Reg, rm: Reg) void {
        self.emit(0x9BC07C00 | (rm.n() << 16) | (rn.n() << 5) | rd.n());
    }

    // 32 × 32 → 64（smull / umull：SMADDL / UMADDL 加 zr）
    pub fn smull(self: *Asm, rd: Reg, rn: Reg, rm: Reg) void {
        self.emit(0x9B207C00 | (rm.n() << 16) | (rn.n() << 5) | rd.n());
    }

    pub fn umull(self: *Asm, rd: Reg, rn: Reg, rm: Reg) void {
        self.emit(0x9BA07C00 | (rm.n() << 16) | (rn.n() << 5) | rd.n());
    }

    pub fn sdiv(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg) void {
        self.emit(sz.sf() | 0x1AC00C00 | (rm.n() << 16) | (rn.n() << 5) | rd.n());
    }

    pub fn udiv(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg) void {
        self.emit(sz.sf() | 0x1AC00800 | (rm.n() << 16) | (rn.n() << 5) | rd.n());
    }

    pub fn clz(self: *Asm, sz: Size, rd: Reg, rn: Reg) void {
        self.emit(sz.sf() | 0x5AC01000 | (rn.n() << 5) | rd.n());
    }

    pub fn rbit(self: *Asm, sz: Size, rd: Reg, rn: Reg) void {
        self.emit(sz.sf() | 0x5AC00000 | (rn.n() << 5) | rd.n());
    }

    // 整个寄存器换字节序（rev wd / rev xd）；rev16 是每 16 位里换
    pub fn rev(self: *Asm, sz: Size, rd: Reg, rn: Reg) void {
        self.emit((if (sz == .x) 0xDAC00C00 else 0x5AC00800) | (rn.n() << 5) | rd.n());
    }

    pub fn rev16(self: *Asm, sz: Size, rd: Reg, rn: Reg) void {
        self.emit(sz.sf() | 0x5AC00400 | (rn.n() << 5) | rd.n());
    }

    // ------------------------------------------------------------ 条件选择

    pub fn csel(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg, c: Cond) void {
        self.emit(sz.sf() | 0x1A800000 | (rm.n() << 16) | ((c as u32) << 12) | (rn.n() << 5) | rd.n());
    }

    pub fn csinc(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg, c: Cond) void {
        self.emit(sz.sf() | 0x1A800400 | (rm.n() << 16) | ((c as u32) << 12) | (rn.n() << 5) | rd.n());
    }

    pub fn csinv(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg, c: Cond) void {
        self.emit(sz.sf() | 0x5A800000 | (rm.n() << 16) | ((c as u32) << 12) | (rn.n() << 5) | rd.n());
    }

    pub fn csneg(self: *Asm, sz: Size, rd: Reg, rn: Reg, rm: Reg, c: Cond) void {
        self.emit(sz.sf() | 0x5A800400 | (rm.n() << 16) | ((c as u32) << 12) | (rn.n() << 5) | rd.n());
    }

    // cset rd, c：条件成立是 1（CSINC rd, zr, zr, !c）；csetm 是全 1
    pub fn cset(self: *Asm, sz: Size, rd: Reg, c: Cond) void {
        self.csinc(sz, rd, .zr, .zr, c.invert());
    }

    pub fn csetm(self: *Asm, sz: Size, rd: Reg, c: Cond) void {
        self.csinv(sz, rd, .zr, .zr, c.invert());
    }

    // ------------------------------------------------------------ 跳转和调用

    pub fn b(self: *Asm, l: Label) void {
        self.fix(l, .b26, 0x14000000);
    }

    pub fn b_cond(self: *Asm, c: Cond, l: Label) void {
        self.fix(l, .b19, 0x54000000 | (c as u32));
    }

    pub fn cbz(self: *Asm, sz: Size, rt: Reg, l: Label) void {
        self.fix(l, .b19, sz.sf() | 0x34000000 | rt.n());
    }

    pub fn cbnz(self: *Asm, sz: Size, rt: Reg, l: Label) void {
        self.fix(l, .b19, sz.sf() | 0x35000000 | rt.n());
    }

    // tbz / tbnz rt, #bit：第 bit 位是 0 / 1 时跳（±32 KiB）
    pub fn tbz(self: *Asm, rt: Reg, bit: u32, l: Label) void {
        self.fix(l, .b14, 0x36000000 | ((bit >> 5) << 31) | ((bit & 31) << 19) | rt.n());
    }

    pub fn tbnz(self: *Asm, rt: Reg, bit: u32, l: Label) void {
        self.fix(l, .b14, 0x37000000 | ((bit >> 5) << 31) | ((bit & 31) << 19) | rt.n());
    }

    // bl 符号（重定位 call26）；b 符号是尾调用（jump26）
    pub fn bl_symbol(self: *Asm, symbol: u32) void {
        self.relocs.push(.{ .offset = self.pos(), .symbol, .kind = .call26, .addend = 0 });
        self.emit(0x94000000);
    }

    pub fn b_symbol(self: *Asm, symbol: u32) void {
        self.relocs.push(.{ .offset = self.pos(), .symbol, .kind = .jump26, .addend = 0 });
        self.emit(0x14000000);
    }

    pub fn br(self: *Asm, rn: Reg) void {
        self.emit(0xD61F0000 | (rn.n() << 5));
    }

    pub fn blr(self: *Asm, rn: Reg) void {
        self.emit(0xD63F0000 | (rn.n() << 5));
    }

    pub fn ret(self: *Asm) void {
        self.emit(0xD65F03C0);
    }

    // adr rd, 标签（±1 MiB）
    pub fn adr(self: *Asm, rd: Reg, l: Label) void {
        self.fix(l, .adr21, 0x10000000 | rd.n());
    }

    // 符号的地址：adrp rd, 符号的页；add rd, rd, :lo12:符号
    pub fn adrp_symbol(self: *Asm, rd: Reg, symbol: u32, addend: i64) void {
        self.relocs.push(.{ .offset = self.pos(), .symbol, .kind = .page21, .addend });
        self.emit(0x90000000 | rd.n());
    }

    pub fn add_lo12(self: *Asm, rd: Reg, rn: Reg, symbol: u32, addend: i64) void {
        self.relocs.push(.{ .offset = self.pos(), .symbol, .kind = .lo12_add, .addend });
        self.emit(0x91000000 | (rn.n() << 5) | rd.n());
    }

    pub fn address_of(self: *Asm, rd: Reg, symbol: u32, addend: i64) void {
        self.adrp_symbol(rd, symbol, addend);
        self.add_lo12(rd, rd, symbol, addend);
    }

    pub fn nop(self: *Asm) void {
        self.emit(0xD503201F);
    }

    pub fn brk(self: *Asm, imm16: u16) void {
        self.emit(0xD4200000 | ((imm16 as u32) << 5));
    }

    pub fn svc(self: *Asm, imm16: u16) void {
        self.emit(0xD4000001 | ((imm16 as u32) << 5));
    }

    // dmb ish（内存栅栏）
    pub fn dmb_ish(self: *Asm) void {
        self.emit(0xD5033BBF);
    }

    // 原子的读写（armv8.0 没有 LSE：读改写用独占的一对）。size 是 0～3（1、2、4、8 字节），w 寄存器放不到 8 字节的
    // ldar / stlr：读带 acquire、写带 release（ARMv8 上这两条就是顺序一致的）；ldaxr / stlxr：独占读、独占写（rs 是 0 才写成了）
    pub fn ldar(self: *Asm, size: u32, rt: Reg, rn: Reg) void {
        self.emit(0x08DFFC00 | (size << 30) | (rn.n() << 5) | rt.n());
    }

    pub fn stlr(self: *Asm, size: u32, rt: Reg, rn: Reg) void {
        self.emit(0x089FFC00 | (size << 30) | (rn.n() << 5) | rt.n());
    }

    pub fn ldaxr(self: *Asm, size: u32, rt: Reg, rn: Reg) void {
        self.emit(0x085FFC00 | (size << 30) | (rn.n() << 5) | rt.n());
    }

    pub fn stlxr(self: *Asm, size: u32, rs: Reg, rt: Reg, rn: Reg) void {
        self.emit(0x0800FC00 | (size << 30) | (rs.n() << 16) | (rn.n() << 5) | rt.n());
    }

    // clrex：放掉独占的标记（cmpxchg 比较不等时）；yield：自旋的提示
    pub fn clrex(self: *Asm) void {
        self.emit(0xD5033F5F);
    }

    pub fn yield(self: *Asm) void {
        self.emit(0xD503203F);
    }

    // mrs rt, tpidr_el0（线程指针）
    pub fn read_tp(self: *Asm, rt: Reg) void {
        self.emit(0xD53BD040 | rt.n());
    }

    // 线程局部变量的地址，local-exec（程序静态链接，同 x64 和 LLVM 的 PIE）：tpidr_el0 加上它在 TLS 块里的偏移
    // （add rd, rd, #高 12 位, lsl #12；add rd, rd, #低 12 位：链接器填）
    pub fn tls_le(self: *Asm, rd: Reg, symbol: u32) void {
        self.read_tp(rd);
        self.relocs.push(.{ .offset = self.pos(), .symbol, .kind = .tprel_hi12, .addend = 0 });
        self.emit(0x91400000 | (rd.n() << 5) | rd.n());
        self.relocs.push(.{ .offset = self.pos(), .symbol, .kind = .tprel_lo12, .addend = 0 });
        self.emit(0x91000000 | (rd.n() << 5) | rd.n());
    }

    // ------------------------------------------------------------ 读写内存

    // 读 w 宽的整数到 rt（无符号扩展；8 字节的整个读）。偏移按宽度对齐、0 .. 4095 * 宽度的用无符号偏移，
    // -256 .. 255 的用不缩放的（LDUR）；都放不下是 false（调用方把地址算进寄存器）
    pub fn load(self: *Asm, w: Width, rt: Reg, base: Reg, off: i64) bool {
        return self.ldst(w.scale(), 1, 0, rt.n(), base, off);
    }

    // 读 w 宽的有符号整数，扩展到 to（ldrsb / ldrsh / ldrsw）
    pub fn load_signed(self: *Asm, w: Width, to: Size, rt: Reg, base: Reg, off: i64) bool {
        return self.ldst(w.scale(), if (to == .x) 2 else 3, 0, rt.n(), base, off);
    }

    pub fn store(self: *Asm, w: Width, rt: Reg, base: Reg, off: i64) bool {
        return self.ldst(w.scale(), 0, 0, rt.n(), base, off);
    }

    // 浮点寄存器：s / d 是 4 / 8 字节，q 的 16 字节用 load_q
    pub fn fload(self: *Asm, f: Fp, vt: Vreg, base: Reg, off: i64) bool {
        return self.ldst(fp_scale(f), 1, 0x04000000, vt.n(), base, off);
    }

    pub fn fstore(self: *Asm, f: Fp, vt: Vreg, base: Reg, off: i64) bool {
        return self.ldst(fp_scale(f), 0, 0x04000000, vt.n(), base, off);
    }

    pub fn load_q(self: *Asm, vt: Vreg, base: Reg, off: i64) bool {
        return self.ldst_q(1, vt, base, off);
    }

    pub fn store_q(self: *Asm, vt: Vreg, base: Reg, off: i64) bool {
        return self.ldst_q(0, vt, base, off);
    }

    // size 是 log2(字节数)，opc 是 00 写、01 读、10 / 11 有符号读，v 是浮点的位
    fn ldst(self: *Asm, size: u32, opc: u32, v: u32, rt: u32, base: Reg, off: i64) bool {
        const unit = (1 as i64) << (size as u6);
        if (off >= 0 and off % unit == 0 and off / unit < 4096) {
            self.emit(0x39000000 | (size << 30) | v | (opc << 22) | (((off / unit) as u32) << 10) | (base.n() << 5) | rt);
            return true;
        }
        if (off >= -256 and off < 256) {
            self.emit(0x38000000 | (size << 30) | v | (opc << 22) | ((#trunc(u32, #bit_cast(u64, off)) & 0x1ff) << 12) | (base.n() << 5) | rt);
            return true;
        }
        return false;
    }

    fn ldst_q(self: *Asm, load_bit: u32, vt: Vreg, base: Reg, off: i64) bool {
        const opc = 2 | load_bit; // size 00、opc 1x 是 128 位
        if (off >= 0 and off % 16 == 0 and off / 16 < 4096) {
            self.emit(0x3D000000 | (opc << 22) | (((off / 16) as u32) << 10) | (base.n() << 5) | vt.n());
            return true;
        }
        if (off >= -256 and off < 256) {
            self.emit(0x3C000000 | (opc << 22) | ((#trunc(u32, #bit_cast(u64, off)) & 0x1ff) << 12) | (base.n() << 5) | vt.n());
            return true;
        }
        return false;
    }

    // 地址是 base + index << (宽度的 log2，scaled 时)：ldr rt, [base, index{, lsl #s}]
    pub fn load_indexed(self: *Asm, w: Width, rt: Reg, base: Reg, index: Reg, scaled: bool) void {
        self.ldst_reg(w.scale(), 1, 0, rt.n(), base, index, scaled);
    }

    pub fn store_indexed(self: *Asm, w: Width, rt: Reg, base: Reg, index: Reg, scaled: bool) void {
        self.ldst_reg(w.scale(), 0, 0, rt.n(), base, index, scaled);
    }

    fn ldst_reg(self: *Asm, size: u32, opc: u32, v: u32, rt: u32, base: Reg, index: Reg, scaled: bool) void {
        const s: u32 = if (scaled) 1 else 0;
        self.emit(0x38206800 | (size << 30) | v | (opc << 22) | (index.n() << 16) | (s << 12) | (base.n() << 5) | rt);
    }

    // 读写一个带写回的 8 字节：str x, [sp, #-16]! 这样（pre），ldr x, [sp], #16（post）
    pub fn store_pre(self: *Asm, rt: Reg, base: Reg, off: i32) void {
        self.emit(0xF8000C00 | ((#trunc(u32, #bit_cast(u64, off as i64)) & 0x1ff) << 12) | (base.n() << 5) | rt.n());
    }

    pub fn load_post(self: *Asm, rt: Reg, base: Reg, off: i32) void {
        self.emit(0xF8400400 | ((#trunc(u32, #bit_cast(u64, off as i64)) & 0x1ff) << 12) | (base.n() << 5) | rt.n());
    }

    // stp / ldp 两个 8 字节（x）或两个 d：偏移是 8 的倍数，-512 .. 504
    pub fn stp(self: *Asm, rt: Reg, rt2: Reg, base: Reg, off: i32, idx: Index) void {
        self.pair(0xA8000000, idx, rt.n(), rt2.n(), base, off, 8);
    }

    pub fn ldp(self: *Asm, rt: Reg, rt2: Reg, base: Reg, off: i32, idx: Index) void {
        self.pair(0xA8400000, idx, rt.n(), rt2.n(), base, off, 8);
    }

    pub fn stp_d(self: *Asm, rt: Vreg, rt2: Vreg, base: Reg, off: i32, idx: Index) void {
        self.pair(0x6C000000, idx, rt.n(), rt2.n(), base, off, 8);
    }

    pub fn ldp_d(self: *Asm, rt: Vreg, rt2: Vreg, base: Reg, off: i32, idx: Index) void {
        self.pair(0x6C400000, idx, rt.n(), rt2.n(), base, off, 8);
    }

    fn pair(self: *Asm, op: u32, idx: Index, rt: u32, rt2: u32, base: Reg, off: i32, unit: i32) void {
        const mode: u32 = switch (idx) {
            .post => 1,
            .offset => 2,
            .pre => 3,
        };
        const imm7 = #trunc(u32, #bit_cast(u64, (off / unit) as i64)) & 0x7f;
        self.emit(op | (mode << 23) | (imm7 << 15) | (rt2 << 10) | (base.n() << 5) | rt);
    }

    // ------------------------------------------------------------ 标量浮点

    pub fn fmov(self: *Asm, f: Fp, vd: Vreg, vn: Vreg) void {
        self.emit(0x1E204000 | f.ty() | (vn.n() << 5) | vd.n());
    }

    pub fn fadd(self: *Asm, f: Fp, vd: Vreg, vn: Vreg, vm: Vreg) void {
        self.fp2(f, 0x1E202800, vd, vn, vm);
    }

    pub fn fsub(self: *Asm, f: Fp, vd: Vreg, vn: Vreg, vm: Vreg) void {
        self.fp2(f, 0x1E203800, vd, vn, vm);
    }

    pub fn fmul(self: *Asm, f: Fp, vd: Vreg, vn: Vreg, vm: Vreg) void {
        self.fp2(f, 0x1E200800, vd, vn, vm);
    }

    pub fn fdiv(self: *Asm, f: Fp, vd: Vreg, vn: Vreg, vm: Vreg) void {
        self.fp2(f, 0x1E201800, vd, vn, vm);
    }

    pub fn fmax(self: *Asm, f: Fp, vd: Vreg, vn: Vreg, vm: Vreg) void {
        self.fp2(f, 0x1E204800, vd, vn, vm);
    }

    pub fn fmin(self: *Asm, f: Fp, vd: Vreg, vn: Vreg, vm: Vreg) void {
        self.fp2(f, 0x1E205800, vd, vn, vm);
    }

    pub fn fmaxnm(self: *Asm, f: Fp, vd: Vreg, vn: Vreg, vm: Vreg) void {
        self.fp2(f, 0x1E206800, vd, vn, vm);
    }

    pub fn fminnm(self: *Asm, f: Fp, vd: Vreg, vn: Vreg, vm: Vreg) void {
        self.fp2(f, 0x1E207800, vd, vn, vm);
    }

    fn fp2(self: *Asm, f: Fp, op: u32, vd: Vreg, vn: Vreg, vm: Vreg) void {
        self.emit(op | f.ty() | (vm.n() << 16) | (vn.n() << 5) | vd.n());
    }

    pub fn fneg(self: *Asm, f: Fp, vd: Vreg, vn: Vreg) void {
        self.emit(0x1E214000 | f.ty() | (vn.n() << 5) | vd.n());
    }

    pub fn fabs(self: *Asm, f: Fp, vd: Vreg, vn: Vreg) void {
        self.emit(0x1E20C000 | f.ty() | (vn.n() << 5) | vd.n());
    }

    pub fn fsqrt(self: *Asm, f: Fp, vd: Vreg, vn: Vreg) void {
        self.emit(0x1E21C000 | f.ty() | (vn.n() << 5) | vd.n());
    }

    pub fn frint(self: *Asm, f: Fp, r: Round, vd: Vreg, vn: Vreg) void {
        self.emit(0x1E244000 | f.ty() | ((r as u32) << 15) | (vn.n() << 5) | vd.n());
    }

    // fma：vd = va + vn * vm（fmadd）；fmsub 是 va - vn * vm
    pub fn fmadd(self: *Asm, f: Fp, vd: Vreg, vn: Vreg, vm: Vreg, va: Vreg) void {
        self.emit(0x1F000000 | f.ty() | (vm.n() << 16) | (va.n() << 10) | (vn.n() << 5) | vd.n());
    }

    pub fn fmsub(self: *Asm, f: Fp, vd: Vreg, vn: Vreg, vm: Vreg, va: Vreg) void {
        self.emit(0x1F008000 | f.ty() | (vm.n() << 16) | (va.n() << 10) | (vn.n() << 5) | vd.n());
    }

    // 浮点的精度之间转换（fcvt）
    pub fn fcvt(self: *Asm, to: Fp, from: Fp, vd: Vreg, vn: Vreg) void {
        self.emit(0x1E224000 | from.ty() | ((to as u32) << 15) | (vn.n() << 5) | vd.n());
    }

    pub fn fcmp(self: *Asm, f: Fp, vn: Vreg, vm: Vreg) void {
        self.emit(0x1E202000 | f.ty() | (vm.n() << 16) | (vn.n() << 5));
    }

    // 和 0.0 比
    pub fn fcmp_zero(self: *Asm, f: Fp, vn: Vreg) void {
        self.emit(0x1E202008 | f.ty() | (vn.n() << 5));
    }

    pub fn fcsel(self: *Asm, f: Fp, vd: Vreg, vn: Vreg, vm: Vreg, c: Cond) void {
        self.emit(0x1E200C00 | f.ty() | (vm.n() << 16) | ((c as u32) << 12) | (vn.n() << 5) | vd.n());
    }

    // 整数转浮点（scvtf / ucvtf）
    pub fn scvtf(self: *Asm, f: Fp, from: Size, vd: Vreg, rn: Reg) void {
        self.emit(from.sf() | 0x1E220000 | f.ty() | (rn.n() << 5) | vd.n());
    }

    pub fn ucvtf(self: *Asm, f: Fp, from: Size, vd: Vreg, rn: Reg) void {
        self.emit(from.sf() | 0x1E230000 | f.ty() | (rn.n() << 5) | vd.n());
    }

    // 浮点转整数，向零取整（fcvtzs / fcvtzu）；越界的饱和
    pub fn fcvtzs(self: *Asm, to: Size, f: Fp, rd: Reg, vn: Vreg) void {
        self.emit(to.sf() | 0x1E380000 | f.ty() | (vn.n() << 5) | rd.n());
    }

    pub fn fcvtzu(self: *Asm, to: Size, f: Fp, rd: Reg, vn: Vreg) void {
        self.emit(to.sf() | 0x1E390000 | f.ty() | (vn.n() << 5) | rd.n());
    }

    // 位模式原样搬：通用寄存器 → 浮点（fmov s, w / fmov d, x），反过来是 fmov_to_gp
    pub fn fmov_from_gp(self: *Asm, f: Fp, vd: Vreg, rn: Reg) void {
        const sf: u32 = if (f == .d) 1 << 31 else 0;
        self.emit(sf | 0x1E270000 | f.ty() | (rn.n() << 5) | vd.n());
    }

    pub fn fmov_to_gp(self: *Asm, f: Fp, rd: Reg, vn: Vreg) void {
        const sf: u32 = if (f == .d) 1 << 31 else 0;
        self.emit(sf | 0x1E260000 | f.ty() | (vn.n() << 5) | rd.n());
    }
};

fn fp_scale(f: Fp) u32 {
    return switch (f) {
        .h => 1,
        .s => 2,
        .d => 3,
    };
}

// 逻辑立即数的 N:immr:imms（13 位）；放不进的（全 0、全 1、不是循环的一串 1）是 null。照 LLVM 的 processLogicalImmediate
pub fn logical_imm(value: u64, sz: Size) ?u32 {
    var imm = value;
    const reg_size = sz.bits();
    if (imm == 0 or imm == ~(0 as u64)) return null;
    if (reg_size == 32) {
        if (imm >> 32 != 0 or imm == 0xffffffff) return null;
        imm |= imm << 32; // 当 64 位的看，元素大小的查法一样
    }
    var size: u32 = 64;
    while (size > 2) {
        const half = size / 2;
        const mask = ((1 as u64) << (half as u6)) - 1;
        if ((imm & mask) != ((imm >> (half as u6)) & mask)) break;
        size = half;
    }
    const mask: u64 = ~(0 as u64) >> ((64 - size) as u6);
    imm &= mask;
    var i: u32 = 0;
    var cto: u32 = 0;
    if (shifted_mask(imm)) {
        i = #ctz(imm) as u32;
        cto = #ctz(~(imm >> (i as u6))) as u32;
    } else {
        imm |= ~mask;
        if (!shifted_mask(~imm)) return null;
        const clo = #clz(~imm) as u32;
        i = 64 - clo;
        cto = clo + (#ctz(~imm) as u32) - (64 - size);
    }
    const immr = (size - i) & (size - 1);
    var nimms: u64 = ~((size - 1) as u64) << 1;
    nimms |= (cto - 1) as u64;
    const n = (#trunc(u32, nimms >> 6) & 1) ^ 1;
    return (n << 12) | (immr << 6) | (#trunc(u32, nimms) & 0x3f);
}

// 连着的一串 1（可以不从第 0 位开始）
fn shifted_mask(v: u64) bool {
    if (v == 0) return false;
    const filled = (v - 1) | v; // 低位的 0 填成 1
    return (filled +% 1) & filled == 0;
}

test "a64 编码：标签的回填（b、b.cond、cbz、tbz、adr，往前、往后）" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    const top = a.label();
    const end = a.label();
    a.bind(top);
    a.b(end); // 0：往后 5 条
    a.b_cond(.ne, top); // 4：往前 1 条
    a.cbz(.x, .x3, end); // 8：往后 3 条
    a.tbnz(.x7, 33, top); // 12：往前 3 条
    a.adr(.x0, end); // 16：往后 4 字节
    a.bind(end);
    a.ret();
    try a.finish();
    const want = [_]u32{ 0x14000005, 0x54ffffe1, 0xb4000063, 0xb70fffa7, 0x10000020, 0xd65f03c0 };
    for w, i in want, [0..) {
        try #expect(mem.read(u32, a.bytes().ptr + i * 4, .little) == w);
    }
}

test "a64 编码：逻辑立即数放不下的" {
    try #expect(logical_imm(0, .x) == null);
    try #expect(logical_imm(0xffffffffffffffff, .x) == null);
    try #expect(logical_imm(0x12345678, .x) == null);
    try #expect(logical_imm(0xffffffff, .w) == null);
    try #expect(logical_imm(0x1_0000_0000, .w) == null);
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    try #expect(!a.and_imm(.x, .x0, .x1, 0x1234));
    try #expect(!a.add_imm(.x, .x0, .x1, 4097));
    try #expect(!a.load(.x, .x0, .x1, 4100)); // 不对齐、又超出 LDUR 的 -256 .. 255
    try #expect(a.bytes().len == 0);
}

// ---------------------------------------------------------------- 测试（期望的字节：同样的指令用 clang 汇编、llvm-objcopy 取出；tools/gen/a64_vectors.py 生成，别手改）

fn same(a: *const Asm, from: u32, want: []const u8) bool {
    return a.bytes()[from..] == want;
}

test "a64 编码：传送和立即数" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    a.mov_rr(.x, .x0, .x1);
    try #expect(same(&a, at, &.{ 0xe0, 0x03, 0x01, 0xaa })); // mov x0, x1
    at = a.pos();
    a.mov_rr(.w, .x3, .x30);
    try #expect(same(&a, at, &.{ 0xe3, 0x03, 0x1e, 0x2a })); // mov w3, w30
    at = a.pos();
    a.mov_rr(.x, .x29, .sp);
    try #expect(same(&a, at, &.{ 0xfd, 0x03, 0x00, 0x91 })); // mov x29, sp
    at = a.pos();
    a.mov_rr(.x, .sp, .x29);
    try #expect(same(&a, at, &.{ 0xbf, 0x03, 0x00, 0x91 })); // mov sp, x29
    at = a.pos();
    a.movz(.x, .x0, 0x1234, 1);
    try #expect(same(&a, at, &.{ 0x80, 0x46, 0xa2, 0xd2 })); // movz x0, #0x1234, lsl #16
    at = a.pos();
    a.movk(.x, .x5, 0xbeef, 3);
    try #expect(same(&a, at, &.{ 0xe5, 0xdd, 0xf7, 0xf2 })); // movk x5, #0xbeef, lsl #48
    at = a.pos();
    a.movn(.w, .x2, 7, 0);
    try #expect(same(&a, at, &.{ 0xe2, 0x00, 0x80, 0x12 })); // movn w2, #7
    at = a.pos();
    a.mov_imm(.x, .x0, 0);
    try #expect(same(&a, at, &.{ 0x00, 0x00, 0x80, 0xd2 })); // mov x0, #0
    at = a.pos();
    a.mov_imm(.x, .x1, 42);
    try #expect(same(&a, at, &.{ 0x41, 0x05, 0x80, 0xd2 })); // mov x1, #42
    at = a.pos();
    a.mov_imm(.x, .x2, 0xffffffffffffffff);
    try #expect(same(&a, at, &.{ 0x02, 0x00, 0x80, 0x92 })); // mov x2, #-1
    at = a.pos();
    a.mov_imm(.w, .x3, 0xfffffffe);
    try #expect(same(&a, at, &.{ 0x23, 0x00, 0x80, 0x12 })); // mov w3, #-2
    at = a.pos();
    a.mov_imm(.x, .x4, 0x10000);
    try #expect(same(&a, at, &.{ 0x24, 0x00, 0xa0, 0xd2 })); // mov x4, #0x10000
    at = a.pos();
    a.mov_imm(.x, .x5, 0xffffffffffff1234);
    try #expect(same(&a, at, &.{ 0x65, 0xb9, 0x9d, 0x92 })); // mov x5, #0xffffffffffff1234
    at = a.pos();
    a.mov_imm(.x, .x6, 0x5555555555555555);
    try #expect(same(&a, at, &.{ 0xe6, 0xf3, 0x00, 0xb2 })); // mov x6, #0x5555555555555555
    at = a.pos();
    a.mov_imm(.w, .x7, 0xff00ff00);
    try #expect(same(&a, at, &.{ 0xe7, 0x9f, 0x08, 0x32 })); // mov w7, #0xff00ff00
    at = a.pos();
    a.mov_imm(.x, .x8, 0x12345678);
    try #expect(same(&a, at, &.{ 0x08, 0xcf, 0x8a, 0xd2, 0x88, 0x46, 0xa2, 0xf2 })); // movz x8, #0x5678; movk x8, #0x1234, lsl #16
    at = a.pos();
    a.mov_imm(.x, .x9, 0x000f123456789abc);
    try #expect(same(&a, at, &.{ 0x89, 0x57, 0x93, 0xd2, 0x09, 0xcf, 0xaa, 0xf2, 0x89, 0x46, 0xc2, 0xf2, 0xe9, 0x01, 0xe0, 0xf2 })); // movz x9, #0x9abc; movk x9, #0x5678, lsl #16; movk x9, #0x1234, lsl #32; movk x9, #0xf, lsl #48
    at = a.pos();
    a.mov_imm(.x, .x10, 0xfff0ffffffffedcc);
    try #expect(same(&a, at, &.{ 0x6a, 0x46, 0x82, 0x92, 0x0a, 0xfe, 0xff, 0xf2 })); // movn x10, #0x1233; movk x10, #0xfff0, lsl #48
    at = a.pos();
    a.mov_imm(.w, .x11, 0x12345678);
    try #expect(same(&a, at, &.{ 0x0b, 0xcf, 0x8a, 0x52, 0x8b, 0x46, 0xa2, 0x72 })); // movz w11, #0x5678; movk w11, #0x1234, lsl #16
}

test "a64 编码：原子的读写" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    a.ldaxr(3, .x0, .x1);
    try #expect(same(&a, at, &.{ 0x20, 0xfc, 0x5f, 0xc8 })); // ldaxr x0, [x1]
    at = a.pos();
    a.stlxr(3, .x2, .x0, .x1);
    try #expect(same(&a, at, &.{ 0x20, 0xfc, 0x02, 0xc8 })); // stlxr w2, x0, [x1]
    at = a.pos();
    a.ldar(0, .x0, .x1);
    try #expect(same(&a, at, &.{ 0x20, 0xfc, 0xdf, 0x08 })); // ldarb w0, [x1]
    at = a.pos();
    a.stlr(1, .x0, .x1);
    try #expect(same(&a, at, &.{ 0x20, 0xfc, 0x9f, 0x48 })); // stlrh w0, [x1]
    at = a.pos();
    a.ldaxr(2, .x3, .x4);
    try #expect(same(&a, at, &.{ 0x83, 0xfc, 0x5f, 0x88 })); // ldaxr w3, [x4]
    at = a.pos();
    a.clrex();
    try #expect(same(&a, at, &.{ 0x5f, 0x3f, 0x03, 0xd5 })); // clrex
    at = a.pos();
    a.yield();
    try #expect(same(&a, at, &.{ 0x3f, 0x20, 0x03, 0xd5 })); // yield
}

test "a64 编码：加减" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    a.add_rr(.x, .x0, .x1, .x2);
    try #expect(same(&a, at, &.{ 0x20, 0x00, 0x02, 0x8b })); // add x0, x1, x2
    at = a.pos();
    a.add_rr(.w, .x0, .x1, .x2);
    try #expect(same(&a, at, &.{ 0x20, 0x00, 0x02, 0x0b })); // add w0, w1, w2
    at = a.pos();
    a.adc(.x, .x0, .x1, .x2);
    try #expect(same(&a, at, &.{ 0x20, 0x00, 0x02, 0x9a })); // adc x0, x1, x2
    at = a.pos();
    a.adcs(.x, .x0, .x1, .x2);
    try #expect(same(&a, at, &.{ 0x20, 0x00, 0x02, 0xba })); // adcs x0, x1, x2
    at = a.pos();
    a.sbc(.x, .x3, .x4, .x5);
    try #expect(same(&a, at, &.{ 0x83, 0x00, 0x05, 0xda })); // sbc x3, x4, x5
    at = a.pos();
    a.sbcs(.x, .x3, .x4, .x5);
    try #expect(same(&a, at, &.{ 0x83, 0x00, 0x05, 0xfa })); // sbcs x3, x4, x5
    at = a.pos();
    a.sub_rr(.x, .x3, .x4, .x5);
    try #expect(same(&a, at, &.{ 0x83, 0x00, 0x05, 0xcb })); // sub x3, x4, x5
    at = a.pos();
    a.adds_rr(.x, .x6, .x7, .x8);
    try #expect(same(&a, at, &.{ 0xe6, 0x00, 0x08, 0xab })); // adds x6, x7, x8
    at = a.pos();
    a.subs_rr(.w, .x9, .x10, .x11);
    try #expect(same(&a, at, &.{ 0x49, 0x01, 0x0b, 0x6b })); // subs w9, w10, w11
    at = a.pos();
    a.add_shifted(.x, .x0, .x1, .x2, .lsl, 3);
    try #expect(same(&a, at, &.{ 0x20, 0x0c, 0x02, 0x8b })); // add x0, x1, x2, lsl #3
    at = a.pos();
    a.sub_shifted(.x, .x0, .x1, .x2, .asr, 7);
    try #expect(same(&a, at, &.{ 0x20, 0x1c, 0x82, 0xcb })); // sub x0, x1, x2, asr #7
    at = a.pos();
    a.add_rr(.x, .sp, .sp, .x16);
    try #expect(same(&a, at, &.{ 0xff, 0x63, 0x30, 0x8b })); // add sp, sp, x16
    at = a.pos();
    a.sub_rr(.x, .x0, .sp, .x1);
    try #expect(same(&a, at, &.{ 0xe0, 0x63, 0x21, 0xcb })); // sub x0, sp, x1
    at = a.pos();
    a.cmp_rr(.x, .x1, .x2);
    try #expect(same(&a, at, &.{ 0x3f, 0x00, 0x02, 0xeb })); // cmp x1, x2
    at = a.pos();
    a.cmn_rr(.w, .x3, .x4);
    try #expect(same(&a, at, &.{ 0x7f, 0x00, 0x04, 0x2b })); // cmn w3, w4
    at = a.pos();
    a.neg(.x, .x5, .x6);
    try #expect(same(&a, at, &.{ 0xe5, 0x03, 0x06, 0xcb })); // neg x5, x6
    at = a.pos();
    _ = a.add_imm(.x, .x0, .x1, 4095);
    try #expect(same(&a, at, &.{ 0x20, 0xfc, 0x3f, 0x91 })); // add x0, x1, #4095
    at = a.pos();
    _ = a.add_imm(.x, .x0, .x1, 4096);
    try #expect(same(&a, at, &.{ 0x20, 0x04, 0x40, 0x91 })); // add x0, x1, #1, lsl #12
    at = a.pos();
    _ = a.sub_imm(.x, .sp, .sp, 32);
    try #expect(same(&a, at, &.{ 0xff, 0x83, 0x00, 0xd1 })); // sub sp, sp, #32
    at = a.pos();
    _ = a.add_imm(.x, .x29, .sp, 16);
    try #expect(same(&a, at, &.{ 0xfd, 0x43, 0x00, 0x91 })); // add x29, sp, #16
    at = a.pos();
    _ = a.subs_imm(.w, .x0, .x1, 10);
    try #expect(same(&a, at, &.{ 0x20, 0x28, 0x00, 0x71 })); // subs w0, w1, #10
    at = a.pos();
    _ = a.cmp_imm(.x, .x2, 255);
    try #expect(same(&a, at, &.{ 0x5f, 0xfc, 0x03, 0xf1 })); // cmp x2, #255
    at = a.pos();
    _ = a.cmn_imm(.w, .x3, 1);
    try #expect(same(&a, at, &.{ 0x7f, 0x04, 0x00, 0x31 })); // cmn w3, #1
    at = a.pos();
    _ = a.sub_imm(.x, .x4, .x5, 0xabc000);
    try #expect(same(&a, at, &.{ 0xa4, 0xf0, 0x6a, 0xd1 })); // sub x4, x5, #0xabc, lsl #12
}

test "a64 编码：逻辑" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    a.and_rr(.x, .x0, .x1, .x2);
    try #expect(same(&a, at, &.{ 0x20, 0x00, 0x02, 0x8a })); // and x0, x1, x2
    at = a.pos();
    a.orr_rr(.w, .x3, .x4, .x5);
    try #expect(same(&a, at, &.{ 0x83, 0x00, 0x05, 0x2a })); // orr w3, w4, w5
    at = a.pos();
    a.eor_rr(.x, .x6, .x7, .x8);
    try #expect(same(&a, at, &.{ 0xe6, 0x00, 0x08, 0xca })); // eor x6, x7, x8
    at = a.pos();
    a.ands_rr(.x, .x9, .x10, .x11);
    try #expect(same(&a, at, &.{ 0x49, 0x01, 0x0b, 0xea })); // ands x9, x10, x11
    at = a.pos();
    a.bic_rr(.x, .x0, .x1, .x2);
    try #expect(same(&a, at, &.{ 0x20, 0x00, 0x22, 0x8a })); // bic x0, x1, x2
    at = a.pos();
    a.orn_rr(.w, .x0, .x1, .x2);
    try #expect(same(&a, at, &.{ 0x20, 0x00, 0x22, 0x2a })); // orn w0, w1, w2
    at = a.pos();
    a.mvn(.x, .x3, .x4);
    try #expect(same(&a, at, &.{ 0xe3, 0x03, 0x24, 0xaa })); // mvn x3, x4
    at = a.pos();
    a.tst_rr(.w, .x5, .x6);
    try #expect(same(&a, at, &.{ 0xbf, 0x00, 0x06, 0x6a })); // tst w5, w6
    at = a.pos();
    _ = a.and_imm(.x, .x0, .x1, 0xff);
    try #expect(same(&a, at, &.{ 0x20, 0x1c, 0x40, 0x92 })); // and x0, x1, #0xff
    at = a.pos();
    _ = a.and_imm(.w, .x0, .x1, 0xffff);
    try #expect(same(&a, at, &.{ 0x20, 0x3c, 0x00, 0x12 })); // and w0, w1, #0xffff
    at = a.pos();
    _ = a.orr_imm(.x, .x2, .x3, 0x8000000000000000);
    try #expect(same(&a, at, &.{ 0x62, 0x00, 0x41, 0xb2 })); // orr x2, x3, #0x8000000000000000
    at = a.pos();
    _ = a.eor_imm(.x, .x4, .x5, 0xaaaaaaaaaaaaaaaa);
    try #expect(same(&a, at, &.{ 0xa4, 0xf0, 0x01, 0xd2 })); // eor x4, x5, #0xaaaaaaaaaaaaaaaa
    at = a.pos();
    _ = a.and_imm(.x, .x6, .x7, 0xfffffffffffffff0);
    try #expect(same(&a, at, &.{ 0xe6, 0xec, 0x7c, 0x92 })); // and x6, x7, #0xfffffffffffffff0
    at = a.pos();
    _ = a.tst_imm(.x, .x8, 1);
    try #expect(same(&a, at, &.{ 0x1f, 0x01, 0x40, 0xf2 })); // tst x8, #0x1
    at = a.pos();
    _ = a.ands_imm(.w, .x9, .x10, 0x7ffffffe);
    try #expect(same(&a, at, &.{ 0x49, 0x75, 0x1f, 0x72 })); // ands w9, w10, #0x7ffffffe
    at = a.pos();
    _ = a.and_imm(.x, .x11, .x12, 0x00ff00ff00ff00ff);
    try #expect(same(&a, at, &.{ 0x8b, 0x9d, 0x00, 0x92 })); // and x11, x12, #0x00ff00ff00ff00ff
    at = a.pos();
    _ = a.orr_imm(.w, .x13, .x14, 0x3c3c3c3c);
    try #expect(same(&a, at, &.{ 0xcd, 0xcd, 0x06, 0x32 })); // orr w13, w14, #0x3c3c3c3c
}

test "a64 编码：移位、扩展、位段" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    a.shift_rr(.x, .lsl, .x0, .x1, .x2);
    try #expect(same(&a, at, &.{ 0x20, 0x20, 0xc2, 0x9a })); // lsl x0, x1, x2
    at = a.pos();
    a.shift_rr(.w, .lsr, .x3, .x4, .x5);
    try #expect(same(&a, at, &.{ 0x83, 0x24, 0xc5, 0x1a })); // lsr w3, w4, w5
    at = a.pos();
    a.shift_rr(.x, .asr, .x6, .x7, .x8);
    try #expect(same(&a, at, &.{ 0xe6, 0x28, 0xc8, 0x9a })); // asr x6, x7, x8
    at = a.pos();
    a.shift_rr(.x, .ror, .x9, .x10, .x11);
    try #expect(same(&a, at, &.{ 0x49, 0x2d, 0xcb, 0x9a })); // ror x9, x10, x11
    at = a.pos();
    a.shift_ri(.x, .lsl, .x0, .x1, 3);
    try #expect(same(&a, at, &.{ 0x20, 0xf0, 0x7d, 0xd3 })); // lsl x0, x1, #3
    at = a.pos();
    a.shift_ri(.w, .lsl, .x0, .x1, 31);
    try #expect(same(&a, at, &.{ 0x20, 0x00, 0x01, 0x53 })); // lsl w0, w1, #31
    at = a.pos();
    a.shift_ri(.x, .lsr, .x2, .x3, 63);
    try #expect(same(&a, at, &.{ 0x62, 0xfc, 0x7f, 0xd3 })); // lsr x2, x3, #63
    at = a.pos();
    a.shift_ri(.w, .asr, .x4, .x5, 1);
    try #expect(same(&a, at, &.{ 0xa4, 0x7c, 0x01, 0x13 })); // asr w4, w5, #1
    at = a.pos();
    a.shift_ri(.x, .ror, .x6, .x7, 13);
    try #expect(same(&a, at, &.{ 0xe6, 0x34, 0xc7, 0x93 })); // ror x6, x7, #13
    at = a.pos();
    a.sext(.x, .x0, .x1, .b);
    try #expect(same(&a, at, &.{ 0x20, 0x1c, 0x40, 0x93 })); // sxtb x0, w1
    at = a.pos();
    a.sext(.w, .x2, .x3, .h);
    try #expect(same(&a, at, &.{ 0x62, 0x3c, 0x00, 0x13 })); // sxth w2, w3
    at = a.pos();
    a.sext(.x, .x4, .x5, .w);
    try #expect(same(&a, at, &.{ 0xa4, 0x7c, 0x40, 0x93 })); // sxtw x4, w5
    at = a.pos();
    a.zext(.x6, .x7, .b);
    try #expect(same(&a, at, &.{ 0xe6, 0x1c, 0x00, 0x53 })); // uxtb w6, w7
    at = a.pos();
    a.zext(.x8, .x9, .h);
    try #expect(same(&a, at, &.{ 0x28, 0x3d, 0x00, 0x53 })); // uxth w8, w9
    at = a.pos();
    a.zext(.x10, .x11, .w);
    try #expect(same(&a, at, &.{ 0xea, 0x03, 0x0b, 0x2a })); // mov w10, w11
    at = a.pos();
    a.ubfx(.x, .x0, .x1, 4, 8);
    try #expect(same(&a, at, &.{ 0x20, 0x2c, 0x44, 0xd3 })); // ubfx x0, x1, #4, #8
    at = a.pos();
    a.sbfx(.w, .x2, .x3, 0, 5);
    try #expect(same(&a, at, &.{ 0x62, 0x10, 0x00, 0x13 })); // sbfx w2, w3, #0, #5
    at = a.pos();
    a.bfi(.x, .x4, .x5, 16, 8);
    try #expect(same(&a, at, &.{ 0xa4, 0x1c, 0x70, 0xb3 })); // bfi x4, x5, #16, #8
}

test "a64 编码：乘除、位运算" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    a.mul(.x, .x0, .x1, .x2);
    try #expect(same(&a, at, &.{ 0x20, 0x7c, 0x02, 0x9b })); // mul x0, x1, x2
    at = a.pos();
    a.mul(.w, .x3, .x4, .x5);
    try #expect(same(&a, at, &.{ 0x83, 0x7c, 0x05, 0x1b })); // mul w3, w4, w5
    at = a.pos();
    a.madd(.x, .x6, .x7, .x8, .x9);
    try #expect(same(&a, at, &.{ 0xe6, 0x24, 0x08, 0x9b })); // madd x6, x7, x8, x9
    at = a.pos();
    a.msub(.w, .x10, .x11, .x12, .x13);
    try #expect(same(&a, at, &.{ 0x6a, 0xb5, 0x0c, 0x1b })); // msub w10, w11, w12, w13
    at = a.pos();
    a.smulh(.x0, .x1, .x2);
    try #expect(same(&a, at, &.{ 0x20, 0x7c, 0x42, 0x9b })); // smulh x0, x1, x2
    at = a.pos();
    a.umulh(.x3, .x4, .x5);
    try #expect(same(&a, at, &.{ 0x83, 0x7c, 0xc5, 0x9b })); // umulh x3, x4, x5
    at = a.pos();
    a.smull(.x6, .x7, .x8);
    try #expect(same(&a, at, &.{ 0xe6, 0x7c, 0x28, 0x9b })); // smull x6, w7, w8
    at = a.pos();
    a.umull(.x9, .x10, .x11);
    try #expect(same(&a, at, &.{ 0x49, 0x7d, 0xab, 0x9b })); // umull x9, w10, w11
    at = a.pos();
    a.sdiv(.x, .x0, .x1, .x2);
    try #expect(same(&a, at, &.{ 0x20, 0x0c, 0xc2, 0x9a })); // sdiv x0, x1, x2
    at = a.pos();
    a.udiv(.w, .x3, .x4, .x5);
    try #expect(same(&a, at, &.{ 0x83, 0x08, 0xc5, 0x1a })); // udiv w3, w4, w5
    at = a.pos();
    a.clz(.x, .x6, .x7);
    try #expect(same(&a, at, &.{ 0xe6, 0x10, 0xc0, 0xda })); // clz x6, x7
    at = a.pos();
    a.rbit(.w, .x8, .x9);
    try #expect(same(&a, at, &.{ 0x28, 0x01, 0xc0, 0x5a })); // rbit w8, w9
    at = a.pos();
    a.rev(.x, .x10, .x11);
    try #expect(same(&a, at, &.{ 0x6a, 0x0d, 0xc0, 0xda })); // rev x10, x11
    at = a.pos();
    a.rev(.w, .x12, .x13);
    try #expect(same(&a, at, &.{ 0xac, 0x09, 0xc0, 0x5a })); // rev w12, w13
    at = a.pos();
    a.rev16(.w, .x14, .x15);
    try #expect(same(&a, at, &.{ 0xee, 0x05, 0xc0, 0x5a })); // rev16 w14, w15
}

test "a64 编码：条件选择" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    a.csel(.x, .x0, .x1, .x2, .eq);
    try #expect(same(&a, at, &.{ 0x20, 0x00, 0x82, 0x9a })); // csel x0, x1, x2, eq
    at = a.pos();
    a.csel(.w, .x3, .x4, .x5, .lt);
    try #expect(same(&a, at, &.{ 0x83, 0xb0, 0x85, 0x1a })); // csel w3, w4, w5, lt
    at = a.pos();
    a.csinc(.x, .x6, .x7, .x8, .hi);
    try #expect(same(&a, at, &.{ 0xe6, 0x84, 0x88, 0x9a })); // csinc x6, x7, x8, hi
    at = a.pos();
    a.csinv(.x, .x9, .x10, .x11, .ge);
    try #expect(same(&a, at, &.{ 0x49, 0xa1, 0x8b, 0xda })); // csinv x9, x10, x11, ge
    at = a.pos();
    a.csneg(.w, .x12, .x13, .x14, .mi);
    try #expect(same(&a, at, &.{ 0xac, 0x45, 0x8e, 0x5a })); // csneg w12, w13, w14, mi
    at = a.pos();
    a.cset(.w, .x0, .ne);
    try #expect(same(&a, at, &.{ 0xe0, 0x07, 0x9f, 0x1a })); // cset w0, ne
    at = a.pos();
    a.cset(.x, .x1, .lo);
    try #expect(same(&a, at, &.{ 0xe1, 0x27, 0x9f, 0x9a })); // cset x1, lo
    at = a.pos();
    a.csetm(.x, .x2, .gt);
    try #expect(same(&a, at, &.{ 0xe2, 0xd3, 0x9f, 0xda })); // csetm x2, gt
}

test "a64 编码：跳转和其他" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    a.br(.x16);
    try #expect(same(&a, at, &.{ 0x00, 0x02, 0x1f, 0xd6 })); // br x16
    at = a.pos();
    a.blr(.x8);
    try #expect(same(&a, at, &.{ 0x00, 0x01, 0x3f, 0xd6 })); // blr x8
    at = a.pos();
    a.ret();
    try #expect(same(&a, at, &.{ 0xc0, 0x03, 0x5f, 0xd6 })); // ret
    at = a.pos();
    a.nop();
    try #expect(same(&a, at, &.{ 0x1f, 0x20, 0x03, 0xd5 })); // nop
    at = a.pos();
    a.brk(1000);
    try #expect(same(&a, at, &.{ 0x00, 0x7d, 0x20, 0xd4 })); // brk #0x3e8
    at = a.pos();
    a.svc(0);
    try #expect(same(&a, at, &.{ 0x01, 0x00, 0x00, 0xd4 })); // svc #0
    at = a.pos();
    a.dmb_ish();
    try #expect(same(&a, at, &.{ 0xbf, 0x3b, 0x03, 0xd5 })); // dmb ish
    at = a.pos();
    a.read_tp(.x0);
    try #expect(same(&a, at, &.{ 0x40, 0xd0, 0x3b, 0xd5 })); // mrs x0, TPIDR_EL0
}

test "a64 编码：读写内存" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    _ = a.load(.x, .x0, .x1, 0);
    try #expect(same(&a, at, &.{ 0x20, 0x00, 0x40, 0xf9 })); // ldr x0, [x1]
    at = a.pos();
    _ = a.load(.x, .x0, .sp, 8);
    try #expect(same(&a, at, &.{ 0xe0, 0x07, 0x40, 0xf9 })); // ldr x0, [sp, #8]
    at = a.pos();
    _ = a.load(.w, .x2, .x3, 16380);
    try #expect(same(&a, at, &.{ 0x62, 0xfc, 0x7f, 0xb9 })); // ldr w2, [x3, #16380]
    at = a.pos();
    _ = a.load(.h, .x4, .x5, 2);
    try #expect(same(&a, at, &.{ 0xa4, 0x04, 0x40, 0x79 })); // ldrh w4, [x5, #2]
    at = a.pos();
    _ = a.load(.b, .x6, .x7, 4095);
    try #expect(same(&a, at, &.{ 0xe6, 0xfc, 0x7f, 0x39 })); // ldrb w6, [x7, #4095]
    at = a.pos();
    _ = a.load(.x, .x8, .x29, -8);
    try #expect(same(&a, at, &.{ 0xa8, 0x83, 0x5f, 0xf8 })); // ldur x8, [x29, #-8]
    at = a.pos();
    _ = a.load(.w, .x9, .x10, 3);
    try #expect(same(&a, at, &.{ 0x49, 0x31, 0x40, 0xb8 })); // ldur w9, [x10, #3]
    at = a.pos();
    _ = a.load_signed(.b, .x, .x0, .x1, 1);
    try #expect(same(&a, at, &.{ 0x20, 0x04, 0x80, 0x39 })); // ldrsb x0, [x1, #1]
    at = a.pos();
    _ = a.load_signed(.b, .w, .x2, .x3, 0);
    try #expect(same(&a, at, &.{ 0x62, 0x00, 0xc0, 0x39 })); // ldrsb w2, [x3]
    at = a.pos();
    _ = a.load_signed(.h, .x, .x4, .x5, 6);
    try #expect(same(&a, at, &.{ 0xa4, 0x0c, 0x80, 0x79 })); // ldrsh x4, [x5, #6]
    at = a.pos();
    _ = a.load_signed(.w, .x, .x6, .x7, 12);
    try #expect(same(&a, at, &.{ 0xe6, 0x0c, 0x80, 0xb9 })); // ldrsw x6, [x7, #12]
    at = a.pos();
    _ = a.load_signed(.w, .x, .x8, .x9, -4);
    try #expect(same(&a, at, &.{ 0x28, 0xc1, 0x9f, 0xb8 })); // ldursw x8, [x9, #-4]
    at = a.pos();
    _ = a.store(.x, .x0, .sp, 24);
    try #expect(same(&a, at, &.{ 0xe0, 0x0f, 0x00, 0xf9 })); // str x0, [sp, #24]
    at = a.pos();
    _ = a.store(.w, .x1, .x2, 4);
    try #expect(same(&a, at, &.{ 0x41, 0x04, 0x00, 0xb9 })); // str w1, [x2, #4]
    at = a.pos();
    _ = a.store(.h, .x3, .x4, 0);
    try #expect(same(&a, at, &.{ 0x83, 0x00, 0x00, 0x79 })); // strh w3, [x4]
    at = a.pos();
    _ = a.store(.b, .zr, .x5, 7);
    try #expect(same(&a, at, &.{ 0xbf, 0x1c, 0x00, 0x39 })); // strb wzr, [x5, #7]
    at = a.pos();
    _ = a.store(.x, .x6, .x29, -16);
    try #expect(same(&a, at, &.{ 0xa6, 0x03, 0x1f, 0xf8 })); // stur x6, [x29, #-16]
    at = a.pos();
    a.load_indexed(.x, .x0, .x1, .x2, true);
    try #expect(same(&a, at, &.{ 0x20, 0x78, 0x62, 0xf8 })); // ldr x0, [x1, x2, lsl #3]
    at = a.pos();
    a.load_indexed(.b, .x3, .x4, .x5, false);
    try #expect(same(&a, at, &.{ 0x83, 0x68, 0x65, 0x38 })); // ldrb w3, [x4, x5]
    at = a.pos();
    a.store_indexed(.w, .x6, .x7, .x8, true);
    try #expect(same(&a, at, &.{ 0xe6, 0x78, 0x28, 0xb8 })); // str w6, [x7, x8, lsl #2]
    at = a.pos();
    a.store_pre(.x30, .sp, -16);
    try #expect(same(&a, at, &.{ 0xfe, 0x0f, 0x1f, 0xf8 })); // str x30, [sp, #-16]!
    at = a.pos();
    a.load_post(.x30, .sp, 16);
    try #expect(same(&a, at, &.{ 0xfe, 0x07, 0x41, 0xf8 })); // ldr x30, [sp], #16
    at = a.pos();
    a.stp(.x29, .x30, .sp, -32, .pre);
    try #expect(same(&a, at, &.{ 0xfd, 0x7b, 0xbe, 0xa9 })); // stp x29, x30, [sp, #-32]!
    at = a.pos();
    a.ldp(.x29, .x30, .sp, 32, .post);
    try #expect(same(&a, at, &.{ 0xfd, 0x7b, 0xc2, 0xa8 })); // ldp x29, x30, [sp], #32
    at = a.pos();
    a.stp(.x19, .x20, .sp, 16, .offset);
    try #expect(same(&a, at, &.{ 0xf3, 0x53, 0x01, 0xa9 })); // stp x19, x20, [sp, #16]
    at = a.pos();
    a.ldp(.x21, .x22, .x29, -48, .offset);
    try #expect(same(&a, at, &.{ 0xb5, 0x5b, 0x7d, 0xa9 })); // ldp x21, x22, [x29, #-48]
    at = a.pos();
    a.stp_d(.v8, .v9, .sp, 48, .offset);
    try #expect(same(&a, at, &.{ 0xe8, 0x27, 0x03, 0x6d })); // stp d8, d9, [sp, #48]
    at = a.pos();
    a.ldp_d(.v10, .v11, .sp, 16, .post);
    try #expect(same(&a, at, &.{ 0xea, 0x2f, 0xc1, 0x6c })); // ldp d10, d11, [sp], #16
    at = a.pos();
    _ = a.fload(.s, .v0, .x1, 4);
    try #expect(same(&a, at, &.{ 0x20, 0x04, 0x40, 0xbd })); // ldr s0, [x1, #4]
    at = a.pos();
    _ = a.fload(.d, .v2, .sp, 16);
    try #expect(same(&a, at, &.{ 0xe2, 0x0b, 0x40, 0xfd })); // ldr d2, [sp, #16]
    at = a.pos();
    _ = a.fload(.h, .v3, .x4, 2);
    try #expect(same(&a, at, &.{ 0x83, 0x04, 0x40, 0x7d })); // ldr h3, [x4, #2]
    at = a.pos();
    _ = a.fload(.d, .v5, .x29, -8);
    try #expect(same(&a, at, &.{ 0xa5, 0x83, 0x5f, 0xfc })); // ldur d5, [x29, #-8]
    at = a.pos();
    _ = a.fstore(.s, .v6, .x7, 0);
    try #expect(same(&a, at, &.{ 0xe6, 0x00, 0x00, 0xbd })); // str s6, [x7]
    at = a.pos();
    _ = a.fstore(.d, .v8, .sp, 32760);
    try #expect(same(&a, at, &.{ 0xe8, 0xff, 0x3f, 0xfd })); // str d8, [sp, #32760]
    at = a.pos();
    _ = a.load_q(.v0, .x1, 32);
    try #expect(same(&a, at, &.{ 0x20, 0x08, 0xc0, 0x3d })); // ldr q0, [x1, #32]
    at = a.pos();
    _ = a.store_q(.v2, .sp, 16);
    try #expect(same(&a, at, &.{ 0xe2, 0x07, 0x80, 0x3d })); // str q2, [sp, #16]
    at = a.pos();
    _ = a.load_q(.v3, .x4, -16);
    try #expect(same(&a, at, &.{ 0x83, 0x00, 0xdf, 0x3c })); // ldur q3, [x4, #-16]
}

test "a64 编码：标量浮点" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    a.fmov(.d, .v0, .v1);
    try #expect(same(&a, at, &.{ 0x20, 0x40, 0x60, 0x1e })); // fmov d0, d1
    at = a.pos();
    a.fmov(.s, .v2, .v3);
    try #expect(same(&a, at, &.{ 0x62, 0x40, 0x20, 0x1e })); // fmov s2, s3
    at = a.pos();
    a.fadd(.d, .v0, .v1, .v2);
    try #expect(same(&a, at, &.{ 0x20, 0x28, 0x62, 0x1e })); // fadd d0, d1, d2
    at = a.pos();
    a.fsub(.s, .v3, .v4, .v5);
    try #expect(same(&a, at, &.{ 0x83, 0x38, 0x25, 0x1e })); // fsub s3, s4, s5
    at = a.pos();
    a.fmul(.d, .v6, .v7, .v8);
    try #expect(same(&a, at, &.{ 0xe6, 0x08, 0x68, 0x1e })); // fmul d6, d7, d8
    at = a.pos();
    a.fdiv(.s, .v9, .v10, .v11);
    try #expect(same(&a, at, &.{ 0x49, 0x19, 0x2b, 0x1e })); // fdiv s9, s10, s11
    at = a.pos();
    a.fmax(.d, .v0, .v1, .v2);
    try #expect(same(&a, at, &.{ 0x20, 0x48, 0x62, 0x1e })); // fmax d0, d1, d2
    at = a.pos();
    a.fmin(.s, .v0, .v1, .v2);
    try #expect(same(&a, at, &.{ 0x20, 0x58, 0x22, 0x1e })); // fmin s0, s1, s2
    at = a.pos();
    a.fmaxnm(.d, .v3, .v4, .v5);
    try #expect(same(&a, at, &.{ 0x83, 0x68, 0x65, 0x1e })); // fmaxnm d3, d4, d5
    at = a.pos();
    a.fminnm(.d, .v6, .v7, .v8);
    try #expect(same(&a, at, &.{ 0xe6, 0x78, 0x68, 0x1e })); // fminnm d6, d7, d8
    at = a.pos();
    a.fneg(.d, .v0, .v1);
    try #expect(same(&a, at, &.{ 0x20, 0x40, 0x61, 0x1e })); // fneg d0, d1
    at = a.pos();
    a.fabs(.s, .v2, .v3);
    try #expect(same(&a, at, &.{ 0x62, 0xc0, 0x20, 0x1e })); // fabs s2, s3
    at = a.pos();
    a.fsqrt(.d, .v4, .v5);
    try #expect(same(&a, at, &.{ 0xa4, 0xc0, 0x61, 0x1e })); // fsqrt d4, d5
    at = a.pos();
    a.frint(.d, .n, .v0, .v1);
    try #expect(same(&a, at, &.{ 0x20, 0x40, 0x64, 0x1e })); // frintn d0, d1
    at = a.pos();
    a.frint(.s, .m, .v2, .v3);
    try #expect(same(&a, at, &.{ 0x62, 0x40, 0x25, 0x1e })); // frintm s2, s3
    at = a.pos();
    a.frint(.d, .z, .v4, .v5);
    try #expect(same(&a, at, &.{ 0xa4, 0xc0, 0x65, 0x1e })); // frintz d4, d5
    at = a.pos();
    a.frint(.d, .a, .v6, .v7);
    try #expect(same(&a, at, &.{ 0xe6, 0x40, 0x66, 0x1e })); // frinta d6, d7
    at = a.pos();
    a.frint(.s, .p, .v8, .v9);
    try #expect(same(&a, at, &.{ 0x28, 0xc1, 0x24, 0x1e })); // frintp s8, s9
    at = a.pos();
    a.frint(.d, .x, .v10, .v11);
    try #expect(same(&a, at, &.{ 0x6a, 0x41, 0x67, 0x1e })); // frintx d10, d11
    at = a.pos();
    a.fmadd(.d, .v0, .v1, .v2, .v3);
    try #expect(same(&a, at, &.{ 0x20, 0x0c, 0x42, 0x1f })); // fmadd d0, d1, d2, d3
    at = a.pos();
    a.fmsub(.s, .v4, .v5, .v6, .v7);
    try #expect(same(&a, at, &.{ 0xa4, 0x9c, 0x06, 0x1f })); // fmsub s4, s5, s6, s7
    at = a.pos();
    a.fcvt(.d, .s, .v0, .v1);
    try #expect(same(&a, at, &.{ 0x20, 0xc0, 0x22, 0x1e })); // fcvt d0, s1
    at = a.pos();
    a.fcvt(.s, .d, .v2, .v3);
    try #expect(same(&a, at, &.{ 0x62, 0x40, 0x62, 0x1e })); // fcvt s2, d3
    at = a.pos();
    a.fcvt(.h, .s, .v4, .v5);
    try #expect(same(&a, at, &.{ 0xa4, 0xc0, 0x23, 0x1e })); // fcvt h4, s5
    at = a.pos();
    a.fcvt(.d, .h, .v6, .v7);
    try #expect(same(&a, at, &.{ 0xe6, 0xc0, 0xe2, 0x1e })); // fcvt d6, h7
    at = a.pos();
    a.fcmp(.d, .v0, .v1);
    try #expect(same(&a, at, &.{ 0x00, 0x20, 0x61, 0x1e })); // fcmp d0, d1
    at = a.pos();
    a.fcmp_zero(.s, .v2);
    try #expect(same(&a, at, &.{ 0x48, 0x20, 0x20, 0x1e })); // fcmp s2, #0.0
    at = a.pos();
    a.fcsel(.d, .v0, .v1, .v2, .gt);
    try #expect(same(&a, at, &.{ 0x20, 0xcc, 0x62, 0x1e })); // fcsel d0, d1, d2, gt
    at = a.pos();
    a.scvtf(.d, .x, .v0, .x1);
    try #expect(same(&a, at, &.{ 0x20, 0x00, 0x62, 0x9e })); // scvtf d0, x1
    at = a.pos();
    a.scvtf(.s, .w, .v2, .x3);
    try #expect(same(&a, at, &.{ 0x62, 0x00, 0x22, 0x1e })); // scvtf s2, w3
    at = a.pos();
    a.ucvtf(.d, .w, .v4, .x5);
    try #expect(same(&a, at, &.{ 0xa4, 0x00, 0x63, 0x1e })); // ucvtf d4, w5
    at = a.pos();
    a.fcvtzs(.x, .d, .x0, .v1);
    try #expect(same(&a, at, &.{ 0x20, 0x00, 0x78, 0x9e })); // fcvtzs x0, d1
    at = a.pos();
    a.fcvtzs(.w, .s, .x2, .v3);
    try #expect(same(&a, at, &.{ 0x62, 0x00, 0x38, 0x1e })); // fcvtzs w2, s3
    at = a.pos();
    a.fcvtzu(.x, .s, .x4, .v5);
    try #expect(same(&a, at, &.{ 0xa4, 0x00, 0x39, 0x9e })); // fcvtzu x4, s5
    at = a.pos();
    a.fmov_from_gp(.d, .v0, .x1);
    try #expect(same(&a, at, &.{ 0x20, 0x00, 0x67, 0x9e })); // fmov d0, x1
    at = a.pos();
    a.fmov_from_gp(.s, .v2, .x3);
    try #expect(same(&a, at, &.{ 0x62, 0x00, 0x27, 0x1e })); // fmov s2, w3
    at = a.pos();
    a.fmov_to_gp(.d, .x4, .v5);
    try #expect(same(&a, at, &.{ 0xa4, 0x00, 0x66, 0x9e })); // fmov x4, d5
    at = a.pos();
    a.fmov_to_gp(.s, .x6, .v7);
    try #expect(same(&a, at, &.{ 0xe6, 0x00, 0x26, 0x1e })); // fmov w6, s7
}

// x86-64 的指令编码（toolchain.md 第 3 节的 ⑤：自己的后端）。一段函数的机器码：字节、标签和跳转的回填、给目标文件的重定位。
// 只做后端用到的那些：通用寄存器的传送、算术、比较、移位、乘除、条件设置和条件传送、跳转和调用，SSE 的标量浮点。
// 编码照 Intel SDM 第 2 卷（REX、ModRM、SIB、位移）；测试的字节对着 clang 汇编、llvm-objdump 反汇编的结果。
import std.core.mem;
import std.core.collections.{ArenaList};

pub const Reg = enum(u8) {
    rax = 0,
    rcx = 1,
    rdx = 2,
    rbx = 3,
    rsp = 4,
    rbp = 5,
    rsi = 6,
    rdi = 7,
    r8 = 8,
    r9 = 9,
    r10 = 10,
    r11 = 11,
    r12 = 12,
    r13 = 13,
    r14 = 14,
    r15 = 15,

    fn low(self: Reg) u8 {
        return (self as u8) & 7;
    }

    fn high(self: Reg) bool {
        return (self as u8) >= 8;
    }
};

// xmm0 … xmm15：编号同 Reg 的下标
pub const Xmm = enum(u8) {
    xmm0 = 0,
    xmm1 = 1,
    xmm2 = 2,
    xmm3 = 3,
    xmm4 = 4,
    xmm5 = 5,
    xmm6 = 6,
    xmm7 = 7,
    xmm8 = 8,
    xmm9 = 9,
    xmm10 = 10,
    xmm11 = 11,
    xmm12 = 12,
    xmm13 = 13,
    xmm14 = 14,
    xmm15 = 15,

    fn reg(self: Xmm) Reg {
        return (self as u8) as Reg;
    }
};

// 条件码（Jcc、SETcc、CMOVcc 的低 4 位）
pub const AesOp = enum(u8) { imc = 0xDB, enc = 0xDC, enc_last = 0xDD, dec = 0xDE, dec_last = 0xDF };

pub const Cond = enum(u8) {
    o = 0,
    no = 1,
    b = 2, // 无符号小于（进位）
    ae = 3,
    e = 4,
    ne = 5,
    be = 6,
    a = 7,
    s = 8,
    ns = 9,
    p = 10,
    np = 11,
    l = 12, // 有符号小于
    ge = 13,
    le = 14,
    g = 15,

    pub fn invert(self: Cond) Cond {
        return ((self as u8) ^ 1) as Cond;
    }
};

// 操作数的宽度（字节）
pub const Width = enum(u8) {
    b = 1,
    w = 2,
    d = 4,
    q = 8,

    pub fn of(bytes: u32) Width {
        return switch (bytes) {
            1 => .b,
            2 => .w,
            4 => .d,
            else => .q,
        };
    }
};

// 内存操作数：[base + index * scale + disp]，或者 [rip + 符号 + disp]（symbol 是重定位的符号号）
pub const Mem = struct {
    base: ?Reg = null,
    index: ?Reg = null,
    scale: u8 = 1,
    disp: i32 = 0,
    symbol: ?u32 = null,
    rip: bool = false, // [rip + disp32]，不带符号（汇编器的 0(%rip)：下一条指令的地址加 disp）
    seg: u8 = 0, // 段前缀（0x64 fs、0x65 gs；0 是没有）：汇编器认 %gs:0x20 这样的写法

    pub fn at(base: Reg, disp: i32) Mem {
        return .{ .base = base, .disp };
    }

    pub fn global(symbol: u32, disp: i32) Mem {
        return .{ .symbol = symbol, .disp };
    }
};

// 重定位的种类和各架构共用（basalt.mc.machine）：x86-64 用 pc32、plt32、abs64、tpoff32、secrel32
pub import basalt.mc.machine.{Reloc, RelocKind};

pub const Label = u32;
const Fixup = struct { at: u32, label: Label }; // at：rel32 字段的位置（跳到 label 的相对位移，相对字段后面）
const Diff = struct { at: u32, label: Label, base: Label }; // 跳转表的一项：label - base（32 位）

pub const Asm = struct {
    bound_at: u32 = 0xffffffff, // 最后一个标签绑在哪（跳进来的地方：选指令时“刚存进去的值还在寄存器里”到这里不成立）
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

    fn byte(self: *Asm, b: u8) void {
        self.code.push(b);
    }

    fn dword(self: *Asm, v: u32) void {
        self.code.append_int(u32, v, .little);
    }

    fn qword(self: *Asm, v: u64) void {
        self.code.append_int(u64, v, .little);
    }

    fn imm(self: *Asm, w: Width, v: i64) void {
        switch (w) {
            .b => self.byte(#trunc(u8, #bit_cast(u64, v))),
            .w => self.code.append_int(u16, #trunc(u16, #bit_cast(u64, v)), .little),
            else => self.dword(#trunc(u32, #bit_cast(u64, v))),
        }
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

    // 所有标签都绑定以后回填跳转；有没绑定的是后端的错
    pub fn finish(self: *Asm) !void {
        for f in self.fixups.items() {
            const target = self.labels.items()[f.label] ?? return error.unbound_label;
            const rel = (target as i64) - ((f.at as i64) + 4);
            mem.write(u32, self.code.items().ptr + f.at, #trunc(u32, #bit_cast(u64, rel)), .little);
        }
        for d in self.diffs.items() {
            const target = self.labels.items()[d.label] ?? return error.unbound_label;
            const base = self.labels.items()[d.base] ?? return error.unbound_label;
            mem.write(u32, self.code.items().ptr + d.at, #trunc(u32, #bit_cast(u64, (target as i64) - (base as i64))), .little);
        }
    }

    // lea r, [rip + l]：标签的地址（跳转表）
    pub fn lea_label(self: *Asm, r: Reg, l: Label) void {
        self.rex(true, r as u8, 0, 0, false);
        self.byte(0x8D);
        self.byte(0x05 | (((r as u8) & 7) << 3)); // mod 00、rm 101：[rip + disp32]
        self.fixups.push(.{ .at = self.pos(), .label = l });
        self.dword(0);
    }

    // 跳转表的一项（放在机器码里）：label - base 的 32 位
    pub fn label_diff(self: *Asm, label: Label, base: Label) void {
        self.diffs.push(.{ .at = self.pos(), .label, .base });
        self.dword(0);
    }

    // 补 int3 到 n 字节对齐（机器码里放的数据）
    pub fn align_code(self: *Asm, n: u32) void {
        while (self.pos() % n != 0) self.byte(0xCC);
    }

    // ------------------------------------------------------------ 前缀、ModRM

    // REX：w 64 位操作数；r、x、b 是 ModRM.reg、SIB.index、ModRM.rm / SIB.base 的第 4 位；byte_regs 时
    // spl、bpl、sil、dil 要带一个空的 REX（不然编码成 ah、ch、dh、bh）
    fn rex(self: *Asm, w: bool, r: u8, x: u8, b: u8, byte_regs: bool) void {
        const v: u8 = (if (w) 8 else 0) | ((r >> 3) << 2) | ((x >> 3) << 1) | (b >> 3);
        if (v != 0 or byte_regs) self.byte(0x40 | v);
    }

    // 指令的前缀和操作码：16 位操作数先 0x66；mandatory 是 SSE 的必选前缀（0x66 / 0xF2 / 0xF3，在 REX 之前）；
    // ext：reg 是操作码的扩展（/0 … /7），不是寄存器；byte_rm：rm 一侧是字节寄存器（movzx / movsx 的源）
    fn head(self: *Asm, w: Width, mandatory: u8, reg: u8, ext: bool, rm: Rm, op: []const u8, byte_rm: bool) void {
        if (rm == .mem and rm.mem.seg != 0) self.byte(rm.mem.seg);
        if (w == .w) self.byte(0x66);
        if (mandatory != 0) self.byte(mandatory);
        const rm_low = rm == .reg and rm.reg >= 4 and rm.reg < 8;
        const reg_low = !ext and reg >= 4 and reg < 8;
        const byte_regs = (w == .b and (reg_low or rm_low)) or (byte_rm and rm_low);
        switch (rm) {
            .reg => |r| self.rex(w == .q, reg, 0, r, byte_regs),
            .mem => |m| self.rex(w == .q, reg, if (m.index) |i| i as u8 else 0, if (m.base) |bs| bs as u8 else 0, byte_regs),
        }
        self.code.append_slice(op);
    }

    // ModRM（和 SIB、位移）：trailing 是这条指令在位移后面还有几个字节的立即数（rip 相对的重定位要算进加数）
    fn modrm(self: *Asm, reg: u8, rm: Rm, trailing: u8) void {
        switch (rm) {
            .reg => |r| self.byte(0xC0 | ((reg & 7) << 3) | (r & 7)),
            .mem => |m| self.address(reg, m, trailing),
        }
    }

    fn address(self: *Asm, reg: u8, m: Mem, trailing: u8) void {
        const r = (reg & 7) << 3;
        if (m.symbol) |sym| { // [rip + disp32]：重定位填符号的地址 - 下一条指令的地址
            self.byte(0x05 | r);
            self.relocs.push(.{ .offset = self.pos(), .symbol = sym, .kind = .pc32, .addend = (m.disp as i64) - 4 - (trailing as i64) });
            self.dword(0);
            return;
        }
        if (m.rip) {
            self.byte(0x05 | r);
            self.dword(#bit_cast(u32, m.disp));
            return;
        }
        const disp = m.disp;
        const short = disp >= -128 and disp <= 127;
        if (m.base == null) { // [index * scale + disp32]（没有基址：SIB 的 base = 101、mod = 00）
            self.byte(0x04 | r);
            self.byte(sib(m.scale, m.index ?? .rsp, 5));
            self.dword(#bit_cast(u32, disp));
            return;
        }
        const base = m.base.!;
        // mod：00 没有位移（rbp / r13 做基址时不行：那个编码是 rip 相对 / disp32）、01 disp8、10 disp32
        const mode: u8 = if (disp == 0 and base.low() != 5) 0x00 else if (short) 0x40 else 0x80;
        if (m.index != null or base.low() == 4) { // 要 SIB：有变址，或者基址是 rsp / r12
            self.byte(mode | r | 4);
            self.byte(sib(m.scale, m.index ?? .rsp, base.low())); // 变址是 100（rsp）表示没有
        } else {
            self.byte(mode | r | base.low());
        }
        if (mode == 0x40) self.byte(#trunc(u8, #bit_cast(u32, disp))) else if (mode == 0x80) self.dword(#bit_cast(u32, disp));
    }

    fn op_rm(self: *Asm, w: Width, mandatory: u8, op: []const u8, reg: u8, rm: Rm, trailing: u8) void {
        self.head(w, mandatory, reg, false, rm, op, false);
        self.modrm(reg, rm, trailing);
    }

    // ModRM.reg 放操作码扩展的那些（C7 /0、81 /7、F7 /3……）
    fn op_ext(self: *Asm, w: Width, op: []const u8, ext: u8, rm: Rm, trailing: u8) void {
        self.head(w, 0, ext, true, rm, op, false);
        self.modrm(ext, rm, trailing);
    }

    // ------------------------------------------------------------ 传送

    pub fn mov_rr(self: *Asm, w: Width, dst: Reg, src: Reg) void {
        self.op_rm(w, 0, if (w == .b) &.{0x88} else &.{0x89}, src as u8, .{ .reg = dst as u8 }, 0);
    }

    pub fn load(self: *Asm, w: Width, dst: Reg, m: Mem) void {
        self.op_rm(w, 0, if (w == .b) &.{0x8A} else &.{0x8B}, dst as u8, .{ .mem = m }, 0);
    }

    pub fn store(self: *Asm, w: Width, m: Mem, src: Reg) void {
        self.op_rm(w, 0, if (w == .b) &.{0x88} else &.{0x89}, src as u8, .{ .mem = m }, 0);
    }

    // 立即数送寄存器：64 位时装得进 i32 的用符号扩展的 C7，装得进 u32 的用 32 位的 mov（高半自动清零），不然 movabs
    pub fn mov_ri(self: *Asm, w: Width, dst: Reg, v: i64) void {
        if (w == .q) {
            if (v >= -0x80000000 and v <= 0x7fffffff) {
                self.op_ext(.q, &.{0xC7}, 0, .{ .reg = dst as u8 }, 4);
                self.dword(#trunc(u32, #bit_cast(u64, v)));
            } else if (v >= 0 and v <= 0xffffffff) {
                self.rex(false, 0, 0, dst as u8, false);
                self.byte(0xB8 + dst.low());
                self.dword(#trunc(u32, #bit_cast(u64, v)));
            } else {
                self.rex(true, 0, 0, dst as u8, false);
                self.byte(0xB8 + dst.low());
                self.qword(#bit_cast(u64, v));
            }
            return;
        }
        if (w == .w) self.byte(0x66);
        self.rex(false, 0, 0, dst as u8, w == .b and (dst as u8) >= 4 and (dst as u8) < 8);
        self.byte((if (w == .b) 0xB0 else 0xB8) + dst.low());
        self.imm(w, v);
    }

    // 立即数送内存（64 位是符号扩展的 32 位）
    pub fn store_imm(self: *Asm, w: Width, m: Mem, v: i32) void {
        const n: u8 = if (w == .b) 1 else if (w == .w) 2 else 4;
        self.op_ext(w, if (w == .b) &.{0xC6} else &.{0xC7}, 0, .{ .mem = m }, n);
        self.imm(if (w == .q) .d else w, v as i64);
    }

    // 零扩展 / 符号扩展：从 from 宽（1、2 字节；符号扩展还有 4 → 8）读进 to 宽（4、8）的寄存器
    pub fn movzx(self: *Asm, to: Width, from: Width, dst: Reg, src: Rm) void {
        if (from == .d) { // 32 → 64 的零扩展就是 32 位的 mov
            if (src == .reg) self.mov_rr(.d, dst, src.reg as Reg) else self.load(.d, dst, src.mem);
            return;
        }
        self.head(to, 0, dst as u8, false, src, if (from == .b) &.{ 0x0F, 0xB6 } else &.{ 0x0F, 0xB7 }, from == .b);
        self.modrm(dst as u8, src, 0);
    }

    pub fn movsx(self: *Asm, to: Width, from: Width, dst: Reg, src: Rm) void {
        if (from == .d) {
            self.op_rm(.q, 0, &.{0x63}, dst as u8, src, 0);
            return;
        }
        self.head(to, 0, dst as u8, false, src, if (from == .b) &.{ 0x0F, 0xBE } else &.{ 0x0F, 0xBF }, from == .b);
        self.modrm(dst as u8, src, 0);
    }

    // 线程指针：mov dst, fs:[0]（Linux 的 x86-64：fs:0 存着线程指针自己）
    pub fn thread_pointer(self: *Asm, dst: Reg) void {
        self.byte(0x64);
        self.rex(true, dst as u8, 0, 0, false);
        self.byte(0x8B);
        self.byte(0x04 | (dst.low() << 3));
        self.byte(0x25);
        self.dword(0);
    }

    // dst = base + 符号相对线程指针的偏移（local-exec：R_X86_64_TPOFF32，链接器填 S + A - TP）
    // Windows 的线程局部变量（同 LLVM 的 x86_64-windows：TEB 里的 ThreadLocalStoragePointer、按 _tls_index 取本模块的那块、
    // 变量在 .tls 节里的偏移）：mov dst, gs:[0x58]；mov scratch32, [rip + _tls_index]；mov dst, [dst + scratch * 8]；lea dst, [dst + secrel32 变量]
    pub fn tls_windows(self: *Asm, dst: Reg, scratch: Reg, tls_index: u32, symbol: u32) void {
        self.byte(0x65);
        self.rex(true, dst as u8, 0, 0, false);
        self.byte(0x8B);
        self.byte(0x04 | (dst.low() << 3));
        self.byte(0x25);
        self.dword(0x58);
        self.load(.d, scratch, Mem.global(tls_index, 0));
        self.load(.q, dst, .{ .base = dst, .index = scratch, .scale = 8 });
        self.lea_reloc(dst, dst, symbol, .secrel32);
    }

    pub fn lea_tpoff(self: *Asm, dst: Reg, base: Reg, symbol: u32) void {
        self.lea_reloc(dst, base, symbol, .tpoff32);
    }

    // lea dst, [base + disp32]，disp32 按 kind 重定位到 symbol
    fn lea_reloc(self: *Asm, dst: Reg, base: Reg, symbol: u32, kind: RelocKind) void {
        self.rex(true, dst as u8, 0, base as u8, false);
        self.byte(0x8D);
        if (base.low() == 4) {
            self.byte(0x84 | (dst.low() << 3));
            self.byte(0x24);
        } else self.byte(0x80 | (dst.low() << 3) | base.low());
        self.relocs.push(.{ .offset = self.pos(), .symbol = symbol, .kind, .addend = 0 });
        self.dword(0);
    }

    pub fn lea(self: *Asm, dst: Reg, m: Mem) void {
        self.op_rm(.q, 0, &.{0x8D}, dst as u8, .{ .mem = m }, 0);
    }

    pub fn push(self: *Asm, r: Reg) void {
        self.rex(false, 0, 0, r as u8, false);
        self.byte(0x50 + r.low());
    }

    // push 立即数（按符号扩到 64 位）：装得进 8 位的 6A ib，不然 68 id
    pub fn push_imm(self: *Asm, v: i32) void {
        if (v >= -128 and v <= 127) {
            self.byte(0x6A);
            self.byte(#trunc(u8, #bit_cast(u32, v)));
        } else {
            self.byte(0x68);
            self.dword(#bit_cast(u32, v));
        }
    }

    pub fn pop(self: *Asm, r: Reg) void {
        self.rex(false, 0, 0, r as u8, false);
        self.byte(0x58 + r.low());
    }

    // ------------------------------------------------------------ 算术

    pub const Alu = enum(u8) { add = 0, or_ = 1, adc = 2, sbb = 3, and_ = 4, sub = 5, xor = 6, cmp = 7 };

    pub fn alu_rr(self: *Asm, op: Alu, w: Width, dst: Reg, src: Reg) void {
        const code: u8 = ((op as u8) << 3) | (if (w == .b) 0 else 1);
        self.op_rm(w, 0, &.{code}, src as u8, .{ .reg = dst as u8 }, 0);
    }

    pub fn alu_rm(self: *Asm, op: Alu, w: Width, dst: Reg, m: Mem) void {
        const code: u8 = ((op as u8) << 3) | (if (w == .b) 2 else 3);
        self.op_rm(w, 0, &.{code}, dst as u8, .{ .mem = m }, 0);
    }

    pub fn alu_ri(self: *Asm, op: Alu, w: Width, dst: Reg, v: i32) void {
        self.alu_imm(op, w, .{ .reg = dst as u8 }, v);
    }

    // 寄存器的值和内存运算、结果写回内存（add [m], r 这些）
    pub fn alu_mr(self: *Asm, op: Alu, w: Width, m: Mem, src: Reg) void {
        const code: u8 = ((op as u8) << 3) | (if (w == .b) 0 else 1);
        self.op_rm(w, 0, &.{code}, src as u8, .{ .mem = m }, 0);
    }

    pub fn alu_mi(self: *Asm, op: Alu, w: Width, m: Mem, v: i32) void {
        self.alu_imm(op, w, .{ .mem = m }, v);
    }

    fn alu_imm(self: *Asm, op: Alu, w: Width, rm: Rm, v: i32) void {
        if (w == .b) {
            self.op_ext(w, &.{0x80}, op as u8, rm, 1);
            self.byte(#trunc(u8, #bit_cast(u32, v)));
        } else if (v >= -128 and v <= 127) {
            self.op_ext(w, &.{0x83}, op as u8, rm, 1);
            self.byte(#trunc(u8, #bit_cast(u32, v)));
        } else {
            self.op_ext(w, &.{0x81}, op as u8, rm, if (w == .w) 2 else 4);
            self.imm(if (w == .w) .w else .d, v as i64);
        }
    }

    // test rm, imm（立即数按宽度：1、2、4 字节）
    pub fn test_ri(self: *Asm, w: Width, rm: Rm, v: i32) void {
        const n: u8 = if (w == .b) 1 else if (w == .w) 2 else 4;
        self.op_ext(w, if (w == .b) &.{0xF6} else &.{0xF7}, 0, rm, n);
        const u = #bit_cast(u32, v);
        if (n == 1) self.byte(#trunc(u8, u)) else if (n == 2) self.code.append_slice(&.{ #trunc(u8, u), #trunc(u8, u >> 8) }) else self.dword(u);
    }

    // inc / dec rm
    pub fn inc_dec(self: *Asm, dec: bool, w: Width, rm: Rm) void {
        self.op_ext(w, if (w == .b) &.{0xFE} else &.{0xFF}, if (dec) 1 else 0, rm, 0);
    }

    // 移 1 位（D0 / D1，汇编器的 shl $1 / shl 一个操作数）
    pub fn shift_1(self: *Asm, op: Shift, w: Width, rm: Rm) void {
        self.op_ext(w, if (w == .b) &.{0xD0} else &.{0xD1}, op as u8, rm, 0);
    }

    // 只带操作码扩展、操作数是内存的那些（fnstcw D9 /7、fldcw D9 /5、call / jmp 经内存 FF /2、FF /4）
    pub fn op_mem(self: *Asm, op: []const u8, ext: u8, m: Mem) void {
        self.op_ext(.d, op, ext, .{ .mem = m }, 0);
    }

    // 原样的几个字节（汇编器的 cpuid、rep movsb 这些固定编码的指令）
    pub fn raw(self: *Asm, bytes: []const u8) void {
        self.code.append_slice(bytes);
    }

    // 跳到符号（rel32，重定位同 call）
    pub fn jmp_symbol(self: *Asm, symbol: u32) void {
        self.byte(0xE9);
        self.relocs.push(.{ .offset = self.pos(), .symbol = symbol, .kind = .plt32, .addend = -4 });
        self.dword(0);
    }

    pub fn test_rr(self: *Asm, w: Width, a: Reg, b: Reg) void {
        self.op_rm(w, 0, if (w == .b) &.{0x84} else &.{0x85}, b as u8, .{ .reg = a as u8 }, 0);
    }

    pub fn imul_rr(self: *Asm, w: Width, dst: Reg, src: Reg) void {
        self.op_rm(w, 0, &.{ 0x0F, 0xAF }, dst as u8, .{ .reg = src as u8 }, 0);
    }

    // dst = src * 立即数（6B 带 8 位的、69 带 32 位的）
    pub fn imul_rri(self: *Asm, w: Width, dst: Reg, src: Reg, v: i32) void {
        if (v >= -128 and v <= 127) {
            self.op_rm(w, 0, &.{0x6B}, dst as u8, .{ .reg = src as u8 }, 1);
            self.byte(#trunc(u8, #bit_cast(u32, v)));
        } else {
            self.op_rm(w, 0, &.{0x69}, dst as u8, .{ .reg = src as u8 }, 4);
            self.dword(#bit_cast(u32, v));
        }
    }

    // F7 那一组（8 位是 F6）：not、neg、mul（rdx:rax = rax * src）、imul（同、有符号）、div、idiv（rdx:rax / src）
    pub const Unary = enum(u8) { not = 2, neg = 3, mul = 4, imul = 5, div = 6, idiv = 7 };

    pub fn unary(self: *Asm, op: Unary, w: Width, rm: Rm) void {
        self.op_ext(w, if (w == .b) &.{0xF6} else &.{0xF7}, op as u8, rm, 0);
    }

    pub const Shift = enum(u8) { rol = 0, ror = 1, shl = 4, shr = 5, sar = 7 };

    // 按 cl 移位
    pub fn shift_cl(self: *Asm, op: Shift, w: Width, dst: Reg) void {
        self.op_ext(w, if (w == .b) &.{0xD2} else &.{0xD3}, op as u8, .{ .reg = dst as u8 }, 0);
    }

    pub fn shift_ri(self: *Asm, op: Shift, w: Width, dst: Reg, n: u8) void {
        self.op_ext(w, if (w == .b) &.{0xC0} else &.{0xC1}, op as u8, .{ .reg = dst as u8 }, 1);
        self.byte(n);
    }

    // rax 符号扩展进 rdx：cwd、cdq、cqo（有符号除法之前）
    pub fn sign_extend_rdx(self: *Asm, w: Width) void {
        switch (w) {
            .w => self.code.append_slice(&.{ 0x66, 0x99 }),
            .d => self.byte(0x99),
            .q => self.code.append_slice(&.{ 0x48, 0x99 }),
            .b => self.code.append_slice(&.{ 0x66, 0x98 }), // cbw：al → ax
        }
    }

    // 最低 / 最高的 1 在第几位（源是 0 时目的不变、ZF = 1）
    pub fn bsf(self: *Asm, w: Width, dst: Reg, src: Reg) void {
        self.op_rm(w, 0, &.{ 0x0F, 0xBC }, dst as u8, .{ .reg = src as u8 }, 0);
    }

    pub fn bsr(self: *Asm, w: Width, dst: Reg, src: Reg) void {
        self.op_rm(w, 0, &.{ 0x0F, 0xBD }, dst as u8, .{ .reg = src as u8 }, 0);
    }

    // 字节倒过来（32、64 位）
    pub fn bswap(self: *Asm, w: Width, r: Reg) void {
        self.rex(w == .q, 0, 0, r as u8, false);
        self.code.append_slice(&.{ 0x0F, 0xC8 + r.low() });
    }

    pub fn setcc(self: *Asm, c: Cond, dst: Reg) void {
        self.op_ext(.b, &.{ 0x0F, 0x90 + (c as u8) }, 0, .{ .reg = dst as u8 }, 0);
    }

    pub fn cmov(self: *Asm, c: Cond, w: Width, dst: Reg, src: Reg) void {
        self.op_rm(if (w == .b) .d else w, 0, &.{ 0x0F, 0x40 + (c as u8) }, dst as u8, .{ .reg = src as u8 }, 0);
    }

    // ------------------------------------------------------------ 跳转、调用

    pub fn jmp(self: *Asm, l: Label) void {
        self.byte(0xE9);
        self.fixups.push(.{ .at = self.pos(), .label = l });
        self.dword(0);
    }

    pub fn jcc(self: *Asm, c: Cond, l: Label) void {
        self.code.append_slice(&.{ 0x0F, 0x80 + (c as u8) });
        self.fixups.push(.{ .at = self.pos(), .label = l });
        self.dword(0);
    }

    // 调符号（rel32，重定位 plt32：静态链接时链接器直接填函数的地址）
    pub fn call(self: *Asm, symbol: u32) void {
        self.byte(0xE8);
        self.relocs.push(.{ .offset = self.pos(), .symbol = symbol, .kind = .plt32, .addend = -4 });
        self.dword(0);
    }

    pub fn call_r(self: *Asm, r: Reg) void {
        self.op_ext(.d, &.{0xFF}, 2, .{ .reg = r as u8 }, 0);
    }

    pub fn jmp_r(self: *Asm, r: Reg) void {
        self.op_ext(.d, &.{0xFF}, 4, .{ .reg = r as u8 }, 0);
    }

    // shld dst, src, cl：dst 左移、空出的低位从 src 的高位补（128 位的移位用）
    pub fn shld_cl(self: *Asm, w: Width, dst: Reg, src: Reg) void {
        self.op_rm(w, 0, &.{ 0x0F, 0xA5 }, src as u8, .{ .reg = dst as u8 }, 0);
    }

    // shrd dst, src, cl：dst 右移、空出的高位从 src 的低位补
    pub fn shrd_cl(self: *Asm, w: Width, dst: Reg, src: Reg) void {
        self.op_rm(w, 0, &.{ 0x0F, 0xAD }, src as u8, .{ .reg = dst as u8 }, 0);
    }

    // ------------------------------------------------------------ 原子操作

    // lock xadd [m], src：src 拿到旧值
    pub fn lock_xadd(self: *Asm, w: Width, m: Mem, src: Reg) void {
        self.byte(0xF0);
        self.op_rm(w, 0, if (w == .b) &.{ 0x0F, 0xC0 } else &.{ 0x0F, 0xC1 }, src as u8, .{ .mem = m }, 0);
    }

    // lock cmpxchg [m], src：[m] 等于 rax 时写 src（ZF = 1），不然 rax 拿到 [m]
    pub fn lock_cmpxchg(self: *Asm, w: Width, m: Mem, src: Reg) void {
        self.byte(0xF0);
        self.op_rm(w, 0, if (w == .b) &.{ 0x0F, 0xB0 } else &.{ 0x0F, 0xB1 }, src as u8, .{ .mem = m }, 0);
    }

    // xchg [m], src（带内存操作数时自带 lock）：src 拿到旧值
    pub fn xchg(self: *Asm, w: Width, m: Mem, src: Reg) void {
        self.op_rm(w, 0, if (w == .b) &.{0x86} else &.{0x87}, src as u8, .{ .mem = m }, 0);
    }

    pub fn mfence(self: *Asm) void {
        self.code.append_slice(&.{ 0x0F, 0xAE, 0xF0 });
    }

    pub fn pause(self: *Asm) void {
        self.code.append_slice(&.{ 0xF3, 0x90 });
    }

    pub fn ret(self: *Asm) void {
        self.byte(0xC3);
    }

    pub fn ud2(self: *Asm) void {
        self.code.append_slice(&.{ 0x0F, 0x0B });
    }

    // movdqu：16 字节整块读写（不要求对齐）
    pub fn movdqu_load(self: *Asm, dst: Xmm, m: Mem) void {
        self.op_rm(.d, 0xF3, &.{ 0x0F, 0x6F }, dst as u8, .{ .mem = m }, 0);
    }

    pub fn movdqu_store(self: *Asm, m: Mem, src: Xmm) void {
        self.op_rm(.d, 0xF3, &.{ 0x0F, 0x7F }, src as u8, .{ .mem = m }, 0);
    }

    pub fn pxor(self: *Asm, dst: Xmm, src: Xmm) void {
        self.op_rm(.d, 0x66, &.{ 0x0F, 0xEF }, dst as u8, .{ .reg = src as u8 }, 0);
    }

    // pslldq：整个寄存器左移 n 个字节
    pub fn pslldq(self: *Asm, r: Xmm, n: u8) void {
        self.op_rm(.d, 0x66, &.{ 0x0F, 0x73 }, 7, .{ .reg = r as u8 }, 1);
        self.byte(n);
    }

    // AES-NI（66 0F 38 DB…DF）：aesimc、aesenc、aesenclast、aesdec、aesdeclast
    pub fn aes(self: *Asm, op: AesOp, dst: Xmm, src: Xmm) void {
        self.op_rm(.d, 0x66, &.{ 0x0F, 0x38, op as u8 }, dst as u8, .{ .reg = src as u8 }, 0);
    }

    pub fn aeskeygenassist(self: *Asm, dst: Xmm, src: Xmm, imm: u8) void {
        self.op_rm(.d, 0x66, &.{ 0x0F, 0x3A, 0xDF }, dst as u8, .{ .reg = src as u8 }, 1);
        self.byte(imm);
    }

    // pclmulqdq：imm 的第 0 位选 dst 的哪个 64 位、第 4 位选 src 的
    pub fn pclmulqdq(self: *Asm, dst: Xmm, src: Xmm, imm: u8) void {
        self.op_rm(.d, 0x66, &.{ 0x0F, 0x3A, 0x44 }, dst as u8, .{ .reg = src as u8 }, 1);
        self.byte(imm);
    }

    // vfmadd213sd / ss dst, a, b：dst = a * dst + b（只舍入一次；VEX 三字节，只用 xmm0～xmm7）
    pub fn vfmadd213(self: *Asm, double: bool, dst: Xmm, a: Xmm, b: Xmm) void {
        self.byte(0xC4);
        self.byte(0xE2); // R X B 取反都是 1，0F38 表
        self.byte((if (double) 0x80 else 0) | ((~(a as u8) & 0xF) << 3) | 1); // W、vvvv（取反）、L = 0、pp = 66
        self.byte(0xA9);
        self.byte(0xC0 | ((dst as u8 & 7) << 3) | (b as u8 & 7));
    }

    // ------------------------------------------------------------ AVX / AVX2（VEX 编码；vector.bsl 用）

    // VEX 前缀 + 操作码 + ModRM：map 是 1（0F）、2（0F38）、3（0F3A）；pp 是 0、1（66）、2（F3）、3（F2）；wide 是 W；
    // l 是 256 位（ymm）；reg 是 ModRM.reg（寄存器或者 /n 的扩展）、vvvv 是第二个源（没有的给 0）、rm 是寄存器或内存
    pub fn vex(self: *Asm, map: u8, pp: u8, wide: bool, l: bool, op: u8, reg: u8, vvvv: u8, rm: Rm, trailing: u8) void {
        if (rm == .mem and rm.mem.seg != 0) self.byte(rm.mem.seg);
        const x: u8 = if (rm == .mem) (if (rm.mem.index) |i| i as u8 else 0) else 0;
        const b: u8 = switch (rm) {
            .reg => |r| r,
            .mem => |m| if (m.base) |bs| bs as u8 else 0,
        };
        const nr: u8 = ((reg >> 3) & 1) ^ 1; // R、X、B 是取反的
        const nx: u8 = ((x >> 3) & 1) ^ 1;
        const nb: u8 = ((b >> 3) & 1) ^ 1;
        const tail: u8 = (((vvvv & 0xF) ^ 0xF) << 3) | (if (l) 4 else 0) | pp;
        if (map == 1 and nx == 1 and nb == 1 and !wide) { // 两字节的 C5
            self.byte(0xC5);
            self.byte((nr << 7) | tail);
        } else {
            self.byte(0xC4);
            self.byte((nr << 7) | (nx << 6) | (nb << 5) | map);
            self.byte((if (wide) 0x80 else 0) | tail);
        }
        self.byte(op);
        self.modrm(reg, rm, trailing);
    }

    // vmovdqu x/ymm, [m] / [m], x/ymm
    pub fn vmovdqu_load(self: *Asm, l: bool, dst: Xmm, m: Mem) void {
        self.vex(1, 2, false, l, 0x6F, dst as u8, 0, .{ .mem = m }, 0);
    }

    pub fn vmovdqu_store(self: *Asm, l: bool, m: Mem, src: Xmm) void {
        self.vex(1, 2, false, l, 0x7F, src as u8, 0, .{ .mem = m }, 0);
    }

    // 三操作数的运算 dst = a op b（b 是寄存器或内存）
    pub fn vop(self: *Asm, map: u8, pp: u8, wide: bool, l: bool, op: u8, dst: Xmm, a: Xmm, b: Rm) void {
        self.vex(map, pp, wide, l, op, dst as u8, a as u8, b, 0);
    }

    // 按立即数移位（66 0F 71 / 72 / 73 /ext ib）：dst（vvvv）= src（rm）移 n 位
    pub fn vshift_imm(self: *Asm, l: bool, op: u8, ext: u8, dst: Xmm, src: Xmm, n: u8) void {
        self.vex(1, 1, false, l, op, ext, dst as u8, .{ .reg = src as u8 }, 1);
        self.byte(n);
    }

    // vmovd / vmovq xmm, r32 / r64（高位清零）
    pub fn vmov_from_gpr(self: *Asm, q: bool, dst: Xmm, src: Reg) void {
        self.vex(1, 1, q, false, 0x6E, dst as u8, 0, .{ .reg = src as u8 }, 0);
    }

    // vzeroupper：用过 ymm 以后、回到 SSE 的指令（标量浮点）和调用以前，免得切换的代价
    pub fn vzeroupper(self: *Asm) void {
        self.code.append_slice(&.{ 0xC5, 0xF8, 0x77 });
    }

    // xmm 和内存之间（0F 10 / 11 movups、0F 28 / 29 movaps、F3 0F 6F / 7F movdqu、66 0F 6F / 7F movdqa）：op 是第二个操作码字节
    pub fn xmm_mem(self: *Asm, prefix: u8, op: u8, x: u8, m: Mem) void {
        self.op_rm(.d, prefix, &.{ 0x0F, op }, x, .{ .mem = m }, 0);
    }

    // stmxcsr / ldmxcsr m32：MXCSR 写进内存、从内存读回来
    pub fn stmxcsr(self: *Asm, m: Mem) void {
        self.op_rm(.d, 0, &.{ 0x0F, 0xAE }, 3, .{ .mem = m }, 0);
    }

    pub fn ldmxcsr(self: *Asm, m: Mem) void {
        self.op_rm(.d, 0, &.{ 0x0F, 0xAE }, 2, .{ .mem = m }, 0);
    }

    pub fn int3(self: *Asm) void {
        self.byte(0xCC);
    }

    // ------------------------------------------------------------ SSE 的标量浮点（f32 是 ss，f64 是 sd）

    pub const Fop = enum(u8) { sqrt = 0x51, add = 0x58, mul = 0x59, sub = 0x5C, min = 0x5D, div = 0x5E, max = 0x5F };

    fn fprefix(double: bool) u8 {
        return if (double) 0xF2 else 0xF3;
    }

    pub fn fload(self: *Asm, double: bool, dst: Xmm, m: Mem) void {
        self.op_rm(.d, fprefix(double), &.{ 0x0F, 0x10 }, dst as u8, .{ .mem = m }, 0);
    }

    pub fn fstore(self: *Asm, double: bool, m: Mem, src: Xmm) void {
        self.op_rm(.d, fprefix(double), &.{ 0x0F, 0x11 }, src as u8, .{ .mem = m }, 0);
    }

    pub fn fmov(self: *Asm, dst: Xmm, src: Xmm) void { // movaps：整个寄存器
        self.op_rm(.d, 0, &.{ 0x0F, 0x28 }, dst as u8, .{ .reg = src as u8 }, 0);
    }

    pub fn farith(self: *Asm, op: Fop, double: bool, dst: Xmm, src: Xmm) void {
        self.op_rm(.d, fprefix(double), &.{ 0x0F, op as u8 }, dst as u8, .{ .reg = src as u8 }, 0);
    }

    // 比较，结果在标志里（无序时 ZF、PF、CF 都置 1）
    pub fn ucomi(self: *Asm, double: bool, a: Xmm, b: Xmm) void {
        self.op_rm(.d, if (double) 0x66 else 0, &.{ 0x0F, 0x2E }, a as u8, .{ .reg = b as u8 }, 0);
    }

    // 整数（w：4、8 字节）转浮点
    pub fn int_to_float(self: *Asm, double: bool, w: Width, dst: Xmm, src: Reg) void {
        self.op_rm(w, fprefix(double), &.{ 0x0F, 0x2A }, dst as u8, .{ .reg = src as u8 }, 0);
    }

    // 浮点向零截断成整数（越界是 0x80…0）
    pub fn float_to_int(self: *Asm, double: bool, w: Width, dst: Reg, src: Xmm) void {
        self.op_rm(w, fprefix(double), &.{ 0x0F, 0x2C }, dst as u8, .{ .reg = src as u8 }, 0);
    }

    // f64 → f32（cvtsd2ss）、f32 → f64（cvtss2sd）
    pub fn float_resize(self: *Asm, to_double: bool, dst: Xmm, src: Xmm) void {
        self.op_rm(.d, fprefix(!to_double), &.{ 0x0F, 0x5A }, dst as u8, .{ .reg = src as u8 }, 0);
    }

    // 位模式在通用寄存器和 xmm 之间搬（movd / movq）
    pub fn gpr_to_xmm(self: *Asm, w: Width, dst: Xmm, src: Reg) void {
        self.op_rm(w, 0x66, &.{ 0x0F, 0x6E }, dst as u8, .{ .reg = src as u8 }, 0);
    }

    pub fn xmm_to_gpr(self: *Asm, w: Width, dst: Reg, src: Xmm) void {
        self.op_rm(w, 0x66, &.{ 0x0F, 0x7E }, src as u8, .{ .reg = dst as u8 }, 0);
    }

    // 按位：xorps / andps（f32）、xorpd / andpd（f64）；取负、绝对值用
    pub fn fxor(self: *Asm, double: bool, dst: Xmm, src: Xmm) void {
        self.op_rm(.d, if (double) 0x66 else 0, &.{ 0x0F, 0x57 }, dst as u8, .{ .reg = src as u8 }, 0);
    }

    pub fn fand(self: *Asm, double: bool, dst: Xmm, src: Xmm) void {
        self.op_rm(.d, if (double) 0x66 else 0, &.{ 0x0F, 0x54 }, dst as u8, .{ .reg = src as u8 }, 0);
    }
};

// ModRM 的 rm 一侧：寄存器（编号）或内存
pub const Rm = union(enum) {
    reg: u8,
    mem: Mem,
};

fn sib(scale: u8, index: Reg, base: u8) u8 {
    const ss: u8 = switch (scale) {
        2 => 1,
        4 => 2,
        8 => 3,
        else => 0,
    };
    return (ss << 6) | (index.low() << 3) | (base & 7);
}

// ---------------------------------------------------------------- 测试：标签和重定位（手写的）

test "x64 编码：跳转回填到标签，调用和 rip 相对的访问留重定位（加数算上后面的立即数）" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    const top = a.label();
    a.bind(top);
    a.ret();
    const end = a.label();
    a.jcc(.e, end);
    a.jmp(top);
    a.bind(end);
    a.call(3);
    a.store_imm(.d, Mem.global(5, 8), 1);
    try a.finish();
    try #expect(a.bytes() == &.{ 0xc3, 0x0f, 0x84, 0x05, 0x00, 0x00, 0x00, 0xe9, 0xf4, 0xff, 0xff, 0xff, 0xe8, 0x00, 0x00, 0x00, 0x00, 0xc7, 0x05, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 });
    const r = a.relocs.items();
    try #expect(r.len == 2);
    try #expect(r[0].offset == 13 and r[0].symbol == 3 and r[0].kind == .plt32 and r[0].addend == -4);
    try #expect(r[1].offset == 19 and r[1].symbol == 5 and r[1].kind == .pc32 and r[1].addend == 0);
}

// ---------------------------------------------------------------- 测试（期望的字节：同样的指令用 clang 汇编、llvm-objdump 读出；tools/gen/x64_vectors.py 生成，别手改）

fn same(a: *const Asm, from: u32, want: []const u8) bool {
    return a.bytes()[from..] == want;
}

test "x64 编码：传送" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    a.mov_rr(.q, .rax, .rbx);
    try #expect(same(&a, at, &.{ 0x48, 0x89, 0xd8 })); // mov rax, rbx
    at = a.pos();
    a.mov_rr(.d, .r8, .rsi);
    try #expect(same(&a, at, &.{ 0x41, 0x89, 0xf0 })); // mov r8d, esi
    at = a.pos();
    a.mov_rr(.b, .rsi, .rax);
    try #expect(same(&a, at, &.{ 0x40, 0x88, 0xc6 })); // mov sil, al
    at = a.pos();
    a.mov_rr(.w, .r15, .rcx);
    try #expect(same(&a, at, &.{ 0x66, 0x41, 0x89, 0xcf })); // mov r15w, cx
    at = a.pos();
    a.load(.q, .rax, Mem.at(.rbp, -8));
    try #expect(same(&a, at, &.{ 0x48, 0x8b, 0x45, 0xf8 })); // mov rax, qword ptr [rbp - 8]
    at = a.pos();
    a.load(.d, .r12, Mem.at(.rsp, 16));
    try #expect(same(&a, at, &.{ 0x44, 0x8b, 0x64, 0x24, 0x10 })); // mov r12d, dword ptr [rsp + 16]
    at = a.pos();
    a.load(.q, .rdx, Mem.at(.r13, 0));
    try #expect(same(&a, at, &.{ 0x49, 0x8b, 0x55, 0x00 })); // mov rdx, qword ptr [r13]
    at = a.pos();
    a.load(.b, .rdi, Mem.at(.r12, 0));
    try #expect(same(&a, at, &.{ 0x41, 0x8a, 0x3c, 0x24 })); // mov dil, byte ptr [r12]
    at = a.pos();
    a.load(.q, .rax, .{ .base = .rbx, .index = .rcx, .scale = 8, .disp = 0x1000 });
    try #expect(same(&a, at, &.{ 0x48, 0x8b, 0x84, 0xcb, 0x00, 0x10, 0x00, 0x00 })); // mov rax, qword ptr [rbx + 8*rcx + 0x1000]
    at = a.pos();
    a.store(.q, Mem.at(.rbp, -400), .r9);
    try #expect(same(&a, at, &.{ 0x4c, 0x89, 0x8d, 0x70, 0xfe, 0xff, 0xff })); // mov qword ptr [rbp - 400], r9
    at = a.pos();
    a.store(.w, Mem.at(.rax, 2), .rdx);
    try #expect(same(&a, at, &.{ 0x66, 0x89, 0x50, 0x02 })); // mov word ptr [rax + 2], dx
    at = a.pos();
    a.mov_ri(.q, .rax, 1);
    try #expect(same(&a, at, &.{ 0x48, 0xc7, 0xc0, 0x01, 0x00, 0x00, 0x00 })); // mov rax, 1
    at = a.pos();
    a.mov_ri(.q, .r10, 0xffffffff);
    try #expect(same(&a, at, &.{ 0x41, 0xba, 0xff, 0xff, 0xff, 0xff })); // mov r10d, 0xffffffff
    at = a.pos();
    a.mov_ri(.q, .rcx, 0x123456789);
    try #expect(same(&a, at, &.{ 0x48, 0xb9, 0x89, 0x67, 0x45, 0x23, 0x01, 0x00, 0x00, 0x00 })); // movabs rcx, 0x123456789
    at = a.pos();
    a.mov_ri(.d, .rdi, -1);
    try #expect(same(&a, at, &.{ 0xbf, 0xff, 0xff, 0xff, 0xff })); // mov edi, -1
    at = a.pos();
    a.mov_ri(.b, .rsi, 5);
    try #expect(same(&a, at, &.{ 0x40, 0xb6, 0x05 })); // mov sil, 5
    at = a.pos();
    a.mov_ri(.w, .rax, 0x1234);
    try #expect(same(&a, at, &.{ 0x66, 0xb8, 0x34, 0x12 })); // mov ax, 0x1234
    at = a.pos();
    a.store_imm(.q, Mem.at(.rbp, -16), -1);
    try #expect(same(&a, at, &.{ 0x48, 0xc7, 0x45, 0xf0, 0xff, 0xff, 0xff, 0xff })); // mov qword ptr [rbp - 16], -1
    at = a.pos();
    a.store_imm(.b, Mem.at(.rsp, 0), 7);
    try #expect(same(&a, at, &.{ 0xc6, 0x04, 0x24, 0x07 })); // mov byte ptr [rsp], 7
    at = a.pos();
    a.movzx(.d, .b, .rax, .{ .reg = 6 });
    try #expect(same(&a, at, &.{ 0x40, 0x0f, 0xb6, 0xc6 })); // movzx eax, sil
    at = a.pos();
    a.movzx(.q, .w, .r9, .{ .mem = Mem.at(.rbp, -2) });
    try #expect(same(&a, at, &.{ 0x4c, 0x0f, 0xb7, 0x4d, 0xfe })); // movzx r9, word ptr [rbp - 2]
    at = a.pos();
    a.movsx(.q, .b, .rax, .{ .reg = 0 });
    try #expect(same(&a, at, &.{ 0x48, 0x0f, 0xbe, 0xc0 })); // movsx rax, al
    at = a.pos();
    a.movsx(.q, .d, .rcx, .{ .reg = 2 });
    try #expect(same(&a, at, &.{ 0x48, 0x63, 0xca })); // movsxd rcx, edx
    at = a.pos();
    a.movsx(.d, .w, .r8, .{ .mem = Mem.at(.rax, 0) });
    try #expect(same(&a, at, &.{ 0x44, 0x0f, 0xbf, 0x00 })); // movsx r8d, word ptr [rax]
    at = a.pos();
    a.lea(.rax, Mem.at(.rbp, -32));
    try #expect(same(&a, at, &.{ 0x48, 0x8d, 0x45, 0xe0 })); // lea rax, [rbp - 32]
    at = a.pos();
    a.lea(.r11, Mem.at(.rsp, 8));
    try #expect(same(&a, at, &.{ 0x4c, 0x8d, 0x5c, 0x24, 0x08 })); // lea r11, [rsp + 8]
    at = a.pos();
    a.thread_pointer(.rax);
    try #expect(same(&a, at, &.{ 0x64, 0x48, 0x8b, 0x04, 0x25, 0x00, 0x00, 0x00, 0x00 })); // mov rax, qword ptr fs:[0]
    at = a.pos();
    a.thread_pointer(.r9);
    try #expect(same(&a, at, &.{ 0x64, 0x4c, 0x8b, 0x0c, 0x25, 0x00, 0x00, 0x00, 0x00 })); // mov r9, qword ptr fs:[0]
    at = a.pos();
    a.push(.rbp);
    try #expect(same(&a, at, &.{0x55})); // push rbp
    at = a.pos();
    a.push(.r12);
    try #expect(same(&a, at, &.{ 0x41, 0x54 })); // push r12
    at = a.pos();
    a.pop(.r15);
    try #expect(same(&a, at, &.{ 0x41, 0x5f })); // pop r15
}

test "x64 编码：算术" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    a.alu_rr(.add, .q, .rax, .rcx);
    try #expect(same(&a, at, &.{ 0x48, 0x01, 0xc8 })); // add rax, rcx
    at = a.pos();
    a.alu_rr(.sub, .d, .r10, .r11);
    try #expect(same(&a, at, &.{ 0x45, 0x29, 0xda })); // sub r10d, r11d
    at = a.pos();
    a.alu_rr(.cmp, .b, .rsi, .rdi);
    try #expect(same(&a, at, &.{ 0x40, 0x38, 0xfe })); // cmp sil, dil
    at = a.pos();
    a.alu_rr(.xor, .d, .rax, .rax);
    try #expect(same(&a, at, &.{ 0x31, 0xc0 })); // xor eax, eax
    at = a.pos();
    a.alu_rm(.add, .q, .rax, Mem.at(.rbp, -8));
    try #expect(same(&a, at, &.{ 0x48, 0x03, 0x45, 0xf8 })); // add rax, qword ptr [rbp - 8]
    at = a.pos();
    a.alu_ri(.and_, .q, .rcx, 0xff);
    try #expect(same(&a, at, &.{ 0x48, 0x81, 0xe1, 0xff, 0x00, 0x00, 0x00 })); // and rcx, 0xff
    at = a.pos();
    a.alu_ri(.cmp, .d, .rdx, 7);
    try #expect(same(&a, at, &.{ 0x83, 0xfa, 0x07 })); // cmp edx, 7
    at = a.pos();
    a.alu_ri(.sub, .q, .rsp, 40);
    try #expect(same(&a, at, &.{ 0x48, 0x83, 0xec, 0x28 })); // sub rsp, 40
    at = a.pos();
    a.alu_ri(.add, .w, .rcx, 1000);
    try #expect(same(&a, at, &.{ 0x66, 0x81, 0xc1, 0xe8, 0x03 })); // add cx, 1000
    at = a.pos();
    a.alu_ri(.cmp, .b, .rcx, 9);
    try #expect(same(&a, at, &.{ 0x80, 0xf9, 0x09 })); // cmp cl, 9
    at = a.pos();
    a.alu_mi(.cmp, .q, Mem.at(.rbp, -8), 0);
    try #expect(same(&a, at, &.{ 0x48, 0x83, 0x7d, 0xf8, 0x00 })); // cmp qword ptr [rbp - 8], 0
    at = a.pos();
    a.test_rr(.q, .rax, .rax);
    try #expect(same(&a, at, &.{ 0x48, 0x85, 0xc0 })); // test rax, rax
    at = a.pos();
    a.test_rr(.b, .rdi, .rdi);
    try #expect(same(&a, at, &.{ 0x40, 0x84, 0xff })); // test dil, dil
    at = a.pos();
    a.imul_rr(.q, .rax, .r8);
    try #expect(same(&a, at, &.{ 0x49, 0x0f, 0xaf, 0xc0 })); // imul rax, r8
    at = a.pos();
    a.imul_rri(.q, .rcx, .rcx, 24);
    try #expect(same(&a, at, &.{ 0x48, 0x6b, 0xc9, 0x18 })); // imul rcx, rcx, 24
    at = a.pos();
    a.imul_rri(.q, .rax, .rdx, 1000);
    try #expect(same(&a, at, &.{ 0x48, 0x69, 0xc2, 0xe8, 0x03, 0x00, 0x00 })); // imul rax, rdx, 1000
    at = a.pos();
    a.unary(.neg, .q, .{ .reg = 1 });
    try #expect(same(&a, at, &.{ 0x48, 0xf7, 0xd9 })); // neg rcx
    at = a.pos();
    a.unary(.not, .d, .{ .reg = 8 });
    try #expect(same(&a, at, &.{ 0x41, 0xf7, 0xd0 })); // not r8d
    at = a.pos();
    a.unary(.idiv, .q, .{ .reg = 3 });
    try #expect(same(&a, at, &.{ 0x48, 0xf7, 0xfb })); // idiv rbx
    at = a.pos();
    a.unary(.div, .b, .{ .reg = 1 });
    try #expect(same(&a, at, &.{ 0xf6, 0xf1 })); // div cl
    at = a.pos();
    a.unary(.mul, .q, .{ .mem = Mem.at(.rbp, -8) });
    try #expect(same(&a, at, &.{ 0x48, 0xf7, 0x65, 0xf8 })); // mul qword ptr [rbp - 8]
    at = a.pos();
    a.shift_cl(.shl, .q, .rax);
    try #expect(same(&a, at, &.{ 0x48, 0xd3, 0xe0 })); // shl rax, cl
    at = a.pos();
    a.shift_cl(.sar, .d, .r9);
    try #expect(same(&a, at, &.{ 0x41, 0xd3, 0xf9 })); // sar r9d, cl
    at = a.pos();
    a.shift_ri(.shr, .q, .rdx, 3);
    try #expect(same(&a, at, &.{ 0x48, 0xc1, 0xea, 0x03 })); // shr rdx, 3
    at = a.pos();
    a.shift_ri(.rol, .b, .rsi, 2);
    try #expect(same(&a, at, &.{ 0x40, 0xc0, 0xc6, 0x02 })); // rol sil, 2
    at = a.pos();
    a.sign_extend_rdx(.q);
    try #expect(same(&a, at, &.{ 0x48, 0x99 })); // cqo
    at = a.pos();
    a.sign_extend_rdx(.d);
    try #expect(same(&a, at, &.{0x99})); // cdq
    at = a.pos();
    a.setcc(.e, .rax);
    try #expect(same(&a, at, &.{ 0x0f, 0x94, 0xc0 })); // sete al
    at = a.pos();
    a.setcc(.l, .rsi);
    try #expect(same(&a, at, &.{ 0x40, 0x0f, 0x9c, 0xc6 })); // setl sil
    at = a.pos();
    a.setcc(.a, .r9);
    try #expect(same(&a, at, &.{ 0x41, 0x0f, 0x97, 0xc1 })); // seta r9b
    at = a.pos();
    a.cmov(.ne, .q, .rax, .rcx);
    try #expect(same(&a, at, &.{ 0x48, 0x0f, 0x45, 0xc1 })); // cmovne rax, rcx
    at = a.pos();
    a.bsf(.q, .rax, .rcx);
    try #expect(same(&a, at, &.{ 0x48, 0x0f, 0xbc, 0xc1 })); // bsf rax, rcx
    at = a.pos();
    a.bsr(.d, .r9, .rdx);
    try #expect(same(&a, at, &.{ 0x44, 0x0f, 0xbd, 0xca })); // bsr r9d, edx
    at = a.pos();
    a.bswap(.q, .rax);
    try #expect(same(&a, at, &.{ 0x48, 0x0f, 0xc8 })); // bswap rax
    at = a.pos();
    a.bswap(.d, .r10);
    try #expect(same(&a, at, &.{ 0x41, 0x0f, 0xca })); // bswap r10d
}

test "x64 编码：AVX / AVX2（对照 clang 汇编出的字节）" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    a.vmovdqu_load(true, .xmm0, Mem.at(.rax, 0));
    try #expect(same(&a, at, &.{ 0xc5, 0xfe, 0x6f, 0x00 })); // vmovdqu ymm0, [rax]
    at = a.pos();
    a.vmovdqu_store(true, Mem.at(.rbp, -0x40), .xmm0);
    try #expect(same(&a, at, &.{ 0xc5, 0xfe, 0x7f, 0x45, 0xc0 })); // vmovdqu [rbp - 0x40], ymm0
    at = a.pos();
    a.vop(1, 1, false, true, 0xFE, .xmm0, .xmm0, .{ .mem = Mem.at(.rsp, 0x10) });
    try #expect(same(&a, at, &.{ 0xc5, 0xfd, 0xfe, 0x44, 0x24, 0x10 })); // vpaddd ymm0, ymm0, [rsp + 0x10]
    at = a.pos();
    a.vop(1, 1, false, false, 0xEF, .xmm1, .xmm1, .{ .reg = 1 });
    try #expect(same(&a, at, &.{ 0xc5, 0xf1, 0xef, 0xc9 })); // vpxor xmm1, xmm1, xmm1
    at = a.pos();
    a.vshift_imm(true, 0x72, 2, .xmm0, .xmm0, 7);
    try #expect(same(&a, at, &.{ 0xc5, 0xfd, 0x72, 0xd0, 0x07 })); // vpsrld ymm0, ymm0, 7
    at = a.pos();
    a.vshift_imm(false, 0x73, 6, .xmm0, .xmm0, 3);
    try #expect(same(&a, at, &.{ 0xc5, 0xf9, 0x73, 0xf0, 0x03 })); // vpsllq xmm0, xmm0, 3
    at = a.pos();
    a.vop(2, 1, false, true, 0x46, .xmm0, .xmm0, .{ .mem = Mem.at(.r12, 0) });
    try #expect(same(&a, at, &.{ 0xc4, 0xc2, 0x7d, 0x46, 0x04, 0x24 })); // vpsravd ymm0, ymm0, [r12]
    at = a.pos();
    a.vop(2, 1, true, true, 0x47, .xmm0, .xmm0, .{ .mem = Mem.at(.r13, 8) });
    try #expect(same(&a, at, &.{ 0xc4, 0xc2, 0xfd, 0x47, 0x45, 0x08 })); // vpsllvq ymm0, ymm0, [r13 + 8]
    at = a.pos();
    a.vop(2, 1, false, true, 0x40, .xmm0, .xmm0, .{ .mem = Mem.at(.rcx, 0) });
    try #expect(same(&a, at, &.{ 0xc4, 0xe2, 0x7d, 0x40, 0x01 })); // vpmulld ymm0, ymm0, [rcx]
    at = a.pos();
    a.vmov_from_gpr(true, .xmm1, .rax);
    try #expect(same(&a, at, &.{ 0xc4, 0xe1, 0xf9, 0x6e, 0xc8 })); // vmovq xmm1, rax
    at = a.pos();
    a.vop(1, 1, false, true, 0xD2, .xmm0, .xmm0, .{ .reg = 1 });
    try #expect(same(&a, at, &.{ 0xc5, 0xfd, 0xd2, 0xc1 })); // vpsrld ymm0, ymm0, xmm1
    at = a.pos();
    a.vop(1, 0, false, true, 0x58, .xmm0, .xmm0, .{ .mem = .{ .base = .r9, .index = .r10, .scale = 4 } });
    try #expect(same(&a, at, &.{ 0xc4, 0x81, 0x7c, 0x58, 0x04, 0x91 })); // vaddps ymm0, ymm0, [r9 + r10 * 4]
    at = a.pos();
    a.vop(1, 1, false, false, 0x5E, .xmm0, .xmm0, .{ .mem = Mem.at(.rax, 0) });
    try #expect(same(&a, at, &.{ 0xc5, 0xf9, 0x5e, 0x00 })); // vdivpd xmm0, xmm0, [rax]
    at = a.pos();
    a.vop(1, 1, false, true, 0x76, .xmm1, .xmm1, .{ .reg = 1 });
    try #expect(same(&a, at, &.{ 0xc5, 0xf5, 0x76, 0xc9 })); // vpcmpeqd ymm1, ymm1, ymm1
    at = a.pos();
    a.vzeroupper();
    try #expect(same(&a, at, &.{ 0xc5, 0xf8, 0x77 }));
}

test "x64 编码：双精度移位" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    a.shld_cl(.q, .rdx, .rax);
    try #expect(same(&a, at, &.{ 0x48, 0x0f, 0xa5, 0xc2 })); // shld rdx, rax, cl
    at = a.pos();
    a.shrd_cl(.q, .rax, .rdx);
    try #expect(same(&a, at, &.{ 0x48, 0x0f, 0xad, 0xd0 })); // shrd rax, rdx, cl
    at = a.pos();
    a.shld_cl(.q, .r9, .r10);
    try #expect(same(&a, at, &.{ 0x4d, 0x0f, 0xa5, 0xd1 })); // shld r9, r10, cl
}

test "x64 编码：Windows 的尾声和线程局部变量" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    a.lea(.rsp, Mem.at(.rbp, 0));
    try #expect(same(&a, at, &.{ 0x48, 0x8d, 0x65, 0x00 })); // lea rsp, [rbp]
    at = a.pos();
    a.load(.q, .rax, .{ .base = .rax, .index = .r11, .scale = 8 });
    try #expect(same(&a, at, &.{ 0x4a, 0x8b, 0x04, 0xd8 })); // mov rax, qword ptr [rax + 8*r11]
    at = a.pos();
    a.load(.d, .r11, .{ .base = .rcx, .index = .rdx, .scale = 4, .disp = 16 });
    try #expect(same(&a, at, &.{ 0x44, 0x8b, 0x5c, 0x91, 0x10 })); // mov r11d, dword ptr [rcx + 4*rdx + 16]
}

test "x64 编码：原子操作" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    a.lock_xadd(.q, Mem.at(.rdx, 0), .rax);
    try #expect(same(&a, at, &.{ 0xf0, 0x48, 0x0f, 0xc1, 0x02 })); // lock xadd qword ptr [rdx], rax
    at = a.pos();
    a.lock_xadd(.d, Mem.at(.rcx, 8), .r9);
    try #expect(same(&a, at, &.{ 0xf0, 0x44, 0x0f, 0xc1, 0x49, 0x08 })); // lock xadd dword ptr [rcx + 8], r9d
    at = a.pos();
    a.lock_cmpxchg(.q, Mem.at(.rdx, 0), .rcx);
    try #expect(same(&a, at, &.{ 0xf0, 0x48, 0x0f, 0xb1, 0x0a })); // lock cmpxchg qword ptr [rdx], rcx
    at = a.pos();
    a.lock_cmpxchg(.b, Mem.at(.rdx, 0), .rsi);
    try #expect(same(&a, at, &.{ 0xf0, 0x40, 0x0f, 0xb0, 0x32 })); // lock cmpxchg byte ptr [rdx], sil
    at = a.pos();
    a.xchg(.q, Mem.at(.rdx, 0), .rax);
    try #expect(same(&a, at, &.{ 0x48, 0x87, 0x02 })); // xchg qword ptr [rdx], rax
    at = a.pos();
    a.xchg(.w, Mem.at(.r8, 0), .rcx);
    try #expect(same(&a, at, &.{ 0x66, 0x41, 0x87, 0x08 })); // xchg word ptr [r8], cx
    at = a.pos();
    a.mfence();
    try #expect(same(&a, at, &.{ 0x0f, 0xae, 0xf0 })); // mfence
    at = a.pos();
    a.pause();
    try #expect(same(&a, at, &.{ 0xf3, 0x90 })); // pause
}

test "x64 编码：跳转和调用" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    a.ret();
    try #expect(same(&a, at, &.{0xc3})); // ret
    at = a.pos();
    a.ud2();
    try #expect(same(&a, at, &.{ 0x0f, 0x0b })); // ud2
    at = a.pos();
    a.int3();
    try #expect(same(&a, at, &.{0xcc})); // int3
    at = a.pos();
    a.call_r(.rax);
    try #expect(same(&a, at, &.{ 0xff, 0xd0 })); // call rax
    at = a.pos();
    a.call_r(.r11);
    try #expect(same(&a, at, &.{ 0x41, 0xff, 0xd3 })); // call r11
    at = a.pos();
    a.jmp_r(.rcx);
    try #expect(same(&a, at, &.{ 0xff, 0xe1 })); // jmp rcx
}

test "x64 编码：浮点" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    a.fload(true, .xmm0, Mem.at(.rbp, -8));
    try #expect(same(&a, at, &.{ 0xf2, 0x0f, 0x10, 0x45, 0xf8 })); // movsd xmm0, qword ptr [rbp - 8]
    at = a.pos();
    a.fstore(false, Mem.at(.rsp, 4), .xmm9);
    try #expect(same(&a, at, &.{ 0xf3, 0x44, 0x0f, 0x11, 0x4c, 0x24, 0x04 })); // movss dword ptr [rsp + 4], xmm9
    at = a.pos();
    a.fmov(.xmm1, .xmm10);
    try #expect(same(&a, at, &.{ 0x41, 0x0f, 0x28, 0xca })); // movaps xmm1, xmm10
    at = a.pos();
    a.farith(.add, true, .xmm0, .xmm1);
    try #expect(same(&a, at, &.{ 0xf2, 0x0f, 0x58, 0xc1 })); // addsd xmm0, xmm1
    at = a.pos();
    a.farith(.div, false, .xmm8, .xmm2);
    try #expect(same(&a, at, &.{ 0xf3, 0x44, 0x0f, 0x5e, 0xc2 })); // divss xmm8, xmm2
    at = a.pos();
    a.farith(.sqrt, true, .xmm3, .xmm3);
    try #expect(same(&a, at, &.{ 0xf2, 0x0f, 0x51, 0xdb })); // sqrtsd xmm3, xmm3
    at = a.pos();
    a.ucomi(true, .xmm0, .xmm1);
    try #expect(same(&a, at, &.{ 0x66, 0x0f, 0x2e, 0xc1 })); // ucomisd xmm0, xmm1
    at = a.pos();
    a.ucomi(false, .xmm12, .xmm0);
    try #expect(same(&a, at, &.{ 0x44, 0x0f, 0x2e, 0xe0 })); // ucomiss xmm12, xmm0
    at = a.pos();
    a.int_to_float(true, .q, .xmm0, .rax);
    try #expect(same(&a, at, &.{ 0xf2, 0x48, 0x0f, 0x2a, 0xc0 })); // cvtsi2sd xmm0, rax
    at = a.pos();
    a.int_to_float(false, .d, .xmm2, .r9);
    try #expect(same(&a, at, &.{ 0xf3, 0x41, 0x0f, 0x2a, 0xd1 })); // cvtsi2ss xmm2, r9d
    at = a.pos();
    a.float_to_int(true, .q, .rax, .xmm0);
    try #expect(same(&a, at, &.{ 0xf2, 0x48, 0x0f, 0x2c, 0xc0 })); // cvttsd2si rax, xmm0
    at = a.pos();
    a.float_resize(false, .xmm0, .xmm1);
    try #expect(same(&a, at, &.{ 0xf2, 0x0f, 0x5a, 0xc1 })); // cvtsd2ss xmm0, xmm1
    at = a.pos();
    a.float_resize(true, .xmm0, .xmm1);
    try #expect(same(&a, at, &.{ 0xf3, 0x0f, 0x5a, 0xc1 })); // cvtss2sd xmm0, xmm1
    at = a.pos();
    a.gpr_to_xmm(.q, .xmm0, .rax);
    try #expect(same(&a, at, &.{ 0x66, 0x48, 0x0f, 0x6e, 0xc0 })); // movq xmm0, rax
    at = a.pos();
    a.xmm_to_gpr(.d, .rcx, .xmm3);
    try #expect(same(&a, at, &.{ 0x66, 0x0f, 0x7e, 0xd9 })); // movd ecx, xmm3
    at = a.pos();
    a.fxor(true, .xmm0, .xmm1);
    try #expect(same(&a, at, &.{ 0x66, 0x0f, 0x57, 0xc1 })); // xorpd xmm0, xmm1
    at = a.pos();
    a.fand(false, .xmm2, .xmm2);
    try #expect(same(&a, at, &.{ 0x0f, 0x54, 0xd2 })); // andps xmm2, xmm2
}

test "x64 编码：整块的 xmm、AES-NI、pclmulqdq、FMA、MXCSR" {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var at: u32 = 0;
    at = a.pos();
    a.movdqu_load(.xmm0, Mem.at(.rax, 0));
    try #expect(same(&a, at, &.{ 0xf3, 0x0f, 0x6f, 0x00 })); // movdqu xmm0, xmmword ptr [rax]
    at = a.pos();
    a.movdqu_store(Mem.at(.rbp, -16), .xmm2);
    try #expect(same(&a, at, &.{ 0xf3, 0x0f, 0x7f, 0x55, 0xf0 })); // movdqu xmmword ptr [rbp - 16], xmm2
    at = a.pos();
    a.aes(.enc, .xmm0, .xmm1);
    try #expect(same(&a, at, &.{ 0x66, 0x0f, 0x38, 0xdc, 0xc1 })); // aesenc xmm0, xmm1
    at = a.pos();
    a.aes(.dec_last, .xmm3, .xmm0);
    try #expect(same(&a, at, &.{ 0x66, 0x0f, 0x38, 0xdf, 0xd8 })); // aesdeclast xmm3, xmm0
    at = a.pos();
    a.aes(.imc, .xmm0, .xmm0);
    try #expect(same(&a, at, &.{ 0x66, 0x0f, 0x38, 0xdb, 0xc0 })); // aesimc xmm0, xmm0
    at = a.pos();
    a.aeskeygenassist(.xmm0, .xmm0, 1);
    try #expect(same(&a, at, &.{ 0x66, 0x0f, 0x3a, 0xdf, 0xc0, 0x01 })); // aeskeygenassist xmm0, xmm0, 1
    at = a.pos();
    a.pclmulqdq(.xmm3, .xmm1, 0x10);
    try #expect(same(&a, at, &.{ 0x66, 0x0f, 0x3a, 0x44, 0xd9, 0x10 })); // pclmulqdq xmm3, xmm1, 0x10
    at = a.pos();
    a.pxor(.xmm3, .xmm0);
    try #expect(same(&a, at, &.{ 0x66, 0x0f, 0xef, 0xd8 })); // pxor xmm3, xmm0
    at = a.pos();
    a.pslldq(.xmm3, 8);
    try #expect(same(&a, at, &.{ 0x66, 0x0f, 0x73, 0xfb, 0x08 })); // pslldq xmm3, 8
    at = a.pos();
    a.vfmadd213(true, .xmm0, .xmm1, .xmm2);
    try #expect(same(&a, at, &.{ 0xc4, 0xe2, 0xf1, 0xa9, 0xc2 })); // vfmadd213sd xmm0, xmm1, xmm2
    at = a.pos();
    a.vfmadd213(false, .xmm0, .xmm1, .xmm2);
    try #expect(same(&a, at, &.{ 0xc4, 0xe2, 0x71, 0xa9, 0xc2 })); // vfmadd213ss xmm0, xmm1, xmm2
    at = a.pos();
    a.stmxcsr(Mem.at(.rax, 0));
    try #expect(same(&a, at, &.{ 0x0f, 0xae, 0x18 })); // stmxcsr dword ptr [rax]
    at = a.pos();
    a.ldmxcsr(Mem.at(.rsp, 8));
    try #expect(same(&a, at, &.{ 0x0f, 0xae, 0x54, 0x24, 0x08 })); // ldmxcsr dword ptr [rsp + 8]
}

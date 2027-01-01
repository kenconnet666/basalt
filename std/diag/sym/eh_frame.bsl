//*
栈展开：读映像里的 `.eh_frame`（DWARF 的调用帧信息，CFI），算出调用者的栈指针、帧指针、返回地址。x86_64 的调试器、不链 C 库的程序的
栈回溯（x86_64、mips64el）用；寄存器号按架构给（`Section.sp_reg` / `fp_reg`，返回地址的列在 CIE 里），返回地址还在寄存器里的（mips 的叶子函数）看 `Regs.lr`。
用户 2026-12-15 定的“调试工具换成 basalt”：调试器的调用栈要能穿过没有帧指针的 libc。参考：raddebugger 的 eh_frame/、gimli 的 read/unwind.rs、LLVM 的 DWARFDebugFrame。
做了：CIE / FDE 的解析（增强串 z、R、L、P、S；指针编码 pcrel / absptr / udata / sdata 的各种宽度）、CFA 程序（advance_loc、offset、restore、remember / restore_state、def_cfa、def_cfa_register、def_cfa_offset、
def_cfa_sf、offset_extended(_sf)、undefined、same_value、register、GNU_args_size）；CFA 只认栈指针 / 帧指针 + 偏移，返回地址和帧指针的保存位置认 offset(N)；
给了 .eh_frame_hdr 的查找表（Section.index）时按它二分找 FDE，不然线性扫（std.crt 的栈回溯每次分配都抓栈：线性扫太慢）。
没做：CFA 或寄存器规则用表达式的（PLT 的帧、对齐栈的函数里的 DW_CFA_def_cfa_expression）——遇到就停；栈指针、帧指针、返回地址以外的寄存器；大端的。
*//

import std.core.mem;
import std.core.mem.leb128;
import .unwind.{Mem};

// rip / rsp / rbp：这一帧的 PC、栈指针、帧指针（名字照 x86_64，别的架构是对应的那几个）；lr：返回地址的寄存器（mips 的 $31；x86_64 没有）
pub const Regs = struct {
    rip: u64,
    rsp: u64,
    rbp: u64,
    lr: u64 = 0,
    others: ?*[16]u64 = null, // 要连别的寄存器一起还原时（调试器看外层的变量）：按 DWARF 的编号，被调用的函数存过的换成存的值
};

// 一个映像的 .eh_frame：内容、它运行时的地址（没加偏移）、映像的加载偏移；
// index 是 .eh_frame_hdr 的查找表（每项两个 4 字节的有符号数：函数的起点、FDE 的地址，都相对 index_base——.eh_frame_hdr 运行时的地址；按起点排好），空的时候线性扫
// sp_reg / fp_reg：栈指针、帧指针的 DWARF 寄存器号（默认 x86_64 的 rsp、rbp；mips 是 29、30）
pub const Section = struct {
    data: []const u8,
    addr: u64,
    bias: u64,
    index: []const u8 = "",
    index_base: u64 = 0,
    sp_reg: u64 = 7,
    fp_reg: u64 = 6,
    fdes: []const Fde = &.{} // 没有查找表、又要查很多次时自己建的（调试器的 sorted_fdes）
};

pub const Fde = struct { begin: u64, at: u32 }; // 管的代码从哪开始（没加载入偏移）、在 data 里的位置

const Cie = struct {
    code_align: u64 = 1,
    data_align: i64 = 1,
    ra_reg: u64 = 16,
    fp_reg: u64 = 6,
    fde_enc: u8 = 0,
    has_z: bool = false,
    signal: bool = false,
    init: []const u8 = ""
};

const Cursor = struct {
    b: []const u8,
    at: usize = 0,
    bad: bool = false,

    fn u8_(self: *Cursor) u8 {
        if (self.at >= self.b.len) {
            self.bad = true;
            return 0;
        }
        const v = self.b[self.at];
        self.at += 1;
        return v;
    }

    fn uint(self: *Cursor, n: usize) u64 {
        if (self.at + n > self.b.len) {
            self.bad = true;
            return 0;
        }
        var v: u64 = 0;
        for i in [0..n) { v |= (self.b[self.at + i] as u64) << #trunc(u6, i * 8); }
        self.at += n;
        return v;
    }

    fn uleb(self: *Cursor) u64 {
        if (self.bad) return 0;
        return leb128.decode_unsigned(self.b, &self.at) ?? {
            self.bad = true;
            return 0;
        };
    }

    fn sleb(self: *Cursor) i64 {
        if (self.bad) return 0;
        return leb128.decode_signed(self.b, &self.at) ?? {
            self.bad = true;
            return 0;
        };
    }

    fn cstr(self: *Cursor) []const u8 {
        const s = self.at;
        while (self.at < self.b.len and self.b[self.at] != 0) self.at += 1;
        const r = self.b[s..self.at];
        if (self.at < self.b.len) self.at += 1 else self.bad = true;
        return r;
    }

    // 按指针编码读一个值；field_addr 是这个字段自己的运行时地址（pcrel 要）
    fn encoded(self: *Cursor, enc: u8, field_addr: u64) u64 {
        if (enc == 0xff) return 0;
        var v: u64 = 0;
        switch (enc & 0x0f) {
            0x00 => v = self.uint(8), // absptr
            0x01 => v = self.uleb(),
            0x02 => v = self.uint(2),
            0x03 => v = self.uint(4),
            0x04 => v = self.uint(8),
            0x09 => v = #bit_cast(u64, self.sleb()),
            0x0a => v = #bit_cast(u64, #bit_cast(i16, #trunc(u16, self.uint(2))) as i64), // sdata2
            0x0b => v = #bit_cast(u64, #bit_cast(i32, #trunc(u32, self.uint(4))) as i64), // sdata4
            0x0c => v = self.uint(8),
            else => self.bad = true,
        }
        if (enc & 0x70 == 0x10) v +%= field_addr; // pcrel
        return v;
    }
};

fn parse_cie(s: Section, at: usize, end: usize) ?Cie {
    var c = Cursor{ .b = s.data[0..end], .at };
    const version = c.u8_();
    const aug = c.cstr();
    var cie = Cie{ .fp_reg = s.fp_reg };
    if (aug.starts_with("eh")) _ = c.uint(8);
    if (version >= 4) {
        _ = c.u8_(); // 地址宽度
        _ = c.u8_(); // 段选择符宽度
    }
    cie.code_align = c.uleb();
    cie.data_align = c.sleb();
    cie.ra_reg = if (version == 1) c.u8_() as u64 else c.uleb();
    if (aug.len != 0 and aug[0] == 'z') {
        cie.has_z = true;
        const len = c.uleb() as usize;
        const aug_end = c.at + len;
        for ch in aug[1..] {
            switch (ch) {
                'R' => cie.fde_enc = c.u8_(),
                'L' => _ = c.u8_(),
                'P' => {
                    const e = c.u8_();
                    _ = c.encoded(e, s.addr + c.at as u64);
                },
                'S' => cie.signal = true,
                else => {},
            }
        }
        if (c.bad) return null;
        c.at = aug_end;
    } else if (aug.len != 0) {
        return null; // 不认识的增强串
    }
    if (c.bad or c.at > end) return null;
    cie.init = s.data[c.at..end];
    return cie;
}

// CFA 的规则：寄存器 + 偏移；帧指针和返回地址的保存位置：CFA + off（有 / 没有）。初始的都由 CIE 的指令给（x86_64 的“返回地址在 CFA - 8”也是）
const Rules = struct {
    cfa_reg: u64,
    cfa_off: i64 = 0,
    rbp_saved: bool = false,
    rbp_off: i64 = 0,
    ra_saved: bool = false,
    ra_off: i64 = 0,
    bottom: bool = false, // 没有返回地址（.cfi_undefined）：最底下那一层，协程的起点、线程的入口
    saved: u32 = 0, // 前 16 个寄存器里哪些存在栈上（CFA + offs[i]）
    offs: [16]i32 = undefined,
    ok: bool = true
};

fn run_program(prog: []const u8, cie: Cie, pc_start: u64, pc: u64, r: *Rules, init_rules: ?*const Rules) void {
    var c = Cursor{ .b = prog };
    var loc = pc_start;
    var stack: [8]Rules = undefined;
    var depth: usize = 0;
    while (c.at < prog.len and !c.bad) {
        const op = c.u8_();
        const hi = op & 0xc0;
        const lo = op & 0x3f;
        if (hi == 0x40) { // advance_loc
            loc += lo as u64 * cie.code_align;
            if (loc > pc) return;
            continue;
        }
        if (hi == 0x80) { // offset：寄存器 lo 保存在 CFA + uleb * data_align
            const off = c.uleb() as i64 * cie.data_align;
            set_saved(r, lo as u64, true, off, cie);
            continue;
        }
        if (hi == 0xc0) { // restore
            restore(r, lo as u64, init_rules, cie);
            continue;
        }
        switch (op) {
            0x00 => {},
            0x01 => { // set_loc
                loc = c.uint(8);
                if (loc > pc) return;
            },
            0x02 => {
                loc += c.uint(1) * cie.code_align;
                if (loc > pc) return;
            },
            0x03 => {
                loc += c.uint(2) * cie.code_align;
                if (loc > pc) return;
            },
            0x04 => {
                loc += c.uint(4) * cie.code_align;
                if (loc > pc) return;
            },
            0x05 => { // offset_extended
                const reg = c.uleb();
                set_saved(r, reg, true, c.uleb() as i64 * cie.data_align, cie);
            },
            0x06 => restore(r, c.uleb(), init_rules, cie), // restore_extended
            0x07, 0x08 => { // undefined、same_value：这个寄存器不是保存的
                const reg = c.uleb();
                set_saved(r, reg, false, 0, cie);
                if (op == 0x07 and reg == cie.ra_reg) r.bottom = true;
            },
            0x09 => { // register：在别的寄存器里，不处理
                _ = c.uleb();
                _ = c.uleb();
            },
            0x0a => { // remember_state
                if (depth < stack.len) {
                    stack[depth] = r.*;
                    depth += 1;
                }
            },
            0x0b => { // restore_state
                if (depth > 0) {
                    depth -= 1;
                    r.* = stack[depth];
                }
            },
            0x0c => { // def_cfa
                r.cfa_reg = c.uleb();
                r.cfa_off = c.uleb() as i64;
            },
            0x0d => r.cfa_reg = c.uleb(), // def_cfa_register
            0x0e => r.cfa_off = c.uleb() as i64, // def_cfa_offset
            0x0f => { // def_cfa_expression：不认
                r.ok = false;
                return;
            },
            0x10 => { // expression
                _ = c.uleb();
                const n = c.uleb() as usize;
                c.at += n;
                r.ok = false;
            },
            0x11 => { // offset_extended_sf
                const reg = c.uleb();
                set_saved(r, reg, true, c.sleb() * cie.data_align, cie);
            },
            0x12 => { // def_cfa_sf
                r.cfa_reg = c.uleb();
                r.cfa_off = c.sleb() * cie.data_align;
            },
            0x13 => r.cfa_off = c.sleb() * cie.data_align, // def_cfa_offset_sf
            0x14 => { // val_offset
                _ = c.uleb();
                _ = c.uleb();
            },
            0x16 => { // val_expression
                _ = c.uleb();
                const n = c.uleb() as usize;
                c.at += n;
            },
            0x2e => _ = c.uleb(), // GNU_args_size
            else => {
                r.ok = false;
                return;
            },
        }
    }
}

fn set_saved(r: *Rules, reg: u64, saved: bool, off: i64, cie: Cie) void {
    if (reg < 16) {
        const bit = (1 as u32) << #trunc(u5, reg);
        r.saved = if (saved) r.saved | bit else r.saved & ~bit;
        r.offs[reg as usize] = #trunc(i32, off);
    }
    if (reg == cie.fp_reg) {
        r.rbp_saved = saved;
        r.rbp_off = off;
    } else if (reg == cie.ra_reg) {
        r.ra_saved = saved;
        r.ra_off = off;
        r.bottom = false;
    }
}

fn restore(r: *Rules, reg: u64, init_rules: ?*const Rules, cie: Cie) void {
    const i = init_rules ?? return;
    if (reg < 16) {
        const bit = (1 as u32) << #trunc(u5, reg);
        r.saved = (r.saved & ~bit) | (i.saved & bit);
        r.offs[reg as usize] = i.offs[reg as usize];
    }
    if (reg == cie.fp_reg) {
        r.rbp_saved = i.rbp_saved;
        r.rbp_off = i.rbp_off;
    } else if (reg == cie.ra_reg) {
        r.ra_saved = i.ra_saved;
        r.ra_off = i.ra_off;
    }
}

// 查找覆盖给定 PC 的 CFI，供调用栈和 DW_OP_call_frame_cfa 共用。
fn rules_at(s: Section, pc: u64) ?Rules {
    const pc_rel = pc -% s.bias;
    if (s.index.len >= 8) {
        // 二分找最后一个起点 <= pc 的
        const target = #bit_cast(i64, pc -% s.index_base);
        if (table_i32(s.index, 0) > target) return null;
        var lo: usize = 0;
        var hi: usize = s.index.len / 8;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (table_i32(s.index, mid * 8) <= target) lo = mid else hi = mid;
        }
        const fde = #bit_cast(u64, #bit_cast(i64, s.index_base) + table_i32(s.index, lo * 8 + 4));
        const start = s.addr +% s.bias;
        if (fde < start or fde - start >= s.data.len) return null;
        return entry_at(s, (fde - start) as usize, pc_rel).rules;
    }
    if (s.fdes.len != 0) {
        const lo = s.fdes.partition_point(|x| => x.begin <= pc_rel); // 前一个是最后一个起点 <= pc 的
        return if (lo == 0) null else entry_at(s, s.fdes[lo - 1].at as usize, pc_rel).rules;
    }
    var at: usize = 0;
    while (at + 4 <= s.data.len) {
        const e = entry_at(s, at, pc_rel);
        if (e.rules) |r| return r;
        if (e.end == 0) return null;
        at = e.end;
    }
    return null;
}

fn table_i32(b: []const u8, at: usize) i64 {
    return #bit_cast(i32, mem.read(u32, b.ptr + at, .little)) as i64;
}

/// at 开始的一项：下一项在哪（0：到头了），是 FDE 的有它管的代码的起点
pub fn fde_at(s: Section, at: usize) struct { next: usize, begin: ?u64 } {
    if (at + 4 > s.data.len) return .{ .next = 0, .begin = null };
    const e = entry_at(s, at, ~(0 as u64));
    return .{ .next = e.end, .begin = e.begin };
}

/// pc（运行时的地址）所在的函数从哪到哪：按排好的 fdes 找；没有是 null
pub fn function_at(s: Section, pc: u64) ?[2]u64 {
    const at = pc -% s.bias;
    const lo = s.fdes.partition_point(|x| => x.begin <= at); // 前一个是最后一个从 at 或者它前面开始的
    if (lo == 0) return null;
    const e = entry_at(s, s.fdes[lo - 1].at as usize, ~(0 as u64));
    const begin = e.begin ?? return null;
    if (at - begin >= e.size) return null;
    return .{ begin +% s.bias, begin +% e.size +% s.bias };
}

// .eh_frame 里 at 开始的一项：end 是下一项的开头（0：读坏了、要停），是 FDE 的有 begin，覆盖 pc_rel 的带着那里的规则
const Entry = struct { end: usize = 0, begin: ?u64 = null, size: u64 = 0, rules: ?Rules = null };

fn entry_at(s: Section, at: usize, pc_rel: u64) Entry {
    if (at + 4 > s.data.len) return .{};
    var c = Cursor{ .b = s.data, .at };
    var len = c.uint(4);
    if (len == 0) return .{};
    var hdr: usize = 4;
    if (len == 0xffffffff) { // 64 位长度
        len = c.uint(8);
        hdr = 12;
    }
    const end = at + hdr + len as usize;
    if (end > s.data.len) return .{};
    const id_at = c.at;
    const id = c.uint(4);
    if (id == 0) return .{ .end }; // CIE
    // FDE：id 是回到 CIE 的字节数（从 id 字段起往回）
    if (id as usize > id_at) return .{};
    const cie_at = id_at - id as usize;
    var cc = Cursor{ .b = s.data, .at = cie_at };
    var clen = cc.uint(4);
    var chdr: usize = 4;
    if (clen == 0xffffffff) {
        clen = cc.uint(8);
        chdr = 12;
    }
    const cie_body = cie_at + chdr + 4; // 跳过长度和 CIE 的 id
    const cie = parse_cie(s, cie_body, cie_at + chdr + clen as usize) ?? return .{};
    const enc = cie.fde_enc;
    const pc_begin = c.encoded(enc, s.addr + c.at as u64);
    const pc_range = c.encoded(enc & 0x0f, 0);
    if (c.bad) return .{};
    if (pc_rel < pc_begin or pc_rel >= pc_begin +% pc_range) return .{ .end, .begin = pc_begin, .size = pc_range };
    if (cie.has_z) {
        const alen = c.uleb() as usize;
        c.at += alen;
    }
    if (c.bad or c.at > end) return .{};
    // 先跑 CIE 的初始指令，再跑 FDE 的到 pc
    var rules = Rules{ .cfa_reg = s.sp_reg };
    run_program(cie.init, cie, pc_begin, pc_begin, &rules, null);
    const init_rules = rules;
    run_program(s.data[c.at..end], cie, pc_begin, pc_rel, &rules, &init_rules);
    if (!rules.ok) return .{};
    return .{ .end, .rules = rules };
}

fn canonical(s: Section, rules: *const Rules, regs: *const Regs) ?u64 {
    const base = if (rules.cfa_reg == s.sp_reg) regs.rsp else if (rules.cfa_reg == s.fp_reg) regs.rbp else return null;
    if (rules.cfa_off < 0) return #checked_sub(base, (0 as u64) -% #bit_cast(u64, rules.cfa_off));
    return #checked_add(base, rules.cfa_off as u64);
}

// 局部变量只需要 CFA，不必读取调用者的返回地址。
pub fn frame_address(s: Section, regs: Regs) ?u64 {
    const rules = rules_at(s, regs.rip) ?? return null;
    return canonical(s, &rules, &regs);
}

pub fn step(s: Section, m: Mem, regs: *Regs, is_return_addr: bool) bool {
    if (regs.rip == 0) return false;
    const rules = rules_at(s, if (is_return_addr) regs.rip - 1 else regs.rip) ?? return false;
    if (rules.bottom) return false; // 不能当成“还在寄存器里”：lr 里是上一步算出来的，会原地打转
    const cfa = canonical(s, &rules, regs) ?? return false;
    // 返回地址没存的：还在寄存器里（mips 的叶子函数；x86_64 的总是存在 CFA - 8）
    var ra = regs.lr;
    if (rules.ra_saved) ra = read64(m, cfa +% #bit_cast(u64, rules.ra_off)) ?? return false;
    var nrbp = regs.rbp;
    if (rules.rbp_saved) nrbp = read64(m, cfa +% #bit_cast(u64, rules.rbp_off)) ?? return false;
    if (regs.others) |o| {
        for *x, k in o, [0..) {
            if (rules.saved >> #trunc(u5, k) & 1 == 0) continue;
            x.* = read64(m, cfa +% #bit_cast(u64, rules.offs[k] as i64)) ?? return false;
        }
    }
    // 栈没动、返回地址就是自己：到最外面了（mips 的 _start 没写“到此为止”）。不停的话同一层数不完，把别的帧挤出去
    if (ra == regs.rip and cfa == regs.rsp) return false;
    regs.rip = ra;
    regs.rsp = cfa;
    regs.rbp = nrbp;
    regs.lr = ra; // 调用方在调用的那一点上，返回地址的寄存器里就是回到它的地址
    return ra != 0;
}

fn read64(m: Mem, addr: u64) ?u64 {
    var b: [8]u8 = undefined;
    if (!m.read(m.ctx, addr, &b)) return null;
    return mem.read(u64, &b, .little);
}

// 正在跑的程序自己的 .eh_frame：hdr 是 .eh_frame_hdr 运行时的地址（PT_GNU_EH_FRAME 指着的），bias 是映像的加载偏移。
// 起点从表头读（编码是常见的 pcrel / datarel 的 sdata4），终点是表里最后一个 FDE 的末尾；查找表给 index（每次分配都抓栈：不能线性扫）
pub fn from_eh_frame_hdr(hdr: usize, bias: usize, sp_reg: u64, fp_reg: u64) ?Section {
    const b: [*]const u8 = #ptr_from_int([*]const u8, hdr);
    if (b[0] != 1 or b[1] != 0x1b or b[2] != 0x03 or b[3] != 0x3b) return null; // 版本、pcrel|sdata4、udata4、datarel|sdata4
    const start = #bit_cast(usize, #bit_cast(isize, hdr + 4) + hdr_i32(hdr + 4));
    const count = hdr_u32(hdr + 8) as usize;
    var end = start;
    for i in [0..count) {
        const fde = #bit_cast(usize, #bit_cast(isize, hdr) + hdr_i32(hdr + 12 + i * 8 + 4));
        const len = hdr_u32(fde) as usize;
        if (len == 0xffffffff) return null;
        end = #max(end, fde + 4 + len);
    }
    return .{
        .data = #ptr_from_int([*]const u8, start)[0 .. (end - start)],
        .addr = (start - bias) as u64,
        .bias = bias as u64,
        .index = #ptr_from_int([*]const u8, hdr + 12)[0 .. (count * 8)],
        .index_base = hdr as u64,
        .sp_reg,
        .fp_reg,
    };
}

// .eh_frame_hdr 里的数按 4 字节对齐，还是逐字节读（小端）
fn hdr_u32(at: usize) u32 {
    const b: [*]const u8 = #ptr_from_int([*]const u8, at);
    return b[0] as u32 | (b[1] as u32) << 8 | (b[2] as u32) << 16 | (b[3] as u32) << 24;
}

fn hdr_i32(at: usize) isize {
    return #bit_cast(i32, hdr_u32(at)) as isize;
}

// ---------------------------------------------------------------- 测试

test "没有返回地址的一层（.cfi_undefined）是最底下：不拿寄存器里的旧地址接着走" {
    const cie = Cie{ .ra_reg = 16, .fp_reg = 6 };
    var r = Rules{ .cfa_reg = 7, .cfa_off = 8, .ra_saved = true, .ra_off = -8 };
    run_program(&.{ 0x07, 16 }, cie, 0x1000, 0x1000, &r, null);
    try #expect(r.bottom and !r.ra_saved);
    r = .{ .cfa_reg = 7, .cfa_off = 8 };
    run_program(&.{ 0x08, 16 }, cie, 0x1000, 0x1000, &r, null); // same_value：还在寄存器里（mips 的叶子函数）
    try #expect(!r.bottom and !r.ra_saved);
}

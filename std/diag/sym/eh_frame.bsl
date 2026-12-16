//*
x86-64 Linux 的栈展开：读映像里的 `.eh_frame`（DWARF 的调用帧信息，CFI），算出调用者的 rsp / rbp / 返回地址。
用户 2026-12-15 定的“调试工具换成 basalt”：调试器的调用栈要能穿过没有帧指针的 libc。参考：raddebugger 的 eh_frame/、gimli 的 read/unwind.rs、LLVM 的 DWARFDebugFrame。
做了：CIE / FDE 的解析（增强串 z、R、L、P、S；指针编码 pcrel / absptr / udata / sdata 的各种宽度）、CFA 程序（advance_loc、offset、restore、remember / restore_state、def_cfa、def_cfa_register、def_cfa_offset、
def_cfa_sf、offset_extended(_sf)、undefined、same_value、register、GNU_args_size）；CFA 只认 rsp / rbp + 偏移，返回地址和 rbp 的保存位置认 offset(N)。
没做：CFA 或寄存器规则用表达式的（PLT 的帧、对齐栈的函数里的 DW_CFA_def_cfa_expression）——遇到就停；.eh_frame_hdr 的二分查找（现在线性扫，每次展开扫一遍 FDE）；除 rsp / rbp / rip 以外的寄存器。
*//

import std.core.mem;
import .unwind.{Mem};

pub const Regs = struct { rip: u64, rsp: u64, rbp: u64 };

// 一个映像的 .eh_frame：内容、它运行时的地址（没加偏移）、映像的加载偏移
pub const Section = struct { data: []const u8, addr: u64, bias: u64 };

const Cie = struct { code_align: u64 = 1, data_align: i64 = 1, ra_reg: u64 = 16, fde_enc: u8 = 0, has_z: bool = false, signal: bool = false, init: []const u8 = "" };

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
        for (0..n) |i| v |= (self.b[self.at + i] as u64) << #trunc(u6, i * 8);
        self.at += n;
        return v;
    }

    fn uleb(self: *Cursor) u64 {
        var v: u64 = 0;
        var shift: u32 = 0;
        while (true) {
            const x = self.u8_();
            if (self.bad) return 0;
            if (shift < 64) v |= ((x & 0x7f) as u64) << #trunc(u6, shift);
            shift += 7;
            if (x & 0x80 == 0) break;
        }
        return v;
    }

    fn sleb(self: *Cursor) i64 {
        var v: i64 = 0;
        var shift: u32 = 0;
        var x: u8 = 0;
        while (true) {
            x = self.u8_();
            if (self.bad) return 0;
            if (shift < 64) v |= ((x & 0x7f) as i64) << #trunc(u6, shift);
            shift += 7;
            if (x & 0x80 == 0) break;
        }
        if (shift < 64 and (x & 0x40) != 0) v |= #bit_cast(i64, ~(0 as u64) << #trunc(u6, shift));
        return v;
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
    var cie = Cie{};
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
        for (aug[1..]) |ch| {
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

// CFA 的规则：寄存器 + 偏移；rbp 和返回地址的保存位置：CFA + off（有 / 没有）
const Rules = struct { cfa_reg: u64 = 7, cfa_off: i64 = 8, rbp_saved: bool = false, rbp_off: i64 = 0, ra_saved: bool = true, ra_off: i64 = -8, ok: bool = true };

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
            restore(r, lo as u64, init_rules);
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
            0x06 => restore(r, c.uleb(), init_rules), // restore_extended
            0x07, 0x08 => { // undefined、same_value：这个寄存器不是保存的
                const reg = c.uleb();
                set_saved(r, reg, false, 0, cie);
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
    if (reg == 6) {
        r.rbp_saved = saved;
        r.rbp_off = off;
    } else if (reg == cie.ra_reg) {
        r.ra_saved = saved;
        r.ra_off = off;
    }
}

fn restore(r: *Rules, reg: u64, init_rules: ?*const Rules) void {
    const i = init_rules orelse return;
    if (reg == 6) {
        r.rbp_saved = i.rbp_saved;
        r.rbp_off = i.rbp_off;
    } else if (reg == 16) {
        r.ra_saved = i.ra_saved;
        r.ra_off = i.ra_off;
    }
}

// 查找覆盖给定 PC 的 CFI，供调用栈和 DW_OP_call_frame_cfa 共用。
fn rules_at(s: Section, pc: u64) ?Rules {
    const pc_rel = pc -% s.bias;
    var at: usize = 0;
    while (at + 4 <= s.data.len) {
        var c = Cursor{ .b = s.data, .at };
        var len = c.uint(4);
        if (len == 0) break;
        var hdr: usize = 4;
        if (len == 0xffffffff) { // 64 位长度
            len = c.uint(8);
            hdr = 12;
        }
        const body = at + hdr;
        const end = body + len as usize;
        if (end > s.data.len) return null;
        const id_at = c.at;
        const id = c.uint(4);
        at = end;
        if (id == 0) continue; // CIE
        // FDE：id 是回到 CIE 的字节数（从 id 字段起往回）
        if (id as usize > id_at) return null;
        const cie_at = id_at - id as usize;
        var cc = Cursor{ .b = s.data, .at = cie_at };
        var clen = cc.uint(4);
        var chdr: usize = 4;
        if (clen == 0xffffffff) {
            clen = cc.uint(8);
            chdr = 12;
        }
        const cie_body = cie_at + chdr + 4; // 跳过长度和 CIE 的 id
        const cie = parse_cie(s, cie_body, cie_at + chdr + clen as usize) orelse return null;
        const enc = cie.fde_enc;
        const pc_begin = c.encoded(enc, s.addr + c.at as u64);
        const pc_range = c.encoded(enc & 0x0f, 0);
        if (c.bad) return null;
        if (pc_rel < pc_begin or pc_rel >= pc_begin +% pc_range) continue;
        if (cie.has_z) {
            const alen = c.uleb() as usize;
            c.at += alen;
        }
        if (c.bad or c.at > end) return null;
        // 先跑 CIE 的初始指令，再跑 FDE 的到 pc
        var rules = Rules{};
        run_program(cie.init, cie, pc_begin, pc_begin, &rules, null);
        const init_rules = rules;
        run_program(s.data[c.at..end], cie, pc_begin, pc_rel, &rules, &init_rules);
        if (!rules.ok) return null;
        return rules;
    }
    return null;
}

fn canonical(rules: *const Rules, regs: *const Regs) ?u64 {
    const base = switch (rules.cfa_reg) {
        7 => regs.rsp,
        6 => regs.rbp,
        else => return null,
    };
    if (rules.cfa_off < 0) return #checked_sub(base, (0 as u64) -% #bit_cast(u64, rules.cfa_off));
    return #checked_add(base, rules.cfa_off as u64);
}

// 局部变量只需要 CFA，不必读取调用者的返回地址。
pub fn frame_address(s: Section, regs: Regs) ?u64 {
    const rules = rules_at(s, regs.rip) orelse return null;
    return canonical(&rules, &regs);
}

pub fn step(s: Section, m: Mem, regs: *Regs, is_return_addr: bool) bool {
    if (regs.rip == 0) return false;
    const rules = rules_at(s, if (is_return_addr) regs.rip - 1 else regs.rip) orelse return false;
    const cfa = canonical(&rules, regs) orelse return false;
    if (!rules.ra_saved) return false;
    const ra = read64(m, cfa +% #bit_cast(u64, rules.ra_off)) orelse return false;
    var nrbp = regs.rbp;
    if (rules.rbp_saved) nrbp = read64(m, cfa +% #bit_cast(u64, rules.rbp_off)) orelse return false;
    regs.rip = ra;
    regs.rsp = cfa;
    regs.rbp = nrbp;
    return ra != 0;
}

fn read64(m: Mem, addr: u64) ?u64 {
    var b: [8]u8 = undefined;
    if (!m.read(m.ctx, addr, &b)) return null;
    return mem.read(u64, &b, .little);
}

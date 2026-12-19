// #asm 进函数体（同 LLVM 的内联汇编；从 select.bsl 拆出来的一组 Sel 的操作）：按约束给操作数挑寄存器——"=r" / "r" 从选指令的
// 临时寄存器里挑，"={rax}" / "{ecx}" 是指定的，"0" 和第 0 个操作数同一个；~{…} 是会改的寄存器——把输入读进去，模板里的 $N、${N:k}
// 换成寄存器名交给 assembler.bsl 编，输出写回。改了被调用方保存的寄存器的（寄存器分配把值放在 rbx、r12～r15，调用方也要它们不变）
// 前后存、取：存在块参数平行复制的临时区（这时空着，run 给有 #asm 的函数留够）。"m"、"i" 这些约束、浮点的操作数退回 LLVM
import std.core.mem;
import std.core.fmt;
import basalt.bir.ir;
import basalt.front.types.{Type};
import .encode.{Reg, Width};
import .assembler.{Assembler};

// 临时区里要留的：存的寄存器（至多 8 个）和输出各一格
pub const scratch_bytes: u32 = 8 * 10;

// 能挑来放操作数的（调用方保存、选指令只在一条指令里用的）
const pool = [_]Reg{ .rax, .rcx, .rdx, .r8, .r9, .r10, .r11 };

const Slot = struct { reg: Reg, value: ?ir.Id, ty: *Type };

pub fn inline_asm(self: *Sel, id: ir.Id, template: []const u8, constraints: []const u8, args: []const ir.Id) !void {
    const al = self.arena.allocator();
    const out_ty = self.f.values.items[id].ty;
    const has_out = self.kinds[id] != .none;
    // 约束：先输出，再输入，再 ~{…}
    var fixed_regs: u32 = 0; // 指定了的、会改的（按寄存器号的位）
    var specs = self.arena.list([]const u8);
    var parts = constraints.split(",");
    while (parts.next()) |c0| {
        const c = c0.trim();
        if (c.len == 0) continue;
        if (c.starts_with("~{")) {
            const name = c[2 .. c.len - 1];
            if (name == "memory" or name == "cc" or name == "dirflag" or name == "fpsr" or name == "flags") continue;
            if (name == "st" or name.starts_with("st(") or name == "fpsw") continue; // x87 的寄存器栈：自己的后端不把值留在上面
            const r = reg_named(name) ?? return self.no(fmt.alloc_print(al, $"asm clobber {name}"));
            fixed_regs |= (1 as u32) << (r as u5);
            continue;
        }
        specs.push(c);
        if (braced(bare(c))) |name| { // ={rax}、{ecx}：指定的寄存器别人不能挑
            const r = reg_named(name) ?? return self.no(fmt.alloc_print(al, $"asm register {name}"));
            fixed_regs |= (1 as u32) << (r as u5);
        }
    }
    const n_out: usize = if (has_out) 1 else 0;
    if (specs.len() != n_out + args.len) return self.no("asm operand count");
    // 给每个操作数定寄存器
    const ops = mem.alloc(al, Slot, specs.len());
    var taken = fixed_regs;
    for c, i in specs.items(), [0..) {
        const value: ?ir.Id = if (i < n_out) null else args[i - n_out];
        const ty = if (value) |v| self.f.values.items[v].ty else out_ty;
        const body = bare(c);
        var reg: Reg = .rax;
        if (braced(body)) |name| {
            reg = reg_named(name).!;
        } else if (body == "r") {
            reg = pick(&taken) ?? return self.no("asm: out of registers");
        } else if (body.len > 0 and body[0] >= '0' and body[0] <= '9') { // 和第 k 个操作数同一个
            const k = fmt.parse_int(usize, body, 10) catch return self.no("asm tied operand");
            if (k >= i) return self.no("asm tied operand");
            reg = ops[k].reg;
        } else return self.no(fmt.alloc_print(al, $"asm constraint {c}"));
        if (value) |v| {
            if (self.kinds[v] != .int) return self.no("asm operand kind");
        } else if (self.kinds[id] != .int) return self.no("asm output kind");
        ops[i] = .{ .reg, .value, .ty };
    }
    // 会改的被调用方保存的寄存器（指定的、~{…} 的）：前后存、取
    const saved = callee_saved(self.env.windows);
    var saves = self.arena.list(Reg);
    for r in saved {
        if (fixed_regs & ((1 as u32) << (r as u5)) == 0) continue;
        if (r == .rbp or r == .rsp) return self.no("asm clobbers the frame registers");
        saves.push(r);
    }
    for r, k in saves.items(), [0..) { self.a.store(.q, self.frame_at(self.temp + (k * 8) as i32), r); }
    // 输入：先放进临时寄存器的，再放进被调用方保存的（那些可能正放着别的输入的值）
    for pass in [0..2) {
        for o in ops[n_out..] {
            const late = is_saved(saved, o.reg);
            if ((pass == 0) == late) continue;
            self.get(o.reg, o.value.!);
        }
    }
    // 模板：$N、${N:k} 换成寄存器名，$$ 是 $
    var text = self.arena.list(u8);
    var i: usize = 0;
    while (i < template.len) {
        const ch = template[i];
        if (ch != '$') {
            text.push(ch);
            i += 1;
            continue;
        }
        if (i + 1 < template.len and template[i + 1] == '$') {
            text.push('$');
            i += 2;
            continue;
        }
        var j = i + 1;
        var modifier: u8 = 0;
        var k: usize = 0;
        if (j < template.len and template[j] == '{') {
            const close = template[j..].index_of_byte('}') ?? return self.no("asm template");
            const inside = template[j + 1 .. j + close];
            const colon = inside.index_of_byte(':');
            k = fmt.parse_int(usize, if (colon) |c| inside[0..c] else inside, 10) catch return self.no("asm template");
            if (colon) |c| modifier = if (c + 1 < inside.len) inside[c + 1] else 0;
            j += close + 1;
        } else {
            const start = j;
            while (j < template.len and template[j] >= '0' and template[j] <= '9') j += 1;
            k = fmt.parse_int(usize, template[start..j], 10) catch return self.no("asm template");
        }
        if (k >= ops.len) return self.no("asm template operand");
        const w: Width = switch (modifier) {
            0 => width_of(self.size_of(ops[k].ty)) ?? return self.no("asm operand width"),
            'k' => .d,
            'q' => .q,
            'w' => .w,
            'b' => .b,
            else => return self.no(fmt.alloc_print(al, $"asm operand modifier {modifier}")),
        };
        text.push('%');
        text.append_slice(reg_name(ops[k].reg, w));
        i = j;
    }
    var assembler = Assembler.init(self.arena, &self.a, |name| => self.env.module.symbol(name));
    assembler.text(text.items()) catch return self.no(assembler.reason);
    // 输出先放一边，存的取回来，再写进它的槽（或者分到的寄存器）
    const spill = self.frame_at(self.temp + (saves.len() * 8) as i32);
    if (has_out) self.a.store(.q, spill, ops[0].reg);
    for r, k in saves.items(), [0..) { self.a.load(.q, r, self.frame_at(self.temp + (k * 8) as i32)); }
    if (has_out) {
        self.a.load(.q, .rax, spill);
        const kind = self.kinds[id].int;
        self.extend(.rax, kind.bits, kind.signed);
        self.put(id, .rax);
    }
    self.held_pos = 0xffffffff; // 汇编可能改了任何槽
}

// 去掉输出的 = / =&
fn bare(c: []const u8) []const u8 {
    return if (c.starts_with("=&")) c[2..] else if (c.starts_with("=")) c[1..] else c;
}

// {rax} 这样的：括号里的名字
fn braced(c: []const u8) ?[]const u8 {
    if (c.len >= 3 and c[0] == '{' and c[c.len - 1] == '}') return c[1 .. c.len - 1];
    return null;
}

fn pick(taken: *u32) ?Reg {
    for r in pool {
        const bit = (1 as u32) << (r as u5);
        if (taken.* & bit == 0) {
            taken.* |= bit;
            return r;
        }
    }
    return null;
}

// 被调用方保存的（模块级的常量：函数里的数组字面量取地址返回出去就悬空了）
const saved_win = [_]Reg{ .rbx, .rbp, .rsi, .rdi, .r12, .r13, .r14, .r15 };
const saved_sysv = [_]Reg{ .rbx, .rbp, .r12, .r13, .r14, .r15 };

fn callee_saved(windows: bool) []const Reg {
    return if (windows) &saved_win else &saved_sysv;
}

fn is_saved(saved: []const Reg, r: Reg) bool {
    for s in saved {
        if (s == r) return true;
    }
    return false;
}

fn width_of(size: u32) ?Width {
    return switch (size) {
        1 => .b,
        2 => .w,
        4 => .d,
        8 => .q,
        else => null,
    };
}

const names_q = [_][]const u8{ "rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15" };
const names_d = [_][]const u8{ "eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi", "r8d", "r9d", "r10d", "r11d", "r12d", "r13d", "r14d", "r15d" };
const names_w = [_][]const u8{ "ax", "cx", "dx", "bx", "sp", "bp", "si", "di", "r8w", "r9w", "r10w", "r11w", "r12w", "r13w", "r14w", "r15w" };
const names_b = [_][]const u8{ "al", "cl", "dl", "bl", "spl", "bpl", "sil", "dil", "r8b", "r9b", "r10b", "r11b", "r12b", "r13b", "r14b", "r15b" };

fn reg_name(r: Reg, w: Width) []const u8 {
    const n = r as usize;
    return switch (w) {
        .q => names_q[n],
        .d => names_d[n],
        .w => names_w[n],
        .b => names_b[n],
    };
}

// 约束里的寄存器名（哪个宽度的都行：eax、rax 都是 0 号）
fn reg_named(name: []const u8) ?Reg {
    for i in [0..16) {
        if (name == names_q[i] or name == names_d[i] or name == names_w[i] or name == names_b[i]) return i as Reg;
    }
    return null;
}

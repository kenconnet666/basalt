// 块的结尾：跳转、条件跳转（合成进来的比较按标志位跳）、边上的并行搬运（块参数）、跳转表。
// 从 select.bsl 拆出来的一组 Sel 的操作：收 self: *Sel 的函数，同一个文件夹里 pub 的直接看得见

import std.core.mem;
import std.core.collections.{RawList};
import basalt.bir.ir;
import .encode.{Reg, Mem, Cond};

// 没有实参的边接到终点：空的、只是跳转的块跳过去（循环的头也行：块参数是空的）
pub fn thread(self: *Sel, target: ir.Id) ir.Id {
    var t = target;
    var steps: u32 = 0;
    while (steps < 16) : (steps += 1) {
        const b = &self.f.blocks.items[t];
        if (b.params.items.len != 0 or b.body.items.len != 0 or b.end != .jump or b.end.jump.args.len != 0 or b.end.jump.target == t) break;
        t = b.end.jump.target;
    }
    return t;
}

// 没有实参的边：直接跳到的块（接到终点）；有实参的是 null
fn plain_target(self: *Sel, e: ir.Edge) ?ir.Id {
    return if (e.args.len == 0) thread(self, e.target) else null;
}

// 按条件码 cc 分两路：哪边没有实参就直接条件跳过去；到下一个块的顺着走
fn branch_to(self: *Sel, cc: Cond, yes: ir.Edge, no: ir.Edge) void {
    const ys = plain_target(self, yes);
    const ns = plain_target(self, no);
    if (ys != null and ns != null) {
        if (ys == self.next_block) {
            self.a.jcc(cc.invert(), self.blocks[ns]);
            return;
        }
        self.a.jcc(cc, self.blocks[ys]);
        if (ns != self.next_block) self.a.jmp(self.blocks[ns]);
        return;
    }
    if (ys) |y| {
        self.a.jcc(cc, self.blocks[y]);
        edge(self, no);
        return;
    }
    if (ns) |n| {
        self.a.jcc(cc.invert(), self.blocks[n]);
        edge(self, yes);
        return;
    }
    // 两边都带实参：先生成的那边拷完一定要跳（后面紧跟着另一边的拷贝，不是它的块）；目标是下一个块的那边放最后、顺着走
    const other = self.a.label();
    const yes_last = yes.target == self.next_block;
    self.a.jcc(if (yes_last) cc else cc.invert(), other);
    const next = self.next_block;
    self.next_block = 0xffffffff;
    edge(self, if (yes_last) no else yes);
    self.next_block = next;
    self.a.bind(other);
    edge(self, if (yes_last) yes else no);
}

// 跳到 e.target，实参拷进它的块参数（平行复制）：去掉源、目标同一处的；目标没有别的待拷的还要读的先拷（直接 copy：
// 寄存器的直接读进去、常量直接写）；剩下的是环（循环里交换），经临时区：先都拷进去再拷出来
fn edge(self: *Sel, e: ir.Edge) void {
    const params = self.f.blocks.items[e.target].params.items;
    if (e.args.len == 0) {
        const t = thread(self, e.target);
        if (t != self.next_block) self.a.jmp(self.blocks[t]);
        return;
    }
    var pending: [64]usize = undefined; // 待拷的（下标）；更多的参数一律经临时区
    var n: usize = 0;
    const count = #min(params.len, e.args.len);
    if (count <= pending.len) {
        for j in [0..count) {
            if (!same_place(self, params[j], e.args[j])) {
                pending[n] = j;
                n += 1;
            }
        }
        var progress = true;
        while (n != 0 and progress) {
            progress = false;
            var i: usize = 0;
            while (i < n) {
                const j = pending[i];
                var read = false;
                for x in pending[0..n] {
                    if (x != j and overlaps(self, params[j], e.args[x])) read = true;
                }
                if (read) {
                    i += 1;
                    continue;
                }
                self.copy(params[j], e.args[j]);
                n -= 1;
                pending[i] = pending[n];
                progress = true;
            }
        }
    }
    if (n != 0 or count > pending.len) { // 参数超过 64 个的整个经临时区
        const all = count > pending.len;
        const m = if (all) count else n;
        var at: i32 = self.temp;
        for q in [0..m) {
            const arg = e.args[if (all) q else pending[q]];
            const k = self.kinds[arg];
            if (k == .agg) {
                self.copy_bytes(self.frame_at(at), self.storage(arg), k.agg.size);
            } else {
                for i in [0..Sel.cells(k)) {
                    self.get_cell(.rax, arg, i as u32);
                    self.a.store(.q, self.frame_at(at + (i * 8) as i32), .rax);
                }
            }
            at += Sel.bytes(k) as i32;
        }
        at = self.temp;
        for q in [0..m) {
            const j = if (all) q else pending[q];
            const k = self.kinds[e.args[j]];
            if (k == .agg) {
                self.copy_bytes(self.storage(params[j]), self.frame_at(at), k.agg.size);
            } else {
                for i in [0..Sel.cells(k)) {
                    self.a.load(.q, .rax, self.frame_at(at + (i * 8) as i32));
                    self.put_cell(params[j], i as u32, .rax);
                }
            }
            at += Sel.bytes(k) as i32;
        }
    }
    if (e.target != self.next_block) self.a.jmp(self.blocks[e.target]);
}

// 一个值放在哪：分到的寄存器，或者槽里的一段字节；常量、局部变量的存储（值是地址，现算）不占地方
// half：成对的值只有第一格在寄存器里（select.ptr_only），第二格在槽里（at 起 8 个字节）
const Place2 = union(enum) { none, reg: Reg, regs: [2]Reg, half: struct { reg: Reg, at: i32 }, xmm: Xmm, mem: struct { at: i32, len: i32 } };

fn place_of(self: *Sel, id: ir.Id) Place2 {
    if (self.xreg_of(id)) |x| return .{ .xmm = x };
    if (self.reg_of(id)) |r| {
        if (self.regs2[id]) |r2| return .{ .regs = .{ r, r2 } };
        if (self.kinds[id] == .pair) return .{ .half = .{ .reg = r, .at = self.slots[id] + 8 } };
        return .{ .reg = r };
    }
    if (self.const_of(id) != null or self.kinds[id] == .frame or self.slots[id] == 0) return .none;
    const k = self.kinds[id];
    const len: i32 = if (k == .agg) #max(k.agg.size, 1) as i32 else (Sel.bytes(k) as i32);
    return .{ .mem = .{ .at = self.slots[id], .len } };
}

// 写 dst 会不会改到 src 所在的地方
fn overlaps(self: *Sel, dst: ir.Id, src: ir.Id) bool {
    const a = place_of(self, dst);
    const b = place_of(self, src);
    return switch (a) {
        .reg => |r| holds(b, r),
        .regs => |rs| holds(b, rs[0]) or holds(b, rs[1]),
        .half => |h| holds(b, h.reg) or in_mem(b, h.at, 8),
        .xmm => |x| b == .xmm and b.xmm == x,
        .mem => |m| in_mem(b, m.at, m.len),
        .none => false,
    };
}

// p 占着寄存器 r
fn holds(p: Place2, r: Reg) bool {
    return switch (p) {
        .reg => |x| x == r,
        .regs => |xs| xs[0] == r or xs[1] == r,
        .half => |h| h.reg == r,
        else => false,
    };
}

// p 在槽里的那段和 [at, at + len) 有重叠
fn in_mem(p: Place2, at: i32, len: i32) bool {
    return switch (p) {
        .mem => |m| at < m.at + m.len and m.at < at + len,
        .half => |h| at < h.at + 8 and h.at < at + len,
        else => false,
    };
}

// 源和目标就是同一处（同一个寄存器、同一段槽）：不用拷
fn same_place(self: *Sel, dst: ir.Id, src: ir.Id) bool {
    const a = place_of(self, dst);
    const b = place_of(self, src);
    return switch (a) {
        .reg => |r| b == .reg and b.reg == r,
        .regs => |rs| b == .regs and b.regs[0] == rs[0] and b.regs[1] == rs[1],
        .half => |h| b == .half and b.half.reg == h.reg and b.half.at == h.at,
        .xmm => |x| b == .xmm and b.xmm == x,
        .mem => |m| b == .mem and b.mem.at == m.at and b.mem.len == m.len,
        .none => false,
    };
}

// cmp r, v：装得进 32 位的直接比立即数，不然经 rcx
fn cmp_imm(self: *Sel, r: Reg, v: i64) void {
    if (v >= -0x80000000 and v <= 0x7fffffff) {
        self.a.alu_ri(.cmp, .q, r, v as i32);
    } else {
        self.a.mov_ri(.q, .rcx, v);
        self.a.alu_rr(.cmp, .q, r, .rcx);
    }
}

// 多路分派的跳转表（同 LLVM 的 jump table）：被分的值（在 rax 里）减去最小的那个当下标，超出的跳 otherwise；
// 表放在这段机器码里、紧跟着间接跳转，每项是 32 位的“分支的标签 - 表的开头”。至少 4 个值、跨度不超过个数的 3 倍
// （和 4096）时用；区间展开成每个值，错误按编号，同一个值先列的算数（同逐个比的顺序）。不然照旧逐个比
fn jump_table(self: *Sel, sw: ir.Switch) bool {
    const al = self.arena.allocator();
    var vals = RawList(i64){};
    defer vals.deinit(al);
    var dests = RawList(ir.Id){};
    defer dests.deinit(al);
    for c in sw.cases {
        for name in c.errors {
            vals.push(al, self.env.error_code(self.env.ctx, name) as i64);
            dests.push(al, c.target);
        }
        for val in c.values {
            if (val < -0x8000000000000000 or val > 0x7fffffffffffffff) return false;
            vals.push(al, val as i64);
            dests.push(al, c.target);
        }
        for r in c.ranges {
            if (r.lo < -0x8000000000000000 or r.hi > 0x7fffffffffffffff or r.hi - r.lo > 4096) return false;
            var x = r.lo as i64;
            while (x <= r.hi as i64) : (x += 1) {
                vals.push(al, x);
                dests.push(al, c.target);
            }
        }
    }
    if (vals.items.len < 4) return false;
    var lo = vals.items[0];
    var hi = vals.items[0];
    for x in vals.items {
        lo = #min(lo, x);
        hi = #max(hi, x);
    }
    const span = (hi as i128) - (lo as i128) + 1;
    if (span > 4096 or span > (vals.items.len as i128) * 3) return false;
    const n = span as usize;
    const slots = mem.alloc(al, ?ir.Id, n);
    for *s in slots { s.* = null; }
    for x, i in vals.items, [0..) {
        const k = ((x as i128) - (lo as i128)) as usize;
        if (slots[k] == null) slots[k] = dests.items[i];
    }
    // 下标 = 值 - lo（64 位回绕：比 lo 小的成了很大的无符号数），超过 n - 1 的去 otherwise
    if (lo != 0) {
        if (lo >= -0x80000000 and lo <= 0x7fffffff) {
            self.a.alu_ri(.sub, .q, .rax, lo as i32);
        } else {
            self.a.mov_ri(.q, .rcx, lo);
            self.a.alu_rr(.sub, .q, .rax, .rcx);
        }
    }
    cmp_imm(self, .rax, (n - 1) as i64);
    self.a.jcc(.a, self.blocks[sw.otherwise]);
    const table = self.a.label();
    self.a.lea_label(.rcx, table);
    self.a.movsx(.q, .d, .rax, .{ .mem = .{ .base = .rcx, .index = .rax, .scale = 4 } });
    self.a.alu_rr(.add, .q, .rax, .rcx);
    self.a.jmp_r(.rax);
    self.a.align_code(4);
    self.a.bind(table);
    for s in slots { self.a.label_diff(self.blocks[s ?? sw.otherwise], table); }
    return true;
}

pub fn term(self: *Sel, t: ir.Term) !void {
    switch (t) {
        .jump => |e| edge(self, e),
        .branch => |b| {
            if (self.fused != null and self.fused.! == b.cond) { // 比较、has 合成进来：直接按它的标志位跳
                self.fused = null;
                const cc = switch (self.f.values.items[b.cond].op) {
                    .has => |x| self.has_flags(x),
                    .cmp => |x| if (self.kinds[x.lhs] == .float) self.float_flags(x) else try self.int_compare(x),
                    else => unreachable,
                };
                branch_to(self, cc, b.yes, b.no);
            } else {
                const r = self.in_reg(b.cond, .rax);
                self.a.test_rr(.q, r, r);
                branch_to(self, .ne, b.yes, b.no);
            }
        },
        .switch_ => |sw| {
            _ = try self.int_of(sw.subject);
            self.get(.rax, sw.subject);
            if (jump_table(self, sw)) return;
            for c in sw.cases {
                if (c.errors.len != 0) {
                    for name in c.errors {
                        cmp_imm(self, .rax, self.env.error_code(self.env.ctx, name) as i64);
                        self.a.jcc(.e, self.blocks[c.target]);
                    }
                }
                for val in c.values {
                    cmp_imm(self, .rax, #bit_cast(i64, #trunc(u64, #bit_cast(u512, val))));
                    self.a.jcc(.e, self.blocks[c.target]);
                }
                for r in c.ranges { // 闭区间 [lo, hi]：x - lo 按无符号不超过 hi - lo（rax 已按自己的符号扩到 64 位，两头按 64 位回绕一样对）
                    const lo = #bit_cast(i64, #trunc(u64, #bit_cast(u512, r.lo)));
                    const hi = #bit_cast(i64, #trunc(u64, #bit_cast(u512, r.hi)));
                    self.a.mov_rr(.q, .rcx, .rax);
                    self.a.mov_ri(.q, .rdx, lo);
                    self.a.alu_rr(.sub, .q, .rcx, .rdx);
                    self.a.mov_ri(.q, .rdx, hi -% lo);
                    self.a.alu_rr(.cmp, .q, .rcx, .rdx);
                    self.a.jcc(.be, self.blocks[c.target]);
                }
            }
            self.a.jmp(self.blocks[sw.otherwise]);
        },
        .ret => |v| {
            if (self.c_sig) |sig| { // 转接函数：按 C 的约定返回
                try return_c(self, v, sig);
                self.a.jmp(self.exit);
                return;
            }
            switch (self.kinds[v]) {
                .int => self.get(.rax, v),
                .float => self.fget(true, .xmm0, v),
                .pair => |p| {
                    if (p.fa != null) {
                        self.a.fload(true, .xmm0, self.cell(v, 0));
                        self.get_cell(.rax, v, 1);
                    } else {
                        self.get_cell(.rax, v, 0);
                        self.get_cell(.rdx, v, 1);
                    }
                },
                .agg => |g| { // 写进调用方给的地址，rax 照约定是这个地址
                    self.a.load(.q, .r11, self.frame_at(self.sret_slot));
                    self.copy_bytes(Mem.at(.r11, 0), self.storage(v), g.size);
                    self.a.load(.q, .rax, self.frame_at(self.sret_slot));
                },
                .frame => return self.no("aggregate return"),
                .none => {},
            }
            self.a.jmp(self.exit);
        },
        .ret_void => self.a.jmp(self.exit),
        .call_exit => |c| {
            if (c_target(c)) try c_call(self, c, null) else try self.emit_call(c, null);
            self.a.ud2();
        },
        .unreachable_, .trap => self.a.ud2(),
        .panic, .panic_error => |msg| { // #panic(消息) / 没接住的错误：bs_panic_bytes / bs_panic_unwrap(指针, 长度, 文件, 行)（同 intrinsics.stop）
            const w = self.env.where (self.env.ctx, self.term_span);
            const m = self.env.module;
            const regs: []const Reg = if (self.env.windows) &win_args else &sysv_args;
            self.get_cell(regs[0], msg, 0);
            self.get_cell(regs[1], msg, 1);
            self.a.lea(regs[2], Mem.global(m.string(w.file), 0));
            self.a.mov_ri(.d, regs[3], w.line as i64);
            self.a.call(m.symbol(if (t == .panic_error) "bs_panic_unwrap" else "bs_panic_bytes"));
            self.a.ud2();
        },
        .missing_case => { // switch 拿到不认识的值（同 bir.missing_case）
            if (self.env.checks) self.a.jmp(self.panic_label(.plain, "switch got a value it doesn't handle (an enum or union holding a value that isn't one of its members)", self.term_span)) else self.a.ud2();
        },
        else => return self.no_op(#tag_name(t)),
    }
}

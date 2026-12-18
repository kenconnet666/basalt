// BIR → x86-64 的机器码（toolchain.md 第 3 节的 ⑤）。先求对：每个 BIR 值一个 8 字节的栈槽，里面是按类型的符号
// 零扩展 / 符号扩展到 64 位的值；一条指令把操作数搬进 rax、rcx 这几个调用方保存的寄存器算完再写回槽。
// 整数运算都按 64 位做，窄的再看装不装得下（debug 档的检查，同 codegen/ops.bsl 的 binop：溢出、除以零、移位量调 bs_panic）。
// 帧：push rbp；mov rbp, rsp；sub rsp, N。槽在 [rbp - 8k]，出参区在栈底（Windows 另有 32 字节的影子区）；
// panic 的那几段放在函数末尾、尾声之前（展开信息只要描述一种帧，object.bsl）。
// 收不了的（还没做的类型、运算）返回 error.unsupported，原因写进 why：这个函数照旧走 LLVM（emit.define）。
import std.core.mem;
import std.core.fmt;
import std.core.collections.{ArenaList};
import ..bir.ir;
import ..sema.hir;
import ..sema.types;
import ..sema.types.{Type};
import ..sema.checker.{Span};
import .encode.{Asm, Reg, Mem, Cond, Label};
import .object.{Module, Prologue};

// 外面给的：目标文件、符号名、源码位置（panic 的消息带文件和行）
pub const Env = struct {
    module: *Module,
    windows: bool,
    checks: bool,
    ctx: *anyopaque,
    callee_name: *fn (*anyopaque, *hir.Function) []const u8, // 调这个函数用的符号名（export 的体是 名字.impl）
    where: *fn (*anyopaque, Span) Where,
};

pub const Where = struct { file: []const u8, line: u32 };

// 值在槽里的样子
const Kind = union(enum) {
    none, // void、noreturn：没有槽
    int: Int, // 整数、枚举、bool（1 位无符号）、指针（64 位无符号）
};

const Int = struct { bits: u32, signed: bool };

const scratch = [_]Reg{ .rax, .rcx, .rdx, .r8, .r9, .r10, .r11 };
const sysv_args = [_]Reg{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };
const win_args = [_]Reg{ .rcx, .rdx, .r8, .r9 };

pub fn function(arena: *mem.Arena, env: Env, f: *const ir.Function, src: *hir.Function, order: []const ir.Id, name: []const u8, global: bool, why: *[]const u8) !void {
    var s = Sel{ .arena, .env, .f, .a = Asm.init(arena), .why };
    try s.run(src, order);
    env.module.add(name, global, &s.a, s.prologue, s.epilogue);
}

const Panic = struct { label: Label, msg: []const u8, span: Span };

const Sel = struct {
    arena: *mem.Arena,
    env: Env,
    f: *const ir.Function,
    a: Asm,
    why: *[]const u8,
    slots: []i32 = &.{}, // 值的槽（相对 rbp；0 是没有）
    kinds: []Kind = &.{},
    blocks: []Label = &.{},
    panics: ArenaList(Panic) = undefined,
    frame: u32 = 0, // 槽占的字节
    outgoing: u32 = 0, // 出参区（含 Windows 的影子区）
    temp: i32 = 0, // 块参数平行复制的临时区的起点（相对 rbp，往下）
    temp_size: u32 = 0,
    prologue: Prologue = undefined,
    epilogue: u32 = 0,
    exit: Label = 0,

    fn no(self: *Sel, what: []const u8) anyerror {
        self.why.* = what;
        return error.unsupported;
    }

    fn no_op(self: *Sel, op: []const u8) anyerror {
        self.why.* = fmt.alloc_print(self.arena.allocator(), $"op {op}");
        return error.unsupported;
    }

    fn kind_of(self: *Sel, t: *Type) !Kind {
        switch (t.data) {
            .void_, .noreturn => return .none,
            .bool_ => return .{ .int = .{ .bits = 1, .signed = false } },
            .pointer => return .{ .int = .{ .bits = 64, .signed = false } },
            .int, .enum_ => {
                const info = types.int_repr(t).!.data.int;
                if (info.bits > 64) return self.no("integer wider than 64 bits");
                return .{ .int = .{ .bits = info.bits, .signed = info.is_signed } };
            },
            else => return self.no("type"),
        }
    }

    fn run(self: *Sel, src: *hir.Function, order: []const ir.Id) !void {
        const al = self.arena.allocator();
        const f = self.f;
        if (src.naked or src.is_extern) return self.no("naked / extern");
        const n = f.values.items.len;
        self.slots = mem.alloc(al, i32, n);
        self.kinds = mem.alloc(al, Kind, n);
        self.panics = self.arena.list(Panic);
        // 每个有值的结果一个 8 字节的槽
        var top: u32 = 0;
        for v, i in f.values.items, [0..) {
            self.kinds[i] = try self.kind_of(v.ty);
            self.slots[i] = 0;
            if (self.kinds[i] == .none) continue;
            top += 8;
            self.slots[i] = -(top as i32);
        }
        // 块参数的平行复制先拷到临时区：最多的那条边
        var most: u32 = 0;
        for b in f.blocks.items { most = #max(most, b.params.items.len as u32); }
        self.temp_size = most * 8;
        top += self.temp_size;
        self.temp = -(top as i32);
        self.frame = top;
        // 出参区：调用里最多的栈上参数 + Windows 的影子区
        const shadow: u32 = if (self.env.windows) 32 else 0;
        var outgoing = shadow;
        for v in f.values.items {
            if (v.op == .call) {
                const n_args = v.op.call.args.len as u32;
                const regs: u32 = if (self.env.windows) 4 else 6;
                const extra = if (n_args > regs) n_args - regs else 0;
                outgoing = #max(outgoing, shadow + extra * 8);
            }
        }
        self.outgoing = outgoing;
        const stack = mem.align_forward(self.frame + self.outgoing, 16) as u32;
        // 序言
        self.a.push(.rbp);
        const push_end = self.a.pos() as u8;
        self.a.mov_rr(.q, .rbp, .rsp);
        const frame_end = self.a.pos() as u8;
        if (stack != 0) self.a.alu_ri(.sub, .q, .rsp, stack as i32);
        self.prologue = .{ .push_end, .frame_end, .alloc_end = self.a.pos() as u8, .stack };
        // 参数：从约定的寄存器 / 栈拿进第一个块的参数槽（窄的规整一下：LLVM 不保证高位）
        const entry = &f.blocks.items[0];
        if (entry.params.items.len != src.params.len) return self.no("parameter count");
        var reg_i: usize = 0;
        var stack_i: u32 = 0;
        for id in entry.params.items {
            const k = self.kinds[id];
            if (k == .none) continue;
            const regs: []const Reg = if (self.env.windows) &win_args else &sysv_args;
            if (reg_i < regs.len) {
                self.a.mov_rr(.q, .rax, regs[reg_i]);
                reg_i += 1;
            } else {
                // 栈上的参数：返回地址 + 保存的 rbp 以后（Windows 还有 32 字节的影子区）
                const at: i32 = 16 + (if (self.env.windows) 32 else 0) + (stack_i * 8) as i32;
                self.a.load(.q, .rax, Mem.at(.rbp, at));
                stack_i += 1;
            }
            self.normalize(.rax, k);
            self.put(id, .rax);
        }
        // 块
        self.blocks = mem.alloc(al, Label, f.blocks.items.len);
        for i in [0..f.blocks.items.len) { self.blocks[i] = self.a.label(); }
        self.exit = self.a.label();
        for bb in order {
            self.a.bind(self.blocks[bb]);
            const b = &f.blocks.items[bb];
            for id in b.body.items { try self.value(id); }
            try self.term(b.end);
        }
        // panic 的那几段（出事的那一路），再尾声
        for p in self.panics.items() {
            self.a.bind(p.label);
            self.panic_call(p.msg, p.span);
        }
        self.a.bind(self.exit);
        self.epilogue = self.a.pos();
        self.a.code.push(0xC9); // leave
        self.a.ret();
        try self.a.finish();
    }

    // ------------------------------------------------------------ 槽

    fn slot(self: *Sel, id: ir.Id) Mem {
        return Mem.at(.rbp, self.slots[id]);
    }

    fn get(self: *Sel, r: Reg, id: ir.Id) void {
        self.a.load(.q, r, self.slot(id));
    }

    fn put(self: *Sel, id: ir.Id, r: Reg) void {
        if (self.slots[id] == 0) return;
        self.a.store(.q, self.slot(id), r);
    }

    fn int_of(self: *Sel, id: ir.Id) !Int {
        return switch (self.kinds[id]) {
            .int => |k| k,
            else => self.no("operand kind"),
        };
    }

    // 寄存器里是 64 位算出来的结果：规整成 bits 位（截掉高位，再按符号扩展回 64 位）
    fn normalize(self: *Sel, r: Reg, k: Kind) void {
        switch (k) {
            .int => |i| self.extend(r, i.bits, i.signed),
            else => {},
        }
    }

    fn extend(self: *Sel, r: Reg, bits: u32, signed: bool) void {
        if (bits >= 64) return;
        if (signed) {
            const n = #trunc(u8, 64 - bits);
            self.a.shift_ri(.shl, .q, r, n);
            self.a.shift_ri(.sar, .q, r, n);
        } else if (bits == 32) {
            self.a.mov_rr(.d, r, r);
        } else if (bits < 32) {
            self.a.alu_ri(.and_, .q, r, #bit_cast(i32, ((1 as u32) << (bits as u5)) - 1));
        } else {
            const n = #trunc(u8, 64 - bits);
            self.a.shift_ri(.shl, .q, r, n);
            self.a.shift_ri(.shr, .q, r, n);
        }
    }

    // r 里的 64 位值装不装得下 bits 位（按 signed）：装不下跳到 panic
    fn check_fits(self: *Sel, r: Reg, bits: u32, signed: bool, msg: []const u8, span: Span) void {
        if (bits >= 64) return;
        self.a.mov_rr(.q, .r11, r);
        self.extend(.r11, bits, signed);
        self.a.alu_rr(.cmp, .q, .r11, r);
        self.a.jcc(.ne, self.panic_label(msg, span));
    }

    fn panic_label(self: *Sel, msg: []const u8, span: Span) Label {
        const l = self.a.label();
        self.panics.push(.{ .label = l, .msg, .span });
        return l;
    }

    // bs_panic(消息, 文件, 行)：C 字符串放 .rodata
    fn panic_call(self: *Sel, msg: []const u8, span: Span) void {
        const w = self.env.where (self.env.ctx, span);
        const m = self.env.module;
        const args: []const Reg = if (self.env.windows) &win_args else &sysv_args;
        self.a.lea(args[0], Mem.global(m.string(msg), 0));
        self.a.lea(args[1], Mem.global(m.string(w.file), 0));
        self.a.mov_ri(.d, args[2], w.line as i64);
        self.a.call(m.symbol("bs_panic"));
        self.a.ud2();
    }

    // ------------------------------------------------------------ 值

    fn value(self: *Sel, id: ir.Id) !void {
        const v = &self.f.values.items[id];
        switch (v.op) {
            .param => {},
            .unit, .poison => {},
            .bind => |b| { // 变量的绑定本身也是值（块参数、调用拿它）；调试信息以后按它记变量的位置
                self.get(.rax, b.value);
                self.put(id, .rax);
            },
            .int => |x| {
                const k = try self.int_of(id);
                const bits = #bit_cast(u512, x);
                _ = k;
                self.a.mov_ri(.q, .rax, #bit_cast(i64, #trunc(u64, bits)));
                self.put(id, .rax);
            },
            .bool_ => |b| {
                const one: i64 = if (b) 1 else 0;
                self.a.mov_ri(.d, .rax, one);
                self.put(id, .rax);
            },
            .freeze, .ptr_cast, .const_cast, .int_from_ptr, .ptr_from_int => |x| {
                self.get(.rax, x);
                self.put(id, .rax);
            },
            .expect => |x| {
                self.get(.rax, x.cond);
                self.put(id, .rax);
            },
            .bool_to_int => |x| {
                self.get(.rax, x);
                self.put(id, .rax);
            },
            .resize => |x| try self.resize(id, x.value, x.checked, v.span),
            .binary => |x| try self.binary(id, x, v.span),
            .unary => |x| try self.unary(id, x, v.span),
            .cmp => |x| try self.compare(id, x),
            .call => |x| try self.call(id, x),
            else => return self.no_op(#tag_name(v.op)),
        }
    }

    fn resize(self: *Sel, id: ir.Id, from: ir.Id, checked: bool, span: Span) !void {
        const fk = try self.int_of(from);
        const tk = try self.int_of(id);
        self.get(.rax, from);
        if (checked and self.env.checks) {
            // 截断的看截完扩回来是不是原值；符号不同的看是不是负数（同 ops.resize）
            if (tk.bits < fk.bits) {
                self.check_fits(.rax, tk.bits, tk.signed, "integer cast doesn't fit", span);
            } else if (fk.signed != tk.signed and (fk.signed or tk.bits == fk.bits)) {
                if (fk.signed) {
                    self.a.test_rr(.q, .rax, .rax);
                    self.a.jcc(.s, self.panic_label("integer cast doesn't fit", span));
                } else {
                    self.check_fits(.rax, tk.bits, true, "integer cast doesn't fit", span);
                }
            }
        }
        self.extend(.rax, tk.bits, tk.signed);
        self.put(id, .rax);
    }

    fn binary(self: *Sel, id: ir.Id, x: ir.Binary, span: Span) !void {
        if (x.checked) return self.no("checked builtin");
        const k = try self.int_of(id);
        const rk = try self.int_of(x.rhs);
        const checks = self.env.checks;
        self.get(.rax, x.lhs);
        self.get(.rcx, x.rhs);
        switch (x.op) {
            .add, .sub, .add_wrap, .sub_wrap => {
                const sub = x.op == .sub or x.op == .sub_wrap;
                self.a.alu_rr(if (sub) .sub else .add, .q, .rax, .rcx);
                const plain = x.op == .add or x.op == .sub;
                if (plain and checks) {
                    if (k.bits == 64) {
                        self.a.jcc(if (k.signed) .o else .b, self.panic_label("integer overflow", span));
                    } else {
                        self.check_fits(.rax, k.bits, k.signed, "integer overflow", span);
                    }
                }
                self.extend(.rax, k.bits, k.signed);
            },
            .mul, .mul_wrap => {
                const plain = x.op == .mul;
                if (plain and checks and k.bits > 32) {
                    // 64 位以内放不下乘积：一操作数的乘法得出 rdx:rax，OF 表示高半不是低半的扩展
                    if (k.signed) self.a.unary(.imul, .q, .{ .reg = 1 }) else self.a.unary(.mul, .q, .{ .reg = 1 });
                    self.a.jcc(.o, self.panic_label("integer overflow", span));
                    if (k.bits < 64) self.check_fits(.rax, k.bits, k.signed, "integer overflow", span);
                } else {
                    self.a.imul_rr(.q, .rax, .rcx);
                    if (plain and checks) self.check_fits(.rax, k.bits, k.signed, "integer overflow", span);
                }
                self.extend(.rax, k.bits, k.signed);
            },
            .div, .rem => {
                // 除以 0 所有档都查；有符号的 x / -1 按回绕（商是 -x、余数 0），不让 idiv 出异常（同 ops.binop）
                self.a.test_rr(.q, .rcx, .rcx);
                self.a.jcc(.e, self.panic_label("division by zero", span));
                if (k.signed) {
                    const normal = self.a.label();
                    const done = self.a.label();
                    self.a.alu_ri(.cmp, .q, .rcx, -1);
                    self.a.jcc(.ne, normal);
                    if (x.op == .div) self.a.unary(.neg, .q, .{ .reg = 0 }) else self.a.alu_rr(.xor, .d, .rax, .rax);
                    self.a.jmp(done);
                    self.a.bind(normal);
                    self.a.sign_extend_rdx(.q);
                    self.a.unary(.idiv, .q, .{ .reg = 1 });
                    if (x.op == .rem) self.a.mov_rr(.q, .rax, .rdx);
                    self.a.bind(done);
                } else {
                    self.a.alu_rr(.xor, .d, .rdx, .rdx);
                    self.a.unary(.div, .q, .{ .reg = 1 });
                    if (x.op == .rem) self.a.mov_rr(.q, .rax, .rdx);
                }
                self.extend(.rax, k.bits, k.signed);
            },
            .band => self.a.alu_rr(.and_, .q, .rax, .rcx),
            .bor => self.a.alu_rr(.or_, .q, .rax, .rcx),
            .bxor => self.a.alu_rr(.xor, .q, .rax, .rcx),
            .shl, .shr => {
                // 移位量按无符号看：debug 档 >= 位数 panic，不然按位数取模（同 ops.binop）
                if (checks) {
                    self.a.mov_ri(.q, .r11, k.bits as i64);
                    self.a.alu_rr(.cmp, .q, .rcx, .r11);
                    self.a.jcc(.ae, self.panic_label("shift amount is too large", span));
                } else if (k.bits & (k.bits - 1) == 0) {
                    self.a.alu_ri(.and_, .q, .rcx, (k.bits - 1) as i32);
                } else {
                    self.a.mov_rr(.q, .r11, .rax);
                    self.a.mov_rr(.q, .rax, .rcx);
                    self.a.alu_rr(.xor, .d, .rdx, .rdx);
                    self.a.mov_ri(.q, .rcx, k.bits as i64);
                    self.a.unary(.div, .q, .{ .reg = 1 });
                    self.a.mov_rr(.q, .rcx, .rdx);
                    self.a.mov_rr(.q, .rax, .r11);
                }
                _ = rk;
                if (x.op == .shl) {
                    self.a.shift_cl(.shl, .q, .rax);
                    self.extend(.rax, k.bits, k.signed);
                } else {
                    self.a.shift_cl(if (k.signed) .sar else .shr, .q, .rax);
                }
            },
            else => return self.no_op(x.name()),
        }
        self.put(id, .rax);
    }

    fn unary(self: *Sel, id: ir.Id, x: ir.Unary, span: Span) !void {
        const k = try self.int_of(id);
        self.get(.rax, x.operand);
        switch (x.op) {
            .not => self.a.alu_ri(.xor, .q, .rax, 1), // bool
            .bnot => {
                self.a.unary(.not, .q, .{ .reg = 0 });
                self.extend(.rax, k.bits, k.signed);
            },
            .neg, .neg_wrap => {
                self.a.unary(.neg, .q, .{ .reg = 0 });
                if (x.op == .neg and self.env.checks) {
                    if (k.bits == 64) self.a.jcc(.o, self.panic_label("integer overflow", span)) else self.check_fits(.rax, k.bits, k.signed, "integer overflow", span);
                }
                self.extend(.rax, k.bits, k.signed);
            },
        }
        self.put(id, .rax);
    }

    fn compare(self: *Sel, id: ir.Id, x: ir.Compare) !void {
        const k = try self.int_of(x.lhs);
        self.get(.rax, x.lhs);
        self.get(.rcx, x.rhs);
        self.a.alu_rr(.cmp, .q, .rax, .rcx);
        const c: Cond = switch (x.op) {
            .eq => .e,
            .ne => .ne,
            .lt => if (k.signed) .l else .b,
            .le => if (k.signed) .le else .be,
            .gt => if (k.signed) .g else .a,
            .ge => if (k.signed) .ge else .ae,
        };
        self.a.setcc(c, .rax);
        self.a.movzx(.d, .b, .rax, .{ .reg = 0 });
        self.put(id, .rax);
    }

    // 直接调：标量的实参按约定放寄存器、多的放栈底的出参区；结果在 rax，规整以后存槽
    fn call(self: *Sel, id: ir.Id, x: ir.Call) !void {
        if (x.variadic) return self.no("variadic call");
        const callee = switch (x.target) {
            .direct => |fd| fd,
            else => return self.no("indirect call"),
        };
        const ft = x.sig.data.function;
        if (types.int_repr(ft.ret) == null and ft.ret.data != .void_ and ft.ret.data != .noreturn and ft.ret.data != .bool_ and ft.ret.data != .pointer) return self.no("call result type");
        const regs: []const Reg = if (self.env.windows) &win_args else &sysv_args;
        // 先放栈上的（用 rax 中转），再放寄存器的（参数寄存器里不放别的）
        for arg, i in x.args, [0..) {
            _ = try self.int_of(arg);
            if (i >= regs.len) {
                self.get(.rax, arg);
                const at: i32 = (if (self.env.windows) 32 else 0) + ((i - regs.len) * 8) as i32;
                self.a.store(.q, Mem.at(.rsp, at), .rax);
            }
        }
        for arg, i in x.args, [0..) {
            if (i < regs.len) self.get(regs[i], arg);
        }
        self.a.call(self.env.module.symbol(self.env.callee_name(self.env.ctx, callee)));
        const k = self.kinds[id];
        if (k != .none) {
            self.normalize(.rax, k);
            self.put(id, .rax);
        }
    }

    // ------------------------------------------------------------ 块的结尾

    fn edge(self: *Sel, e: ir.Edge) void {
        const params = self.f.blocks.items[e.target].params.items;
        // 平行复制：先都拷进临时区，再拷进目标块的参数槽（参数可能互相引用：循环里交换）
        for arg, i in e.args, [0..) {
            if (self.slots[arg] == 0) continue;
            self.get(.rax, arg);
            self.a.store(.q, Mem.at(.rbp, self.temp + (i * 8) as i32), .rax);
        }
        for p, i in params, [0..) {
            if (self.slots[p] == 0 or i >= e.args.len or self.slots[e.args[i]] == 0) continue;
            self.a.load(.q, .rax, Mem.at(.rbp, self.temp + (i * 8) as i32));
            self.put(p, .rax);
        }
        self.a.jmp(self.blocks[e.target]);
    }

    fn term(self: *Sel, t: ir.Term) !void {
        switch (t) {
            .jump => |e| self.edge(e),
            .branch => |b| {
                self.get(.rax, b.cond);
                self.a.test_rr(.q, .rax, .rax);
                const no = self.a.label();
                self.a.jcc(.e, no);
                self.edge(b.yes);
                self.a.bind(no);
                self.edge(b.no);
            },
            .switch_ => |sw| {
                _ = try self.int_of(sw.subject);
                self.get(.rax, sw.subject);
                for c in sw.cases {
                    if (c.errors.len != 0) return self.no("switch on errors");
                    for v in c.values {
                        self.a.mov_ri(.q, .rcx, #bit_cast(i64, #trunc(u64, #bit_cast(u512, v))));
                        self.a.alu_rr(.cmp, .q, .rax, .rcx);
                        self.a.jcc(.e, self.blocks[c.target]);
                    }
                    if (c.ranges.len != 0) return self.no("switch ranges");
                }
                self.a.jmp(self.blocks[sw.otherwise]);
            },
            .ret => |v| {
                if (self.slots[v] != 0) self.get(.rax, v);
                self.a.jmp(self.exit);
            },
            .ret_void => self.a.jmp(self.exit),
            .unreachable_, .trap => self.a.ud2(),
            else => return self.no_op(#tag_name(t)),
        }
    }
};

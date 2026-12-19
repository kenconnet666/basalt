// 宽整数：128 位（Windows 上）和更宽的整数按几个 64 位的 limb 放在栈上——读写、改宽度、运算、比较；乘除和移位调 std 的 bs_wide_*（soft_int_abi.bsl）。
// 从 select.bsl 拆出来的一组 Sel 的操作：收 self: *Sel 的函数，同一个文件夹里 pub 的直接看得见

import basalt.bir.ir;
import basalt.front.hir;
import basalt.front.types;
import basalt.front.types.{Type};
import basalt.front.checker.{Span};
import .encode.{Asm, Reg, Mem, Cond, Label, Width};

// 是 128 位的整数时给出有没有符号
pub fn wide(self: *Sel, id: ir.Id) ?bool {
    const t = self.f.values.items[id].ty;
    if (self.kinds[id] != .pair or (t.data != .int and t.data != .enum_)) return null;
    return self.kinds[id].pair.b.signed;
}

// 一个 128 位的值读进 lo、hi；只有 64 位的按自己的符号扩展
pub fn get_wide(self: *Sel, lo: Reg, hi: Reg, id: ir.Id) void {
    self.get_cell(lo, id, 0);
    if (self.kinds[id] == .pair) {
        self.get_cell(hi, id, 1);
    } else {
        const k = self.kinds[id].int;
        self.a.mov_rr(.q, hi, lo);
        if (k.signed) self.a.shift_ri(.sar, .q, hi, 63) else self.a.alu_rr(.xor, .d, hi, hi);
    }
}

pub fn put_wide(self: *Sel, id: ir.Id, lo: Reg, hi: Reg) void {
    self.put_cell(id, 0, lo);
    self.put_cell(id, 1, hi);
}

// 128 位和别的整数之间（同 ops.resize：截断的看扩回来是不是原值，符号不同的看是不是负数）
pub fn resize_wide(self: *Sel, id: ir.Id, from: ir.Id, checked: bool, span: Span) !void {
    const msg = "integer cast doesn't fit";
    const checks = checked and self.env.checks;
    if (self.kinds[from] != .pair and self.kinds[from] != .int) return self.no("operand kind");
    const fs = if (wide(self, from)) |s| s else self.kinds[from].int.signed;
    get_wide(self, .rax, .rdx, from);
    if (wide(self, id)) |ts| { // 扩到 128 位，或者 128 位之间换符号
        if (checks and fs != ts) {
            self.a.test_rr(.q, .rdx, .rdx);
            self.a.jcc(.s, self.panic_label(.plain, msg, span));
        }
        put_wide(self, id, .rax, .rdx);
        return;
    }
    const tk = try self.int_of(id);
    if (checks) { // 截完再扩回 128 位要等于原值（按目标的符号扩）；源有符号、目标无符号时负数的高半不是 0，一样查得出
        self.a.mov_rr(.q, .rcx, .rax);
        self.extend(.rcx, tk.bits, tk.signed);
        self.a.alu_rr(.cmp, .q, .rcx, .rax);
        self.a.jcc(.ne, self.panic_label(.plain, msg, span));
        if (tk.signed) self.a.shift_ri(.sar, .q, .rcx, 63) else self.a.alu_rr(.xor, .d, .rcx, .rcx);
        self.a.alu_rr(.cmp, .q, .rcx, .rdx);
        self.a.jcc(.ne, self.panic_label(.plain, msg, span));
        if (fs and !tk.signed) { // 有符号的 -1 截成 u64：两半都是全 1，上面查不出
            self.a.test_rr(.q, .rdx, .rdx);
            self.a.jcc(.s, self.panic_label(.plain, msg, span));
        }
    }
    self.extend(.rax, tk.bits, tk.signed);
    self.put(id, .rax);
}

pub fn binary_wide(self: *Sel, id: ir.Id, x: ir.Binary, signed: bool, span: Span) !void {
    if (fast_128(self, x, signed)) {
        put_wide(self, id, .rax, .rdx);
        return;
    }
    // 左边 rax:rdx，右边 rcx:r8
    get_wide(self, .rax, .rdx, x.lhs);
    get_wide(self, .rcx, .r8, x.rhs);
    if (x.op == .div or x.op == .rem) { // 除以 0 所有档都查；调 __divti3 这几个（std.core.math.soft_int_abi；有符号的 MIN / -1 按回绕）。Windows 上的 128 位走 binary_huge
        self.a.mov_rr(.q, .r9, .rcx);
        self.a.alu_rr(.or_, .q, .r9, .r8);
        self.a.jcc(.e, self.panic_label(.plain, "division by zero", span));
        self.a.mov_rr(.q, .rdi, .rax);
        self.a.mov_rr(.q, .rsi, .rdx);
        self.a.mov_rr(.q, .rdx, .rcx);
        self.a.mov_rr(.q, .rcx, .r8);
        const f = if (x.op == .div) (if (signed) "__divti3" else "__udivti3") else (if (signed) "__modti3" else "__umodti3");
        self.a.call(self.env.module.symbol(f));
    } else {
        const checked = (x.op == .add or x.op == .sub or x.op == .mul) and self.env.checks;
        try op_128(self, x.op, signed, if (checked) self.panic_label(.plain, "integer overflow", span) else null, span);
    }
    put_wide(self, id, .rax, .rdx);
}

// 128 位的两种常见写法直接出几条指令（rapidhash 的 mix 就是这两样）：两边都是从 64 位以内的无符号整数扩来的乘——一条 mul
// （积不会超过 128 位，查溢出的也不用查）；无符号右移 64～127 位的常量——取高半再移。结果在 rax:rdx；不是这两种给 false
fn fast_128(self: *Sel, x: ir.Binary, signed: bool) bool {
    if (signed) return false;
    switch (x.op) {
        .mul, .mul_wrap => {
            // 读两边（扩好的 128 位值）的低半：扩之前的源这时可能已经死了（它的寄存器分给了别的值）
            if (!zext64(self, x.lhs) or !zext64(self, x.rhs)) return false;
            if (self.direct_zext[x.lhs]) { // 扩展没生成：直接读 64 位的源（count_uses 看过它们紧挨着）
                self.get(.rax, self.f.values.items[x.lhs].op.resize.value);
                self.get(.rcx, self.f.values.items[x.rhs].op.resize.value);
            } else {
                half(self, .rax, x.lhs, 0);
                half(self, .rcx, x.rhs, 0);
            }
            self.a.unary(.mul, .q, .{ .reg = 1 }); // rdx:rax = rax * rcx
            return true;
        },
        .shr => {
            const c = if (self.f.values.items[x.rhs].op is .int v) v else return false;
            if (c < 64 or c > 127) return false;
            half(self, .rax, x.lhs, 1);
            if (c > 64) self.a.shift_ri(.shr, .q, .rax, (c - 64) as u8);
            self.a.alu_rr(.xor, .d, .rdx, .rdx);
            return true;
        },
        else => return false,
    }
}

// 是从 64 位以内的无符号整数零扩展来的（高半是 0）
pub fn zext64(self: *Sel, id: ir.Id) bool {
    const r = if (self.f.values.items[id].op is .resize r) r else return false;
    return self.kinds[r.value] == .int and !self.kinds[r.value].int.signed;
}

// 128 位的值的第 i 个 64 位读进 r（Linux 上是成对的两格，Windows 上在内存里）
fn half(self: *Sel, r: Reg, id: ir.Id, i: u32) void {
    if (self.kinds[id] == .pair) self.get_cell(r, id, i) else self.a.load(.q, r, limb(self, self.storage(id), i));
}

// 128 位的加减、位运算、乘、移位：左边 rax:rdx，右边 rcx:r8（移位量：rcx 是低半、r8 是高半），结果放回 rax:rdx。
// over 不是 null 时加、减、乘溢出跳过去（不然回绕）；debug 档移位量 >= 128 panic，不然取模 128（同 ops.binop）。
// Linux 上的成对两格（binary_wide）和 Windows 上在内存里的（binary_huge）都用它
fn op_128(self: *Sel, op: hir.BinOp, signed: bool, over: ?Label, span: Span) !void {
    switch (op) {
        .add, .sub, .add_wrap, .sub_wrap => {
            const sub = op == .sub or op == .sub_wrap;
            self.a.alu_rr(if (sub) .sub else .add, .q, .rax, .rcx);
            self.a.alu_rr(if (sub) .sbb else .adc, .q, .rdx, .r8);
            if (over) |l| self.a.jcc(if (signed) .o else .b, l);
        },
        .band, .bor, .bxor => {
            const alu: Asm.Alu = switch (op) {
                .band => .and_,
                .bor => .or_,
                else => .xor,
            };
            self.a.alu_rr(alu, .q, .rax, .rcx);
            self.a.alu_rr(alu, .q, .rdx, .r8);
        },
        .mul, .mul_wrap => {
            if (over) |l| {
                if (signed) mul_wide_signed(self, l) else mul_wide(self, l);
            } else mul_wide(self, null);
        },
        .shl, .shr => {
            if (self.env.checks) {
                self.a.test_rr(.q, .r8, .r8);
                self.a.jcc(.ne, self.panic_label(.plain, "shift amount is too large", span));
                self.a.alu_ri(.cmp, .q, .rcx, 128);
                self.a.jcc(.ae, self.panic_label(.plain, "shift amount is too large", span));
            }
            // shld / shrd 和 shl / shr 只认 cl 的低 6 位：移 64 位以上时再把一半挪过去
            const done = self.a.label();
            if (op == .shl) {
                self.a.shld_cl(.q, .rdx, .rax);
                self.a.shift_cl(.shl, .q, .rax);
                self.a.alu_ri(.and_, .d, .rcx, 64);
                self.a.jcc(.e, done);
                self.a.mov_rr(.q, .rdx, .rax);
                self.a.alu_rr(.xor, .d, .rax, .rax);
            } else {
                self.a.shrd_cl(.q, .rax, .rdx);
                self.a.shift_cl(if (signed) .sar else .shr, .q, .rdx);
                self.a.alu_ri(.and_, .d, .rcx, 64);
                self.a.jcc(.e, done);
                self.a.mov_rr(.q, .rax, .rdx);
                if (signed) self.a.shift_ri(.sar, .q, .rdx, 63) else self.a.alu_rr(.xor, .d, .rdx, .rdx);
            }
            self.a.bind(done);
        },
        else => return self.no_op(#tag_name(op)),
    }
}

// 128 位的 #checked_add / sub / mul（Linux 上成对的两格；Windows 上的在内存里，走 binary_huge）：结果 ?T 是聚合——
// 载荷的 16 个字节、后面一个字节的有没有；装得下是 some(结果)，溢出是 null（载荷清零）。加减、乘同 binary_wide
pub fn checked_wide(self: *Sel, id: ir.Id, x: ir.Binary, signed: bool) !void {
    const over = self.a.label();
    const done = self.a.label();
    get_wide(self, .rax, .rdx, x.lhs);
    get_wide(self, .rcx, .r8, x.rhs);
    switch (x.op) {
        .add, .sub => {
            self.a.alu_rr(if (x.op == .sub) .sub else .add, .q, .rax, .rcx);
            self.a.alu_rr(if (x.op == .sub) .sbb else .adc, .q, .rdx, .r8);
            self.a.jcc(if (signed) .o else .b, over);
        },
        .mul => if (signed) mul_wide_signed(self, over) else mul_wide(self, over),
        else => return self.no_op(x.name()),
    }
    const m = self.storage(id);
    self.a.store(.q, limb(self, m, 0), .rax);
    self.a.store(.q, limb(self, m, 1), .rdx);
    self.a.store_imm(.b, self.at(m, 16), 1);
    self.a.jmp(done);
    self.a.bind(over);
    self.zero_bytes(m, self.kinds[id].agg.size);
    self.a.bind(done);
}

// rax:rdx × rcx:r8 的低 128 位放回 rax:rdx。over 不是 null 时按无符号查溢出（两个高半都不是 0、交叉项或者进位出了 128 位就跳过去）。
// 只用选指令的临时寄存器（rax、rcx、rdx、r8～r11）：rsi、rdi 在 Windows 上是分配给值的（被调用方保存）
pub fn mul_wide(self: *Sel, over: ?Label) void {
    self.a.mov_rr(.q, .r11, .rcx); // b.lo
    mul_core(self, over);
}

// 同 mul_wide，b.lo 已经在 r11（rcx 空出来了）；查溢出的那条路也不碰 rcx（mul_wide_signed 把符号放在那里）
fn mul_core(self: *Sel, over: ?Label) void {
    self.a.mov_rr(.q, .r9, .rax); // a.lo
    self.a.mov_rr(.q, .r10, .rdx); // a.hi
    if (over) |bad| {
        // 交叉项 a.hi * b.lo + a.lo * b.hi 只能有一个不是 0，而且不能超过 64 位；交叉项攒在 r8（b.hi 是 0 或者已经乘过了）
        const a_low = self.a.label();
        const cross = self.a.label();
        self.a.test_rr(.q, .r10, .r10);
        self.a.jcc(.e, a_low);
        self.a.test_rr(.q, .r8, .r8);
        self.a.jcc(.ne, bad);
        self.a.mov_rr(.q, .rax, .r10);
        self.a.unary(.mul, .q, .{ .reg = 11 });
        self.a.jcc(.o, bad);
        self.a.mov_rr(.q, .r8, .rax);
        self.a.jmp(cross);
        self.a.bind(a_low);
        self.a.test_rr(.q, .r8, .r8);
        self.a.jcc(.e, cross); // 两个高半都是 0：交叉项 r8 正好是 0
        self.a.mov_rr(.q, .rax, .r9);
        self.a.unary(.mul, .q, .{ .reg = 8 });
        self.a.jcc(.o, bad);
        self.a.mov_rr(.q, .r8, .rax);
        self.a.bind(cross);
        self.a.mov_rr(.q, .rax, .r9);
        self.a.unary(.mul, .q, .{ .reg = 11 });
        self.a.alu_rr(.add, .q, .rdx, .r8);
        self.a.jcc(.b, bad);
        return;
    }
    self.a.mov_rr(.q, .rcx, .r9);
    self.a.imul_rr(.q, .rcx, .r8); // a.lo * b.hi
    self.a.imul_rr(.q, .r10, .r11); // a.hi * b.lo
    self.a.alu_rr(.add, .q, .rcx, .r10);
    self.a.mov_rr(.q, .rax, .r9);
    self.a.unary(.mul, .q, .{ .reg = 11 });
    self.a.alu_rr(.add, .q, .rdx, .rcx);
}

// 有符号的：两边取绝对值按无符号乘（查溢出），积的符号是两边符号的异或；负的积的绝对值最大 2^127，正的最大 2^127 - 1
pub fn mul_wide_signed(self: *Sel, bad: Label) void {
    self.a.mov_rr(.q, .r10, .rdx);
    self.a.alu_rr(.xor, .q, .r10, .r8); // 符号位是积的符号
    abs_wide(self, .rax, .rdx);
    abs_wide(self, .rcx, .r8);
    self.a.mov_rr(.q, .r11, .rcx); // b.lo
    self.a.mov_rr(.q, .rcx, .r10); // 符号放进 rcx：mul_core 查溢出的那条路不碰它
    mul_core(self, bad);
    const neg = self.a.label();
    const done = self.a.label();
    self.a.test_rr(.q, .rcx, .rcx);
    self.a.jcc(.s, neg);
    self.a.test_rr(.q, .rdx, .rdx);
    self.a.jcc(.s, bad);
    self.a.jmp(done);
    self.a.bind(neg);
    neg_wide(self, .rax, .rdx);
    // 取负以后应当是负数或者 0：符号位是 0 又不是 0 的，是绝对值超过了 2^127
    self.a.test_rr(.q, .rdx, .rdx);
    self.a.jcc(.s, done);
    self.a.mov_rr(.q, .r9, .rax);
    self.a.alu_rr(.or_, .q, .r9, .rdx);
    self.a.jcc(.ne, bad);
    self.a.bind(done);
}

pub fn neg_wide(self: *Sel, lo: Reg, hi: Reg) void {
    self.a.unary(.neg, .q, .{ .reg = lo as u8 });
    self.a.alu_ri(.adc, .q, hi, 0);
    self.a.unary(.neg, .q, .{ .reg = hi as u8 });
}

pub fn abs_wide(self: *Sel, lo: Reg, hi: Reg) void {
    const done = self.a.label();
    self.a.test_rr(.q, hi, hi);
    self.a.jcc(.ns, done);
    neg_wide(self, lo, hi);
    self.a.bind(done);
}

pub fn unary_wide(self: *Sel, id: ir.Id, x: ir.Unary, signed: bool, span: Span) !void {
    get_wide(self, .rax, .rdx, x.operand);
    switch (x.op) {
        .bnot => {
            self.a.unary(.not, .q, .{ .reg = 0 });
            self.a.unary(.not, .q, .{ .reg = 2 });
        },
        .neg, .neg_wrap => {
            if (x.op == .neg and self.env.checks) { // 有符号的最小值取负溢出；无符号的只有 0 能取负
                if (!signed) return self.no("negating an unsigned 128-bit integer");
                const ok = self.a.label();
                self.a.mov_ri(.q, .rcx, #bit_cast(i64, 0x8000000000000000 as u64));
                self.a.alu_rr(.cmp, .q, .rdx, .rcx);
                self.a.jcc(.ne, ok);
                self.a.test_rr(.q, .rax, .rax);
                self.a.jcc(.e, self.panic_label(.plain, "integer overflow", span));
                self.a.bind(ok);
            }
            neg_wide(self, .rax, .rdx);
        },
        else => return self.no("128-bit unary"),
    }
    put_wide(self, id, .rax, .rdx);
}

// == / != 看两半异或以后是不是都是 0；< 是 lo 相减再带借位减 hi 以后的标志（> 换两边，<= / >= 是反过来的 <）
pub fn compare_wide(self: *Sel, id: ir.Id, x: ir.Compare, signed: bool) !void {
    var lhs = x.lhs;
    var rhs = x.rhs;
    var cc: Cond = .e;
    switch (x.op) {
        .eq, .ne => {
            get_wide(self, .rax, .rdx, lhs);
            get_wide(self, .rcx, .r8, rhs);
            self.a.alu_rr(.xor, .q, .rax, .rcx);
            self.a.alu_rr(.xor, .q, .rdx, .r8);
            self.a.alu_rr(.or_, .q, .rax, .rdx);
            cc = if (x.op == .eq) .e else .ne;
        },
        .lt, .gt, .le, .ge => {
            if (x.op == .gt or x.op == .le) {
                lhs = x.rhs;
                rhs = x.lhs;
            }
            const less = x.op == .lt or x.op == .gt;
            cc = if (less) (if (signed) .l else .b) else (if (signed) .ge else .ae);
            get_wide(self, .rax, .rdx, lhs);
            get_wide(self, .rcx, .r8, rhs);
            self.a.alu_rr(.cmp, .q, .rax, .rcx);
            self.a.alu_rr(.sbb, .q, .rdx, .r8);
        },
        else => return self.no("128-bit comparison"),
    }
    self.a.setcc(cc, .rax);
    self.a.movzx(.d, .b, .rax, .{ .reg = 0 });
    self.put(id, .rax);
}

pub fn huge_of(self: *Sel, t: *Type) ?Huge {
    if (t.data != .int and t.data != .enum_) return null;
    const info = types.int_repr(t).!.data.int;
    if (info.bits < 128 or (info.bits == 128 and !self.env.windows)) return null;
    return .{ .bits = info.bits, .signed = info.is_signed, .limbs = (info.bits + 63) / 64 };
}

pub fn huge(self: *Sel, id: ir.Id) ?Huge {
    if (self.kinds[id] != .agg) return null;
    return huge_of(self, self.f.values.items[id].ty);
}

pub fn limb(self: *Sel, m: Mem, i: u32) Mem {
    return self.at(m, i * 8);
}

// x 的第 i 段读进 r（任何整数都行：段数不够的按自己的符号补）。会动标志位，不能放在进位链里
pub fn get_limb(self: *Sel, r: Reg, x: ir.Id, i: u32) !void {
    if (huge(self, x)) |h| {
        self.a.load(.q, r, limb(self, self.storage(x), #min(i, h.limbs - 1)));
        if (i >= h.limbs) fill(self, r, h.signed);
        return;
    }
    if (wide(self, x)) |signed| {
        self.get_cell(r, x, #min(i, 1));
        if (i >= 2) fill(self, r, signed);
        return;
    }
    const k = try self.int_of(x);
    self.get(r, x);
    if (i >= 1) fill(self, r, k.signed);
}

// r 换成 r 的符号铺满（无符号的是 0）
pub fn fill(self: *Sel, r: Reg, signed: bool) void {
    if (signed) self.a.shift_ri(.sar, .q, r, 63) else self.a.alu_rr(.xor, .d, r, r);
}

// 从别处来的值（读内存、收参数、调用的结果）：LLVM 写 iN 只写 N/8 向上取整个字节（i200 写 25 个），最高段多出来的字节是没定义的，
// 先规整（这边自己算出来的、写出去的都是规整的）
pub fn canon(self: *Sel, id: ir.Id) void {
    if (huge(self, id)) |h| huge_top(self, self.storage(id), h, null);
}

// 最高段规整成 bits 位（不是 64 的整数倍时）：over 不是 null 时装不下就跳过去（不然按回绕截掉）
pub fn huge_top(self: *Sel, dst: Mem, h: Huge, over: ?Label) void {
    const rest = h.bits % 64;
    if (rest == 0) return;
    const top = limb(self, dst, h.limbs - 1);
    self.a.load(.q, .rax, top);
    self.a.mov_rr(.q, .rcx, .rax);
    self.extend(.rcx, rest, h.signed);
    if (over) |l| {
        self.a.alu_rr(.cmp, .q, .rcx, .rax);
        self.a.jcc(.ne, l);
    }
    self.a.store(.q, top, .rcx);
}

// dst = lhs op rhs；over 不是 null 时查溢出（加、减、乘）
pub fn binary_huge(self: *Sel, dst: Mem, x: ir.Binary, h: Huge, over: ?Label, span: Span) !void {
    if (h.limbs > 16) return self.no("integer wider than 1024 bits");
    const lhs = self.storage(x.lhs);
    // 正好 128 位的（Windows 上在内存里：basalt 之间按地址传）：读进寄存器，同 Linux 的成对两格一样算（op_128），不调 bs_wide_*——
    // std 的哈希（rapidhash 的 u128 乘）以前在 Windows 上每次都调 bs_wide_mul、bs_wide_shift
    if (h.bits == 128 and x.op != .div and x.op != .rem) {
        if (fast_128(self, x, h.signed)) {
            self.a.store(.q, limb(self, dst, 0), .rax);
            self.a.store(.q, limb(self, dst, 1), .rdx);
            return;
        }
        self.a.load(.q, .rax, limb(self, lhs, 0));
        self.a.load(.q, .rdx, limb(self, lhs, 1));
        if (huge(self, x.rhs) != null) {
            const rhs = self.storage(x.rhs);
            self.a.load(.q, .rcx, limb(self, rhs, 0));
            self.a.load(.q, .r8, limb(self, rhs, 1));
        } else if ((x.op == .shl or x.op == .shr) and self.kinds[x.rhs] == .int) {
            self.get(.rcx, x.rhs);
            self.a.alu_rr(.xor, .d, .r8, .r8);
        } else return self.no("operand kind");
        try op_128(self, x.op, h.signed, over, span);
        self.a.store(.q, limb(self, dst, 0), .rax);
        self.a.store(.q, limb(self, dst, 1), .rdx);
        return;
    }
    switch (x.op) {
        .add, .sub, .add_wrap, .sub_wrap => {
            if (huge(self, x.rhs) == null) return self.no("operand kind");
            const sub = x.op == .sub or x.op == .sub_wrap;
            const rhs = self.storage(x.rhs);
            for i in [0..h.limbs) {
                const at = i as u32;
                self.a.load(.q, .rax, limb(self, lhs, at));
                self.a.load(.q, .rcx, limb(self, rhs, at));
                const op: Asm.Alu = if (sub) (if (at == 0) .sub else .sbb) else (if (at == 0) .add else .adc);
                self.a.alu_rr(op, .q, .rax, .rcx);
                self.a.store(.q, limb(self, dst, at), .rax); // mov 不动标志位：进位接着传
            }
            if (over) |l| if (h.bits % 64 == 0) self.a.jcc(if (h.signed) .o else .b, l);
            huge_top(self, dst, h, over);
        },
        .band, .bor, .bxor => { // 两边都是规整的，结果也是
            if (huge(self, x.rhs) == null) return self.no("operand kind");
            const op: Asm.Alu = switch (x.op) {
                .band => .and_,
                .bor => .or_,
                else => .xor,
            };
            const rhs = self.storage(x.rhs);
            for i in [0..h.limbs) {
                self.a.load(.q, .rax, limb(self, lhs, i as u32));
                self.a.load(.q, .rcx, limb(self, rhs, i as u32));
                self.a.alu_rr(op, .q, .rax, .rcx);
                self.a.store(.q, limb(self, dst, i as u32), .rax);
            }
        },
        .mul, .mul_wrap => {
            if (huge(self, x.rhs) == null) return self.no("operand kind");
            wide_call(self, "bs_wide_mul", dst, x.lhs, .{ .addr = x.rhs }, h, 0);
            if (over) |l| {
                self.a.movzx(.d, .b, .rax, .{ .reg = 0 });
                self.a.test_rr(.d, .rax, .rax);
                self.a.jcc(.ne, l);
            }
            huge_top(self, dst, h, over);
        },
        .div, .rem => { // 除以 0 所有档都查；有符号的 MIN / -1 按回绕（同 128 位的）
            if (huge(self, x.rhs) == null) return self.no("operand kind");
            const rhs = self.storage(x.rhs);
            self.a.load(.q, .rax, limb(self, rhs, 0));
            for i in [1..h.limbs) { self.a.alu_rm(.or_, .q, .rax, limb(self, rhs, i as u32)); }
            self.a.test_rr(.q, .rax, .rax);
            self.a.jcc(.e, self.panic_label(.plain, "division by zero", span));
            wide_call(self, "bs_wide_divmod", dst, x.lhs, .{ .addr = x.rhs }, h, if (x.op == .rem) 1 else 0);
            huge_top(self, dst, h, null);
        },
        .shl, .shr => {
            // 移位量按无符号看（同 ops.binop）：debug 档 >= 位宽 panic，不然取模
            const too_large = "shift amount is too large";
            if (huge(self, x.rhs)) |rh| {
                if (!self.env.checks) return self.no("unchecked shift by a wide integer");
                const rhs = self.storage(x.rhs);
                self.a.load(.q, .rax, limb(self, rhs, 1));
                for i in [2..rh.limbs) { self.a.alu_rm(.or_, .q, .rax, limb(self, rhs, i as u32)); }
                self.a.test_rr(.q, .rax, .rax); // 只有两段时上面一条 or 都没有：load 不动标志位
                self.a.jcc(.ne, self.panic_label(.plain, too_large, span));
                self.a.load(.q, .rax, limb(self, rhs, 0));
            } else if (wide(self, x.rhs) != null) {
                if (!self.env.checks) return self.no("unchecked shift by a 128-bit integer");
                self.get_cell(.rax, x.rhs, 1);
                self.a.test_rr(.q, .rax, .rax);
                self.a.jcc(.ne, self.panic_label(.plain, too_large, span));
                self.get_cell(.rax, x.rhs, 0);
            } else {
                const k = try self.int_of(x.rhs);
                self.get(.rax, x.rhs);
                if (k.signed) self.extend(.rax, k.bits, false);
            }
            if (self.env.checks) {
                self.a.alu_ri(.cmp, .q, .rax, h.bits as i32);
                self.a.jcc(.ae, self.panic_label(.plain, too_large, span));
            } else {
                if (h.bits & (h.bits - 1) != 0) return self.no("unchecked shift of an odd-width integer");
                self.a.alu_ri(.and_, .q, .rax, (h.bits - 1) as i32);
            }
            const kind: u32 = if (x.op == .shl) 0 else if (h.signed) 2 else 1;
            wide_call(self, "bs_wide_shift", dst, x.lhs, .amount, h, kind);
            huge_top(self, dst, h, null);
        },
        else => return self.no_op(x.name()),
    }
}

// 调 bs_wide_*(dst, a, b 的地址或者移位量（在 rax 里）, shape)：shape 见 soft_int_abi
pub fn wide_call(self: *Sel, name: []const u8, dst: Mem, a: ir.Id, b: WideArg, h: Huge, option: u32) void {
    const regs: []const Reg = if (self.env.windows) &win_args else &sysv_args;
    switch (b) {
        .addr => |id| self.a.lea(regs[2], self.storage(id)),
        .amount => self.a.mov_rr(.q, regs[2], .rax),
    }
    self.a.lea(regs[0], dst);
    self.a.lea(regs[1], self.storage(a));
    const shape = h.limbs | (if (h.signed) 0x100 else 0) | (option << 9);
    self.a.mov_ri(.d, regs[3], shape as i64);
    self.a.call(self.env.module.symbol(name));
}

pub fn unary_huge(self: *Sel, id: ir.Id, x: ir.Unary, h: Huge, span: Span) !void {
    const src = self.storage(x.operand);
    const dst = self.storage(id);
    switch (x.op) {
        .bnot => {
            for i in [0..h.limbs) {
                self.a.load(.q, .rax, limb(self, src, i as u32));
                self.a.unary(.not, .q, .{ .reg = 0 });
                self.a.store(.q, limb(self, dst, i as u32), .rax);
            }
            huge_top(self, dst, h, null); // 无符号的：高出 bits 的位翻成了 1
        },
        .neg, .neg_wrap => { // ~x + 1，进位逐段传（not 不动标志位）
            for i in [0..h.limbs) {
                self.a.load(.q, .rax, limb(self, src, i as u32));
                self.a.unary(.not, .q, .{ .reg = 0 });
                self.a.alu_ri(if (i == 0) .add else .adc, .q, .rax, if (i == 0) 1 else 0);
                self.a.store(.q, limb(self, dst, i as u32), .rax);
            }
            // 有符号的最小值取负溢出；无符号的只有 0 能取负（0 取负时最后一段有进位出来）
            const over: ?Label = if (x.op == .neg and self.env.checks) self.panic_label(.plain, "integer overflow", span) else null;
            if (over) |l| if (h.bits % 64 == 0) self.a.jcc(if (h.signed) .o else .ae, l);
            huge_top(self, dst, h, over);
        },
        else => return self.no_op(#tag_name(x.op)),
    }
}

// == / != 看逐段异或以后都是 0；< 是逐段带借位减以后的标志（同 128 位的）
pub fn compare_huge(self: *Sel, id: ir.Id, x: ir.Compare, h: Huge) !void {
    if (huge(self, x.rhs) == null) return self.no("operand kind");
    var lhs = self.storage(x.lhs);
    var rhs = self.storage(x.rhs);
    var cc: Cond = .e;
    switch (x.op) {
        .eq, .ne => {
            self.a.alu_rr(.xor, .d, .rdx, .rdx);
            for i in [0..h.limbs) {
                self.a.load(.q, .rax, limb(self, lhs, i as u32));
                self.a.alu_rm(.xor, .q, .rax, limb(self, rhs, i as u32));
                self.a.alu_rr(.or_, .q, .rdx, .rax);
            }
            cc = if (x.op == .eq) .e else .ne;
        },
        .lt, .gt, .le, .ge => {
            if (x.op == .gt or x.op == .le) {
                const t = lhs;
                lhs = rhs;
                rhs = t;
            }
            const less = x.op == .lt or x.op == .gt;
            cc = if (less) (if (h.signed) .l else .b) else (if (h.signed) .ge else .ae);
            for i in [0..h.limbs) {
                self.a.load(.q, .rax, limb(self, lhs, i as u32));
                self.a.alu_rm(if (i == 0) .cmp else .sbb, .q, .rax, limb(self, rhs, i as u32));
            }
        },
        else => return self.no_op(#tag_name(x.op)),
    }
    self.a.setcc(cc, .rax);
    self.a.movzx(.d, .b, .rax, .{ .reg = 0 });
    self.put(id, .rax);
}

// 有一边比 128 位宽的整数转换：低处照抄、不够的按源的符号补；checked 的看转完再扩回共同的宽度和原值一样、符号对得上（同 ops.resize）
pub fn resize_huge(self: *Sel, id: ir.Id, from: ir.Id, checked: bool, span: Span) !void {
    const to = self.int_shape(id) ?? return self.no("operand kind");
    const src = self.int_shape(from) ?? return self.no("operand kind");
    if (to.limbs > 16 or src.limbs > 16) return self.no("integer wider than 1024 bits");
    // 结果
    if (huge(self, id)) |h| {
        for i in [0..h.limbs) {
            try get_limb(self, .rax, from, i as u32);
            self.a.store(.q, limb(self, self.storage(id), i as u32), .rax);
        }
        huge_top(self, self.storage(id), h, null);
    } else if (wide(self, id) != null) {
        try get_limb(self, .rax, from, 0);
        self.put_cell(id, 0, .rax);
        try get_limb(self, .rax, from, 1);
        self.put_cell(id, 1, .rax);
    } else {
        try get_limb(self, .rax, from, 0);
        self.extend(.rax, to.bits, to.signed);
        self.put(id, .rax);
    }
    if (!(checked and self.env.checks)) return;
    const bad = self.panic_label(.plain, "integer cast doesn't fit", span);
    for i in [0..#max(to.limbs, src.limbs)) {
        try get_limb(self, .rax, from, i as u32);
        try get_limb(self, .rcx, id, i as u32);
        self.a.alu_rr(.cmp, .q, .rax, .rcx);
        self.a.jcc(.ne, bad);
    }
    // 变宽、一样宽时还要看符号（同 ops.resize）：有符号转无符号的源不能是负数，一样宽的无符号转有符号的结果不能是负数。
    // 变窄的只看上面截完扩回来是不是原样（(0 -% t) as i64 这种回绕出来的负数照样收）
    if (to.bits >= src.bits and src.signed != to.signed) {
        if (src.signed) {
            try get_limb(self, .rax, from, src.limbs - 1);
        } else if (to.bits == src.bits) {
            try get_limb(self, .rax, id, to.limbs - 1);
        } else return;
        self.a.test_rr(.q, .rax, .rax);
        self.a.jcc(.s, bad);
    }
}

// ---------------------------------------------------------------- 128 位的 #ctz、#clz、#pop_count、#byte_swap、#min、#max

// 128 位的值读进 lo、hi（Linux 上是成对的两格，Windows 上在内存里：emit.by_ref）；给出有没有符号，不是 128 位的整数给 null
pub fn load_128(self: *Sel, lo: Reg, hi: Reg, id: ir.Id) ?bool {
    if (wide(self, id)) |signed| {
        get_wide(self, lo, hi, id);
        return signed;
    }
    const h = huge(self, id) ?? return null;
    if (h.limbs != 2) return null;
    const m = self.storage(id);
    self.a.load(.q, lo, limb(self, m, 0));
    self.a.load(.q, hi, limb(self, m, 1));
    return h.signed;
}

pub fn store_128(self: *Sel, id: ir.Id, lo: Reg, hi: Reg) void {
    if (self.kinds[id] == .pair) {
        put_wide(self, id, lo, hi);
        return;
    }
    const m = self.storage(id);
    self.a.store(.q, limb(self, m, 0), lo);
    self.a.store(.q, limb(self, m, 1), hi);
}

// 正好 128 位的整数（u100 这类的高段扩了符号或补了 0，按位算的要另外截，不在这里做）
pub fn exactly_128(self: *Sel, id: ir.Id) bool {
    const t = self.f.values.items[id].ty;
    if (t.data != .int and t.data != .enum_) return false;
    return types.int_repr(t).!.data.int.bits == 128;
}

// 操作数是 128 位的整数时：位数的结果是 u32（个数、位置）；byte_swap、bit_reverse 两段各自倒再换位置；min / max 按两段带借位比；
// rotl / rotr 按 128 取模
pub fn numeric_wide(self: *Sel, id: ir.Id, op: hir.Intr, args: []const ir.Id) bool {
    if (huge(self, args[0])) |h| {
        if (h.limbs > 2) return numeric_huge(self, id, op, args, h);
    }
    if (!exactly_128(self, args[0])) return false;
    const signed = load_128(self, .rax, .rdx, args[0]) ?? return false;
    switch (op) {
        .ctz => { // 低段不是 0：它的；不然 64 + 高段的（高段也是 0 时 128）
            const done = self.a.label();
            const low_zero = self.a.label();
            self.a.test_rr(.q, .rax, .rax);
            self.a.jcc(.e, low_zero);
            self.a.bsf(.q, .rax, .rax);
            self.a.jmp(done);
            self.a.bind(low_zero);
            self.a.mov_ri(.q, .rcx, 64);
            self.a.bsf(.q, .rax, .rdx);
            self.a.cmov(.e, .q, .rax, .rcx);
            self.a.alu_ri(.add, .q, .rax, 64);
            self.a.bind(done);
            self.put(id, .rax);
        },
        .clz => { // 高段不是 0：63 - 它的最高位；不然 64 + 低段的（低段也是 0 时 128）
            const done = self.a.label();
            const high_zero = self.a.label();
            self.a.test_rr(.q, .rdx, .rdx);
            self.a.jcc(.e, high_zero);
            self.a.bsr(.q, .rcx, .rdx);
            self.a.mov_ri(.q, .rax, 63);
            self.a.alu_rr(.sub, .q, .rax, .rcx);
            self.a.jmp(done);
            self.a.bind(high_zero);
            self.a.mov_ri(.q, .rcx, -1);
            self.a.bsr(.q, .rax, .rax);
            self.a.cmov(.e, .q, .rax, .rcx);
            self.a.mov_ri(.q, .rcx, 127);
            self.a.alu_rr(.sub, .q, .rcx, .rax);
            self.a.mov_rr(.q, .rax, .rcx);
            self.a.bind(done);
            self.put(id, .rax);
        },
        .pop_count => { // 两段的个数加起来（popcount 用 rax、rcx、rdx 以外的：先把高段挪开）
            self.a.mov_rr(.q, .r11, .rdx);
            self.popcount();
            self.a.mov_rr(.q, .r10, .rax);
            self.a.mov_rr(.q, .rax, .r11);
            self.popcount();
            self.a.alu_rr(.add, .q, .rax, .r10);
            self.put(id, .rax);
        },
        .byte_swap => { // 高段倒过来放低处，低段倒过来放高处
            self.a.bswap(.q, .rax);
            self.a.bswap(.q, .rdx);
            store_128(self, id, .rdx, .rax);
        },
        .bit_reverse => {
            self.reverse_bits(.rax);
            self.reverse_bits(.rdx);
            store_128(self, id, .rdx, .rax);
        },
        .abs => { // 负的取反（最小值回绕成它自己），无符号的原样
            if (signed) negate_if_negative(self, null);
            store_128(self, id, .rax, .rdx);
        },
        .rotl, .rotr => { // 移位量按 128 取模：第 6 位是 1 的先换两段，再两条 shld（按 64 取模，0 的不动）；右转 n 就是左转 -n
            if (load_128(self, .r10, .r11, args[1]) != null) self.a.mov_rr(.q, .rcx, .r10) else self.get(.rcx, args[1]);
            if (op == .rotr) self.a.unary(.neg, .q, .{ .reg = 1 });
            const halves = self.a.label();
            self.a.mov_rr(.q, .r10, .rcx);
            self.a.alu_ri(.and_, .d, .r10, 64);
            self.a.jcc(.e, halves);
            self.a.mov_rr(.q, .r10, .rax);
            self.a.mov_rr(.q, .rax, .rdx);
            self.a.mov_rr(.q, .rdx, .r10);
            self.a.bind(halves);
            self.a.mov_rr(.q, .r10, .rdx);
            self.a.shld_cl(.q, .rdx, .rax);
            self.a.shld_cl(.q, .rax, .r10);
            store_128(self, id, .rax, .rdx);
        },
        .min, .max => { // 两段带借位减：标志是整个 128 位比的结果
            _ = load_128(self, .r10, .r11, args[1]) ?? return false;
            self.a.mov_rr(.q, .rcx, .rax);
            self.a.alu_rr(.cmp, .q, .rcx, .r10);
            self.a.mov_rr(.q, .rcx, .rdx);
            self.a.alu_rr(.sbb, .q, .rcx, .r11);
            const take_other: Cond = if (op == .min) (if (signed) .ge else .ae) else if (signed) .l else .b; // min：x >= y 时要 y
            self.a.cmov(take_other, .q, .rax, .r10);
            self.a.cmov(take_other, .q, .rdx, .r11);
            store_128(self, id, .rax, .rdx);
        },
        else => return false,
    }
    return true;
}

// 比 128 位宽的（位数是 64 的倍数）：调 std 的 bs_wide_count、bs_wide_minmax、bs_wide_rotate、bs_wide_abs
fn numeric_huge(self: *Sel, id: ir.Id, op: hir.Intr, args: []const ir.Id, h: Huge) bool {
    if (h.bits % 64 != 0) return false;
    const same = args.len > 1 and if (huge(self, args[1])) |o| o.limbs == h.limbs else false;
    switch (op) {
        .pop_count, .ctz, .clz => {
            const which: u32 = if (op == .pop_count) 0 else if (op == .ctz) 1 else 2;
            wide_call(self, "bs_wide_count", self.storage(args[0]), args[0], .amount, h, which);
            self.put(id, .rax);
        },
        .min, .max => {
            if (!same) return false;
            wide_call(self, "bs_wide_minmax", self.storage(id), args[0], .{ .addr = args[1] }, h, if (op == .max) 1 else 0);
        },
        .rotl, .rotr => {
            if (!same) return false;
            wide_call(self, "bs_wide_rotate", self.storage(id), args[0], .{ .addr = args[1] }, h, if (op == .rotr) 1 else 0);
        },
        .abs => wide_call(self, "bs_wide_abs", self.storage(id), args[0], .amount, h, 0),
        else => return false,
    }
    return true;
}

// 浮点转 128 位和更宽的整数（同 as：截断、饱和、NaN 是 0）：f64 的位交给 std 的 bs_wide_from_float，写进结果的存储
// （Linux 上 128 位的成对两格在内存里挨着，一样写）；位数不是 64 的倍数的退回 LLVM
pub fn float_to_wide(self: *Sel, id: ir.Id, x: ir.Id) !void {
    const t = self.f.values.items[id].ty;
    if (t.data != .int and t.data != .enum_) return self.no("float to a wide non-integer");
    const info = types.int_repr(t).!.data.int;
    if (info.bits % 64 != 0) return self.no("float to wide int width");
    const d = self.kinds[x].float.double;
    self.fget(d, .xmm0, x);
    if (!d) self.a.float_resize(true, .xmm0, .xmm0);
    self.a.xmm_to_gpr(.q, .rax, .xmm0);
    const dst = if (self.kinds[id] == .agg) self.storage(id) else self.cell(id, 0);
    wide_call(self, "bs_wide_from_float", dst, x, .amount, .{ .bits = info.bits, .signed = info.is_signed, .limbs = info.bits / 64 }, 0);
    c_normalize(self, id); // 成对的分到寄存器的从写好的两格读回去
}

// rax:rdx 是负数时取反（neg 低段、带进位加到高段、再 neg 高段）；flag 给了就在那里记 1（原来是负的），不然记 0
fn negate_if_negative(self: *Sel, flag: ?Reg) void {
    const keep = self.a.label();
    if (flag) |f| self.a.alu_rr(.xor, .d, f, f);
    self.a.test_rr(.q, .rdx, .rdx);
    self.a.jcc(.ns, keep);
    self.a.unary(.neg, .q, .{ .reg = 0 });
    self.a.alu_ri(.adc, .q, .rdx, 0);
    self.a.unary(.neg, .q, .{ .reg = 2 });
    if (flag) |f| self.a.mov_ri(.d, f, 1);
    self.a.bind(keep);
}

// #hash 的 128 位整数（同 ops.hash_value）：两段异或成 rax，接着按 u64 哈希
pub fn hash_wide(self: *Sel, x: ir.Id) bool {
    if (!exactly_128(self, x)) return false;
    _ = load_128(self, .rax, .rdx, x) ?? return false;
    self.a.alu_rr(.xor, .q, .rax, .rdx);
    return true;
}

// 128 位的整数转浮点进 xmm0（同 compiler-rt 的 __floattidf 一类）：高段是 0 的按 u64 转；不然右移 s 位（s = 高段最高位的位置 + 1）
// 成 64 位，移出去的不是 0 就在最低位记 1（粘滞位：只舍入一次），转好再乘 2^s（准的）。有符号的负数先取反、转完翻符号位。
// u100 这类的高段已经按符号扩好，值一样，不用正好 128 位
pub fn int_to_float_wide(self: *Sel, x: ir.Id, d: bool) bool {
    if (huge(self, x)) |h| {
        if (h.limbs > 2) { // 更宽的调 bs_wide_to_float：给出 f64 的位（f32 的已经舍入好）
            wide_call(self, "bs_wide_to_float", self.storage(x), x, .amount, h, if (d) 0 else 1);
            self.a.gpr_to_xmm(.q, .xmm0, .rax);
            if (!d) self.a.float_resize(false, .xmm0, .xmm0);
            return true;
        }
    }
    const signed = load_128(self, .rax, .rdx, x) ?? return false;
    if (signed) negate_if_negative(self, .r8);
    const small = self.a.label();
    const done = self.a.label();
    self.a.test_rr(.q, .rdx, .rdx);
    self.a.jcc(.e, small);
    self.a.bsr(.q, .r9, .rdx); // p：s = p + 1
    self.a.mov_rr(.q, .r11, .rax); // 移出去的是低段的低 s 位：左移 64 - s 位还剩的
    self.a.mov_ri(.q, .rcx, 63);
    self.a.alu_rr(.sub, .q, .rcx, .r9);
    self.a.shift_cl(.shl, .q, .r11);
    self.a.mov_rr(.q, .rcx, .r9); // 右移 p 再右移 1（shrd 按 64 取模：一次移 s = 64 位不行）
    self.a.shrd_cl(.q, .rax, .rdx);
    self.a.shift_cl(.shr, .q, .rdx);
    self.a.mov_ri(.d, .rcx, 1);
    self.a.shrd_cl(.q, .rax, .rdx);
    self.a.alu_rr(.xor, .d, .rcx, .rcx);
    self.a.test_rr(.q, .r11, .r11);
    self.a.setcc(.ne, .rcx);
    self.a.alu_rr(.or_, .q, .rax, .rcx);
    self.u64_to_float(d);
    self.a.mov_rr(.q, .rax, .r9); // 2^s 的位：指数是偏置 + p + 1
    self.a.alu_ri(.add, .q, .rax, if (d) 1024 else 128);
    self.a.shift_ri(.shl, .q, .rax, if (d) 52 else 23);
    self.a.gpr_to_xmm(if (d) .q else .d, .xmm1, .rax);
    self.a.farith(.mul, d, .xmm0, .xmm1);
    self.a.jmp(done);
    self.a.bind(small);
    self.u64_to_float(d);
    self.a.bind(done);
    if (signed) {
        const keep = self.a.label();
        const w: Width = if (d) .q else .d;
        self.a.test_rr(.q, .r8, .r8);
        self.a.jcc(.e, keep);
        self.a.xmm_to_gpr(w, .rax, .xmm0);
        self.a.mov_ri(.q, .rcx, if (d) #bit_cast(i64, 0x8000000000000000 as u64) else 0x80000000);
        self.a.alu_rr(.xor, w, .rax, .rcx);
        self.a.gpr_to_xmm(w, .xmm0, .rax);
        self.a.bind(keep);
    }
    return true;
}

// 128 位的整数转枚举（as 写的，debug 档查）：两段都等于某个成员（同 select.check_enum）
pub fn check_enum_wide(self: *Sel, x: ir.Id, to: *Type, repr: *Type, span: Span) bool {
    if (huge(self, x)) |h| {
        if (h.limbs > 2) return check_enum_huge(self, x, to, repr, h, span);
    }
    _ = load_128(self, .rax, .rdx, x) ?? return false;
    const ok = self.a.label();
    for m in to.data.enum_.members.items {
        if (!types.fits(m.value, repr)) continue;
        const v = #bit_cast(u128, m.value);
        const next = self.a.label();
        self.a.mov_ri(.q, .rcx, #bit_cast(i64, #trunc(u64, v)));
        self.a.alu_rr(.cmp, .q, .rax, .rcx);
        self.a.jcc(.ne, next);
        self.a.mov_ri(.q, .rcx, #bit_cast(i64, #trunc(u64, v >> 64)));
        self.a.alu_rr(.cmp, .q, .rdx, .rcx);
        self.a.jcc(.e, ok);
        self.a.bind(next);
    }
    self.a.jmp(self.panic_label(.plain, "the integer is not a value of the enum ('as' to an enum)", span));
    self.a.bind(ok);
    return true;
}

// 更宽的整数转枚举：成员都在 i64 的范围里时，高的各段都得是最低段的符号扩展，再只比最低段（成员有更大的交回 LLVM）
fn check_enum_huge(self: *Sel, x: ir.Id, to: *Type, repr: *Type, h: Huge, span: Span) bool {
    const lo = -(1 as i128 << 63);
    const hi = 1 as i128 << 63;
    for m in to.data.enum_.members.items {
        if (types.fits(m.value, repr) and (m.value < lo or m.value >= hi)) return false;
    }
    const bad = self.panic_label(.plain, "the integer is not a value of the enum ('as' to an enum)", span);
    const src = self.storage(x);
    self.a.load(.q, .rax, limb(self, src, 0));
    self.a.mov_rr(.q, .rcx, .rax);
    self.a.shift_ri(.sar, .q, .rcx, 63);
    for i in [1..h.limbs) {
        self.a.alu_rm(.cmp, .q, .rcx, limb(self, src, i as u32));
        self.a.jcc(.ne, bad);
    }
    const ok = self.a.label();
    for m in to.data.enum_.members.items {
        if (!types.fits(m.value, repr)) continue;
        self.a.mov_ri(.q, .rcx, #trunc(i64, m.value));
        self.a.alu_rr(.cmp, .q, .rax, .rcx);
        self.a.jcc(.e, ok);
    }
    self.a.jmp(bad);
    self.a.bind(ok);
    return true;
}

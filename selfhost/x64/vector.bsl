//*
向量运算直接用 AVX / AVX2（toolchain.md 第六阶段的第 7 步；自己定的做法）：128 位、256 位的整数和浮点向量里，
逐分量的加减乘、按位、移位、取反（native 说收的）不拆成分量（bir/scalarize.bsl 跳过它们），在 xmm0 / ymm0 里算一条指令。
向量的值照旧是内存里的聚合（同 scalarize 拆的那些、调用、块参数），所以每条是 读进 ymm0、和另一个操作数（内存）算、写回去；
用过 ymm 以后接 vzeroupper（后面的标量浮点是 SSE 的编码，脏的高半有切换的代价）。只在 release 档（不查溢出、移位量）、
CPU 档有 AVX2 时收（默认的 x86-64-v3 有）；别的照旧拆成分量。只用选指令的临时寄存器 xmm0、xmm1、rax，不调函数。
从 select.bsl 拆出来的一组 Sel 的操作：收 self: *Sel 的函数，同一个文件夹里 pub 的直接看得见
*//

import basalt.bir.ir;
import basalt.front.hir;
import basalt.front.types.{Type};
import basalt.mc.env.{Env};
import .encode.{Xmm};

// 向量的样子：分量的位数、是不是浮点、有没有符号，整个是 256 位（ymm）还是 128 位（xmm）
const Shape = struct { bits: u32, float: bool, signed: bool, l: bool };

fn shape_of(t: *Type) ?Shape {
    if (t.data != .vector or t.data.vector.rows != 0) return null;
    const e = t.data.vector.elem;
    var bits: u32 = 0;
    var float = false;
    var signed = false;
    switch (e.data) {
        .int => |info| {
            bits = info.bits;
            signed = info.is_signed;
        },
        .float => |k| {
            float = true;
            bits = switch (k) {
                .f32 => 32,
                .f64 => 64,
                else => return null,
            };
        },
        else => return null,
    }
    if (bits != 8 and bits != 16 and bits != 32 and bits != 64) return null;
    const total = bits * t.data.vector.len;
    if (total != 128 and total != 256) return null;
    return .{ .bits, .float, .signed, .l = total == 256 };
}

fn has_avx2(env: *const Env) bool {
    for f in env.cpu_features { if (f == "avx2") return true; }
    return false;
}

// 这个值的运算由这里直接算（scalarize 跳过它）
pub fn native_vector(env: *const Env, f: *const ir.Function, id: ir.Id) bool {
    if (env.checks or !has_avx2(env)) return false;
    const v = f.values.items[id];
    const s = shape_of(v.ty) ?? return false;
    return switch (v.op) {
        .binary => |b| binary_ok(f, s, b),
        .unary => |u| !s.float and (u.op == .bnot or u.op == .neg_wrap),
        else => false,
    };
}

fn binary_ok(f: *const ir.Function, s: Shape, b: ir.Binary) bool {
    if (s.float) return b.op == .add or b.op == .sub or b.op == .mul or b.op == .div;
    return switch (b.op) {
        .add, .add_wrap, .sub, .sub_wrap, .band, .bor, .bxor => true,
        .mul, .mul_wrap => s.bits == 16 or s.bits == 32,
        .shl, .shr => {
            if (s.bits == 8 or (b.op == .shr and s.signed and s.bits == 64)) return false; // 没有 8 位的移位、AVX2 没有 64 位的算术右移
            if (!is_vec(f, b.rhs) or splat_const(f, b.rhs) != null) return true; // 都移一样多：按立即数或者 xmm 里的位数
            return s.bits >= 32; // 各移各的：vpsllv / vpsrlv / vpsrav 只有 32、64 位的
        },
        else => false,
    };
}

fn is_vec(f: *const ir.Function, id: ir.Id) bool {
    return f.values.items[id].ty.data == .vector;
}

// 分量都是同一个整数常量的向量（`x >> 7` 的右边拼成的那种）：那个常量
fn splat_const(f: *const ir.Function, id: ir.Id) ?u8 {
    const op = f.values.items[id].op;
    if (op != .array or op.array.len == 0) return null;
    var c: ?i512 = null;
    for e in op.array {
        const eo = f.values.items[e].op;
        if (eo != .int) return null;
        if (c) |k| if (k != eo.int) return null;
        c = eo.int;
    }
    const k = c.!;
    return if (k >= 0 and k < 256) #trunc(u8, #bit_cast(u512, k)) else null;
}

// 各种整数运算的操作码（VEX.66.0F 表，按分量 8、16、32、64 位）
fn int_op(op: hir.BinOp, bits: u32) ?u8 {
    const i: usize = switch (bits) {
        8 => 0,
        16 => 1,
        32 => 2,
        else => 3,
    };
    return switch (op) {
        .add, .add_wrap => [4]u8{ 0xFC, 0xFD, 0xFE, 0xD4 }[i],
        .sub, .sub_wrap => [4]u8{ 0xF8, 0xF9, 0xFA, 0xFB }[i],
        .band => 0xDB,
        .bor => 0xEB,
        .bxor => 0xEF,
        else => null,
    };
}

pub fn vector_binary(self: *Sel, id: ir.Id, x: ir.Binary) void {
    const s = shape_of(self.f.values.items[id].ty).!;
    const ymm0: Xmm = .xmm0;
    self.a.vmovdqu_load(s.l, ymm0, self.storage(x.lhs));
    const rhs_mem = if (is_vec(self.f, x.rhs)) self.storage(x.rhs) else null;
    if (s.float) {
        const op: u8 = switch (x.op) {
            .add => 0x58,
            .sub => 0x5C,
            .mul => 0x59,
            else => 0x5E,
        };
        self.a.vop(1, if (s.bits == 64) 1 else 0, false, s.l, op, ymm0, ymm0, .{ .mem = rhs_mem.! });
    } else switch (x.op) {
        .mul, .mul_wrap => {
            if (s.bits == 16) self.a.vop(1, 1, false, s.l, 0xD5, ymm0, ymm0, .{ .mem = rhs_mem.! }) else self.a.vop(2, 1, false, s.l, 0x40, ymm0, ymm0, .{ .mem = rhs_mem.! });
        },
        .shl, .shr => shift(self, s, x, ymm0),
        else => self.a.vop(1, 1, false, s.l, int_op(x.op, s.bits).!, ymm0, ymm0, .{ .mem = rhs_mem.! }),
    }
    self.a.vmovdqu_store(s.l, self.storage(id), ymm0);
    if (s.l) self.a.vzeroupper();
}

// 移位：都移一样多的按立即数（66 0F 71 / 72 / 73 /n）或者 xmm1 里的位数（D1… / E1… / F1…）；各移各的用 AVX2 的 vpsllv / vpsrlv / vpsrav
fn shift(self: *Sel, s: Shape, x: ir.Binary, v: Xmm) void {
    const left = x.op == .shl;
    const arith = !left and s.signed;
    const row: usize = if (s.bits == 16) 0 else if (s.bits == 32) 1 else 2;
    const amount: ?u8 = if (is_vec(self.f, x.rhs)) splat_const(self.f, x.rhs) else if (self.f.values.items[x.rhs].op is .int k) (if (k >= 0 and k < 256) #trunc(u8, #bit_cast(u512, k)) else null) else null;
    if (amount) |n| {
        const ext: u8 = if (left) 6 else if (arith) 4 else 2;
        self.a.vshift_imm(s.l, [3]u8{ 0x71, 0x72, 0x73 }[row], ext, v, v, n);
        return;
    }
    if (!is_vec(self.f, x.rhs)) { // 标量的位数：放进 xmm1 的低 64 位
        self.get(.rax, x.rhs);
        self.a.vmov_from_gpr(true, .xmm1, .rax);
        const op = if (left) [3]u8{ 0xF1, 0xF2, 0xF3 }[row] else if (arith) [3]u8{ 0xE1, 0xE2, 0 }[row] else [3]u8{ 0xD1, 0xD2, 0xD3 }[row];
        self.a.vop(1, 1, false, s.l, op, v, v, .{ .reg = 1 });
        return;
    }
    const op: u8 = if (left) 0x47 else if (arith) 0x46 else 0x45;
    self.a.vop(2, 1, s.bits == 64, s.l, op, v, v, .{ .mem = self.storage(x.rhs) });
}

pub fn vector_unary(self: *Sel, id: ir.Id, x: ir.Unary) void {
    const s = shape_of(self.f.values.items[id].ty).!;
    const ymm0: Xmm = .xmm0;
    const ymm1: Xmm = .xmm1;
    if (x.op == .bnot) { // 和全 1 异或（vpcmpeqd 自己比自己得全 1）
        self.a.vop(1, 1, false, s.l, 0x76, ymm1, ymm1, .{ .reg = 1 });
        self.a.vop(1, 1, false, s.l, 0xEF, ymm0, ymm1, .{ .mem = self.storage(x.operand) });
    } else { // 0 减它
        self.a.vop(1, 1, false, s.l, 0xEF, ymm1, ymm1, .{ .reg = 1 });
        self.a.vop(1, 1, false, s.l, int_op(.sub, s.bits).!, ymm0, ymm1, .{ .mem = self.storage(x.operand) });
    }
    self.a.vmovdqu_store(s.l, self.storage(id), ymm0);
    if (s.l) self.a.vzeroupper();
}

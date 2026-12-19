//*
AAPCS64 的 C 约定落到寄存器上（Linux 的 arm64；分类照 basalt.abi.cconv 的 aapcs，同 clang 的 AArch64ABIInfo）：
每个参数、返回值在哪几个寄存器、还是传地址。select.bsl 拿它做两个方向的转换——调 C 的函数（Sel.call）、给 C 调的转接函数（Sel.c_entry）：
basalt 之间聚合传地址、返回经 x8，C 那边 16 字节以内的聚合拆进整数寄存器、同类浮点的（HFA）进连续的 v 寄存器。

    const p = cabi.plan(&env.cconv, sig) ?? return …;   // 放不下（要上栈的、向量、f128、Darwin……）是 null
*//

import std.core.mem;
import basalt.abi.cconv;
import basalt.front.types.{Type};
import .encode.{Fp};

pub const Loc = union(enum) {
    ignore, // 不占位置（void、空的聚合）
    gpr: u8, // 一个 x 寄存器：整数、指针、8 字节以内的聚合
    gprs: struct { first: u8, n: u8 }, // 连着的几个 x 寄存器：16 字节以内的聚合（对齐 16 的从双数号起）
    fpr: struct { reg: u8, fp: Fp }, // 一个 v 寄存器：f32 / f64
    hfa: struct { first: u8, n: u8, fp: Fp, size: u32 }, // 连着的 n 个 v 寄存器：同类浮点的聚合，每个成员 size 字节
    qreg: u8, // 一个整 128 位的 v 寄存器：f128（basalt 之间按地址传，自己的后端当聚合）
    indirect: u8, // 参数：调用方拷的一份的地址在这个 x 寄存器；返回：经 x8 给的地址（sret）
};

pub const Plan = struct {
    args: []Loc,
    ret: Loc,
};

// 签名在 C 约定里每个参数、返回值的位置；有放不下的（上栈、向量、f16 / f128、Darwin 的扩展）给 null
pub fn plan(cx: *const cconv.Cx, sig: *Type) ?Plan {
    if (cx.platform.os == .macos) return null; // Darwin：小整数由调用方扩展、HFA 栈上的对齐不同，还没核对
    const c = cconv.classify_sig(cx, sig, false) ?? return null;
    const ft = sig.data.function;
    var ni: u8 = 0;
    var nf: u8 = 0;
    const args = mem.alloc(cx.keep, Loc, ft.params.len);
    for p, i in ft.params, [0..) {
        _ = p;
        args[i] = place(c.args[i], &ni, &nf, false) ?? return null;
    }
    var ri: u8 = 0;
    var rf: u8 = 0;
    const ret = place(c.ret, &ri, &rf, true) ?? return null;
    return Plan{ .args, .ret };
}

// 一个参数 / 返回值：按分类的样子占下一个（几个）寄存器
fn place(a: cconv.Arg, ni: *u8, nf: *u8, ret: bool) ?Loc {
    if (a.flatten or a.pad != null or a.inreg or a.padded) return null;
    switch (a.kind) {
        .ignore => return .ignore,
        .indirect => {
            if (ret) return Loc{ .indirect = 8 };
            if (a.byval or ni.* == 8) return null;
            ni.* += 1;
            return Loc{ .indirect = ni.* - 1 };
        },
        .direct, .extend => {},
        else => return null,
    }
    const co = a.coerce ?? return null;
    switch (co) {
        .one => |p| {
            if (is_f128(p)) {
                if (nf.* == 8) return null;
                nf.* += 1;
                return Loc{ .qreg = nf.* - 1 };
            }
            if (scalar_fp(p)) |fp| return take_fp(nf, 1, fp, 0, false);
            const bits = int_bits(p) ?? return null;
            if (bits <= 64) return take_gp(ni, 1, false);
            if (bits == 128) return take_gp(ni, 2, true); // 对齐 16 的聚合（i128）：双数号起的一对
            return null;
        },
        .array => |arr| {
            if (arr.len == 0 or arr.len > 4) return null;
            if (scalar_fp(arr.elem)) |fp| return take_fp(nf, arr.len as u8, fp, fp_size(fp), true);
            const bits = int_bits(arr.elem) ?? return null;
            if (bits != 64 or arr.len > 2) return null;
            return take_gp(ni, arr.len as u8, false);
        },
        .record => |r| { // 返回 HFA：成员一样的字面结构体
            if (r.parts.len == 0 or r.parts.len > 4 or r.packed) return null;
            const fp = scalar_fp(r.parts[0]) ?? return null;
            for p in r.parts {
                const pf = scalar_fp(p) ?? return null;
                if (pf != fp) return null;
            }
            return take_fp(nf, r.parts.len as u8, fp, fp_size(fp), true);
        },
    }
}

fn take_gp(ni: *u8, n: u8, even: bool) ?Loc {
    if (even) ni.* = (ni.* + 1) & ~(1 as u8);
    if (ni.* + n > 8) return null;
    const first = ni.*;
    ni.* += n;
    return if (n == 1) Loc{ .gpr = first } else Loc{ .gprs = .{ .first, .n } };
}

fn take_fp(nf: *u8, n: u8, fp: Fp, size: u32, group: bool) ?Loc {
    if (nf.* + n > 8) return null;
    const first = nf.*;
    nf.* += n;
    return if (!group) Loc{ .fpr = .{ .reg = first, .fp } } else Loc{ .hfa = .{ .first, .n, .fp, .size } };
}

// f32 / f64 的一格（值本身或者标量的 float）；别的给 null
fn scalar_fp(p: cconv.Part) ?Fp {
    const k = switch (p) {
        .scalar => |s| if (s == .float) s.float else return null,
        .value => |v| if (v.data == .float) v.data.float else return null,
        else => return null,
    };
    return switch (k) {
        .f32 => .s,
        .f64 => .d,
        else => null,
    };
}

fn is_f128(p: cconv.Part) bool {
    return switch (p) {
        .scalar => |s| s == .float and s.float == .f128,
        .value => |v| v.data == .float and v.data.float == .f128,
        else => false,
    };
}

fn fp_size(fp: Fp) u32 {
    return if (fp == .s) 4 else 8;
}

// 整数 / 指针的一格有多少位（值本身：bool 1 位、指针 64 位、整数和枚举按它的位数）；别的给 null
fn int_bits(p: cconv.Part) ?u32 {
    return switch (p) {
        .scalar => |s| switch (s) {
            .ptr => 64,
            .int => |bits| bits,
            .float => null,
        },
        .value => |v| switch (v.data) {
            .pointer, .optional => 64, // ?*T 是可以为空的指针（别的可选值不是标量，到不了这里）
            .bool_ => 1,
            .int, .enum_, .error_set => if (basalt_int_bits(v)) |b| b else null,
            .struct_ => |st| if (st.backing) |bk| basalt_int_bits(bk) else null,
            else => null,
        },
        else => null,
    };
}

fn basalt_int_bits(t: *Type) ?u32 {
    return switch (t.data) {
        .int => |info| info.bits,
        .error_set => 16,
        .enum_ => |e| if (e.tag) |tg| basalt_int_bits(tg) else null,
        else => null,
    };
}

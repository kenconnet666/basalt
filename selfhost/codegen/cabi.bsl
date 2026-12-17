//*
C 的调用约定（syntax.md 第 17 节）：extern / export 的函数、*fn 按 C 的约定传参。C++ 版是把签名翻成 C 原型交给进程里的 clang 算；
这里照 clang 的 X86_64ABIInfo（SysV）和 WinX86_64ABIInfo（Win64）用 basalt 写（docs/plan.md 的自举一行，参考 Zig 的 x86_64/abi.zig），
目标是 x86-64-v3（AVX2：256 位的向量放寄存器）。basalt 的类型照 C++ 的 cinterop/abi.cpp 对到 C：切片、接口值、Fn 是两个字段的结构体，
?T 是 { T, u8 }、E!T 是 { T, u16 }、联合是 { 标签, union { 各变体 } }；C 里没有的（数组当参数、bool 的向量、矩阵、不是 8 / 16 / 32 / 64 / 128 位的整数）
plan 给 null（*fn 照 basalt 之间的约定，extern / export 记进 Emitter.unsupported）。

分类（SysV）按 basalt 的类型走（联合按各变体合并，同 clang 按 C 的字段）；coerce 成什么类型照 clang 的 GetINTEGERTypeAtOffset /
GetSSETypeAtOffset 在 LLVM 的类型上找。生成：c_call 调 C 的函数、c_thunk 给 C 调的转接函数（export、*fn 取地址）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import ..sema.hir;
import ..sema.types;
import .llvm;
import .emit.{Emitter, Val};
import .exprs;
import ..platform;

const Type = types.Type;

pub const Kind = enum { direct, extend, indirect, ignore };

// 一个参数 / 返回值怎么传（同 clang 的 ABIArgInfo 里我们用到的那些）
pub const Arg = struct {
    kind: Kind = .ignore,
    coerce: ?*llvm.Type = null, // direct / extend：按什么类型传
    flatten: bool = false, // direct 且 coerce 是结构体：拆成几个参数（只有参数）
    byval: bool = false, // indirect：SysV 上按值压栈；Win64 上传调用方拷贝的地址
    sext: bool = false,
    zext: bool = false,
    align: u32 = 0, // indirect 的对齐
    stack_align: u32 = 0, // direct 的参数放到栈上时的对齐（AAPCS64 的 HFA：alignstack）
    padded: bool = false, // flatten 的结构体里有 [N x i8] 的填充：拆参数时跳过它们（RISC-V 的浮点结构体，同 clang 的 CoerceAndExpand）
    inreg: bool = false, // 标 inreg（MIPS N64 的聚合：小端上返回值提升成 i64、带 f128 的按 $f0 / $f1 返回）；拆开的每个都标
    pad: ?*llvm.Type = null, // 前面先放一个这个类型的空参数（MIPS N64 按 16 对齐的参数：同 clang 的 PaddingType），调用时传 undef
};

// 一个签名的传法和它在 IR 里排出来的样子
pub const Lower = struct {
    ret: Arg,
    args: []Arg, // 固定的参数；变参的部分检查时按 C 的默认提升做好了，直接传
    fty: *llvm.Type,
    sret: bool,
    first: []u32, // 每个参数占的第一个 IR 参数
    count: []u32, // 占几个
};

pub const Target = enum { win64, sysv, aapcs64, darwin_arm64, lp64d, elfv2, zarch, n64, i386, aapcs32, aapcs32_soft }; // aapcs32：32 位 ARM 的硬浮点（AAPCS-VFP）；aapcs32_soft：没有 FPU 的（Cortex-M0、M3：浮点、HFA 都按整数传）； // aapcs64：Linux 的 arm64；darwin_arm64：macOS 的（小整数由调用方扩展）；
// lp64d：Linux 的 riscv64、loongarch64（clang 的 LoongArchABIInfo 和 RISCVABIInfo 的规矩一样：浮点进浮点寄存器、一两个浮点字段的结构体拆开、
// 64 位上 u32 也符号扩展、变参里 16 字节对齐的占对齐的一对）；Windows 的 arm64 照 aapcs64（标量的变参 LLVM 的后端按 Windows 的规矩放，别的差别以后按 CI 补）

// 目标平台用哪套 C 的调用约定
pub fn abi_of(t: platform.Target) Target {
    return switch (t.arch) {
        .x86_64 => if (t.os == .windows) .win64 else .sysv, // Intel 的 macOS 也是 SysV
        .aarch64 => if (t.os == .macos) .darwin_arm64 else .aapcs64,
        .riscv64, .loongarch64 => .lp64d,
        .powerpc64le => .elfv2,
        .s390x => .zarch,
        .mips64el => .n64,
        .i686 => .i386,
        .armv7 => .aapcs32,
        .thumbv6m, .thumbv7m, .thumbv7em, .thumbv8m => if (t.hard_float()) .aapcs32 else .aapcs32_soft,
        .spirv => .sysv, // GPU 的模块里没有 C 的函数（检查时报），走不到
    };
}

// ---------------------------------------------------------------- C 里有没有

// t 能不能按值到 C（参数、返回值）；field：结构体的字段（数组也行）
pub fn c_ok(t: *Type, field: bool) bool {
    return switch (t.data) {
        .void_, .noreturn => !field,
        .bool_, .pointer, .error_set, .slice, .interface_, .closure => true,
        .int, .enum_ => int_ok(types.int_repr(t).!.data.int.bits),
        .float => true,
        .array => |a| field and c_ok(a.elem, true),
        .vector => |v| v.rows == 0 and v.elem.data != .bool_ and c_ok(v.elem, true),
        .optional => |o| o.data == .pointer or c_ok(o, true),
        .error_union => |u| u.payload.data == .void_ or c_ok(u.payload, true),
        .struct_ => |s| {
            if (s.backing) |bt| return int_ok(bt.data.int.bits);
            for f in s.fields.items {
                if (f.ty.data != .void_ and !c_ok(f.ty, true)) return false;
            }
            return true;
        },
        .union_ => |u| {
            for v in u.variants.items {
                if (v.payload.data != .void_ and !c_ok(v.payload, true)) return false;
            }
            return true;
        },
        else => false,
    };
}

fn int_ok(bits: u32) bool {
    return bits == 8 or bits == 16 or bits == 32 or bits == 64 or bits == 128;
}

// 签名到得了 C 吗
pub fn sig_ok(ft: types.FnInfo) bool {
    if (!c_ok(ft.ret, false)) return false;
    for p in ft.params {
        if (p.data == .void_ or !c_ok(p, false)) return false;
    }
    return true;
}

// ---------------------------------------------------------------- 字段：按 C 的样子看一个类型

// 记录（结构体、联合、两个字段的那些）里的一个字段：ty 为空时是 bytes 个字节的整数（切片的长度、?T 的 has、E!T 的错误编号）
const Field = struct { ty: ?*Type, bytes: u32 = 0, off: u64 };

// t 当 C 的记录时的字段（偏移照 LLVM 的布局）；不是记录的给空
fn fields(e: *Emitter, t: *Type, out: *List(Field)) bool {
    const a = e.a;
    switch (t.data) {
        .slice, .interface_, .closure => {
            out.push(a, .{ .ty = null, .bytes = 8, .off = 0 }).!;
            out.push(a, .{ .ty = null, .bytes = 8, .off = 8 }).!;
        },
        .optional => |o| {
            if (o.data == .pointer) return false;
            out.push(a, .{ .ty = o, .off = 0 }).!;
            out.push(a, .{ .ty = null, .bytes = 1, .off = e.api.offset_of_element(e.dl, e.mem_type(t), 1) }).!;
        },
        .error_union => |u| {
            if (u.payload.data == .void_) return false;
            out.push(a, .{ .ty = u.payload, .off = 0 }).!;
            out.push(a, .{ .ty = null, .bytes = 2, .off = e.api.offset_of_element(e.dl, e.mem_type(t), 1) }).!;
        },
        .struct_ => |s| {
            if (s.backing != null) return false;
            const lt = e.struct_type(t);
            for f, i in s.fields.items, [0..) {
                if (f.ty.data == .void_) continue; // void 的字段不占地方，C 里不写
                out.push(a, .{ .ty = f.ty, .off = e.api.offset_of_element(e.dl, lt, e.field_slot(t, i)) }).!;
            }
        },
        .union_ => |u| {
            const lt = e.union_type(t);
            out.push(a, .{ .ty = u.tag.!, .off = 0 }).!;
            if (e.api.count_struct_element_types(lt) < 2) return true;
            const at = e.api.offset_of_element(e.dl, lt, 1);
            for v in u.variants.items {
                if (v.payload.data == .void_ or v.payload.data == .error_) continue;
                out.push(a, .{ .ty = v.payload, .off = at }).!;
            }
        },
        else => return false,
    }
    return true;
}

fn is_record(t: *Type) bool {
    return switch (t.data) {
        .slice, .interface_, .closure, .struct_, .union_ => !(t.data == .struct_ and t.data.struct_.backing != null),
        .optional => |o| o.data != .pointer,
        .error_union => |u| u.payload.data != .void_,
        else => false,
    };
}

fn field_size(e: *Emitter, f: Field) u64 {
    return if (f.ty) |t| e.size_of(t) else f.bytes;
}

fn field_align(e: *Emitter, f: Field) u64 {
    return if (f.ty) |t| e.align_of(t) else f.bytes;
}

// 字节 [start, end) 里有没有用户的数据（clang 的 BitsContainNoUserData 反过来，按字节算）：t 在 off 处
fn has_data(e: *Emitter, t: *Type, off: u64, start: u64, end: u64) bool {
    if (off >= end) return false;
    if (t.data == .array) {
        const a = t.data.array;
        const es = e.size_of(a.elem);
        for i in [0..a.len) {
            if (has_data(e, a.elem, off + i * es, start, end)) return true;
        }
        return false;
    }
    var fs: List(Field) = .{};
    if (fields(e, t, &fs)) {
        for f in fs.items {
            if (f.ty) |ft| {
                if (has_data(e, ft, off + f.off, start, end)) { fs.deinit(e.a); return true; };
            } else if (off + f.off < end and off + f.off + f.bytes > start) {
                fs.deinit(e.a);
                return true;
            }
        }
        fs.deinit(e.a);
        return false;
    }
    const outcome: bool = off + e.size_of(t) > start;
    fs.deinit(e.a);
    return outcome; // 标量：整个都是数据
}

// ---------------------------------------------------------------- SysV 的分类（clang 的 X86_64ABIInfo::classify）

const Class = enum { none, integer, sse, sseup, x87, x87up, memory }; // x87 / x87up：f80（C 的 long double）

const Classes = struct { lo: Class = .none, hi: Class = .none };

fn merge(acc: Class, field: Class) Class {
    if (acc == field or field == .none) return acc;
    if (field == .memory) return .memory;
    if (acc == .none) return field;
    if (acc == .integer or field == .integer) return .integer;
    if (field == .x87 or field == .x87up or acc == .x87 or acc == .x87up) return .memory;
    return .sse;
}

// 合并完的收尾：有 memory 的整个是 memory；超过 16 字节的只有（SSE, SSEUP…）能放寄存器；SSEUP 前面不是 SSE 的当 SSE
fn post_merge(size: u64, c: *Classes) void {
    if (c.hi == .memory) c.lo = .memory;
    if (c.hi == .x87up and c.lo != .x87) c.lo = .memory; // ABI 0.98 起（clang 只在 Darwin 上不这么做）
    if (size > 16 and (c.lo != .sse or c.hi != .sseup)) c.lo = .memory;
    if (c.hi == .sseup and c.lo != .sse) c.hi = .sse;
}

// off 字节处的一个类别：落在第一个还是第二个八字节
fn put(c: *Classes, off: u64, cls: Class) void {
    if (off < 8) c.lo = cls else c.hi = cls;
}

// SysV 上多宽的向量放寄存器：按 CPU 的档（同 clang 的 X86_64ABIInfo 按 AVX 的档：没有 AVX 16 字节、AVX 32、AVX-512 64）。
// 包里的 C 也按这一档的 -march 编，两边对得上；安卓的 x86_64 基线是 x86-64-v2（没有 AVX），256 位的向量走内存
fn avx_bytes(e: *const Emitter) u64 {
    const cpu = e.opts.cpu orelse platform.default_cpu(e.opts.platform);
    return #max(cpu.vector_bits / 8, 16) as u64;
}

fn classify(e: *Emitter, t: *Type, off: u64, named: bool) Classes {
    var c = Classes{};
    put(&c, off, .memory);
    switch (t.data) {
        .void_, .noreturn => put(&c, off, .none),
        .bool_, .pointer, .error_set => put(&c, off, .integer),
        .float => |k| switch (k) {
            .f128 => { // __float128：（SSE, SSEUP）
                c.lo = .sse;
                c.hi = .sseup;
            },
            .f80 => { // long double：（X87, X87UP）
                c.lo = .x87;
                c.hi = .x87up;
            },
            else => put(&c, off, .sse),
        },
        .int, .enum_ => {
            if (types.int_repr(t).!.data.int.bits == 128) {
                c.lo = .integer;
                c.hi = .integer;
            } else {
                put(&c, off, .integer);
            }
        },
        .vector => |v| {
            const size = e.size_of(t);
            if (size <= 4) {
                put(&c, off, .integer);
                if (off / 8 != (off + size - 1) / 8) c.hi = c.lo; // 跨了八字节的边界
            } else if (size == 8) {
                if (v.elem.data == .float and v.elem.data.float == .f64) return c; // gcc 把 <1 x double> 放内存里
                const it = types.int_repr(v.elem);
                put(&c, off, if (it != null and it.!.data.int.bits == 64) .integer else .sse);
                if (off != 0 and off != 8) c.hi = c.lo;
            } else if (size == 16 or (named and size <= avx_bytes(e))) {
                c.lo = .sse;
                c.hi = .sseup;
            }
        },
        .array => |a| {
            const size = e.size_of(t);
            const es = e.size_of(a.elem);
            if (size > 16 and (size != es or size > avx_bytes(e))) return c;
            put(&c, off, .none);
            for i in [0..a.len) {
                const f = classify(e, a.elem, off + i * es, named);
                c.lo = merge(c.lo, f.lo);
                c.hi = merge(c.hi, f.hi);
                if (c.lo == .memory or c.hi == .memory) break;
            }
            post_merge(size, &c);
        },
        .optional => |o| {
            if (o.data == .pointer) {
                put(&c, off, .integer);
            } else {
                classify_record(e, t, off, named, &c);
            }
        },
        .struct_ => |s| {
            if (s.backing) |bt| return classify(e, bt, off, named);
            classify_record(e, t, off, named, &c);
        },
        .slice, .interface_, .closure, .error_union, .union_ => {
            if (t.data == .error_union and t.data.error_union.payload.data == .void_) {
                put(&c, off, .integer);
            } else {
                classify_record(e, t, off, named, &c);
            }
        },
        else => {},
    }
    return c;
}

fn classify_record(e: *Emitter, t: *Type, off: u64, named: bool, c: *Classes) void {
    const size = e.size_of(t);
    if (size > 64) return; // 超过八个八字节
    put(c, off, .none);
    var fs: List(Field) = .{};
    _ = fields(e, t, &fs);
    for f in fs.items {
        const at = off + f.off;
        // 超过 16 字节的只有只装着一个 256 位向量的能放寄存器；没对齐的字段（@layout(.packed)）整个放内存
        if ((size > 16 and (size != field_size(e, f) or size > avx_bytes(e))) or at % field_align(e, f) != 0) {
            c.lo = .memory;
            post_merge(size, c);
            fs.deinit(e.a);
            return;
        }
        const fc = if (f.ty) |ft| classify(e, ft, at, named) else leaf_int(at);
        c.lo = merge(c.lo, fc.lo);
        c.hi = merge(c.hi, fc.hi);
        if (c.lo == .memory or c.hi == .memory) break;
    }
    post_merge(size, c);
    fs.deinit(e.a);
}

fn leaf_int(off: u64) Classes {
    var c = Classes{};
    put(&c, off, .integer);
    return c;
}

// ---------------------------------------------------------------- coerce 成什么类型（clang 的 GetINTEGERTypeAtOffset / GetSSETypeAtOffset）

// 八字节 at（在 LLVM 类型 ir 的 ir_off 处，源类型 src 的 at 字节起）按整数寄存器传：指针、i64 照原样；
// 后面只有补齐的 i8 / i16 / i32 照原样；别的是装得下剩下的字节的 iN
fn int_type_at(e: *Emitter, ir: *llvm.Type, ir_off: u64, src: *Type, at: u64) *llvm.Type {
    const api = e.api;
    const kind = api.get_type_kind(ir);
    if (ir_off == 0) {
        if (kind == .pointer or (kind == .integer and api.get_int_type_width(ir) == 64)) return ir;
        if (kind == .integer) {
            const w = api.get_int_type_width(ir);
            if ((w == 8 or w == 16 or w == 32) and !has_data(e, src, 0, at + w / 8, at + 8)) return ir;
        }
    }
    if (kind == .struct_ and ir_off < e.alloc_size(ir)) {
        const i = api.element_at_offset(e.dl, ir, ir_off);
        return int_type_at(e, api.struct_get_type_at_index(ir, i), ir_off - api.offset_of_element(e.dl, ir, i), src, at);
    }
    if (kind == .array) {
        const el = api.get_element_type(ir).!;
        const es = e.alloc_size(el);
        return int_type_at(e, el, ir_off - ir_off / es * es, src, at);
    }
    return e.int_t((#min(e.size_of(src) - at, 8) * 8) as u32);
}

fn is_fp(k: llvm.TypeKind) bool {
    return k == .half or k == .b_float or k == .float or k == .double or k == .x86_fp80 or k == .fp128;
}

fn is_fp16(e: *Emitter, t: *llvm.Type) bool {
    const k = e.api.get_type_kind(t);
    return k == .half or k == .b_float;
}

// ir 的 ir_off 处的浮点（结构体、数组往里找；同 clang 的 getFPTypeAtOffset）
fn fp_at(e: *Emitter, ir: *llvm.Type, ir_off: u64) ?*llvm.Type {
    const api = e.api;
    const kind = api.get_type_kind(ir);
    if (ir_off == 0 and is_fp(kind)) return ir;
    if (kind == .struct_) {
        if (api.count_struct_element_types(ir) == 0 or ir_off >= e.alloc_size(ir)) return null;
        const i = api.element_at_offset(e.dl, ir, ir_off);
        return fp_at(e, api.struct_get_type_at_index(ir, i), ir_off - api.offset_of_element(e.dl, ir, i));
    }
    if (kind == .array) {
        const el = api.get_element_type(ir).!;
        const es = e.alloc_size(el);
        return fp_at(e, el, ir_off - ir_off / es * es);
    }
    return null;
}

// 八字节按 SSE 寄存器传（同 clang 的 GetSSETypeAtOffset）：一个浮点照原样，两个 float 是 <2 x float>，
// 两个 / 四个 half（bfloat）是 <2 x half> / <4 x half>，half 和 float 混着的是 <4 x half>，别的是 double
fn sse_type_at(e: *Emitter, ir: *llvm.Type, ir_off: u64, src: *Type, at: u64) *llvm.Type {
    const api = e.api;
    const dbl = api.double_type_in_context(e.ctx);
    const t0 = fp_at(e, ir, ir_off);
    if (t0 == null) return dbl;
    if (t0 == dbl) return dbl;
    const rest = e.size_of(src) - at;
    const t0_size = e.alloc_size(t0);
    var t1: ?*llvm.Type = if (rest > t0_size) fp_at(e, ir, ir_off + t0_size) else null;
    if (t1 == null) {
        if (is_fp16(e, t0) and rest > 4) t1 = fp_at(e, ir, ir_off + 4); // half 后面跟着对齐到 4 的 float
        if (t1 == null) return t0;
    }
    const f1 = t1.!;
    if (api.get_type_kind(t0) == .float and api.get_type_kind(f1) == .float) return api.vector_type(t0, 2);
    if (is_fp16(e, t0) and is_fp16(e, f1)) {
        const t2 = if (rest > 4) fp_at(e, ir, ir_off + 4) else null;
        return api.vector_type(t0, if (t2 == null) 2 else 4);
    }
    if (is_fp16(e, t0) or is_fp16(e, f1)) return api.vector_type(api.half_type_in_context(e.ctx), 4);
    return dbl;
}

// （SSE, SSEUP）：向量本身（只包着一个向量的结构体剥掉），别的是 <N x double>
fn byte_vector(e: *Emitter, t: *Type) *llvm.Type {
    var ir = e.mem_type(t);
    while (e.api.get_type_kind(ir) == .struct_ and e.api.count_struct_element_types(ir) == 1) ir = e.api.struct_get_type_at_index(ir, 0);
    if (e.api.get_type_kind(ir) == .vector or e.api.get_type_kind(ir) == .fp128) return ir; // __float128 照原样
    return e.api.vector_type(e.api.double_type_in_context(e.ctx), (e.size_of(t) / 8) as u32);
}

// 两半拼成 { lo, hi }：hi 要从第 8 个字节开始，lo 不满 8 字节的放大（float → double、整数 → i64）
fn pair_type(e: *Emitter, lo0: *llvm.Type, hi: *llvm.Type) *llvm.Type {
    var lo = lo0;
    const hi_align = e.api.abi_alignment_of_type(e.dl, hi);
    const start = e.alloc_size(lo).next_multiple_of(hi_align as u64);
    if (start != 8) lo = if (is_fp(e.api.get_type_kind(lo))) e.api.double_type_in_context(e.ctx) else e.int_t(64);
    return e.pair2(lo, hi);
}

// C 里会提升的小整数（bool、8 / 16 位、错误编号、E!void、packed struct(u16)）：SysV 上标 signext / zeroext；给的是有没有符号
fn promotable(t: *Type) ?bool {
    switch (t.data) {
        .bool_, .error_set => return false,
        .error_union => |u| return if (u.payload.data == .void_) false else null,
        .struct_ => |s| return if (s.backing) |bt| promotable(bt) else null,
        .int, .enum_ => {
            const it = types.int_repr(t).!.data.int;
            if (it.bits < 32) return it.is_signed;
            return null;
        },
        else => return null,
    }
}

fn extend_arg(t: *Type, ct: *llvm.Type) ?Arg {
    const sg = promotable(t);
    if (sg == null) return null;
    return .{ .kind = .extend, .coerce = ct, .sext = sg, .zext = !sg };
}

fn aggregate(t: *Type) bool {
    return is_record(t) or t.data == .array;
}

// 寄存器不够或者分到 memory 的参数：标量照常直接传（压栈），聚合按值压栈（8 字节对齐以上）；整数寄存器用完时 8 字节以内的按 iN
fn indirect_arg(e: *Emitter, t: *Type, free_int: u32) Arg {
    const illegal_vector = t.data == .vector and e.size_of(t) > avx_bytes(e);
    if (!aggregate(t) and !illegal_vector) return extend_arg(t, e.value_type(t)) orelse .{ .kind = .direct, .coerce = e.value_type(t) };
    const al = #max(e.align_of(t), 8);
    if (free_int == 0 and al == 8 and e.size_of(t) <= 8) return .{ .kind = .direct, .coerce = e.int_t((e.size_of(t) * 8) as u32) };
    return .{ .kind = .indirect, .byval = true, .align = al };
}

const Needed = struct { int: u32 = 0, sse: u32 = 0 };

fn sysv_arg(e: *Emitter, t: *Type, free_int: u32, named: bool, need: *Needed) Arg {
    need.* = .{};
    const c = classify(e, t, 0, named);
    const ir = e.mem_type(t);
    var lo: ?*llvm.Type = null;
    switch (c.lo) {
        .none => {
            if (c.hi == .none) return .{ .kind = .ignore };
        },
        .memory, .x87, .x87up => return indirect_arg(e, t, free_int), // long double 的参数放栈上
        .integer => {
            need.int += 1;
            if (t.data == .int and t.data.int.bits == 128) { // __int128 按 i128 整个传（clang 17 起）
                need.int += 1;
                return .{ .kind = .direct, .coerce = e.int_t(128) };
            }
            lo = int_type_at(e, ir, 0, t, 0);
            if (c.hi == .none and e.api.get_type_kind(lo.!) == .integer) {
                if (extend_arg(t, e.value_type(t))) |x| return x;
            }
        },
        .sse => {
            need.sse += 1;
            lo = sse_type_at(e, ir, 0, t, 0);
        },
        .sseup => {},
    }
    var hi: ?*llvm.Type = null;
    switch (c.hi) {
        .integer => {
            need.int += 1;
            hi = int_type_at(e, ir, 8, t, 8);
        },
        .sse => {
            need.sse += 1;
            hi = sse_type_at(e, ir, 8, t, 8);
        },
        .sseup => lo = byte_vector(e, t),
        else => {},
    }
    if (lo == null) {
        e.todo("C 的参数只有第二个八字节");
        return .{ .kind = .direct, .coerce = hi };
    }
    if (hi) |h| {
        const ct = pair_type(e, lo.!, h);
        return .{ .kind = .direct, .coerce = ct, .flatten = true };
    }
    return direct_value(e, t, lo.!);
}

// 直接传：coerce 就是值本身的类型时照值的类型（bool 是 i1）
fn direct_value(e: *Emitter, t: *Type, ct: *llvm.Type) Arg {
    if (e.cat(t) == .scalar and ct == e.mem_type(t)) return .{ .kind = .direct, .coerce = e.value_type(t) };
    return .{ .kind = .direct, .coerce = ct };
}

fn sysv_ret(e: *Emitter, t: *Type) Arg {
    const c = classify(e, t, 0, true);
    const ir = e.mem_type(t);
    var lo: ?*llvm.Type = null;
    switch (c.lo) {
        .none => {
            if (c.hi == .none) return .{ .kind = .ignore };
        },
        .memory => {
            if (!aggregate(t)) return extend_arg(t, e.value_type(t)) orelse .{ .kind = .direct, .coerce = e.value_type(t) };
            return .{ .kind = .indirect, .align = e.align_of(t) };
        },
        .x87 => lo = e.api.x86_fp80_type_in_context(e.ctx), // 返回在 x87 的 st0 里
        .x87up => {},
        .integer => {
            if (t.data == .int and t.data.int.bits == 128) return .{ .kind = .direct, .coerce = e.int_t(128) };
            lo = int_type_at(e, ir, 0, t, 0);
            if (c.hi == .none and e.api.get_type_kind(lo.!) == .integer) {
                if (extend_arg(t, e.value_type(t))) |x| return x;
            }
        },
        .sse => lo = sse_type_at(e, ir, 0, t, 0),
        .sseup => {},
    }
    var hi: ?*llvm.Type = null;
    switch (c.hi) {
        .integer => hi = int_type_at(e, ir, 8, t, 8),
        .sse => hi = sse_type_at(e, ir, 8, t, 8),
        .sseup => lo = byte_vector(e, t),
        else => {},
    }
    if (lo == null) {
        e.todo("C 的返回值只有第二个八字节");
        return .{ .kind = .direct, .coerce = hi };
    }
    if (hi) |h| return .{ .kind = .direct, .coerce = pair_type(e, lo.!, h) };
    return direct_value(e, t, lo.!);
}

// ---------------------------------------------------------------- Win64（clang 的 WinX86_64ABIInfo::classify）

// 1、2、4、8 字节的聚合当同样大的整数传，别的传调用方拷贝的地址（不是 byval）、返回走 sret；bool 标 zeroext、别的整数不扩；
// i128 的参数传地址、返回值是 <2 x i64>（同 mingw 的 gcc）；向量照原样（后端按 Win64 的约定传地址）
fn win64(e: *Emitter, t: *Type, is_ret: bool) Arg {
    switch (t.data) {
        .void_, .noreturn => return .{ .kind = .ignore },
        .bool_ => return .{ .kind = .extend, .coerce = e.int_t(1), .zext = true },
        else => {},
    }
    if (aggregate(t)) {
        const size = e.size_of(t);
        if (platform.win64_direct_record(size)) return .{ .kind = .direct, .coerce = e.int_t((size * 8) as u32) };
        return .{ .kind = .indirect, .align = e.align_of(t) };
    }
    // long double（mingw 的 80 位）、__float128：参数传地址，返回走 sret（同 mingw 的 gcc，clang 照它）
    if (t.data == .float and (t.data.float == .f80 or t.data.float == .f128)) return .{ .kind = .indirect, .align = 16 };
    if (types.int_repr(t)) |it| {
        if (it.data.int.bits == 128) {
            if (!is_ret) return .{ .kind = .indirect, .align = 16 };
            return .{ .kind = .direct, .coerce = e.api.vector_type(e.int_t(64), 2) };
        }
    }
    if (t.data == .struct_ and t.data.struct_.backing != null and t.data.struct_.backing.!.data.int.bits == 128) {
        return if (is_ret) .{ .kind = .direct, .coerce = e.api.vector_type(e.int_t(64), 2) } else .{ .kind = .indirect, .align = 16 };
    }
    return .{ .kind = .direct, .coerce = e.value_type(t) };
}

// ---------------------------------------------------------------- AAPCS64（Linux 的 arm64；同 clang 的 AArch64ABIInfo 里 AAPCS 的那种）
// 标量直接传（小整数不扩展；Darwin 的 arm64 由调用方扩展到 32 位，同 clang 的 DarwinPCS，darwin 是 true）；同类的浮点 / 短向量组成的聚合（HFA / HVA，1～4 个）按 [N x 它] 传、返回照原样；
// 16 字节以内的别的聚合按 8 字节（对齐 16 的按 16 字节）的整数块传，返回按大小的整数；更大的调用方拷一份传地址、返回经 sret
fn aapcs(e: *Emitter, t: *Type, is_ret: bool, darwin: bool) Arg {
    switch (t.data) {
        .void_, .noreturn => return .{ .kind = .ignore },
        else => {},
    }
    const size = e.size_of(t);
    if (t.data == .vector) {
        const v = t.data.vector;
        const bits = size * 8;
        if (is_ret) return if (bits > 128) .{ .kind = .indirect, .align = e.align_of(t) } else .{ .kind = .direct, .coerce = e.value_type(t) };
        const legal = (v.len & (v.len - 1)) == 0 and (bits == 64 or (bits == 128 and v.len != 1));
        if (legal) return .{ .kind = .direct, .coerce = e.value_type(t) };
        if (bits <= 32) return .{ .kind = .direct, .coerce = e.int_t(32) };
        if (bits == 64) return .{ .kind = .direct, .coerce = e.api.vector_type(e.int_t(32), 2) };
        if (bits == 128) return .{ .kind = .direct, .coerce = e.api.vector_type(e.int_t(32), 4) };
        return .{ .kind = .indirect, .align = e.align_of(t) };
    }
    if (!aggregate(t)) {
        if (darwin) {
            if (extend_arg(t, e.value_type(t))) |x| return x;
        }
        return .{ .kind = .direct, .coerce = e.value_type(t) };
    }
    if (size == 0) return .{ .kind = .ignore };
    var base: ?*Type = null;
    var members: u32 = 0;
    if (hfa(e, t, &base, &members) and members >= 1 and members <= 4) {
        const bt = e.value_type(base.!);
        if (is_ret) { // 返回照原样（clang 给结构体本身的 IR 类型；这里写成元素一样的字面结构体）
            const st = e.mem_type(t);
            var parts: List(?*llvm.Type) = .{};
            const count = e.api.count_struct_element_types(st);
            for k in [0..count) { parts.push(e.a, e.api.struct_get_type_at_index(st, k as u32)).!; }
            const exit_value: Arg = .{ .kind = .direct, .coerce = e.api.struct_type_in_context(e.ctx, parts.items.ptr, count, 0) };
            parts.deinit(e.a);
            return exit_value;
        }
        if (darwin) return .{ .kind = .direct, .coerce = e.api.array_type2(bt, members) }; // Darwin 不定栈上的对齐（同 clang 的 DarwinPCS）
        return .{ .kind = .direct, .coerce = e.api.array_type2(bt, members), .stack_align = if (e.align_of(t) >= 16) 16 else 8 };
    }
    if (size <= 16) {
        if (is_ret) {
            if (size <= 8) return .{ .kind = .direct, .coerce = e.int_t((size * 8) as u32) };
            const rounded = (size + 7) / 8 * 8;
            if (e.align_of(t) < 16 and rounded == 16) return .{ .kind = .direct, .coerce = e.api.array_type2(e.int_t(64), 2) };
            return .{ .kind = .direct, .coerce = e.int_t((rounded * 8) as u32) };
        }
        const al: u64 = if (e.align_of(t) < 16) 8 else 16;
        const rsize = size.next_multiple_of(al);
        var bt = e.int_t((al * 8) as u32);
        if ((rsize == 8 or rsize == 16) and al == 8 and only_pointers(e, t)) bt = e.ptr_t(); // 全是指针的：按指针传（别的分析看得清）
        return .{ .kind = .direct, .coerce = if (rsize == al) bt else e.api.array_type2(bt, rsize / al) };
    }
    return .{ .kind = .indirect, .align = e.align_of(t) }; // 参数：调用方拷一份传地址（不按值压栈）；返回：sret
}

// ---------------------------------------------------------------- 32 位 ARM 的 AAPCS-VFP（Linux 的 armhf；同 clang 的 ARMABIInfo）
// 32 位以下的整数扩展；同类浮点 / 8、16 字节向量的聚合（1～4 个，HFA）照结构体本身的类型传、返回（后端放进连续的 VFP 寄存器）；
// 变参的函数不用 VFP（vfp = false：HFA 也按普通的聚合）。别的聚合：参数超过 64 字节的按值压栈（byval，对齐夹在 4～8），
// 不然转成 [N x i32]（按 8 对齐的转成 [N x i64]）；返回 4 字节以内的按 i8 / i16 / i32，别的经 sret
fn aapcs32(e: *Emitter, t: *Type, is_ret: bool, vfp: bool) Arg {
    switch (t.data) {
        .void_, .noreturn => return .{ .kind = .ignore },
        else => {},
    }
    const size = e.size_of(t);
    if (t.data == .vector) {
        if (is_ret) return if (size > 16) .{ .kind = .indirect, .align = e.align_of(t) } else .{ .kind = .direct, .coerce = e.value_type(t) };
        // 参数：分量个数是 2 的幂、大于 32 位的照原样传；别的同 clang 的 coerceIllegalVector
        const n = t.data.vector.len;
        if ((n & (n - 1)) == 0 and size > 4) return .{ .kind = .direct, .coerce = e.value_type(t) };
        if (size <= 4) return .{ .kind = .direct, .coerce = e.int_t(32) };
        if (size == 8 or size == 16) return .{ .kind = .direct, .coerce = e.api.vector_type(e.int_t(32), (size / 4) as u32) };
        return .{ .kind = .indirect, .align = e.align_of(t) };
    }
    if (!aggregate(t)) return extend_arg(t, e.value_type(t)) orelse .{ .kind = .direct, .coerce = e.value_type(t) };
    if (size == 0) return .{ .kind = .ignore };
    var base: ?*Type = null;
    var members: u32 = 0;
    if (vfp and hfa(e, t, &base, &members) and members >= 1 and members <= 4) {
        const st = e.mem_type(t); // clang 给结构体本身的 IR 类型：这里写成元素一样的字面结构体
        var parts: List(?*llvm.Type) = .{};
        const count = e.api.count_struct_element_types(st);
        for k in [0..count) { parts.push(e.a, e.api.struct_get_type_at_index(st, k as u32)).!; }
        const lit = e.api.struct_type_in_context(e.ctx, parts.items.ptr, count, 0);
        // 对齐比元素大（写了 @align）且到 8 的：栈上按 8 放（alignstack）
        const over = e.align_of(t) > e.align_of(base.!) and e.align_of(t) >= 8;
        const exit_value: Arg = .{ .kind = .direct, .coerce = lit, .stack_align = if (over and !is_ret) 8 else 0 };
        parts.deinit(e.a);
        return exit_value;
    }
    const al = e.align_of(t);
    if (is_ret) {
        if (size <= 1) return .{ .kind = .direct, .coerce = e.int_t(8) };
        if (size <= 2) return .{ .kind = .direct, .coerce = e.int_t(16) };
        if (size <= 4) return .{ .kind = .direct, .coerce = e.int_t(32) };
        return .{ .kind = .indirect, .align = al };
    }
    if (size > 64) return .{ .kind = .indirect, .byval = true, .align = #min(#max(al, 4), 8) };
    if (al <= 4) return .{ .kind = .direct, .coerce = e.api.array_type2(e.int_t(32), (size + 3) / 4) };
    return .{ .kind = .direct, .coerce = e.api.array_type2(e.int_t(64), (size + 7) / 8) };
}

// 同类的浮点（f16 / bf16 / f32 / f64 / f128）或者 8 / 16 字节的向量组成的聚合：base 是那一种，members 数个数
fn hfa(e: *Emitter, t: *Type, base: *?*Type, members: *u32) bool {
    switch (t.data) {
        .float => |k| {
            if (k == .f80) return false; // arm64 上没有
            if (base.*) |b| {
                if (b.data != .float or b.data.float != k) return false;
            } else {
                base.* = t;
            }
            members.* += 1;
            return true;
        },
        .vector => |v| {
            const size = e.size_of(t);
            if (v.rows > 0 or v.elem.data == .bool_ or (size != 8 and size != 16)) return false;
            if (base.*) |b| {
                if (b.data != .vector or e.size_of(b) != size) return false;
            } else {
                base.* = t;
            }
            members.* += 1;
            return true;
        },
        .array => |a| {
            for _ in [0..a.len) {
                if (!hfa(e, a.elem, base, members)) return false;
            }
            return a.len != 0;
        },
        .struct_ => |s| {
            if (s.backing != null) return false;
            var any = false;
            for f in s.fields.items {
                if (f.ty.data == .void_) continue;
                if (!hfa(e, f.ty, base, members)) return false;
                any = true;
            }
            return any;
        },
        else => return false,
    }
}

// 聚合里全是 64 位的指针（数组里的也算）
fn only_pointers(e: *Emitter, t: *Type) bool {
    switch (t.data) {
        .pointer => return true,
        .optional => |o| return o.data == .pointer,
        .interface_, .closure => return true, // 两个指针
        .array => |a| return a.len != 0 and only_pointers(e, a.elem),
        .struct_ => |s| {
            if (s.backing != null) return false;
            var any = false;
            for f in s.fields.items {
                if (f.ty.data == .void_) continue;
                if (!only_pointers(e, f.ty)) return false;
                any = true;
            }
            return any;
        },
        else => return false,
    }
}

// ---------------------------------------------------------------- RISC-V 的 LP64D（Linux 的 riscv64；同 clang 的 RISCVABIInfo，XLEN = FLEN = 64）
// 参数按 a0～a7、fa0～fa7 分（regs 记着还剩几个）：固定参数里 64 位以内的浮点有浮点寄存器就放；一两个浮点、一浮点一整数的结构体
// 两类寄存器都够时拆开放（字段照它们在结构体里的偏移，中间的填充不传）；别的 16 字节以内的按一两个 i64（对齐 16 的按 i128）走整数寄存器，
// 更大的调用方拷一份传地址、返回经 sret。64 位以内的整数一律扩展到 64 位，32 位的不论有无符号都是符号扩展（RV64 的规矩）。
// 变参：浮点也走整数寄存器，对齐 16 的占一对（从偶数号起，可能空一个）
const Regs = struct { gpr: u32, fpr: u32 };

fn lp64d(e: *Emitter, t: *Type, fixed: bool, regs: *Regs) Arg {
    switch (t.data) {
        .void_, .noreturn => return .{ .kind = .ignore },
        else => {},
    }
    const bits = e.size_of(t) * 8;
    if (fixed and t.data == .float and bits <= 64 and regs.fpr > 0) {
        regs.fpr -= 1;
        return .{ .kind = .direct, .coerce = e.value_type(t) };
    }
    if (fixed and t.data == .struct_) {
        var fp = FpPair{};
        if (fp_pair(e, t, 0, &fp) and fp.n > 0 and !(fp.n == 1 and !fp.float[0])) {
            var need_gpr: u32 = 0;
            var need_fpr: u32 = 0;
            for k in [0..fp.n) {
                if (fp.float[k]) need_fpr += 1 else need_gpr += 1;
            }
            if (need_gpr <= regs.gpr and need_fpr <= regs.fpr) {
                regs.gpr -= need_gpr;
                regs.fpr -= need_fpr;
                return fp_pair_arg(e, &fp);
            }
        }
    }
    const al_bits = e.align_of(t) * 8;
    var need: u32 = 1;
    if (!fixed and al_bits == 128) {
        need = 2 + regs.gpr % 2;
    } else if (bits > 64 and bits <= 128) {
        need = 2;
    }
    regs.gpr -= #min(need, regs.gpr);
    if (!aggregate(t) and t.data != .vector) {
        if (rv_extend(t, e.value_type(t))) |x| return x;
        return .{ .kind = .direct, .coerce = e.value_type(t) };
    }
    if (e.size_of(t) == 0) return .{ .kind = .ignore };
    // 64 位以内的：RISC-V 按正好的大小（clang 的 RISCVABIInfo “Use the smallest integer type”），LoongArch 按 GRLen（i64）；寄存器里一样，IR 的签名要对得上
    if (bits <= 64) return .{ .kind = .direct, .coerce = e.int_t(if (e.opts.platform.arch == .riscv64) bits as u32 else 64) };
    if (bits <= 128) return .{ .kind = .direct, .coerce = if (al_bits == 128) e.int_t(128) else e.api.array_type2(e.int_t(64), 2) };
    return .{ .kind = .indirect, .align = e.align_of(t) }; // 参数：调用方拷一份传地址（不按值压栈）；返回：sret
}

// 64 位以内的整数（bool、错误集、枚举照它们的整数）：有符号的、32 位的符号扩展，别的零扩展
fn rv_extend(t: *Type, ct: *llvm.Type) ?Arg {
    switch (t.data) {
        .bool_, .error_set => return .{ .kind = .extend, .coerce = ct, .zext = true },
        .error_union => |u| return if (u.payload.data == .void_) .{ .kind = .extend, .coerce = ct, .zext = true } else null, // E!void 就是错误编号
        .struct_ => |st| return if (st.backing) |bt| rv_extend(bt, ct) else null,
        .int, .enum_ => {
            const it = types.int_repr(t).!.data.int;
            if (it.bits >= 64) return null;
            const sg = it.is_signed or it.bits == 32;
            return .{ .kind = .extend, .coerce = ct, .sext = sg, .zext = !sg };
        },
        else => return null,
    }
}

// ---------------------------------------------------------------- PPC64 的 ELFv2（Linux 的 ppc64le；同 clang 的 PPC64_SVR4_ABIInfo 的 ELFv2）
// 比 64 位小的整数（i32 / u32 也算）按符号扩展到 64 位；同类的浮点（f32 / f64 / f128）或者 16 字节的向量组成的聚合（占不超过 8 个寄存器）
// 按 [N x 它] 传、返回；别的聚合：参数 64 字节以内按整数块（8 字节以内是 iN，再大是 [n x i64]，16 字节对齐的是 [n x i128]），再大的按值压栈（byval）；
// 返回 16 字节以内的是 iN / {i64, i64}，再大的经 sret。向量：比 16 字节小的按整数，大的传地址。寄存器的分配 LLVM 的后端按这些类型自己做
fn elfv2(e: *Emitter, t: *Type, is_ret: bool) Arg {
    switch (t.data) {
        .void_, .noreturn => return .{ .kind = .ignore },
        else => {},
    }
    const size = e.size_of(t);
    if (t.data == .vector) {
        const bits = size * 8;
        if (bits > 128) return .{ .kind = .indirect, .align = e.align_of(t) };
        if (bits < 128) return .{ .kind = .direct, .coerce = e.int_t(bits as u32) };
        return .{ .kind = .direct, .coerce = e.value_type(t) };
    }
    if (!aggregate(t)) return widen64(t, e.value_type(t)) orelse .{ .kind = .direct, .coerce = e.value_type(t) };
    if (size == 0) return .{ .kind = .ignore };
    // 参数：只有一个浮点或者 16 字节向量的结构体（一层层包着的、长 1 的数组也算）按那个元素传（同 clang 的 computeInfo：“must be passed in a register”）
    if (!is_ret) {
        if (single_elem(e, t)) |x| {
            const ok = (x.data == .float and x.data.float != .f80) or (x.data == .vector and x.data.vector.rows == 0 and x.data.vector.elem.data != .bool_ and e.size_of(x) == 16);
            if (ok) return .{ .kind = .direct, .coerce = e.value_type(x), .inreg = true }; // clang 的 getDirectInReg
        }
    }
    var base: ?*Type = null;
    var members: u32 = 0;
    if (ppc_ha(e, t, &base, &members) and members >= 1 and members <= 8) return .{ .kind = .direct, .coerce = e.api.array_type2(e.value_type(base.!), members) };
    if (is_ret) {
        if (size > 16) return .{ .kind = .indirect, .align = e.align_of(t) };
        if (size <= 8) return .{ .kind = .direct, .coerce = e.int_t((size * 8) as u32) };
        var two = [_]?*llvm.Type{ e.int_t(64), e.int_t(64) };
        return .{ .kind = .direct, .coerce = e.api.struct_type_in_context(e.ctx, &two, 2, 0) };
    }
    const abi_align: u64 = if (e.align_of(t) >= 16) 16 else 8;
    if (size <= 64) {
        if (size <= 8) return .{ .kind = .direct, .coerce = e.int_t((size * 8) as u32) };
        const regs = (size + abi_align - 1) / abi_align;
        return .{ .kind = .direct, .coerce = e.api.array_type2(e.int_t((abi_align * 8) as u32), regs) };
    }
    return .{ .kind = .indirect, .byval = true, .align = abi_align as u32 };
}

// 比 64 位小的整数扩展到 64 位（PPC64、SystemZ 的 isPromotableTypeForABI：i32 / u32 也扩展，按自己的符号）；bool、错误编号零扩展
fn widen64(t: *Type, ct: *llvm.Type) ?Arg {
    switch (t.data) {
        .bool_, .error_set => return .{ .kind = .extend, .coerce = ct, .zext = true },
        .error_union => |u| return if (u.payload.data == .void_) .{ .kind = .extend, .coerce = ct, .zext = true } else null, // E!void 就是错误编号
        .struct_ => |st| return if (st.backing) |bt| widen64(bt, ct) else null,
        .int, .enum_ => {
            const it = types.int_repr(t).!.data.int;
            if (it.bits >= 64) return null;
            return .{ .kind = .extend, .coerce = ct, .sext = it.is_signed, .zext = !it.is_signed };
        },
        else => return null,
    }
}

// 只有一个元素的结构体（同 clang 的 isSingleElementStruct）：去掉 void 字段只剩一个、长 1 的数组一层层剥开，大小和整个一样（没有尾部填充）
fn single_elem(e: *Emitter, t: *Type) ?*Type {
    var cur = t;
    while (true) {
        switch (cur.data) {
            .struct_ => |s| {
                if (s.backing != null) return null;
                var found: ?*Type = null;
                for f in s.fields.items {
                    if (f.ty.data == .void_) continue;
                    if (found != null) return null;
                    found = f.ty;
                }
                const found_cur = found;
                if (found_cur == null) return null;
                cur = found_cur;
            },
            .array => |a| {
                if (a.len != 1) return null;
                cur = a.elem;
            },
            else => break,
        }
    }
    return if (cur != t and e.size_of(cur) == e.size_of(t)) cur else null;
}

// ELFv2 的同类聚合：f32 / f64 / f128 或者 16 字节的向量（f16、bf16、f80 不算）
fn ppc_ha(e: *Emitter, t: *Type, base: *?*Type, members: *u32) bool {
    switch (t.data) {
        .float => |k| {
            if (k != .f32 and k != .f64 and k != .f128) return false;
            if (base.*) |b| {
                if (b.data != .float or b.data.float != k) return false;
            } else {
                base.* = t;
            }
            members.* += 1;
            return true;
        },
        .vector => |v| {
            if (v.rows > 0 or v.elem.data == .bool_ or e.size_of(t) != 16) return false;
            if (base.*) |b| {
                if (b.data != .vector) return false;
            } else {
                base.* = t;
            }
            members.* += 1;
            return true;
        },
        .array => |a| {
            for _ in [0..a.len) {
                if (!ppc_ha(e, a.elem, base, members)) return false;
            }
            return a.len != 0;
        },
        .struct_ => |s| {
            if (s.backing != null) return false;
            var any = false;
            for f in s.fields.items {
                if (f.ty.data == .void_) continue;
                if (!ppc_ha(e, f.ty, base, members)) return false;
                any = true;
            }
            return any;
        },
        else => return false,
    }
}

// ---------------------------------------------------------------- s390x 的 ELF ABI（Linux 的 z/Architecture；同 clang 的 SystemZABIInfo，带向量扩展：基线 z13）
// 比 64 位小的整数扩展到 64 位；16 字节以内的向量（或者只包着一个这样的向量、大小一样的结构体）按向量传、返回；
// 参数：1、2、4、8 字节的结构体按整数（只包着一个浮点的按那个浮点：f16 / f32 / f64，8 字节对齐的 f32 按 f64），别的大小、别的聚合
// 调用方拷一份传地址（不按值压栈：i128、f128 也是）；返回：聚合、超过 8 字节的都经 sret
fn zarch(e: *Emitter, t: *Type, is_ret: bool) Arg {
    switch (t.data) {
        .void_, .noreturn => return .{ .kind = .ignore },
        else => {},
    }
    const size = e.size_of(t);
    const al = e.align_of(t);
    if (is_ret) {
        if (t.data == .vector and size <= 16) return .{ .kind = .direct, .coerce = e.value_type(t) };
        if (aggregate(t) or t.data == .vector or size > 8) return .{ .kind = .indirect, .align = al };
        return widen64(t, e.value_type(t)) orelse .{ .kind = .direct, .coerce = e.value_type(t) };
    }
    if (widen64(t, e.value_type(t))) |x| return x;
    const one = z_single(t);
    if (one.data == .vector and e.size_of(one) <= 16 and e.size_of(one) == size) return .{ .kind = .direct, .coerce = e.value_type(one) };
    if (size != 1 and size != 2 and size != 4 and size != 8) return .{ .kind = .indirect, .align = al };
    if (is_record(t)) {
        if (one.data == .float) {
            const k = one.data.float;
            if (k == .f16 and size == 2) return .{ .kind = .direct, .coerce = e.value_type(one) };
            if ((k == .f16 or k == .f32) and size == 4) return .{ .kind = .direct, .coerce = e.api.float_type_in_context(e.ctx) };
            if (k == .f16 or k == .f32 or k == .f64) return .{ .kind = .direct, .coerce = e.api.double_type_in_context(e.ctx) };
        }
        return .{ .kind = .direct, .coerce = e.int_t((size * 8) as u32) }; // 不扩展
    }
    if (aggregate(t) or t.data == .vector) return .{ .kind = .indirect, .align = al };
    return .{ .kind = .direct, .coerce = e.value_type(t) };
}

// 只包着一个字段的结构体剥到底（同 clang 的 SystemZABIInfo::getSingleElementType：数组不剥、允许尾部填充）；不是的返回它自己
fn z_single(t: *Type) *Type {
    var cur = t;
    while (cur.data == .struct_ and cur.data.struct_.backing == null) {
        var found: ?*Type = null;
        for f in cur.data.struct_.fields.items {
            if (f.ty.data == .void_) continue;
            if (found != null) return cur;
            found = f.ty;
        }
        const found_cur2 = found;
        if (found_cur2 == null) return cur;
        cur = found_cur2;
    }
    return cur;
}

// ---------------------------------------------------------------- i386（Linux 的 SysV，同 clang 的 X86_32ABIInfo；32 位的 Windows 不做）
// 参数都在栈上：比 32 位窄的整数扩展；字段都是 32 / 64 位的标量、没有填充、16 字节以内的结构体按字段拆开传，别的聚合按值压栈（按 4 对齐）；
// 128 位的整数按值传（i386 上 C 没有 __int128：照 LLVM 调库函数的传法，栈上按 16 对齐；clang 的 _BitInt(128) 传地址，不照它），返回经 sret。返回：聚合都经 sret。
// 向量：64 位的整数向量按 i64（MMX），别的直接传
fn x86_32(e: *Emitter, t: *Type, is_ret: bool) Arg {
    switch (t.data) {
        .void_, .noreturn => return .{ .kind = .ignore },
        else => {},
    }
    const size = e.size_of(t);
    if (t.data == .vector) {
        if (is_ret) return .{ .kind = .direct, .coerce = e.value_type(t) };
        const el = t.data.vector.elem;
        if (size == 8 and el.data != .float and t.data.vector.len > 1) return .{ .kind = .direct, .coerce = e.int_t(64) }; // MMX 的类型
        return .{ .kind = .direct, .coerce = e.value_type(t) };
    }
    if (aggregate(t)) {
        if (size == 0) return .{ .kind = .ignore };
        if (is_ret) return .{ .kind = .indirect, .align = e.align_of(t) };
        if (size <= 16) {
            if (x86_fields(e, t)) |st| return .{ .kind = .direct, .coerce = st, .flatten = true };
        }
        return .{ .kind = .indirect, .byval = true, .align = 4 };
    }
    if (types.int_repr(t)) |it| {
        if (it.data.int.bits > 64) return if (is_ret) .{ .kind = .indirect, .align = e.align_of(t) } else .{ .kind = .direct, .coerce = e.value_type(t) };
    }
    return extend_arg(t, e.value_type(t)) orelse .{ .kind = .direct, .coerce = e.value_type(t) };
}

// 能按字段拆开传的结构体（同 clang 的 canExpandIndirectArgument）：IR 里的每个元素都是 32 / 64 位的整数、浮点或者指针，加起来就是整个的大小（没有填充）；
// 返回拆成的字面结构体
fn x86_fields(e: *Emitter, t: *Type) ?*llvm.Type {
    if (!is_record(t)) return null;
    const api = e.api;
    const st = e.mem_type(t);
    if (api.get_type_kind(st) != .struct_) return null;
    const n = api.count_struct_element_types(st);
    var sum: u64 = 0;
    for k in [0..n) {
        const et = api.struct_get_type_at_index(st, k as u32);
        const kind = api.get_type_kind(et);
        const bits = e.alloc_size(et) * 8;
        const basic = kind == .pointer or kind == .float or kind == .double or (kind == .integer and (api.get_int_type_width(et) == 32 or api.get_int_type_width(et) == 64));
        if (!basic or (bits != 32 and bits != 64)) return null;
        sum += bits / 8;
    }
    return if (n > 0 and sum == e.size_of(t)) st else null;
}

// ---------------------------------------------------------------- MIPS 的 N64（Linux 的 mips64el；同 clang 的 MipsABIInfo 的 N32 / N64）
// 整数都扩展到 64 位（32 位的不论有无符号都符号扩展；64 位的也按符号标）；聚合、向量从不传地址：拆成一串 i64（结构体里 8 字节对齐的 double 字段按 double，
// 最后不满 8 字节的按 iN），每个都标 inreg；参数区按 8 字节一格，按 16 对齐的参数前面要空出来的放一个空参数（pad）。
// 返回：16 字节以内的聚合放寄存器（一两个浮点字段、第一个在开头的按那几个浮点，别的按 i64 串），再大的经 sret；32 位的整数符号扩展
fn n64_arg(e: *Emitter, t: *Type, off: *u64) Arg {
    switch (t.data) {
        .void_, .noreturn => return .{ .kind = .ignore },
        else => {},
    }
    const size = e.size_of(t);
    const al: u64 = #min(#max(e.align_of(t) as u64, 8), 16);
    const orig = off.*;
    const cur = orig.next_multiple_of(al);
    off.* = cur + size.next_multiple_of(al);
    const pad: ?*llvm.Type = if (orig + 8 > cur) null else e.int_t(((cur - orig) * 8) as u32);
    if (aggregate(t) or t.data == .vector) {
        if (size == 0) return .{ .kind = .ignore };
        return .{ .kind = .direct, .coerce = n64_chunks(e, t, size), .flatten = true, .inreg = true, .pad };
    }
    if (n64_int(t)) |signed| {
        const sg = signed or size == 4;
        return .{ .kind = .extend, .coerce = e.value_type(t), .sext = sg, .zext = !sg, .pad };
    }
    return .{ .kind = .direct, .coerce = e.value_type(t), .pad };
}

fn n64_ret(e: *Emitter, t: *Type) Arg {
    switch (t.data) {
        .void_, .noreturn => return .{ .kind = .ignore },
        else => {},
    }
    const size = e.size_of(t);
    if (size == 0) return .{ .kind = .ignore };
    if (aggregate(t) or t.data == .vector) {
        if (size > 16) return .{ .kind = .indirect, .align = e.align_of(t) };
        return .{ .kind = .direct, .coerce = n64_ret_regs(e, t, size), .inreg = true };
    }
    if (n64_int(t)) |signed| {
        if (size < 4) return .{ .kind = .extend, .coerce = e.value_type(t), .sext = signed, .zext = !signed };
        if (size == 4) return .{ .kind = .extend, .coerce = e.value_type(t), .sext = true };
    }
    return .{ .kind = .direct, .coerce = e.value_type(t) };
}

// C 里是整数（枚举、bool、错误编号这些也算）：返回有没有符号；不是整数的是 null
fn n64_int(t: *Type) ?bool {
    switch (t.data) {
        .bool_, .error_set => return false,
        .error_union => |u| return if (u.payload.data == .void_) false else null,
        .struct_ => |st| return if (st.backing) |bt| n64_int(bt) else null,
        .int, .enum_ => return types.int_repr(t).!.data.int.is_signed,
        else => return null,
    }
}

// 聚合拆成的一串（同 clang 的 HandleAggregates）：结构体里 8 字节对齐的 double 字段按 double，其余按 i64、最后不满的按 iN
fn n64_chunks(e: *Emitter, t: *Type, size: u64) *llvm.Type {
    var parts: List(?*llvm.Type) = .{};
    var last: u64 = 0;
    if (t.data == .struct_ and t.data.struct_.backing == null) {
        const lt = e.struct_type(t);
        for f, i in t.data.struct_.fields.items, [0..) {
            if (f.ty.data != .float or f.ty.data.float != .f64) continue;
            const o = e.api.offset_of_element(e.dl, lt, e.field_slot(t, i));
            if (o % 8 != 0) continue;
            for _ in [0 .. (o - last) / 8) { parts.push(e.a, e.int_t(64)).!; }
            parts.push(e.a, e.api.double_type_in_context(e.ctx)).!;
            last = o + 8;
        }
    }
    n64_ints(e, size - last, &parts);
    const exit_value: *llvm.Type = e.api.struct_type_in_context(e.ctx, parts.items.ptr, parts.items.len as u32, 0);
    parts.deinit(e.a);
    return exit_value;
}

// 16 字节以内的聚合返回时的样子（同 clang 的 returnAggregateInRegs）：一两个字段都是浮点、第一个在开头的按那几个浮点，别的按 i64 串
fn n64_ret_regs(e: *Emitter, t: *Type, size: u64) *llvm.Type {
    if (t.data == .struct_ and t.data.struct_.backing == null) {
        var fs: List(?*llvm.Type) = .{};
        var all = true;
        for f in t.data.struct_.fields.items {
            if (f.ty.data == .void_) continue;
            if (f.ty.data != .float) all = false;
            fs.push(e.a, e.value_type(f.ty)).!;
        }
        if (all and fs.items.len >= 1 and fs.items.len <= 2) { const exit_value: *llvm.Type = e.api.struct_type_in_context(e.ctx, fs.items.ptr, fs.items.len as u32, if (t.data.struct_.byte_packed) 1 else 0); fs.deinit(e.a); return exit_value; };
        fs.deinit(e.a);
    }
    var parts: List(?*llvm.Type) = .{};
    n64_ints(e, size, &parts);
    const exit_value: *llvm.Type = e.api.struct_type_in_context(e.ctx, parts.items.ptr, parts.items.len as u32, 0);
    parts.deinit(e.a);
    return exit_value;
}

// n 个字节按 i64 一格（同 clang 的 CoerceToIntArgs），最后不满的按 iN
fn n64_ints(e: *Emitter, n: u64, parts: *List(?*llvm.Type)) void {
    for _ in [0 .. n / 8) { parts.push(e.a, e.int_t(64)).!; }
    if (n % 8 != 0) parts.push(e.a, e.int_t(((n % 8) * 8) as u32)).!;
}

// 浮点调用约定能拆开放的结构体：最多两个叶子（整数不超过 64 位、浮点不超过 64 位，两个整数不行），记下类型、偏移、是不是浮点
const FpPair = struct {
    n: u32 = 0,
    ty: [2]*llvm.Type = undefined,
    off: [2]u64 = undefined,
    float: [2]bool = undefined,
};

fn fp_pair(e: *Emitter, t: *Type, off: u64, fp: *FpPair) bool {
    switch (t.data) {
        .float, .int, .enum_, .bool_ => {
            const is_float = t.data == .float;
            if (e.size_of(t) * 8 > 64) return false;
            if (!is_float and fp.n == 1 and !fp.float[0]) return false; // 两个整数：不算
            if (fp.n == 2) return false;
            fp.ty[fp.n] = e.value_type(t);
            fp.off[fp.n] = off;
            fp.float[fp.n] = is_float;
            fp.n += 1;
            return true;
        },
        .array => |a| {
            const step = e.size_of(a.elem);
            for i in [0..a.len) {
                if (!fp_pair(e, a.elem, off + i * step, fp)) return false;
            }
            return true;
        },
        .struct_ => |st| {
            if (st.backing != null) return false; // 位域的结构体：不拆
            var fs: List(Field) = .{};
            if (!fields(e, t, &fs)) { fs.deinit(e.a); return false; };
            for f in fs.items {
                const ft = f.ty;
                if (ft == null) { fs.deinit(e.a); return false; }
                if (!fp_pair(e, ft, off + f.off, fp)) { fs.deinit(e.a); return false; };
            }
            fs.deinit(e.a);
            return true;
        },
        else => return false, // 指针、联合、切片……：不拆（clang 只认整数、浮点和它们组成的记录、数组）
    }
}

// 拆开放的结构体的传法：按字段的偏移排成一个结构体（第一个字段前、两个字段中间的空当填 [N x i8]），拆参数时跳过填充
fn fp_pair_arg(e: *Emitter, fp: *const FpPair) Arg {
    var elts: List(?*llvm.Type) = .{};
    var padded = false;
    var packed = false;
    if (fp.off[0] != 0) {
        elts.push(e.a, e.api.array_type2(e.int_t(8), fp.off[0])).!;
        padded = true;
    }
    elts.push(e.a, fp.ty[0]).!;
    if (fp.n == 2) {
        const al2 = e.api.abi_alignment_of_type(e.dl, fp.ty[1]) as u64;
        const end1 = fp.off[0] + e.api.store_size_of_type(e.dl, fp.ty[0]);
        const natural = (end1 + al2 - 1) / al2 * al2;
        var pad: u64 = 0;
        if (fp.off[1] > natural) {
            pad = fp.off[1] - natural;
        } else if (fp.off[1] != al2 and fp.off[1] > end1) {
            pad = fp.off[1] - end1;
        }
        packed = fp.off[1] % al2 != 0;
        if (pad != 0) {
            elts.push(e.a, e.api.array_type2(e.int_t(8), pad)).!;
            padded = true;
        }
        elts.push(e.a, fp.ty[1]).!;
    }
    const ct = e.api.struct_type_in_context(e.ctx, elts.items.ptr, elts.items.len as u32, if (packed or fp.off[0] != 0) 1 else 0);
    const exit_value: Arg = .{ .kind = .direct, .coerce = ct, .flatten = true, .padded };
    elts.deinit(e.a);
    return exit_value;
}

// 拆参数时这个元素是不是填充（padded 的结构体里的 [N x i8]）
pub fn is_padding(e: *Emitter, padded: bool, et: *llvm.Type) bool {
    return padded and e.api.get_type_kind(et) == .array;
}

// ---------------------------------------------------------------- 一个签名的传法

// 签名按 C 的约定排好（同一个签名只排一次）；到不了 C 的给 null
pub fn lower(e: *Emitter, sig: *Type, variadic: bool) ?*Lower {
    const cache = if (variadic) &e.c_vsigs else &e.c_sigs; // 同一个签名带不带变参是两种函数类型
    if (cache.get(sig)) |l| return l;
    const ft = sig.data.function;
    if (!sig_ok(ft)) return null;
    const a = e.names.allocator();
    const args = mem.alloc(a, Arg, ft.params.len).!;
    var ret: Arg = undefined;
    const abi = abi_of(e.opts.platform);
    if (abi == .win64) {
        ret = win64(e, ft.ret, true);
        for p, i in ft.params, [0..) { args[i] = win64(e, p, false); }
    } else if (abi == .aapcs64 or abi == .darwin_arm64) {
        const darwin = abi == .darwin_arm64;
        ret = aapcs(e, ft.ret, true, darwin);
        for p, i in ft.params, [0..) { args[i] = aapcs(e, p, false, darwin); }
    } else if (abi == .elfv2) { // 寄存器怎么分由 LLVM 的后端数：这里只定转成什么类型
        ret = elfv2(e, ft.ret, true);
        for p, i in ft.params, [0..) { args[i] = elfv2(e, p, false); }
    } else if (abi == .zarch) { // 同上
        ret = zarch(e, ft.ret, true);
        for p, i in ft.params, [0..) { args[i] = zarch(e, p, false); }
    } else if (abi == .aapcs32 or abi == .aapcs32_soft) { // 寄存器怎么分由 LLVM 的后端数（i64 从偶数号的一对起、HFA 进 VFP 的连续几个）
        const vfp = abi == .aapcs32 and !variadic;
        ret = aapcs32(e, ft.ret, true, vfp);
        for p, i in ft.params, [0..) { args[i] = aapcs32(e, p, false, vfp); }
    } else if (abi == .i386) { // 参数都在栈上（不按寄存器数）
        ret = x86_32(e, ft.ret, true);
        for p, i in ft.params, [0..) { args[i] = x86_32(e, p, false); }
    } else if (abi == .n64) {
        ret = n64_ret(e, ft.ret);
        var off: u64 = if (ret.kind == .indirect) 8 else 0; // 参数区里的偏移（sret 的地址占一格）
        for p, i in ft.params, [0..) { args[i] = n64_arg(e, p, &off); }
    } else if (abi == .lp64d) {
        var ret_regs = Regs{ .gpr = 2, .fpr = 2 }; // 返回值和参数规矩一样，放 a0 / a1、fa0 / fa1
        ret = lp64d(e, ft.ret, true, &ret_regs);
        // 返回值整个按结构体类型返回（不拆）：带填充的浮点结构体（第二个字段有超常的对齐）会把填充也分进寄存器，
        // 先退回整数的传法（已知的限制：和 C 对不上，很少见；要按 clang 的 CoerceAndExpand 返回去掉填充的类型）
        if (ret.padded) {
            ret_regs = .{ .gpr = 2, .fpr = 0 };
            ret = lp64d(e, ft.ret, true, &ret_regs);
        }
        var regs = Regs{ .gpr = if (ret.kind == .indirect) 7 else 8, .fpr = 8 }; // sret 的地址占 a0
        for p, i in ft.params, [0..) { args[i] = lp64d(e, p, true, &regs); } // 变参的部分检查时按 C 的默认提升做好了、直接传
    } else {
        ret = sysv_ret(e, ft.ret);
        var free_int: u32 = if (ret.kind == .indirect) 5 else 6; // sret 的地址占一个整数寄存器
        var free_sse: u32 = 8;
        for p, i in ft.params, [0..) {
            var need = Needed{};
            args[i] = sysv_arg(e, p, free_int, true, &need);
            // 寄存器不够放下整个参数：整个压栈（已经分了的退回去）
            if (free_int >= need.int and free_sse >= need.sse) {
                free_int -= need.int;
                free_sse -= need.sse;
            } else {
                args[i] = indirect_arg(e, p, free_int);
            }
        }
    }
    const l = mem.create(a, Lower).!;
    l.* = layout(e, ft, ret, args, variadic);
    cache.put(e.a, sig, l).!;
    return l;
}

fn layout(e: *Emitter, ft: types.FnInfo, ret: Arg, args: []Arg, variadic: bool) Lower {
    const a = e.names.allocator();
    var params: List(?*llvm.Type) = .{};
    const sret = ret.kind == .indirect;
    if (sret) params.push(e.a, e.ptr_t()).!;
    const first = mem.alloc(a, u32, args.len).!;
    const count = mem.alloc(a, u32, args.len).!;
    for x, i in args, [0..) {
        if (x.pad) |pt| params.push(e.a, pt).!; // 空参数（调用时传 undef、定义里不看）
        first[i] = params.items.len as u32;
        switch (x.kind) {
            .direct, .extend => {
                const ct = x.coerce.!;
                if (x.flatten) {
                    for j in [0..e.api.count_struct_element_types(ct)) {
                        const et = e.api.struct_get_type_at_index(ct, j as u32);
                        if (!is_padding(e, x.padded, et)) params.push(e.a, et).!;
                    }
                } else {
                    params.push(e.a, ct).!;
                }
            },
            .indirect => params.push(e.a, e.ptr_t()).!,
            .ignore => {},
        }
        count[i] = params.items.len as u32 - first[i];
    }
    const rt = if (ret.kind == .direct or ret.kind == .extend) ret.coerce.! else e.void_t();
    _ = ft;
    const exit_value: Lower = .{ .ret, .args, .fty = e.api.function_type(rt, params.items.ptr, params.items.len as u32, if (variadic) 1 else 0), .sret, .first, .count };
    params.deinit(e.a);
    return exit_value;
}

// 函数的声明或者调用（call）上标传法的属性：sret / byval（带类型和对齐）、signext / zeroext
pub fn apply_attrs(e: *Emitter, l: *const Lower, ft: types.FnInfo, f: *llvm.Value, call: bool) void {
    const ret_index: u32 = 0;
    if (l.ret.sext) add(e, f, call, ret_index, e.enum_attr("signext"));
    if (l.ret.zext) add(e, f, call, ret_index, e.enum_attr("zeroext"));
    if (l.ret.inreg) add(e, f, call, ret_index, e.enum_attr("inreg"));
    if (l.sret) {
        add(e, f, call, 1, e.type_attr("sret", e.mem_type(ft.ret)));
        add(e, f, call, 1, e.enum_attr("noalias"));
        add(e, f, call, 1, e.int_attr("align", #max(1, l.ret.align)));
    }
    for x, i in l.args, [0..) {
        const k = l.first[i] + 1;
        if (x.sext) add(e, f, call, k, e.enum_attr("signext"));
        if (x.zext) add(e, f, call, k, e.enum_attr("zeroext"));
        if (x.inreg) {
            for j in [0..l.count[i]) { add(e, f, call, k + j as u32, e.enum_attr("inreg")); }
        }
        if (x.kind == .indirect and x.byval) {
            add(e, f, call, k, e.type_attr("byval", e.mem_type(ft.params[i])));
            add(e, f, call, k, e.int_attr("align", #max(1, x.align)));
        }
        if (x.stack_align != 0) add(e, f, call, k, e.int_attr("alignstack", x.stack_align));
    }
}

fn add(e: *Emitter, f: *llvm.Value, call: bool, k: u32, at: *llvm.Attribute) void {
    if (call) e.api.add_call_site_attribute(f, k, at) else e.api.add_attribute_at_index(f, k, at);
}

// ---------------------------------------------------------------- 生成

// 内存里的值（addr，类型 t）按 coerce 的样子取出来（同 clang 的 CreateCoercedLoad）：coerce 比它大时经一块临时内存；拆开的一个一个取
fn c_load(e: *Emitter, ct: *llvm.Type, flatten: bool, padded: bool, addr0: *llvm.Value, t: *Type, out: *List(?*llvm.Value)) void {
    const api = e.api;
    var addr = addr0;
    const size = e.size_of(t);
    const cal = api.abi_alignment_of_type(e.dl, ct);
    var al = #min(e.align_of(t), cal);
    if (e.alloc_size(ct) > size) {
        const tmp = c_temp(e, ct);
        _ = api.build_mem_cpy(e.b, tmp, cal, addr, e.align_of(t), e.usize_const(size));
        addr = tmp;
        al = cal;
    }
    if (flatten) {
        for j in [0..api.count_struct_element_types(ct)) {
            const et = api.struct_get_type_at_index(ct, j as u32);
            if (is_padding(e, padded, et)) continue;
            const l = api.build_load2(e.b, et, api.build_struct_gep2(e.b, ct, addr, j as u32, ""), "");
            api.set_alignment(l, common_align(al, api.offset_of_element(e.dl, ct, j as u32)));
            out.push(e.a, l).!;
        }
    } else {
        const l = api.build_load2(e.b, ct, addr, "");
        api.set_alignment(l, al);
        out.push(e.a, l).!;
    }
}

// 反过来：按 coerce 传进来 / 返回来的值放进内存（addr，类型 t）
fn c_store(e: *Emitter, ct: *llvm.Type, flatten: bool, padded: bool, vals: []const ?*llvm.Value, addr: *llvm.Value, t: *Type) void {
    const api = e.api;
    const size = e.size_of(t);
    const cal = api.abi_alignment_of_type(e.dl, ct);
    const via = e.alloc_size(ct) > size;
    const dst = if (via) c_temp(e, ct) else addr;
    const al = if (via) cal else #min(e.align_of(t), cal);
    if (flatten) {
        var k: usize = 0; // vals 只有不是填充的那几个
        for j in [0..api.count_struct_element_types(ct)) {
            if (is_padding(e, padded, api.struct_get_type_at_index(ct, j as u32))) continue;
            const s = api.build_store(e.b, vals[k], api.build_struct_gep2(e.b, ct, dst, j as u32, ""));
            api.set_alignment(s, common_align(al, api.offset_of_element(e.dl, ct, j as u32)));
            k += 1;
        }
    } else {
        const s = api.build_store(e.b, vals[0], dst);
        api.set_alignment(s, al);
    }
    if (via) _ = api.build_mem_cpy(e.b, addr, e.align_of(t), dst, cal, e.usize_const(size));
}

// al 对齐的地址加上 off 以后能保证的对齐
fn common_align(al: u32, off: u64) u32 {
    var a: u64 = al;
    while (a > 1 and off % a != 0) a /= 2;
    return a as u32;
}

// 按 C 的约定调进来可以直接到 basalt 的函数：每个参数、返回值都是直接传（或者不传），返回值不要扩展。
// 参数要符号 / 零扩展的不碍事（IR 的类型不变）：C 的调用方多给的高位 basalt 这边不看（只有 bool 标 zeroext，C 的也是）——
// RV64 的 u32 参数都要符号扩展，不放宽的话经 *fn 的调用全走转接函数、#tail 也没法一路尾调用下去
fn plain(l: *const Lower) bool {
    if (l.ret.kind == .indirect or l.ret.kind == .extend or l.ret.sext or l.ret.zext or l.ret.inreg) return false;
    for x in l.args {
        if (x.kind == .indirect or x.flatten or x.pad != null or x.inreg) return false;
    }
    return true;
}

fn c_temp(e: *Emitter, ct: *llvm.Type) *llvm.Value {
    return e.new_slot_of(ct, "coerce");
}

// HIR 在此按顺序求值，已经求值的标量也走同一份 C 参数分类、扩展和结果处理。
pub const CallArgs = union(enum) { expressions: []*hir.Expr, values: []const Val };

pub fn c_call(e: *Emitter, l: *const Lower, ft: types.FnInfo, callee: *llvm.Value, input: CallArgs, dst: ?*llvm.Value) Val {
    const api = e.api;
    const ret_type = ft.ret;
    var args: List(?*llvm.Value) = .{};
    for _ in [0..api.count_param_types(l.fty)) { args.push(e.a, null).!; }
    var sret: ?*llvm.Value = null;
    if (l.sret) {
        sret = if (dst != null and e.cat(ret_type) == .aggregate) dst.! else e.new_slot(ret_type, "ret");
        args.items[0] = sret;
    }
    var vals: List(?*llvm.Value) = .{};
    const run_c_call: Fn() Val = || => {
        const count = switch (input) {
            .expressions => |xs| xs.len,
            .values => |xs| xs.len,
        };
        for i in [0..count) {
            const x: ?*hir.Expr = if (input == .expressions) input.expressions[i] else null;
            if (i >= l.args.len) {
                args.push(e.a, if (x != null) exprs.value(e, x).a else input.values[i].a).!;
                continue;
            }
            const ca = l.args[i];
            const ty = if (x != null) x.ty else ft.params[i];
            if (e.cat(ty) == .none) {
                if (x != null) _ = exprs.emit(e, x);
                continue;
            }
            const tmp = e.new_slot(ty, "carg");
            if (x != null) exprs.emit_into(e, x, tmp) else e.store(tmp, ty, input.values[i]);
            switch (ca.kind) {
                .direct, .extend => {
                    vals.clear();
                    c_load(e, ca.coerce.!, ca.flatten, ca.padded, tmp, ty, &vals);
                    for v, j in vals.items, [0..) { args.items[l.first[i] + j] = v; }
                },
                .indirect => args.items[l.first[i]] = tmp, // 已经是一份拷贝：Win64 上被调的可以改它，SysV 的 byval 由后端再压栈
                .ignore => {},
            }
        }
        if (args.items.len > 0) { // 空参数（pad）：传 undef
            const pts = mem.alloc(e.names.allocator(), ?*llvm.Type, api.count_param_types(l.fty)).!;
            api.get_param_types(l.fty, &pts[0]);
            for pt, k in pts, [0..) {
                if (args.items[k] == null) args.items[k] = api.get_undef(pt);
            }
        }
        const ci = api.build_call2(e.b, l.fty, callee, args.items.ptr, args.items.len as u32, "");
        apply_attrs(e, l, ft, ci, true);
        e.last_call = ci;
        if (ret_type.data == .noreturn) {
            _ = api.build_unreachable(e.b);
            // BIR 直接终止基本块，按表达式递归生成时才需要继续插入死代码。
            if (input == .expressions) e.dead_block();
            return .{};
        }
        if (e.cat(ret_type) == .none) return .{};
        var res = sret;
        if (l.ret.kind == .direct or l.ret.kind == .extend) {
            res = if (dst != null and e.cat(ret_type) == .aggregate) dst.! else e.new_slot(ret_type, "cret");
            c_store(e, l.ret.coerce.!, false, false, &.{ci}, res.!, ret_type);
        }
        const r = res;
        if (r == null) return .{};
        if (e.cat(ret_type) == .aggregate) {
            if (dst != null) {
                if (dst != r) e.store(dst, ret_type, .{ .a = r });
            }
            return .{ .a = r };
        }
        return e.load(r, ret_type);
    };
    const outcome = run_c_call();
    vals.deinit(e.a);
    args.deinit(e.a);
    return outcome;
}

// 按 C 的约定收参数，转成 basalt 之间的约定调 f（只是转接，内联以后就没了）：export 的函数给 C 调的入口、*fn 拿到的地址。
// 可能在生成别的函数中间造：插入点、正在生成的函数都换回去
pub fn c_thunk(e: *Emitter, f: *hir.Function, l: *const Lower, name: []const u8, internal: bool) *llvm.Value {
    const api = e.api;
    const ft = f.ty.!.data.function;
    const impl = e.declare(f).*;
    // 同一个模块里先按外部的声明过同名的（std 的嵌入式包导出 bs_panic，同一个模块里的检查也调它，emit.Emitter.runtime 先声明了）：
    // 原型一样就在那个声明上定义，不另加一个（LLVM 会改名成 bs_panic.1，声明的那个就链不上了）
    const old = api.get_named_function(e.m, e.z(name));
    const cf = if (old != null and api.is_declaration(old) != 0 and api.global_get_value_type(old) == l.fty) old.! else api.add_function(e.m, e.z(name), l.fty);
    e.common_attrs(cf);
    // @inline(.never) 的 C 入口也要保留。跨模块优化不能消去转接帧，否则 debug 和 release 的调用栈深度不同。
    if (!internal and f.inline_never) e.fn_attr(cf, "noinline");
    if (internal) api.set_linkage(cf, .internal);
    apply_attrs(e, l, ft, cf, false);
    const outer_block = api.get_insert_block(e.b);
    const outer_fn = e.func;
    const outer_point = e.alloca_point;
    e.func = cf;
    e.at_end(e.new_block("entry"));
    e.alloca_point = api.build_alloca(e.b, e.int_t(8), "alloca.point");
    const rt = ft.ret;
    var args: List(?*llvm.Value) = .{};
    var ret_slot: ?*llvm.Value = null;
    if (impl.sret) {
        ret_slot = if (l.sret) api.get_param(cf, 0) else e.new_slot(rt, "ret");
        args.push(e.a, ret_slot).!;
    }
    var vals: List(?*llvm.Value) = .{};
    for pt, i in ft.params, [0..) {
        const ca = l.args[i];
        var slot: *llvm.Value = undefined;
        if (ca.kind == .indirect) {
            slot = api.get_param(cf, l.first[i]);
        } else {
            slot = e.new_slot(pt, "cparam");
            if (ca.kind != .ignore) {
                vals.clear();
                for j in [0..l.count[i]) { vals.push(e.a, api.get_param(cf, l.first[i] + j as u32)).!; }
                c_store(e, ca.coerce.!, ca.flatten, ca.padded, vals.items, slot, pt);
            }
        }
        switch (e.cat(pt)) {
            .scalar => args.push(e.a, e.load(slot, pt).a).!,
            .pair => {
                const v = e.load(slot, pt);
                args.push(e.a, v.a).!;
                args.push(e.a, v.b).!;
            },
            .aggregate => args.push(e.a, slot).!,
            .none => {},
        }
    }
    const call = api.build_call2(e.b, impl.ty, impl.func, args.items.ptr, args.items.len as u32, "");
    if (!internal and f.inline_never) api.set_tail_call_kind(call, .no_tail);
    if (impl.sret) e.mark_sret(call, rt);
    if (rt.data == .noreturn) {
        _ = api.build_unreachable(e.b);
    } else if (e.cat(rt) == .none or l.ret.kind == .ignore) {
        _ = api.build_ret_void(e.b);
    } else {
        if (ret_slot == null) { // 结果是标量 / 成对的：先放进内存
            ret_slot = if (l.sret) api.get_param(cf, 0) else e.new_slot(rt, "ret");
            const v: Val = if (e.cat(rt) == .pair) .{ .a = api.build_extract_value(e.b, call, 0, ""), .b = api.build_extract_value(e.b, call, 1, "") } else .{ .a = call };
            e.store(ret_slot.!, rt, v);
        }
        if (l.sret) {
            const out = api.get_param(cf, 0);
            if (ret_slot.! != out) e.store(out, rt, .{ .a = ret_slot });
            _ = api.build_ret_void(e.b);
        } else {
            vals.clear();
            c_load(e, l.ret.coerce.!, false, false, ret_slot.!, rt, &vals);
            _ = api.build_ret(e.b, vals.items[0]);
        }
    }
    api.instruction_erase_from_parent(e.alloca_point.!);
    e.alloca_point = outer_point;
    e.func = outer_fn;
    if (outer_block != null) e.at_end(outer_block);
    const exit_value = cf;
    vals.deinit(e.a);
    args.deinit(e.a);
    return exit_value;
}

// *fn 取一个 basalt 函数的地址：给出按 C 约定的转接函数（每个模块一份，internal）；C 的函数就是它自己；签名到不了 C 的照 basalt 之间的约定
pub fn c_fn_ptr(e: *Emitter, f: *hir.Function, sig: *Type) *llvm.Value {
    if (f.is_extern) return e.declare(f).func;
    const l = lower(e, sig, false);
    if (l == null) return e.declare(f).func;
    // 两边传法一样（每个参数、返回值都直接传、不是要扩展的小整数，IR 的原型也一样）：不用转接，直接给函数本身——
    // 经 *fn 的 #tail 一路尾调用下去要这样（转接函数里的那次调用不是尾调用）。只比原型不够：SysV 按值压栈的结构体在 IR 里也是 ptr
    const impl = e.declare(f);
    if (plain(l) and l.fty == impl.ty) return impl.func;
    if (e.thunks.get(f)) |t| return t;
    const name = fmt.alloc_print(e.names.allocator(), $"{f.symbol}.cfn").!;
    const t = c_thunk(e, f, l, name, true);
    e.thunks.put(e.a, f, t).!;
    return t;
}

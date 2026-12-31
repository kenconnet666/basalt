//*
内建 → IR（hir.Intrinsic，syntax.md 第 11 节的表）：带溢出的运算、位运算、数学函数（LLVM 的内建）、
原子操作（在内存里的表示上做，对齐按大小）、#cpu_supports（读 compiler-rt 启动时填的 __cpu_model / __cpu_features2）、
#bit_cast（经一格临时的内存）、#assume、#panic 这些。
*//

import std.core.atomic.{Order};
import std.core.fmt;
import std.core.mem;
import basalt.front.hir;
import basalt.front.checker.{Span};
import basalt.front.types;
import basalt.platform.cpu_features.{cpu_feature_bit, arm_feature_index};
import .llvm;
import .emit.{Emitter, Val};
import .ops;

const Type = types.Type;

// 原路径也允许向量输入，按元素类型决定有无符号和浮点语义。
pub fn emit_numeric(e: *Emitter, op: hir.Intr, input: *Type, v: []const Val) Val {
    const t = types.scalar_of(input);
    const sg = signed_int(t);
    const api = e.api;
    const a0 = v[0].a;
    if (ops.soft_bf16(e, a0.!)) { // 软 bf16：放宽到 f32 算完收回来
        var w: [3]Val = undefined;
        for x, i in v, [0..) { w[i] = if (ops.soft_bf16(e, x.a.!)) .{ .a = ops.widen_bf16(e, x.a.!) } else x; }
        return .{ .a = ops.narrow_bf16(e, emit_numeric(e, op, input, w[0..v.len]).a.!, api.type_of(a0)) };
    }
    switch (op) {
        .ctz, .clz, .pop_count => {
            const ty = api.type_of(a0);
            const r = switch (op) {
                .pop_count => e.call_intrinsic("llvm.ctpop", &.{ty}, &.{a0}),
                .ctz => e.call_intrinsic("llvm.cttz", &.{ty}, &.{ a0, e.bool_const(false) }),
                else => e.call_intrinsic("llvm.ctlz", &.{ty}, &.{ a0, e.bool_const(false) }),
            };
            return .{ .a = api.build_int_cast2(e.b, r, e.int_t(32), 0, "") };
        },
        .min, .max => {
            const mn = op == .min;
            if (t == input and t.data == .float and t.data.float == .f128)
                return .{ .a = quad_min_max(e, mn, a0.!, v[1].a.!) };
            // 浮点：有 NaN 时取不是 NaN 的那个。SPIR-V 的后端（LLVM 23）选不出 minimumnum / maximumnum，认 minnum / maxnum
            // （GLSL.std.450 的 NMin / NMax，同样跳过 NaN；只是 -0 和 +0 谁小不定，着色器里不看这个）
            const spirv = e.opts.platform.arch == .spirv;
            const name = if (t.data == .float) (if (spirv) (if (mn) "llvm.minnum" else "llvm.maxnum")
                else if (mn) "llvm.minimumnum" else "llvm.maximumnum")
            else if (mn) (if (sg) "llvm.smin" else "llvm.umin") else if (sg) "llvm.smax" else "llvm.umax";
            return .{ .a = e.call_intrinsic(name, &.{api.type_of(a0)}, &.{ a0, v[1].a }) };
        },
        .abs => {
            if (t.data == .float) return unary(e, "llvm.fabs", a0.!);
            if (!sg) return v[0];
            return .{ .a = e.call_intrinsic("llvm.abs", &.{api.type_of(a0)}, &.{ a0, e.bool_const(false) }) }; // 最小值的绝对值回绕成它自己
        },
        .sqrt => return unary(e, "llvm.sqrt", a0.!),
        .floor => return unary(e, "llvm.floor", a0.!),
        .ceil => return unary(e, "llvm.ceil", a0.!),
        .trunc => return unary(e, "llvm.trunc", a0.!),
        // SPIR-V 的 Round 正好一半时往哪边由显卡定（多半是取偶），自己写
        .round => return if (e.opts.platform.is_bare() or e.opts.platform.arch == .spirv) round_inline(e, a0.!, false)
            else unary(e, "llvm.round", a0.!),
        // rint：照 CPU 现在的舍入方式，没人改过，就是一半取偶（llvm.roundeven 没有指令时调的 roundeven 好些 C 库没有）
        .round_even => {
            const plain = t.data == .float and t.data.float in .{ .f16, .f32, .f64 };
            return if (plain and !e.opts.platform.is_bare()) unary(e, "llvm.rint", a0.!)
                else round_inline(e, a0.!, true);
        },
        .copy_sign => return .{ .a = e.call_intrinsic("llvm.copysign", &.{api.type_of(a0)}, &.{ a0, v[1].a }) },
        .sin => return unary(e, "llvm.sin", a0.!),
        .cos => return unary(e, "llvm.cos", a0.!),
        .tan => return unary(e, "llvm.tan", a0.!),
        .asin => return unary(e, "llvm.asin", a0.!),
        .acos => return unary(e, "llvm.acos", a0.!),
        .atan => return unary(e, "llvm.atan", a0.!),
        .exp => return unary(e, "llvm.exp", a0.!),
        .exp2 => return unary(e, "llvm.exp2", a0.!),
        .log => return unary(e, "llvm.log", a0.!),
        .log2 => return unary(e, "llvm.log2", a0.!),
        .log10 => return unary(e, "llvm.log10", a0.!),
        .bit_reverse => return unary(e, "llvm.bitreverse", a0.!),
        .byte_swap => return byte_swap(e, a0.!),
        .atan2 => return .{ .a = e.call_intrinsic("llvm.atan2", &.{api.type_of(a0)}, &.{ a0, v[1].a }) },
        .pow => return .{ .a = e.call_intrinsic("llvm.pow", &.{api.type_of(a0)}, &.{ a0, v[1].a }) },
        .fma => return .{ .a = e.call_intrinsic("llvm.fma", &.{api.type_of(a0)}, &.{ a0, v[1].a, v[2].a }) },
        .rotl, .rotr => return .{ .a = e.call_intrinsic(
            if (op == .rotl) "llvm.fshl" else "llvm.fshr",
            &.{api.type_of(a0)},
            &.{ a0, a0, v[1].a }
        ) },
        else => unreachable,
    }
}

// 一次内建：body.bsl 给算好的实参和这些。args 是要算的各实参的类型（#shuffle 的掩码、#cpu_supports 的名字不算），
// consts 和 args 一一对应：那一格是整数常量时是它的值（#load / #store 的标志、#prefetch 的读写和局部性、定点的小数位数……），
// mask 是 #shuffle 的掩码，text 是 #cpu_supports 的特性名
pub const Call = struct {
    op: hir.Intr,
    ty: *Type,
    args: []const *Type,
    consts: []const ?i512 = &.{},
    mask: []const u32 = &.{},
    text: []const u8 = "",
    span: Span,

    fn int(self: Call, i: usize) i512 {
        return self.consts[i].!;
    }
};

// 生成一次内建（实参都算好了）
pub fn emit(e: *Emitter, c: Call, v: []Val) Val {
    switch (c.op) {
        .cpu_supports => return .{ .a = cpu_supports(e, c.text) }, // 名字是常量，不生成
        .compile_error, .eval_quota => return .{}, // 只在编译期
        else => {},
    }
    if (c.op == .powi) return .{ .a = ops.float_pow(e, c.args[0], v[0].a.!, v[1].a.!, c.span) };
    if (hir.numeric_arity(c.op) != 0) return emit_numeric(e, c.op, c.args[0], v);
    const api = e.api;
    const sg = c.args.len > 0 and signed_int(types.scalar_of(c.args[0]));
    const a0 = if (v.len > 0) v[0].a else null;
    switch (c.op) {
        .checked_add, .checked_sub, .checked_mul => return checked_result(
            e, c.ty, hir.checked_op(c.op).!, a0.!, v[1].a.!
        ),
        .mul_fix, .div_fix, .mul_fix_sat => { // 定点：向下取整（同 LLVM 在 x86-64 上的展开）；debug 档用两倍宽的整数查溢出、除以 0
            const ty = api.type_of(a0);
            const scale: u32 = #trunc(u32, c.int(2));
            const n = api.get_int_type_width(ty);
            const b1 = v[1].a.!;
            if (e.opts.checks and c.op != .mul_fix_sat) {
                if (c.op == .div_fix) {
                    e.require(api.build_i_cmp(e.b, .ne, b1, api.const_null(ty), ""), || => {
                        e.panic("division by zero", c.span);
                    });
                }
                const wt = e.int_t(2 * n + scale + 1);
                const wa = widen(e, a0.!, wt, sg);
                const wb = widen(e, b1, wt, sg);
                var exact: ?*llvm.Value = undefined;
                if (c.op == .mul_fix) {
                    const p = api.build_mul(e.b, wa, wb, "");
                    exact = if (sg) api.build_a_shr(e.b, p, api.const_int(wt, scale, 0), "")
                        else api.build_l_shr(e.b, p, api.const_int(wt, scale, 0), "");
                } else {
                    const num = api.build_shl(e.b, wa, api.const_int(wt, scale, 0), "");
                    exact = if (sg) api.build_s_div(e.b, num, wb, "") else api.build_u_div(e.b, num, wb, ""); // 只用来查范围：取整方向不影响
                }
                const back = widen(e, api.build_trunc(e.b, exact, ty, ""), wt, sg);
                e.require(api.build_i_cmp(e.b, .eq, back, exact, ""), || => {
                    e.panic("fixed-point overflow", c.span);
                });
            }
            if (c.op == .div_fix and e.opts.platform.arch in .{ .loongarch64, .spirv })
                return .{ .a = div_fix_expanded(e, a0.!, b1, scale, sg) };
            const name = switch (c.op) {
                .mul_fix => if (sg) "llvm.smul.fix" else "llvm.umul.fix",
                .div_fix => if (sg) "llvm.sdiv.fix" else "llvm.udiv.fix",
                else => if (sg) "llvm.smul.fix.sat" else "llvm.umul.fix.sat",
            };
            return .{ .a = e.call_intrinsic(name, &.{ty}, &.{ a0, b1, e.i32_const(scale) }) };
        },
        .splat, .vec_load, .vec_store, .shuffle, .select, .masked_load, .masked_store, .gather, .scatter, .reduce_add,
        .reduce_mul, .reduce_min, .reduce_max,
        .reduce_and, .reduce_or, .reduce_xor, .transpose, .mat_mul, .bitmask => return vector_op(e, c, v),
        .bounds => {
            if (e.opts.checks) ops.bounds(e, a0.!, v[1].a.!, c.span);
            return v[0];
        },
        .prefetch => { // 第四个参数 1：数据缓存
            const rw = c.int(1);
            const loc = c.int(2);
            _ = e.call_intrinsic("llvm.prefetch", &.{e.ptr_t()}, &.{
                a0, e.i32_const(#trunc(u32, rw)), e.i32_const(#trunc(u32, loc)), e.i32_const(1)
            });
            return .{};
        },
        .gpu_global_id, .gpu_local_id, .gpu_group_id, .gpu_num_groups => { // 三个维度各调一次，拼成 <3 x i32>（同 clang 的 HLSL）
            if (!e.opts.platform.is_gpu()) {
                e.not_on_target("the GPU's thread ids (#gpu_id, std.gpu) exist only in a GPU module (--target=spirv-vulkan)");
                return .{ .a = api.get_poison(api.vector_type(e.int_t(32), 3)) };
            }
            if (e.opts.platform.arch == .amdgcn) return .{ .a = amd_ids(e, c.op) };
            const name = switch (c.op) {
                .gpu_global_id => "llvm.spv.thread.id",
                .gpu_local_id => "llvm.spv.thread.id.in.group",
                .gpu_group_id => "llvm.spv.group.id",
                else => "llvm.spv.num.workgroups",
            };
            var vec = api.get_poison(api.vector_type(e.int_t(32), 3));
            for d in [0..3) {
                const id = e.call_intrinsic(name, &.{e.int_t(32)}, &.{e.i32_const(d as u32)});
                vec = api.build_insert_element(e.b, vec, id, e.i32_const(d as u32), "");
            }
            return .{ .a = vec };
        },
        .gpu_vertex_index, .gpu_instance_index, .gpu_frag_coord => { // 内建的输入变量（BuiltIn 装饰）：VertexIndex 42、InstanceIndex 43、FragCoord 15
            if (!e.opts.platform.is_gpu() or e.opts.platform.arch != .spirv) {
                e.not_on_target("the graphics shader builtins (std.gpu) exist only in a SPIR-V GPU module (--target=spirv-vulkan)");
                return .{ .a = api.get_poison(e.mem_type(c.ty)) };
            }
            const t = e.mem_type(c.ty);
            const id: u32 = switch (c.op) {
                .gpu_vertex_index => 42,
                .gpu_instance_index => 43,
                else => 15,
            };
            const g = e.io_global(switch (c.op) {
                .gpu_vertex_index => "__vertex_index",
                .gpu_instance_index => "__instance_index",
                else => "__frag_coord",
            }, t, 7, 11, id, false);
            return .{ .a = api.build_load2(e.b, t, g, "") };
        },
        .gpu_sample, .gpu_sample_level => { // llvm.spv.resource.sample / samplelevel(纹理句柄, 采样器句柄, 坐标[, lod], 偏移)：偏移是 <2 x i32> 全 0
            if (!e.opts.platform.is_gpu() or e.opts.platform.arch != .spirv) {
                e.not_on_target("texture sampling (std.gpu) exists only in a SPIR-V GPU module (--target=spirv-vulkan)");
                return .{ .a = api.get_poison(e.mem_type(c.ty)) };
            }
            const ret_t = e.value_type(c.ty);
            const tex_dim = c.args[0].data.gpu_tex.dim;
            const off_t = if (tex_dim == 3) e.int_t(32)
                else api.vector_type(e.int_t(32), if (tex_dim == 1 or tex_dim == 4) 3 else 2); // 偏移：3D 是三个分量，2D 和 2D 数组是两个（层不带偏移），1D 是一个标量
            const offset = api.const_null(off_t);
            const tys = [_]?*llvm.Type{ ret_t, api.type_of(v[0].a), api.type_of(v[1].a), api.type_of(v[2].a), off_t };
            if (c.op == .gpu_sample_level) {
                return .{ .a = e.call_intrinsic("llvm.spv.resource.samplelevel", &tys, &.{
                    v[0].a, v[1].a, v[2].a, v[3].a, offset
                }) };
            }
            return .{ .a = e.call_intrinsic("llvm.spv.resource.sample", &tys, &.{ v[0].a, v[1].a, v[2].a, offset }) };
        },
        .gpu_ddx, .gpu_ddy, .gpu_discard => { // OpDPdx / OpDPdy；OpKill
            if (!e.opts.platform.is_gpu() or e.opts.platform.arch != .spirv) {
                e.not_on_target("the graphics shader builtins (std.gpu) exist only in a SPIR-V GPU module (--target=spirv-vulkan)");
                return if (c.op == .gpu_discard) .{} else .{ .a = api.get_poison(e.mem_type(c.ty)) };
            }
            if (c.op == .gpu_discard) {
                _ = e.call_intrinsic("llvm.spv.discard", &.{}, &.{});
                return .{};
            }
            const name = if (c.op == .gpu_ddx) "llvm.spv.ddx" else "llvm.spv.ddy";
            return .{ .a = e.call_intrinsic(name, &.{api.type_of(a0)}, &.{a0}) };
        },
        .gpu_load => { // llvm.spv.resource.load.level(纹理句柄, 整数坐标, lod, 偏移)：OpImageFetch；偏移全 0
            if (!e.opts.platform.is_gpu() or e.opts.platform.arch != .spirv) {
                e.not_on_target("texture loads (std.gpu) exist only in a SPIR-V GPU module (--target=spirv-vulkan)");
                return .{ .a = api.get_poison(e.mem_type(c.ty)) };
            }
            const ret_t = e.value_type(c.ty);
            const tex_dim = c.args[0].data.gpu_tex.dim;
            const off_t = if (tex_dim == 3) e.int_t(32)
                else api.vector_type(e.int_t(32), if (tex_dim == 1 or tex_dim == 4) 3 else 2);
            const tys = [_]?*llvm.Type{ ret_t, api.type_of(v[0].a), api.type_of(v[1].a), api.type_of(v[2].a), off_t };
            return .{ .a = e.call_intrinsic("llvm.spv.resource.load.level", &tys, &.{
                v[0].a, v[1].a, v[2].a, api.const_null(off_t)
            }) };
        },
        .gpu_set_position => { // 输出的内建变量 Position（BuiltIn 0）
            if (!e.opts.platform.is_gpu() or e.opts.platform.arch != .spirv) {
                e.not_on_target("the graphics shader builtins (std.gpu) exist only in a SPIR-V GPU module (--target=spirv-vulkan)");
                return .{};
            }
            const t = api.type_of(a0.!);
            const g = e.io_global("__position", t, 8, 11, 0, false);
            _ = api.build_store(e.b, a0.!, g);
            return .{};
        },
        .gpu_barrier => {
            if (!e.opts.platform.is_gpu()) {
                e.not_on_target("the GPU's barrier (#gpu_barrier, std.gpu) exists only in a GPU module (--target=spirv-vulkan)");
                return .{};
            }
            if (e.opts.platform.arch == .amdgcn) { // 组里的内存先写出去、等齐、再读进来（同 HIP 的 __syncthreads）
                const scope = api.get_sync_scope_id(e.ctx, "workgroup", 9);
                _ = api.build_fence_sync_scope(e.b, .release, scope, "");
                _ = e.call_intrinsic("llvm.amdgcn.s.barrier", &.{}, &.{});
                _ = api.build_fence_sync_scope(e.b, .acquire, scope, "");
                return .{};
            }
            _ = e.call_intrinsic("llvm.spv.group.memory.barrier.with.group.sync", &.{}, &.{});
            return .{};
        },
        .clmul => { // LLVM 23 通用的 llvm.clmul；128 位的（64 × 64 的全乘积）选成 x86 的 pclmulqdq（+pclmul）、aarch64 的 pmull（+aes 里）
            if (api.get_int_type_width(api.type_of(a0)) > 64) switch (e.opts.platform.arch) {
                .x86_64, .i686 => add_target_feature(e, "+pclmul"),
                .aarch64 => add_target_feature(e, "+aes"),
                .riscv64, .loongarch64, .powerpc64le, .s390x, .mips64el, .armv7, .wasm32, .wasm64, .spirv, .amdgcn,
                .thumbv6m, .thumbv7m, .thumbv7em, .thumbv8m => {}, // wasm、GPU 没有无进位乘；Zbc 不在 RV64GC 里、LoongArch / MIPS 没有、POWER8 的 vpmsumd 要向量、z13 的 vgfm 要向量、armv7 的 vmull.p64 要 NEON 和 crypto：LLVM 自己展开
            };
            return .{ .a = e.call_intrinsic("llvm.clmul", &.{api.type_of(a0)}, &.{ a0, v[1].a }) };
        },
        .aes_round, .aes_last_round, .aes_inv_round, .aes_inv_last_round, .aes_inv_mix, .aes_keygen_assist => {
            add_target_feature(e, "+aes");
            if (e.opts.platform.arch == .aarch64)
                return .{ .a = arm_aes(e, c.op, a0.!, if (v.len > 1) v[1].a else null) };
            return .{ .a = switch (c.op) {
                .aes_round => e.call_intrinsic("llvm.x86.aesni.aesenc", &.{}, &.{ a0, v[1].a }),
                .aes_last_round => e.call_intrinsic("llvm.x86.aesni.aesenclast", &.{}, &.{ a0, v[1].a }),
                .aes_inv_round => e.call_intrinsic("llvm.x86.aesni.aesdec", &.{}, &.{ a0, v[1].a }),
                .aes_inv_last_round => e.call_intrinsic("llvm.x86.aesni.aesdeclast", &.{}, &.{ a0, v[1].a }),
                .aes_inv_mix => e.call_intrinsic("llvm.x86.aesni.aesimc", &.{}, &.{a0}),
                else => e.call_intrinsic("llvm.x86.aesni.aeskeygenassist", &.{}, &.{ a0, v[1].a }),
            } };
        },
        // LLVM 23 通用的 llvm.pdep / pext（x86-64-v3 上选成 BMI2 的 pdep / pext）
        .deposit_bits, .extract_bits => return .{ .a = e.call_intrinsic(
            if (c.op == .deposit_bits) "llvm.pdep" else "llvm.pext",
            &.{api.type_of(a0)},
            &.{ a0, v[1].a }
        ) },
        .unpredictable => return .{ .a = a0 }, // 当条件时跳转上的 !unpredictable 由 coverage.hint 标（跳转带着条件）
        .expect => {
            if (v.len == 3)
                return .{ .a = e.call_intrinsic("llvm.expect.with.probability", &.{api.type_of(a0)}, &.{
                    a0, v[1].a, v[2].a
                }) }; // 概率是 f64 的常量
            return .{ .a = e.call_intrinsic("llvm.expect", &.{api.type_of(a0)}, &.{ a0, v[1].a }) };
        },
        .int_from_ptr => return .{ .a = api.build_ptr_to_int(e.b, a0, e.usize_t(), "") },
        .ptr_from_int => return .{ .a = api.build_int_to_ptr(e.b, a0, e.ptr_t(), "") },
        .bit_cast => {
            // 经一格临时的内存：按原来的类型写、按新的类型读（大小一样，检查过；LLVM 会把标量、向量之间的折成 bitcast）
            const from = c.args[0];
            const big = if (e.align_of(from) >= e.align_of(c.ty)) from else c.ty;
            const slot = e.new_slot(big, "bits");
            e.store(slot, from, v[0]);
            if (e.cat(c.ty) == .aggregate) return .{ .a = slot };
            return e.load(slot, c.ty);
        },
        .black_box => { // 存进一格、把地址交给空的内联汇编（有副作用、会改内存）、再读回来：优化器只能当它是任何值
            const slot = e.new_slot(c.ty, "black_box");
            e.store(slot, c.ty, v[0]);
            var ps = [_]?*llvm.Type{e.ptr_t()};
            const fty = api.function_type(e.void_t(), &ps, 1, 0);
            const constraints = "r,~{memory}";
            const inline_asm = api.get_inline_asm(fty, "", 0, constraints.ptr, constraints.len, 1, 0, .att, 0);
            var args = [_]?*llvm.Value{slot};
            _ = api.build_call2(e.b, fty, inline_asm, &args, 1, "");
            return e.load(slot, c.ty);
        },
        .read_mxcsr => {
            const slot = e.new_slot(c.ty, "mxcsr");
            _ = e.call_intrinsic("llvm.x86.sse.stmxcsr", &.{}, &.{slot});
            return e.load(slot, c.ty);
        },
        .write_mxcsr => {
            const slot = e.new_slot(c.args[0], "mxcsr");
            e.store(slot, c.args[0], v[0]);
            _ = e.call_intrinsic("llvm.x86.sse.ldmxcsr", &.{}, &.{slot});
            return .{};
        },
        .read_fpcr => return .{ .a = e.call_intrinsic("llvm.aarch64.get.fpcr", &.{}, &.{}) },
        .wasm_memory_size => return .{ .a = e.call_intrinsic(
            "llvm.wasm.memory.size",
            &.{e.usize_t()},
            &.{e.i32_const(0)}
        ) }, // 第 0 块内存
        .wasm_memory_grow => return .{ .a = e.call_intrinsic("llvm.wasm.memory.grow", &.{e.usize_t()}, &.{
            e.i32_const(0), a0
        }) },
        .write_fpcr => {
            _ = e.call_intrinsic("llvm.aarch64.set.fpcr", &.{}, &.{a0});
            return .{};
        },
        .assume => {
            if (e.opts.checks) {
                e.require(a0.!, || => {
                    e.panic("an '#assume' doesn't hold", c.span);
                });
            }
            _ = e.call_intrinsic("llvm.assume", &.{}, &.{a0});
            return .{};
        },
        .assume_aligned => { // debug 档查地址；都发 llvm.assume 的 align 绑定
            const n = #trunc(u64, c.int(1));
            if (e.opts.checks) {
                const low = api.build_and(
                    e.b, api.build_ptr_to_int(e.b, a0, e.usize_t(), ""), e.usize_const(n - 1), ""
                );
                e.require(api.build_i_cmp(e.b, .eq, low, e.usize_const(0), ""), || => {
                    e.panic("the pointer isn't aligned as '#assume_aligned' says", c.span);
                });
            }
            // llvm.assume(true) ["align"(p, n)]（同 IRBuilder 的 CreateAlignmentAssumption）
            var operands = [_]?*llvm.Value{ a0, e.usize_const(n) };
            const bundle = api.create_operand_bundle("align", 5, &operands, 2);
            defer api.dispose_operand_bundle(bundle);
            const id = api.lookup_intrinsic_id("llvm.assume", 11);
            var bundles = [_]?*llvm.OperandBundle{bundle};
            var args = [_]?*llvm.Value{e.bool_const(true)};
            _ = api.build_call_with_operand_bundles(
                e.b, api.intrinsic_get_type(e.ctx, id, null, 0), api.get_intrinsic_declaration(e.m, id, null, 0), &args,
                1, &bundles, 1, ""
            );
            return .{};
        },
        .breakpoint => {
            _ = e.call_intrinsic("llvm.debugtrap", &.{}, &.{});
            return .{};
        },
        .is_constant => return .{ .a = e.call_intrinsic("llvm.is.constant", &.{api.type_of(a0)}, &.{a0}) },
        .return_address => return .{ .a = api.build_ptr_to_int(
            e.b,
            e.call_intrinsic("llvm.returnaddress", &.{}, &.{e.i32_const(0)}),
            e.usize_t(),
            ""
        ) },
        .frame_address => return .{ .a = api.build_ptr_to_int(
            e.b,
            e.call_intrinsic("llvm.frameaddress", &.{e.ptr_t()}, &.{e.i32_const(0)}),
            e.usize_t(),
            ""
        ) },
        else => return .{},
    }
}

pub fn trap(e: *Emitter) void {
    _ = e.call_intrinsic("llvm.trap", &.{}, &.{});
    _ = e.api.build_unreachable(e.b);
}

// #panic 和显式 .! 在所有构建档都要报告错误，结束当前基本块。
pub fn stop(e: *Emitter, message: Val, unwrap: bool, span: Span) void {
    const p = e.ptr_t();
    const f = e.runtime(
        if (unwrap) "bs_panic_unwrap" else "bs_panic_bytes",
        e.void_t(),
        &.{ p, e.usize_t(), p, e.int_t(32) },
        true
    );
    _ = e.call_rt(f, &.{ message.a, message.b, e.file_name(span), e.i32_const(e.line(span)) });
    _ = e.api.build_unreachable(e.b);
}

// 有符号的符号扩展、无符号的补 0
// 定点的除法自己展开（同 LLVM 的 expandFixedPointDiv：向下取整）：拓宽到两倍位宽、左移 scale 位再除，有符号的异号又除不尽时商减一，截回原宽度。
// loongarch64 上用它：LLVM 展开 llvm.sdiv.fix 时在合法化以后造 sdivrem 节点，LoongArch 后端选不了指令（Cannot select: sdivrem，2026-12-14）；
// 分开的 sdiv / srem 没有这个问题
fn div_fix_expanded(e: *Emitter, a: *llvm.Value, b: *llvm.Value, scale: u32, sg: bool) *llvm.Value {
    const api = e.api;
    const ty = api.type_of(a);
    const wt = e.int_t(2 * api.get_int_type_width(ty));
    const num = api.build_shl(e.b, widen(e, a, wt, sg), api.const_int(wt, scale, 0), "");
    const den = widen(e, b, wt, sg);
    if (!sg) return api.build_trunc(e.b, api.build_u_div(e.b, num, den, ""), ty, "");
    const q = api.build_s_div(e.b, num, den, "");
    const r = api.build_s_rem(e.b, num, den, "");
    const zero = api.const_null(wt);
    const inexact = api.build_i_cmp(e.b, .ne, r, zero, "");
    const opposite = api.build_xor(
        e.b, api.build_i_cmp(e.b, .slt, num, zero, ""), api.build_i_cmp(e.b, .slt, den, zero, ""), ""
    );
    const down = api.build_z_ext(e.b, api.build_and(e.b, inexact, opposite, ""), wt, "");
    return api.build_trunc(e.b, api.build_sub(e.b, q, down, ""), ty, "");
}

fn widen(e: *Emitter, v: *llvm.Value, to: *llvm.Type, sg: bool) *llvm.Value {
    return if (sg) e.api.build_s_ext(e.b, v, to, "") else e.api.build_z_ext(e.b, v, to, "");
}

fn signed_int(t: *Type) bool {
    const it = types.int_repr(t);
    return it != null and it.data.int.is_signed;
}

// LLVM 的 bswap 只接受偶数字节。奇数个字节先在高位补零，交换后去掉低字节。
fn byte_swap(e: *Emitter, value: *llvm.Value) Val {
    const api = e.api;
    const ty = api.type_of(value);
    const vector = api.get_type_kind(ty) == .vector;
    const bits = api.get_int_type_width(if (vector) api.get_element_type(ty).! else ty);
    if (vector or bits % 16 == 0) return unary(e, "llvm.bswap", value);
    const wide = e.int_t(bits + 8);
    const input = api.build_z_ext(e.b, value, wide, "");
    const swapped = e.call_intrinsic("llvm.bswap", &.{wide}, &.{input});
    const shifted = api.build_l_shr(e.b, swapped, api.const_int(wide, 8, 0), "");
    return .{ .a = api.build_trunc(e.b, shifted, ty, "") };
}

// 一个参数、按参数类型重载的 LLVM 内建
// 裸机没有 C 数学库，而“一半的远离 0”在 wasm、Cortex-M 上没有指令，LLVM 只会去调 round / roundf：自己展开。
// t = trunc(x)，差得够半个就再往外走一格；x - t 是精确的，所以和库函数逐位一样，无穷和 NaN 原样出来
// f128 的 #min / #max 自己拼。f128 是软浮点的目标（mips64、riscv64、loongarch64）上 llvm.minimumnum 落成调 C 库的
// fminimum_numl，glibc 2.41 以前和 musl 都没有它（链接不上）；比较用的 __lttf2 这些在 compiler-rt 里，哪里都有。
// 语义同 minimumnum：有一个是 NaN 取另一个，-0 比 +0 小
fn quad_min_max(e: *Emitter, mn: bool, a: *llvm.Value, b: *llvm.Value) *llvm.Value {
    const api = e.api;
    const bits = e.int_t(128);
    const pick = api.build_select(e.b, api.build_f_cmp(e.b, if (mn) .olt else .ogt, a, b, ""), a, b, "");
    const ai = api.build_bit_cast(e.b, a, bits, "");
    const bi = api.build_bit_cast(e.b, b, bits, "");
    // 相等的两个（只有 ±0 的位不一样）：小的是带符号位的那个
    const merged = if (mn) api.build_or(e.b, ai, bi, "") else api.build_and(e.b, ai, bi, "");
    const same = api.build_bit_cast(e.b, merged, api.type_of(a), "");
    const r = api.build_select(e.b, api.build_f_cmp(e.b, .oeq, a, b, ""), same, pick, "");
    return api.build_select(e.b, api.build_f_cmp(e.b, .uno, b, b, ""), a, r, "");
}

fn round_inline(e: *Emitter, x: *llvm.Value, even: bool) Val {
    const api = e.api;
    const ft = api.type_of(x);
    const fs = if (api.get_type_kind(ft) == .vector) api.get_element_type(ft).! else ft;
    const t = e.call_intrinsic("llvm.trunc", &.{ft}, &.{x});
    const off = e.call_intrinsic("llvm.fabs", &.{ft}, &.{api.build_f_sub(e.b, x, t, "")});
    const step = e.call_intrinsic("llvm.copysign", &.{ft}, &.{ e.splat_like(ft, api.const_real(fs, 1.0)), x });
    const middle = e.splat_like(ft, api.const_real(fs, 0.5));
    var far = api.build_f_cmp(e.b, if (even) .ogt else .oge, off, middle, "");
    if (even) { // 正中间的：整数部分是奇数才进一
        const half = api.build_f_mul(e.b, t, middle, "");
        const odd = api.build_f_cmp(e.b, .one, half, e.call_intrinsic("llvm.trunc", &.{ft}, &.{half}), "");
        far = api.build_or(e.b, far, api.build_and(e.b, api.build_f_cmp(e.b, .oeq, off, middle, ""), odd, ""), "");
    }
    return .{ .a = api.build_select(e.b, far, api.build_f_add(e.b, t, step, ""), t, "") };
}

fn unary(e: *Emitter, name: []const u8, a: *llvm.Value) Val {
    return .{ .a = e.fp(e.call_intrinsic(name, &.{e.api.type_of(a)}, &.{a})) };
}

pub fn checked_result(e: *Emitter, ty: *Type, op: hir.BinOp, lhs: *llvm.Value, rhs: *llvm.Value) Val {
    const sg = signed_int(types.scalar_of(ty.data.optional));
    const name = switch (op) {
        .add => if (sg) "llvm.sadd.with.overflow" else "llvm.uadd.with.overflow",
        .sub => if (sg) "llvm.ssub.with.overflow" else "llvm.usub.with.overflow",
        .mul => if (sg) "llvm.smul.with.overflow" else "llvm.umul.with.overflow",
        else => unreachable,
    };
    const api = e.api;
    const r = e.call_intrinsic(name, &.{api.type_of(lhs)}, &.{ lhs, rhs });
    return optional(
        e, ty, api.build_extract_value(e.b, r, 0, ""), api.build_not(e.b, api.build_extract_value(e.b, r, 1, ""), "")
    );
}

// ?T 的值：成对的就是（值, 有没有）；放在内存里的写进一格临时的（值写第 0 个字段、有没有写第 1 个）
fn optional(e: *Emitter, ot: *Type, val: *llvm.Value, has: *llvm.Value) Val {
    if (e.cat(ot) == .pair) return .{ .a = val, .b = has };
    const slot = e.new_slot(ot, "opt");
    const lt = e.mem_type(ot);
    e.store(e.api.build_struct_gep2(e.b, lt, slot, 0, ""), ot.data.optional, .{ .a = val });
    e.store_part(e.api.build_struct_gep2(e.b, lt, slot, 1, ""), e.has_part(), has);
    return .{ .a = slot };
}

// 函数上要的指令集特性（#clmul 的 128 位要 +pclmul、AES 要 +aes）：加进 target-features
fn add_target_feature(e: *Emitter, feat: []const u8) void {
    const key = "target-features";
    var cur: []const u8 = "";
    if (e.api.get_string_attribute_at_index(e.func.!, fn_index, key.ptr, key.len as u32)) |at| {
        var n: u32 = 0;
        const s = e.api.get_string_attribute_value(at, &n);
        if (s != null) cur = s[0..n];
    }
    if (cur.index_of(feat) != null) return;
    const all = if (cur.len == 0) feat else fmt.alloc_print(e.names.allocator(), $"{cur},{feat}");
    e.api.add_attribute_at_index(
        e.func.!, fn_index, e.api.create_string_attribute(e.ctx, key.ptr, key.len as u32, all.ptr, all.len as u32)
    );
}

const fn_index: u32 = ~(0 as u32); // LLVMAttributeFunctionIndex

fn order(o: Order) llvm.AtomicOrdering {
    return switch (o) {
        .relaxed => .monotonic,
        .acquire => .acquire,
        .release => .release,
        .acq_rel => .acquire_release,
        .seq_cst => .sequentially_consistent,
    };
}

// GPU 的模块里 relaxed 的原子按更强的顺序出（读 acquire、写 release、读改写 acq_rel）：LLVM 23 的 SPIR-V 后端给 relaxed 的
// 也带上存储类的语义位（UniformMemory），Vulkan 不认（VUID-StandaloneSpirv-MemorySemantics-10871）。顺序更强，结果照样对；
// 临时的（plan.md 记着），后端修了就撤
fn gpu_order(e: *Emitter, o: llvm.AtomicOrdering, strong: llvm.AtomicOrdering) llvm.AtomicOrdering {
    return if (o == .monotonic and e.opts.platform.is_gpu()) strong else o;
}

// GPU 的模块里原子操作的范围是整个设备（syncscope("device")）：不写时是系统范围，SPIR-V 里是 CrossDevice，Vulkan 不认
fn gpu_scope(e: *Emitter, inst: *llvm.Value) void {
    if (!e.opts.platform.is_gpu()) return;
    const name = if (e.opts.platform.arch == .amdgcn) "agent" else "device"; // 整张卡：SPIR-V 叫 device、AMDGPU 叫 agent
    e.api.set_atomic_sync_scope_id(inst, e.api.get_sync_scope_id(e.ctx, name.ptr, name.len));
}

fn atomic_access(e: *Emitter, inst: *llvm.Value, al: u32, vol: bool) void {
    e.api.set_alignment(inst, al);
    if (vol) e.api.set_volatile(inst, 1);
    gpu_scope(e, inst);
}

// bool 在内存中只能是 0 或 1。按整个字节做 NAND 会把高七位置 1，使后续比较交换失败。
// 与真做 NAND 等于翻转，与假做 NAND 等于置真。两条路径各执行一次原子读改写。
fn bool_nand(
    e: *Emitter, p: *llvm.Value, rhs: *llvm.Value, mt: *llvm.Type, o: llvm.AtomicOrdering, vol: bool
) *llvm.Value {
    const flip = e.new_block("nand.flip");
    const set = e.new_block("nand.set");
    const done = e.new_block("nand.done");
    const one = e.api.const_int(mt, 1, 0);
    _ = e.cond_br(rhs, flip, set);
    e.at_end(flip);
    const a = e.api.build_atomic_rmw(e.b, .xor, p, one, o, 0);
    atomic_access(e, a, 1, vol);
    e.br(done);
    e.at_end(set);
    const b = e.api.build_atomic_rmw(e.b, .xchg, p, one, o, 0);
    atomic_access(e, b, 1, vol);
    e.br(done);
    e.at_end(done);
    return e.phi(mt, &.{ a, b }, &.{ flip, set });
}

// 存储表示、对齐检查、平台范围与弱比较交换语义。
pub fn emit_atomic(e: *Emitter, span: Span, result: *Type, ptr: ?*Type, op: hir.AtomicOp, v: []const Val) Val {
    const api = e.api;
    if (op == .fence) {
        gpu_scope(e, api.build_fence(e.b, order(op.fence), 0, ""));
        return .{};
    }
    if (op == .spin_hint) { // x86 的 pause；aarch64 用 isb sy（同 Rust 的 spin_loop：yield 在很多核上什么都不做）
        switch (e.opts.platform.arch) {
            .x86_64, .i686 => _ = e.call_intrinsic("llvm.x86.sse2.pause", &.{}, &.{}),
            .aarch64 => _ = e.call_intrinsic("llvm.aarch64.isb", &.{}, &.{e.i32_const(15)}),
            .armv7, .thumbv6m, .thumbv7m, .thumbv7em, .thumbv8m => _ = e.call_intrinsic(
                "llvm.arm.hint",
                &.{},
                &.{e.i32_const(1)}
            ), // yield（ARMv6K、ARMv6-M 起；同 Rust 的 spin_loop）
            .riscv64, .loongarch64, .powerpc64le, .s390x, .mips64el, .wasm32, .wasm64, .spirv, .amdgcn => {}, // wasm、GPU 没有让出的指令；pause 是 Zihintpause，不在 RV64GC 里；LoongArch、PowerPC、s390x、MIPS 不发：什么都不发
        }
        return .{};
    }
    const t = ptr.!.data.pointer.elem;
    const vol = ptr.!.data.pointer.is_volatile;
    const mt = e.mem_type(t);
    const vt = e.value_type(t);
    const al = e.size_of(t) as u32;
    const p = v[0].a.!;
    // 比类型本身的对齐大的（s390x 上的 u128 照 C 按 8 对齐，CDSG 要 16）：地址不对齐时 CPU 报的是非法指令，debug 档先查、说清楚
    if (e.opts.checks and e.align_of(t) < al) {
        const low = api.build_and(
            e.b, api.build_ptr_to_int(e.b, p, e.usize_t(), ""), api.const_int(e.usize_t(), al - 1, 0), ""
        );
        e.require(api.build_i_cmp(e.b, .eq, low, api.const_int(e.usize_t(), 0, 0), ""), || => {
            e.panic(
                fmt.alloc_print(
                    e.names.allocator(),
                    $"atomic operation on a {al}-byte value at an address that isn't {al}-byte aligned (put the field under @align({al}))"
                ),
                span
            );
        });
    }
    const ir = types.int_repr(t);
    const sg = ir != null and ir.data.int.is_signed;
    switch (op) {
        .load => |o| {
            const l = api.build_load2(e.b, mt, p, "");
            api.set_ordering(l, gpu_order(e, order(o), .acquire));
            atomic_access(e, l, al, vol);
            return .{ .a = from_mem(e, l, mt, vt) };
        },
        .store => |o| {
            const s = api.build_store(e.b, to_mem(e, v[1].a.!, mt, sg), p);
            api.set_ordering(s, gpu_order(e, order(o), .release));
            atomic_access(e, s, al, vol);
            return .{};
        },
        .rmw => |m| {
            const fl = t.data == .float;
            const o = gpu_order(e, order(m.order), .acquire_release);
            if (m.op == .nand and t.data == .bool_) {
                return .{ .a = from_mem(e, bool_nand(e, p, v[1].a.!, mt, o, vol), mt, vt) };
            }
            const kind: llvm.AtomicRmwBinOp = switch (m.op) {
                .add => if (fl) .f_add else .add,
                .sub => if (fl) .f_sub else .sub,
                .and_ => .and_,
                .or_ => .or_,
                .xor => .xor,
                .nand => .nand,
                .min => if (fl) .f_min else if (sg) .min else .u_min,
                .max => if (fl) .f_max else if (sg) .max else .u_max,
                .xchg => .xchg,
            };
            const r = api.build_atomic_rmw(e.b, kind, p, to_mem(e, v[1].a.!, mt, sg), o, 0);
            atomic_access(e, r, al, vol);
            return .{ .a = from_mem(e, r, mt, vt) };
        },
        .cmpxchg => |cx| {
            const c = api.build_atomic_cmp_xchg(e.b, p, to_mem(e, v[1].a.!, mt, sg), to_mem(e, v[2].a.!, mt, sg),
                gpu_order(e, order(cx.success), .acquire_release), gpu_order(e, order(cx.failure), .acquire), 0);
            api.set_weak(c, if (cx.weak) 1 else 0);
            atomic_access(e, c, al, vol);
            const old = from_mem(e, api.build_extract_value(e.b, c, 0, ""), mt, vt);
            const failed = api.build_not(e.b, api.build_extract_value(e.b, c, 1, ""), "");
            if (result.data.optional.data == .pointer)
                return .{ .a = api.build_select(e.b, failed, old, api.const_null(api.type_of(old)), "") };
            return optional(e, result, old, failed);
        },
        .spin_hint, .fence => unreachable,
    }
}

fn to_mem(e: *Emitter, a: *llvm.Value, mt: *llvm.Type, sg: bool) *llvm.Value {
    if (e.api.type_of(a) == mt) return a;
    return if (sg) e.api.build_s_ext(e.b, a, mt, "") else e.api.build_z_ext(e.b, a, mt, "");
}

fn from_mem(e: *Emitter, m: *llvm.Value, mt: *llvm.Type, vt: *llvm.Type) *llvm.Value {
    return if (mt == vt) m else e.api.build_trunc(e.b, m, vt, "");
}

// #cpu_supports("avx2")：compiler-rt / libgcc 启动时填的 __cpu_model.features[0] 和 __cpu_features2[0..3]（同 clang 的 __builtin_cpu_supports）
pub fn cpu_supports(e: *Emitter, feature: []const u8) *llvm.Value {
    if (!e.opts.platform.is_x86() and e.opts.platform.arch != .aarch64) return e.bool_const(false); // 还没问 riscv_hwprobe / LoongArch 的 HWCAP（移植中）：基线以外的当没有
    if (e.opts.platform.arch == .aarch64) { // aarch64：问运行时（Linux / 安卓读 AT_HWCAP，macOS 问 sysctl；std/sys/cpu.bsl 的 bs_cpu_has_arm）
        const id = arm_feature_index(feature) ?? return e.bool_const(false);
        const i32_t = e.int_t(32);
        const f = e.runtime("bs_cpu_has_arm", i32_t, &.{i32_t}, false);
        const r = e.call_rt(f, &.{e.i32_const(id)});
        return e.api.build_i_cmp(e.b, .ne, r, e.i32_const(0), "");
    }
    const bit = cpu_feature_bit(feature);
    if (bit == null) return e.bool_const(false); // 检查时认过名字
    const word = bit / 32;
    const mask = e.i32_const((1 as u32) << ((bit % 32) as u5));
    const i32_t = e.int_t(32);
    var addr: *llvm.Value = undefined;
    if (word == 0) {
        var fs = [_]?*llvm.Type{ i32_t, i32_t, i32_t, e.api.array_type2(i32_t, 1) }; // vendor、type、subtype、features[1]
        const st = e.api.struct_type_in_context(e.ctx, &fs, 4, 0);
        var idx = [_]?*llvm.Value{ e.i32_const(0), e.i32_const(3), e.i32_const(0) };
        addr = e.api.build_in_bounds_gep2(e.b, st, extern_global(e, st, "__cpu_model"), &idx, 3, "");
    } else {
        const at = e.api.array_type2(i32_t, 3);
        var idx = [_]?*llvm.Value{ e.i32_const(0), e.i32_const(word - 1) };
        addr = e.api.build_in_bounds_gep2(e.b, at, extern_global(e, at, "__cpu_features2"), &idx, 2, "");
    }
    const f = e.api.build_load2(e.b, i32_t, addr, "");
    e.api.set_alignment(f, 4);
    return e.api.build_i_cmp(e.b, .eq, e.api.build_and(e.b, f, mask, ""), mask, "");
}

fn extern_global(e: *Emitter, t: *llvm.Type, name: []const u8) *llvm.Value {
    if (e.api.get_named_global(e.m, e.z(name))) |g| return g;
    return e.api.add_global(e.m, t, e.z(name));
}

// ---------------------------------------------------------------- 向量 / 矩阵（C++ check/vectors.cpp 查的那些）

fn vector_op(e: *Emitter, c: Call, v: []Val) Val {
    const api = e.api;
    switch (c.op) {
        .splat => return .{ .a = e.splat(v[0].a.!, c.ty.data.vector.len) },
        .vec_load, .vec_store => return load_store(e, c, v),
        .masked_load, .masked_store, .gather, .scatter => return masked(e, c, v),
        .shuffle => {
            const ms = mem.alloc(e.names.allocator(), ?*llvm.Value, c.mask.len);
            for l, i in c.mask, [0..) { ms[i] = e.i32_const(l); }
            const a = v[0].a.!;
            const b = if (c.args.len == 2) v[1].a.! else api.get_poison(api.type_of(a));
            return .{ .a = api.build_shuffle_vector(e.b, a, b, api.const_vector(ms.ptr, ms.len as u32), "") };
        },
        .select => return .{ .a = api.build_select(e.b, v[0].a, v[1].a, v[2].a, "") },
        .bitmask => { // <N x i1> 直接 bitcast 成 iN（x86 上选成 movemsk）；大端上 bitcast 把第 0 个分量放在最高位：先倒过来，第 i 个分量总是第 i 位
            const n = c.args[0].data.vector.len;
            var m = v[0].a.!;
            if (e.opts.platform.big_endian()) {
                const ms = mem.alloc(e.names.allocator(), ?*llvm.Value, n);
                for k in [0..n) { ms[k] = e.i32_const((n - 1 - k) as u32); }
                m = api.build_shuffle_vector(
                    e.b, m, api.get_undef(api.type_of(m)), api.const_vector(ms.ptr, n as u32), ""
                );
            }
            // wasm 的 simd128 一次最多 16 个分量（i8x16.bitmask）：更宽的自己按 16 个一段 bitcast 再拼。LLVM 23 的 wasm 后端低优化级别
            // （debug 档的 codegen .less）把 <32 x i1> 拆成两半时拼反了（高低 16 位对调；O2 对），这样也不靠它怎么拆
            if (e.opts.platform.is_wasm() and n > 16) {
                const wide = e.int_t(n);
                var out = api.const_int(wide, 0, 0);
                var at: u32 = 0;
                while (at < n) : (at += 16) {
                    const len: u32 = #min(16, n - at);
                    const ms = mem.alloc(e.names.allocator(), ?*llvm.Value, len);
                    for k in [0..len) { ms[k] = e.i32_const(at + k as u32); }
                    const part = api.build_shuffle_vector(
                        e.b, m, api.get_poison(api.type_of(m)), api.const_vector(ms.ptr, len), ""
                    );
                    const bits = api.build_z_ext(e.b, api.build_bit_cast(e.b, part, e.int_t(len), ""), wide, "");
                    out = api.build_or(e.b, out, api.build_shl(e.b, bits, api.const_int(wide, at, 0), ""), "");
                }
                return .{ .a = out };
            }
            return .{ .a = api.build_bit_cast(e.b, m, e.int_t(n), "") };
        },
        .transpose => {
            // R × C → C × R：结果的第 r * C + c 个（按列主序是第 c 行第 r 列）取原来的第 c * R + r 个
            const mt = c.args[0].data.vector;
            const cols = mt.len / mt.rows;
            const ms = mem.alloc(e.names.allocator(), ?*llvm.Value, mt.len);
            for r in [0..mt.rows) {
                for col in [0..cols) { ms[r * cols + col] = e.i32_const((col * mt.rows + r) as u32); }
            }
            return .{ .a = api.build_shuffle_vector(
                e.b, v[0].a, api.get_poison(api.type_of(v[0].a)), api.const_vector(ms.ptr, mt.len), ""
            ) };
        },
        .mat_mul => {
            const va = c.args[0].data.vector;
            const vb = c.args[1].data.vector;
            const r = if (va.rows > 0) va.rows else 1;
            const k = if (va.rows > 0) va.len / va.rows else va.len;
            const cols = if (vb.rows > 0) vb.len / vb.rows else 1;
            const ma = v[0].a.!;
            const mb = v[1].a.!;
            if (ops.soft_bf16(e, ma))
                return .{ .a = ops.narrow_bf16(
                    e, mat_multiply(e, ops.widen_bf16(e, ma), ops.widen_bf16(e, mb), r, k, cols, true),
                    e.value_type(c.ty)
                ) };
            return .{ .a = mat_multiply(e, ma, mb, r, k, cols, va.elem.data == .float) };
        },
        else => {},
    }
    // #reduce_*：llvm.vector.reduce.*；浮点的加、乘不保证顺序（reassoc，按树形合并），min / max 同 #min：有 NaN 时取不是 NaN 的
    const et = c.args[0].data.vector.elem;
    const soft = ops.soft_bf16(e, v[0].a.!);
    const a = if (soft) ops.widen_bf16(e, v[0].a.!) else v[0].a.!;
    const vt = api.type_of(a);
    const fl = et.data == .float;
    const sg = signed_int(et);
    if (e.opts.platform.arch == .spirv) return .{ .a = fold(e, c.op, a, fl, sg) };
    if (fl and (c.op == .reduce_add or c.op == .reduce_mul)) {
        const st = api.get_element_type(vt).!;
        const start = api.const_real(st, if (c.op == .reduce_add) -0.0 else 1.0);
        const r = e.call_intrinsic(
            if (c.op == .reduce_add) "llvm.vector.reduce.fadd" else "llvm.vector.reduce.fmul",
            &.{vt},
            &.{ start, a }
        );
        api.set_fast_math_flags(r, allow_reassoc);
        return .{ .a = if (soft) ops.narrow_bf16(e, r, e.value_type(c.ty)) else r };
    }
    const name = switch (c.op) {
        .reduce_add => "llvm.vector.reduce.add",
        .reduce_mul => "llvm.vector.reduce.mul",
        .reduce_min => if (fl) "llvm.vector.reduce.fmin"
            else if (sg) "llvm.vector.reduce.smin"
            else "llvm.vector.reduce.umin",
        .reduce_max => if (fl) "llvm.vector.reduce.fmax"
            else if (sg) "llvm.vector.reduce.smax"
            else "llvm.vector.reduce.umax",
        .reduce_and => "llvm.vector.reduce.and",
        .reduce_or => "llvm.vector.reduce.or",
        else => "llvm.vector.reduce.xor",
    };
    const r = e.call_intrinsic(name, &.{vt}, &.{a});
    return .{ .a = if (soft) ops.narrow_bf16(e, r, e.value_type(c.ty)) else r };
}

const allow_reassoc: u32 = 1; // LLVMFastMathAllowReassoc

// 着色器里的 #reduce_*：一个个分量合起来。SPIR-V 的后端（LLVM 23）收拾不了 llvm.vector.reduce.*，三个分量的直接崩；着色器的向量最多四个
fn fold(e: *Emitter, op: hir.Intr, v: *llvm.Value, fl: bool, sg: bool) *llvm.Value {
    const api = e.api;
    const st = api.get_element_type(api.type_of(v)).!;
    var all = api.build_extract_element(e.b, v, e.i32_const(0), "");
    for i in [1 as u32 .. api.get_vector_size(api.type_of(v))) {
        const x = api.build_extract_element(e.b, v, e.i32_const(i), "");
        all = switch (op) {
            .reduce_add => if (fl) api.build_f_add(e.b, all, x, "") else api.build_add(e.b, all, x, ""),
            .reduce_mul => if (fl) api.build_f_mul(e.b, all, x, "") else api.build_mul(e.b, all, x, ""),
            .reduce_min => e.call_intrinsic(
                if (fl) "llvm.minnum" else if (sg) "llvm.smin" else "llvm.umin", &.{st}, &.{ all, x }
            ),
            .reduce_max => e.call_intrinsic(
                if (fl) "llvm.maxnum" else if (sg) "llvm.smax" else "llvm.umax", &.{st}, &.{ all, x }
            ),
            .reduce_and => api.build_and(e.b, all, x, ""),
            .reduce_or => api.build_or(e.b, all, x, ""),
            else => api.build_xor(e.b, all, x, "")
        };
    }
    return all;
}

fn pow2_ceil(n: u64) u32 {
    var p: u64 = 1;
    while (p < n) p *= 2;
    return p as u32;
}

// #load / #store（和 _aligned）：切片 debug 档查长度够不够；按分量的对齐读写（不要求按向量对齐），_aligned 的按向量的大小取 2 的幂
// （debug 档查地址）；.nontemporal 的写标 !nontemporal；矩阵带步长的走 strided
fn load_store(e: *Emitter, c: Call, v: []Val) Val {
    const api = e.api;
    const load = c.op == .vec_load;
    const vt = if (load) c.ty else c.args[1];
    const vi = vt.data.vector;
    const at: usize = if (load) 1 else 2; // 标志在这一格（常量：1 aligned、2 nontemporal），后面可能跟着矩阵的 stride
    const flags = c.int(at);
    const aligned = flags & 1 != 0;
    const p = v[0].a.!;
    if (c.args.len > at + 1) return strided(e, c, vt, v, v[at + 1].a.!, load, aligned);
    if (c.args[0].data == .slice and e.opts.checks) {
        e.require(api.build_i_cmp(e.b, .uge, v[0].b, e.usize_const(vi.len), ""), || => {
            e.panic(
                if (load) "#load: the slice is shorter than the vector"
                    else "#store: the slice is shorter than the vector",
                c.span
            );
        });
    }
    const al = if (aligned) pow2_ceil(e.size_of(vi.elem) * vi.len) else e.align_of(vi.elem);
    if (aligned)
        check_aligned(e, p, al, "the address isn't aligned for the vector (#load_aligned / #store_aligned)", c.span);
    if (load) return .{ .a = e.load_vector(p, vt, al) };
    e.store_vector(p, vt, v[1].a.!, al);
    if (flags & 2 != 0) { // .nontemporal
        const st = api.get_last_instruction(api.get_insert_block(e.b)).!;
        var nodes = [_]?*llvm.Metadata{api.value_as_metadata(e.i32_const(1))};
        const md = api.md_node_in_context2(e.ctx, &nodes, 1);
        api.set_metadata(st, api.get_md_kind_id_in_context(e.ctx, "nontemporal", 11), api.metadata_as_value(e.ctx, md));
    }
    return .{};
}

// debug 档查 p 按 al 对齐
fn check_aligned(e: *Emitter, p: *llvm.Value, al: u32, msg: []const u8, at: Span) void {
    if (!e.opts.checks) return;
    const api = e.api;
    const low = api.build_and(e.b, api.build_ptr_to_int(e.b, p, e.usize_t(), ""), e.usize_const(al - 1), "");
    e.require(api.build_i_cmp(e.b, .eq, low, e.usize_const(0), ""), || => {
        e.panic(msg, at);
    });
}

// 矩阵带步长的读写：一列 rows 个连着、列和列隔 stride 个分量。经一块按列主序连着放的临时内存逐列拷（SROA 会把它折掉）；
// debug 档查 stride ≥ rows、切片够长（最后一列的末尾），_aligned 的查每一列的起点按列对齐
fn strided(e: *Emitter, c: Call, vt: *Type, v: []Val, stride: *llvm.Value, load: bool, aligned: bool) Val {
    const api = e.api;
    const vi = vt.data.vector;
    const rows: u64 = vi.rows;
    const cols: u64 = vi.len / vi.rows;
    const es = e.size_of(vi.elem);
    const p = v[0].a.!;
    if (e.opts.checks) {
        e.require(api.build_i_cmp(e.b, .uge, stride, e.usize_const(rows), ""), || => {
            e.panic("#load / #store: the stride is shorter than a column", c.span);
        });
        if (c.args[0].data == .slice) {
            const need = api.build_add(
                e.b, api.build_mul(e.b, stride, e.usize_const(cols - 1), ""), e.usize_const(rows), ""
            );
            e.require(api.build_i_cmp(e.b, .uge, v[0].b, need, ""), || => {
                e.panic(
                    if (load) "#load: the slice is shorter than the strided matrix"
                        else "#store: the slice is shorter than the strided matrix",
                    c.span
                );
            });
        }
    }
    const col_al = if (aligned) pow2_ceil(es * rows) else e.align_of(vi.elem);
    const et = e.mem_type(vi.elem);
    const tmp = e.new_slot(vt, "strided");
    if (!load) e.store_vector(tmp, vt, v[1].a.!, e.align_of(vt));
    for j in [0..cols) {
        var ci = [_]?*llvm.Value{api.build_mul(e.b, stride, e.usize_const(j), "")};
        const col = api.build_in_bounds_gep2(e.b, et, p, &ci, 1, "");
        var pi = [_]?*llvm.Value{e.usize_const(j * rows)};
        const contiguous = api.build_in_bounds_gep2(e.b, et, tmp, &pi, 1, "");
        if (aligned)
            check_aligned(
                e, col, col_al, "a column's address isn't aligned (#load_aligned / #store_aligned with a stride)",
                c.span
            );
        const n = e.usize_const(rows * es);
        if (load) _ = api.build_mem_cpy(e.b, contiguous, e.align_of(vi.elem), col, col_al, n)
        else _ = api.build_mem_cpy(e.b, col, col_al, contiguous, e.align_of(vi.elem), n);
    }
    if (load) return .{ .a = e.load_vector(tmp, vt, e.align_of(vt)) };
    return .{};
}

// #masked_load / #masked_store / #gather / #scatter：LLVM 23 的 llvm.masked.* 不带对齐的参数，对齐标在指针参数的 align 上
fn masked(e: *Emitter, c: Call, v: []Val) Val {
    const api = e.api;
    const load = c.op == .masked_load or c.op == .gather;
    const scattered = c.op == .gather or c.op == .scatter;
    const vt = if (load) c.ty else c.args[if (scattered) 2 else 1];
    const vi = vt.data.vector;
    const lt = e.value_type(vt);
    const et = e.mem_type(vi.elem); // 检查时只收内存和值一样的分量（不用截 / 扩）
    // {内存, mask, 补} / {内存, 下标, mask, 补} / {内存, v, mask} / {内存, 下标, v, mask}
    const p = v[0].a.!;
    const mask = v[(if (scattered) 1 else 0) + (if (load) 1 else 2)].a.!;
    const al = e.align_of(vi.elem);
    var ptrs: ?*llvm.Value = null; // 散着的：每个分量的地址
    var lanes: ?*llvm.Value = null; // 散着的：下标（usize：和切片的长度比）
    if (scattered) {
        const ie = c.args[1].data.vector.elem.data.int;
        lanes = api.build_int_cast2(e.b, v[1].a, api.vector_type(e.usize_t(), vi.len), if (ie.is_signed) 1 else 0, "");
        var idx = [_]?*llvm.Value{lanes};
        ptrs = api.build_gep2(e.b, et, p, &idx, 1, "");
    }
    // 切片：debug 档查 mask 是的分量没越界（连着的看分量的编号、散着的看下标；负的下标当无符号数也越界）
    if (c.args[0].data == .slice and e.opts.checks) {
        const at = lanes ?? iota(e, vi.len);
        const oob = api.build_i_cmp(e.b, .uge, at, e.splat(v[0].b.!, vi.len), "");
        const bad = e.call_intrinsic("llvm.vector.reduce.or", &.{api.type_of(oob)}, &.{api.build_and(
            e.b, oob, mask, ""
        )});
        e.require(api.build_not(e.b, bad, ""), || => {
            e.panic(
                if (load) "#masked_load / #gather: an enabled element is past the end of the slice"
                    else "#masked_store / #scatter: an enabled element is past the end of the slice",
                c.span
            );
        });
    }
    const pt = e.ptr_t();
    const vpt = api.vector_type(pt, vi.len);
    switch (c.op) {
        .masked_load => return .{ .a = with_align(
            e,
            e.call_intrinsic("llvm.masked.load", &.{ lt, pt }, &.{ p, mask, v[2].a }),
            0,
            al
        ) },
        .masked_store => _ = with_align(
            e,
            e.call_intrinsic("llvm.masked.store", &.{ lt, pt }, &.{ v[1].a, p, mask }),
            1,
            al
        ),
        .gather => return .{ .a = with_align(
            e,
            e.call_intrinsic("llvm.masked.gather", &.{ lt, vpt }, &.{ ptrs, mask, v[3].a }),
            0,
            al
        ) },
        else => _ = with_align(
            e,
            e.call_intrinsic("llvm.masked.scatter", &.{ lt, vpt }, &.{ v[2].a, ptrs, mask }),
            1,
            al
        ),
    }
    return .{};
}

// 调用的第 k 个参数（从 0 数）标 align(al)
fn with_align(e: *Emitter, call: *llvm.Value, k: u32, al: u32) *llvm.Value {
    const kind = e.api.get_enum_attribute_kind_for_name("align", 5);
    e.api.add_call_site_attribute(call, k + 1, e.api.create_enum_attribute(e.ctx, kind, al));
    return call;
}

// <0, 1, …, n-1>（i64）
fn iota(e: *Emitter, n: u32) *llvm.Value {
    const xs = mem.alloc(e.names.allocator(), ?*llvm.Value, n);
    for *p, i in xs, [0..) { p.* = e.usize_const(i); }
    return e.api.const_vector(xs.ptr, n);
}

// 矩阵乘（按列主序）：R × K 乘 K × C，结果的第 j 列 = Σ A 的第 k 列 × B[k, j]（广播），浮点用 fmuladd 累加、整数回绕。
// 同 LLVM 的 LowerMatrixIntrinsics 的拆法（那个 pass 只在全局的 -enable-matrix 开着时进流水线，直接拆开 O0 / O2 一样）；
// 向量当一列（C = 1）或一行（R = 1）；各列最后按分量拼起来（优化器折成 shufflevector）
fn mat_multiply(e: *Emitter, a: *llvm.Value, b: *llvm.Value, r: u32, k: u32, c: u32, fl: bool) *llvm.Value {
    const api = e.api;
    var out = api.get_poison(api.vector_type(api.get_element_type(api.type_of(a)).!, r * c));
    for j in [0..c) {
        var acc: ?*llvm.Value = null;
        for q in [0..k) {
            const aq = column(e, a, r, q as u32);
            const bqj = e.splat(api.build_extract_element(e.b, b, e.i32_const((j * k + q) as u32), ""), r);
            if (acc) |s| {
                acc = if (fl) e.call_intrinsic("llvm.fmuladd", &.{api.type_of(aq)}, &.{ aq, bqj, s })
                    else api.build_add(e.b, api.build_mul(e.b, aq, bqj, ""), s, "");
            } else {
                acc = if (fl) api.build_f_mul(e.b, aq, bqj, "") else api.build_mul(e.b, aq, bqj, "");
            }
        }
        for i in [0..r) {
            out = api.build_insert_element(
                e.b, out, api.build_extract_element(e.b, acc, e.i32_const(i as u32), ""),
                e.i32_const((j * r + i) as u32), ""
            );
        }
    }
    return out;
}

// 按列主序的 m 的第 j 列（rows 个分量）
fn column(e: *Emitter, m: *llvm.Value, rows: u32, j: u32) *llvm.Value {
    const ms = mem.alloc(e.names.allocator(), ?*llvm.Value, rows);
    for *p, i in ms, [0..) { p.* = e.i32_const(j * rows + i as u32); }
    return e.api.build_shuffle_vector(e.b, m, e.api.get_poison(e.api.type_of(m)), e.api.const_vector(ms.ptr, rows), "");
}

// aarch64 上照 AES-NI 的意思拼：AESE(s, k) 是 ShiftRows(SubBytes(s ^ k))、AESMC 是 MixColumns（AESD / AESIMC 是逆的），
// 所以 aesenc(s, k) = AESMC(AESE(s, 0)) ^ k、aesenclast = AESE(s, 0) ^ k；aeskeygenassist 没有对应的指令：
// 四列放同一个字时 ShiftRows 不动它，AESE(dup(X), 0) 的第 0 个字就是 SubWord(X)，RotWord（右转 8 位）和轮常数另外算
fn arm_aes(e: *Emitter, op: hir.Intr, s: *llvm.Value, k: ?*llvm.Value) *llvm.Value {
    const api = e.api;
    const v16 = api.vector_type(e.int_t(8), 16);
    const v4 = api.vector_type(e.int_t(32), 4);
    const v2 = api.vector_type(e.int_t(64), 2);
    const zero = api.const_null(v16);
    const bytes = api.build_bit_cast(e.b, s, v16, "");
    switch (op) {
        .aes_round, .aes_last_round => {
            var r = e.call_intrinsic("llvm.aarch64.crypto.aese", &.{}, &.{ bytes, zero });
            if (op == .aes_round) r = e.call_intrinsic("llvm.aarch64.crypto.aesmc", &.{}, &.{r});
            return api.build_xor(e.b, api.build_bit_cast(e.b, r, v2, ""), k.!, "");
        },
        .aes_inv_round, .aes_inv_last_round => {
            var r = e.call_intrinsic("llvm.aarch64.crypto.aesd", &.{}, &.{ bytes, zero });
            if (op == .aes_inv_round) r = e.call_intrinsic("llvm.aarch64.crypto.aesimc", &.{}, &.{r});
            return api.build_xor(e.b, api.build_bit_cast(e.b, r, v2, ""), k.!, "");
        },
        .aes_inv_mix => return api.build_bit_cast(
            e.b,
            e.call_intrinsic("llvm.aarch64.crypto.aesimc", &.{}, &.{bytes}),
            v2,
            ""
        ),
        else => { // aes_keygen_assist：[SubWord(X1), RotWord(SubWord(X1)) ^ rcon, SubWord(X3), RotWord(SubWord(X3)) ^ rcon]
            const words = api.build_bit_cast(e.b, s, v4, "");
            const rcon = api.build_z_ext(e.b, k.!, e.int_t(32), "");
            var out = api.get_undef(v4);
            for lane, i in ([_]u32{ 1, 3 }), [0..) {
                var mask = [_]?*llvm.Value{
                    e.i32_const(lane), e.i32_const(lane), e.i32_const(lane), e.i32_const(lane)
                };
                const dup = api.build_shuffle_vector(e.b, words, api.get_undef(v4), api.const_vector(&mask, 4), "");
                const sub = e.call_intrinsic("llvm.aarch64.crypto.aese", &.{}, &.{
                    api.build_bit_cast(e.b, dup, v16, ""), zero
                });
                const sw = api.build_extract_element(e.b, api.build_bit_cast(e.b, sub, v4, ""), e.i32_const(0), "");
                const rot = e.call_intrinsic("llvm.fshr", &.{e.int_t(32)}, &.{ sw, sw, e.i32_const(8) });
                out = api.build_insert_element(e.b, out, sw, e.i32_const((2 * i) as u32), "");
                out = api.build_insert_element(
                    e.b, out, api.build_xor(e.b, rot, rcon, ""), e.i32_const((2 * i + 1) as u32), ""
                );
            }
            return api.build_bit_cast(e.b, out, v2, "");
        },
    }
}

// AMD 的 GPU 的线程号（同 HIP 的 threadIdx / blockIdx / blockDim / gridDim）：组里的是 workitem.id、组的是 workgroup.id；
// 组的大小、整个网格的大小在 HSA 的派发包里（hsa_kernel_dispatch_packet_t：workgroup_size_x 在 4（u16 三个）、grid_size_x 在 12（u32 三个））。
// 全局的 = 组号 * 组的大小 + 组里的；组数 = 网格（总线程数）/ 组的大小（向上取整）
fn amd_ids(e: *Emitter, op: hir.Intr) *llvm.Value {
    const api = e.api;
    const axes = [_][]const u8{ "x", "y", "z" };
    var vec = api.get_poison(api.vector_type(e.int_t(32), 3));
    const packet = if (op == .gpu_local_id) null else e.call_intrinsic("llvm.amdgcn.dispatch.ptr", &.{}, &.{});
    for d in [0..3) {
        const local = e.call_intrinsic(
            fmt.alloc_print(e.names.allocator(), $"llvm.amdgcn.workitem.id.{axes[d]}"),
            &.{},
            &.{}
        );
        const group = e.call_intrinsic(
            fmt.alloc_print(e.names.allocator(), $"llvm.amdgcn.workgroup.id.{axes[d]}"),
            &.{},
            &.{}
        );
        var v = local;
        if (packet) |p| {
            const size_at = api.build_gep2(
                e.b,
                e.int_t(8),
                p,
                &[_]?*llvm.Value{e.i32_const((4 + 2 * d) as u32)},
                1,
                ""
            );
            const size = api.build_z_ext(e.b, api.build_load2(e.b, e.int_t(16), size_at, ""), e.int_t(32), "");
            v = switch (op) {
                .gpu_global_id => api.build_add(e.b, api.build_mul(e.b, group, size, ""), local, ""),
                .gpu_group_id => group,
                else => amd_groups(e, p, size, d),
            };
        }
        vec = api.build_insert_element(e.b, vec, v, e.i32_const(d as u32), "");
    }
    return vec;
}

// 第 d 维的组数：网格（总线程数，派发包的 grid_size 在 12 起）/ 组的大小，向上取整
fn amd_groups(e: *Emitter, packet: *llvm.Value, size: *llvm.Value, d: usize) *llvm.Value {
    const api = e.api;
    const grid_at = api.build_gep2(e.b, e.int_t(8), packet, &[_]?*llvm.Value{e.i32_const((12 + 4 * d) as u32)}, 1, "");
    const grid = api.build_load2(e.b, e.int_t(32), grid_at, "");
    return api.build_u_div(e.b, api.build_add(e.b, grid, api.build_sub(e.b, size, e.i32_const(1), ""), ""), size, "");
}

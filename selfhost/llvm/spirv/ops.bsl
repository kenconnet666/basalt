// SPIR-V 的后端（LLVM 23）没有的运算，优化完、出代码之前换成它有的（target.structure 调）。不在 intrinsics.bsl、ops.bsl 生成的时候就
// 换：优化器自己也会认出这些来——if (a > b) a - b else 0 变成 usub.sat、x == x 变成 fcmp ord——所以只有放在它后面才都管得到。
// 后端碰到不认的是整个进程报 LLVM ERROR 停掉（饱和运算、前导零、copysign），或者出一个 Vulkan 不收的模块（OpOrdered 要 Kernel 的能力）。
// 上游主干（2026-12-29 看的）：前导零、copysign、OpOrdered 有了，饱和运算只有 OpenCL 的，有符号乘的溢出还是错的，换着类型的标量读写没看。
// 结果和处理器上一样，由 tools/check/gpu_same.py 拿显卡和处理器对着算，撞出来过的那些守在 tests/cases/run/gpu_numbers。
import std.core.c;
import std.core.mem;
import std.heap;
import basalt.llvm.llvm;
import basalt.llvm.emit.{fast_math_contract};
import .pointers;

/// 代替 NoContraction 的那个装饰：Invariant
pub const stand_in: u32 = 18;

pub fn lower(api: *const llvm.Api, m: *llvm.Module) void {
    const b = api.create_builder_in_context(api.get_module_context(m));
    defer api.dispose_builder(b);
    var arena = mem.Arena.init(heap.gpa());
    defer arena.deinit();
    pointers.settle(api, m, b, arena.allocator());
    const lo = Lowering{ .api = api, .m = m, .b = b };
    for bodies in [_]bool{ false, true } { // 先换调的内建，再走函数体：换出来的指令也要照函数体的规矩看一遍
        var f = api.get_first_function(m);
        while (f) |fun| {
            f = api.get_next_function(fun);
            const defined = api.get_first_basic_block(fun) != null;
            if (bodies and defined) lo.body(fun) else if (!bodies and !defined) lo.calls(fun);
        }
    }
}

const Lowering = struct {
    api: *const llvm.Api,
    m: *llvm.Module,
    b: *llvm.Builder,

    // 一个函数体里：switch 的条件放宽、问是不是 NaN 的比较换掉
    fn body(self: *const Lowering, f: *llvm.Value) void {
        const api = self.api;
        const wide = api.int32_type_in_context(api.get_module_context(self.m));
        var block = api.get_first_basic_block(f);
        while (block != null) {
            widen_switch(api, self.b, wide, api.get_basic_block_terminator(block));
            var at = api.get_first_instruction(block);
            while (at) |x| {
                at = api.get_next_instruction(x);
                switch (api.get_instruction_opcode(x)) {
                    .f_cmp => self.nan_test(x),
                    .f_add, .f_sub, .f_mul, .f_div => self.exact(x),
                    else => {},
                }
            }
            block = api.get_next_basic_block(block);
        }
    }

    // 没标 contract 的（emit.fp）加上 NoContraction：不然显卡的编译器会把它和旁边的乘加合成一步、换结合的次序。
    // LLVM 的后端看见元数据里写 NoContraction 就跳过（SPIRVUtils.cpp 的 buildOpSpirvDecorations），所以先写成 Invariant
    //（我们从不用它），出了 .spv 以后由 spirv.bsl 的 mark_exact 换过来
    fn exact(self: *const Lowering, x: *llvm.Value) void {
        const api = self.api;
        if (api.get_fast_math_flags(x) & fast_math_contract != 0) return;
        const ctx = api.get_module_context(self.m);
        const at = api.int32_type_in_context(ctx);
        var one = [_]?*llvm.Metadata{api.value_as_metadata(api.const_int(at, stand_in, 0))};
        var all = [_]?*llvm.Metadata{api.md_node_in_context2(ctx, &one, 1)};
        const kind = "spirv.Decorations";
        const node = api.metadata_as_value(ctx, api.md_node_in_context2(ctx, &all, 1));
        api.set_metadata(x, api.get_md_kind_id_in_context(ctx, kind.ptr, kind.len as u32), node);
    }

    // fcmp ord / uno（两边都不是 NaN / 有一边是）：OpOrdered / OpUnordered 只有 Kernel 有，换成 OpIsNan
    fn nan_test(self: *const Lowering, x: *llvm.Value) void {
        const api = self.api;
        const how = api.get_f_cmp_predicate(x);
        if (how != .ord and how != .uno) return;
        api.position_builder_before(self.b, x);
        const l = api.get_operand(x, 0);
        const r = api.get_operand(x, 1);
        const ty = api.type_of(l);
        var nan: ?*llvm.Value = null;
        for v, i in [_]*llvm.Value{ l, r }, [0..) {
            if (i == 1 and v == l or api.is_constant(v) != 0) continue; // 优化器写成 ord x, 0.0：常量那边不是 NaN
            const one = self.call("llvm.spv.isnan", &.{ty}, &.{v});
            nan = if (nan) |n| api.build_or(self.b, n, one, "") else one;
        }
        const any = nan ?? return;
        self.put(x, if (how == .uno) any else api.build_not(self.b, any, ""));
    }

    // 一个声明的内建：后端没有的，把调它的地方一处处换掉
    fn calls(self: *const Lowering, f: *llvm.Value) void {
        const api = self.api;
        const name = c.span(api.get_value_name(f).!);
        const make = (rows.find(|r| => name.starts_with(r.name)) ?? return).make;
        while (api.get_first_use(f)) |u| {
            const x = api.get_user(u);
            api.position_builder_before(self.b, x);
            self.put(x, make(self, x, api.type_of(x)));
        }
        api.delete_function(f);
    }

    fn put(self: *const Lowering, old: *llvm.Value, new: *llvm.Value) void {
        self.api.replace_all_uses_with(old, new);
        self.api.instruction_erase_from_parent(old);
    }

    // —— 饱和运算 ——

    // 无符号加：绕回来了（比 a 小）就是最大的
    fn uadd(self: *const Lowering, x: *llvm.Value, t: *llvm.Type) *llvm.Value {
        const .{ a, b } = self.both(x);
        const sum = self.api.build_add(self.b, a, b, "");
        return self.pick(self.cmp(.ult, sum, a), self.ones(t), sum);
    }

    fn usub(self: *const Lowering, x: *llvm.Value, t: *llvm.Type) *llvm.Value {
        const .{ a, b } = self.both(x);
        return self.pick(self.cmp(.ult, a, b), self.api.const_null(t), self.api.build_sub(self.b, a, b, ""));
    }

    // 有符号加：两边同号、和的符号变了就是溢出，停在 a 那个符号的头上
    fn sadd(self: *const Lowering, x: *llvm.Value, t: *llvm.Type) *llvm.Value {
        const api = self.api;
        const .{ a, b } = self.both(x);
        const sum = api.build_add(self.b, a, b, "");
        const over = api.build_and(self.b, api.build_xor(self.b, a, sum, ""), api.build_xor(self.b, b, sum, ""), "");
        return self.pick(self.cmp(.slt, over, api.const_null(t)), self.edge(a, t), sum);
    }

    fn ssub(self: *const Lowering, x: *llvm.Value, t: *llvm.Type) *llvm.Value {
        const api = self.api;
        const .{ a, b } = self.both(x);
        const less = api.build_sub(self.b, a, b, "");
        const over = api.build_and(self.b, api.build_xor(self.b, a, b, ""), api.build_xor(self.b, a, less, ""), "");
        return self.pick(self.cmp(.slt, over, api.const_null(t)), self.edge(a, t), less);
    }

    // 左移：移回来不是原来的就是丢了东西
    fn ushl(self: *const Lowering, x: *llvm.Value, t: *llvm.Type) *llvm.Value {
        const .{ a, n } = self.both(x);
        const up = self.api.build_shl(self.b, a, n, "");
        return self.pick(self.cmp(.ne, self.api.build_l_shr(self.b, up, n, ""), a), self.ones(t), up);
    }

    fn sshl(self: *const Lowering, x: *llvm.Value, t: *llvm.Type) *llvm.Value {
        const .{ a, n } = self.both(x);
        const up = self.api.build_shl(self.b, a, n, "");
        return self.pick(self.cmp(.ne, self.api.build_a_shr(self.b, up, n, ""), a), self.edge(a, t), up);
    }

    // —— 定点乘（*| 是比例为 0 的）：两倍宽里乘完移回来；要饱和的，出了范围停在头上 ——

    fn umul_fix(self: *const Lowering, x: *llvm.Value, t: *llvm.Type) *llvm.Value {
        return self.mul_fix(x, t, false, false);
    }
    fn smul_fix(self: *const Lowering, x: *llvm.Value, t: *llvm.Type) *llvm.Value {
        return self.mul_fix(x, t, true, false);
    }
    fn umul_fix_sat(self: *const Lowering, x: *llvm.Value, t: *llvm.Type) *llvm.Value {
        return self.mul_fix(x, t, false, true);
    }
    fn smul_fix_sat(self: *const Lowering, x: *llvm.Value, t: *llvm.Type) *llvm.Value {
        return self.mul_fix(x, t, true, true);
    }

    fn mul_fix(self: *const Lowering, x: *llvm.Value, t: *llvm.Type, signed: bool, saturate: bool) *llvm.Value {
        const api = self.api;
        const .{ a, b } = self.both(x);
        const scale = api.const_int_get_z_ext_value(api.get_operand(x, 2));
        if (scale == 0) { // 不用两倍宽的：那要 Int64 的能力
            if (!saturate) return api.build_mul(self.b, a, b, "");
            const .{ r, over } = if (signed) self.signed_product(a, b, t) else self.product(a, b, t);
            return self.pick(over, if (signed) self.edge(api.build_xor(self.b, a, b, ""), t) else self.ones(t), r);
        }
        const wide = self.shaped(t, 2 * self.bits(t));
        const n = self.num(wide, scale);
        const whole = api.build_mul(self.b, self.widen(a, wide, signed), self.widen(b, wide, signed), "");
        const back = if (signed) api.build_a_shr(self.b, whole, n, "") else api.build_l_shr(self.b, whole, n, "");
        const r = api.build_trunc(self.b, back, t, "");
        if (!saturate) return r;
        const top = if (signed) self.edge(api.build_xor(self.b, a, b, ""), t) else self.ones(t);
        return self.pick(self.cmp(.ne, self.widen(r, wide, signed), back), top, r);
    }

    // 积、溢出了没有
    fn product(self: *const Lowering, a: *llvm.Value, b: *llvm.Value, t: *llvm.Type) .{ *llvm.Value, *llvm.Value } {
        const r = self.call("llvm.umul.with.overflow", &.{t}, &.{ a, b });
        return .{ self.api.build_extract_value(self.b, r, 0, ""), self.api.build_extract_value(self.b, r, 1, "") };
    }

    // 有符号的：绝对值当无符号数乘，超过那个符号装得下的就是溢出（后端自己的 smul.with.overflow 拿高半截和 0 比，
    // 积是负的一律当溢出——LLVM 23.1.8 还是这样）
    fn signed_product(
        self: *const Lowering, a: *llvm.Value, b: *llvm.Value, t: *llvm.Type
    ) .{ *llvm.Value, *llvm.Value } {
        const api = self.api;
        const .{ size, wrapped } = self.product(self.magnitude(a, t), self.magnitude(b, t), t);
        const minus = api.build_l_shr(self.b, api.build_xor(self.b, a, b, ""), self.num(t, self.bits(t) - 1), "");
        const most = api.build_add(self.b, api.build_l_shr(self.b, self.ones(t), self.num(t, 1), ""), minus, "");
        return .{ api.build_mul(self.b, a, b, ""), api.build_or(self.b, wrapped, self.cmp(.ugt, size, most), "") };
    }

    fn magnitude(self: *const Lowering, a: *llvm.Value, t: *llvm.Type) *llvm.Value {
        return self.pick(self.cmp(.slt, a, self.api.const_null(t)), self.api.build_neg(self.b, a, ""), a);
    }

    // 给的是 { 积, 溢出了没有 }；接着的 instsimplify 把拆它的 extractvalue 换成里面的值
    fn smul_checked(self: *const Lowering, x: *llvm.Value, both_t: *llvm.Type) *llvm.Value {
        const api = self.api;
        const .{ a, b } = self.both(x);
        const .{ r, over } = self.signed_product(a, b, api.type_of(a));
        return api.build_insert_value(
            self.b, api.build_insert_value(self.b, api.get_poison(both_t), r, 0, ""), over, 1, ""
        );
    }

    // —— 位 ——

    // 前导零、末尾零：GLSL 的 FindUMsb / FindILsb 给最高 / 最低的那个 1 在第几位，没有 1 时是 -1（只有 32 位的，窄的先放宽）
    fn ctlz(self: *const Lowering, x: *llvm.Value, t: *llvm.Type) *llvm.Value {
        const at = self.first_bit("llvm.spv.firstbituhigh", x, t);
        return self.fit(self.api.build_sub(self.b, self.num(self.api.type_of(at), self.bits(t) - 1), at, ""), t);
    }

    fn cttz(self: *const Lowering, x: *llvm.Value, t: *llvm.Type) *llvm.Value {
        const at = self.first_bit("llvm.spv.firstbitlow", x, t);
        const it = self.api.type_of(at);
        return self.fit(self.call("llvm.umin", &.{it}, &.{ at, self.num(it, self.bits(t)) }), t); // -1 当无符号数是最大的
    }

    fn first_bit(self: *const Lowering, name: []const u8, x: *llvm.Value, t: *llvm.Type) *llvm.Value {
        const a = self.api.get_operand(x, 0);
        const v = if (self.bits(t) < 32) self.widen(a, self.shaped(t, 32), false) else a;
        return self.call(name, &.{self.api.type_of(v)}, &.{v});
    }

    // 符号位照第二个、别的照第一个
    fn copysign(self: *const Lowering, x: *llvm.Value, t: *llvm.Type) *llvm.Value {
        const api = self.api;
        const .{ a, b } = self.both(x);
        const width: u32 = switch (api.get_type_kind(self.scalar(t))) {
            .half => 16,
            .float => 32,
            else => 64,
        };
        const it = self.shaped(t, width);
        const top = self.num(it, 1 << (width - 1) as u6);
        const sign = api.build_and(self.b, api.build_bit_cast(self.b, b, it, ""), top, "");
        const rest = api.build_and(self.b, api.build_bit_cast(self.b, a, it, ""), api.build_not(self.b, top, ""), "");
        return api.build_bit_cast(self.b, api.build_or(self.b, rest, sign, ""), t, "");
    }

    // —— 辅助 ——

    fn both(self: *const Lowering, x: *llvm.Value) .{ *llvm.Value, *llvm.Value } {
        return .{ self.api.get_operand(x, 0), self.api.get_operand(x, 1) };
    }

    // a 是负的给最小的数、不是给最大的
    fn edge(self: *const Lowering, a: *llvm.Value, t: *llvm.Type) *llvm.Value {
        const api = self.api;
        const n = self.bits(t);
        const sign = api.build_a_shr(self.b, a, self.num(t, n - 1), ""); // 全 0 或全 1
        return api.build_xor(self.b, sign, api.build_l_shr(self.b, self.ones(t), self.num(t, 1), ""), "");
    }

    fn pick(self: *const Lowering, when: *llvm.Value, a: *llvm.Value, b: *llvm.Value) *llvm.Value {
        return self.api.build_select(self.b, when, a, b, "");
    }

    fn cmp(self: *const Lowering, how: llvm.IntPredicate, a: *llvm.Value, b: *llvm.Value) *llvm.Value {
        return self.api.build_i_cmp(self.b, how, a, b, "");
    }

    fn widen(self: *const Lowering, v: *llvm.Value, to: *llvm.Type, signed: bool) *llvm.Value {
        return if (signed) self.api.build_s_ext(self.b, v, to, "") else self.api.build_z_ext(self.b, v, to, "");
    }

    fn fit(self: *const Lowering, v: *llvm.Value, t: *llvm.Type) *llvm.Value {
        return self.api.build_int_cast2(self.b, v, t, 0, "");
    }

    fn is_vector(self: *const Lowering, t: *llvm.Type) bool { return self.api.get_type_kind(t) == .vector; }

    fn bits(self: *const Lowering, t: *llvm.Type) u32 {
        return self.api.get_int_type_width(self.scalar(t));
    }

    // 向量的是分量的类型
    fn scalar(self: *const Lowering, t: *llvm.Type) *llvm.Type {
        return if (self.is_vector(t)) self.api.get_element_type(t).! else t;
    }

    // width 位的整数，t 是向量时是同样多分量的向量
    fn shaped(self: *const Lowering, t: *llvm.Type, width: u32) *llvm.Type {
        const one = self.api.int_type_in_context(self.api.get_module_context(self.m), width);
        return if (self.is_vector(t)) self.api.vector_type(one, self.api.get_vector_size(t)) else one;
    }

    fn ones(self: *const Lowering, t: *llvm.Type) *llvm.Value { return self.api.const_all_ones(t); }

    // t 的常量 v（向量的每个分量都是）
    fn num(self: *const Lowering, t: *llvm.Type, v: u64) *llvm.Value {
        return self.spread(self.api.const_int(self.scalar(t), v, 0), t);
    }

    // t 是向量时每个分量都放 v（常量的还是常量：build_insert_element 当场折好）
    fn spread(self: *const Lowering, v: *llvm.Value, t: *llvm.Type) *llvm.Value {
        if (!self.is_vector(t)) return v;
        var all: *llvm.Value = self.api.get_poison(t);
        const at = self.api.int32_type_in_context(self.api.get_module_context(self.m));
        for k in [0 as u32 .. self.api.get_vector_size(t)) {
            all = self.api.build_insert_element(self.b, all, v, self.api.const_int(at, k, 0), "");
        }
        return all;
    }

    fn call(self: *const Lowering, name: []const u8, tys: []const ?*llvm.Type, args: []const ?*llvm.Value) *llvm.Value {
        const api = self.api;
        const id = api.lookup_intrinsic_id(name.ptr, name.len);
        const f = api.get_intrinsic_declaration(self.m, id, #const_cast(tys.ptr), tys.len);
        const fty = api.intrinsic_get_type(api.get_module_context(self.m), id, #const_cast(tys.ptr), tys.len);
        return api.build_call2(self.b, fty, f, #const_cast(args.ptr), args.len as u32, "");
    }
};

const Row = struct { name: []const u8, make: *fn (*const Lowering, *llvm.Value, *llvm.Type) *llvm.Value };

const rows = [_]Row{
    .{ .name = "llvm.uadd.sat.", .make = Lowering.uadd },
    .{ .name = "llvm.usub.sat.", .make = Lowering.usub },
    .{ .name = "llvm.sadd.sat.", .make = Lowering.sadd },
    .{ .name = "llvm.ssub.sat.", .make = Lowering.ssub },
    .{ .name = "llvm.ushl.sat.", .make = Lowering.ushl },
    .{ .name = "llvm.sshl.sat.", .make = Lowering.sshl },
    .{ .name = "llvm.umul.fix.sat.", .make = Lowering.umul_fix_sat },
    .{ .name = "llvm.smul.fix.sat.", .make = Lowering.smul_fix_sat },
    .{ .name = "llvm.smul.with.overflow.", .make = Lowering.smul_checked },
    .{ .name = "llvm.umul.fix.", .make = Lowering.umul_fix },
    .{ .name = "llvm.smul.fix.", .make = Lowering.smul_fix },
    .{ .name = "llvm.ctlz.", .make = Lowering.ctlz },
    .{ .name = "llvm.cttz.", .make = Lowering.cttz },
    .{ .name = "llvm.copysign.", .make = Lowering.copysign },
};

// 优化器把 switch 的条件缩成窄的整数（InstCombine：switch (x & 255) 变成 switch (trunc x to i8)；8、16 位它一律当“合适的宽度”，
// 不看目标），接着 lower-switch 出的就是 i8 的比较，着色器的模块于是声明 Int8 的能力——Vulkan 要设备开 shaderInt8 才收。
// 条件是“从 32 位截出来的”放回 32 位：switch (x & 掩码)，各个 case 的值跟着变宽
// 第 0 个去处是默认的，第 1 个起各有一个 case 的值（LLVM 23 里值不在操作数里，经 LLVMGet / SetSwitchCaseValue 读写）
fn widen_switch(api: *const llvm.Api, b: *llvm.Builder, wide: *llvm.Type, end: ?*llvm.Value) void {
    const sw = end ?? return;
    if (api.get_instruction_opcode(sw) != .switch_) return;
    const cond = api.get_operand(sw, 0);
    const width = api.get_int_type_width(api.type_of(cond));
    if (width >= 32 or api.get_instruction_opcode(cond) != .trunc) return;
    const from = api.get_operand(cond, 0);
    if (api.get_int_type_width(api.type_of(from)) != 32) return;
    api.position_builder_before(b, sw);
    const mask = api.const_int(wide, ((1 as u64) << (width as u64)) - 1, 0);
    api.set_operand(sw, 0, api.build_and(b, from, mask, ""));
    const count = api.get_num_successors(sw);
    var i: u32 = 1;
    while (i < count) {
        const value = api.const_int_get_z_ext_value(api.get_switch_case_value(sw, i));
        api.set_switch_case_value(sw, i, api.const_int(wide, value, 0));
        i += 1;
    }
}

//*
C 的调用约定（syntax.md 第 17 节）：extern / export 的函数、*fn 按 C 的约定传参。C++ 版是把签名翻成 C 原型交给进程里的 clang 算；
这里照 clang 的 X86_64ABIInfo（SysV）和 WinX86_64ABIInfo（Win64）用 basalt 写（docs/plan.md 的自举一行，参考 Zig 的 x86_64/abi.zig），
目标是 x86-64-v3（AVX2：256 位的向量放寄存器）。basalt 的类型照 C++ 的 cinterop/abi.cpp 对到 C：切片、接口值、Fn 是两个字段的结构体，
?T 是 { T, u8 }、!T 是 { T, u16 }、联合是 { 标签, union { 各变体 } }；C 里没有的（数组当参数、bool 的向量、矩阵、不是 8 / 16 / 32 / 64 / 128 位的整数）
plan 给 null（*fn 照 basalt 之间的约定，extern / export 记进 Emitter.unsupported）。

分类按 basalt 的类型和 basalt 自己的布局走（types.type_size / field_offset，不问 LLVM）：联合按各变体合并（同 clang 按 C 的字段），
coerce 成什么样照 clang 的 GetINTEGERTypeAtOffset / GetSSETypeAtOffset 在内存的样子（elements：同生成时的 LLVM 类型排的元素和偏移）上找，
出来的是中立的 Coerce；生成时才经 to_llvm 换成 LLVM 的类型。生成：c_call 调 C 的函数、c_thunk 给 C 调的转接函数（export、*fn 取地址）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList};
import basalt.front.hir;
import basalt.front.types;
import .llvm;
import .emit.{Emitter, Val};
import basalt.abi.cconv;
import basalt.abi.cconv.{Scalar, Part, Coerce, Arg, pieces, is_padding};

const Type = types.Type;

// 分类的上下文（不碰 LLVM）：结果放在 names 的分配器里，还没做的情形记进 Emitter.unsupported；自己的后端也用这一份（emit 给 x64 的 Env）
pub fn cx(e: *Emitter) cconv.Cx {
    return .{ .a = e.a, .keep = e.names.allocator(), .platform = e.opts.platform, .cpu = e.opts.cpu, .ctx = e, .on_todo = on_todo };
}

fn on_todo(ctx: *anyopaque, what: []const u8) void {
    (ctx as *Emitter).todo(what);
}

fn size_of(e: *Emitter, t: *const Type) u64 {
    const c = cx(e);
    return cconv.size_of(&c, t);
}

fn align_of(e: *Emitter, t: *const Type) u32 {
    const c = cx(e);
    return cconv.align_of(&c, t);
}

fn scalar_llvm(e: *Emitter, s: Scalar) *llvm.Type {
    return switch (s) {
        .int => |bits| e.int_t(bits),
        .ptr => e.ptr_t(),
        .float => |k| switch (k) {
            .f16 => e.api.half_type_in_context(e.ctx),
            .bf16 => e.api.b_float_type_in_context(e.ctx),
            .f32 => e.api.float_type_in_context(e.ctx),
            .f64 => e.api.double_type_in_context(e.ctx),
            .f80 => e.api.x86_fp80_type_in_context(e.ctx),
            .f128 => e.api.fp128_type_in_context(e.ctx),
        },
    };
}

fn part_llvm(e: *Emitter, p: Part) *llvm.Type {
    return switch (p) {
        .scalar => |s| scalar_llvm(e, s),
        .vector => |v| e.api.vector_type(scalar_llvm(e, v.elem), v.len),
        .pad => |n| e.api.array_type2(e.int_t(8), n),
        .value => |t| e.value_type(t),
        .mem => |t| e.mem_type(t),
        .aligner => |n| e.aligner(n),
        .empty => e.pair0(),
    };
}

// 唯一换成 LLVM 类型的地方
pub fn to_llvm(e: *Emitter, c: Coerce) *llvm.Type {
    switch (c) {
        .one => |p| return part_llvm(e, p),
        .array => |r| return e.api.array_type2(part_llvm(e, r.elem), r.len),
        .record => |r| {
            const ts = mem.alloc(e.names.allocator(), ?*llvm.Type, r.parts.len);
            for p, i in r.parts, [0..) { ts[i] = part_llvm(e, p); }
            return e.api.struct_type_in_context(e.ctx, ts.ptr, ts.len as u32, if (r.packed) 1 else 0);
        },
    }
}

// 一个签名的传法和它在 IR 里排出来的样子
pub const Lower = struct {
    ret: Arg,
    args: []Arg, // 固定的参数；变参的部分检查时按 C 的默认提升做好了，直接传
    fty: *llvm.Type,
    sret: bool,
    first: []u32, // 每个参数占的第一个 IR 参数
    count: []u32, // 占几个
};

// ---------------------------------------------------------------- 一个签名的传法

// 签名按 C 的约定排好（同一个签名只排一次）；到不了 C 的给 null
pub fn lower(e: *Emitter, sig: *Type, variadic: bool) ?*Lower {
    const cache = if (variadic) &e.c_vsigs else &e.c_sigs; // 同一个签名带不带变参是两种函数类型
    if (cache.get(sig)) |l| return l;
    const c = cx(e);
    const s = cconv.classify_sig(&c, sig, variadic) ?? return null;
    const l = mem.create(e.names.allocator(), Lower);
    l.* = layout(e, sig.data.function, s.ret, s.args, variadic);
    cache.put(e.a, sig, l);
    return l;
}

fn layout(e: *Emitter, ft: types.FnInfo, ret: Arg, args: []Arg, variadic: bool) Lower {
    const a = e.names.allocator();
    var params = List(?*llvm.Type).init(e.a);
    defer params.deinit();
    const sret = ret.kind == .indirect;
    if (sret) params.push(e.ptr_t());
    const first = mem.alloc(a, u32, args.len);
    const count = mem.alloc(a, u32, args.len);
    for x, i in args, [0..) {
        if (x.pad) |pt| params.push(to_llvm(e, pt)); // 空参数（调用时传 undef、定义里不看）
        first[i] = params.items.len as u32;
        switch (x.kind) {
            .direct, .extend => {
                const ct = x.coerce.!;
                if (x.flatten) {
                    for part in pieces(ct) {
                        if (!is_padding(x.padded, part)) params.push(part_llvm(e, part));
                    }
                } else {
                    params.push(to_llvm(e, ct));
                }
            },
            .indirect => params.push(e.ptr_t()),
            .ignore => {},
        }
        count[i] = params.items.len as u32 - first[i];
    }
    const rt = if (ret.kind == .direct or ret.kind == .extend) to_llvm(e, ret.coerce.!) else e.void_t();
    _ = ft;
    return .{ .ret, .args, .fty = e.api.function_type(rt, params.items.ptr, params.items.len as u32, if (variadic) 1 else 0), .sret, .first, .count };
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
fn c_load(e: *Emitter, c: Coerce, flatten: bool, padded: bool, addr0: *llvm.Value, t: *Type, out: *RawList(?*llvm.Value)) void {
    const api = e.api;
    const ct = to_llvm(e, c);
    var addr = addr0;
    const size = size_of(e, t);
    const cal = api.abi_alignment_of_type(e.dl, ct);
    var al = #min(align_of(e, t), cal);
    if (e.alloc_size(ct) > size) {
        const tmp = c_temp(e, ct);
        _ = api.build_mem_cpy(e.b, tmp, cal, addr, align_of(e, t), e.usize_const(size));
        addr = tmp;
        al = cal;
    }
    if (flatten) {
        for part, j in pieces(c), [0..) {
            if (is_padding(padded, part)) continue;
            const et = part_llvm(e, part);
            const l = api.build_load2(e.b, et, api.build_struct_gep2(e.b, ct, addr, j as u32, ""), "");
            api.set_alignment(l, common_align(al, api.offset_of_element(e.dl, ct, j as u32)));
            out.push(e.a, l);
        }
    } else if (api.get_type_kind(ct) == .b_float and e.opts.platform.soft_bf16()) {
        // 这些目标上 bf16 按 i16 读再换成 bfloat：直接读 bfloat 时 LLVM 把读和后面的扩展并成“从 bf16 扩展的读”，
        // ppc64le、s390x、mips64el 选不了指令（2026-12-18：export 的 __trunctfbf2 的结果按地址回来以后从内存读）
        const raw = api.build_load2(e.b, e.int_t(16), addr, "");
        api.set_alignment(raw, al);
        out.push(e.a, api.build_bit_cast(e.b, raw, ct, ""));
    } else {
        const l = api.build_load2(e.b, ct, addr, "");
        api.set_alignment(l, al);
        out.push(e.a, l);
    }
}

// 反过来：按 coerce 传进来 / 返回来的值放进内存（addr，类型 t）
fn c_store(e: *Emitter, c: Coerce, flatten: bool, padded: bool, vals: []const ?*llvm.Value, addr: *llvm.Value, t: *Type) void {
    const api = e.api;
    const ct = to_llvm(e, c);
    const size = size_of(e, t);
    const cal = api.abi_alignment_of_type(e.dl, ct);
    const via = e.alloc_size(ct) > size;
    const dst = if (via) c_temp(e, ct) else addr;
    const al = if (via) cal else #min(align_of(e, t), cal);
    if (flatten) {
        var k: usize = 0; // vals 只有不是填充的那几个
        for part, j in pieces(c), [0..) {
            if (is_padding(padded, part)) continue;
            const s = api.build_store(e.b, vals[k], api.build_struct_gep2(e.b, ct, dst, j as u32, ""));
            api.set_alignment(s, common_align(al, api.offset_of_element(e.dl, ct, j as u32)));
            k += 1;
        }
    } else {
        const s = api.build_store(e.b, vals[0], dst);
        api.set_alignment(s, al);
    }
    if (via) _ = api.build_mem_cpy(e.b, addr, align_of(e, t), dst, cal, e.usize_const(size));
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

// 按 C 的约定调：实参是算好的值（变参的部分按 C 的默认提升做好了，直接传）
pub fn c_call(e: *Emitter, l: *const Lower, ft: types.FnInfo, callee: *llvm.Value, input: []const Val, dst: ?*llvm.Value) Val {
    const api = e.api;
    const ret_type = ft.ret;
    var args = List(?*llvm.Value).init(e.a);
    defer args.deinit();
    for _ in [0..api.count_param_types(l.fty)) { args.push(null); }
    var sret: ?*llvm.Value = null;
    if (l.sret) {
        sret = if (dst != null and e.cat(ret_type) == .aggregate) dst else e.new_slot(ret_type, "ret");
        args.items[0] = sret;
    }
    var vals: RawList(?*llvm.Value) = .{};
    defer vals.deinit(e.a);
    for v, i in input, [0..) {
        if (i >= l.args.len) {
            args.push(v.a);
            continue;
        }
        const ca = l.args[i];
        const ty = ft.params[i];
        if (e.cat(ty) == .none) continue;
        const tmp = e.new_slot(ty, "carg");
        e.store(tmp, ty, v);
        switch (ca.kind) {
            .direct, .extend => {
                vals.clear();
                c_load(e, ca.coerce.!, ca.flatten, ca.padded, tmp, ty, &vals);
                for piece, j in vals.items, [0..) { args.items[l.first[i] + j] = piece; }
            },
            .indirect => args.items[l.first[i]] = tmp, // 已经是一份拷贝：Win64 上被调的可以改它，SysV 的 byval 由后端再压栈
            .ignore => {},
        }
    }
    if (args.items.len > 0) { // 空参数（pad）：传 undef
        const pts = mem.alloc(e.names.allocator(), ?*llvm.Type, api.count_param_types(l.fty));
        api.get_param_types(l.fty, &pts[0]);
        for pt, k in pts, [0..) {
            if (args.items[k] == null) args.items[k] = api.get_undef(pt);
        }
    }
    const ci = api.build_call2(e.b, l.fty, callee, args.items.ptr, args.items.len as u32, "");
    apply_attrs(e, l, ft, ci, true);
    e.last_call = ci;
    if (ret_type.data == .noreturn) {
        _ = api.build_unreachable(e.b); // BIR 的 noreturn 调用就是块的终止
        return .{};
    }
    if (e.cat(ret_type) == .none) return .{};
    var res = sret;
    if (l.ret.kind == .direct or l.ret.kind == .extend) {
        res = if (dst != null and e.cat(ret_type) == .aggregate) dst else e.new_slot(ret_type, "cret");
        c_store(e, l.ret.coerce.!, false, false, &.{ci}, res.!, ret_type);
    }
    const r = res ?? return .{};
    if (e.cat(ret_type) == .aggregate) {
        if (dst != null) {
            if (dst != r) e.store(dst, ret_type, .{ .a = r });
        }
        return .{ .a = r };
    }
    return e.load(r, ret_type);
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
    const cf = if (old != null and api.is_declaration(old) != 0 and api.global_get_value_type(old) == l.fty) old else api.add_function(e.m, e.z(name), l.fty);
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
    var args = List(?*llvm.Value).init(e.a);
    defer args.deinit();
    var ret_slot: ?*llvm.Value = null;
    if (impl.sret) {
        ret_slot = if (l.sret) api.get_param(cf, 0) else e.new_slot(rt, "ret");
        args.push(ret_slot);
    }
    var vals: RawList(?*llvm.Value) = .{};
    defer vals.deinit(e.a);
    for pt, i in ft.params, [0..) {
        const ca = l.args[i];
        var slot: *llvm.Value = undefined;
        if (ca.kind == .indirect) {
            slot = api.get_param(cf, l.first[i]);
        } else {
            slot = e.new_slot(pt, "cparam");
            if (ca.kind != .ignore) {
                vals.clear();
                for j in [0..l.count[i]) { vals.push(e.a, api.get_param(cf, l.first[i] + j as u32)); }
                c_store(e, ca.coerce.!, ca.flatten, ca.padded, vals.items, slot, pt);
            }
        }
        switch (e.abi_cat(pt)) {
            .scalar => args.push(e.load(slot, pt).a),
            .pair => {
                const v = e.load(slot, pt);
                args.push(v.a);
                args.push(v.b);
            },
            .aggregate => args.push(slot),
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
    return cf;
}

// *fn 取一个 basalt 函数的地址：给出按 C 约定的转接函数（每个模块一份，internal）；C 的函数就是它自己；签名到不了 C 的照 basalt 之间的约定。
// 裸函数也是它自己：汇编本来就照平台的约定读参数（套一层转接就多了一个帧、返回地址也不对）
// *fn 取 f 的地址要不要转接函数（同 c_fn_ptr：C 的函数、裸函数、两边传法一样的不要）
pub fn needs_thunk(e: *Emitter, f: *hir.Function, sig: *Type) bool {
    if (f.is_extern or f.naked) return false;
    const l = lower(e, sig, false) ?? return false;
    return !(plain(l) and l.fty == e.declare(f).ty);
}

pub fn c_fn_ptr(e: *Emitter, f: *hir.Function, sig: *Type) *llvm.Value {
    if (f.is_extern or f.naked) return e.declare(f).func;
    const l = lower(e, sig, false) ?? return e.declare(f).func;
    // 两边传法一样（每个参数、返回值都直接传、不是要扩展的小整数，IR 的原型也一样）：不用转接，直接给函数本身——
    // 经 *fn 的 #tail 一路尾调用下去要这样（转接函数里的那次调用不是尾调用）。只比原型不够：SysV 按值压栈的结构体在 IR 里也是 ptr
    const impl = e.declare(f);
    if (plain(l) and l.fty == impl.ty) return impl.func;
    if (e.thunks.get(f)) |t| return t;
    const name = fmt.alloc_print(e.names.allocator(), $"{f.symbol}.cfn");
    const t = c_thunk(e, f, l, name, true);
    e.thunks.put(e.a, f, t);
    return t;
}

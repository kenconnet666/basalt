//*
运算落成 LLVM（body.bsl 用）：
整数的加减乘 debug 档查溢出（release 档标 nsw / nuw）、除以 0 所有档都查、移位的位数 debug 档查；浮点照 IEEE；
数的转换、比较、联合 / 可选 / 切片 / 接口值的构造和读取、断言、哈希、#asm、按 basalt 的约定调用。
*//

import std.core.fmt;
import std.core.mem;
import std.core.collections.{List, RawList};
import std.core.text.ascii;
import basalt.front.hir;
import basalt.front.types;
import basalt.front.checker.{Span, no_unit};
import .llvm;
import .emit.{Emitter, Val};
import .debug;

const Type = types.Type;

// 两条生成路径共享标签的物理布局和检查。变体下标与用户指定的枚举值可以不同。
pub fn union_tag(e: *Emitter, t: *Type, base: *llvm.Value) Val {
    const ptr = e.api.build_struct_gep2(e.b, e.union_type(t), base, 0, "");
    if (e.low_align.get(base)) |low| e.low_align.put(e.a, ptr, low);
    return e.load(ptr, t.data.union_.tag.!);
}

pub fn init_variant(e: *Emitter, t: *Type, dst: *llvm.Value, index: u32) void {
    const tag = t.data.union_.tag.!;
    const ptr = e.api.build_struct_gep2(e.b, e.union_type(t), dst, 0, "");
    const s = e.api.build_store(e.b, e.mem_int(tag, tag.data.enum_.members.items[index].value), ptr);
    e.api.set_alignment(s, e.align_at(dst, tag));
}

pub fn variant_addr(e: *Emitter, t: *Type, base: *llvm.Value, index: u32, checked: bool, span: Span) *llvm.Value {
    if (checked and e.opts.checks) {
        const tag_t = t.data.union_.tag.!;
        const tag = union_tag(e, t, base).a.!;
        const want = e.int_const(e.value_type(tag_t), tag_t.data.enum_.members.items[index].value);
        e.require(e.api.build_i_cmp(e.b, .eq, tag, want, ""), || => {
            e.panic("read a union variant that isn't the active one", span);
        });
    }
    const ptr = e.api.build_struct_gep2(e.b, e.union_type(t), base, 1, "");
    if (e.low_align.get(base)) |low| e.low_align.put(e.a, ptr, low);
    return ptr;
}
pub fn gep1(e: *Emitter, t: *llvm.Type, base: *llvm.Value, i: *llvm.Value) *llvm.Value {
    var idx = [_]?*llvm.Value{i};
    return e.api.build_in_bounds_gep2(e.b, t, base, &idx, 1, "");
}

// threadlocal 每次使用时重新取地址，协程恢复后可能已经切换线程。
pub fn global_address(e: *Emitter, g: *hir.Global) *llvm.Value {
    const gv = e.global(g);
    if (g.is_threadlocal) return e.call_intrinsic("llvm.threadlocal.address", &.{e.ptr_t()}, &.{gv});
    return gv;
}

pub fn array_element(e: *Emitter, t: *Type, base: *llvm.Value, i: *llvm.Value, checked: bool, at: Span) *llvm.Value {
    if (checked and e.opts.checks) bounds(e, i, e.usize_const(t.data.array.len), at);
    const p = gep2_v(e, e.mem_type(t), base, i);
    if (e.low_align.get(base)) |low| e.low_align.put(e.a, p, low);
    return p;
}

fn gep2_v(e: *Emitter, t: *llvm.Type, base: *llvm.Value, i: *llvm.Value) *llvm.Value {
    var idx = [_]?*llvm.Value{ e.usize_const(0), i };
    return e.api.build_in_bounds_gep2(e.b, t, base, &idx, 2, "");
}

pub fn bounds(e: *Emitter, i: *llvm.Value, len: *llvm.Value, s: Span) void {
    e.require(e.api.build_i_cmp(e.b, .ult, i, len, ""), || => {
        const u = e.usize_t();
        const f = e.runtime("bs_panic_index", e.void_t(), &.{ u, u, e.ptr_t(), e.int_t(32) }, true);
        _ = e.call_rt(f, &.{ i, len, e.file_name(s), e.i32_const(e.line(s)) });
    });
}

/// ^n 的下标：长度 - n。n 比长度大时说“index ^n is out of bounds for length len”（照普通的减法查就成了“integer overflow”）
pub fn from_end(e: *Emitter, len: *llvm.Value, n: *llvm.Value, s: Span) *llvm.Value {
    if (e.opts.checks) {
        e.require(e.api.build_i_cmp(e.b, .ule, n, len, ""), || => {
            const u = e.usize_t();
            const f = e.runtime("bs_panic_from_end", e.void_t(), &.{ u, u, e.ptr_t(), e.int_t(32) }, true);
            _ = e.call_rt(f, &.{ n, len, e.file_name(s), e.i32_const(e.line(s)) });
        });
    }
    return e.api.build_sub(e.b, len, n, "");
}

// 没有用的值（noreturn 的那一支、undefined）
pub fn poison(e: *Emitter, t: *Type) Val {
    switch (e.cat(t)) {
        .scalar => return .{ .a = e.api.get_poison(e.value_type(t)) },
        .pair => {
            const ps = e.pair_parts(t);
            return .{ .a = e.api.get_poison(ps[0].val), .b = e.api.get_poison(ps[1].val) };
        },
        else => return .{ .a = e.api.get_poison(e.int_t(8)) },
    }
}

// 正在生成的函数写了 @unchecked、又是不带检查的那一档：.! 和除以 0 也不查，空指针、0 是未定义的行为，同 C
fn as_in_c(e: *const Emitter) bool { return !e.opts.checks and e.cur != null and e.cur.unchecked; }

// 取载荷地址时在同一位置检查标记，保留原对象的可写性和对齐。
pub fn optional_addr(e: *Emitter, t: *Type, base: *llvm.Value, o: hir.OptValue, vol: bool, span: Span) *llvm.Value {
    const checked = o.checked and !as_in_c(e);
    if (t.data.optional.data == .pointer) { // ?*T 用空指针表示没有：里面的指针和它自己在同一个位置上
        if (checked) {
            const p = e.api.build_load2(e.b, e.ptr_t(), base, "");
            e.require(e.api.build_is_not_null(e.b, p, ""), || => {
                e.panic(unwrap_message(o, true), span);
            });
        }
        return base;
    }
    if (checked) { // x.!：两档都查
        e.require(e.read_status(t, base, vol), || => {
            e.panic(unwrap_message(o, false), span);
        });
    }
    return e.part_addr(t, base, 0);
}

// 取可空值里面的值没过时说的话。判过空的字段路径上替写的检查：代码里没有 .!，说它是判过以后被改掉的
fn unwrap_message(o: hir.OptValue, pointer: bool) []const u8 {
    if (o.narrowed) return "a value that was checked for null is null now (it was changed after the check)";
    return if (pointer) "unwrapped a null pointer ('.!')" else "unwrapped an empty optional ('.!')";
}

// ?*T 用空指针，其他可寄存器传递的可选值用第二个分量标记存在性。
pub fn optional_value(e: *Emitter, v: Val, o: hir.OptValue, span: Span) Val {
    if (o.checked and !as_in_c(e)) {
        const present = v.b ?? e.api.build_is_not_null(e.b, v.a, "");
        e.require(present, || => {
            e.panic(unwrap_message(o, v.b == null), span);
        });
    }
    return .{ .a = v.a };
}

// 名字表里放 { 指针, 长度 }，按错误编号取（[0] 空着）。
pub fn error_text(e: *Emitter, ty: *Type, code: *llvm.Value) Val {
    const tab = e.error_slices();
    const p = gep2_v(e, e.api.global_get_value_type(tab), tab, e.api.build_z_ext(e.b, code, e.usize_t(), ""));
    return e.load(p, ty);
}

// 使用目标的数据布局，交叉编译时不能用宿主的大小和对齐。
pub fn layout_value(e: *Emitter, s: hir.SizeOf) Val {
    if (e.cat(s.of) == .none) return .{ .a = e.usize_const(0) };
    return .{ .a = e.usize_const(if (s.align) e.align_of(s.of) else e.size_of(s.of)) };
}

// 枚举的成员名：按值 switch 到各个名字（不是哪个成员的，比如 @flags 的组合，是 "?"）
pub fn enum_name(e: *Emitter, ty: *Type, v: *llvm.Value) Val {
    const et = ty.data.enum_;
    const vt = e.api.type_of(v);
    const end = e.new_block("enum.name.end");
    const other = e.new_block("enum.name.other");
    const sw = e.api.build_switch(e.b, v, other, et.members.items.len as u32);
    var ptrs = List(?*llvm.Value).init(e.a);
    defer ptrs.deinit();
    var lens = List(?*llvm.Value).init(e.a);
    defer lens.deinit();
    var from = List(?*llvm.BasicBlock).init(e.a);
    defer from.deinit();
    var seen = List(i128).init(e.a);
    defer seen.deinit();
    for m in et.members.items {
        if (seen.items.contains(m.value)) continue;
        seen.push(m.value);
        const bb = e.new_block("enum.name");
        e.api.add_case(sw, e.int_const(vt, m.value), bb);
        e.at_end(bb);
        ptrs.push(e.string_global(m.name));
        lens.push(e.usize_const(m.name.len));
        from.push(bb);
        e.br(end);
    }
    e.at_end(other);
    ptrs.push(e.string_global("?"));
    lens.push(e.usize_const(1));
    from.push(other);
    e.br(end);
    e.at_end(end);
    return .{ .a = e.phi(e.ptr_t(), ptrs.items, from.items), .b = e.phi(e.usize_t(), lens.items, from.items) };
}

// 接口值：（指针, 函数表）。函数表 linkonce_odr：哪个模块转换就在哪个模块里放一份，链接时只留一份
pub fn iface_value(e: *Emitter, p: ?*llvm.Value, symbol: []const u8, methods: []const ?*hir.Function) Val {
    const name = e.z(symbol);
    var table = e.api.get_named_global(e.m, name);
    if (table == null) {
        const slots = mem.alloc(e.names.allocator(), ?*llvm.Value, methods.len);
        for f, i in methods, [0..) { slots[i] = if (f) |fp| e.declare(fp).func else e.null_ptr(); } // 空的槽：只贴在调用处的方法（收 fmt.Interp 的）
        const init = e.api.const_array2(e.ptr_t(), slots.ptr, slots.len);
        const g = e.api.add_global(e.m, e.api.type_of(init), name);
        e.api.set_initializer(g, init);
        e.api.set_global_constant(g, 1);
        e.api.set_linkage(g, .link_once_odr);
        e.api.set_unnamed_address(g, .global);
        // ELF / COFF 上几个模块各有一份的按 COMDAT 去重；Mach-O 没有 COMDAT，linkonce_odr 的弱定义链接时本来就合并
        if (e.opts.platform.os != .macos) e.api.set_comdat(g, e.api.get_or_insert_comdat(e.m, name));
        table = g;
    }
    return .{ .a = p, .b = table };
}

pub fn slice_value(
    e: *Emitter, elem: *llvm.Type, ptr: *llvm.Value, len: ?*llvm.Value, lo: *llvm.Value, hi: *llvm.Value, span: Span
) Val {
    if (e.opts.checks) {
        const ok = if (len != null) e.api.build_and(
            e.b, e.api.build_i_cmp(e.b, .ule, lo, hi, ""), e.api.build_i_cmp(e.b, .ule, hi, len, ""), ""
        )
            else e.api.build_i_cmp(e.b, .ule, lo, hi, "");
        e.require(ok, || => {
            const u = e.usize_t();
            const f = e.runtime("bs_panic_slice", e.void_t(), &.{ u, u, u, e.ptr_t(), e.int_t(32) }, true);
            _ = e.call_rt(f, &.{ lo, hi, len ?? hi, e.file_name(span), e.i32_const(e.line(span)) });
        });
    }
    return .{ .a = gep1(e, elem, ptr, lo), .b = e.api.build_nuw_sub(e.b, hi, lo, "") };
}

// ---------------------------------------------------------------- 调用

// 方法表是指针数组。32 位目标的奇数槽不保证有 8 字节对齐。
pub fn iface_method(e: *Emitter, table: *llvm.Value, index: u32) *llvm.Value {
    const slot = gep1(e, e.ptr_t(), table, e.usize_const(index));
    const fp = e.api.build_load2(e.b, e.ptr_t(), slot, "");
    e.api.set_alignment(fp, e.api.abi_alignment_of_type(e.dl, e.ptr_t()));
    e.set_md(fp, "invariant.load", e.api.md_node_in_context2(e.ctx, null, 0)); // 函数表建好不改：循环里经接口调，读槽能提到外面（llvm.md 第 6 节）
    return fp;
}

// 实参已排好，按 Basalt 的调用约定生成调用和返回值。
pub fn call_ready(
    e: *Emitter, fty: *llvm.Type, callee: *llvm.Value, ret_type: *Type, args: []?*llvm.Value, sret: ?*llvm.Value,
    dst: ?*llvm.Value
) Val {
    const has_sret = sret != null;
    const ci = e.api.build_call2(e.b, fty, callee, args.ptr, args.len as u32, "");
    e.mark_bools(ci, args);
    if (has_sret) e.mark_sret(ci, ret_type); // 直接调、经接口、经值调都在这里标（直接调的再由 param_attrs 补上别的属性）
    e.last_call = ci;
    if (ret_type.data == .noreturn) {
        _ = e.api.build_unreachable(e.b);
        return .{};
    }
    switch (e.abi_cat(ret_type)) {
        .scalar => return .{ .a = ci },
        .pair => return .{
            .a = e.api.build_extract_value(e.b, ci, 0, ""),
            .b = e.api.build_extract_value(e.b, ci, 1, "")
        },
        .aggregate => {
            if (e.cat(ret_type) != .aggregate) { // 宽整数（和载荷是它的成对值）：结果在 sret 里，值照旧是标量 / 成对的
                const v = e.load(sret.!, ret_type);
                if (dst != null and dst != sret.!) e.store(dst, ret_type, v);
                return v;
            }
            if (dst != null) {
                if (dst != sret.!) e.store(dst, ret_type, .{ .a = sret });
            }
            return .{ .a = sret };
        },
        .none => return .{},
    }
}

// ---------------------------------------------------------------- 运算

// 整数运算（debug 档查溢出，release 档标 nsw / nuw）、浮点运算；向量按分量的类型做（LLVM 的指令逐个分量）
// 整数的 a ** n（n 是无符号整数，类型可以和 a 不一样）：平方乘的循环，乘法照 *（debug 档查溢出、报在 ** 这里）；
// 平方只在后面还有位时做，不会白报溢出
fn int_pow(e: *Emitter, vt: *Type, a: *llvm.Value, n0: *llvm.Value, s: Span) *llvm.Value {
    return power(e, vt, a, n0, e.const_like(e.api.type_of(a), 1), s);
}

// 浮点的 x ** n（n 是 i32）：连乘，负的次数是倒数。不用 llvm.powi：优化器折常量时拿 pow 算，和运行时的连乘差最后一位；
// 显卡的后端出成 Pow，底数是负的就没有定义。编译期（sema/eval.bsl）照同一个次序，几处的结果每一位都一样
pub fn float_pow(e: *Emitter, vt: *Type, x: *llvm.Value, n: *llvm.Value, s: Span) *llvm.Value {
    const api = e.api;
    const t = api.type_of(x);
    const one = e.splat_like(
        t, api.const_real(if (api.get_type_kind(t) == .vector) api.get_element_type(t).! else t, 1.0)
    );
    if (api.get_value_kind(n) == .constant_int) { // 写着的次数：展开
        const times = api.const_int_get_s_ext_value(n);
        var left = #abs(times);
        var r: ?*llvm.Value = null;
        var by = x;
        while (left != 0) {
            if (left & 1 != 0) r = if (r) |so_far| binop(e, .mul, vt, so_far, by, vt, s) else by;
            left >>= 1;
            if (left != 0) by = binop(e, .mul, vt, by, by, vt, s);
        }
        const up = r ?? one;
        return if (times < 0) e.fp(api.build_f_div(e.b, one, up, "")) else up;
    }
    const minus = api.build_i_cmp(e.b, .slt, n, api.const_null(api.type_of(n)), "");
    const r = power(e, vt, x, api.build_select(e.b, minus, api.build_neg(e.b, n, ""), n, ""), one, s);
    return api.build_select(e.b, minus, e.fp(api.build_f_div(e.b, one, r, "")), r, "");
}

fn power(e: *Emitter, vt: *Type, a: *llvm.Value, n0: *llvm.Value, one: *llvm.Value, s: Span) *llvm.Value {
    const api = e.api;
    const at = api.type_of(a);
    const nt = api.type_of(n0);
    const entry = api.get_insert_block(e.b).!;
    const head = e.new_block("pow.head");
    const odd = e.new_block("pow.odd");
    const next = e.new_block("pow.next");
    const square = e.new_block("pow.square");
    const done = e.new_block("pow.done");
    e.br(head);
    e.at_end(head);
    const r = api.build_phi(e.b, at, "");
    const p = api.build_phi(e.b, at, "");
    const k = api.build_phi(e.b, nt, "");
    const bit = api.build_i_cmp(e.b, .ne, api.build_and(e.b, k, e.const_like(nt, 1), ""), api.const_null(nt), "");
    _ = e.cond_br(bit, odd, next);
    e.at_end(odd);
    const r1 = binop(e, .mul, vt, r, p, vt, s);
    const odd_end = api.get_insert_block(e.b).!;
    e.br(next);
    e.at_end(next);
    const r2 = e.phi(at, &.{ r, r1 }, &.{ head, odd_end });
    // u1 指数只需最低位。右移一位等于它的位宽，LLVM 会生成 poison。
    const k1 = if (api.get_int_type_width(nt) == 1) api.const_null(nt)
        else api.build_l_shr(e.b, k, e.const_like(nt, 1), "");
    _ = e.cond_br(api.build_i_cmp(e.b, .ne, k1, api.const_null(nt), ""), square, done);
    e.at_end(square);
    const p1 = binop(e, .mul, vt, p, p, vt, s);
    const square_end = api.get_insert_block(e.b).!;
    e.br(head);
    var rs = [_]?*llvm.Value{ one, r2 };
    var ps = [_]?*llvm.Value{ a, p1 };
    var ks = [_]?*llvm.Value{ n0, k1 };
    var from = [_]?*llvm.BasicBlock{ entry, square_end };
    api.add_incoming(r, &rs, &from, 2);
    api.add_incoming(p, &ps, &from, 2);
    api.add_incoming(k, &ks, &from, 2);
    e.at_end(done);
    return r2;
}

// 算出来的、转过去的整数放不下：连同当时的数一起说（250 + 10 doesn't fit in u8）。how 是 + - *、n（取负）、c（转换）；
// 比 64 位宽的、向量、没有宿主运行时的目标只说 plain 那句
fn too_big(
    e: *Emitter, how: u8, a: *llvm.Value, c: *llvm.Value, from: *Type, to: *Type, plain: []const u8, s: Span
) void {
    if (e.api.get_type_kind(e.api.type_of(a)) == .vector) return e.panic(plain, s); // 向量：哪一格不知道（给的类型可能是一格的）
    const f = types.int_repr(from) ?? return e.panic(plain, s);
    const t = types.int_repr(to) ?? return e.panic(plain, s);
    const fi = f.data.int;
    const ti = t.data.int;
    const p = e.opts.platform;
    if (fi.bits > 64 or ti.bits > 64 or p.is_gpu() or p.is_bare()) return e.panic(plain, s);
    debug.at(e, s);
    const wide = e.int_t(64);
    const sign: i32 = if (fi.is_signed) 1 else 0;
    const kind = how as u32
        | (fi.is_signed as u32) << 8
        | (ti.is_signed as u32) << 9
        | (ti.is_size as u32) << 10
        | ti.bits << 16
        | fi.bits << 24;
    const rt = e.runtime("bs_panic_too_big", e.void_t(), &.{ wide, wide, e.int_t(32), e.ptr_t(), e.int_t(32) }, true);
    _ = e.call_rt(rt, &.{
        e.api.build_int_cast2(e.b, a, wide, sign, ""), e.api.build_int_cast2(e.b, c, wide, sign, ""), e.i32_const(kind),
        e.file_name(s), e.i32_const(e.line(s))
    });
}

// 整数的除法、取余。128 位以上的 LLVM 展开成一位位移着减（256 位的一次一两微秒），换成调 std 的 bs_divmod_wide（64 位一段地除）；
// 除以 2 的幂的照旧（LLVM 变成移位），向量的、裸机和显卡上没有这个运行时的也照旧
fn divide(e: *Emitter, op: hir.BinOp, a: *llvm.Value, c: *llvm.Value, t: *types.Type) *llvm.Value {
    const api = e.api;
    const sg = t.data.int.is_signed;
    const bits = t.data.int.bits;
    const lt = api.type_of(a);
    const by_llvm = bits <= 128
        or bits > 4096
        or e.w.prog.wide_div == no_unit
        or api.get_int_type_width(e.usize_t()) != 64
        or e.opts.platform.big_endian()
        or api.get_type_kind(lt) != .integer
        or (api.is_constant(c) != 0 and (api.is_constant(a) != 0 or power_of_two(e, c, lt)));
    if (by_llvm) {
        if (sg) return if (op == .div) api.build_s_div(e.b, a, c, "") else api.build_s_rem(e.b, a, c, "");
        return if (op == .div) api.build_u_div(e.b, a, c, "") else api.build_u_rem(e.b, a, c, "");
    }
    const n = (bits as u32 + 63) / 64;
    const wide = e.int_t(n * 64);
    const zero = api.const_null(lt);
    const less = api.build_i_cmp(e.b, .slt, a, zero, "");
    const flip = api.build_xor(e.b, less, api.build_i_cmp(e.b, .slt, c, zero, ""), "");
    var at: [4]*llvm.Value = undefined; // 商、余数、被除数、除数
    for *x in at { x.* = e.alloca(wide, 8, "wide"); }
    for x, i in [_]*llvm.Value{ a, c }, [0..) {
        const size = if (sg) api.build_select(
            e.b, api.build_i_cmp(e.b, .slt, x, zero, ""), api.build_neg(e.b, x, ""), x, ""
        )
            else x;
        api.set_alignment(api.build_store(e.b, api.build_z_ext(e.b, size, wide, ""), at[2 + i]), 8);
    }
    const p = e.ptr_t();
    const f = e.runtime("bs_divmod_wide", e.void_t(), &.{ p, p, p, p, e.usize_t() }, false);
    _ = e.call_rt(f, &.{ at[0], at[1], at[2], at[3], e.const_like(e.usize_t(), n) });
    const got = api.build_load2(e.b, wide, if (op == .div) at[0] else at[1], "");
    api.set_alignment(got, 8);
    const out = if (n * 64 == bits as u32) got else api.build_trunc(e.b, got, lt, "");
    if (!sg) return out;
    return api.build_select(e.b, if (op == .div) flip else less, api.build_neg(e.b, out, ""), out, "");
}

// 常量是不是 2 的幂：让构建器折叠 c & (c - 1) == 0
fn power_of_two(e: *Emitter, c: *llvm.Value, lt: *llvm.Type) bool {
    const api = e.api;
    const one = api.build_sub(e.b, c, e.const_like(lt, 1), "");
    const none = api.build_i_cmp(e.b, .eq, api.build_and(e.b, c, one, ""), api.const_null(lt), "");
    return api.is_constant(none) != 0 and api.const_int_get_z_ext_value(none) != 0;
}

pub fn binop(e: *Emitter, op: hir.BinOp, vt: *Type, a: *llvm.Value, c: *llvm.Value, rhs_t: *Type, s: Span) *llvm.Value {
    const t = types.scalar_of(vt);
    no_decimal(t);
    const api = e.api;
    if (vt.data == .pointer) { // [*]T 的普通加减和复合赋值都按元素偏移
        const n = if (op == .sub) api.build_neg(e.b, c, "") else c;
        var idx = [_]?*llvm.Value{n};
        return api.build_gep2(e.b, e.mem_type(vt.data.pointer.elem), a, &idx, 1, "");
    }
    if (t.data == .float) {
        if (soft_bf16(e, a))
            return narrow_bf16(e, binop(e, op, vt, widen_bf16(e, a), widen_bf16(e, c), rhs_t, s), e.api.type_of(a));
        return e.fp(switch (op) {
            .add => api.build_f_add(e.b, a, c, ""),
            .sub => api.build_f_sub(e.b, a, c, ""),
            .mul => api.build_f_mul(e.b, a, c, ""),
            .div => api.build_f_div(e.b, a, c, ""),
            else => return a,
        });
    }
    const it = types.int_repr(t); // 整数；@flags 的枚举按它的标签做 | & ^；bool 只有 & | ^（没有 it）
    const sg = it != null and it.data.int.is_signed;
    const at = api.type_of(a);
    switch (op) {
        .add, .sub, .mul => {
            if (e.opts.checks) {
                const r = overflowing(e, op, sg, a, c);
                e.require(api.build_not(e.b, r.over, ""), || => {
                    too_big(
                        e,
                        switch (op) { .add => '+', .sub => '-', else => '*' },
                        a,
                        c,
                        vt,
                        vt,
                        "integer overflow",
                        s
                    );
                });
                return r.value;
            }
            return switch (op) {
                .add => if (sg) api.build_nsw_add(e.b, a, c, "") else api.build_nuw_add(e.b, a, c, ""),
                .sub => if (sg) api.build_nsw_sub(e.b, a, c, "") else api.build_nuw_sub(e.b, a, c, ""),
                else => if (sg) api.build_nsw_mul(e.b, a, c, "") else api.build_nuw_mul(e.b, a, c, ""),
            };
        },
        .add_wrap => return api.build_add(e.b, a, c, ""),
        .sub_wrap => return api.build_sub(e.b, a, c, ""),
        .mul_wrap => return api.build_mul(e.b, a, c, ""),
        .div, .rem => {
            if (as_in_c(e)) return divide(e, op, a, c, it.!);
            // 除以 0 所有档都查；INT_MIN / -1 按回绕（商是 INT_MIN、余数是 0，syntax.md 第 2.2 节）
            const zero = api.const_null(at);
            e.require(api.build_i_cmp(e.b, .ne, c, zero, ""), || => {
                e.panic("division by zero", s);
            });
            if (!sg) return divide(e, op, a, c, it.!);
            const m1 = api.build_i_cmp(e.b, .eq, c, api.const_all_ones(at), "");
            const safe = api.build_select(e.b, m1, e.const_like(at, 1), c, "");
            const other = if (op == .div) api.build_neg(e.b, a, "") else zero;
            return api.build_select(e.b, m1, other, divide(e, op, a, safe, it), "");
        },
        .band => return api.build_and(e.b, a, c, ""),
        .bor => return api.build_or(e.b, a, c, ""),
        .bxor => return api.build_xor(e.b, a, c, ""),
        .shl, .shr => {
            // 在不丢高位的宽度上检查或取模。先缩窄会把 u7 的移位量 128 误当成 0。
            const bits = it.!.data.int.bits;
            const wide = if (types.scalar_of(rhs_t).data.int.bits > bits) api.type_of(c) else at;
            var amount = api.build_int_cast2(e.b, c, wide, 0, "");
            if (e.opts.checks) {
                e.require(api.build_i_cmp(e.b, .ult, amount, e.const_like(wide, bits), ""), || => {
                    e.panic("shift amount is too large", s);
                });
            } else {
                amount = if (bits & (bits - 1) == 0) api.build_and(e.b, amount, e.const_like(wide, bits - 1), "")
                    else api.build_u_rem(e.b, amount, e.const_like(wide, bits), "");
            }
            const n = api.build_int_cast2(e.b, amount, at, 0, "");
            if (op == .shl) return api.build_shl(e.b, a, n, "");
            return if (sg) api.build_a_shr(e.b, a, n, "") else api.build_l_shr(e.b, a, n, "");
        },
        .pow => return int_pow(e, vt, a, c, s),
        // 饱和运算：LLVM 现成的内建（乘法是比例为 0 的定点饱和乘）
        .add_sat => return e.call_intrinsic(if (sg) "llvm.sadd.sat" else "llvm.uadd.sat", &.{at}, &.{ a, c }),
        .sub_sat => return e.call_intrinsic(if (sg) "llvm.ssub.sat" else "llvm.usub.sat", &.{at}, &.{ a, c }),
        .mul_sat => return e.call_intrinsic(if (sg) "llvm.smul.fix.sat" else "llvm.umul.fix.sat", &.{at}, &.{
            a, c, e.i32_const(0)
        }),
        .shl_sat => {
            const bits = it.!.data.int.bits;
            // 饱和同样先看完整位数，传给 LLVM 的位数则必须小于左侧位宽。
            const wide = if (types.scalar_of(rhs_t).data.int.bits > bits) api.type_of(c) else at;
            const amount = api.build_int_cast2(e.b, c, wide, 0, "");
            const big = api.build_i_cmp(e.b, .uge, amount, e.const_like(wide, bits), "");
            const safe = api.build_int_cast2(
                e.b, api.build_select(e.b, big, e.const_like(wide, bits - 1), amount, ""), at, 0, ""
            );
            const r = e.call_intrinsic(if (sg) "llvm.sshl.sat" else "llvm.ushl.sat", &.{at}, &.{ a, safe });
            const zero = api.const_null(at);
            const one = e.const_like(at, 1);
            const smax = api.build_l_shr(e.b, api.const_all_ones(at), one, ""); // 0111…
            const smin = api.build_not(e.b, smax, ""); // 1000…
            const ext = if (sg) api.build_select(e.b, api.build_i_cmp(e.b, .slt, a, zero, ""), smin, smax, "")
                else api.const_all_ones(at);
            const sat = api.build_select(e.b, api.build_i_cmp(e.b, .eq, a, zero, ""), zero, ext, "");
            return api.build_select(e.b, big, sat, r, "");
        },
    }
}

// 十进制的运算、比较都是调 std.core.math.decimal 的；走到这里就是检查器哪里漏了，按位算出来的结果悄悄是错的，不如停下
fn no_decimal(t: *Type) void {
    if (t.is_decimal()) #panic("internal error: decimal arithmetic reached the backend (a compiler bug)");
}

pub fn unary(e: *Emitter, op: hir.UnOp, ty: *Type, v: *llvm.Value, span: Span) *llvm.Value {
    no_decimal(types.scalar_of(ty));
    const api = e.api;
    switch (op) {
        .not, .bnot => return api.build_not(e.b, v, ""),
        .neg_wrap => return api.build_neg(e.b, v, ""),
        .neg => {
            if (types.scalar_of(ty).data == .float) {
                if (soft_bf16(e, v))
                    return narrow_bf16(e, api.build_f_neg(e.b, widen_bf16(e, v), ""), e.api.type_of(v));
                return e.fp(api.build_f_neg(e.b, v, ""));
            }
            if (e.opts.checks) {
                const r = e.call_intrinsic("llvm.ssub.with.overflow", &.{api.type_of(v)}, &.{
                    api.const_null(api.type_of(v)), v
                });
                e.require(api.build_not(e.b, api.build_extract_value(e.b, r, 1, ""), ""), || => {
                    too_big(e, 'n', v, v, ty, ty, "integer overflow", span);
                });
                return api.build_extract_value(e.b, r, 0, "");
            }
            return api.build_nsw_neg(e.b, v, "");
        },
    }
}

// 浮点的不等包含无序，其他五种比较遇到 NaN 都为假。
pub fn scalar_compare(e: *Emitter, op: hir.CmpOp, t: *Type, a: *llvm.Value, d: *llvm.Value) *llvm.Value {
    no_decimal(t);
    if (t.data == .float) {
        const p: llvm.RealPredicate = switch (op) {
            .eq => .oeq,
            .ne => .une,
            .lt => .olt,
            .le => .ole,
            .gt => .ogt,
            .ge => .oge,
        };
        if (soft_bf16(e, a)) return e.fp(e.api.build_f_cmp(e.b, p, widen_bf16(e, a), widen_bf16(e, d), ""));
        return e.fp(e.api.build_f_cmp(e.b, p, a, d, ""));
    }
    const it = types.int_repr(t);
    const sg = it != null and it.data.int.is_signed;
    const p: llvm.IntPredicate = switch (op) {
        .eq => .eq,
        .ne => .ne,
        .lt => if (sg) .slt else .ult,
        .le => if (sg) .sle else .ule,
        .gt => if (sg) .sgt else .ugt,
        .ge => if (sg) .sge else .uge,
    };
    return e.api.build_i_cmp(e.b, p, a, d, "");
}

// []const u8 的 == / !=：长度一样再按字节比（memcmp）
pub fn str_equal(e: *Emitter, op: hir.CmpOp, a: Val, d: Val) *llvm.Value {
    const from = e.api.get_insert_block(e.b);
    const bytes = e.new_block("str.bytes");
    const end = e.new_block("str.end");
    _ = e.cond_br(e.api.build_i_cmp(e.b, .eq, a.b, d.b, ""), bytes, end);
    e.at_end(bytes);
    const p = e.ptr_t();
    const memcmp = e.runtime("memcmp", e.int_t(32), &.{ p, p, e.usize_t() }, false);
    const same = e.api.build_i_cmp(e.b, .eq, e.call_rt(memcmp, &.{ a.a, d.a, a.b }), e.i32_const(0), "");
    const bytes_end = e.api.get_insert_block(e.b);
    e.br(end);
    e.at_end(end);
    const r = e.phi(e.int_t(1), &.{ e.bool_const(false), same }, &.{ from, bytes_end });
    return if (op == .eq) r else e.api.build_not(e.b, r, "");
}

pub fn resize(e: *Emitter, v: Val, from: *Type, to: *Type, tt: *llvm.Type, checked: bool, span: Span) Val {
    const api = e.api;
    const fi = types.int_repr(from).!.data.int;
    const ti = types.int_repr(to).!.data.int;
    const xv = v.a.!;
    const r = if (ti.bits < fi.bits) api.build_trunc(e.b, xv, tt, "")
        else if (ti.bits > fi.bits) (if (fi.is_signed) api.build_s_ext(e.b, xv, tt, "")
            else api.build_z_ext(e.b, xv, tt, ""))
        else xv;
    if (checked and e.opts.checks) {
        // 装不装得下：截断的看截完再扩回来是不是原值；同宽或变宽、符号变了的看是不是负数
        var ok: ?*llvm.Value = null;
        if (ti.bits < fi.bits) {
            const back = if (ti.is_signed) api.build_s_ext(e.b, r, api.type_of(xv), "")
                else api.build_z_ext(e.b, r, api.type_of(xv), "");
            ok = api.build_i_cmp(e.b, .eq, back, xv, "");
        } else if (fi.is_signed and !ti.is_signed) {
            ok = api.build_i_cmp(e.b, .sge, xv, api.const_null(api.type_of(xv)), "");
        } else if (!fi.is_signed and ti.is_signed and ti.bits == fi.bits) {
            ok = api.build_i_cmp(e.b, .sge, xv, api.const_null(api.type_of(xv)), "");
        }
        if (ok) |o| {
            e.require(o, || => {
                too_big(e, 'c', xv, xv, from, to, "integer cast doesn't fit", span);
            });
        }
    }
    return .{ .a = r };
}

// 比 f32 宽的浮点按“向奇数舍入”变成 f32：不精确时先往 0 靠一格、再把最低位置 1。f32 比 bf16 多 16 位，
// 接着 narrow_bf16 的就近舍入和一次舍入到 bf16 的结果一样（不会两次舍入出错）。NaN 原样（fptrunc 给的就是 NaN）
fn to_f32_odd(e: *Emitter, x: *llvm.Value) *llvm.Value {
    const api = e.api;
    const wt = api.type_of(x);
    const single = e.same_shape(wt, api.float_type_in_context(e.ctx));
    const it = e.same_shape(wt, e.int_t(32));
    const f = api.build_fp_trunc(e.b, x, single, "");
    const back = api.build_fp_ext(e.b, f, wt, "");
    const inexact = api.build_f_cmp(e.b, .one, x, back, "");
    const over = api.build_f_cmp(
        e.b,
        .ogt,
        e.call_intrinsic("llvm.fabs", &.{wt}, &.{back}),
        e.call_intrinsic("llvm.fabs", &.{wt}, &.{x}),
        ""
    );
    const fb = api.build_bit_cast(e.b, f, it, "");
    const toward0 = api.build_select(e.b, over, api.build_sub(e.b, fb, e.const_like(it, 1), ""), fb, "");
    const odd = api.build_select(e.b, inexact, api.build_or(e.b, toward0, e.const_like(it, 1), ""), fb, "");
    return api.build_bit_cast(e.b, odd, single, "");
}

// 软 bf16 的目标（Target.soft_bf16）上，bf16（或它的向量）的运算、比较、数学内建都先放宽到 f32 再收回来：
// 直接给 LLVM 的 bfloat 运算，有的后端选不了指令、有的去调没有的库函数。f32 的精度够（24 >= 2 * 8 + 2），四则、开方的两次舍入和一次的一样
pub fn soft_bf16(e: *Emitter, v: *llvm.Value) bool {
    if (!e.opts.platform.soft_bf16()) return false;
    const t = e.api.type_of(v);
    return e.api.get_type_kind(if (e.api.get_type_kind(t) == .vector) e.api.get_element_type(t).! else t) == .b_float;
}

// bf16 → f32 是精确的：位模式放到高 16 位
pub fn widen_bf16(e: *Emitter, v: *llvm.Value) *llvm.Value {
    const api = e.api;
    const t = e.api.type_of(v);
    const it = e.same_shape(t, e.int_t(32));
    const bits = api.build_bit_cast(e.b, v, e.same_shape(t, e.int_t(16)), "");
    const high = api.build_shl(e.b, api.build_z_ext(e.b, bits, it, ""), e.const_like(it, 16), "");
    return api.build_bit_cast(e.b, high, e.same_shape(t, api.float_type_in_context(e.ctx)), "");
}

// 标量浮点变成 f64（#expect 打印、哈希这些收 f64 的运行时函数用）；比 f64 宽的舍入
fn to_f64(e: *Emitter, v: *llvm.Value) *llvm.Value {
    return e.api.build_fp_cast(
        e.b, if (soft_bf16(e, v)) widen_bf16(e, v) else v, e.api.double_type_in_context(e.ctx), ""
    );
}

// f32 → bf16（tt 是 bf16 或它的向量）：指数布局相同，先取舍入位的奇偶再加偏置，中点取偶。
// NaN 单独保留符号和高位载荷，强制安静位，避免截成无穷
pub fn narrow_bf16(e: *Emitter, operand: *llvm.Value, tt: *llvm.Type) *llvm.Value {
    const api = e.api;
    const it = e.same_shape(tt, e.int_t(32));
    const bits = api.build_bit_cast(e.b, operand, it, "");
    const high = api.build_l_shr(e.b, bits, e.const_like(it, 16), "");
    const odd = api.build_and(e.b, high, e.const_like(it, 1), "");
    const bias = api.build_add(e.b, odd, e.const_like(it, 0x7fff), "");
    const rounded = api.build_l_shr(e.b, api.build_add(e.b, bits, bias, ""), e.const_like(it, 16), "");
    const magnitude = api.build_and(e.b, bits, e.const_like(it, 0x7fffffff), "");
    const nan = api.build_i_cmp(e.b, .ugt, magnitude, e.const_like(it, 0x7f800000), "");
    const raw = api.build_select(e.b, nan, api.build_or(e.b, high, e.const_like(it, 0x40), ""), rounded, "");
    return api.build_bit_cast(e.b, api.build_trunc(e.b, raw, e.same_shape(tt, e.int_t(16)), ""), tt, "");
}

// 54 到 64 位的整数变成 f64 能精确表示的数，再舍入到更窄的浮点结果不变：装不进 53 位的，低 12 位只留“是不是零”（粘滞位）。
// 更宽的整数原样（到 f64 就近舍入一次）
fn sticky53(e: *Emitter, x: *llvm.Value, bits: u32, sg: bool) *llvm.Value {
    if (bits <= 53 or bits > 64) return x;
    const api = e.api;
    const t = api.type_of(x);
    const low = api.build_and(e.b, x, e.const_like(t, 0xfff), "");
    const high = api.build_sub(e.b, x, low, "");
    const sticky = api.build_select(
        e.b, api.build_i_cmp(e.b, .ne, low, api.const_null(t), ""), e.const_like(t, 0x800), api.const_null(t), ""
    );
    const kept = api.build_or(e.b, high, sticky, "");
    // 有符号的装得下是 -2^52 ≤ x < 2^52：加 2^52 后当无符号数比
    const moved = if (sg) api.build_add(e.b, x, e.const_like(t, 1 << 52), "") else x;
    return api.build_select(e.b, api.build_i_cmp(e.b, .ult, moved, e.const_like(t, 1 << 53), ""), x, kept, "");
}

// 两条生成路径共用浮点转换规则。from 和 to 是元素类型，tt 保留向量形状。
pub fn float_cast(e: *Emitter, v: Val, from: *Type, to: *Type, tt: *llvm.Type) Val {
    const api = e.api;
    // bf16 收下来：比 f32 宽的（整数先变成 f64）向奇数舍入到 f32 再转——编译器运行时没有 __truncdfbf2 这类库函数，LLVM 的 fptrunc 会去调它
    const soft = e.opts.platform.soft_bf16();
    if (from.data == .int) {
        const sg = from.data.int.is_signed;
        if (to.data.float != .bf16)
            return .{ .a = if (sg) api.build_si_to_fp(e.b, v.a, tt, "") else api.build_ui_to_fp(e.b, v.a, tt, "") };
        const wide = e.same_shape(tt, api.double_type_in_context(e.ctx));
        const x = sticky53(e, v.a.!, from.data.int.bits, sg);
        const single = to_f32_odd(
            e, if (sg) api.build_si_to_fp(e.b, x, wide, "") else api.build_ui_to_fp(e.b, x, wide, "")
        );
        return .{ .a = if (soft) narrow_bf16(e, single, tt) else api.build_fp_trunc(e.b, single, tt, "") };
    }
    if (soft_bf16(e, v.a.!) and !(to.data == .float and to.data.float == .bf16)) { // bf16 出去：放宽到 f32 接着转
        const wide = widen_bf16(e, v.a.!);
        if (to.data == .int) return float_to_int(e, wide, to, tt);
        const tb = to.data.float.bits();
        return .{ .a = if (tb == 32) wide
            else if (tb > 32) api.build_fp_ext(e.b, wide, tt, "")
            else api.build_fp_trunc(e.b, wide, tt, "") };
    }
    if (to.data == .int) return float_to_int(e, v.a.!, to, tt);
    if (to.data.float == .bf16 and from.data.float.bits() > 32) {
        const single = to_f32_odd(e, v.a.!);
        return .{ .a = if (soft) narrow_bf16(e, single, tt) else api.build_fp_trunc(e.b, single, tt, "") };
    }
    if (soft and to.data.float == .bf16 and from.data.float != .bf16) {
        const single = e.same_shape(tt, api.float_type_in_context(e.ctx));
        return .{ .a = narrow_bf16(
            e, if (from.data.float == .f16) api.build_fp_ext(e.b, v.a, single, "") else v.a.!, tt
        ) };
    }
    if (from.data.float == to.data.float) return v; // 同一种浮点（distinct 和它底下的类型：f64 as Meters）：不用转
    const fb = from.data.float.bits();
    const tb = to.data.float.bits();
    if (fb < tb) return .{ .a = api.build_fp_ext(e.b, v.a, tt, "") };
    if (fb > tb) return .{ .a = api.build_fp_trunc(e.b, v.a, tt, "") };
    // f16 ↔ bf16：一样宽，fpext / fptrunc 都不收，经 f32（两步都精确地对着 f32，只在最后一步舍入）
    const f = api.float_type_in_context(e.ctx);
    const mid = if (api.get_type_kind(tt) == .vector) api.vector_type(f, api.get_vector_size(tt)) else f;
    return .{ .a = api.build_fp_trunc(e.b, api.build_fp_ext(e.b, v.a, mid, ""), tt, "") };
}

// 饱和转换将 NaN 映成零。SPIR-V 的着色器不能使用 OpenCL 的 SaturatedConversion
fn float_to_int(e: *Emitter, x: *llvm.Value, to: *Type, tt: *llvm.Type) Val {
    const sg = to.data.int.is_signed;
    // SPIR-V 没有 fptosi.sat；x86 上向量的会被 LLVM 拆成一个一个标量转（32 位以内的有整条的转换指令，自己比、自己选只多几条）
    const whole = e.opts.platform.is_x86() and e.api.get_type_kind(tt) == .vector and to.data.int.bits <= 32;
    if (e.opts.platform.arch == .spirv or whole)
        return .{ .a = saturate_float_to_int(e, x, tt, to.data.int.bits, sg) };
    return .{ .a = e.call_intrinsic(
        if (sg) "llvm.fptosi.sat" else "llvm.fptoui.sat",
        &.{ tt, e.api.type_of(x) },
        &.{x}
    ) };
}

// 按源整数的数学值检查。位模式相同的 i8(-1) 和 u8(255) 不能互认。
pub fn enum_cast(e: *Emitter, operand: *llvm.Value, from: *Type, to: *Type, checked: bool, span: Span) Val {
    const api = e.api;
    const source = types.int_repr(from).!;
    const et = to.data.enum_;
    if (checked and e.opts.checks) {
        var ok = e.bool_const(false);
        if (et.flags) { // 位标志是组合：只要没有定义以外的位
            const outside = ~et.all_bits() & (((1 as i512) << (source.data.int.bits as u9)) - 1);
            const rest = api.build_and(e.b, operand, e.int_const(api.type_of(operand), outside), "");
            ok = api.build_i_cmp(e.b, .eq, rest, e.int_const(api.type_of(operand), 0), "");
        } else for m in et.members.items {
            if (!types.fits(m.value, source)) continue;
            const member = e.int_const(api.type_of(operand), m.value);
            ok = api.build_or(e.b, ok, api.build_i_cmp(e.b, .eq, operand, member, ""), "");
        }
        e.require(ok, || => {
            const p = e.opts.platform;
            const int = source.data.int;
            if (int.bits > 64 or p.is_gpu() or p.is_bare())
                return e.panic("the integer is not a value of the enum ('as' to an enum)", span);
            debug.at(e, span);
            const wide = e.int_t(64);
            const t32 = e.int_t(32);
            const rt = e.runtime(
                "bs_panic_enum", e.void_t(), &.{ wide, t32, e.int_t(1), e.ptr_t(), e.ptr_t(), t32 }, true
            );
            const v = api.build_int_cast2(e.b, operand, wide, if (int.is_signed) 1 else 0, "");
            _ = e.call_rt(rt, &.{
                v, e.i32_const((int.bits + 7) / 8), e.bool_const(int.is_signed),
                e.string_global(types.brief(e.names.allocator(), types.type_name(e.names.allocator(), to))),
                e.file_name(span), e.i32_const(e.line(span))
            });
        });
    }
    return resize(e, .{ .a = operand }, source, et.tag.!, e.value_type(to), false, span);
}

// ---------------------------------------------------------------- #expect、内建

// 结果是 !void 的错误编号（error.expect_failed）。布尔和 u16 按 C ABI 零扩展。
pub fn emit_assertion(
    e: *Emitter, span: Span, source: []const u8, kind: hir.ExpectKind, comparison: hir.CmpOp, ok: *llvm.Value, lhs: Val,
    rhs: Val
) *llvm.Value {
    const api = e.api;
    const p = e.ptr_t();
    const t1 = e.int_t(1);
    const t16 = e.int_t(16);
    const t32 = e.int_t(32);
    const t64 = e.int_t(64);
    const code = api.const_int(t16, e.error_code("expect_failed"), 0);
    const text = e.string_global(source);
    const file = e.file_name(span);
    const ln = e.i32_const(e.line(span));
    const op = e.string_global(switch (comparison) {
        .eq => "==",
        .ne => "!=",
        .lt => "<",
        .le => "<=",
        .gt => ">",
        .ge => ">=",
    });
    var name: []const u8 = "bs_expect";
    var ps = List(?*llvm.Type).init(e.a);
    defer ps.deinit();
    var vs = List(?*llvm.Value).init(e.a);
    defer vs.deinit();
    ps.append_slice(&.{ t1, t16, p });
    vs.append_slice(&.{ ok, code, text });
    switch (kind) {
        .plain => {},
        .i64_, .u64_ => {
            name = if (kind == .i64_) "bs_expect_i64" else "bs_expect_u64";
            const sg: i32 = if (kind == .i64_) 1 else 0;
            const l = api.build_int_cast2(e.b, lhs.a, t64, sg, "");
            const r = api.build_int_cast2(e.b, rhs.a, t64, sg, "");
            ps.append_slice(&.{ t64, p, t64 });
            vs.append_slice(&.{ l, op, r });
        },
        .f64_ => {
            name = "bs_expect_f64";
            const dbl = api.double_type_in_context(e.ctx);
            ps.append_slice(&.{ dbl, p, dbl });
            vs.append_slice(&.{ to_f64(e, lhs.a.!), op, to_f64(e, rhs.a.!) });
        },
        .bool_, .ptr => {
            name = if (kind == .bool_) "bs_expect_bool" else "bs_expect_ptr";
            const t = if (kind == .bool_) t1 else p;
            ps.append_slice(&.{ t, p, t });
            vs.append_slice(&.{ lhs.a, op, rhs.a });
        },
        .str => {
            name = "bs_expect_str";
            ps.append_slice(&.{ p, e.usize_t(), p, p, e.usize_t() }); // size_t 的长度
            vs.append_slice(&.{ lhs.a, lhs.b, op, rhs.a, rhs.b });
        },
        .error_ => {
            name = "bs_expect_error_cmp";
            ps.append_slice(&.{ t16, p, t16, p });
            vs.append_slice(&.{ lhs.a, op, rhs.a, e.error_names() });
        },
        .error_union => {
            name = "bs_expect_error";
            ps.append_slice(&.{ t16, t16, p });
            vs.append_slice(&.{ lhs.a, rhs.a, e.error_names() });
        },
    }
    ps.append_slice(&.{ p, t32 });
    vs.append_slice(&.{ file, ln });
    debug.at(e, span);
    const f = e.runtime(name, t16, ps.items, false);
    const ci = e.call_rt(f, vs.items);
    for t, k in ps.items, [0..) {
        if (t == t1 or t == t16) {
            e.zext_param(f.func, k as u32);
            e.zext_arg(ci, k as u32);
        }
    }
    api.add_attribute_at_index(f.func, 0, e.enum_attr("zeroext"));
    api.add_call_site_attribute(ci, 0, e.enum_attr("zeroext"));
    return ci;
}

// ---------------------------------------------------------------- #hash

// 乘法折叠（128 位的积高低两半异或，同 wyhash / rapidhash 的思路），种子是运行时的 bs_hash_seed；按内容的 []const u8 调运行时的 bs_hash_bytes（rapidhash）
fn mix64(e: *Emitter, a: *llvm.Value, k: u64) *llvm.Value {
    const api = e.api;
    const i128 = e.int_t(128);
    const i64 = e.int_t(64);
    const r = api.build_mul(e.b, api.build_z_ext(e.b, a, i128, ""), api.const_int(i128, k, 0), "");
    return api.build_xor(
        e.b, api.build_trunc(e.b, r, i64, ""),
        api.build_trunc(e.b, api.build_l_shr(e.b, r, api.const_int(i128, 64, 0), ""), i64, ""), ""
    );
}

fn hash_u64(e: *Emitter, x: *llvm.Value) *llvm.Value {
    const i64 = e.int_t(64);
    const g = e.api.get_named_global(e.m, "bs_hash_seed") ?? e.api.add_global(e.m, i64, "bs_hash_seed");
    const seed = e.api.build_load2(e.b, i64, g, "");
    return mix64(e, e.api.build_xor(e.b, x, seed, ""), 0x8bb84b93962eacc9);
}

fn hash_bytes(e: *Emitter, p: *llvm.Value, n: *llvm.Value) *llvm.Value {
    const f = e.runtime("bs_hash_bytes", e.int_t(64), &.{ e.ptr_t(), e.usize_t() }, false); // size_t n
    return e.call_rt(f, &.{ p, n });
}

// 两条路径共用运行时种子和数值规格化。输入已按源码顺序求值，不能重读字段。
pub fn hash_value(e: *Emitter, kind: hir.HashKind, input: Val, other: ?*llvm.Value) *llvm.Value {
    const api = e.api;
    const i64 = e.int_t(64);
    switch (kind) {
        .u64_ => {
            var v = input.a.!;
            if (api.get_type_kind(api.type_of(v)) == .pointer) v = api.build_ptr_to_int(e.b, v, i64, "");
            const bits = api.get_int_type_width(api.type_of(v));
            if (bits > 512) { // 很宽的：扩到 64 位的整数倍放进栈上，按字节哈希（不展开成成千上万条异或）
                const w = (bits + 63) / 64 * 64;
                const wt = e.int_t(w);
                const slot = e.new_slot_of(wt, "hash");
                _ = api.build_store(e.b, api.build_z_ext(e.b, v, wt, ""), slot);
                return hash_bytes(e, slot, e.usize_const(w / 8));
            }
            if (bits > 64) { // u65 … u512：每 64 位一段异或起来
                var acc = api.build_trunc(e.b, v, i64, "");
                var k: u32 = 64;
                while (k < bits) : (k += 64)
                    acc = api.build_xor(
                        e.b, acc,
                        api.build_trunc(e.b, api.build_l_shr(e.b, v, api.const_int(api.type_of(v), k, 0), ""), i64, ""),
                        ""
                    );
                v = acc;
            } else if (bits < 64) {
                v = api.build_z_ext(e.b, v, i64, "");
            }
            return hash_u64(e, v);
        },
        .f64_ => {
            var v = input.a.!;
            const ft = api.type_of(v);
            const fk = api.get_type_kind(ft);
            if (fk == .x86_fp80 or fk == .fp128) { // 比 f64 宽：-0 换成 0，按自己的位（相等的值只有一种写法）折成 64 位
                const z = api.const_real(ft, 0.0);
                v = api.build_select(e.b, api.build_f_cmp(e.b, .oeq, v, z, ""), z, v, "");
                const i128 = e.int_t(128);
                var w = api.build_bit_cast(e.b, v, e.int_t(if (fk == .fp128) 128 else 80), "");
                if (fk == .x86_fp80) w = api.build_z_ext(e.b, w, i128, "");
                const hi = api.build_trunc(e.b, api.build_l_shr(e.b, w, api.const_int(i128, 64, 0), ""), i64, "");
                return hash_u64(e, api.build_xor(e.b, api.build_trunc(e.b, w, i64, ""), hi, ""));
            }
            const dbl = api.double_type_in_context(e.ctx);
            v = to_f64(e, v);
            const zero = api.const_real(dbl, 0.0);
            v = api.build_select(e.b, api.build_f_cmp(e.b, .oeq, v, zero, ""), zero, v, ""); // -0.0 和 0.0 相等，哈希也要一样
            return hash_u64(e, api.build_bit_cast(e.b, v, i64, ""));
        },
        .bytes => return hash_bytes(e, input.a.!, input.b.!),
        .mix => return mix64(e, api.build_xor(e.b, input.a, other.!, ""), 0x4b33a62ed433d4a3),
    }
}

/// 加、减、乘，连带溢出了没有（整数、整数的向量）
pub fn overflowing(
    e: *Emitter, op: hir.BinOp, signed: bool, a: *llvm.Value, b: *llvm.Value
) struct { value: *llvm.Value, over: *llvm.Value } {
    const api = e.api;
    const t = api.type_of(a);
    const name = switch (op) {
        .add => if (signed) "llvm.sadd.with.overflow" else "llvm.uadd.with.overflow",
        .sub => if (signed) "llvm.ssub.with.overflow" else "llvm.usub.with.overflow",
        else => if (signed) "llvm.smul.with.overflow" else "llvm.umul.with.overflow",
    };
    // LLVM 23.1.7 在 32 位的 ARM 上把 128 位以上的“查溢出的乘”拆错：除以 2 的幂再乘回来，有一段多加了一遍，-125 × 8 也说溢出
    // （2026-12-31，CI 的 armv7 查出来的；最小的例子在提交说明里）。先扩到两倍宽再平常地乘，看装不装得回去
    const bits = if (api.get_type_kind(t) == .integer) api.get_int_type_width(t) else 0;
    if (op == .mul and signed and bits > 128 and api.pointer_size(e.dl) == 4 and !e.opts.platform.is_x86()) {
        const wide = e.int_t((bits * 2 + 63) / 64 * 64);
        const whole = api.build_nsw_mul(e.b, api.build_s_ext(e.b, a, wide, ""), api.build_s_ext(e.b, b, wide, ""), "");
        const value = api.build_trunc(e.b, whole, t, "");
        return .{ .value, .over = api.build_i_cmp(e.b, .ne, api.build_s_ext(e.b, value, wide, ""), whole, "") };
    }
    const r = e.call_intrinsic(name, &.{t}, &.{ a, b });
    return .{ .value = api.build_extract_value(e.b, r, 0, ""), .over = api.build_extract_value(e.b, r, 1, "") };
}

// 汇编里起了名字的标号（done:）：同一段内联到几处、泛型造几份就重复定义了，后面接上每一处不一样的号（LLVM 的 ${:uid}，同 clang 的 %=）。
// 写了 .globl 的是有意给外面用的，不动；数字的（1: … jnz 1b）本来就能重复
fn unique_labels(@arena a: mem.Allocator, template: []const u8) []const u8 {
    var names = RawList([]const u8){};
    for line in template.split_any("\n;") {
        const s = line.trim_start();
        const n = s.index_where(|c| => !in_name(c)) ?? s.len;
        if (n == 0 or n == s.len or s[n] != ':' or ascii.is_digit(s[0])) continue;
        names.push(a, s[0..n]);
    }
    if (names.items.len == 0) return template;
    var out = RawList(u8){};
    var i: usize = 0;
    while (i < template.len) {
        const rest = template[i..];
        const n = rest.index_where(|c| => !in_name(c)) ?? rest.len;
        if (n == 0) { out.push(a, rest[0]); i += 1; continue; }
        const word = rest[0..n];
        out.append_slice(a, word);
        if (names.items.contains(word) and !exported(template, word)) out.append_slice(a, "_${:uid}");
        i += n;
    }
    return out.items;
}

fn exported(template: []const u8, name: []const u8) bool {
    for line in template.split_any("\n;") {
        const s = line.trim();
        for d in [_][]const u8{ ".globl", ".global", ".weak" } {
            if (s.strip_prefix(d)) |x| { if (x.trim() == name) return true; }
        }
    }
    return false;
}

fn in_name(c: u8) bool { return ascii.is_ident(c) or c == '.'; }

// 实参都算好了的 #asm
pub fn emit_asm(
    e: *Emitter, written: []const u8, asked: []const u8, side_effects: bool, out: *Type, tys: []const *Type,
    vals: []const Val
) Val {
    const api = e.api;
    const al = e.names.allocator();
    const ps = mem.alloc(al, ?*llvm.Type, tys.len);
    const vs = mem.alloc(al, ?*llvm.Value, tys.len);
    for t, i in tys, [0..) {
        vs[i] = vals[i].a.!;
        ps[i] = e.value_type(t);
    }
    const template = unique_labels(al, written);
    // x86 上每段汇编都当改了标志位（同 clang）：LLVM 在 x86 上不认 "cc" 这个名字，写了也白写——testb 设好的标志隔着 divq 又拿来用，
    // 除完以后标志是什么各家 CPU 不一样，本机对、GitHub 的机器上错（2026-12-31）
    const constraints = if (!e.opts.platform.is_x86()) asked
        else fmt.alloc_print(al, $"{asked}{if (asked.len == 0) "" else ","}~{{dirflag}},~{{fpsr}},~{{flags}}");
    const void_out = out.data == .void_;
    const fty = api.function_type(if (void_out) e.void_t() else e.value_type(out), ps.ptr, tys.len as u32, 0);
    const ia = api.get_inline_asm(
        fty, template.ptr, template.len, constraints.ptr, constraints.len, if (side_effects) 1 else 0, 0, .att, 0
    );
    const r = api.build_call2(e.b, fty, ia, vs.ptr, tys.len as u32, "");
    return if (void_out) .{} else .{ .a = r };
}

// 浮点饱和地转成 bits 位的整数（同 llvm.fpto[su]i.sat，照 LLVM 的 expandFP_TO_INT_SAT）：先直接转，低于下界的给最小值、
// 不低于上界（2 的幂，浮点里精确）的给最大值、NaN 给 0（经 llvm.spv.isnan：fcmp uno 在 SPIR-V 里是 OpUnordered，只有 Kernel 有；优化会把 x != x 规整成它）——在范围里的转换是有定义的，不在的那一支 select 不选
fn saturate_float_to_int(e: *Emitter, x: *llvm.Value, it: *llvm.Type, bits: u32, signed: bool) *llvm.Value {
    const api = e.api;
    const ft = api.type_of(x);
    const fs = if (api.get_type_kind(ft) == .vector) api.get_element_type(ft).! else ft;
    const lo_f: f64 = if (signed) -pow2(bits - 1) else 0.0;
    const hi_f = pow2(if (signed) bits - 1 else bits);
    const min_i: u64 = if (signed) (1 as u64) << ((bits - 1) as u6) else 0;
    const max_i: u64 = if (signed) min_i - 1 else if (bits == 64) ~(0 as u64) else ((1 as u64) << (bits as u6)) - 1;
    const lo = e.splat_like(ft, api.const_real(fs, lo_f));
    const hi = e.splat_like(ft, api.const_real(fs, hi_f));
    var r = if (signed) api.build_fp_to_si(e.b, x, it, "") else api.build_fp_to_ui(e.b, x, it, "");
    r = api.build_select(e.b, api.build_f_cmp(e.b, .olt, x, lo, ""), e.const_like(it, min_i), r, "");
    r = api.build_select(e.b, api.build_f_cmp(e.b, .oge, x, hi, ""), e.const_like(it, max_i), r, "");
    const nan = if (e.opts.platform.arch == .spirv) e.call_intrinsic("llvm.spv.isnan", &.{ft}, &.{x})
        else api.build_f_cmp(e.b, .uno, x, x, "");
    return api.build_select(e.b, nan, api.const_null(it), r, "");
}

// 2 的 n 次方（浮点里精确）
fn pow2(n: u32) f64 {
    var p: f64 = 1;
    for _ in [0..n) { p *= 2; }
    return p;
}

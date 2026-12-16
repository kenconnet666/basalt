//*
表达式 → IR（emit.bsl 的 Emitter 用；照 C++ emit_ir.cpp 的“表达式”一节）。三个入口：
value(e) 是标量 / 成对的值；place(e) 是位置的地址；emit_into(e, dst) 把值写进 dst（结构体、数组按字段写，不经临时）。
emit(e) 按类别挑：放在内存里的给地址（本来是位置的直接用位置，不是的算进临时的）。
运算：整数的加减乘 debug 档查溢出（release 档标 nsw / nuw）、除以 0 所有档都查、移位的位数 debug 档查；浮点照 IEEE。
*//

import std.core.mem;
import std.core.collections.{List};
import ..sema.hir;
import ..sema.types;
import ..sema.checker.{Span};
import .llvm;
import .emit.{Emitter, Val, fn_sig};
import .stmts;
import .intrinsics;
import .cabi;
import .debug;
import .coro;
import .coverage;

const Type = types.Type;

// 表达式的值（结构体 / 数组：本来就是一个位置的，直接给位置的地址，别改它；不是的话算进临时的）
pub fn emit(e: *Emitter, x: *hir.Expr) Val {
    switch (e.cat(x.ty)) {
        .aggregate => return .{ .a = place_or_temp(e, x) },
        .none => {
            switch (x.data) {
                .call => |c| {
                    debug.at(e, x.span);
                    _ = call(e, c, null);
                },
                .undef => {},
                else => _ = value(e, x),
            }
            return .{};
        },
        else => return value(e, x),
    }
}

// 把 x 的值写进 dst（结构体、数组按字段写，不经临时）
pub fn emit_into(e: *Emitter, x: *hir.Expr, dst: *llvm.Value) void {
    if (e.cat(x.ty) != .aggregate) {
        e.store(dst, x.ty, emit(e, x));
        return;
    }
    switch (x.data) {
        .struct_init => |fields| {
            const decl = x.ty.data.struct_.fields.items;
            for (fields, 0..) |f, i| {
                // anyval 的字段（#StructField 的 .default）运行时只占一个字节的位置：不存（以前按值自己的类型存，u32 的默认值写出了界、
                // 在 MIPS 上是不对齐的存储，qemu 里 SIGBUS）
                if (decl[i].ty.data == .anyval) continue;
                emit_into(e, f, e.field_addr(x.ty, dst, i));
            }
        },
        .array_init => |elems| {
            const lt = e.mem_type(x.ty);
            for (elems, 0..) |el, i| emit_into(e, el, gep2(e, lt, dst, 0, i));
        },
        .call => |c| {
            debug.at(e, x.span);
            _ = call(e, c, dst);
        },
        .iface_call => |c| {
            debug.at(e, x.span);
            _ = iface_call(e, c, dst);
        },
        .call_value => |c| {
            debug.at(e, x.span);
            _ = call_value(e, c, dst);
        },
        .union_init => |u| {
            const ut = x.ty.data.union_;
            const lt = e.union_type(x.ty);
            const tag = ut.tag.?;
            const s = e.api.build_store(e.b, e.mem_int(tag, tag.data.enum_.members.items[u.variant].value), e.api.build_struct_gep2(e.b, lt, dst, 0, ""));
            e.api.set_alignment(s, e.align_of(tag));
            if (u.payload) |p| emit_into(e, p, e.api.build_struct_gep2(e.b, lt, dst, 1, ""));
        },
        .stmt_expr => |se| {
            stmts.block(e, se.body);
            if (e.terminated()) e.dead_block();
            emit_into(e, se.value.?, dst);
        },
        .opt_wrap => |v| {
            // 放在内存里的 ?T：值写进第 0 个字段、有没有写 1
            const lt = e.mem_type(x.ty);
            emit_into(e, v, e.api.build_struct_gep2(e.b, lt, dst, 0, ""));
            _ = e.api.build_store(e.b, e.api.const_int(e.int_t(8), 1, 0), e.api.build_struct_gep2(e.b, lt, dst, 1, ""));
        },
        .opt_none => e.fill(dst, 0, x.ty),
        .err_wrap_ok => |v| {
            // 放在内存里的 E!T：值写进第 0 个字段、错误编号写 0
            const lt = e.mem_type(x.ty);
            emit_into(e, v.?, e.api.build_struct_gep2(e.b, lt, dst, 0, ""));
            _ = e.api.build_store(e.b, e.api.const_int(e.int_t(16), 0, 0), e.api.build_struct_gep2(e.b, lt, dst, 1, ""));
        },
        .err_wrap_err => |code| {
            const lt = e.mem_type(x.ty);
            const cv = value(e, code).a;
            e.fill(dst, 0, x.ty);
            _ = e.api.build_store(e.b, cv, e.api.build_struct_gep2(e.b, lt, dst, 1, ""));
        },
        .if_expr => |i| {
            const then = e.new_block("if.then");
            const els = e.new_block("if.else");
            const end = e.new_block("if.end");
            _ = coverage.cond_br(e, value(e, i.cond).a.?, then, els, i.cond);
            e.at_end(then);
            coverage.count_at(e, i.then, i.then.span);
            emit_into(e, i.then, dst);
            if (!e.terminated()) e.br(end);
            e.at_end(els);
            coverage.count_at(e, i.otherwise, i.otherwise.span);
            emit_into(e, i.otherwise, dst);
            if (!e.terminated()) e.br(end);
            e.at_end(end);
        },
        .cast => |c| emit_into(e, c.value, dst), // 放在内存里的值换个类型（E![]u8 → E![]const u8、E1!T → E2!T……）：表示一样，照写进去
        .undef => {}, // 不写：内存里是什么就是什么
        .intrinsic => |it| e.store(dst, x.ty, intrinsic(e, x, it)), // 放在内存里的结果（#bit_cast 成结构体、#checked_add 的 ?i128）
        // 剩下的都是位置一类（变量、字段、下标、载荷、可选的值）：place() 自己会把不是位置的左边算进临时的
        else => {
            const src = place(e, x);
            if (hir.is_volatile(x)) { // 读经 *volatile 的结构体、数组：volatile 的 memcpy
                e.vol = true;
                defer e.vol = false;
                e.copy(dst, src, x.ty);
            } else {
                e.store(dst, x.ty, .{ .a = src });
            }
        },
    }
}

// 元素就在值里的（数组、向量）：下标取的位置跟着底下的值走；切片、[*]T 的元素在别处，下标总是一个位置
fn elems_inline(t: *Type) bool {
    return t.data == .array or t.data == .vector;
}

pub fn is_place(x: *hir.Expr) bool {
    return switch (x.data) {
        .local, .global, .deref => true,
        .field => |f| is_place(f.base),
        .payload => |p| is_place(p.base),
        .opt_value => |o| o.opt.ty.data.optional.data != .pointer and is_place(o.opt),
        .err_value => |eu| is_place(eu),
        .index => |i| !elems_inline(i.base.ty) or is_place(i.base),
        else => false,
    };
}

// 结构体 / 数组的值的地址：位置直接给，别的算进临时的
pub fn place_or_temp(e: *Emitter, x: *hir.Expr) *llvm.Value {
    if (is_place(x)) return place(e, x);
    const tmp = e.new_slot(x.ty, "tmp");
    emit_into(e, x, tmp);
    return tmp;
}

fn gep2(e: *Emitter, t: *llvm.Type, base: *llvm.Value, i: u64, j: u64) *llvm.Value {
    var idx = [_]?*llvm.Value{ e.usize_const(i), e.usize_const(j) };
    return e.api.build_in_bounds_gep2(e.b, t, base, &idx, 2, "");
}

fn gep1(e: *Emitter, t: *llvm.Type, base: *llvm.Value, i: *llvm.Value) *llvm.Value {
    var idx = [_]?*llvm.Value{i};
    return e.api.build_in_bounds_gep2(e.b, t, base, &idx, 1, "");
}

// 位置的地址
pub fn place(e: *Emitter, x: *hir.Expr) *llvm.Value {
    switch (x.data) {
        .local => |l| return e.locals.get(l).?,
        .intrinsic => |it| return intrinsic(e, x, it).a.?, // 放在内存里的结果：临时的地址
        .await_ => |aw| return coro.await_task(e, x, aw).a.?, // 同上（放掉帧之前拷出来的临时）
        .global => |g| { // threadlocal 的每次都经 llvm.threadlocal.address（协程可能在别的线程恢复，地址不能缓存过让出点，llvm.md 第 1 节）
            const gv = e.global(g);
            if (g.is_threadlocal) return e.call_intrinsic("llvm.threadlocal.address", &.{e.ptr_t()}, &.{gv});
            return gv;
        },
        .deref => |p| return value(e, p).a.?,
        .field => |f| {
            const base = place_or_temp(e, f.base);
            return e.field_addr(f.base.ty, base, f.index);
        },
        .payload => |p| {
            // 载荷在第 1 个字段的地址上；checked 时 debug 档先查标签
            const ut = p.base.ty.data.union_;
            const base = place_or_temp(e, p.base);
            const lt = e.union_type(p.base.ty);
            if (p.checked and e.opts.checks) {
                const tag_t = ut.tag.?;
                const tag = e.load(e.api.build_struct_gep2(e.b, lt, base, 0, ""), tag_t).a.?;
                const want = e.int_const(e.value_type(tag_t), tag_t.data.enum_.members.items[p.variant].value);
                e.require(e.api.build_i_cmp(e.b, .eq, tag, want, "")) {
                    e.panic("read a union variant that isn't the active one", x.span);
                }
            }
            return e.api.build_struct_gep2(e.b, lt, base, 1, "");
        },
        .stmt_expr => |se| {
            stmts.block(e, se.body);
            if (e.terminated()) e.dead_block();
            return place(e, se.value.?);
        },
        .err_value => |eu| {
            // 放在内存里的 E!T 的值：第 0 个字段（已经判过不是错误）
            const base = place_or_temp(e, eu);
            return e.api.build_struct_gep2(e.b, e.mem_type(eu.ty), base, 0, "");
        },
        .opt_value => |o| {
            // 放在内存里的 ?T 的值：第 0 个字段；checked 时 debug 档先查有没有
            const base = place_or_temp(e, o.opt);
            const lt = e.mem_type(o.opt.ty);
            if (o.checked and e.opts.checks) {
                const has = e.load_part(e.api.build_struct_gep2(e.b, lt, base, 1, ""), e.has_part());
                e.require(has) {
                    e.panic("unwrapped an empty optional ('.?')", x.span);
                }
            }
            return e.api.build_struct_gep2(e.b, lt, base, 0, "");
        },
        .index => |ix| return index_place(e, x, ix),
        else => {
            // 不是位置的值（结构体的临时值上取字段时走到这里）；同一个表达式又回到这里说明 emit_into 和 place 都不认它：编译器的错
            if (e.materializing == x) #panic("internal error: no way to emit this aggregate expression (a compiler bug)");
            const outer = e.materializing;
            e.materializing = x;
            const tmp = e.new_slot(x.ty, "tmp");
            emit_into(e, x, tmp);
            e.materializing = outer;
            return tmp;
        },
    }
}

fn index_place(e: *Emitter, x: *hir.Expr, ix: hir.Index) *llvm.Value {
    const bt = ix.base.ty;
    switch (bt.data) {
        .gpu_buffer => { // GPU 的缓冲：llvm.spv.resource.getpointer 给 StorageBuffer（addrspace(11)）里的地址，下标是 i32
            const h = value(e, ix.base).a.?;
            const i = e.api.build_int_cast2(e.b, value(e, ix.index).a.?, e.int_t(32), 0, "");
            const p11 = e.api.pointer_type_in_context(e.ctx, 11);
            return e.call_intrinsic("llvm.spv.resource.getpointer", &.{ p11, e.api.type_of(h), e.int_t(32) }, &.{ h, i });
        },
        .vector => |v| {
            // 向量的一个分量：第 i 个在 i 倍分量大小的地方；底下不是变量的先放进临时的，SROA 会换成 extractelement / insertelement
            const base = place_or_temp(e, ix.base);
            return gep1(e, e.mem_type(v.elem), base, value(e, ix.index).a.?);
        },
        .array => |a| {
            const base = place_or_temp(e, ix.base);
            const i = value(e, ix.index).a.?;
            if (ix.checked and e.opts.checks) bounds(e, i, e.usize_const(a.len), x.span);
            const p = gep2_v(e, e.mem_type(bt), base, i);
            if (e.low_align.get(base)) |low| e.low_align.put(e.a, p, low).!; // 没对齐的数组：元素也没对齐
            return p;
        },
        .slice => {
            const s = value(e, ix.base);
            const i = value(e, ix.index).a.?;
            if (ix.checked and e.opts.checks) bounds(e, i, s.b.?, x.span);
            return gep1(e, e.mem_type(x.ty), s.a.?, i);
        },
        else => { // [*]T
            const p = value(e, ix.base).a.?;
            return gep1(e, e.mem_type(x.ty), p, value(e, ix.index).a.?);
        },
    }
}

fn gep2_v(e: *Emitter, t: *llvm.Type, base: *llvm.Value, i: *llvm.Value) *llvm.Value {
    var idx = [_]?*llvm.Value{ e.usize_const(0), i };
    return e.api.build_in_bounds_gep2(e.b, t, base, &idx, 2, "");
}

pub fn bounds(e: *Emitter, i: *llvm.Value, len: *llvm.Value, s: Span) void {
    e.require(e.api.build_i_cmp(e.b, .ult, i, len, "")) {
        const u = e.usize_t();
        const f = e.runtime("bs_panic_index", e.void_t(), &.{ u, u, e.ptr_t(), e.int_t(32) }, true);
        _ = e.call_rt(f, &.{ i, len, e.file_name(s), e.i32_const(e.line(s)) });
    }
}

// E!T 的错误编号（0 是没错）
fn err_code_of(e: *Emitter, eu: *hir.Expr) *llvm.Value {
    return switch (e.cat(eu.ty)) {
        .scalar => value(e, eu).a.?,
        .pair => value(e, eu).b.?,
        else => e.load_part(e.api.build_struct_gep2(e.b, e.mem_type(eu.ty), place_or_temp(e, eu), 1, ""), .{ .mem = e.int_t(16), .val = e.int_t(16) }),
    };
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

// 标量 / 成对的值
pub fn value(e: *Emitter, x: *hir.Expr) Val {
    switch (x.data) {
        .int => |v| return .{ .a = e.int_const(e.value_type(x.ty), v) },
        .float => |v| return .{ .a = e.api.const_real(e.value_type(x.ty), v) },
        .float_bits => |v| return .{ .a = e.const_float_bits(e.value_type(x.ty), v) },
        .rat => |r| return .{ .a = e.api.const_real(e.value_type(x.ty), r.to_f64()) },
        .bool_ => |v| return .{ .a = e.bool_const(v) },
        .str => |s| return .{ .a = e.string_global(s), .b = e.usize_const(s.len) },
        .const_slice => |arr| return .{ .a = e.const_array(arr), .b = e.usize_const(arr.ty.data.array.len) },
        .undef => return poison(e, x.ty),
        .global => |g| {
            // 标量的常量（整数、浮点、bool、枚举）直接用值：别的模块里定义的在这里只是外部声明，load 了 LLVM 折不掉
            if (!g.is_mut and !g.is_extern and !g.is_threadlocal and g.init != null and g.init.?.ty == x.ty) {
                switch (g.init.?.data) {
                    .int, .float, .bool_ => return value(e, g.init.?),
                    else => {},
                }
            }
            return e.load(place(e, x), x.ty);
        },
        .local, .field, .index, .deref, .payload => return e.load_as(place(e, x), x.ty, hir.is_volatile(x)),
        .tag_of => |b| {
            const base = place_or_temp(e, b);
            return e.load(e.api.build_struct_gep2(e.b, e.union_type(b.ty), base, 0, ""), b.ty.data.union_.tag.?);
        },
        .stmt_expr => |se| {
            stmts.block(e, se.body);
            if (e.terminated()) e.dead_block(); // return / break / continue 当表达式：后面的是走不到的
            if (se.value) |v| return value(e, v);
            return .{};
        },
        .union_init, .struct_init => return .{ .a = place_or_temp(e, x) },
        .opt_wrap => |inner| {
            const ot = x.ty.data.optional;
            if (ot.data == .pointer) return value(e, inner);
            if (e.cat(x.ty) == .pair) return .{ .a = value(e, inner).a, .b = e.bool_const(true) };
            return .{ .a = place_or_temp(e, x) };
        },
        .opt_none => {
            const ot = x.ty.data.optional;
            if (ot.data == .pointer) return .{ .a = e.null_ptr() };
            if (e.cat(x.ty) == .pair) return .{ .a = e.api.const_null(e.pair_parts(x.ty)[0].val), .b = e.bool_const(false) };
            return .{ .a = place_or_temp(e, x) };
        },
        .opt_has => |o| {
            switch (e.cat(o.ty)) {
                .scalar => return .{ .a = e.api.build_is_not_null(e.b, value(e, o).a, "") },
                .pair => return .{ .a = value(e, o).b },
                else => {
                    const base = place_or_temp(e, o);
                    return .{ .a = e.load_part(e.api.build_struct_gep2(e.b, e.mem_type(o.ty), base, 1, ""), e.has_part()) };
                },
            }
        },
        .opt_value => |o| {
            switch (e.cat(o.opt.ty)) {
                .scalar => {
                    const p = value(e, o.opt).a.?;
                    if (o.checked and e.opts.checks) {
                        e.require(e.api.build_is_not_null(e.b, p, "")) {
                            e.panic("unwrapped a null pointer ('.?')", x.span);
                        }
                    }
                    return .{ .a = p };
                },
                .pair => {
                    const v = value(e, o.opt);
                    if (o.checked and e.opts.checks) {
                        e.require(v.b.?) {
                            e.panic("unwrapped an empty optional ('.?')", x.span);
                        }
                    }
                    return .{ .a = v.a };
                },
                else => return e.load_as(place(e, x), x.ty, hir.is_volatile(x)),
            }
        },
        .error_const => |name| return .{ .a = e.api.const_int(e.int_t(16), e.error_code(name), 0) },
        .current_error => return .{ .a = e.cur_err },
        .err_wrap_ok => |v| {
            const u = x.ty.data.error_union;
            if (u.payload.data == .void_) return .{ .a = e.api.const_int(e.int_t(16), 0, 0) };
            if (e.cat(x.ty) == .pair) return .{ .a = value(e, v.?).a, .b = e.api.const_int(e.int_t(16), 0, 0) };
            return .{ .a = place_or_temp(e, x) };
        },
        .err_wrap_err => |code| {
            const u = x.ty.data.error_union;
            if (u.payload.data == .void_) return value(e, code);
            if (e.cat(x.ty) == .pair) return .{ .a = e.api.const_null(e.pair_parts(x.ty)[0].val), .b = value(e, code).a };
            return .{ .a = place_or_temp(e, x) };
        },
        .err_is_err => |eu| return .{ .a = e.api.build_i_cmp(e.b, .ne, err_code_of(e, eu), e.api.const_int(e.int_t(16), 0, 0), "") },
        .err_code => |eu| return .{ .a = err_code_of(e, eu) },
        .err_value => |eu| {
            if (e.cat(eu.ty) == .pair) return .{ .a = value(e, eu).a };
            return e.load_as(place(e, x), x.ty, hir.is_volatile(x));
        },
        .addr_of => |p| return .{ .a = place(e, p) },
        .len => |b| {
            if (b.ty.data == .array) {
                if (!is_place(b)) _ = emit(e, b); // 有副作用的照算
                return .{ .a = e.usize_const(b.ty.data.array.len) };
            }
            return .{ .b = null, .a = value(e, b).b };
        },
        .slice => |s| return slice(e, x, s),
        .call => |c| {
            debug.at(e, x.span);
            return call(e, c, null);
        },
        .binary => |bi| {
            const a = value(e, bi.lhs).a.?;
            const c = value(e, bi.rhs).a.?;
            return .{ .a = binop(e, bi.op, x.ty, a, c, bi.rhs.ty, x.span) };
        },
        .unary => |u| return .{ .a = unop(e, x, u) },
        .compare => |cmp| return .{ .a = compare(e, cmp) },
        .logical => |l| return .{ .a = logical(e, l) },
        .cast => |c| return cast_value(e, x, c),
        .iface_call => |c| {
            debug.at(e, x.span);
            return iface_call(e, c, null);
        },
        .call_value => |c| {
            debug.at(e, x.span);
            return call_value(e, c, null);
        },
        .make_closure => |m| {
            const f = e.declare(m.func).func;
            return .{ .a = f, .b = if (m.ctx) |cx| value(e, cx).a else e.null_ptr() };
        },
        .fn_ref => |f| { // *fn 按 C 的约定：basalt 的函数取转接函数的地址
            if (fn_sig(x.ty)) |sig| return .{ .a = cabi.c_fn_ptr(e, f, sig) };
            return .{ .a = e.declare(f).func };
        },
        .make_iface => |m| return make_iface(e, m),
        .size_of => |s| return layout_value(e, s),
        .if_expr => |i| return if_value(e, x, i),
        .array_init => |elems| {
            if (x.ty.data == .vector) return .{ .a = vector_init(e, x, elems) };
            return .{ .a = place_or_temp(e, x) };
        },
        .enum_name => |v| return enum_name(e, v),
        .intrinsic => |it| return intrinsic(e, x, it),
        .asm => |a| return inline_asm(e, x, a),
        .expect => |ex| return .{ .a = expect(e, x, ex) },
        .hash => |h| return .{ .a = hash(e, x, h) },
        .error_name => |code| { // 名字表里放 { 指针, 长度 }，按错误编号取（[0] 空着）
            const cv = value(e, code).a.?;
            const tab = e.error_slices();
            const p = gep2_v(e, e.api.global_get_value_type(tab), tab, e.api.build_z_ext(e.b, cv, e.usize_t(), ""));
            return e.load(p, x.ty);
        },
        .await_ => |aw| return coro.await_task(e, x, aw),
        .type_value, .make_type => return .{ .a = e.api.get_poison(e.ptr_t()) }, // 只在编译期有：检查挡住了，走不到这里
    }
}

// .{ … } 当向量：全是常量就是一个常量向量（用值的类型，bool 是 i1），别的一个个 insertelement
fn vector_init(e: *Emitter, x: *hir.Expr, elems: []*hir.Expr) *llvm.Value {
    const xs = mem.alloc(e.names.allocator(), ?*llvm.Value, elems.len).!;
    var all_const = true;
    for (elems, 0..) |el, i| {
        xs[i] = value(e, el).a;
        all_const = all_const and e.api.is_constant(xs[i]) != 0;
    }
    if (all_const) return e.api.const_vector(xs.ptr, xs.len as u32);
    var v = e.api.get_poison(e.value_type(x.ty));
    for (xs, 0..) |el, i| v = e.api.build_insert_element(e.b, v, el, e.usize_const(i), ""); // 下标同 C++ 版用 i64（LLVM 规范化的写法）
    return v;
}

fn if_value(e: *Emitter, x: *hir.Expr, i: hir.IfExpr) Val {
    const cv = value(e, i.cond).a.?;
    const then = e.new_block("if.then");
    const els = e.new_block("if.else");
    const end = e.new_block("if.end");
    _ = coverage.cond_br(e, cv, then, els, i.cond);
    e.at_end(then);
    coverage.count_at(e, i.then, i.then.span);
    // 走不到后面的一支（return / continue 当表达式）不给值：它的入口给结果类型的 poison
    var a = value(e, i.then);
    if (i.then.ty.data == .noreturn) a = poison(e, x.ty);
    const then_end = e.api.get_insert_block(e.b);
    e.br(end);
    e.at_end(els);
    coverage.count_at(e, i.otherwise, i.otherwise.span);
    var d = value(e, i.otherwise);
    if (i.otherwise.ty.data == .noreturn) d = poison(e, x.ty);
    const els_end = e.api.get_insert_block(e.b);
    e.br(end);
    e.at_end(end);
    if (a.a == null) return .{};
    const from = [_]?*llvm.BasicBlock{ then_end, els_end };
    var out = Val{ .a = e.phi(e.api.type_of(a.a), &.{ a.a, d.a }, &from) };
    if (a.b != null) out.b = e.phi(e.api.type_of(a.b), &.{ a.b, d.b }, &from);
    return out;
}

// 使用目标的数据布局，交叉编译时不能用宿主的大小和对齐。
pub fn layout_value(e: *Emitter, s: hir.SizeOf) Val {
    if (e.cat(s.of) == .none) return .{ .a = e.usize_const(0) };
    return .{ .a = e.usize_const(if (s.align) e.align_of(s.of) else e.size_of(s.of)) };
}

// and / or：短路
fn logical(e: *Emitter, l: hir.Logical) *llvm.Value {
    const a = value(e, l.lhs).a.?;
    const rhs = e.new_block(if (l.is_and) "and.rhs" else "or.rhs");
    const end = e.new_block("logic.end");
    // 短路的那条边（and 的假、or 的真）直接到 end：phi 的来处是它最后跳出的块（开了覆盖率时是插计数的小块）
    const from = if (l.is_and) coverage.cond_br(e, a, rhs, end, l.lhs)[1] else coverage.cond_br(e, a, end, rhs, l.lhs)[0];
    e.at_end(rhs);
    coverage.count_at(e, l.rhs, l.rhs.span);
    const c = value(e, l.rhs).a;
    const rhs_end = e.api.get_insert_block(e.b);
    e.br(end);
    e.at_end(end);
    return e.phi(e.int_t(1), &.{ e.bool_const(!l.is_and), c }, &.{ from, rhs_end });
}

// 枚举的成员名：按值 switch 到各个名字（不是哪个成员的，比如 @flags 的组合，是 "?"）
fn enum_name(e: *Emitter, x: *hir.Expr) Val {
    const et = x.ty.data.enum_;
    const v = value(e, x).a.?;
    const vt = e.api.type_of(v);
    const end = e.new_block("enum.name.end");
    const other = e.new_block("enum.name.other");
    const sw = e.api.build_switch(e.b, v, other, et.members.items.len as u32);
    var ptrs: List(?*llvm.Value) = .{};
    defer ptrs.deinit(e.a);
    var lens: List(?*llvm.Value) = .{};
    defer lens.deinit(e.a);
    var from: List(?*llvm.BasicBlock) = .{};
    defer from.deinit(e.a);
    var seen: List(i128) = .{};
    defer seen.deinit(e.a);
    for (et.members.items) |m| {
        if (seen.items.contains(m.value)) continue;
        seen.push(e.a, m.value).!;
        const bb = e.new_block("enum.name");
        e.api.add_case(sw, e.int_const(vt, m.value), bb);
        e.at_end(bb);
        ptrs.push(e.a, e.string_global(m.name)).!;
        lens.push(e.a, e.usize_const(m.name.len)).!;
        from.push(e.a, bb).!;
        e.br(end);
    }
    e.at_end(other);
    ptrs.push(e.a, e.string_global("?")).!;
    lens.push(e.a, e.usize_const(1)).!;
    from.push(e.a, other).!;
    e.br(end);
    e.at_end(end);
    return .{ .a = e.phi(e.ptr_t(), ptrs.items, from.items), .b = e.phi(e.usize_t(), lens.items, from.items) };
}

// 接口值：（指针, 函数表）。函数表 linkonce_odr：哪个模块转换就在哪个模块里放一份，链接时只留一份
fn make_iface(e: *Emitter, m: *hir.MakeIface) Val {
    const p = value(e, m.ptr).a;
    const name = e.z(m.table);
    var table = e.api.get_named_global(e.m, name);
    if (table == null) {
        const slots = mem.alloc(e.names.allocator(), ?*llvm.Value, m.slots.len).!;
        for (m.slots, 0..) |f, i| slots[i] = if (f) |fp| e.declare(fp).func else e.null_ptr(); // 空的槽：只贴在调用处的方法（收 fmt.Interp 的）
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

fn slice(e: *Emitter, x: *hir.Expr, s: hir.SliceOf) Val {
    var ptr: *llvm.Value = undefined;
    var len: ?*llvm.Value = null;
    var elem: *llvm.Type = undefined;
    switch (s.base.ty.data) {
        .array => |a| {
            ptr = place(e, s.base);
            len = e.usize_const(a.len);
            elem = e.mem_type(a.elem);
        },
        .pointer => |p| { // [*]T：长度不知道，只查 lo <= hi
            ptr = value(e, s.base).a.?;
            elem = e.mem_type(p.elem);
        },
        else => {
            const v = value(e, s.base);
            ptr = v.a.?;
            len = v.b;
            elem = e.mem_type(s.base.ty.data.slice.elem);
        },
    }
    const lo = value(e, s.lo).a.?;
    const hi = if (s.hi) |h| value(e, h).a.? else len.?;
    if (e.opts.checks) {
        const ok = if (len) |n| e.api.build_and(e.b, e.api.build_i_cmp(e.b, .ule, lo, hi, ""), e.api.build_i_cmp(e.b, .ule, hi, n, ""), "") else e.api.build_i_cmp(e.b, .ule, lo, hi, "");
        e.require(ok) {
            const u = e.usize_t();
            const f = e.runtime("bs_panic_slice", e.void_t(), &.{ u, u, u, e.ptr_t(), e.int_t(32) }, true);
            _ = e.call_rt(f, &.{ lo, hi, len orelse hi, e.file_name(x.span), e.i32_const(e.line(x.span)) });
        }
    }
    return .{ .a = gep1(e, elem, ptr, lo), .b = e.api.build_nuw_sub(e.b, hi, lo, "") };
}

// ---------------------------------------------------------------- 调用

pub fn call(e: *Emitter, c: hir.Call, dst: ?*llvm.Value) Val {
    if (e.dbg) |d| d.call_count += 1;
    const info = e.declare(c.callee).*; // 拷一份：生成实参时会声明别的函数，表长了就挪地方
    if (info.c) |l| return cabi.c_call(e, l, c.callee.ty.?.data.function, info.func, .{ .expressions = c.args }, dst);
    const r = call_with(e, info.ty, info.func, info.sret, c.callee.ty.?.data.function.ret, c.args, null, dst);
    if (e.last_call) |ci| e.param_attrs(ci, true, c.callee.ty.?.data.function, info.sret, info.first); // 同 C++ 版：调用上带着函数的属性
    return r;
}

// s.name()：从函数表里取出槽，第一个实参是接口值的上下文
fn iface_call(e: *Emitter, c: *hir.IfaceCall, dst: ?*llvm.Value) Val {
    if (e.dbg) |d| d.call_count += 1;
    const v = value(e, c.iface);
    var sret = false;
    const fty = e.lower_fn(c.sig.data.function, &sret, null);
    const slot = gep1(e, e.ptr_t(), v.b.?, e.usize_const(c.slot));
    const fp = e.api.build_load2(e.b, e.ptr_t(), slot, "");
    e.api.set_alignment(fp, 8);
    return call_with(e, fty, fp, sret, c.sig.data.function.ret, c.args, v.a, dst);
}

// 调一个值：Fn（函数指针是前一半，上下文是后一半、排在实参前面）或者 *fn（就是函数指针）
fn call_value(e: *Emitter, c: *hir.CallValue, dst: ?*llvm.Value) Val {
    if (e.dbg) |d| d.call_count += 1;
    const v = value(e, c.callee);
    if (!c.closure) { // *fn：按 C 的约定调（签名 C 里写不出来的照 basalt 之间的）
        if (cabi.lower(e, c.lowered, false)) |l| return cabi.c_call(e, l, c.lowered.data.function, v.a.?, .{ .expressions = c.args }, dst);
    }
    var sret = false;
    const fty = e.lower_fn(c.lowered.data.function, &sret, null);
    return call_with(e, fty, v.a.?, sret, c.lowered.data.function.ret, c.args, if (c.closure) v.b else null, dst);
}

// 照调用约定排实参、调用、取结果；leading 是排在实参前面的一个（接口值、Fn 的上下文）
fn call_with(e: *Emitter, fty: *llvm.Type, callee: *llvm.Value, has_sret: bool, ret_type: *Type, call_args: []*hir.Expr, leading: ?*llvm.Value, dst: ?*llvm.Value) Val {
    var args: List(?*llvm.Value) = .{};
    defer args.deinit(e.a);
    var sret: ?*llvm.Value = null;
    if (has_sret) {
        sret = dst orelse e.new_slot(ret_type, "ret");
        args.push(e.a, sret).!;
    }
    if (leading) |l| args.push(e.a, l).!;
    for (call_args) |a| {
        switch (e.cat(a.ty)) {
            .scalar => args.push(e.a, value(e, a).a).!,
            .pair => {
                const v = value(e, a);
                args.push(e.a, v.a).!;
                args.push(e.a, v.b).!;
            },
            .aggregate => { // 参数不能改：调用方拷一份传地址（LLVM 能证明原值没变时去掉拷贝）
                const tmp = e.new_slot(a.ty, "arg");
                emit_into(e, a, tmp);
                args.push(e.a, tmp).!;
            },
            .none => _ = emit(e, a),
        }
    }
    return call_ready(e, fty, callee, ret_type, args.items, sret, dst);
}

// 实参已排好，按 Basalt 的调用约定生成调用和返回值。
pub fn call_ready(e: *Emitter, fty: *llvm.Type, callee: *llvm.Value, ret_type: *Type, args: []?*llvm.Value, sret: ?*llvm.Value, dst: ?*llvm.Value) Val {
    const has_sret = sret != null;
    const ci = e.api.build_call2(e.b, fty, callee, args.ptr, args.len as u32, "");
    if (has_sret) e.mark_sret(ci, ret_type); // 直接调、经接口、经值调都在这里标（直接调的再由 param_attrs 补上别的属性）
    e.last_call = ci;
    if (ret_type.data == .noreturn) {
        _ = e.api.build_unreachable(e.b);
        e.dead_block();
        return .{};
    }
    switch (e.cat(ret_type)) {
        .scalar => return .{ .a = ci },
        .pair => return .{ .a = e.api.build_extract_value(e.b, ci, 0, ""), .b = e.api.build_extract_value(e.b, ci, 1, "") },
        .aggregate => {
            if (dst) |d| {
                if (d != sret.?) e.store(d, ret_type, .{ .a = sret });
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
    const api = e.api;
    const at = api.type_of(a);
    const nt = api.type_of(n0);
    const entry = api.get_insert_block(e.b).?;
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
    const odd_end = api.get_insert_block(e.b).?;
    e.br(next);
    e.at_end(next);
    const r2 = e.phi(at, &.{ r, r1 }, &.{ head, odd_end });
    const k1 = api.build_l_shr(e.b, k, e.const_like(nt, 1), "");
    _ = e.cond_br(api.build_i_cmp(e.b, .ne, k1, api.const_null(nt), ""), square, done);
    e.at_end(square);
    const p1 = binop(e, .mul, vt, p, p, vt, s);
    const square_end = api.get_insert_block(e.b).?;
    e.br(head);
    var rs = [_]?*llvm.Value{ e.const_like(at, 1), r2 };
    var ps = [_]?*llvm.Value{ a, p1 };
    var ks = [_]?*llvm.Value{ n0, k1 };
    var from = [_]?*llvm.BasicBlock{ entry, square_end };
    api.add_incoming(r, &rs, &from, 2);
    api.add_incoming(p, &ps, &from, 2);
    api.add_incoming(k, &ks, &from, 2);
    e.at_end(done);
    return r2;
}

pub fn binop(e: *Emitter, op: hir.BinOp, vt: *Type, a: *llvm.Value, c: *llvm.Value, rhs_t: *Type, s: Span) *llvm.Value {
    const t = types.scalar_of(vt);
    const api = e.api;
    if (vt.data == .pointer) { // [*]T 的普通加减和复合赋值都按元素偏移
        const n = if (op == .sub) api.build_neg(e.b, c, "") else c;
        var idx = [_]?*llvm.Value{n};
        return api.build_gep2(e.b, e.mem_type(vt.data.pointer.elem), a, &idx, 1, "");
    }
    if (t.data == .float) {
        return e.fp(switch (op) {
            .add => api.build_f_add(e.b, a, c, ""),
            .sub => api.build_f_sub(e.b, a, c, ""),
            .mul => api.build_f_mul(e.b, a, c, ""),
            .div => api.build_f_div(e.b, a, c, ""),
            else => return a,
        });
    }
    const it = types.int_repr(t); // 整数；@flags 的枚举按它的标签做 | & ^；bool 只有 & | ^（没有 it）
    const sg = it != null and it.?.data.int.is_signed;
    const at = api.type_of(a);
    switch (op) {
        .add, .sub, .mul => {
            if (e.opts.checks) {
                const name = switch (op) {
                    .add => if (sg) "llvm.sadd.with.overflow" else "llvm.uadd.with.overflow",
                    .sub => if (sg) "llvm.ssub.with.overflow" else "llvm.usub.with.overflow",
                    else => if (sg) "llvm.smul.with.overflow" else "llvm.umul.with.overflow",
                };
                const r = e.call_intrinsic(name, &.{at}, &.{ a, c });
                e.require(api.build_not(e.b, api.build_extract_value(e.b, r, 1, ""), "")) {
                    e.panic("integer overflow", s);
                }
                return api.build_extract_value(e.b, r, 0, "");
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
            // 除以 0 所有档都查；INT_MIN / -1 按回绕（商是 INT_MIN、余数是 0，syntax.md 第 2.2 节）
            const zero = api.const_null(at);
            e.require(api.build_i_cmp(e.b, .ne, c, zero, "")) {
                e.panic("division by zero", s);
            }
            if (!sg) return if (op == .div) api.build_u_div(e.b, a, c, "") else api.build_u_rem(e.b, a, c, "");
            const m1 = api.build_i_cmp(e.b, .eq, c, api.const_all_ones(at), "");
            const safe = api.build_select(e.b, m1, e.const_like(at, 1), c, "");
            if (op == .div) return api.build_select(e.b, m1, api.build_neg(e.b, a, ""), api.build_s_div(e.b, a, safe, ""), "");
            return api.build_select(e.b, m1, zero, api.build_s_rem(e.b, a, safe, ""), "");
        },
        .band => return api.build_and(e.b, a, c, ""),
        .bor => return api.build_or(e.b, a, c, ""),
        .bxor => return api.build_xor(e.b, a, c, ""),
        .shl, .shr => {
            // 位数的类型可以和左边不一样；位数 >= 位宽：debug 档停，release 档取模
            const bits = it.?.data.int.bits;
            var n = api.build_int_cast2(e.b, c, at, 0, "");
            if (e.opts.checks) {
                const nbits = types.scalar_of(rhs_t).data.int.bits;
                const amount = if (nbits < 64) api.build_z_ext(e.b, c, e.same_shape(api.type_of(c), e.int_t(64)), "") else c;
                e.require(api.build_i_cmp(e.b, .ult, amount, e.const_like(api.type_of(amount), bits), "")) {
                    e.panic("shift amount is too large", s);
                }
            } else {
                n = if (bits & (bits - 1) == 0) api.build_and(e.b, n, e.const_like(at, bits - 1), "") else api.build_u_rem(e.b, n, e.const_like(at, bits), "");
            }
            if (op == .shl) return api.build_shl(e.b, a, n, "");
            return if (sg) api.build_a_shr(e.b, a, n, "") else api.build_l_shr(e.b, a, n, "");
        },
        .pow => return int_pow(e, vt, a, c, s),
        // 饱和运算：LLVM 现成的内建（乘法是比例为 0 的定点饱和乘）
        .add_sat => return e.call_intrinsic(if (sg) "llvm.sadd.sat" else "llvm.uadd.sat", &.{at}, &.{ a, c }),
        .sub_sat => return e.call_intrinsic(if (sg) "llvm.ssub.sat" else "llvm.usub.sat", &.{at}, &.{ a, c }),
        .mul_sat => return e.call_intrinsic(if (sg) "llvm.smul.fix.sat" else "llvm.umul.fix.sat", &.{at}, &.{ a, c, e.i32_const(0) }),
        .shl_sat => {
            const bits = it.?.data.int.bits;
            const n = api.build_int_cast2(e.b, c, at, 0, "");
            // 位数超过位宽也是饱和（LLVM 的 sshl.sat 要位数小于位宽）
            const big = api.build_i_cmp(e.b, .uge, n, e.const_like(at, bits), "");
            const safe = api.build_select(e.b, big, e.const_like(at, bits - 1), n, "");
            const r = e.call_intrinsic(if (sg) "llvm.sshl.sat" else "llvm.ushl.sat", &.{at}, &.{ a, safe });
            const zero = api.const_null(at);
            const one = e.const_like(at, 1);
            const smax = api.build_l_shr(e.b, api.const_all_ones(at), one, ""); // 0111…
            const smin = api.build_not(e.b, smax, ""); // 1000…
            const ext = if (sg) api.build_select(e.b, api.build_i_cmp(e.b, .slt, a, zero, ""), smin, smax, "") else api.const_all_ones(at);
            const sat = api.build_select(e.b, api.build_i_cmp(e.b, .eq, a, zero, ""), zero, ext, "");
            return api.build_select(e.b, big, sat, r, "");
        },
    }
}

fn unop(e: *Emitter, x: *hir.Expr, u: hir.Unary) *llvm.Value {
    const v = value(e, u.operand).a.?;
    const api = e.api;
    switch (u.op) {
        .not, .bnot => return api.build_not(e.b, v, ""),
        .neg_wrap => return api.build_neg(e.b, v, ""),
        .neg => {
            if (types.scalar_of(x.ty).data == .float) return e.fp(api.build_f_neg(e.b, v, ""));
            if (e.opts.checks) {
                const r = e.call_intrinsic("llvm.ssub.with.overflow", &.{api.type_of(v)}, &.{ api.const_null(api.type_of(v)), v });
                e.require(api.build_not(e.b, api.build_extract_value(e.b, r, 1, ""), "")) {
                    e.panic("integer overflow", x.span);
                }
                return api.build_extract_value(e.b, r, 0, "");
            }
            return api.build_nsw_neg(e.b, v, "");
        },
    }
}

fn compare(e: *Emitter, c: hir.Compare) *llvm.Value {
    const t = types.scalar_of(c.lhs.ty); // 向量逐个分量比，得到 <N x i1>
    if (t.data == .slice) return str_equal(e, c); // 字符串：比内容
    const a = value(e, c.lhs).a.?;
    const d = value(e, c.rhs).a.?;
    const api = e.api;
    if (t.data == .float) {
        const p: llvm.RealPredicate = switch (c.op) {
            .eq => .oeq,
            .ne => .une,
            .lt => .olt,
            .le => .ole,
            .gt => .ogt,
            .ge => .oge,
        };
        return e.fp(api.build_f_cmp(e.b, p, a, d, ""));
    }
    return int_compare(e, c.op, t, a, d);
}

pub fn int_compare(e: *Emitter, op: hir.CmpOp, t: *Type, a: *llvm.Value, d: *llvm.Value) *llvm.Value {
    const it = types.int_repr(t);
    const sg = it != null and it.?.data.int.is_signed;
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
fn str_equal(e: *Emitter, c: hir.Compare) *llvm.Value {
    const a = value(e, c.lhs);
    const d = value(e, c.rhs);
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
    return if (c.op == .eq) r else e.api.build_not(e.b, r, "");
}

fn cast_value(e: *Emitter, x: *hir.Expr, c: hir.Cast) Val {
    const v = value(e, c.value);
    const from = types.scalar_of(c.value.ty); // 向量按分量的类型转（转换指令逐个分量）
    const to = types.scalar_of(x.ty);
    const tt = e.value_type(x.ty);
    const api = e.api;
    switch (c.kind) {
        .int_resize => {
            const fi = types.int_repr(from).?.data.int;
            const ti = types.int_repr(to).?.data.int;
            const xv = v.a.?;
            const r = if (ti.bits < fi.bits) api.build_trunc(e.b, xv, tt, "") else if (ti.bits > fi.bits) (if (fi.is_signed) api.build_s_ext(e.b, xv, tt, "") else api.build_z_ext(e.b, xv, tt, "")) else xv;
            if (c.checked and e.opts.checks) {
                // 装不装得下：截断的看截完再扩回来是不是原值；同宽或变宽、符号变了的看是不是负数
                var ok: ?*llvm.Value = null;
                if (ti.bits < fi.bits) {
                    const back = if (ti.is_signed) api.build_s_ext(e.b, r, api.type_of(xv), "") else api.build_z_ext(e.b, r, api.type_of(xv), "");
                    ok = api.build_i_cmp(e.b, .eq, back, xv, "");
                } else if (fi.is_signed and !ti.is_signed) {
                    ok = api.build_i_cmp(e.b, .sge, xv, api.const_null(api.type_of(xv)), "");
                } else if (!fi.is_signed and ti.is_signed and ti.bits == fi.bits) {
                    ok = api.build_i_cmp(e.b, .sge, xv, api.const_null(api.type_of(xv)), "");
                }
                if (ok) |o| {
                    e.require(o) {
                        e.panic("integer cast doesn't fit", x.span);
                    }
                }
            }
            return .{ .a = r };
        },
        .int_to_float => return .{ .a = if (from.data.int.is_signed) api.build_si_to_fp(e.b, v.a, tt, "") else api.build_ui_to_fp(e.b, v.a, tt, "") },
        // 越界饱和、NaN 变 0（syntax.md 第 2.1 节；就是 llvm.fptosi.sat）。GPU 的模块里自己展开：SPIR-V 的后端把 .sat 出成带
        // SaturatedConversion 的转换，那是 OpenCL（Kernel）才有的
        .float_to_int => {
            const sg = types.scalar_of(to).data.int.is_signed;
            if (e.opts.platform.is_gpu()) return .{ .a = saturate_float_to_int(e, v.a.?, tt, types.scalar_of(to).data.int.bits, sg) };
            return .{ .a = e.call_intrinsic(if (sg) "llvm.fptosi.sat" else "llvm.fptoui.sat", &.{ tt, api.type_of(v.a) }, &.{v.a}) };
        },
        .float_resize => {
            const fb = types.scalar_of(from).data.float.bits();
            const tb = types.scalar_of(to).data.float.bits();
            if (fb < tb) return .{ .a = api.build_fp_ext(e.b, v.a, tt, "") };
            if (fb > tb) return .{ .a = api.build_fp_trunc(e.b, v.a, tt, "") };
            // f16 ↔ bf16：一样宽，fpext / fptrunc 都不收，经 f32（两步都精确地对着 f32，只在最后一步舍入）
            const f = api.float_type_in_context(e.ctx);
            const mid = if (api.get_type_kind(tt) == .vector) api.vector_type(f, api.get_vector_size(tt)) else f;
            return .{ .a = api.build_fp_trunc(e.b, api.build_fp_ext(e.b, v.a, mid, ""), tt, "") };
        },
        .bool_to_int => return .{ .a = api.build_z_ext(e.b, v.a, tt, "") },
        .array_ptr_to_slice => return .{ .a = v.a, .b = e.usize_const(from.data.pointer.elem.data.array.len) },
        .slice_to_const, .ptr_cast, .error_set, .reinterpret => return v,
        .slice_ptr => return .{ .a = v.a },
        .closure_ctx => return .{ .a = v.b },
        .array_vector => { // 按内存里的样子：数组的地址上按元素的对齐读整个向量，或者写进一个数组的栈槽
            if (x.ty.data == .vector) return .{ .a = e.load_vector(v.a.?, x.ty, e.align_of(x.ty.data.vector.elem)) };
            const vf = c.value.ty;
            const slot = e.new_slot(x.ty, "arr");
            e.store_vector(slot, vf, v.a.?, e.align_of(vf.data.vector.elem));
            return .{ .a = slot };
        },
        .int_to_enum => {
            // 先在原来的位宽上查是不是一个成员的值，再转成标签的位宽
            const fi = types.int_repr(from).?.data.int;
            const et = to.data.enum_;
            const tag = et.tag.?.data.int;
            const xv = v.a.?;
            const xt = api.type_of(xv);
            if (c.checked and e.opts.checks) {
                var ok = e.bool_const(false);
                for (et.members.items) |m| {
                    const w = wrap(m.value, fi.bits, tag.is_signed); // 成员的值放进原来的位宽
                    if (wrap(w, tag.bits, tag.is_signed) != m.value) continue; // 原来的位宽放不下这个成员
                    ok = api.build_or(e.b, ok, api.build_i_cmp(e.b, .eq, xv, e.int_const(xt, w), ""), "");
                }
                e.require(ok) {
                    e.panic("the integer is not a value of the enum ('as' to an enum)", x.span);
                }
            }
            if (tag.bits < fi.bits) return .{ .a = api.build_trunc(e.b, xv, tt, "") };
            if (tag.bits > fi.bits) return .{ .a = if (fi.is_signed) api.build_s_ext(e.b, xv, tt, "") else api.build_z_ext(e.b, xv, tt, "") };
            return .{ .a = xv };
        },
    }
}

// v 截到 bits 位再按 signed 扩回来（bits 不超过 128）
fn wrap(v: i128, bits: u32, signed: bool) i128 {
    if (bits >= 128) return v;
    const shift = (128 - bits) as u7;
    if (signed) return (v << shift) >> shift;
    return ((v as u128 << shift) >> shift) as i128;
}

// ---------------------------------------------------------------- #expect、内建

// #expect / #expect_error（build.md 第 3 节）：调运行时的 bs_expect_*，不成立时它打出原文和两边的值、返回 error.expect_failed 的编号；
// 值就是 E!void（错误编号）。C 的 bool、uint16_t 参数同 clang 标 zeroext
fn expect(e: *Emitter, x: *hir.Expr, ex: *hir.Expect) *llvm.Value {
    const api = e.api;
    const ok = value(e, ex.ok).a.?;
    const p = e.ptr_t();
    const t1 = e.int_t(1);
    const t16 = e.int_t(16);
    const t32 = e.int_t(32);
    const t64 = e.int_t(64);
    const code = api.const_int(t16, e.error_code("expect_failed"), 0);
    const text = e.string_global(ex.text);
    const file = e.file_name(x.span);
    const ln = e.i32_const(e.line(x.span));
    const op = e.string_global(switch (ex.op) {
        .eq => "==",
        .ne => "!=",
        .lt => "<",
        .le => "<=",
        .gt => ">",
        .ge => ">=",
    });
    var name: []const u8 = "bs_expect";
    var ps: List(?*llvm.Type) = .{};
    defer ps.deinit(e.a);
    var vs: List(?*llvm.Value) = .{};
    defer vs.deinit(e.a);
    ps.append_slice(e.a, &.{ t1, t16, p }).!;
    vs.append_slice(e.a, &.{ ok, code, text }).!;
    switch (ex.kind) {
        .plain => {},
        .i64_, .u64_ => {
            name = if (ex.kind == .i64_) "bs_expect_i64" else "bs_expect_u64";
            const sg: i32 = if (ex.kind == .i64_) 1 else 0;
            const l = api.build_int_cast2(e.b, value(e, ex.lhs.?).a, t64, sg, "");
            const r = api.build_int_cast2(e.b, value(e, ex.rhs.?).a, t64, sg, "");
            ps.append_slice(e.a, &.{ t64, p, t64 }).!;
            vs.append_slice(e.a, &.{ l, op, r }).!;
        },
        .f64_ => {
            name = "bs_expect_f64";
            const dbl = api.double_type_in_context(e.ctx);
            ps.append_slice(e.a, &.{ dbl, p, dbl }).!;
            vs.append_slice(e.a, &.{ api.build_fp_cast(e.b, value(e, ex.lhs.?).a, dbl, ""), op, api.build_fp_cast(e.b, value(e, ex.rhs.?).a, dbl, "") }).!;
        },
        .bool_, .ptr => {
            name = if (ex.kind == .bool_) "bs_expect_bool" else "bs_expect_ptr";
            const t = if (ex.kind == .bool_) t1 else p;
            ps.append_slice(e.a, &.{ t, p, t }).!;
            vs.append_slice(e.a, &.{ value(e, ex.lhs.?).a, op, value(e, ex.rhs.?).a }).!;
        },
        .str => {
            name = "bs_expect_str";
            const l = value(e, ex.lhs.?);
            const r = value(e, ex.rhs.?);
            ps.append_slice(e.a, &.{ p, e.usize_t(), p, p, e.usize_t() }).!; // size_t 的长度
            vs.append_slice(e.a, &.{ l.a, l.b, op, r.a, r.b }).!;
        },
        .error_ => {
            name = "bs_expect_error_cmp";
            ps.append_slice(e.a, &.{ t16, p, t16, p }).!;
            vs.append_slice(e.a, &.{ value(e, ex.lhs.?).a, op, value(e, ex.rhs.?).a, e.error_names() }).!;
        },
        .error_union => {
            name = "bs_expect_error";
            ps.append_slice(e.a, &.{ t16, t16, p }).!;
            vs.append_slice(e.a, &.{ value(e, ex.lhs.?).a, value(e, ex.rhs.?).a, e.error_names() }).!;
        },
    }
    ps.append_slice(e.a, &.{ p, t32 }).!;
    vs.append_slice(e.a, &.{ file, ln }).!;
    debug.at(e, x.span);
    const f = e.runtime(name, t16, ps.items, false);
    const ci = e.call_rt(f, vs.items);
    for (ps.items, 0..) |t, k| {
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
    return api.build_xor(e.b, api.build_trunc(e.b, r, i64, ""), api.build_trunc(e.b, api.build_l_shr(e.b, r, api.const_int(i128, 64, 0), ""), i64, ""), "");
}

fn hash_u64(e: *Emitter, x: *llvm.Value) *llvm.Value {
    const i64 = e.int_t(64);
    const g = e.api.get_named_global(e.m, "bs_hash_seed") orelse e.api.add_global(e.m, i64, "bs_hash_seed");
    const seed = e.api.build_load2(e.b, i64, g, "");
    return mix64(e, e.api.build_xor(e.b, x, seed, ""), 0x8bb84b93962eacc9);
}

fn hash_bytes(e: *Emitter, p: *llvm.Value, n: *llvm.Value) *llvm.Value {
    const f = e.runtime("bs_hash_bytes", e.int_t(64), &.{ e.ptr_t(), e.usize_t() }, false); // size_t n
    return e.call_rt(f, &.{ p, n });
}

fn hash(e: *Emitter, x: *hir.Expr, h: hir.Hash) *llvm.Value {
    const api = e.api;
    const i64 = e.int_t(64);
    switch (h.kind) {
        .u64_ => {
            var v = value(e, h.a).a.?;
            debug.at(e, x.span);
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
                while (k < bits) : (k += 64) acc = api.build_xor(e.b, acc, api.build_trunc(e.b, api.build_l_shr(e.b, v, api.const_int(api.type_of(v), k, 0), ""), i64, ""), "");
                v = acc;
            } else if (bits < 64) {
                v = api.build_z_ext(e.b, v, i64, "");
            }
            return hash_u64(e, v);
        },
        .f64_ => {
            var v = value(e, h.a).a.?;
            debug.at(e, x.span);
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
            if (api.type_of(v) != dbl) v = api.build_fp_ext(e.b, v, dbl, "");
            const zero = api.const_real(dbl, 0.0);
            v = api.build_select(e.b, api.build_f_cmp(e.b, .oeq, v, zero, ""), zero, v, ""); // -0.0 和 0.0 相等，哈希也要一样
            return hash_u64(e, api.build_bit_cast(e.b, v, i64, ""));
        },
        .bytes => {
            const s = value(e, h.a);
            debug.at(e, x.span);
            return hash_bytes(e, s.a.?, s.b.?);
        },
        .mix => {
            const a = value(e, h.a).a;
            const b = value(e, h.b.?).a;
            debug.at(e, x.span);
            return mix64(e, api.build_xor(e.b, a, b, ""), 0x4b33a62ed433d4a3);
        },
    }
}

fn intrinsic(e: *Emitter, x: *hir.Expr, it: hir.Intrinsic) Val {
    return intrinsics.intrinsic(e, x, it);
}

// #asm（syntax.md 第 19.3 节）：输入按值的类型传，输出是返回值；模板、约束串检查时已经转成 LLVM 的写法
fn inline_asm(e: *Emitter, x: *hir.Expr, a: hir.Asm) Val {
    const api = e.api;
    const al = e.names.allocator();
    const ps = mem.alloc(al, ?*llvm.Type, a.args.len).!;
    const vs = mem.alloc(al, ?*llvm.Value, a.args.len).!;
    for (a.args, 0..) |arg, i| {
        vs[i] = value(e, arg).a.?;
        ps[i] = e.value_type(arg.ty);
    }
    const void_out = x.ty.data == .void_;
    const fty = api.function_type(if (void_out) e.void_t() else e.value_type(x.ty), ps.ptr, a.args.len as u32, 0);
    const ia = api.get_inline_asm(fty, a.template.ptr, a.template.len, a.constraints.ptr, a.constraints.len, if (a.side_effects) 1 else 0, 0, .att, 0);
    const r = api.build_call2(e.b, fty, ia, vs.ptr, a.args.len as u32, "");
    return if (void_out) .{} else .{ .a = r };
}

// 浮点饱和地转成 bits 位的整数（同 llvm.fpto[su]i.sat，照 LLVM 的 expandFP_TO_INT_SAT）：先直接转，低于下界的给最小值、
// 不低于上界（2 的幂，浮点里精确）的给最大值、NaN 给 0（经 llvm.spv.isnan：fcmp uno 在 SPIR-V 里是 OpUnordered，只有 Kernel 有；优化会把 x != x 规整成它）——在范围里的转换是有定义的，不在的那一支 select 不选
fn saturate_float_to_int(e: *Emitter, x: *llvm.Value, it: *llvm.Type, bits: u32, signed: bool) *llvm.Value {
    const api = e.api;
    const ft = api.type_of(x);
    const fs = if (api.get_type_kind(ft) == .vector) api.get_element_type(ft).? else ft;
    const lo_f: f64 = if (signed) -pow2(bits - 1) else 0.0;
    const hi_f = pow2(if (signed) bits - 1 else bits);
    const min_i: u64 = if (signed) (1 as u64) << ((bits - 1) as u6) else 0;
    const max_i: u64 = if (signed) min_i - 1 else if (bits == 64) ~(0 as u64) else ((1 as u64) << (bits as u6)) - 1;
    const lo = e.splat_like(ft, api.const_real(fs, lo_f));
    const hi = e.splat_like(ft, api.const_real(fs, hi_f));
    var r = if (signed) api.build_fp_to_si(e.b, x, it, "") else api.build_fp_to_ui(e.b, x, it, "");
    r = api.build_select(e.b, api.build_f_cmp(e.b, .olt, x, lo, ""), e.const_like(it, min_i), r, "");
    r = api.build_select(e.b, api.build_f_cmp(e.b, .oge, x, hi, ""), e.const_like(it, max_i), r, "");
    return api.build_select(e.b, e.call_intrinsic("llvm.spv.isnan", &.{ft}, &.{x}), api.const_null(it), r, "");
}

// 2 的 n 次方（浮点里精确）
fn pow2(n: u32) f64 {
    var p: f64 = 1;
    for (0..n) |_| p *= 2;
    return p;
}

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

// 两条生成路径共享标签的物理布局和检查。变体下标与用户指定的枚举值可以不同。
pub fn union_tag(e: *Emitter, t: *Type, base: *llvm.Value) Val {
    const ptr = e.api.build_struct_gep2(e.b, e.union_type(t), base, 0, "");
    if (e.low_align.get(base)) |low| e.low_align.put(e.a, ptr, low).!;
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
    if (e.low_align.get(base)) |low| e.low_align.put(e.a, ptr, low).!;
    return ptr;
}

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
            for f, i in fields, [0..) {
                // anyval 的字段（#StructField 的 .default）运行时只占一个字节的位置：不存（以前按值自己的类型存，u32 的默认值写出了界、
                // 在 MIPS 上是不对齐的存储，qemu 里 SIGBUS）
                if (decl[i].ty.data == .anyval) continue;
                emit_into(e, f, e.field_addr(x.ty, dst, i));
            }
        },
        .array_init => |elems| {
            const lt = e.mem_type(x.ty);
            for el, i in elems, [0..) { emit_into(e, el, gep2(e, lt, dst, 0, i)); }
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
            init_variant(e, x.ty, dst, u.variant);
            if (u.payload) |p| emit_into(e, p, variant_addr(e, x.ty, dst, u.variant, false, x.span));
        },
        .stmt_expr => |se| {
            stmts.block(e, se.body);
            if (e.terminated()) e.dead_block();
            emit_into(e, se.value.!, dst);
        },
        .opt_wrap => |v| {
            emit_into(e, v, e.part_addr(x.ty, dst, 0));
            e.write_status(x.ty, dst, e.bool_const(true));
        },
        .opt_none => e.fill(dst, 0, x.ty),
        .err_wrap_ok => |v| {
            emit_into(e, v.!, e.part_addr(x.ty, dst, 0));
            e.write_status(x.ty, dst, e.api.const_int(e.int_t(16), 0, 0));
        },
        .err_wrap_err => |code| {
            const cv = value(e, code).a.!;
            e.fill(dst, 0, x.ty);
            e.write_status(x.ty, dst, cv);
        },
        .if_expr => |i| {
            const then = e.new_block("if.then");
            const els = e.new_block("if.else");
            const end = e.new_block("if.end");
            _ = coverage.cond_br(e, value(e, i.cond).a.!, then, els, i.cond);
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
                e.copy(dst, src, x.ty);
                e.vol = false;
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

// 位置的地址
pub fn place(e: *Emitter, x: *hir.Expr) *llvm.Value {
    switch (x.data) {
        .local => |l| return e.locals.get(l).!,
        .intrinsic => |it| return intrinsic(e, x, it).a.!, // 放在内存里的结果：临时的地址
        .await_ => |aw| return coro.await_task(e, x, aw).a.!, // 同上（放掉帧之前拷出来的临时）
        .global => |g| return global_address(e, g),
        .deref => |p| return value(e, p).a.!,
        .field => |f| {
            const base = place_or_temp(e, f.base);
            return e.field_addr(f.base.ty, base, f.index);
        },
        .payload => |p| return variant_addr(e, p.base.ty, place_or_temp(e, p.base), p.variant, p.checked, x.span),
        .stmt_expr => |se| {
            stmts.block(e, se.body);
            if (e.terminated()) e.dead_block();
            return place(e, se.value.!);
        },
        .err_value => |eu| return e.part_addr(eu.ty, place_or_temp(e, eu), 0),
        .opt_value => |o| return optional_addr(e, o.opt.ty, place_or_temp(e, o.opt), o.checked, hir.is_volatile(o.opt), x.span),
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
            const h = value(e, ix.base).a.!;
            const i = e.api.build_int_cast2(e.b, value(e, ix.index).a.!, e.int_t(32), 0, "");
            const p11 = e.api.pointer_type_in_context(e.ctx, 11);
            return e.call_intrinsic("llvm.spv.resource.getpointer", &.{ p11, e.api.type_of(h), e.int_t(32) }, &.{ h, i });
        },
        .vector => |v| {
            // 向量的一个分量：第 i 个在 i 倍分量大小的地方；底下不是变量的先放进临时的，SROA 会换成 extractelement / insertelement
            const base = place_or_temp(e, ix.base);
            return gep1(e, e.mem_type(v.elem), base, value(e, ix.index).a.!);
        },
        .array => return array_element(e, bt, place_or_temp(e, ix.base), value(e, ix.index).a.!, ix.checked, x.span),
        .slice => {
            const s = value(e, ix.base);
            const i = value(e, ix.index).a.!;
            if (ix.checked and e.opts.checks) bounds(e, i, s.b.!, x.span);
            return gep1(e, e.mem_type(x.ty), s.a.!, i);
        },
        else => { // [*]T
            const p = value(e, ix.base).a.!;
            return gep1(e, e.mem_type(x.ty), p, value(e, ix.index).a.!);
        },
    }
}

pub fn array_element(e: *Emitter, t: *Type, base: *llvm.Value, i: *llvm.Value, checked: bool, at: Span) *llvm.Value {
    if (checked and e.opts.checks) bounds(e, i, e.usize_const(t.data.array.len), at);
    const p = gep2_v(e, e.mem_type(t), base, i);
    if (e.low_align.get(base)) |low| e.low_align.put(e.a, p, low).!;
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

// E!T 的错误编号（0 是没错）
fn err_code_of(e: *Emitter, eu: *hir.Expr) *llvm.Value {
    return switch (e.cat(eu.ty)) {
        .scalar => value(e, eu).a.!,
        .pair => value(e, eu).b.!,
        else => e.read_status(eu.ty, place_or_temp(e, eu), hir.is_volatile(eu)),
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

// 取载荷地址时在同一位置检查标记，保留原对象的可写性和对齐。
pub fn optional_addr(e: *Emitter, t: *Type, base: *llvm.Value, checked: bool, vol: bool, span: Span) *llvm.Value {
    if (checked) { // x.!（和过渡期的 x.?）：两档都查
        e.require(e.read_status(t, base, vol), || => {
            e.panic("unwrapped an empty optional ('.!')", span);
        });
    }
    return e.part_addr(t, base, 0);
}

// ?*T 用空指针，其他可寄存器传递的可选值用第二个分量标记存在性。
pub fn optional_value(e: *Emitter, v: Val, checked: bool, span: Span) Val {
    if (checked) {
        const present = v.b orelse e.api.build_is_not_null(e.b, v.a, "");
        e.require(present, || => {
            e.panic(if (v.b == null) "unwrapped a null pointer ('.!')" else "unwrapped an empty optional ('.!')", span);
        });
    }
    return .{ .a = v.a };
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
            if (g.literal(x.ty)) |init| return value(e, init);
            return e.load(place(e, x), x.ty);
        },
        .local, .field, .index, .deref, .payload => return e.load_as(place(e, x), x.ty, hir.is_volatile(x)),
        .tag_of => |b| return union_tag(e, b.ty, place_or_temp(e, b)),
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
            if (o.ty.data.optional.data != .pointer and is_place(o)) return .{ .a = e.read_status(o.ty, place(e, o), hir.is_volatile(o)) };
            switch (e.cat(o.ty)) {
                .scalar => return .{ .a = e.api.build_is_not_null(e.b, value(e, o).a, "") },
                .pair => return .{ .a = value(e, o).b },
                else => return .{ .a = e.read_status(o.ty, place_or_temp(e, o), hir.is_volatile(o)) },
            }
        },
        .opt_value => |o| {
            if (e.cat(o.opt.ty) == .aggregate or is_place(x)) return e.load_as(place(e, x), x.ty, hir.is_volatile(x));
            return optional_value(e, value(e, o.opt), o.checked, x.span);
        },
        .error_const => |name| return .{ .a = e.api.const_int(e.int_t(16), e.error_code(name), 0) },
        .err_wrap_ok => |v| {
            const u = x.ty.data.error_union;
            if (u.payload.data == .void_) return .{ .a = e.api.const_int(e.int_t(16), 0, 0) };
            if (e.cat(x.ty) == .pair) return .{ .a = value(e, v.!).a, .b = e.api.const_int(e.int_t(16), 0, 0) };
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
                _ = place_or_temp(e, b); // 要算出下标和地址，但不能为了取长度读取整个数组。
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
            const a = value(e, bi.lhs).a.!;
            const c = value(e, bi.rhs).a.!;
            return .{ .a = binop(e, bi.op, x.ty, a, c, bi.rhs.ty, x.span) };
        },
        .unary => |u| return .{ .a = unary(e, u.op, x.ty, value(e, u.operand).a.!, x.span) },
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
        .make_iface => |m| return iface_value(e, value(e, m.ptr).a, m.table, m.slots),
        .size_of => |s| return layout_value(e, s),
        .if_expr => |i| return if_value(e, x, i),
        .array_init => |elems| {
            if (x.ty.data == .vector) return .{ .a = vector_init(e, x, elems) };
            return .{ .a = place_or_temp(e, x) };
        },
        .enum_name => |v| return enum_name(e, v.ty, value(e, v).a.!),
        .intrinsic => |it| return intrinsic(e, x, it),
        .asm => |a| return inline_asm(e, x, a),
        .expect => |ex| return .{ .a = expect(e, x, ex) },
        .hash => |h| return .{ .a = hash(e, x, h) },
        .error_name => |code| return error_text(e, x.ty, value(e, code).a.!),
        .await_ => |aw| return coro.await_task(e, x, aw),
        .type_value, .make_type => return .{ .a = e.api.get_poison(e.ptr_t()) }, // 只在编译期有：检查挡住了，走不到这里
    }
}

// 名字表里放 { 指针, 长度 }，按错误编号取（[0] 空着）。
pub fn error_text(e: *Emitter, ty: *Type, code: *llvm.Value) Val {
    const tab = e.error_slices();
    const p = gep2_v(e, e.api.global_get_value_type(tab), tab, e.api.build_z_ext(e.b, code, e.usize_t(), ""));
    return e.load(p, ty);
}

// .{ … } 当向量：全是常量就是一个常量向量（用值的类型，bool 是 i1），别的一个个 insertelement
fn vector_init(e: *Emitter, x: *hir.Expr, elems: []*hir.Expr) *llvm.Value {
    const xs = mem.alloc(e.names.allocator(), ?*llvm.Value, elems.len).!;
    var all_const = true;
    for el, i in elems, [0..) {
        xs[i] = value(e, el).a;
        all_const = all_const and e.api.is_constant(xs[i]) != 0;
    }
    if (all_const) return e.api.const_vector(xs.ptr, xs.len as u32);
    var v = e.api.get_poison(e.value_type(x.ty));
    for el, i in xs, [0..) { v = e.api.build_insert_element(e.b, v, el, e.usize_const(i), ""); } // 下标同 C++ 版用 i64（LLVM 规范化的写法）
    return v;
}

fn if_value(e: *Emitter, x: *hir.Expr, i: hir.IfExpr) Val {
    const cv = value(e, i.cond).a.!;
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
    const a = value(e, l.lhs).a.!;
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
pub fn enum_name(e: *Emitter, ty: *Type, v: *llvm.Value) Val {
    const et = ty.data.enum_;
    const vt = e.api.type_of(v);
    const end = e.new_block("enum.name.end");
    const other = e.new_block("enum.name.other");
    const sw = e.api.build_switch(e.b, v, other, et.members.items.len as u32);
    var ptrs: List(?*llvm.Value) = .{};
    var lens: List(?*llvm.Value) = .{};
    var from: List(?*llvm.BasicBlock) = .{};
    var seen: List(i128) = .{};
    for m in et.members.items {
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
    const exit_value: Val = .{ .a = e.phi(e.ptr_t(), ptrs.items, from.items), .b = e.phi(e.usize_t(), lens.items, from.items) };
    seen.deinit(e.a);
    from.deinit(e.a);
    lens.deinit(e.a);
    ptrs.deinit(e.a);
    return exit_value;
}

// 接口值：（指针, 函数表）。函数表 linkonce_odr：哪个模块转换就在哪个模块里放一份，链接时只留一份
pub fn iface_value(e: *Emitter, p: ?*llvm.Value, symbol: []const u8, methods: []const ?*hir.Function) Val {
    const name = e.z(symbol);
    var table = e.api.get_named_global(e.m, name);
    if (table == null) {
        const slots = mem.alloc(e.names.allocator(), ?*llvm.Value, methods.len).!;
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
            ptr = value(e, s.base).a.!;
            elem = e.mem_type(p.elem);
        },
        else => {
            const v = value(e, s.base);
            ptr = v.a.!;
            len = v.b;
            elem = e.mem_type(s.base.ty.data.slice.elem);
        },
    }
    const lo = value(e, s.lo).a.!;
    const hi = if (s.hi) |h| value(e, h).a.! else len.!;
    return slice_value(e, elem, ptr, len, lo, hi, x.span);
}

pub fn slice_value(e: *Emitter, elem: *llvm.Type, ptr: *llvm.Value, len: ?*llvm.Value, lo: *llvm.Value, hi: *llvm.Value, span: Span) Val {
    if (e.opts.checks) {
        const ok = if (len != null) e.api.build_and(e.b, e.api.build_i_cmp(e.b, .ule, lo, hi, ""), e.api.build_i_cmp(e.b, .ule, hi, len, ""), "") else e.api.build_i_cmp(e.b, .ule, lo, hi, "");
        e.require(ok, || => {
            const u = e.usize_t();
            const f = e.runtime("bs_panic_slice", e.void_t(), &.{ u, u, u, e.ptr_t(), e.int_t(32) }, true);
            _ = e.call_rt(f, &.{ lo, hi, len orelse hi, e.file_name(span), e.i32_const(e.line(span)) });
        });
    }
    return .{ .a = gep1(e, elem, ptr, lo), .b = e.api.build_nuw_sub(e.b, hi, lo, "") };
}

// ---------------------------------------------------------------- 调用

pub fn call(e: *Emitter, c: hir.Call, dst: ?*llvm.Value) Val {
    if (e.dbg) |d| d.call_count += 1;
    const info = e.declare(c.callee).*; // 拷一份：生成实参时会声明别的函数，表长了就挪地方
    if (info.c) |l| return cabi.c_call(e, l, c.callee.ty.!.data.function, info.func, .{ .expressions = c.args }, dst);
    const r = call_with(e, info.ty, info.func, info.sret, c.callee.ty.!.data.function.ret, c.args, null, dst);
    if (e.last_call) |ci| e.param_attrs(ci, true, c.callee, info.sret, info.first); // 同 C++ 版：调用上带着函数的属性
    return r;
}

// 方法表是指针数组。32 位目标的奇数槽不保证有 8 字节对齐。
pub fn iface_method(e: *Emitter, table: *llvm.Value, index: u32) *llvm.Value {
    const slot = gep1(e, e.ptr_t(), table, e.usize_const(index));
    const fp = e.api.build_load2(e.b, e.ptr_t(), slot, "");
    e.api.set_alignment(fp, e.api.abi_alignment_of_type(e.dl, e.ptr_t()));
    return fp;
}

// s.name()：从函数表里取出槽，第一个实参是接口值的上下文
fn iface_call(e: *Emitter, c: *hir.IfaceCall, dst: ?*llvm.Value) Val {
    if (e.dbg) |d| d.call_count += 1;
    const v = value(e, c.iface);
    var sret = false;
    const fty = e.lower_fn(c.sig.data.function, &sret, null);
    const fp = iface_method(e, v.b.!, c.slot);
    return call_with(e, fty, fp, sret, c.sig.data.function.ret, c.args, v.a, dst);
}

// 调一个值：Fn（函数指针是前一半，上下文是后一半、排在实参前面）或者 *fn（就是函数指针）
fn call_value(e: *Emitter, c: *hir.CallValue, dst: ?*llvm.Value) Val {
    if (e.dbg) |d| d.call_count += 1;
    const v = value(e, c.callee);
    if (!c.closure) { // *fn：按 C 的约定调（签名 C 里写不出来的照 basalt 之间的）
        if (cabi.lower(e, c.lowered, false)) |l| return cabi.c_call(e, l, c.lowered.data.function, v.a.!, .{ .expressions = c.args }, dst);
    }
    var sret = false;
    const fty = e.lower_fn(c.lowered.data.function, &sret, null);
    return call_with(e, fty, v.a.!, sret, c.lowered.data.function.ret, c.args, if (c.closure) v.b else null, dst);
}

// 照调用约定排实参、调用、取结果；leading 是排在实参前面的一个（接口值、Fn 的上下文）
fn call_with(e: *Emitter, fty: *llvm.Type, callee: *llvm.Value, has_sret: bool, ret_type: *Type, call_args: []*hir.Expr, leading: ?*llvm.Value, dst: ?*llvm.Value) Val {
    var args: List(?*llvm.Value) = .{};
    var sret: ?*llvm.Value = null;
    if (has_sret) {
        sret = dst orelse e.new_slot(ret_type, "ret");
        args.push(e.a, sret).!;
    }
    if (leading != null) args.push(e.a, leading).!;
    for a in call_args {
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
    const exit_value: Val = call_ready(e, fty, callee, ret_type, args.items, sret, dst);
    if (ret_type.data == .noreturn) e.dead_block();
    args.deinit(e.a);
    return exit_value;
}

// 实参已排好，按 Basalt 的调用约定生成调用和返回值。
pub fn call_ready(e: *Emitter, fty: *llvm.Type, callee: *llvm.Value, ret_type: *Type, args: []?*llvm.Value, sret: ?*llvm.Value, dst: ?*llvm.Value) Val {
    const has_sret = sret != null;
    const ci = e.api.build_call2(e.b, fty, callee, args.ptr, args.len as u32, "");
    if (has_sret) e.mark_sret(ci, ret_type); // 直接调、经接口、经值调都在这里标（直接调的再由 param_attrs 补上别的属性）
    e.last_call = ci;
    if (ret_type.data == .noreturn) {
        _ = e.api.build_unreachable(e.b);
        return .{};
    }
    switch (e.cat(ret_type)) {
        .scalar => return .{ .a = ci },
        .pair => return .{ .a = e.api.build_extract_value(e.b, ci, 0, ""), .b = e.api.build_extract_value(e.b, ci, 1, "") },
        .aggregate => {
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
    const k1 = if (api.get_int_type_width(nt) == 1) api.const_null(nt) else api.build_l_shr(e.b, k, e.const_like(nt, 1), "");
    _ = e.cond_br(api.build_i_cmp(e.b, .ne, k1, api.const_null(nt), ""), square, done);
    e.at_end(square);
    const p1 = binop(e, .mul, vt, p, p, vt, s);
    const square_end = api.get_insert_block(e.b).!;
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
    const sg = it != null and it.!.data.int.is_signed;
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
                e.require(api.build_not(e.b, api.build_extract_value(e.b, r, 1, ""), ""), || => {
                    e.panic("integer overflow", s);
                });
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
            e.require(api.build_i_cmp(e.b, .ne, c, zero, ""), || => {
                e.panic("division by zero", s);
            });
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
            // 在不丢高位的宽度上检查或取模。先缩窄会把 u7 的移位量 128 误当成 0。
            const bits = it.!.data.int.bits;
            const wide = if (types.scalar_of(rhs_t).data.int.bits > bits) api.type_of(c) else at;
            var amount = api.build_int_cast2(e.b, c, wide, 0, "");
            if (e.opts.checks) {
                e.require(api.build_i_cmp(e.b, .ult, amount, e.const_like(wide, bits), ""), || => {
                    e.panic("shift amount is too large", s);
                });
            } else {
                amount = if (bits & (bits - 1) == 0) api.build_and(e.b, amount, e.const_like(wide, bits - 1), "") else api.build_u_rem(e.b, amount, e.const_like(wide, bits), "");
            }
            const n = api.build_int_cast2(e.b, amount, at, 0, "");
            if (op == .shl) return api.build_shl(e.b, a, n, "");
            return if (sg) api.build_a_shr(e.b, a, n, "") else api.build_l_shr(e.b, a, n, "");
        },
        .pow => return int_pow(e, vt, a, c, s),
        // 饱和运算：LLVM 现成的内建（乘法是比例为 0 的定点饱和乘）
        .add_sat => return e.call_intrinsic(if (sg) "llvm.sadd.sat" else "llvm.uadd.sat", &.{at}, &.{ a, c }),
        .sub_sat => return e.call_intrinsic(if (sg) "llvm.ssub.sat" else "llvm.usub.sat", &.{at}, &.{ a, c }),
        .mul_sat => return e.call_intrinsic(if (sg) "llvm.smul.fix.sat" else "llvm.umul.fix.sat", &.{at}, &.{ a, c, e.i32_const(0) }),
        .shl_sat => {
            const bits = it.!.data.int.bits;
            // 饱和同样先看完整位数，传给 LLVM 的位数则必须小于左侧位宽。
            const wide = if (types.scalar_of(rhs_t).data.int.bits > bits) api.type_of(c) else at;
            const amount = api.build_int_cast2(e.b, c, wide, 0, "");
            const big = api.build_i_cmp(e.b, .uge, amount, e.const_like(wide, bits), "");
            const safe = api.build_int_cast2(e.b, api.build_select(e.b, big, e.const_like(wide, bits - 1), amount, ""), at, 0, "");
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

pub fn unary(e: *Emitter, op: hir.UnOp, ty: *Type, v: *llvm.Value, span: Span) *llvm.Value {
    const api = e.api;
    switch (op) {
        .not, .bnot => return api.build_not(e.b, v, ""),
        .neg_wrap => return api.build_neg(e.b, v, ""),
        .neg => {
            if (types.scalar_of(ty).data == .float) return e.fp(api.build_f_neg(e.b, v, ""));
            if (e.opts.checks) {
                const r = e.call_intrinsic("llvm.ssub.with.overflow", &.{api.type_of(v)}, &.{ api.const_null(api.type_of(v)), v });
                e.require(api.build_not(e.b, api.build_extract_value(e.b, r, 1, ""), ""), || => {
                    e.panic("integer overflow", span);
                });
                return api.build_extract_value(e.b, r, 0, "");
            }
            return api.build_nsw_neg(e.b, v, "");
        },
    }
}

fn compare(e: *Emitter, c: hir.Compare) *llvm.Value {
    const t = types.scalar_of(c.lhs.ty); // 向量逐个分量比，得到 <N x i1>
    const lhs = value(e, c.lhs);
    const rhs = value(e, c.rhs);
    if (t.data == .slice) return str_equal(e, c.op, lhs, rhs);
    return scalar_compare(e, c.op, t, lhs.a.!, rhs.a.!);
}

// 浮点的不等包含无序，其他五种比较遇到 NaN 都为假。
pub fn scalar_compare(e: *Emitter, op: hir.CmpOp, t: *Type, a: *llvm.Value, d: *llvm.Value) *llvm.Value {
    if (t.data == .float) {
        const p: llvm.RealPredicate = switch (op) {
            .eq => .oeq,
            .ne => .une,
            .lt => .olt,
            .le => .ole,
            .gt => .ogt,
            .ge => .oge,
        };
        return e.fp(e.api.build_f_cmp(e.b, p, a, d, ""));
    }
    const it = types.int_repr(t);
    const sg = it != null and it.!.data.int.is_signed;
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
    const r = if (ti.bits < fi.bits) api.build_trunc(e.b, xv, tt, "") else if (ti.bits > fi.bits) (if (fi.is_signed) api.build_s_ext(e.b, xv, tt, "") else api.build_z_ext(e.b, xv, tt, "")) else xv;
    if (checked and e.opts.checks) {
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
            e.require(o, || => {
                e.panic("integer cast doesn't fit", span);
            });
        }
    }
    return .{ .a = r };
}

// bf16 和 f32 的指数布局相同。先取舍入位的奇偶再加偏置，中点取偶。
// NaN 单独保留符号和高位载荷，强制安静位，避免截成无穷。
fn narrow_bf16(e: *Emitter, operand: *llvm.Value, tt: *llvm.Type) Val {
    const api = e.api;
    const bits = api.build_bit_cast(e.b, operand, e.int_t(32), "");
    const high = api.build_l_shr(e.b, bits, e.i32_const(16), "");
    const odd = api.build_and(e.b, high, e.i32_const(1), "");
    const bias = api.build_add(e.b, odd, e.i32_const(0x7fff), "");
    const rounded = api.build_l_shr(e.b, api.build_add(e.b, bits, bias, ""), e.i32_const(16), "");
    const magnitude = api.build_and(e.b, bits, e.i32_const(0x7fffffff), "");
    const nan = api.build_i_cmp(e.b, .ugt, magnitude, e.i32_const(0x7f800000), "");
    const raw = api.build_select(e.b, nan, api.build_or(e.b, high, e.i32_const(0x40), ""), rounded, "");
    return .{ .a = api.build_bit_cast(e.b, api.build_trunc(e.b, raw, e.int_t(16), ""), tt, "") };
}

// 两条生成路径共用浮点转换规则。from 和 to 是元素类型，tt 保留向量形状。
pub fn float_cast(e: *Emitter, v: Val, from: *Type, to: *Type, tt: *llvm.Type) Val {
    const api = e.api;
    if (from.data == .int) return .{ .a = if (from.data.int.is_signed) api.build_si_to_fp(e.b, v.a, tt, "") else api.build_ui_to_fp(e.b, v.a, tt, "") };
    // 饱和转换将 NaN 映成零。SPIR-V 的着色器不能使用 OpenCL 的 SaturatedConversion。
    if (to.data == .int) {
        const sg = to.data.int.is_signed;
        if (e.opts.platform.is_gpu()) return .{ .a = saturate_float_to_int(e, v.a.!, tt, to.data.int.bits, sg) };
        return .{ .a = e.call_intrinsic(if (sg) "llvm.fptosi.sat" else "llvm.fptoui.sat", &.{ tt, api.type_of(v.a) }, &.{v.a}) };
    }
    if (e.opts.platform.soft_bf16() and api.get_type_kind(tt) != .vector) {
        const single = api.float_type_in_context(e.ctx);
        if (to.data.float == .bf16 and (from.data.float == .f16 or from.data.float == .f32)) {
            const wide = if (from.data.float == .f16) api.build_fp_ext(e.b, v.a, single, "") else v.a.!;
            return narrow_bf16(e, wide, tt);
        }
        if (from.data.float == .bf16) {
            const bits = api.build_bit_cast(e.b, v.a, e.int_t(16), "");
            const high = api.build_shl(e.b, api.build_z_ext(e.b, bits, e.int_t(32), ""), e.i32_const(16), "");
            const wide = api.build_bit_cast(e.b, high, single, "");
            if (to.data.float == .f16) return .{ .a = api.build_fp_trunc(e.b, wide, tt, "") };
            if (to.data.float == .f32) return .{ .a = wide };
            return .{ .a = api.build_fp_ext(e.b, wide, tt, "") };
        }
    }
    const fb = from.data.float.bits();
    const tb = to.data.float.bits();
    if (fb < tb) return .{ .a = api.build_fp_ext(e.b, v.a, tt, "") };
    if (fb > tb) return .{ .a = api.build_fp_trunc(e.b, v.a, tt, "") };
    // f16 ↔ bf16：一样宽，fpext / fptrunc 都不收，经 f32（两步都精确地对着 f32，只在最后一步舍入）
    const f = api.float_type_in_context(e.ctx);
    const mid = if (api.get_type_kind(tt) == .vector) api.vector_type(f, api.get_vector_size(tt)) else f;
    return .{ .a = api.build_fp_trunc(e.b, api.build_fp_ext(e.b, v.a, mid, ""), tt, "") };
}

fn cast_value(e: *Emitter, x: *hir.Expr, c: hir.Cast) Val {
    const v = value(e, c.value);
    const from = types.scalar_of(c.value.ty); // 向量按分量的类型转（转换指令逐个分量）
    const to = types.scalar_of(x.ty);
    const tt = e.value_type(x.ty);
    const api = e.api;
    switch (c.kind) {
        .int_resize => return resize(e, v, from, to, tt, c.checked, x.span),
        .int_to_float, .float_to_int, .float_resize => return float_cast(e, v, from, to, tt),
        .bool_to_int => return .{ .a = api.build_z_ext(e.b, v.a, tt, "") },
        .array_ptr_to_slice => return .{ .a = v.a, .b = e.usize_const(from.data.pointer.elem.data.array.len) },
        .slice_to_const, .ptr_cast, .const_cast, .error_set, .reinterpret => return v,
        .slice_ptr => return .{ .a = v.a },
        .closure_ctx => return .{ .a = v.b },
        .array_vector => { // 按内存里的样子：数组的地址上按元素的对齐读整个向量，或者写进一个数组的栈槽
            if (x.ty.data == .vector) return .{ .a = e.load_vector(v.a.!, x.ty, e.align_of(x.ty.data.vector.elem)) };
            const vf = c.value.ty;
            const slot = e.new_slot(x.ty, "arr");
            e.store_vector(slot, vf, v.a.!, e.align_of(vf.data.vector.elem));
            return .{ .a = slot };
        },
        .int_to_enum => return enum_cast(e, v.a.!, from, to, c.checked, x.span),
    }
}

// 按源整数的数学值检查。位模式相同的 i8(-1) 和 u8(255) 不能互认。
pub fn enum_cast(e: *Emitter, operand: *llvm.Value, from: *Type, to: *Type, checked: bool, span: Span) Val {
    const api = e.api;
    const source = types.int_repr(from).!;
    const et = to.data.enum_;
    if (checked and e.opts.checks) {
        var ok = e.bool_const(false);
        for m in et.members.items {
            if (!types.fits(m.value, source)) continue;
            const member = e.int_const(api.type_of(operand), m.value);
            ok = api.build_or(e.b, ok, api.build_i_cmp(e.b, .eq, operand, member, ""), "");
        }
        e.require(ok, || => {
            e.panic("the integer is not a value of the enum ('as' to an enum)", span);
        });
    }
    return resize(e, .{ .a = operand }, source, et.tag.!, e.value_type(to), false, span);
}

// ---------------------------------------------------------------- #expect、内建

// 比较两边已由检查器保存。原路径和 BIR 将已求值的操作数交给同一个断言调用。
fn expect(e: *Emitter, x: *hir.Expr, ex: *hir.Expect) *llvm.Value {
    const ok = value(e, ex.ok).a.!;
    if (ex.marked) |m| return marked_assertion(e, x.span, ex.text, ok, m.result.ty, place(e, m.result), m.want);
    const lhs: Val = if (ex.lhs) |l| value(e, l) else .{};
    const rhs: Val = if (ex.rhs) |r| value(e, r) else .{};
    return emit_assertion(e, x.span, ex.text, ex.kind, ex.op, ok, lhs, rhs);
}

// 只在失败路径读取联合的当前分支。局部名字表借用已有的 bs_expect_error 接口，
// 编号 0 表示未出错，1 和 2 分别指向实际与期望成员，枚举底数不参与编号。
pub fn marked_assertion(e: *Emitter, span: Span, source: []const u8, ok: *llvm.Value, ty: *Type, result: *llvm.Value, want: []const u8) *llvm.Value {
    const api = e.api;
    const i16_t = e.int_t(16);
    const zero = api.const_int(i16_t, 0, 0);
    const check = api.get_insert_block(e.b).!;
    const fail = e.new_block("expect.fail");
    const report = e.new_block("expect.report");
    const end = e.new_block("expect.end");
    _ = e.cond_br(ok, end, fail);
    e.at_end(fail);
    const tag = union_tag(e, ty, result).a.!;
    const variants = ty.data.union_.variants.items;
    const sw = api.build_switch(e.b, tag, report, variants.len as u32);
    var from: List(?*llvm.BasicBlock) = .{};
    var names: List(?*llvm.Value) = .{};
    from.push(e.a, fail).!;
    names.push(e.a, e.null_ptr()).!;
    for v, i in variants, [0..) {
        if (v.payload.error_base == null) continue;
        const branch = e.new_block("expect.error");
        const label = ty.data.union_.tag.!.data.enum_.members.items[i].value;
        api.add_case(sw, e.int_const(api.type_of(tag), label), branch);
        e.at_end(branch);
        const addr = variant_addr(e, ty, result, i as u32, false, span);
        names.push(e.a, enum_name(e, v.payload, e.load(addr, v.payload).a.!).a).!;
        from.push(e.a, api.get_insert_block(e.b)).!;
        e.br(report);
    }
    e.at_end(report);
    const got = e.phi(e.ptr_t(), names.items, from.items);
    from.deinit(e.a);
    names.deinit(e.a);
    const present = api.build_i_cmp(e.b, .ne, got, e.null_ptr(), "");
    const table = e.new_slot_of(api.array_type2(e.ptr_t(), 3), "expect.names");
    var index = [_]?*llvm.Value{e.i32_const(1)};
    _ = api.build_store(e.b, got, api.build_in_bounds_gep2(e.b, e.ptr_t(), table, &index, 1, ""));
    index[0] = e.i32_const(2);
    _ = api.build_store(e.b, e.string_global(want), api.build_in_bounds_gep2(e.b, e.ptr_t(), table, &index, 1, ""));
    const actual = Val{ .a = api.build_z_ext(e.b, present, i16_t, "") };
    const expected = Val{ .a = if (want.len == 0) zero else api.const_int(i16_t, 2, 0) };
    const code = emit_assertion(e, span, source, .error_union, .eq, e.bool_const(false), actual, expected, table);
    e.br(end);
    e.at_end(end);
    return e.phi(i16_t, &.{ zero, code }, &.{ check, report });
}

// 结果是 error{expect_failed}!void 的错误编号。布尔和 u16 按 C ABI 零扩展。
pub fn emit_assertion(e: *Emitter, span: Span, source: []const u8, kind: hir.ExpectKind, comparison: hir.CmpOp, ok: *llvm.Value, lhs: Val, rhs: Val, names: ?*llvm.Value = null) *llvm.Value {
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
    var ps: List(?*llvm.Type) = .{};
    var vs: List(?*llvm.Value) = .{};
    ps.append_slice(e.a, &.{ t1, t16, p }).!;
    vs.append_slice(e.a, &.{ ok, code, text }).!;
    switch (kind) {
        .plain => {},
        .i64_, .u64_ => {
            name = if (kind == .i64_) "bs_expect_i64" else "bs_expect_u64";
            const sg: i32 = if (kind == .i64_) 1 else 0;
            const l = api.build_int_cast2(e.b, lhs.a, t64, sg, "");
            const r = api.build_int_cast2(e.b, rhs.a, t64, sg, "");
            ps.append_slice(e.a, &.{ t64, p, t64 }).!;
            vs.append_slice(e.a, &.{ l, op, r }).!;
        },
        .f64_ => {
            name = "bs_expect_f64";
            const dbl = api.double_type_in_context(e.ctx);
            ps.append_slice(e.a, &.{ dbl, p, dbl }).!;
            vs.append_slice(e.a, &.{ api.build_fp_cast(e.b, lhs.a, dbl, ""), op, api.build_fp_cast(e.b, rhs.a, dbl, "") }).!;
        },
        .bool_, .ptr => {
            name = if (kind == .bool_) "bs_expect_bool" else "bs_expect_ptr";
            const t = if (kind == .bool_) t1 else p;
            ps.append_slice(e.a, &.{ t, p, t }).!;
            vs.append_slice(e.a, &.{ lhs.a, op, rhs.a }).!;
        },
        .str => {
            name = "bs_expect_str";
            ps.append_slice(e.a, &.{ p, e.usize_t(), p, p, e.usize_t() }).!; // size_t 的长度
            vs.append_slice(e.a, &.{ lhs.a, lhs.b, op, rhs.a, rhs.b }).!;
        },
        .error_ => {
            name = "bs_expect_error_cmp";
            ps.append_slice(e.a, &.{ t16, p, t16, p }).!;
            vs.append_slice(e.a, &.{ lhs.a, op, rhs.a, e.error_names() }).!;
        },
        .error_union => {
            name = "bs_expect_error";
            ps.append_slice(e.a, &.{ t16, t16, p }).!;
            vs.append_slice(e.a, &.{ lhs.a, rhs.a, names orelse e.error_names() }).!;
        },
    }
    ps.append_slice(e.a, &.{ p, t32 }).!;
    vs.append_slice(e.a, &.{ file, ln }).!;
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
    const exit_value = ci;
    vs.deinit(e.a);
    ps.deinit(e.a);
    return exit_value;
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
    const input = value(e, h.a);
    const other = if (h.b) |rhs| value(e, rhs).a else null;
    debug.at(e, x.span);
    return hash_value(e, h.kind, input, other);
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
                while (k < bits) : (k += 64) acc = api.build_xor(e.b, acc, api.build_trunc(e.b, api.build_l_shr(e.b, v, api.const_int(api.type_of(v), k, 0), ""), i64, ""), "");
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
            if (api.type_of(v) != dbl) v = api.build_fp_ext(e.b, v, dbl, "");
            const zero = api.const_real(dbl, 0.0);
            v = api.build_select(e.b, api.build_f_cmp(e.b, .oeq, v, zero, ""), zero, v, ""); // -0.0 和 0.0 相等，哈希也要一样
            return hash_u64(e, api.build_bit_cast(e.b, v, i64, ""));
        },
        .bytes => return hash_bytes(e, input.a.!, input.b.!),
        .mix => return mix64(e, api.build_xor(e.b, input.a, other.!, ""), 0x4b33a62ed433d4a3),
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
    for arg, i in a.args, [0..) {
        vs[i] = value(e, arg).a.!;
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
    return api.build_select(e.b, e.call_intrinsic("llvm.spv.isnan", &.{ft}, &.{x}), api.const_null(it), r, "");
}

// 2 的 n 次方（浮点里精确）
fn pow2(n: u32) f64 {
    var p: f64 = 1;
    for _ in [0..n) { p *= 2; }
    return p;
}

// BIR → LLVM。复用原有 ABI、算术检查、调试栈槽以及函数序言和尾声。
// 先建全部块参数，再按支配顺序生成指令。循环回边只补 incoming。
import std.core.mem;
import std.core.collections.{HashMap, List};
import std.core.fmt;
import std.core.io;
import .cabi;
import basalt.front.hir;
import basalt.front.types;
import basalt.front.types.{Type};
import basalt.front.checker.{Span};
import basalt.bir.ir;
import basalt.bir.lower;
import basalt.bir.verify;
import basalt.bir.print;
import .llvm;
import .emit.{Emitter, Val};
import .debug;
import .ops;
import .intrinsics;
import .coverage;

// --bir：把函数的 BIR 打进这个模块的日志
fn dump(e: *Emitter, f: *const ir.Function) void {
    const log = e.opts.bir ?? return;
    var w = io.ListWriter{ .list = log, .a = e.a };
    print.dump(w.writer(), f);
}

// 一个函数的体：HIR → BIR（lower）→ 校验 → LLVM。收不了、校验不过的是编译器的错：报出来，体只放 unreachable
pub fn generate(e: *Emitter, src: *hir.Function) void {
    var arena = mem.Arena.init(e.a);
    defer arena.deinit();
    const a = arena.allocator();
    var note: []const u8 = "";
    const f = lower.lower(a, src, e.w.types, e.opts.checks, &note, e.cov != null) catch |err| {
        const detail = if (note.len != 0) fmt.alloc_print(a, $" [{note}]") else "";
        e.todo(fmt.alloc_print(e.names.allocator(), $"BIR can't take {src.symbol}: {#error_name(err)}{detail}"));
        _ = e.api.build_unreachable(e.b);
        return;
    };
    var culprit: ?ir.Id = null;
    const order = verify.verify(&f, &culprit) catch |err| {
        const at = if (culprit) |id| fmt.alloc_print(a, $" at %{id} ({#tag_name(f.values.items[id].op)})") else "";
        e.todo(fmt.alloc_print(e.names.allocator(), $"invalid BIR for {src.symbol}{at}: {#error_name(err)}"));
        dump(e, &f); // 校验不过的也打出来（--bir）：看得到是哪条
        _ = e.api.build_unreachable(e.b);
        return;
    };
    dump(e, &f);
    var out = Output{ .e, .f = &f, .blocks = mem.alloc(a, *llvm.BasicBlock, f.blocks.items.len), .values = mem.alloc(a, Val, f.values.items.len) };
    const root = debug.save(e);
    if (root.scope != null) {
        out.scopes = mem.alloc(a, debug.Saved, f.scopes.items.len + 1);
        out.scopes[0] = root;
        for scope, i in f.scopes.items, [0..) {
            var frame = out.scopes[scope.parent];
            if (scope.callee) |callee| {
                frame = debug.nested(e, frame, callee, scope.span);
            } else {
                frame.scope = debug.lexical(e, frame.scope.!, scope.span);
            }
            out.scopes[i + 1] = frame;
        }
    }
    out.blocks[0] = e.api.get_insert_block(e.b).!;
    for p, i in src.params, [0..) {
        // 裸函数的参数没有栈槽：留在约定的寄存器里由汇编读，BIR 里用不到它们
        out.values[f.blocks.items[0].params.items[i]] = if (src.naked) ops.poison(e, p.ty) else e.load(e.locals.get(p).!, p.ty);
    }
    // 以 CFG 的逆后序布置 LLVM 块，避免把循环出口插入尚未结束的局部变量作用域。
    for bb in order[1..] {
        const b = &f.blocks.items[bb];
        out.blocks[bb] = e.new_block("bir");
        e.at_end(out.blocks[bb]);
        for id in b.params.items {
            const ty = f.values.items[id].ty;
            if (e.cat(ty) == .aggregate) {
                // 块入口先接收整组旧值，再更新各自的槽。循环中交换两个聚合值也不会相互覆盖。
                out.incoming.put(a, id, e.new_slot(ty, "incoming"));
                out.values[id] = .{ .a = e.new_slot(ty, "arg") };
            } else if (e.cat(ty) == .pair) {
                const parts = e.pair_parts(ty);
                out.values[id] = .{ .a = e.api.build_phi(e.b, parts[0].val, "arg"), .b = e.api.build_phi(e.b, parts[1].val, "arg.aux") };
            } else out.values[id] = .{ .a = e.api.build_phi(e.b, e.value_type(ty), "arg") };
        }
    }
    const saved_fast = e.fast;
    for bb, i in order, [0..) {
        e.split_before = if (i + 1 < order.len) out.blocks[order[i + 1]] else null;
        out.block(bb);
    }
    e.split_before = null;
    e.fast = saved_fast;
    debug.restore(e, root);
}

const Output = struct {
    e: *Emitter,
    f: *const ir.Function,
    blocks: []*llvm.BasicBlock,
    values: []Val,
    incoming: HashMap(ir.Id, *llvm.Value) = .{},
    scopes: []debug.Saved = &.{},

    fn c_args(self: *Output, c: ir.Call) []const Val {
        const args = mem.alloc(self.f.a, Val, c.args.len);
        for id, i in c.args, [0..) { args[i] = self.values[id]; }
        return args;
    }

    fn native_call(self: *Output, c: ir.Call, ty: *llvm.Type, callee: *llvm.Value, sret: bool, context: ?*llvm.Value) Val {
        const e = self.e;
        const ft = c.sig.data.function;
        const args = mem.alloc(self.f.a, ?*llvm.Value, c.args.len * 2 + 2);
        var n: usize = 0;
        const dst: ?*llvm.Value = if (sret) e.new_slot(ft.ret, "ret") else null;
        if (sret) {
            args[0] = dst;
            n += 1;
        }
        if (context != null) {
            args[n] = context;
            n += 1;
        }
        const explicit = if (context != null) ft.params[1..] else ft.params;
        for id, t in c.args, explicit {
            const arg = self.values[id];
            if (e.abi_cat(t) == .aggregate) {
                // Basalt 参数有 noalias 约定，即使传入两次同一个值也要各有副本。成对的值（?i512 这些）整个拷进去
                args[n] = e.new_slot(t, "arg");
                e.store(args[n].!, t, arg);
                n += 1;
                continue;
            }
            args[n] = arg.a;
            n += 1;
            if (arg.b) |aux| {
                args[n] = aux;
                n += 1;
            }
        }
        return ops.call_ready(e, ty, callee, ft.ret, args[0..n], dst, null);
    }

    fn call(self: *Output, c: ir.Call) Val {
        const e = self.e;
        if (e.dbg) |d| d.call_count += 1;
        const ft = c.sig.data.function;
        switch (c.target) {
            .direct => |f| {
                const info = e.declare(f).*;
                if (info.c) |l| return cabi.c_call(e, l, ft, info.func, self.c_args(c), null);
                const result = self.native_call(c, info.ty, info.func, info.sret, null);
                e.param_attrs(e.last_call.!, true, f, info.sret, info.first);
                return result;
            },
            .method => |m| {
                const receiver = self.values[m.receiver];
                const ptr = ops.iface_method(e, receiver.b.!, m.slot);
                var sret = false;
                const ty = e.lower_fn(ft, &sret, null);
                return self.native_call(c, ty, ptr, sret, receiver.a.!);
            },
            .closure => |id| {
                const callback = self.values[id];
                var sret = false;
                const ty = e.lower_fn(ft, &sret, null);
                return self.native_call(c, ty, callback.a.!, sret, callback.b.!);
            },
            .indirect => |id| {
                const ptr = self.values[id].a.!;
                if (cabi.lower(e, c.sig, false)) |l| return cabi.c_call(e, l, ft, ptr, self.c_args(c), null);
                var sret = false;
                const ty = e.lower_fn(ft, &sret, null);
                return self.native_call(c, ty, ptr, sret, null);
            },
        }
    }

    fn address(self: *Output, loc: ir.Address, v: *const ir.Value) Val {
        const e = self.e;
        var elem: *Type = undefined;
        var ptr: *llvm.Value = undefined;
        switch (loc.base) {
            .variant => |p| {
                const t = self.f.values.items[p.parent].ty;
                elem = t.data.union_.variants.items[p.index].payload;
                ptr = ops.variant_addr(e, t, self.values[p.parent].a.!, p.index, loc.checked, v.span);
            },
            .optional => |id| {
                const t = self.f.values.items[id].ty;
                elem = t.data.optional;
                ptr = ops.optional_addr(e, t, self.values[id].a.!, loc.checked, self.is_volatile(id), v.span);
            },
            .array => |id| {
                const t = self.f.values.items[id].ty;
                if (t.data == .vector) { // 存着的向量的一个分量：第 i 个在 i 倍分量大小的地方（同原路径）
                    elem = t.data.vector.elem;
                    const i = self.values[loc.index.!].a.!;
                    if (loc.checked and e.opts.checks) ops.bounds(e, i, e.usize_const(t.data.vector.len), v.span);
                    ptr = ops.gep1(e, e.mem_type(elem), self.values[id].a.!, i);
                } else {
                    elem = t.data.array.elem;
                    ptr = ops.array_element(e, t, self.values[id].a.!, self.values[loc.index.!].a.!, loc.checked, v.span);
                }
            },
            .slot => |id| {
                elem = self.f.values.items[id].ty;
                ptr = self.values[id].a.!;
            },
            .global => |g| {
                elem = g.ty.!;
                ptr = ops.global_address(e, g);
            },
            .value => |id| {
                const t = self.f.values.items[id].ty;
                elem = ir.element(t).!;
                const base = self.values[id];
                ptr = base.a.!;
                if (loc.index) |index| {
                    const i = self.values[index].a.!;
                    if (t.data == .gpu_buffer and e.opts.platform.arch == .spirv) { // GPU 的缓冲（AMD 的是 global 里的地址，下面照普通的指针算）：llvm.spv.resource.getpointer 给 StorageBuffer（addrspace(11)）里的地址，下标是 i32（同老路径）
                        const i32_index = e.api.build_int_cast2(e.b, i, e.int_t(32), 0, "");
                        const p11 = e.api.pointer_type_in_context(e.ctx, 11);
                        ptr = e.call_intrinsic("llvm.spv.resource.getpointer", &.{ p11, e.api.type_of(ptr), e.int_t(32) }, &.{ ptr, i32_index });
                    } else {
                        if (loc.checked and e.opts.checks and t.data == .slice) ops.bounds(e, i, base.b.!, v.span);
                        ptr = ops.gep1(e, e.mem_type(elem), ptr, i);
                    }
                }
            },
        }
        for n in loc.fields {
            ptr = e.field_addr(elem, ptr, n);
            elem = elem.data.struct_.fields.items[n].ty;
        }
        return .{ .a = ptr };
    }

    fn is_volatile(self: *Output, addr: ir.Id) bool {
        return ir.volatile_address(self.f, addr);
    }

    fn error_code(self: *Output, id: ir.Id) *llvm.Value {
        const t = self.f.values.items[id].ty;
        const v = self.values[id];
        if (self.e.cat(t) == .aggregate) return self.e.read_status(t, v.a.!, false);
        return v.b ?? v.a.!;
    }

    // 同一条 BIR 构造指令可以产生空指针、寄存器对或完整的内存值。失败和空值不能遗留上次循环的载荷。
    fn wrap(self: *Output, t: *Type, item: ?ir.Id, tag: *llvm.Value, result: ?*llvm.Value) Val {
        const e = self.e;
        const val: ?Val = if (item != null) self.values[item] else null;
        switch (e.cat(t)) {
            .scalar => {
                if (t.data == .error_union) return .{ .a = tag };
                return val ?? .{ .a = e.null_ptr() };
            },
            .pair => return .{ .a = if (val != null) val.a else e.api.const_null(e.pair_parts(t)[0].val), .b = tag },
            .aggregate => {
                const dst = result ?? e.new_slot(t, "wrapped");
                if (item != null) {
                    e.store(e.part_addr(t, dst, 0), self.f.values.items[item].ty, self.values[item]);
                } else e.fill(dst, 0, t);
                e.write_status(t, dst, tag);
                return .{ .a = dst };
            },
            .none => unreachable,
        }
    }

    fn instruction(self: *Output, v: *const ir.Value, result: ?*llvm.Value) Val {
        const e = self.e;
        if (v.op == .count) { // 覆盖率的记号：不碰调试的位置和作用域（没开覆盖率时什么都不生成）
            coverage.count(e, v.op.count.key, v.op.count.from, v.op.count.to);
            return .{};
        }
        e.fast = v.fast;
        if (self.scopes.len != 0) {
            // 初始化写入本身还在外层，下一条指令才进入新变量的词法范围。
            // dbg_declare 使用新范围，避免停在写入前读到未初始化的栈槽。
            const initial = switch (v.op) {
                .bind => |d| d.initial and !d.local.hidden and d.local.name != "_",
                .slot => |s| !s.local.is_param and !s.local.hidden and s.local.name != "_",
                else => false,
            };
            const at = if (initial and v.scope != 0) self.f.scopes.items[v.scope - 1].parent else v.scope;
            debug.restore(e, self.scopes[at]);
            debug.at(e, v.span);
            if (at != v.scope) debug.restore(e, self.scopes[v.scope]);
        }
        switch (v.op) {
            .param => unreachable,
            .numeric => |n| {
                var args: [3]Val = undefined;
                for id, i in n.args, [0..) { args[i] = self.values[id]; }
                return intrinsics.emit_numeric(e, n.op, self.f.values.items[n.args[0]].ty, args[0..n.args.len]);
            },
            .asm => |a| {
                const vals = mem.alloc(e.names.allocator(), Val, a.args.len);
                const tys = mem.alloc(e.names.allocator(), *Type, a.args.len);
                for id, i in a.args, [0..) {
                    vals[i] = self.values[id];
                    tys[i] = self.f.values.items[id].ty;
                }
                return ops.emit_asm(e, a.template, a.constraints, a.side_effects, v.ty, tys, vals);
            },
            .intrinsic => |it| {
                const vals = mem.alloc(e.names.allocator(), Val, it.args.len);
                const tys = mem.alloc(e.names.allocator(), *Type, it.args.len);
                for id, i in it.args, [0..) {
                    vals[i] = self.values[id];
                    tys[i] = self.f.values.items[id].ty;
                }
                return intrinsics.emit(e, .{ .op = it.op, .ty = v.ty, .args = tys, .consts = it.consts, .mask = it.mask, .text = it.text, .span = v.span }, vals);
            },
            .atomic => |a| {
                var args: [3]Val = undefined;
                for id, i in a.args, [0..) { args[i] = self.values[id]; }
                const ptr = if (a.args.len == 0) null else self.f.values.items[a.args[0]].ty;
                return intrinsics.emit_atomic(e, v.span, v.ty, ptr, a.op, args[0..a.args.len]);
            },
            .bytes => |s| return .{ .a = e.string_global(s), .b = e.usize_const(s.len) },
            .static_slice => |arr| return .{ .a = e.const_array(arr), .b = e.usize_const(arr.ty.data.array.len) },
            .ref => |id| return self.values[id],
            .slot => |s| {
                // 形参沿用函数序言建立的槽。调试声明与指针始终指向真正的存储。
                const l = s.local;
                if (l.is_param) return .{ .a = e.locals.get(l).! };
                const slot = e.new_slot(v.ty, l.name);
                if (l.align > e.align_of(v.ty)) e.api.set_alignment(slot, l.align);
                if (s.init) |src| e.store(slot, v.ty, self.values[src]) else if (e.opts.checks) e.fill(slot, 0xAA, v.ty);
                debug.variable(e, l, slot, 0);
                return .{ .a = slot };
            },
            .address => |loc| return self.address(loc, v),
            .load => |id| {
                const addr = self.values[id].a.!;
                const vol = self.is_volatile(id);
                // 一般的聚合 load 只借地址，SSA 读必须在下一次可能改写源位置的指令之前取快照。
                if (e.cat(v.ty) == .aggregate and !vol) {
                    const tmp = e.new_slot(v.ty, "read");
                    e.copy(tmp, addr, v.ty);
                    return .{ .a = tmp };
                }
                return e.load_as(addr, v.ty, vol);
            },
            .array => |args| {
                if (v.ty.data == .vector) { // 向量的字面量：逐个分量放进去
                    var out = e.api.get_poison(e.value_type(v.ty));
                    for id, i in args, [0..) { out = e.api.build_insert_element(e.b, out, self.values[id].a, e.i32_const(i as u32), ""); }
                    return .{ .a = out };
                }
                const dst = result ?? e.new_slot(v.ty, "array");
                for id, i in args, [0..) {
                    const ptr = ops.array_element(e, v.ty, dst, e.usize_const(i), false, v.span);
                    self.initialize(ptr, id);
                }
                return .{ .a = dst };
            },
            .array_item => |item| {
                const t = self.f.values.items[item.base].ty;
                if (t.data == .vector) { // 向量值的一个分量：debug 档查下标，取出来
                    const i = self.values[item.index].a.!;
                    if (item.checked and e.opts.checks) ops.bounds(e, i, e.usize_const(t.data.vector.len), v.span);
                    return .{ .a = e.api.build_extract_element(e.b, self.values[item.base].a, i, "") };
                }
                const ptr = ops.array_element(e, t, self.values[item.base].a.!, self.values[item.index].a.!, item.checked, v.span);
                return e.load(ptr, v.ty);
            },
            .array_view => |id| {
                const base = self.f.values.items[id].ty;
                const t = if (base.data == .pointer) base.data.pointer.elem else base;
                return .{ .a = self.values[id].a, .b = e.usize_const(t.data.array.len) };
            },
            .record => |args| {
                const dst = result ?? e.new_slot(v.ty, "record");
                for id, i in args, [0..) {
                    self.initialize(e.field_addr(v.ty, dst, i), id);
                }
                return .{ .a = dst };
            },
            .field => |p| {
                const base = self.f.values.items[p.base].ty;
                return e.load(e.field_addr(base, self.values[p.base].a.!, p.index), v.ty);
            },
            .variant => |u| {
                const dst = result ?? e.new_slot(v.ty, "variant");
                ops.init_variant(e, v.ty, dst, u.index);
                if (u.value) |id| e.store(ops.variant_addr(e, v.ty, dst, u.index, false, v.span), self.f.values.items[id].ty, self.values[id]);
                return .{ .a = dst };
            },
            .tag => |id| return ops.union_tag(e, self.f.values.items[id].ty, self.values[id].a.!),
            .tag_at => |id| return ops.union_tag(e, self.f.values.items[id].ty, self.values[id].a.!), // 地址的值就是指针
            .project => |p| {
                const base = self.f.values.items[p.base].ty;
                return e.load(ops.variant_addr(e, base, self.values[p.base].a.!, p.index, p.checked, v.span), v.ty);
            },
            .store => |s| {
                const ty = self.f.values.items[s.value].ty;
                e.store_as(self.values[s.address].a.!, ty, self.values[s.value], self.is_volatile(s.address));
                return .{};
            },
            .hash => |h| return .{ .a = ops.hash_value(e, h.kind, self.values[h.input], if (h.other) |rhs| self.values[rhs].a else null) },
            .len => |id| return .{ .a = self.values[id].b },
            .array_len => |id| return .{ .a = e.usize_const(self.f.values.items[id].ty.data.array.len) },
            .ptr => |id| return .{ .a = self.values[id].a },
            .closure_ctx => |id| return .{ .a = self.values[id].b },
            .int_from_ptr => |id| return .{ .a = e.api.build_ptr_to_int(e.b, self.values[id].a, e.usize_t(), "") },
            .ptr_from_int => |id| return .{ .a = e.api.build_int_to_ptr(e.b, self.values[id].a, e.ptr_t(), "") },
            .offset => |o| {
                const count = self.values[o.count].a.!;
                return .{ .a = ops.binop(e, if (o.subtract) .sub else .add, v.ty, self.values[o.base].a.!, count, self.f.values.items[o.count].ty, v.span) };
            },
            .ptr_cast, .const_cast, .freeze, .assume_zero_end, .widen_error, .error_number => |id| return self.values[id],
            .slice => |s| {
                const base = self.values[s.base];
                const hi = if (s.hi) |id| self.values[id].a.! else base.b.!;
                return ops.slice_value(e, e.mem_type(v.ty.data.slice.elem), base.a.!, base.b, self.values[s.lo].a.!, hi, v.span);
            },
            .enum_cast => |c| return ops.enum_cast(e, self.values[c.value].a.!, self.f.values.items[c.value].ty, v.ty, c.checked, v.span),
            .enum_name => |id| return ops.enum_name(e, self.f.values.items[id].ty, self.values[id].a.!),
            // 向量逐个分量转：按分量的类型挑指令（同老路径的 cast_value）
            .resize => |c| return ops.resize(e, self.values[c.value], ir.lane(self.f.values.items[c.value].ty), ir.lane(v.ty), e.value_type(v.ty), c.checked, v.span),
            .int_to_float, .float_to_int_sat, .float_resize => |id| return ops.float_cast(e, self.values[id], ir.lane(self.f.values.items[id].ty), ir.lane(v.ty), e.value_type(v.ty)),
            .bit_cast => |id| return .{ .a = e.api.build_bit_cast(e.b, self.values[id].a, e.value_type(v.ty), "") },
            .array_vector => |id| { // 同老路径：数组的地址上按元素的对齐读整个向量，或者写进一个数组的栈槽
                const src = self.values[id].a.!;
                if (v.ty.data == .vector) return .{ .a = e.load_vector(src, v.ty, e.align_of(v.ty.data.vector.elem)) };
                const vt = self.f.values.items[id].ty;
                const slot = e.new_slot(v.ty, "arr");
                e.store_vector(slot, vt, src, e.align_of(vt.data.vector.elem));
                return .{ .a = slot };
            },
            .bool_to_int => |id| return .{ .a = e.api.build_z_ext(e.b, self.values[id].a, e.value_type(v.ty), "") },
            .none => return self.wrap(v.ty, null, e.bool_const(false), result),
            .some => |id| return self.wrap(v.ty, id, e.bool_const(true), result),
            .has_at => |id| return .{ .a = e.read_status(self.f.values.items[id].ty, self.values[id].a.!, self.is_volatile(id)) },
            .has => |id| {
                const t = self.f.values.items[id].ty;
                const opt = self.values[id];
                if (e.cat(t) == .aggregate) return .{ .a = e.read_status(t, opt.a.!, false) };
                return .{ .a = opt.b ?? e.api.build_is_not_null(e.b, opt.a, "") };
            },
            .unwrap => |u| {
                const t = self.f.values.items[u.value].ty;
                const opt = self.values[u.value];
                if (e.cat(t) != .aggregate) return ops.optional_value(e, opt, u.checked, v.span);
                return e.load(ops.optional_addr(e, t, opt.a.!, u.checked, false, v.span), v.ty);
            },
            .unit, .uninitialized => return .{},
            .count => unreachable, // 上面处理了
            .poison => return if (e.cat(v.ty) == .aggregate) .{ .a = e.new_slot(v.ty, "undef") } else ops.poison(e, v.ty), // 聚合：一块没写的栈
            .error_text => |id| return ops.error_text(e, v.ty, self.values[id].a.!),
            .error_name => |name| return .{ .a = e.api.const_int(e.int_t(16), e.error_code(name), 0) },
            .success => |item| return self.wrap(v.ty, item, e.api.const_int(e.int_t(16), 0, 0), result),
            .failure => |id| return self.wrap(v.ty, null, self.values[id].a.!, result),
            .is_error => |id| return .{ .a = e.api.build_i_cmp(e.b, .ne, self.error_code(id), e.api.const_int(e.int_t(16), 0, 0), "") },
            .error_code => |id| return .{ .a = self.error_code(id) },
            .payload => |id| {
                const t = self.f.values.items[id].ty;
                if (e.cat(t) == .aggregate) return e.load(e.part_addr(t, self.values[id].a.!, 0), v.ty);
                return .{ .a = self.values[id].a };
            },
            .assertion => |ex| {
                const ok = self.values[ex.ok].a.!;
                if (ex.kind == .plain) return .{ .a = ops.emit_assertion(e, v.span, ex.text, ex.kind, .eq, ok, .{}, .{}) };
                const cmp = self.f.values.items[ex.ok].op.cmp;
                return .{ .a = ops.emit_assertion(e, v.span, ex.text, ex.kind, cmp.op, ok, self.values[cmp.lhs], self.values[cmp.rhs]) };
            },
            .same_len => |l| {
                same_len(e, self.values[l.first].a.!, self.values[l.other].a.!, v.span);
                return .{};
            },
            .trace => |begin| {
                err_trace(e, begin, v.span);
                return .{};
            },
            .expect => |hint| return .{ .a = e.call_intrinsic("llvm.expect", &.{e.int_t(1)}, &.{ self.values[hint.cond].a, e.bool_const(hint.likely) }) },
            .layout => |s| return ops.layout_value(e, s),
            .int => |x| return .{ .a = e.int_const(e.value_type(v.ty), x) },
            .float_bits => |bits| {
                const width = v.ty.data.float.bits();
                const ty = e.value_type(v.ty);
                if (width > 64) return .{ .a = e.const_float_bits(ty, bits) };
                const raw = e.api.const_int(e.int_t(width), bits as u64, 0);
                return .{ .a = e.api.const_bit_cast(raw, ty) };
            },
            .bool_ => |x| return .{ .a = e.bool_const(x) },
            .unary => |u| return .{ .a = ops.unary(e, u.op, v.ty, self.values[u.operand].a.!, v.span) },
            .fn_ref => |f| return .{ .a = cabi.c_fn_ptr(e, f, ir.callback(v.ty).!) },
            .iface => |it| return ops.iface_value(e, self.values[it.context].a, it.table, it.slots),
            .closure => |c| return .{ .a = e.declare(c.func).func, .b = if (c.context) |ctx| self.values[ctx].a else e.null_ptr() },
            .call => |c| return self.call(c),
            .binary => |s| {
                const lhs = self.values[s.lhs].a.!;
                const rhs = self.values[s.rhs].a.!;
                if (s.checked) return intrinsics.checked_result(e, v.ty, s.op, lhs, rhs);
                return .{ .a = ops.binop(e, s.op, v.ty, lhs, rhs, self.f.values.items[s.rhs].ty, v.span) };
            },
            .cmp => |c| {
                const ty = self.f.values.items[c.lhs].ty;
                if (ty.data == .slice) return .{ .a = ops.str_equal(e, c.op, self.values[c.lhs], self.values[c.rhs]) };
                return .{ .a = ops.scalar_compare(e, c.op, ir.lane(ty), self.values[c.lhs].a.!, self.values[c.rhs].a.!) }; // 向量逐分量比，得 <N x i1>
            },
            .bind => |d| {
                const value = self.values[d.value];
                if (e.dbg != null and !d.local.hidden) {
                    // 同一清理体可能在多个出口生成，变量的栈槽共用，调试声明按各出口所在的范围分别登记。
                    const slot = e.locals.get(d.local) ?? e.new_slot(v.ty, d.local.name);
                    e.store(slot, v.ty, value);
                    if (d.initial) {
                        e.locals.put(e.a, d.local, slot);
                        debug.variable(e, d.local, slot, 0);
                    }
                }
                return value;
            },
        }
    }

    fn edge(self: *Output, dest: ir.Edge) *llvm.BasicBlock {
        const e = self.e;
        // Debug 的溢出检查会分裂原块，必须取检查通过后实际发出跳转的块。
        var from = [_]?*llvm.BasicBlock{e.api.get_insert_block(e.b)};
        const params = self.f.blocks.items[dest.target].params.items;
        for id, i in dest.args, [0..) {
            if (self.incoming.get(params[i])) |slot| {
                e.store(slot, self.f.values.items[id].ty, self.values[id]);
                continue;
            }
            var arg = [_]?*llvm.Value{self.values[id].a};
            const phi = self.values[params[i]];
            e.api.add_incoming(phi.a, &arg, &from, 1);
            if (phi.b) |aux| {
                arg[0] = self.values[id].b.!;
                e.api.add_incoming(aux, &arg, &from, 1);
            }
        }
        return self.blocks[dest.target];
    }

    // 和原路径 emit_into 一致。聚合字段不写，标量和寄存器对保留 poison。
    fn initialize(self: *Output, dst: *llvm.Value, id: ir.Id) void {
        const e = self.e;
        const v = &self.f.values.items[id];
        if (v.op == .uninitialized) {
            if (e.cat(v.ty) != .aggregate) e.store(dst, v.ty, ops.poison(e, v.ty));
        } else e.store(dst, v.ty, self.values[id]);
    }

    fn block(self: *Output, bb: ir.Id) void {
        const e = self.e;
        const b = &self.f.blocks.items[bb];
        e.at_end(self.blocks[bb]);
        for id in b.params.items {
            if (self.incoming.get(id)) |slot| e.copy(self.values[id].a.!, slot, self.f.values.items[id].ty);
        }
        for id, i in b.body.items, [0..) {
            // 最后构造后直接返回的聚合值可写入调用方的返回槽。
            // 所有 alloca 都在入口，不能为每个提前返回分支单独留一份大型载荷。
            const result = if (b.end == .ret and b.end.ret == id and i + 1 == b.body.items.len) e.sret else null;
            self.values[id] = self.instruction(&self.f.values.items[id], result);
        }
        if (self.scopes.len != 0) debug.restore(e, self.scopes[b.scope]);
        if (b.end == .jump) debug.artificial(e) else debug.at(e, b.span);
        switch (b.end) {
            .open => unreachable,
            .unreachable_ => {
                if (e.opts.checks and !e.cur.!.naked) e.panic("reached unreachable code", b.span); // 裸函数没有栈帧：不调 panic
                _ = e.api.build_unreachable(e.b);
            },
            .missing_case => missing_case(e, b.span),
            .switch_ => |sw| {
                const targets = mem.alloc(self.f.a, *llvm.BasicBlock, sw.cases.len);
                for cs, i in sw.cases, [0..) { targets[i] = self.blocks[cs.target]; }
                const has_else = self.f.blocks.items[sw.otherwise].end != .missing_case;
                switch_dispatch(e, self.values[sw.subject].a.!, self.f.values.items[sw.subject].ty, sw.cases, targets, self.blocks[sw.otherwise], has_else, sw.otherwise_hint);
            },
            .call_exit => |c| _ = self.call(c),
            .tail => |c| {
                e.last_call = null;
                _ = self.call(c);
                finish_tail(e);
            },
            .trap => intrinsics.trap(e),
            .panic => |id| intrinsics.stop(e, self.values[id], false, b.span),
            .panic_error => |id| intrinsics.stop(e, self.values[id], true, b.span),
            .ret_void => _ = e.api.build_ret_void(e.b),
            .ret => |id| {
                if (e.sret) |dst| e.store(dst, self.f.ret, self.values[id]);
                return_value(e, self.f.ret, self.values[id]);
            },
            .jump => |dest| {
                const to = self.edge(dest);
                const br = e.api.build_br(e.b, to);
                if (dest.latch) |w| { // 回边：循环属性
                    if (loop_md(e, w)) |md| set_loop(e, br, md);
                }
            },
            .branch => |c| {
                const cond = self.values[c.cond].a.!;
                if (coverage.split(e, cond, c.cover)) |counted| { // --coverage：两条边各插计数
                    e.at_end(counted[0]);
                    e.br(self.edge(c.yes));
                    e.at_end(counted[1]);
                    e.br(self.edge(c.no));
                } else {
                    coverage.hint(e, e.api.build_cond_br(e.b, cond, self.edge(c.yes), self.edge(c.no)), c.cover);
                }
            },
        }
    }
};

// ---------------------------------------------------------------- 控制流的辅助（原来在 stmts.bsl：HIR 直接生成的那条路删了以后只剩这里用）

fn same_len(e: *Emitter, a: *llvm.Value, b: *llvm.Value, span: Span) void {
    e.require(e.api.build_i_cmp(e.b, .eq, a, b, ""), || => {
        const p = e.ptr_t();
        const f = e.runtime("bs_panic_same_len", e.void_t(), &.{ e.usize_t(), e.usize_t(), p, e.int_t(32) }, true);
        _ = e.call_rt(f, &.{ a, b, e.file_name(span), e.i32_const(e.line(span)) });
    });
}

fn err_trace(e: *Emitter, begin: bool, span: Span) void {
    // 错误返回追踪（debug 档）：bs_err_trace(begin, 文件, 行, 函数名)
    if (!e.opts.checks) return;
    const p = e.ptr_t();
    const f = e.runtime("bs_err_trace", e.void_t(), &.{ e.int_t(1), p, e.int_t(32), p }, false);
    e.zext_param(f.func, 0);
    const call = e.call_rt(f, &.{ e.bool_const(begin), e.file_name(span), e.i32_const(e.line(span)), e.string_global(e.cur.!.display) });
    e.zext_arg(call, 0);
}

fn set_loop(e: *Emitter, br: *llvm.Value, md: *llvm.Metadata) void {
    const kind = "llvm.loop";
    e.api.set_metadata(br, e.api.get_md_kind_id_in_context(e.ctx, kind.ptr, kind.len as u32), e.api.metadata_as_value(e.ctx, md));
}

// 循环属性的 llvm.loop 元数据（同 clang 的 #pragma clang loop）；没写属性是空。第 0 个操作数指回自己（先放一个临时的，造好再换）
fn loop_md(e: *Emitter, w: *hir.While) ?*llvm.Metadata {
    if (w.unroll == 0 and w.vectorize < 0) return null;
    const api = e.api;
    var nodes: [5]?*llvm.Metadata = undefined;
    var n: usize = 1;
    if (w.unroll == -1) {
        nodes[n] = md_pair(e, "llvm.loop.unroll.full", null);
        n += 1;
    } else if (w.unroll == 1) {
        nodes[n] = md_pair(e, "llvm.loop.unroll.disable", null);
        n += 1;
    } else if (w.unroll > 1) {
        nodes[n] = md_pair(e, "llvm.loop.unroll.count", e.i32_const(w.unroll as u32));
        n += 1;
    }
    if (w.vectorize == 0) {
        nodes[n] = md_pair(e, "llvm.loop.vectorize.width", e.i32_const(1));
        nodes[n + 1] = md_pair(e, "llvm.loop.interleave.count", e.i32_const(1));
        n += 2;
    } else if (w.vectorize == 1) {
        nodes[n] = md_pair(e, "llvm.loop.vectorize.enable", e.bool_const(true));
        n += 1;
        if (w.vector_width != 0) {
            nodes[n] = md_pair(e, "llvm.loop.vectorize.width", e.i32_const(w.vector_width));
            n += 1;
        }
    }
    const tmp = api.temporary_md_node(e.ctx, null, 0);
    nodes[0] = tmp;
    const md = api.md_node_in_context2(e.ctx, &nodes, n);
    api.metadata_replace_all_uses_with(tmp, md);
    return md;
}

// !{!"名字"} 或 !{!"名字", 值}
fn md_pair(e: *Emitter, name: []const u8, v: ?*llvm.Value) *llvm.Metadata {
    var nodes = [_]?*llvm.Metadata{ e.api.md_string_in_context2(e.ctx, name.ptr, name.len), null };
    if (v != null) nodes[1] = e.api.value_as_metadata(v);
    return e.api.md_node_in_context2(e.ctx, &nodes, if (v != null) 2 else 1);
}

fn return_value(e: *Emitter, rt: *Type, v: Val) void {
    switch (e.abi_cat(rt)) {
        .scalar => _ = e.api.build_ret(e.b, v.a),
        .pair => {
            var agg = e.api.get_poison(e.pair_val_t(rt));
            agg = e.api.build_insert_value(e.b, agg, v.a, 0, "");
            agg = e.api.build_insert_value(e.b, agg, v.b, 1, "");
            _ = e.api.build_ret(e.b, agg);
        },
        else => _ = e.api.build_ret_void(e.b),
    }
}

// 刚生成的调用（e.last_call）标 musttail，后面紧跟 ret 它的结果（HIR、BIR 两条路径共用）
fn finish_tail(e: *Emitter) void {
    const ci = e.last_call.!;
    e.api.set_tail_call_kind(ci, .must_tail);
    const bb = e.api.get_instruction_parent(ci).!;
    while (e.api.get_last_instruction(bb)) |last| {
        if (last == ci) break;
        e.api.instruction_erase_from_parent(last);
    }
    e.at_end(bb);
    if (e.api.get_type_kind(e.api.type_of(ci)) == .void) _ = e.api.build_ret_void(e.b) else _ = e.api.build_ret(e.b, ci);
}

// switch 的大区间：在默认分支里按顺序比
const BigRange = struct { bb: *llvm.BasicBlock, r: hir.Range, hint: hir.Hint };

// 分支的 #branch_hint 换成 switch 的权重：同 clang 的 getLikelihoodWeights（likely 2000、不标的 1、unlikely / cold 0）
fn hint_weight(h: hir.Hint) u32 {
    return switch (h) {
        .likely => 2000,
        .none, .unpredictable => 1,
        .unlikely, .cold => 0,
    };
}

// HIR 和 BIR 共用相同的分派规则。调用方准备好目标块，这里只写分支，不生成分支体。
// 小区间展开成常量，大区间仅在常量都没命中时比较上下界。
fn switch_dispatch(e: *Emitter, key: *llvm.Value, ty: *Type, cases: []const $Case, targets: []const *llvm.BasicBlock, dflt: *llvm.BasicBlock, has_else: bool, fallback_hint: hir.Hint) void {
    const kt = e.api.type_of(key);
    const it = types.int_repr(ty);
    const sg = it != null and it.data.int.is_signed;
    const inst = e.api.build_switch(e.b, key, dflt, cases.len as u32);
    var big = List(BigRange).init(e.a);
    defer big.deinit();
    // 分支标了提示：每个去处一个权重（默认分支在前；没有 else 时默认分支走不到，算 0）
    var hinted = fallback_hint != .none;
    for cs in cases { hinted = hinted or cs.hint != .none; }
    var unpredictable = fallback_hint == .unpredictable;
    const dflt_w: u32 = if (has_else) hint_weight(fallback_hint) else 0;
    var weights = List(u32).init(e.a);
    defer weights.deinit();
    weights.push(dflt_w);
    for cs, i in cases, [0..) {
        const bb = targets[i];
        const w = hint_weight(cs.hint);
        if (cs.hint == .unpredictable) unpredictable = true;
        for v in cs.values {
            e.api.add_case(inst, e.int_const(kt, v), bb);
            weights.push(w);
        }
        for name in cs.errors {
            e.api.add_case(inst, e.api.const_int(kt, e.error_code(name), 0), bb);
            weights.push(w);
        }
        for r in cs.ranges {
            // i512 的闭区间可能横跨整个有符号域，差值回绕为负时一定是大区间。
            const distance = r.hi -% r.lo;
            if (distance < 0 or distance >= 64) {
                big.push(.{ .bb, .r, .hint = cs.hint });
                continue;
            }
            var v = r.lo;
            while (true) {
                e.api.add_case(inst, e.int_const(kt, v), bb);
                weights.push(w);
                if (v == r.hi) break;
                v += 1;
            }
        }
    }
    if (hinted) e.branch_weights(inst, weights.items);
    if (unpredictable) e.mark_unpredictable(inst);
    if (big.items.len == 0) return;
    const first = e.new_block("switch.range");
    e.api.set_successor(inst, 0, first);
    e.at_end(first);
    for x, i in big.items, [0..) {
        const lo = e.api.build_i_cmp(e.b, if (sg) .sge else .uge, key, e.int_const(kt, x.r.lo), "");
        const hi = e.api.build_i_cmp(e.b, if (sg) .sle else .ule, key, e.int_const(kt, x.r.hi), "");
        const next = if (i + 1 == big.items.len) dflt else e.new_block("switch.range");
        const br = e.cond_br(e.api.build_and(e.b, lo, hi, ""), x.bb, next);
        if (hinted) e.branch_weights(br, &.{ hint_weight(x.hint), dflt_w });
        if (next != dflt) e.at_end(next);
    }
}

fn missing_case(e: *Emitter, span: Span) void {
    if (e.opts.checks) e.panic("switch got a value it doesn't handle (an enum or union holding a value that isn't one of its members)", span);
    _ = e.api.build_unreachable(e.b);
}

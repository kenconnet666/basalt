// BIR → LLVM。复用原有 ABI、算术检查、调试栈槽以及函数序言和尾声。
// 先建全部块参数，再按支配顺序生成指令。循环回边只补 incoming。
import std.core.mem;
import std.core.collections.{HashMap};
import std.core.fmt;
import std.core.io;
import .cabi;
import ..sema.hir;
import ..sema.types.{Type};
import ..bir.ir;
import ..bir.lower;
import ..bir.verify;
import ..bir.print;
import .llvm;
import .emit.{Emitter, Val};
import .debug;
import .exprs;
import .intrinsics;
import .stmts;
import .coverage;

pub fn fallback(e: *Emitter, src: *hir.Function, reason: []const u8, note: []const u8 = "") void {
    var w = io.ListWriter{ .list = e.opts.bir.!, .a = e.a };
    if (note.len == 0) w.writer().print($"llvm fn {src.symbol} ({reason})\n").! else w.writer().print($"llvm fn {src.symbol} ({reason}) [{note}]\n").!;
}

pub fn generate(e: *Emitter, src: *hir.Function) bool {
    var arena = mem.Arena.init(e.a);
    defer arena.deinit();
    const a = arena.allocator();
    var note: []const u8 = "";
    const f = lower.lower(a, src, e.w.types, e.opts.checks, &note) catch |err| {
        fallback(e, src, #error_name(err), note);
        return false;
    };
    var culprit: ?ir.Id = null;
    const order = verify.verify(&f, &culprit) catch |err| {
        const at = if (culprit) |id| fmt.alloc_print(a, $" at %{id} ({#tag_name(f.values.items[id].op)})") else "";
        e.todo(fmt.alloc_print(e.names.allocator(), $"invalid BIR for {src.symbol}{at}: {#error_name(err)}"));
        if (e.opts.bir_dump) { // 校验不过的也打出来（--bir）：看得到是哪条
            var w = io.ListWriter{ .list = e.opts.bir.!, .a = e.a };
            print.dump(w.writer(), &f);
        }
        return true;
    };
    if (e.opts.bir_dump) {
        var w = io.ListWriter{ .list = e.opts.bir.!, .a = e.a };
        print.dump(w.writer(), &f);
    }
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
        out.values[f.blocks.items[0].params.items[i]] = e.load(e.locals.get(p).!, p.ty);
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
    for bb in order { out.block(bb); }
    e.fast = saved_fast;
    debug.restore(e, root);
    return true;
}

const Output = struct {
    e: *Emitter,
    f: *const ir.Function,
    blocks: []*llvm.BasicBlock,
    values: []Val,
    incoming: HashMap(ir.Id, *llvm.Value) = .{},
    scopes: []debug.Saved = &.{},

    fn c_args(self: *Output, c: ir.Call) cabi.CallArgs {
        const args = mem.alloc(self.f.a, Val, c.args.len);
        for id, i in c.args, [0..) { args[i] = self.values[id]; }
        return .{ .values = args };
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
            if (e.cat(t) == .aggregate) {
                // Basalt 参数有 noalias 约定，即使传入两次同一个值也要各有副本。
                args[n] = e.new_slot(t, "arg");
                e.store(args[n].!, t, arg);
            } else args[n] = arg.a;
            n += 1;
            if (arg.b) |aux| {
                args[n] = aux;
                n += 1;
            }
        }
        return exprs.call_ready(e, ty, callee, ft.ret, args[0..n], dst, null);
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
                const ptr = exprs.iface_method(e, receiver.b.!, m.slot);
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
                ptr = exprs.variant_addr(e, t, self.values[p.parent].a.!, p.index, loc.checked, v.span);
            },
            .optional => |id| {
                const t = self.f.values.items[id].ty;
                elem = t.data.optional;
                ptr = exprs.optional_addr(e, t, self.values[id].a.!, loc.checked, self.is_volatile(id), v.span);
            },
            .array => |id| {
                const t = self.f.values.items[id].ty;
                if (t.data == .vector) { // 存着的向量的一个分量：第 i 个在 i 倍分量大小的地方（同原路径）
                    elem = t.data.vector.elem;
                    const i = self.values[loc.index.!].a.!;
                    if (loc.checked and e.opts.checks) exprs.bounds(e, i, e.usize_const(t.data.vector.len), v.span);
                    ptr = exprs.gep1(e, e.mem_type(elem), self.values[id].a.!, i);
                } else {
                    elem = t.data.array.elem;
                    ptr = exprs.array_element(e, t, self.values[id].a.!, self.values[loc.index.!].a.!, loc.checked, v.span);
                }
            },
            .slot => |id| {
                elem = self.f.values.items[id].ty;
                ptr = self.values[id].a.!;
            },
            .global => |g| {
                elem = g.ty.!;
                ptr = exprs.global_address(e, g);
            },
            .value => |id| {
                const t = self.f.values.items[id].ty;
                elem = ir.element(t).!;
                const base = self.values[id];
                ptr = base.a.!;
                if (loc.index) |index| {
                    const i = self.values[index].a.!;
                    if (t.data == .gpu_buffer) { // GPU 的缓冲：llvm.spv.resource.getpointer 给 StorageBuffer（addrspace(11)）里的地址，下标是 i32（同老路径）
                        const i32_index = e.api.build_int_cast2(e.b, i, e.int_t(32), 0, "");
                        const p11 = e.api.pointer_type_in_context(e.ctx, 11);
                        ptr = e.call_intrinsic("llvm.spv.resource.getpointer", &.{ p11, e.api.type_of(ptr), e.int_t(32) }, &.{ ptr, i32_index });
                    } else {
                        if (loc.checked and e.opts.checks and t.data == .slice) exprs.bounds(e, i, base.b.!, v.span);
                        ptr = exprs.gep1(e, e.mem_type(elem), ptr, i);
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
                return exprs.emit_asm(e, a.template, a.constraints, a.side_effects, v.ty, tys, vals);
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
                    const ptr = exprs.array_element(e, v.ty, dst, e.usize_const(i), false, v.span);
                    self.initialize(ptr, id);
                }
                return .{ .a = dst };
            },
            .array_item => |item| {
                const t = self.f.values.items[item.base].ty;
                if (t.data == .vector) { // 向量值的一个分量：debug 档查下标，取出来
                    const i = self.values[item.index].a.!;
                    if (item.checked and e.opts.checks) exprs.bounds(e, i, e.usize_const(t.data.vector.len), v.span);
                    return .{ .a = e.api.build_extract_element(e.b, self.values[item.base].a, i, "") };
                }
                const ptr = exprs.array_element(e, t, self.values[item.base].a.!, self.values[item.index].a.!, item.checked, v.span);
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
                exprs.init_variant(e, v.ty, dst, u.index);
                if (u.value) |id| e.store(exprs.variant_addr(e, v.ty, dst, u.index, false, v.span), self.f.values.items[id].ty, self.values[id]);
                return .{ .a = dst };
            },
            .tag => |id| return exprs.union_tag(e, self.f.values.items[id].ty, self.values[id].a.!),
            .project => |p| {
                const base = self.f.values.items[p.base].ty;
                return e.load(exprs.variant_addr(e, base, self.values[p.base].a.!, p.index, p.checked, v.span), v.ty);
            },
            .store => |s| {
                const ty = self.f.values.items[s.value].ty;
                e.store_as(self.values[s.address].a.!, ty, self.values[s.value], self.is_volatile(s.address));
                return .{};
            },
            .hash => |h| return .{ .a = exprs.hash_value(e, h.kind, self.values[h.input], if (h.other) |rhs| self.values[rhs].a else null) },
            .len => |id| return .{ .a = self.values[id].b },
            .array_len => |id| return .{ .a = e.usize_const(self.f.values.items[id].ty.data.array.len) },
            .ptr => |id| return .{ .a = self.values[id].a },
            .closure_ctx => |id| return .{ .a = self.values[id].b },
            .int_from_ptr => |id| return .{ .a = e.api.build_ptr_to_int(e.b, self.values[id].a, e.usize_t(), "") },
            .ptr_from_int => |id| return .{ .a = e.api.build_int_to_ptr(e.b, self.values[id].a, e.ptr_t(), "") },
            .offset => |o| {
                const count = self.values[o.count].a.!;
                return .{ .a = exprs.binop(e, if (o.subtract) .sub else .add, v.ty, self.values[o.base].a.!, count, self.f.values.items[o.count].ty, v.span) };
            },
            .ptr_cast, .const_cast, .freeze, .assume_zero_end, .widen_error, .error_number => |id| return self.values[id],
            .slice => |s| {
                const base = self.values[s.base];
                const hi = if (s.hi) |id| self.values[id].a.! else base.b.!;
                return exprs.slice_value(e, e.mem_type(v.ty.data.slice.elem), base.a.!, base.b, self.values[s.lo].a.!, hi, v.span);
            },
            .enum_cast => |c| return exprs.enum_cast(e, self.values[c.value].a.!, self.f.values.items[c.value].ty, v.ty, c.checked, v.span),
            .enum_name => |id| return exprs.enum_name(e, self.f.values.items[id].ty, self.values[id].a.!),
            // 向量逐个分量转：按分量的类型挑指令（同老路径的 cast_value）
            .resize => |c| return exprs.resize(e, self.values[c.value], ir.lane(self.f.values.items[c.value].ty), ir.lane(v.ty), e.value_type(v.ty), c.checked, v.span),
            .int_to_float, .float_to_int_sat, .float_resize => |id| return exprs.float_cast(e, self.values[id], ir.lane(self.f.values.items[id].ty), ir.lane(v.ty), e.value_type(v.ty)),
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
                if (e.cat(t) != .aggregate) return exprs.optional_value(e, opt, u.checked, v.span);
                return e.load(exprs.optional_addr(e, t, opt.a.!, u.checked, false, v.span), v.ty);
            },
            .unit, .uninitialized => return .{},
            .count => |c| {
                coverage.count(e, c.key, c.from, c.to);
                return .{};
            },
            .poison => return if (e.cat(v.ty) == .aggregate) .{ .a = e.new_slot(v.ty, "undef") } else exprs.poison(e, v.ty), // 聚合：一块没写的栈
            .error_text => |id| return exprs.error_text(e, v.ty, self.values[id].a.!),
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
                if (ex.kind == .plain) return .{ .a = exprs.emit_assertion(e, v.span, ex.text, ex.kind, .eq, ok, .{}, .{}) };
                const cmp = self.f.values.items[ex.ok].op.cmp;
                return .{ .a = exprs.emit_assertion(e, v.span, ex.text, ex.kind, cmp.op, ok, self.values[cmp.lhs], self.values[cmp.rhs]) };
            },
            .same_len => |l| {
                stmts.same_len(e, self.values[l.first].a.!, self.values[l.other].a.!, v.span);
                return .{};
            },
            .trace => |begin| {
                stmts.err_trace(e, begin, v.span);
                return .{};
            },
            .expect => |hint| return .{ .a = e.call_intrinsic("llvm.expect", &.{e.int_t(1)}, &.{ self.values[hint.cond].a, e.bool_const(hint.likely) }) },
            .layout => |s| return exprs.layout_value(e, s),
            .int => |x| return .{ .a = e.int_const(e.value_type(v.ty), x) },
            .float_bits => |bits| {
                const width = v.ty.data.float.bits();
                const ty = e.value_type(v.ty);
                if (width > 64) return .{ .a = e.const_float_bits(ty, bits) };
                const raw = e.api.const_int(e.int_t(width), bits as u64, 0);
                return .{ .a = e.api.const_bit_cast(raw, ty) };
            },
            .bool_ => |x| return .{ .a = e.bool_const(x) },
            .unary => |u| return .{ .a = exprs.unary(e, u.op, v.ty, self.values[u.operand].a.!, v.span) },
            .fn_ref => |f| return .{ .a = cabi.c_fn_ptr(e, f, ir.callback(v.ty).!) },
            .iface => |it| return exprs.iface_value(e, self.values[it.context].a, it.table, it.slots),
            .closure => |c| return .{ .a = e.declare(c.func).func, .b = if (c.context) |ctx| self.values[ctx].a else e.null_ptr() },
            .call => |c| return self.call(c),
            .binary => |s| {
                const lhs = self.values[s.lhs].a.!;
                const rhs = self.values[s.rhs].a.!;
                if (s.checked) return intrinsics.checked_result(e, v.ty, s.op, lhs, rhs);
                return .{ .a = exprs.binop(e, s.op, v.ty, lhs, rhs, self.f.values.items[s.rhs].ty, v.span) };
            },
            .cmp => |c| {
                const ty = self.f.values.items[c.lhs].ty;
                if (ty.data == .slice) return .{ .a = exprs.str_equal(e, c.op, self.values[c.lhs], self.values[c.rhs]) };
                return .{ .a = exprs.scalar_compare(e, c.op, ir.lane(ty), self.values[c.lhs].a.!, self.values[c.rhs].a.!) }; // 向量逐分量比，得 <N x i1>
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
            if (e.cat(v.ty) != .aggregate) e.store(dst, v.ty, exprs.poison(e, v.ty));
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
            .missing_case => stmts.missing_case(e, b.span),
            .switch_ => |sw| {
                const targets = mem.alloc(self.f.a, *llvm.BasicBlock, sw.cases.len);
                for cs, i in sw.cases, [0..) { targets[i] = self.blocks[cs.target]; }
                const has_else = self.f.blocks.items[sw.otherwise].end != .missing_case;
                stmts.switch_dispatch(e, self.values[sw.subject].a.!, self.f.values.items[sw.subject].ty, sw.cases, targets, self.blocks[sw.otherwise], has_else, sw.otherwise_hint);
            },
            .call_exit => |c| _ = self.call(c),
            .tail => |c| {
                e.last_call = null;
                _ = self.call(c);
                stmts.finish_tail(e);
            },
            .trap => intrinsics.trap(e),
            .panic => |id| intrinsics.stop(e, self.values[id], false, b.span),
            .panic_error => |id| intrinsics.stop(e, self.values[id], true, b.span),
            .ret_void => _ = e.api.build_ret_void(e.b),
            .ret => |id| {
                if (e.sret) |dst| e.store(dst, self.f.ret, self.values[id]);
                stmts.return_value(e, self.f.ret, self.values[id]);
            },
            .jump => |dest| {
                const to = self.edge(dest);
                const br = e.api.build_br(e.b, to);
                if (dest.latch) |w| { // 回边：循环属性
                    if (stmts.loop_md(e, w)) |md| stmts.set_loop(e, br, md);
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

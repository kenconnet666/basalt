// BIR → LLVM。复用原有 ABI、算术检查、调试栈槽以及函数序言和尾声。
// 先建全部块参数，再按支配顺序生成指令。循环回边只补 incoming。
import std.core.mem;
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

pub fn fallback(e: *Emitter, src: *hir.Function, reason: []const u8) void {
    var w = io.ListWriter{ .list = e.opts.bir.?, .a = e.a };
    w.writer().print($"llvm fn {src.symbol} ({reason})\n").!;
}

pub fn generate(e: *Emitter, src: *hir.Function) bool {
    var arena = mem.Arena.init(e.a);
    defer arena.deinit();
    const a = arena.allocator();
    const f = lower.lower(a, src, e.w.types) catch |err| {
        fallback(e, src, #error_name(err));
        return false;
    };
    const order = verify.verify(&f) catch |err| {
        e.todo(fmt.alloc_print(e.names.allocator(), $"invalid BIR for {src.symbol}: {#error_name(err)}").!);
        return true;
    };
    var w = io.ListWriter{ .list = e.opts.bir.?, .a = e.a };
    print.dump(w.writer(), &f);
    var out = Output{ .e, .f = &f, .blocks = mem.alloc(a, *llvm.BasicBlock, f.blocks.items.len).!, .values = mem.alloc(a, Val, f.values.items.len).! };
    const func_scope = if (e.dbg) |d| d.scope else null;
    defer if (e.dbg) |d| d.scope = func_scope;
    if (func_scope) |root| {
        out.scopes = mem.alloc(a, *llvm.Metadata, f.scopes.items.len + 1).!;
        out.scopes[0] = root;
        for (f.scopes.items, 0..) |scope, i| out.scopes[i + 1] = debug.lexical(e, out.scopes[scope.parent], scope.span);
    }
    out.blocks[0] = e.api.get_insert_block(e.b).?;
    for (src.params, 0..) |p, i| {
        out.values[f.blocks.items[0].params.items[i]] = e.load(e.locals.get(p).?, p.ty);
    }
    // 以 CFG 的逆后序布置 LLVM 块，避免把循环出口插入尚未结束的局部变量作用域。
    for (order[1..]) |bb| {
        const b = &f.blocks.items[bb];
        out.blocks[bb] = e.new_block("bir");
        e.at_end(out.blocks[bb]);
        for (b.params.items) |id| {
            const ty = f.values.items[id].ty;
            if (e.cat(ty) == .pair) {
                const parts = e.pair_parts(ty);
                out.values[id] = .{ .a = e.api.build_phi(e.b, parts[0].val, "arg"), .b = e.api.build_phi(e.b, parts[1].val, "arg.aux") };
            } else out.values[id] = .{ .a = e.api.build_phi(e.b, e.value_type(ty), "arg") };
        }
    }
    for (order) |bb| out.block(bb);
    return true;
}

const Output = struct {
    e: *Emitter,
    f: *const ir.Function,
    blocks: []*llvm.BasicBlock,
    values: []Val,
    scopes: []*llvm.Metadata = &.{},

    fn c_args(self: *Output, c: ir.Call) cabi.CallArgs {
        const args = mem.alloc(self.f.a, Val, c.args.len).!;
        for (c.args, 0..) |id, i| args[i] = self.values[id];
        return .{ .values = args };
    }

    fn native_args(self: *Output, c: ir.Call) []?*llvm.Value {
        const args = mem.alloc(self.f.a, ?*llvm.Value, c.args.len * 2).!;
        var n: usize = 0;
        for (c.args) |id| {
            const arg = self.values[id];
            args[n] = arg.a;
            n += 1;
            if (arg.b) |aux| {
                args[n] = aux;
                n += 1;
            }
        }
        return args[0..n];
    }

    fn call(self: *Output, c: ir.Call) Val {
        const e = self.e;
        if (e.dbg) |d| d.call_count += 1;
        const ft = c.sig.data.function;
        switch (c.target) {
            .direct => |f| {
                const info = e.declare(f).*;
                if (info.c) |l| return cabi.c_call(e, l, ft, info.func, self.c_args(c), null);
                const result = exprs.call_ready(e, info.ty, info.func, ft.ret, self.native_args(c), null, null);
                e.param_attrs(e.last_call.?, true, ft, false, info.first);
                return result;
            },
            .indirect => |id| {
                const ptr = self.values[id].a.?;
                if (cabi.lower(e, c.sig, false)) |l| return cabi.c_call(e, l, ft, ptr, self.c_args(c), null);
                var sret = false;
                const ty = e.lower_fn(ft, &sret, null);
                return exprs.call_ready(e, ty, ptr, ft.ret, self.native_args(c), null, null);
            },
        }
    }

    fn address(self: *Output, loc: ir.Address, v: *const ir.Value) Val {
        const e = self.e;
        var elem: *Type = undefined;
        var ptr: *llvm.Value = undefined;
        switch (loc.base) {
            .global => |g| {
                elem = g.ty.?;
                ptr = exprs.global_address(e, g);
            },
            .value => |id| {
                const t = self.f.values.items[id].ty;
                elem = ir.element(t).?;
                const base = self.values[id];
                ptr = base.a.?;
                if (loc.index) |index| {
                    const i = self.values[index].a.?;
                    if (loc.checked and e.opts.checks and t.data == .slice) exprs.bounds(e, i, base.b.?, v.span);
                    ptr = exprs.gep1(e, e.mem_type(elem), ptr, i);
                }
            },
        }
        for (loc.fields) |n| {
            ptr = e.field_addr(elem, ptr, n);
            elem = elem.data.struct_.fields.items[n].ty;
        }
        return .{ .a = ptr };
    }

    fn is_volatile(self: *Output, addr: ir.Id) bool {
        const base = self.f.values.items[addr].op.address.base;
        return base == .value and ir.volatile_access(self.f.values.items[base.value].ty);
    }

    fn error_code(self: *Output, id: ir.Id) *llvm.Value {
        const v = self.values[id];
        return v.b orelse v.a.?;
    }

    fn instruction(self: *Output, v: *const ir.Value) Val {
        const e = self.e;
        if (self.scopes.len != 0) e.dbg.?.scope = self.scopes[v.scope];
        debug.at(e, v.span);
        switch (v.op) {
            .param => unreachable,
            .bytes => |s| return .{ .a = e.string_global(s), .b = e.usize_const(s.len) },
            .ref => |id| return self.values[id],
            .address => |loc| return self.address(loc, v),
            .load => |id| return e.load_as(self.values[id].a.?, v.ty, self.is_volatile(id)),
            .store => |s| {
                const ty = self.f.values.items[s.value].ty;
                e.store_as(self.values[s.address].a.?, ty, self.values[s.value], self.is_volatile(s.address));
                return .{};
            },
            .len => |id| return .{ .a = self.values[id].b },
            .ptr => |id| return .{ .a = self.values[id].a },
            .freeze, .widen_error => |id| return self.values[id],
            .slice => |s| {
                const base = self.values[s.base];
                const hi = if (s.hi) |id| self.values[id].a.? else base.b.?;
                return exprs.slice_value(e, e.mem_type(v.ty.data.slice.elem), base.a.?, base.b, self.values[s.lo].a.?, hi, v.span);
            },
            .enum_cast => |c| return exprs.enum_cast(e, self.values[c.value].a.?, self.f.values.items[c.value].ty, v.ty, c.checked, v.span),
            .enum_name => |id| return exprs.enum_name(e, self.f.values.items[id].ty, self.values[id].a.?),
            .resize => |c| return exprs.resize(e, self.values[c.value], self.f.values.items[c.value].ty, v.ty, e.value_type(v.ty), c.checked, v.span),
            .none => {
                if (v.ty.data.optional.data == .pointer) return .{ .a = e.null_ptr() };
                return .{ .a = e.api.const_null(e.pair_parts(v.ty)[0].val), .b = e.bool_const(false) };
            },
            .some => |id| {
                if (v.ty.data.optional.data == .pointer) return self.values[id];
                return .{ .a = self.values[id].a, .b = e.bool_const(true) };
            },
            .has => |id| {
                const opt = self.values[id];
                return .{ .a = opt.b orelse e.api.build_is_not_null(e.b, opt.a, "") };
            },
            .unwrap => |u| return exprs.optional_value(e, self.values[u.value], u.checked, v.span),
            .unit => return .{},
            .error_text => |id| return exprs.error_text(e, v.ty, self.values[id].a.?),
            .error_name => |name| return .{ .a = e.api.const_int(e.int_t(16), e.error_code(name), 0) },
            .success => |item| {
                const zero = e.api.const_int(e.int_t(16), 0, 0);
                if (item) |id| return .{ .a = self.values[id].a, .b = zero };
                return .{ .a = zero };
            },
            .failure => |id| {
                if (v.ty.data.error_union.payload.data == .void_) return self.values[id];
                return .{ .a = e.api.const_null(e.pair_parts(v.ty)[0].val), .b = self.values[id].a };
            },
            .is_error => |id| return .{ .a = e.api.build_i_cmp(e.b, .ne, self.error_code(id), e.api.const_int(e.int_t(16), 0, 0), "") },
            .error_code => |id| return .{ .a = self.error_code(id) },
            .payload => |id| return .{ .a = self.values[id].a },
            .trace => |begin| {
                stmts.err_trace(e, begin, v.span);
                return .{};
            },
            .expect => |hint| return .{ .a = e.call_intrinsic("llvm.expect", &.{e.int_t(1)}, &.{ self.values[hint.cond].a, e.bool_const(hint.likely) }) },
            .layout => |s| return exprs.layout_value(e, s),
            .int => |x| return .{ .a = e.int_const(e.value_type(v.ty), x) },
            .bool_ => |x| return .{ .a = e.bool_const(x) },
            .unary => |u| return .{ .a = exprs.unary(e, u.op, v.ty, self.values[u.operand].a.?, v.span) },
            .fn_ref => |f| return .{ .a = cabi.c_fn_ptr(e, f, ir.callback(v.ty).?) },
            .call => |c| return self.call(c),
            .binary => |s| {
                const lhs = self.values[s.lhs].a.?;
                const rhs = self.values[s.rhs].a.?;
                if (s.checked) return intrinsics.checked_result(e, v.ty, s.op, lhs, rhs);
                return .{ .a = exprs.binop(e, s.op, v.ty, lhs, rhs, self.f.values.items[s.rhs].ty, v.span) };
            },
            .cmp => |c| {
                const ty = self.f.values.items[c.lhs].ty;
                if (ty.data == .slice) return .{ .a = exprs.str_equal(e, c.op, self.values[c.lhs], self.values[c.rhs]) };
                return .{ .a = exprs.int_compare(e, c.op, ty, self.values[c.lhs].a.?, self.values[c.rhs].a.?) };
            },
            .bind => |d| {
                const value = self.values[d.value];
                if (e.dbg != null and !d.local.hidden) {
                    // 同一清理体可能在多个出口生成，变量的栈槽共用，调试声明按各出口所在的范围分别登记。
                    const slot = e.locals.get(d.local) orelse e.new_slot(v.ty, d.local.name);
                    e.store(slot, v.ty, value);
                    if (d.initial) {
                        e.locals.put(e.a, d.local, slot).!;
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
        for (dest.args, 0..) |id, i| {
            var arg = [_]?*llvm.Value{self.values[id].a};
            const phi = self.values[params[i]];
            e.api.add_incoming(phi.a, &arg, &from, 1);
            if (phi.b) |aux| {
                arg[0] = self.values[id].b.?;
                e.api.add_incoming(aux, &arg, &from, 1);
            }
        }
        return self.blocks[dest.target];
    }

    fn block(self: *Output, bb: ir.Id) void {
        const e = self.e;
        const b = &self.f.blocks.items[bb];
        e.at_end(self.blocks[bb]);
        for (b.body.items) |id| self.values[id] = self.instruction(&self.f.values.items[id]);
        if (self.scopes.len != 0) e.dbg.?.scope = self.scopes[b.scope];
        if (b.end == .jump) debug.artificial(e) else debug.at(e, b.span);
        switch (b.end) {
            .open => unreachable,
            .unreachable_ => {
                if (e.opts.checks) e.panic("reached unreachable code", b.span);
                _ = e.api.build_unreachable(e.b);
            },
            .missing_case => stmts.missing_case(e, b.span),
            .switch_ => |sw| {
                const targets = mem.alloc(self.f.a, *llvm.BasicBlock, sw.cases.len).!;
                for (sw.cases, 0..) |cs, i| targets[i] = self.blocks[cs.target];
                const has_else = self.f.blocks.items[sw.otherwise].end != .missing_case;
                stmts.switch_dispatch(e, self.values[sw.subject].a.?, self.f.values.items[sw.subject].ty, sw.cases, targets, self.blocks[sw.otherwise], has_else, sw.otherwise_hint);
            },
            .panic_error => |id| intrinsics.stop(e, self.values[id], true, b.span),
            .ret_void => _ = e.api.build_ret_void(e.b),
            .ret => |id| stmts.return_value(e, self.f.ret, self.values[id]),
            .jump => |dest| e.br(self.edge(dest)),
            .branch => |c| _ = e.api.build_cond_br(e.b, self.values[c.cond].a, self.edge(c.yes), self.edge(c.no)),
        }
    }
};

// BIR → LLVM。复用原有 ABI、算术检查、调试栈槽以及函数序言和尾声。
// 先建全部块参数，再按支配顺序生成指令。循环回边只补 incoming。
import std.core.mem;
import std.core.fmt;
import std.core.io;
import .cabi;
import ..sema.hir;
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
    const f = lower.lower(a, src) catch |err| {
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
    out.blocks[0] = e.api.get_insert_block(e.b).?;
    for (src.params, 0..) |p, i| {
        out.values[f.blocks.items[0].params.items[i]] = e.load(e.locals.get(p).?, p.ty);
    }
    for (f.blocks.items[1..], 1..) |*b, bb| {
        out.blocks[bb] = e.new_block("bir");
        e.at_end(out.blocks[bb]);
        for (b.params.items) |id| {
            out.values[id] = .{ .a = e.api.build_phi(e.b, e.value_type(f.values.items[id].ty), "arg") };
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

    fn call(self: *Output, c: ir.Call) Val {
        const e = self.e;
        if (e.dbg) |d| d.call_count += 1;
        const ft = c.sig.data.function;
        const args = mem.alloc(self.f.a, ?*llvm.Value, c.args.len).!;
        for (c.args, 0..) |id, i| args[i] = self.values[id].a;
        switch (c.target) {
            .direct => |f| {
                const info = e.declare(f).*;
                if (info.c) |l| return cabi.c_call(e, l, ft, info.func, .{ .scalars = args }, null);
                const result = exprs.call_ready(e, info.ty, info.func, ft.ret, args, null, null);
                e.param_attrs(e.last_call.?, true, ft, false, info.first);
                return result;
            },
            .indirect => |id| {
                const ptr = self.values[id].a.?;
                if (cabi.lower(e, c.sig, false)) |l| return cabi.c_call(e, l, ft, ptr, .{ .scalars = args }, null);
                var sret = false;
                const ty = e.lower_fn(ft, &sret, null);
                return exprs.call_ready(e, ty, ptr, ft.ret, args, null, null);
            },
        }
    }

    fn instruction(self: *Output, v: *const ir.Value) Val {
        const e = self.e;
        debug.at(e, v.span);
        switch (v.op) {
            .param => unreachable,
            .layout => |s| return exprs.layout_value(e, s),
            .int => |x| return .{ .a = e.int_const(e.value_type(v.ty), x) },
            .bool_ => |x| return .{ .a = e.bool_const(x) },
            .invert => |id| return .{ .a = e.api.build_not(e.b, self.values[id].a, "") },
            .fn_ref => |f| return .{ .a = cabi.c_fn_ptr(e, f, ir.callback(v.ty).?) },
            .call => |c| return self.call(c),
            .add => |s| {
                const lhs = self.values[s.lhs].a.?;
                const rhs = self.values[s.rhs].a.?;
                const op: hir.BinOp = switch (s.op) {
                    .plain => .add,
                    .wrap => .add_wrap,
                    .sat => .add_sat,
                    .checked => {
                        const name = if (v.ty.data.optional.data.int.is_signed) "llvm.sadd.with.overflow" else "llvm.uadd.with.overflow";
                        return intrinsics.checked_result(e, v.ty, name, lhs, rhs);
                    },
                };
                return .{ .a = exprs.binop(e, op, v.ty, lhs, rhs, v.ty, v.span) };
            },
            .cmp => |c| {
                const ty = self.f.values.items[c.lhs].ty;
                return .{ .a = exprs.int_compare(e, c.op, ty, self.values[c.lhs].a.?, self.values[c.rhs].a.?) };
            },
            .bind => |d| {
                const value = self.values[d.value];
                if (e.dbg != null) {
                    const slot = if (d.initial) e.new_slot(v.ty, d.local.name) else e.locals.get(d.local).?;
                    e.store(slot, v.ty, value);
                    if (d.initial) {
                        e.locals.put(e.a, d.local, slot).!;
                        debug.initialized_after(e, d.local, slot, d.calls);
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
            e.api.add_incoming(self.values[params[i]].a, &arg, &from, 1);
        }
        return self.blocks[dest.target];
    }

    fn block(self: *Output, bb: ir.Id) void {
        const e = self.e;
        const b = &self.f.blocks.items[bb];
        e.at_end(self.blocks[bb]);
        for (b.body.items) |id| self.values[id] = self.instruction(&self.f.values.items[id]);
        if (b.end == .jump) debug.artificial(e) else debug.at(e, b.span);
        switch (b.end) {
            .open => unreachable,
            .ret => |id| stmts.return_value(e, self.f.ret, self.values[id]),
            .jump => |dest| e.br(self.edge(dest)),
            .branch => |c| _ = e.api.build_cond_br(e.b, self.values[c.cond].a, self.edge(c.yes), self.edge(c.no)),
        }
    }
};

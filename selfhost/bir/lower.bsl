// 先在独立 arena 里完整转换一个函数，成功后才允许后端写指令。
// 暂不支持的语言结构放弃整个函数；不在同一函数里拼接两套局部变量语义。
import std.core.mem;
import std.core.collections.{List};
import ..sema.hir;
import ..sema.checker.{Span};
import .ir;
import .ir.{Id};

fn addition(op: hir.BinOp) !ir.Add {
    return switch (op) {
        .add => .plain,
        .add_wrap => .wrap,
        .add_sat => .sat,
        else => return error.operation,
    };
}

const Binding = struct { local: *hir.Local, id: Id };
const Builder = struct {
    f: *ir.Function,
    bb: Id,
    locals: List(Binding) = .{},

    fn find(self: *Builder, l: *hir.Local) !*Binding {
        for (self.locals.items) |*b| if (b.local == l) return b;
        return error.local;
    }

    fn expr(self: *Builder, x: *hir.Expr) !Id {
        if (!ir.result(x.ty)) return error.type;
        const op: ir.Op = switch (x.data) {
            .local => |l| return (try self.find(l)).id,
            .int => |n| .{ .int = n },
            .bool_ => |b| .{ .bool_ = b },
            .binary => |b| .{ .add = .{ .op = try addition(b.op), .lhs = try self.expr(b.lhs), .rhs = try self.expr(b.rhs) } },
            .compare => |c| blk: {
                if (!ir.integer(c.lhs.ty)) return error.comparison;
                break :blk .{ .cmp = .{ .op = c.op, .lhs = try self.expr(c.lhs), .rhs = try self.expr(c.rhs) } };
            },
            .intrinsic => |i| blk: {
                if (i.op != .checked_add) return error.intrinsic;
                break :blk .{ .add = .{ .op = .checked, .lhs = try self.expr(i.args[0]), .rhs = try self.expr(i.args[1]) } };
            },
            else => return error.expression,
        };
        return self.f.put(self.bb, x.ty, x.span, op);
    }

    fn bind(self: *Builder, b: *Binding, id: Id, initial: bool, span: Span) void {
        b.id = self.f.put(self.bb, b.local.ty, span, .{ .bind = .{ .local = b.local, .value = id, .initial } });
    }

    fn open(self: *Builder) bool {
        return self.f.blocks.items[self.bb].end == .open;
    }

    fn snapshot(self: *Builder) []Id {
        const ids = mem.alloc(self.f.a, Id, self.locals.items.len).!;
        for (self.locals.items, 0..) |b, i| ids[i] = b.id;
        return ids;
    }

    fn restore(self: *Builder, ids: []const Id) void {
        for (self.locals.items, 0..) |*b, i| b.id = ids[i];
    }

    fn branch(self: *Builder, x: hir.If, span: Span) !void {
        const cond = try self.expr(x.cond);
        const before = self.snapshot();
        const yes = self.f.block();
        const no = self.f.block();
        self.f.finish(self.bb, x.cond.span, .{ .branch = .{ .cond, .yes = .{ .target = yes }, .no = .{ .target = no } } });
        self.bb = yes;
        try self.stmt(x.then, false);
        const left = self.bb;
        const values = self.snapshot();
        self.restore(before);
        self.bb = no;
        if (x.otherwise) |o| try self.stmt(o, false);
        // 已经返回的一侧没有出边。两侧都到达合流点时只传不同的值。
        if (self.f.blocks.items[left].end != .open) return;
        if (!self.open()) {
            self.bb = left;
            self.restore(values);
            return;
        }
        const join = self.f.block();
        var lhs: List(Id) = .{};
        var rhs: List(Id) = .{};
        for (self.locals.items, 0..) |*b, i| {
            if (b.id == values[i]) continue;
            lhs.push(self.f.a, values[i]).!;
            rhs.push(self.f.a, b.id).!;
            b.id = self.f.put(join, b.local.ty, span, .param);
        }
        self.f.finish(left, span, .{ .jump = .{ .target = join, .args = lhs.to_owned_slice(self.f.a).! } });
        self.f.finish(self.bb, span, .{ .jump = .{ .target = join, .args = rhs.to_owned_slice(self.f.a).! } });
        self.bb = join;
    }

    fn loop(self: *Builder, w: *hir.While, span: Span) !void {
        if (w.once or w.cond == null or w.unroll != 0 or w.vectorize != -1 or w.vector_width != 0 or w.independent or w.float_mode != 0) return error.loop;
        const head = self.f.block();
        var entry: List(Id) = .{};
        for (self.locals.items) |*b| {
            if (!b.local.is_mut) continue;
            entry.push(self.f.a, b.id).!;
            b.id = self.f.put(head, b.local.ty, span, .param);
        }
        self.f.finish(self.bb, span, .{ .jump = .{ .target = head, .args = entry.to_owned_slice(self.f.a).! } });
        self.bb = head;
        const values = self.snapshot();
        const cond = try self.expr(w.cond.?);
        const body = self.f.block();
        const exit = self.f.block();
        self.f.finish(head, w.cond.?.span, .{ .branch = .{ .cond, .yes = .{ .target = body }, .no = .{ .target = exit } } });
        self.bb = body;
        try self.stmt(w.body orelse return error.loop, false);
        if (self.open()) {
            if (w.cont) |s| try self.stmt(s, false);
        }
        if (self.open()) {
            var back: List(Id) = .{};
            for (self.locals.items) |b| if (b.local.is_mut) back.push(self.f.a, b.id).!;
            self.f.finish(self.bb, span, .{ .jump = .{ .target = head, .args = back.to_owned_slice(self.f.a).! } });
        }
        self.restore(values);
        self.bb = exit;
    }

    fn block(self: *Builder, blk: *hir.Block, outer: bool) !void {
        if (blk.inlined != null or blk.back_to_caller) return error.inline_block;
        for (blk.stmts.items) |s| {
            if (!self.open()) break;
            try self.stmt(s, outer);
        }
    }

    fn stmt(self: *Builder, s: *hir.Stmt, outer: bool) !void {
        switch (s.data) {
            .return_ => |r| {
                const id = try self.expr(r.value orelse return error.empty_return);
                self.f.finish(self.bb, s.span, .{ .ret = id });
            },
            .block => |blk| try self.block(blk, false),
            .if_ => |x| try self.branch(x, s.span),
            .while_ => |w| try self.loop(w, s.span),
            .var_ => |v| {
                if (!outer or !ir.scalar(v.local.ty) or v.local.align != 0) return error.local;
                const id = try self.expr(v.init orelse return error.undefined_local);
                var b = Binding{ .local = v.local, .id };
                self.bind(&b, id, true, s.span);
                self.locals.push(self.f.a, b).!;
            },
            .assign => |x| {
                if (x.lhs.data != .local) return error.place;
                const b = try self.find(x.lhs.data.local);
                self.bind(b, try self.expr(x.rhs), false, s.span);
            },
            .compound_assign => |x| {
                if (x.lhs.data != .local) return error.place;
                const b = try self.find(x.lhs.data.local);
                const sum = ir.Sum{ .op = try addition(x.op), .lhs = b.id, .rhs = try self.expr(x.rhs) };
                self.bind(b, self.f.put(self.bb, b.local.ty, s.span, .{ .add = sum }), false, s.span);
            },
            else => return error.statement,
        }
    }
};

pub fn lower(a: mem.Allocator, src: *hir.Function) !ir.Function {
    const sig = src.ty.?.data.function;
    if (!ir.result(sig.ret) or src.is_export or src.naked or src.variadic or src.captured.len != 0 or src.yields != null or src.promise != null) return error.signature;
    var f = ir.Function{ .a, .name = src.symbol, .args = sig.params, .ret = sig.ret };
    var builder = Builder{ .f = &f, .bb = f.block() };
    for (src.params) |p| {
        if (!ir.scalar(p.ty)) return error.parameter;
        const id = f.put(0, p.ty, p.span, .param);
        builder.locals.push(a, .{ .local = p, .id }).!;
    }
    try builder.block(src.body.?, true);
    if (builder.open()) return error.fallthrough;
    return f;
}

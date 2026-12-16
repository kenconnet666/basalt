// 先在独立 arena 里完整转换一个函数，成功后才允许后端写指令。
// 暂不支持的语言结构放弃整个函数；不在同一函数里拼接两套局部变量语义。
import std.core.mem;
import std.core.collections.{List};
import ..sema.hir;
import ..sema.types.{Type};
import ..sema.checker.{Span};
import .ir;
import .ir.{Id};

const Binding = struct { local: *hir.Local, id: Id };
const Builder = struct {
    f: *ir.Function,
    bb: Id,
    void_t: *Type,
    locals: List(Binding) = .{},
    calls: usize = 0,

    fn find(self: *Builder, l: *hir.Local) !*Binding {
        for (self.locals.items) |*b| if (b.local == l) return b;
        return error.local;
    }

    fn arguments(self: *Builder, args: []*hir.Expr) ![]Id {
        const ids = mem.alloc(self.f.a, Id, args.len).!;
        for (args, 0..) |x, i| ids[i] = try self.expr(x);
        self.calls += 1;
        return ids;
    }

    fn edge(self: *Builder, target: Id, value: Id) ir.Edge {
        return .{ .target, .args = mem.dupe(self.f.a, Id, &.{value}).! };
    }

    // 省去的一侧直接把条件值传给合流块，只有实际走到另一侧时才求值。
    fn choose(self: *Builder, x: *hir.Expr, test: *hir.Expr, yes: ?*hir.Expr, no: ?*hir.Expr) !Id {
        if (!ir.passable(x.ty)) return error.condition_type;
        const cond = try self.expr(test);
        const join = self.f.block();
        const left: ir.Edge = if (yes != null) .{ .target = self.f.block() } else self.edge(join, cond);
        const right: ir.Edge = if (no != null) .{ .target = self.f.block() } else self.edge(join, cond);
        self.f.finish(self.bb, test.span, .{ .branch = .{ .cond, .yes = left, .no = right } });
        const left_live = try self.arm(yes, left, join);
        const right_live = try self.arm(no, right, join);
        if (!left_live and !right_live) return error.terminating_expression;
        self.bb = join;
        return self.f.put(join, x.ty, x.span, .param);
    }

    // orelse return 和 catch return 在退出一侧没有合流实参。
    fn arm(self: *Builder, side: ?*hir.Expr, entry: ir.Edge, join: Id) !bool {
        const x = side orelse return true;
        self.bb = entry.target;
        const value = if (x.data == .stmt_expr) (try self.sequence(x.data.stmt_expr)) orelse return false else try self.expr(x);
        self.f.finish(self.bb, x.span, .{ .jump = self.edge(join, value) });
        return true;
    }

    fn address(self: *Builder, x: *hir.Expr) !Id {
        if (!ir.passable(x.ty)) return error.place;
        var p = x;
        var depth: usize = 0;
        while (p.data == .field) {
            if (p.data.field.base.ty.data != .struct_ or p.data.field.base.ty.data.struct_.backing != null) return error.field;
            p = p.data.field.base;
            depth += 1;
        }
        const fields = mem.alloc(self.f.a, u32, depth).!;
        var part = x;
        while (depth != 0) {
            depth -= 1;
            fields[depth] = part.data.field.index;
            part = part.data.field.base;
        }
        const loc: ir.Address = switch (p.data) {
            .global => |g| blk: {
                if (g.shared or g.ty == null or g.ty.?.is_untyped()) return error.global;
                break :blk .{ .base = .{ .global = g }, .fields };
            },
            .deref => |base| .{ .base = .{ .value = try self.expr(base) }, .fields },
            .index => |ix| blk: {
                if (ir.element(ix.base.ty) == null or !ir.is_usize(ix.index.ty)) return error.index;
                const base = try self.expr(ix.base);
                break :blk .{ .base = .{ .value = base }, .index = try self.expr(ix.index), .checked = ix.checked, .fields };
            },
            else => return error.place,
        };
        return self.f.put(self.bb, x.ty, p.span, .{ .address = loc });
    }

    fn write(self: *Builder, address_id: Id, value: Id, span: Span) void {
        _ = self.f.put(self.bb, self.void_t, span, .{ .store = .{ .address = address_id, .value } });
    }

    // try 和显式解包的检查在 HIR 已经展开为隐藏临时量和条件返回。
    // 只允许读外层的 SSA 绑定，拒绝可能在某个表达式分支改写外层变量的块。
    fn sequence(self: *Builder, se: hir.StmtExpr) !?Id {
        const count = self.locals.items.len;
        const saved = self.snapshot();
        defer {
            self.locals.items = self.locals.items[0..count];
            self.restore(saved);
        }
        try self.block(se.body, false);
        if (!self.open()) return null;
        for (saved, 0..) |id, i| if (self.locals.items[i].id != id) return error.expression_assignment;
        return try self.expr(se.value orelse return error.empty_expression);
    }

    fn expr(self: *Builder, x: *hir.Expr) !Id {
        if (!ir.result(x.ty)) return error.type;
        const op: ir.Op = switch (x.data) {
            .local => |l| return (try self.find(l)).id,
            .stmt_expr => |se| return (try self.sequence(se)) orelse return error.terminating_expression,
            .global => |g| blk: {
                // 常量在使用处落地，不能把导入模块的初始化行当成当前指令的位置。
                if (g.literal(x.ty)) |init| {
                    const literal: ir.Op = switch (init.data) {
                        .int => |n| .{ .int = n },
                        .bool_ => |b| .{ .bool_ = b },
                        else => return error.global,
                    };
                    break :blk literal;
                }
                break :blk .{ .load = try self.address(x) };
            },
            .addr_of => |src| .{ .ref = try self.address(src) },
            .str => |s| .{ .bytes = s },
            .deref, .index, .field => .{ .load = try self.address(x) },
            .len => |src| if (src.ty.data == .slice) .{ .len = try self.expr(src) } else return error.length,
            .slice => |s| blk: {
                if (ir.element(s.base.ty) == null) return error.slice;
                const base = try self.expr(s.base);
                const lo = try self.expr(s.lo);
                break :blk .{ .slice = .{ .base, .lo, .hi = if (s.hi) |h| try self.expr(h) else null } };
            },
            .cast => |c| switch (c.kind) {
                .int_resize => if (ir.integer(x.ty) and ir.integer(c.value.ty)) .{ .resize = .{ .value = try self.expr(c.value), .checked = c.checked } } else return error.cast,
                .slice_ptr => .{ .ptr = try self.expr(c.value) },
                .slice_to_const => if (ir.element(x.ty) != null and ir.element(c.value.ty) != null) .{ .freeze = try self.expr(c.value) } else return error.cast,
                .error_set => if (x.ty.data == .error_set and c.value.ty.data == .error_set) .{ .widen_error = try self.expr(c.value) } else return error.cast,
                else => return error.cast,
            },
            .opt_none => .none,
            .opt_wrap => |src| .{ .some = try self.expr(src) },
            .opt_has => |src| .{ .has = try self.expr(src) },
            .opt_value => |o| .{ .unwrap = .{ .value = try self.expr(o.opt), .checked = o.checked } },
            .undef => if (x.ty.data == .void_) .unit else return error.undefined_value,
            .error_name => |src| .{ .error_text = try self.expr(src) },
            .error_const => |name| .{ .error_name = name },
            .err_wrap_ok => |src| .{ .success = if (src) |item| try self.expr(item) else null },
            .err_wrap_err => |src| .{ .failure = try self.expr(src) },
            .err_is_err => |src| .{ .is_error = try self.expr(src) },
            .err_code => |src| .{ .error_code = try self.expr(src) },
            .err_value => |src| .{ .payload = try self.expr(src) },
            .int => |n| .{ .int = n },
            .size_of => |s| .{ .layout = s },
            .bool_ => |b| .{ .bool_ = b },
            .logical => |l| return self.choose(x, l.lhs, if (l.is_and) l.rhs else null, if (l.is_and) null else l.rhs),
            .if_expr => |c| return self.choose(x, c.cond, c.then, c.otherwise),
            .unary => |u| blk: {
                if (x.ty.data != .bool_ and !ir.integer(x.ty)) return error.unary;
                break :blk .{ .unary = .{ .op = u.op, .operand = try self.expr(u.operand) } };
            },
            .fn_ref => |f| blk: {
                if (f.variadic or ir.callback(x.ty) == null or ir.callback(x.ty).? != f.ty.?) return error.callback;
                break :blk .{ .fn_ref = f };
            },
            .call => |c| blk: {
                const sig = c.callee.ty.?;
                if (c.tail or c.callee.variadic or !ir.callable(sig)) return error.call;
                break :blk .{ .call = .{ .target = .{ .direct = c.callee }, .sig, .args = try self.arguments(c.args) } };
            },
            .call_value => |c| blk: {
                if (c.tail or c.closure or !ir.callable(c.lowered)) return error.callback;
                const sig = ir.callback(c.callee.ty) orelse return error.callback;
                if (c.lowered != sig) return error.callback;
                const id = try self.expr(c.callee);
                break :blk .{ .call = .{ .target = .{ .indirect = id }, .sig, .args = try self.arguments(c.args) } };
            },
            .binary => |b| blk: {
                if (!ir.integer(x.ty) and x.ty.data != .bool_) return error.operation;
                const lhs = try self.expr(b.lhs);
                break :blk .{ .binary = .{ .op = b.op, .lhs, .rhs = try self.expr(b.rhs) } };
            },
            .compare => |c| blk: {
                if (!ir.comparable(c.lhs.ty, c.op) or c.lhs.ty != c.rhs.ty) return error.comparison;
                break :blk .{ .cmp = .{ .op = c.op, .lhs = try self.expr(c.lhs), .rhs = try self.expr(c.rhs) } };
            },
            .intrinsic => |i| blk: {
                if (i.op == .expect and i.args.len == 2 and i.args[1].data == .bool_) {
                    break :blk .{ .expect = .{ .cond = try self.expr(i.args[0]), .likely = i.args[1].data.bool_ } };
                }
                const op = hir.checked_op(i.op) orelse return error.intrinsic;
                const lhs = try self.expr(i.args[0]);
                break :blk .{ .binary = .{ .op, .lhs, .rhs = try self.expr(i.args[1]), .checked = true } };
            },
            else => return error.expression,
        };
        return self.f.put(self.bb, x.ty, x.span, op);
    }

    fn bind(self: *Builder, b: *Binding, id: Id, initial: bool, calls: bool, span: Span) void {
        b.id = self.f.put(self.bb, b.local.ty, span, .{ .bind = .{ .local = b.local, .value = id, .initial, .calls } });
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

    fn scoped(self: *Builder, s: *hir.Stmt) !void {
        const count = self.locals.items.len;
        defer self.locals.items = self.locals.items[0..count];
        try self.stmt(s, false);
    }

    fn branch(self: *Builder, x: hir.If, span: Span) !void {
        const cond = try self.expr(x.cond);
        const before = self.snapshot();
        const yes = self.f.block();
        const no = self.f.block();
        self.f.finish(self.bb, x.cond.span, .{ .branch = .{ .cond, .yes = .{ .target = yes }, .no = .{ .target = no } } });
        self.bb = yes;
        try self.scoped(x.then);
        const left = self.bb;
        const values = self.snapshot();
        self.restore(before);
        self.bb = no;
        if (x.otherwise) |o| try self.scoped(o);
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
        self.f.finish(self.bb, w.cond.?.span, .{ .branch = .{ .cond, .yes = .{ .target = body }, .no = .{ .target = exit } } });
        self.bb = body;
        try self.scoped(w.body orelse return error.loop);
        if (self.open()) {
            if (w.cont) |s| try self.scoped(s);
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
            .expr => |x| {
                if (x.data == .intrinsic and x.data.intrinsic.op == .panic_error) {
                    const message = try self.expr(x.data.intrinsic.args[0]);
                    self.f.finish(self.bb, x.span, .{ .panic_error = message });
                } else _ = try self.expr(x);
            },
            .err_trace => |begin| _ = self.f.put(self.bb, self.void_t, s.span, .{ .trace = begin }),
            .return_ => |r| {
                if (r.value) |x| {
                    const id = try self.expr(x);
                    self.f.finish(self.bb, s.span, if (x.ty.data == .void_) .ret_void else .{ .ret = id });
                } else self.f.finish(self.bb, s.span, .ret_void);
            },
            .block => |blk| {
                const count = self.locals.items.len;
                defer self.locals.items = self.locals.items[0..count];
                try self.block(blk, false);
            },
            .if_ => |x| try self.branch(x, s.span),
            .while_ => |w| try self.loop(w, s.span),
            .var_ => |v| {
                if ((!outer and !v.local.hidden) or !ir.passable(v.local.ty) or v.local.align != 0) return error.local;
                const before = self.calls;
                const id = try self.expr(v.init orelse return error.undefined_local);
                var b = Binding{ .local = v.local, .id };
                self.bind(&b, id, true, self.calls != before, s.span);
                self.locals.push(self.f.a, b).!;
            },
            .assign => |x| {
                if (x.lhs.data != .local) {
                    const dst = try self.address(x.lhs);
                    self.write(dst, try self.expr(x.rhs), s.span);
                    return;
                }
                const rhs = try self.expr(x.rhs);
                self.bind(try self.find(x.lhs.data.local), rhs, false, false, s.span);
            },
            .compound_assign => |x| {
                if (!ir.integer(x.lhs.ty) and x.lhs.ty.data != .bool_) return error.operation;
                const local = x.lhs.data == .local;
                const dst = if (local) (try self.find(x.lhs.data.local)).id else try self.address(x.lhs);
                const lhs = if (local) dst else self.f.put(self.bb, x.lhs.ty, x.lhs.span, .{ .load = dst });
                const operation = ir.Binary{ .op = x.op, .lhs, .rhs = try self.expr(x.rhs) };
                const value = self.f.put(self.bb, x.lhs.ty, s.span, .{ .binary = operation });
                if (local) self.bind(try self.find(x.lhs.data.local), value, false, false, s.span) else self.write(dst, value, s.span);
            },
            else => return error.statement,
        }
    }
};

pub fn lower(a: mem.Allocator, src: *hir.Function, void_t: *Type) !ir.Function {
    const sig = src.ty.?.data.function;
    if (!ir.result(sig.ret) or src.naked or src.variadic or src.captured.len != 0 or src.yields != null or src.promise != null) return error.signature;
    var f = ir.Function{ .a, .name = src.symbol, .args = sig.params, .ret = sig.ret };
    var builder = Builder{ .f = &f, .bb = f.block(), .void_t };
    for (src.params) |p| {
        if (!ir.passable(p.ty)) return error.parameter;
        const id = f.put(0, p.ty, p.span, .param);
        builder.locals.push(a, .{ .local = p, .id }).!;
    }
    try builder.block(src.body.?, true);
    if (builder.open()) {
        if (sig.ret.data != .void_) return error.fallthrough;
        f.finish(builder.bb, src.body.?.span, .ret_void);
    }
    return f;
}

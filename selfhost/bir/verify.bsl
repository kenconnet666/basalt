// 独立于构造顺序检查 BIR。先建立定义位置和控制流，再按逆后序迭代直接支配块。
// 边实参在前驱末尾使用，不能在目标块里查支配性（循环回边尤其如此）。
import std.core.mem;
import std.core.collections.{List};
import ..sema.types.{Type};
import .ir;
import .ir.{Id, Function};

const Site = struct { block: Id, index: usize };
const Node = struct {
    pred: List(Id) = .{},
    seen: bool = false,
    rank: usize = 0,
    parent: ?Id = null,
};

const Check = struct {
    f: *const Function,
    sites: []?Site,
    nodes: []Node,

    fn define(self: *Check, id: Id, bb: Id, pos: usize) !void {
        if (id >= self.sites.len or self.sites[id] != null) return error.definition;
        const v = &self.f.values.items[id];
        if ((v.op == .param) != (pos == 0)) return error.parameter;
        if (pos == 0 and !ir.scalar(v.ty)) return error.parameter;
        if (!ir.result(v.ty)) return error.type;
        self.sites[id] = .{ .block = bb, .index = pos };
    }

    fn edge(self: *Check, from: Id, e: ir.Edge) !void {
        if (e.target == 0 or e.target >= self.nodes.len) return error.target;
        if (e.args.len != self.f.blocks.items[e.target].params.items.len) return error.arity;
        self.nodes[e.target].pred.push(self.f.a, from).!;
    }

    fn graph(self: *Check) !void {
        for (self.f.blocks.items, 0..) |*b, bb| {
            for (b.params.items) |id| try self.define(id, bb, 0);
            for (b.body.items, 0..) |id, i| try self.define(id, bb, i + 1);
            switch (b.end) {
                .open => return error.unterminated,
                .ret => {},
                .jump => |e| try self.edge(bb, e),
                .branch => |c| {
                    if (c.yes.target == c.no.target) return error.duplicate_edge;
                    try self.edge(bb, c.yes);
                    try self.edge(bb, c.no);
                },
            }
        }
        for (self.sites) |s| if (s == null) return error.definition;
        const entry = self.f.blocks.items[0].params.items;
        if (entry.len != self.f.args.len) return error.arity;
        for (entry, 0..) |id, i| {
            if (self.f.values.items[id].ty != self.f.args[i]) return error.signature;
        }
    }

    fn intersect(self: *Check, lhs: Id, rhs: Id) Id {
        var x = lhs;
        var y = rhs;
        while (x != y) {
            if (self.nodes[x].rank > self.nodes[y].rank) x = self.nodes[x].parent.? else y = self.nodes[y].parent.?;
        }
        return x;
    }

    fn order(self: *Check) ![]Id {
        const a = self.f.a;
        const Visit = struct { id: Id, leave: bool = false };
        var stack: List(Visit) = .{};
        defer stack.deinit(a);
        stack.push(a, .{ .id = 0 }).!;
        const rpo = mem.alloc(a, Id, self.nodes.len).!;
        var n = rpo.len;
        while (stack.pop()) |v| {
            const node = &self.nodes[v.id];
            if (v.leave) {
                n -= 1;
                rpo[n] = v.id;
                node.rank = n;
                continue;
            }
            if (node.seen) continue;
            node.seen = true;
            stack.push(a, .{ .id = v.id, .leave = true }).!;
            switch (self.f.blocks.items[v.id].end) {
                .jump => |e| stack.push(a, .{ .id = e.target }).!,
                .branch => |c| {
                    stack.push(a, .{ .id = c.no.target }).!;
                    stack.push(a, .{ .id = c.yes.target }).!;
                },
                else => {},
            }
        }
        if (n != 0) return error.unreachable_block;
        self.nodes[0].parent = 0;
        var changed = true;
        while (changed) {
            changed = false;
            for (rpo[1..]) |bb| {
                const node = &self.nodes[bb];
                var parent: ?Id = null;
                for (node.pred.items) |p| {
                    if (self.nodes[p].parent == null) continue;
                    parent = if (parent) |old| self.intersect(old, p) else p;
                }
                if (node.parent == null or parent.? != node.parent.?) {
                    node.parent = parent;
                    changed = true;
                }
            }
        }
        return rpo;
    }

    fn use(self: *Check, id: Id, at: Site) !*Type {
        if (id >= self.sites.len) return error.operand;
        const def = self.sites[id].?;
        if (def.block == at.block) {
            if (def.index >= at.index) return error.before_definition;
        } else {
            var bb = at.block;
            while (self.nodes[bb].rank > self.nodes[def.block].rank) bb = self.nodes[bb].parent.?;
            if (bb != def.block) return error.dominance;
        }
        return self.f.values.items[id].ty;
    }

    fn arguments(self: *Check, e: ir.Edge, at: Site) !void {
        const params = self.f.blocks.items[e.target].params.items;
        for (e.args, 0..) |id, i| {
            if (try self.use(id, at) != self.f.values.items[params[i]].ty) return error.argument_type;
        }
    }

    fn instruction(self: *Check, id: Id) !void {
        const at = self.sites[id].?;
        const v = &self.f.values.items[id];
        switch (v.op) {
            .param => return error.parameter,
            .int => |x| {
                if (!ir.integer(v.ty)) return error.type;
                const t = v.ty.data.int;
                const top = (1 as i512) << ((t.bits - (if (t.is_signed) 1 else 0)) as u9);
                if (x >= top or x < (if (t.is_signed) -top else 0)) return error.range;
            },
            .bool_ => if (v.ty.data != .bool_) return error.type,
            .layout => if (!ir.integer(v.ty) or !v.ty.data.int.is_size or v.ty.data.int.is_signed) return error.type,
            .invert => |id0| {
                if (v.ty.data != .bool_ or try self.use(id0, at) != v.ty) return error.type;
            },
            .fn_ref => |f| {
                const sig = ir.callback(v.ty) orelse return error.callback;
                if (f.variadic or f.ty == null or f.ty.? != sig) return error.callback;
            },
            .call => |c| {
                if (!ir.callable(c.sig)) return error.signature;
                switch (c.target) {
                    .direct => |f| if (f.ty == null or f.ty.? != c.sig or f.variadic) return error.signature,
                    .indirect => |ptr| {
                        const sig = ir.callback(try self.use(ptr, at)) orelse return error.callback;
                        if (sig != c.sig) return error.signature;
                    },
                }
                const ft = c.sig.data.function;
                if (v.ty != ft.ret) return error.return_type;
                if (c.args.len != ft.params.len) return error.arity;
                for (c.args, 0..) |arg, i| {
                    if (try self.use(arg, at) != ft.params[i]) return error.argument_type;
                }
            },
            .bind => |b| {
                if (try self.use(b.value, at) != v.ty or b.local.ty != v.ty) return error.type;
            },
            .add => |s| {
                const ty = try self.use(s.lhs, at);
                if (!ir.integer(ty) or try self.use(s.rhs, at) != ty) return error.type;
                if (s.op == .checked) {
                    if (v.ty.data != .optional or v.ty.data.optional != ty) return error.type;
                } else if (v.ty != ty) return error.type;
            },
            .cmp => |c| {
                const ty = try self.use(c.lhs, at);
                if (!ir.integer(ty) or try self.use(c.rhs, at) != ty or v.ty.data != .bool_) return error.type;
            },
        }
    }

    fn body(self: *Check, bb: Id) !void {
        const b = &self.f.blocks.items[bb];
        for (b.body.items) |id| try self.instruction(id);
        const at = Site{ .block = bb, .index = b.body.items.len + 1 };
        switch (b.end) {
            .open => return error.unterminated,
            .ret => |id| if (try self.use(id, at) != self.f.ret) return error.return_type,
            .jump => |e| try self.arguments(e, at),
            .branch => |c| {
                if ((try self.use(c.cond, at)).data != .bool_) return error.condition;
                try self.arguments(c.yes, at);
                try self.arguments(c.no, at);
            },
        }
    }
};

pub fn verify(f: *const Function) ![]Id {
    if (f.blocks.items.len == 0) return error.entry;
    var check = Check{ .f, .sites = mem.alloc(f.a, ?Site, f.values.items.len).!, .nodes = mem.alloc(f.a, Node, f.blocks.items.len).! };
    for (check.sites) |*s| s.* = null;
    for (check.nodes) |*n| n.* = .{};
    try check.graph();
    const rpo = try check.order();
    for (rpo) |bb| try check.body(bb);
    return rpo;
}

import std.core.testing;
import ..sema.types.{TypeTable};

test "BIR：循环回边在前驱末尾取值，拒绝漏传、跨分支使用、同块自引用和错误出口" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var tt = TypeTable.init(a);
    defer tt.deinit();
    const t = tt.int_t(32, true, false);
    var f = Function{ .a = arena.allocator(), .name = "loop", .args = &.{t}, .ret = t };
    const entry = f.block();
    const head = f.block();
    const body = f.block();
    const exit = f.block();
    const n = f.put(entry, t, .{}, .param);
    const zero = f.put(entry, t, .{}, .{ .int = 0 });
    const i = f.put(head, t, .{}, .param);
    const cond = f.put(head, tt.bool_t, .{}, .{ .cmp = .{ .op = .lt, .lhs = i, .rhs = n } });
    const one = f.put(body, t, .{}, .{ .int = 1 });
    const next = f.put(body, t, .{}, .{ .add = .{ .op = .plain, .lhs = i, .rhs = one } });
    f.finish(entry, .{}, .{ .jump = .{ .target = head, .args = &.{zero} } });
    f.finish(head, .{}, .{ .branch = .{ .cond, .yes = .{ .target = body }, .no = .{ .target = exit } } });
    f.finish(body, .{}, .{ .jump = .{ .target = head, .args = &.{next} } });
    f.finish(exit, .{}, .{ .ret = i });
    const order = try verify(&f);
    try #expect(order.len == 4 and order[0] == entry and order[1] == head);

    f.finish(exit, .{}, .{ .ret = next });
    try #expect_error(error.dominance, verify(&f));
    f.finish(exit, .{}, .{ .ret = cond });
    try #expect_error(error.return_type, verify(&f));
    f.finish(exit, .{}, .open);
    try #expect_error(error.unterminated, verify(&f));
    f.finish(exit, .{}, .{ .ret = i });
    f.values.items[next].op.add.rhs = next;
    try #expect_error(error.before_definition, verify(&f));
    f.values.items[next].op.add.rhs = one;
    f.values.items[one].ty = tt.int_t(32, false, false);
    try #expect_error(error.type, verify(&f));
    f.values.items[one].ty = t;
    f.blocks.items[head].end.branch.cond = i;
    try #expect_error(error.condition, verify(&f));
    f.blocks.items[head].end.branch.cond = cond;
    f.finish(body, .{}, .{ .jump = .{ .target = head } });
    try #expect_error(error.arity, verify(&f));
    f.finish(body, .{}, .{ .jump = .{ .target = head, .args = &.{cond} } });
    try #expect_error(error.argument_type, verify(&f));
    f.finish(body, .{}, .{ .jump = .{ .target = entry } });
    try #expect_error(error.target, verify(&f));
    f.finish(body, .{}, .{ .jump = .{ .target = head, .args = &.{next} } });
    const dead = f.block();
    f.finish(dead, .{}, .{ .ret = zero });
    try #expect_error(error.unreachable_block, verify(&f));
}

test "BIR：检查加法必须保留可选结果及符号，拒绝越界常量、错误编号和重复定义" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var tt = TypeTable.init(a);
    defer tt.deinit();
    const t = tt.int_t(8, true, false);
    var f = Function{ .a = arena.allocator(), .name = "sum", .args = &.{t}, .ret = tt.optional(t) };
    const entry = f.block();
    const arg = f.put(entry, t, .{}, .param);
    const lit = f.put(entry, t, .{}, .{ .int = -128 });
    const sum = f.put(entry, f.ret, .{}, .{ .add = .{ .op = .checked, .lhs = arg, .rhs = lit } });
    f.finish(entry, .{}, .{ .ret = sum });
    _ = try verify(&f);
    f.values.items[sum].ty = t;
    try #expect_error(error.type, verify(&f));
    f.values.items[sum].ty = f.ret;
    f.values.items[sum].op.add.op = .wrap;
    try #expect_error(error.type, verify(&f));
    f.values.items[sum].op.add.op = .checked;
    f.values.items[lit].op.int = 128;
    try #expect_error(error.range, verify(&f));
    f.values.items[lit].op.int = 127;
    f.values.items[sum].op.add.lhs = 100;
    try #expect_error(error.operand, verify(&f));
    f.values.items[sum].op.add.lhs = arg;
    f.values.items[arg].ty = tt.int_t(8, false, false);
    try #expect_error(error.signature, verify(&f));
    f.blocks.items[entry].body.push(f.a, sum).!;
    try #expect_error(error.definition, verify(&f));
}

test "BIR：回调的函数指针和实参都要受定义支配，签名、个数、符号和返回值必须相符" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var tt = TypeTable.init(a);
    defer tt.deinit();
    const t = tt.int_t(8, true, false);
    const u = tt.int_t(8, false, false);
    const sig = tt.function(&.{t}, t);
    const ptr = tt.pointer(sig, false, false, false);
    var f = Function{ .a = arena.allocator(), .name = "apply", .args = &.{ ptr, t, u }, .ret = t };
    const entry = f.block();
    const cb = f.put(entry, ptr, .{}, .param);
    const arg = f.put(entry, t, .{}, .param);
    const other = f.put(entry, u, .{}, .param);
    const id = f.put(entry, t, .{}, .{ .call = .{ .target = .{ .indirect = cb }, .sig, .args = &.{arg} } });
    f.finish(entry, .{}, .{ .ret = id });
    _ = try verify(&f);
    const call = &f.values.items[id].op.call;
    call.args = &.{};
    try #expect_error(error.arity, verify(&f));
    call.args = &.{other};
    try #expect_error(error.argument_type, verify(&f));
    call.args = &.{id};
    try #expect_error(error.before_definition, verify(&f));
    call.args = &.{arg};
    call.target.indirect = id;
    try #expect_error(error.before_definition, verify(&f));
    call.target.indirect = arg;
    try #expect_error(error.callback, verify(&f));
    call.target.indirect = cb;
    call.sig = tt.function(&.{u}, t);
    try #expect_error(error.signature, verify(&f));
    call.sig = sig;
    f.values.items[id].ty = u;
    try #expect_error(error.return_type, verify(&f));
}

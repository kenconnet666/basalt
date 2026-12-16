// 独立于构造顺序检查 BIR。先建立定义位置和控制流，再按逆后序迭代直接支配块。
// 边实参在前驱末尾使用，不能在目标块里查支配性（循环回边尤其如此）。
import std.core.mem;
import std.core.collections.{List, Set};
import ..sema.hir;
import ..sema.types.{Type, is_string, fits, int_repr};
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

    fn define(self: *Check, id: Id, bb: Id, pos: usize) anyerror!void {
        if (id >= self.sites.len or self.sites[id] != null) return error.definition;
        const v = &self.f.values.items[id];
        if (v.scope > self.f.scopes.items.len) return error.scope;
        if ((v.op == .param) != (pos == 0)) return error.parameter;
        if (pos == 0 and !ir.passable(v.ty)) return error.parameter;
        if (!ir.result(v.ty)) return error.type;
        self.sites[id] = .{ .block = bb, .index = pos };
    }

    fn edge(self: *Check, from: Id, e: ir.Edge) anyerror!void {
        if (e.target == 0 or e.target >= self.nodes.len) return error.target;
        if (e.args.len != self.f.blocks.items[e.target].params.items.len) return error.arity;
        self.nodes[e.target].pred.push(self.f.a, from).!;
    }

    fn graph(self: *Check) anyerror!void {
        for (self.f.blocks.items, 0..) |*b, bb| {
            if (b.scope > self.f.scopes.items.len) return error.scope;
            for (b.params.items) |id| try self.define(id, bb, 0);
            for (b.body.items, 0..) |id, i| try self.define(id, bb, i + 1);
            switch (b.end) {
                .open => return error.unterminated,
                .ret, .ret_void, .panic_error, .missing_case, .unreachable_ => {},
                .switch_ => |sw| {
                    for (sw.cases) |cs| try self.edge(bb, .{ .target = cs.target });
                    try self.edge(bb, .{ .target = sw.otherwise });
                },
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

    fn order(self: *Check) anyerror![]Id {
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
                .switch_ => |sw| {
                    stack.push(a, .{ .id = sw.otherwise }).!;
                    for (sw.cases) |cs| stack.push(a, .{ .id = cs.target }).!;
                },
                .branch => |c| {
                    // 逆后序优先把分支体排在出口之前。空跳转（如 continue）让有源码的另一侧紧跟条件。
                    const yes = &self.f.blocks.items[c.yes.target];
                    const jump_only = yes.body.items.len == 0 and yes.end == .jump;
                    stack.push(a, .{ .id = if (jump_only) c.no.target else c.yes.target }).!;
                    stack.push(a, .{ .id = if (jump_only) c.yes.target else c.no.target }).!;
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

    fn definition(self: *Check, id: Id, at: Site) anyerror!*const ir.Value {
        if (id >= self.sites.len) return error.operand;
        const def = self.sites[id].?;
        if (def.block == at.block) {
            if (def.index >= at.index) return error.before_definition;
        } else {
            var bb = at.block;
            while (self.nodes[bb].rank > self.nodes[def.block].rank) bb = self.nodes[bb].parent.?;
            if (bb != def.block) return error.dominance;
        }
        return &self.f.values.items[id];
    }

    fn use(self: *Check, id: Id, at: Site) anyerror!*Type {
        const value = try self.definition(id, at);
        if (value.op == .address or value.ty.data == .void_) return error.operand;
        return value.ty;
    }

    fn access(self: *Check, id: Id, at: Site, writing: bool) anyerror!*Type {
        const addr = try self.definition(id, at);
        if (addr.op != .address) return error.address;
        switch (addr.op.address.base) {
            .global => |g| if (writing and !g.is_mut) return error.read_only,
            .value => |base_id| {
                const base = try self.use(base_id, at);
                if (ir.element(base) == null) return error.address;
                if (writing and ir.read_only(base)) return error.read_only;
            },
        }
        return addr.ty;
    }

    fn address(self: *Check, a: ir.Address, at: Site, t: *Type) anyerror!void {
        var elem: *Type = undefined;
        switch (a.base) {
            .global => |g| {
                if (a.index != null or g.shared or g.ty == null or g.ty.?.is_untyped()) return error.address;
                elem = g.ty.?;
            },
            .value => |base_id| {
                const base = try self.use(base_id, at);
                elem = ir.element(base) orelse return error.address;
                if (a.index) |i| {
                    if (base.data == .pointer and !base.data.pointer.many) return error.address;
                    if (!ir.is_usize(try self.use(i, at))) return error.index;
                } else if (base.data != .pointer or base.data.pointer.many) return error.address;
            },
        }
        for (a.fields) |index| {
            if (elem.data != .struct_) return error.field;
            const st = elem.data.struct_;
            if (st.backing != null or index >= st.fields.items.len) return error.field;
            elem = st.fields.items[index].ty;
        }
        if (t != elem or !ir.passable(t)) return error.type;
    }

    fn view(_self: *Check, base: *Type, dest: *Type) anyerror!void {
        const elem = ir.element(base) orelse return error.type;
        const to = ir.element(dest) orelse return error.type;
        if (elem != to or (ir.read_only(base) and !ir.read_only(dest))) return error.type;
        if (ir.volatile_access(base) != ir.volatile_access(dest)) return error.type;
    }

    fn arguments(self: *Check, e: ir.Edge, at: Site) anyerror!void {
        const params = self.f.blocks.items[e.target].params.items;
        for (e.args, 0..) |id, i| {
            if (try self.use(id, at) != self.f.values.items[params[i]].ty) return error.argument_type;
        }
    }

    fn instruction(self: *Check, id: Id) anyerror!void {
        const at = self.sites[id].?;
        const v = &self.f.values.items[id];
        switch (v.op) {
            .param => return error.parameter,
            .int => |x| {
                const t = int_repr(v.ty) orelse return error.type;
                if (!fits(x, t)) return error.range;
            },
            .bool_ => if (v.ty.data != .bool_) return error.type,
            .layout => if (!ir.is_usize(v.ty)) return error.type,
            .bytes => if (!is_string(v.ty) or !v.ty.data.slice.is_const) return error.type,
            .address => |a| try self.address(a, at, v.ty),
            .ref => |id0| {
                if (v.ty.data != .pointer or v.ty.data.pointer.many) return error.type;
                const p = v.ty.data.pointer;
                if (try self.access(id0, at, !p.is_const) != p.elem) return error.type;
                const base = self.f.values.items[id0].op.address.base;
                if (base == .value and ir.volatile_access(self.f.values.items[base.value].ty) and !p.is_volatile) return error.type;
            },
            .load => |addr| if (try self.access(addr, at, false) != v.ty) return error.type,
            .store => |s| {
                if (v.ty.data != .void_ or try self.access(s.address, at, true) != try self.use(s.value, at)) return error.type;
            },
            .len => |src| if (!ir.is_usize(v.ty) or (try self.use(src, at)).data != .slice) return error.type,
            .ptr => |src| {
                const t = try self.use(src, at);
                if (t.data != .slice or v.ty.data != .pointer or !v.ty.data.pointer.many) return error.type;
                try self.view(t, v.ty);
            },
            .slice => |s| {
                const t = try self.use(s.base, at);
                if (v.ty.data != .slice or !ir.is_usize(try self.use(s.lo, at))) return error.type;
                try self.view(t, v.ty);
                if (t.data == .pointer and (!t.data.pointer.many or s.hi == null)) return error.index;
                if (s.hi) |h| if (!ir.is_usize(try self.use(h, at))) return error.index;
            },
            .freeze => |src| {
                const t = try self.use(src, at);
                try self.view(t, v.ty);
                if (t.data == .slice) {
                    if (v.ty.data != .slice) return error.type;
                } else if (v.ty.data != .pointer or t.data.pointer.many != v.ty.data.pointer.many) return error.type;
            },
            .resize => |c| {
                const from = try self.use(c.value, at);
                if (!ir.integer(v.ty) or (!ir.integer(from) and !ir.enumeration(from))) return error.type;
            },
            .enum_cast => |c| if (!ir.enumeration(v.ty) or !ir.integer(try self.use(c.value, at))) return error.type,
            .enum_view => |id0| {
                const from = try self.use(id0, at);
                if (!ir.enumeration(v.ty) or !ir.enumeration(from) or (from.error_base != v.ty and v.ty.error_base != from)) return error.type;
            },
            .enum_name => |id0| {
                if (!is_string(v.ty) or !v.ty.data.slice.is_const or !ir.enumeration(try self.use(id0, at))) return error.type;
            },
            .some => |src| if (v.ty.data != .optional or v.ty.data.optional != try self.use(src, at)) return error.type,
            .none => if (v.ty.data != .optional) return error.type,
            .has => |src| if (v.ty.data != .bool_ or (try self.use(src, at)).data != .optional) return error.type,
            .unwrap => |u| {
                const t = try self.use(u.value, at);
                if (t.data != .optional or t.data.optional != v.ty) return error.type;
            },
            .unit => if (v.ty.data != .void_) return error.type,
            .error_text => |id0| {
                if ((try self.use(id0, at)).data != .error_set or v.ty.data != .slice) return error.type;
                const elem = v.ty.data.slice.elem;
                if (!v.ty.data.slice.is_const or !ir.integer(elem) or elem.data.int.bits != 8 or elem.data.int.is_signed) return error.type;
            },
            .error_name => |name| if (v.ty.data != .error_set or name.len == 0) return error.type,
            .widen_error => |src| if (v.ty.data != .error_set or (try self.use(src, at)).data != .error_set) return error.type,
            .success => |value| {
                if (v.ty.data != .error_union) return error.type;
                const payload = v.ty.data.error_union.payload;
                if (value) |src| {
                    if (try self.use(src, at) != payload) return error.type;
                } else if (payload.data != .void_) return error.type;
            },
            .failure => |src| if (v.ty.data != .error_union or (try self.use(src, at)).data != .error_set) return error.type,
            .is_error => |src| if (v.ty.data != .bool_ or (try self.use(src, at)).data != .error_union) return error.type,
            .error_code => |src| {
                const t = try self.use(src, at);
                if (t.data != .error_union or t.data.error_union.set != v.ty) return error.type;
            },
            .payload => |src| {
                const t = try self.use(src, at);
                if (t.data != .error_union or t.data.error_union.payload != v.ty or v.ty.data == .void_) return error.type;
            },
            .record => |args| {
                if (v.ty.data != .struct_) return error.type;
                const fields = v.ty.data.struct_.fields.items;
                if (args.len != fields.len) return error.arity;
                for (args, 0..) |arg, i| if (try self.use(arg, at) != fields[i].ty) return error.field;
            },
            .field => |field| {
                const base = try self.use(field.base, at);
                if (base.data != .struct_) return error.type;
                const fields = base.data.struct_.fields.items;
                if (field.index >= fields.len or fields[field.index].ty != v.ty) return error.field;
            },
            .variant => |u| {
                if (v.ty.data != .union_ or u.index >= v.ty.data.union_.variants.items.len) return error.variant;
                const pt = v.ty.data.union_.variants.items[u.index].payload;
                if (u.value) |src| {
                    if (pt.data == .void_ or try self.use(src, at) != pt) return error.type;
                } else if (pt.data != .void_) return error.type;
            },
            .tag => |src| {
                const base = try self.use(src, at);
                if (base.data != .union_ or base.data.union_.tag != v.ty) return error.type;
            },
            .project => |p| {
                const base = try self.use(p.base, at);
                if (base.data != .union_ or p.index >= base.data.union_.variants.items.len) return error.variant;
                if (v.ty.data == .void_ or base.data.union_.variants.items[p.index].payload != v.ty) return error.type;
            },
            .trace => if (v.ty.data != .void_ or self.f.ret.data != .error_union) return error.type,
            .expect => |hint| if (v.ty.data != .bool_ or try self.use(hint.cond, at) != v.ty) return error.type,
            .unary => |u| {
                const ty = try self.use(u.operand, at);
                if (ty != v.ty) return error.type;
                if (u.op == .not) {
                    if (ty.data != .bool_) return error.type;
                } else if (ir.flags(ty)) {
                    if (u.op != .bnot) return error.type;
                } else if (!ir.integer(ty) or (u.op == .neg and !ty.data.int.is_signed)) return error.type;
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
            .binary => |s| {
                const lhs = try self.use(s.lhs, at);
                const rhs = try self.use(s.rhs, at);
                if (s.checked) {
                    if (s.op != .add and s.op != .sub and s.op != .mul) return error.type;
                    if (v.ty.data != .optional or v.ty.data.optional != lhs) return error.type;
                } else if (v.ty != lhs) return error.type;
                switch (s.op) {
                    .shl, .shr, .shl_sat, .pow => {
                        if (!ir.integer(lhs) or !ir.integer(rhs) or rhs.data.int.is_signed) return error.type;
                    },
                    .band, .bor, .bxor => {
                        if (lhs != rhs or (!ir.integer(lhs) and lhs.data != .bool_ and !ir.flags(lhs))) return error.type;
                    },
                    else => if (!ir.integer(lhs) or lhs != rhs) return error.type,
                }
            },
            .cmp => |c| {
                const ty = try self.use(c.lhs, at);
                if (!ir.comparable(ty, c.op) or try self.use(c.rhs, at) != ty or v.ty.data != .bool_) return error.type;
            },
        }
    }

    // 按闭区间排序后检查重叠和空洞，不枚举大区间里的每个整数。
    fn dispatch(self: *Check, sw: ir.Switch, at: Site) anyerror!void {
        const t = try self.use(sw.subject, at);
        if (!ir.switch_key(t)) return error.switch_key;
        const exhaustive = self.f.blocks.items[sw.otherwise].end == .missing_case;
        const a = self.f.a;
        var ranges: List(hir.Range) = .{};
        defer ranges.deinit(a);
        var names: Set([]const u8) = .{};
        defer names.deinit(a);
        for (sw.cases) |cs| {
            if (self.f.blocks.items[cs.target].end == .missing_case) return error.target;
            if (cs.values.len == 0 and cs.ranges.len == 0 and cs.errors.len == 0) return error.empty_case;
            if (t.data == .error_set) {
                if (cs.values.len != 0 or cs.ranges.len != 0) return error.type;
                for (cs.errors) |name| {
                    if (name.len == 0 or !t.data.error_set.has(name)) return error.error_name;
                    if (names.put(a, name).!) return error.overlap;
                }
                continue;
            }
            if (cs.errors.len != 0 or (cs.ranges.len != 0 and t.data != .int)) return error.type;
            for (cs.values) |n| ranges.push(a, .{ .lo = n, .hi = n }).!;
            ranges.append_slice(a, cs.ranges).!;
        }
        if (t.data == .error_set) {
            if (exhaustive and (t.data.error_set.any or names.len() != t.data.error_set.names.len)) return error.incomplete;
            return;
        }
        ranges.items.sort_by(less_range);
        for (ranges.items, 0..) |range, i| {
            if (range.lo > range.hi) return error.range;
            if (i != 0 and ranges.items[i - 1].hi >= range.lo) return error.overlap;
            if (t.data == .bool_) {
                if (range.lo < 0 or range.hi > 1) return error.range;
            } else {
                const tag = int_repr(t).?;
                if (!fits(range.lo, tag) or !fits(range.hi, tag)) return error.range;
            }
        }
        if (t.data == .enum_) {
            // 已按标签宽度检查常量。同值别名只需要覆盖一次，避免对每个成员重新扫描全部分支。
            var tags: Set(u64) = .{};
            defer tags.deinit(a);
            for (t.data.enum_.members.items) |m| _ = tags.put(a, #trunc(u64, m.value)).!;
            for (ranges.items) |range| if (!tags.contains(#trunc(u64, range.lo))) return error.range;
            if (exhaustive and ranges.items.len != tags.len()) return error.incomplete;
            return;
        }
        if (!exhaustive) return;
        if (t.data == .bool_) {
            if (ranges.items.len != 2) return error.incomplete;
            return;
        }
        const it = t.data.int;
        const top = (1 as i512) << ((it.bits - (if (it.is_signed) 1 else 0)) as u9);
        var next: i512 = if (it.is_signed) -top else 0;
        for (ranges.items) |range| {
            if (range.lo != next) return error.incomplete;
            next = range.hi + 1;
        }
        if (next != top) return error.incomplete;
    }

    fn body(self: *Check, bb: Id) anyerror!void {
        const b = &self.f.blocks.items[bb];
        for (b.body.items) |id| try self.instruction(id);
        const at = Site{ .block = bb, .index = b.body.items.len + 1 };
        switch (b.end) {
            .open => return error.unterminated,
            .switch_ => |sw| try self.dispatch(sw, at),
            .unreachable_ => {},
            .missing_case => {
                if (self.nodes[bb].pred.items.len == 0) return error.target;
                for (self.nodes[bb].pred.items) |pred| {
                    const end = self.f.blocks.items[pred].end;
                    if (end != .switch_ or end.switch_.otherwise != bb) return error.target;
                }
            },
            .panic_error => |id| {
                _ = try self.use(id, at);
                if (self.f.values.items[id].op != .error_text) return error.type;
            },
            .ret_void => if (self.f.ret.data != .void_) return error.return_type,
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

fn less_range(x: *const hir.Range, y: *const hir.Range) bool {
    return x.lo < y.lo;
}

pub fn verify(f: *const Function) anyerror![]Id {
    if (f.blocks.items.len == 0) return error.entry;
    for (f.scopes.items, 0..) |scope, i| if (scope.parent > i) return error.scope;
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

test "BIR：聚合构造、标签和投影必须符合声明，空分支没有载荷" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var tt = TypeTable.init(a);
    defer tt.deinit();
    const t = tt.u8_t();
    const pair = tt.tuple(&.{ t, t });
    const choice = tt.choice(&.{pair}, true);
    var f = Function{ .a = arena.allocator(), .name = "project", .args = &.{t}, .ret = t };
    const bb = f.block();
    const arg = f.put(bb, t, .{}, .param);
    const fields = [_]Id{ arg, arg };
    const rec = f.put(bb, pair, .{}, .{ .record = &fields });
    const value = f.put(bb, choice, .{}, .{ .variant = .{ .index = 0, .value = rec } });
    const tag = f.put(bb, choice.data.union_.tag.?, .{}, .{ .tag = value });
    const payload = f.put(bb, pair, .{}, .{ .project = .{ .base = value, .index = 0, .checked = true } });
    const result = f.put(bb, t, .{}, .{ .field = .{ .base = payload, .index = 1 } });
    f.finish(bb, .{}, .{ .ret = result });
    _ = try verify(&f);
    const vs = f.values.items;
    vs[result].op.field.index = 2;
    try #expect_error(error.field, verify(&f));
    vs[result].op.field.index = 1;
    vs[payload].op.project.index = 2;
    try #expect_error(error.variant, verify(&f));
    vs[payload].op.project.index = 1;
    try #expect_error(error.type, verify(&f));
    vs[payload].op.project.index = 0;
    vs[tag].op.tag = rec;
    try #expect_error(error.type, verify(&f));
    vs[tag].op.tag = value;
    vs[value].op.variant.index = 1;
    try #expect_error(error.type, verify(&f));
    vs[value].op.variant.value = null;
    _ = try verify(&f);
    vs[value].op.variant.index = 0;
    try #expect_error(error.type, verify(&f));
    vs[value].op.variant.value = rec;
    vs[rec].op.record = fields[0..1];
    try #expect_error(error.arity, verify(&f));
}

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
    const next = f.put(body, t, .{}, .{ .binary = .{ .op = .add, .lhs = i, .rhs = one } });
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
    f.values.items[next].op.binary.rhs = next;
    try #expect_error(error.before_definition, verify(&f));
    f.values.items[next].op.binary.rhs = one;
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
    const sum = f.put(entry, f.ret, .{}, .{ .binary = .{ .op = .add, .checked = true, .lhs = arg, .rhs = lit } });
    f.finish(entry, .{}, .{ .ret = sum });
    _ = try verify(&f);
    f.values.items[sum].ty = t;
    try #expect_error(error.type, verify(&f));
    f.values.items[sum].ty = f.ret;
    f.values.items[sum].op.binary.op = .add_wrap;
    try #expect_error(error.type, verify(&f));
    f.values.items[sum].op.binary.op = .add;
    f.values.items[lit].op.int = 128;
    try #expect_error(error.range, verify(&f));
    f.values.items[lit].op.int = 127;
    f.values.items[sum].op.binary.lhs = 100;
    try #expect_error(error.operand, verify(&f));
    f.values.items[sum].op.binary.lhs = arg;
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

test "BIR：切片地址必须受类型和读写权限约束，地址和写入本身不能充当数据" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var tt = TypeTable.init(a);
    defer tt.deinit();
    const t = tt.int_t(32, false, false);
    const list = tt.slice(t, false);
    const ro = tt.slice(t, true);
    const index = tt.usize_t();
    var f = Function{ .a = arena.allocator(), .name = "set", .args = &.{ list, ro, index, t }, .ret = tt.void_t };
    const bb = f.block();
    const items = f.put(bb, list, .{}, .param);
    const frozen = f.put(bb, ro, .{}, .param);
    const i = f.put(bb, index, .{}, .param);
    const value = f.put(bb, t, .{}, .param);
    const addr = f.put(bb, t, .{}, .{ .address = .{ .base = .{ .value = items }, .index = i } });
    const write = f.put(bb, tt.void_t, .{}, .{ .store = .{ .address = addr, .value } });
    f.finish(bb, .{}, .ret_void);
    _ = try verify(&f);
    const loc = &f.values.items[addr].op.address;
    const store = &f.values.items[write].op.store;
    loc.base = .{ .value = frozen };
    try #expect_error(error.read_only, verify(&f));
    loc.base = .{ .value = items };
    loc.index = value;
    try #expect_error(error.index, verify(&f));
    loc.index = null;
    try #expect_error(error.address, verify(&f));
    loc.index = i;
    loc.fields = &.{0};
    try #expect_error(error.field, verify(&f));
    loc.fields = &.{};
    store.address = value;
    try #expect_error(error.address, verify(&f));
    store.address = addr;
    store.value = addr;
    try #expect_error(error.operand, verify(&f));
    store.value = i;
    try #expect_error(error.type, verify(&f));
    store.value = value;
    f.finish(bb, .{}, .{ .ret = write });
    try #expect_error(error.operand, verify(&f));
    f.finish(bb, .{}, .ret_void);
    f.ret = t;
    try #expect_error(error.return_type, verify(&f));
}

test "BIR：子切片不能恢复写权限，错误联合不能当可选值解包" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var tt = TypeTable.init(a);
    defer tt.deinit();
    const t = tt.int_t(8, false, false);
    const list = tt.slice(t, true);
    const index = tt.usize_t();
    const eu = tt.error_union(tt.any_error(), t);
    var f = Function{ .a = arena.allocator(), .name = "read", .args = &.{ list, index, eu }, .ret = t };
    const bb = f.block();
    const items = f.put(bb, list, .{}, .param);
    const i = f.put(bb, index, .{}, .param);
    const result = f.put(bb, eu, .{}, .param);
    const sub = f.put(bb, list, .{}, .{ .slice = .{ .base = items, .lo = i, .hi = null } });
    const load = f.put(bb, t, .{}, .{ .payload = result });
    f.finish(bb, .{}, .{ .ret = load });
    _ = try verify(&f);
    f.values.items[sub].ty = tt.slice(t, false);
    try #expect_error(error.type, verify(&f));
    f.values.items[sub].ty = list;
    f.values.items[load].op = .{ .unwrap = .{ .value = result, .checked = true } };
    try #expect_error(error.type, verify(&f));
}

test "BIR：全局地址不能跨过只读限制，字符串常量不能当成可写切片" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var tt = TypeTable.init(a);
    defer tt.deinit();
    const t = tt.int_t(8, false, false);
    const ptr = tt.pointer(t, false, false, false);
    var g = hir.Global{ .name = "byte", .symbol = "test.byte", .unit = 0, .span = .{}, .ty = t, .is_mut = true, .is_threadlocal = true };
    var f = Function{ .a = arena.allocator(), .name = "get", .args = &.{}, .ret = ptr };
    const bb = f.block();
    const addr = f.put(bb, t, .{}, .{ .address = .{ .base = .{ .global = &g } } });
    const p = f.put(bb, ptr, .{}, .{ .ref = addr });
    f.finish(bb, .{}, .{ .ret = p });
    _ = try verify(&f);
    g.is_mut = false;
    try #expect_error(error.read_only, verify(&f));
    g.ty = tt.bool_t;
    try #expect_error(error.type, verify(&f));
    g.ty = t;
    g.is_mut = true;
    g.shared = true;
    try #expect_error(error.address, verify(&f));
    g.shared = false;
    const bytes = f.put(bb, tt.slice(t, false), .{}, .{ .bytes = "abc" });
    try #expect_error(error.type, verify(&f));
    f.values.items[bytes].ty = tt.slice(t, true);
    _ = try verify(&f);
}

test "BIR：位数和指数允许更宽的无符号数，普通运算保持两边类型一致" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var tt = TypeTable.init(a);
    defer tt.deinit();
    const t = tt.int_t(7, true, false);
    const u = tt.int_t(32, false, false);
    var f = Function{ .a = arena.allocator(), .name = "shift", .args = &.{ t, u }, .ret = t };
    const entry = f.block();
    const x = f.put(entry, t, .{}, .param);
    const amount = f.put(entry, u, .{}, .param);
    const out = f.put(entry, t, .{}, .{ .binary = .{ .op = .shl, .lhs = x, .rhs = amount } });
    f.finish(entry, .{}, .{ .ret = out });
    const bin = &f.values.items[out].op.binary;
    for ([_]hir.BinOp{ .shl, .shr, .shl_sat, .pow }) |op| {
        bin.op = op;
        bin.rhs = amount;
        _ = try verify(&f);
        bin.rhs = x;
        try #expect_error(error.type, verify(&f));
    }
    bin.op = .mul;
    _ = try verify(&f);
    bin.rhs = amount;
    try #expect_error(error.type, verify(&f));
    f.values.items[out].op = .{ .unary = .{ .op = .not, .operand = x } };
    try #expect_error(error.type, verify(&f));
}

test "BIR：多路分派拒绝越界、重叠、遗漏和错误分支入口" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var tt = TypeTable.init(a);
    defer tt.deinit();
    const t = tt.u8_t();
    var f = Function{ .a = arena.allocator(), .name = "ranges", .args = &.{t}, .ret = t };
    const entry = f.block();
    const left = f.block();
    const right = f.block();
    const invalid = f.block();
    const x = f.put(entry, t, .{}, .param);
    var cases = [_]ir.Case{
        .{ .target = left, .values = &.{0}, .ranges = &.{.{ .lo = 1, .hi = 63 }} },
        .{ .target = right, .ranges = &.{.{ .lo = 64, .hi = 255 }} },
    };
    f.finish(entry, .{}, .{ .switch_ = .{ .subject = x, .cases = &cases, .otherwise = invalid } });
    f.finish(left, .{}, .{ .ret = x });
    f.finish(right, .{}, .{ .ret = x });
    f.finish(invalid, .{}, .missing_case);
    _ = try verify(&f);
    cases[0].values = &.{64};
    try #expect_error(error.overlap, verify(&f));
    cases[0].values = &.{-1};
    try #expect_error(error.range, verify(&f));
    cases[0].values = &.{};
    try #expect_error(error.incomplete, verify(&f));
    cases[0].values = &.{0};
    cases[1].ranges = &.{.{ .lo = 65, .hi = 64 }};
    try #expect_error(error.range, verify(&f));
    cases[1].ranges = &.{.{ .lo = 64, .hi = 255 }};
    cases[1].target = 100;
    try #expect_error(error.target, verify(&f));
    cases[1].target = right;
    _ = f.put(right, t, .{}, .param);
    try #expect_error(error.arity, verify(&f));
}

test "BIR：错误集合按名字判重，枚举按实际标签穷尽，拒绝混用" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var tt = TypeTable.init(a);
    defer tt.deinit();
    const errors = tt.new_error_set(&.{ "one", "two" }, "Problems");
    const tag = tt.new_enum();
    tag.data.enum_.tag = tt.int_t(16, true, false);
    tag.data.enum_.members.push(arena.allocator(), .{ .name = "low", .value = -1 }).!;
    tag.data.enum_.members.push(arena.allocator(), .{ .name = "high", .value = 511 }).!;
    var f = Function{ .a = arena.allocator(), .name = "tags", .args = &.{ errors, tag }, .ret = tt.void_t };
    const entry = f.block();
    const branch = f.block();
    const invalid = f.block();
    const err = f.put(entry, errors, .{}, .param);
    const key = f.put(entry, tag, .{}, .param);
    var cases = [_]ir.Case{.{ .target = branch, .errors = &.{ "one", "two" } }};
    f.finish(entry, .{}, .{ .switch_ = .{ .subject = err, .cases = &cases, .otherwise = invalid } });
    f.finish(branch, .{}, .ret_void);
    f.finish(invalid, .{}, .missing_case);
    _ = try verify(&f);
    cases[0].errors = &.{ "one", "one" };
    try #expect_error(error.overlap, verify(&f));
    cases[0].errors = &.{"one"};
    try #expect_error(error.incomplete, verify(&f));
    cases[0].errors = &.{"absent"};
    try #expect_error(error.error_name, verify(&f));
    f.blocks.items[entry].end.switch_.subject = key;
    try #expect_error(error.type, verify(&f));
    cases[0] = .{ .target = branch, .values = &.{ -1, 511 } };
    _ = try verify(&f);
    cases[0].values = &.{-1};
    try #expect_error(error.incomplete, verify(&f));
    cases[0].values = &.{ -1, 255 };
    try #expect_error(error.range, verify(&f));
    tag.data.enum_.flags = true;
    try #expect_error(error.switch_key, verify(&f));
}

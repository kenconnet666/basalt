// 独立于构造顺序检查 BIR。先建立定义位置和控制流，再按逆后序迭代直接支配块。
// 边实参在前驱末尾使用，不能在目标块里查支配性（循环回边尤其如此）。
import std.core.mem;
import std.core.collections.{List, Set};
import ..sema.hir;
import ..sema.body.{is_constant};
import ..sema.checker.{no_unit};
import ..sema.types.{Type, is_string, fits, int_repr, can_requalify, max_int_bits, expect_kind};
import .ir;
import .ir.{Id, Function};

const Site = struct { block: Id, index: usize };
const Node = struct {
    pred: List(Id) = .{},
    seen: bool = false,
    rank: usize = 0,
    parent: ?Id = null,
};

// 对象方法和闭包的首参都是隐藏的单指针。其余参数和结果必须逐一匹配。
fn has_context(sig: *Type) bool {
    if (sig.data != .function or sig.data.function.params.len == 0) return false;
    const first = sig.data.function.params[0];
    return first.data == .pointer and !first.data.pointer.many;
}

fn matches_bound(bound: *Type, args: []const *Type, ret: *Type) bool {
    if (!has_context(bound)) return false;
    const ft = bound.data.function;
    if (ft.ret != ret or ft.params.len != args.len + 1) return false;
    for p, a in ft.params[1..], args { if (p != a) return false; }
    return true;
}

fn matches_closure(t: *Type, sig: *Type) bool {
    if (t.data != .closure or t.data.closure.data != .function) return false;
    const ft = t.data.closure.data.function;
    return matches_bound(sig, ft.params, ft.ret);
}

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
        for *b, bb in self.f.blocks.items, [0..) {
            if (b.scope > self.f.scopes.items.len) return error.scope;
            for id in b.params.items { (self.define(id, bb, 0) catch |cause| return cause); }
            for id, i in b.body.items, [0..) { (self.define(id, bb, i + 1) catch |cause| return cause); }
            switch (b.end) {
                .open => return error.unterminated,
                .ret, .ret_void, .call_exit, .panic, .panic_error, .trap, .missing_case, .unreachable_ => {},
                .switch_ => |sw| {
                    for cs in sw.cases { (self.edge(bb, .{ .target = cs.target }) catch |cause| return cause); }
                    self.edge(bb, .{ .target = sw.otherwise }) catch |cause| return cause;
                },
                .jump => |e| (self.edge(bb, e) catch |cause| return cause),
                .branch => |c| {
                    if (c.yes.target == c.no.target) return error.duplicate_edge;
                    self.edge(bb, c.yes) catch |cause| return cause;
                    self.edge(bb, c.no) catch |cause| return cause;
                },
            }
        }
        for s in self.sites { if (s == null) return error.definition; }
        const entry = self.f.blocks.items[0].params.items;
        if (entry.len != self.f.args.len) return error.arity;
        for id, i in entry, [0..) {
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
                    for cs in sw.cases { stack.push(a, .{ .id = cs.target }).!; }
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
        if (n != 0) { stack.deinit(a); return error.unreachable_block; };
        self.nodes[0].parent = 0;
        var changed = true;
        while (changed) {
            changed = false;
            for bb in rpo[1..] {
                const node = &self.nodes[bb];
                var parent: ?Id = null;
                for p in node.pred.items {
                    if (self.nodes[p].parent == null) continue;
                    parent = if (parent) |old| self.intersect(old, p) else p;
                }
                if (node.parent == null or parent.? != node.parent.?) {
                    node.parent = parent;
                    changed = true;
                }
            }
        }
        const outcome: anyerror![]Id = rpo;
        stack.deinit(a);
        return outcome;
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
        const value = self.definition(id, at) catch |cause| return cause;
        if (value.op == .slot or value.op == .address or value.op == .uninitialized or value.ty.data == .void_) return error.operand;
        return value.ty;
    }

    // 这两种占位只在构造字段和元素时有效，不能借此读取地址或未初始化的值。
    fn initializer(self: *Check, id: Id, at: Site, t: *Type) anyerror!bool {
        const init = self.definition(id, at) catch |cause| return cause;
        if (t.data == .void_) return init.ty == t and init.op == .unit;
        if (init.op == .slot or init.op == .address) return error.operand;
        return init.ty == t;
    }

    fn access(self: *Check, id: Id, at: Site, writing: bool) anyerror!*Type {
        const addr = self.definition(id, at) catch |cause| return cause;
        if (addr.op != .address) return error.address;
        switch (addr.op.address.base) {
            .array, .optional => |parent| _ = self.access(parent, self.sites[id].?, writing) catch |cause| return cause,
            .variant => |v| _ = self.access(v.parent, self.sites[id].?, writing) catch |cause| return cause,
            .global => |g| if (writing and !g.is_mut) return error.read_only,
            .slot => |id0| {
                const src = self.definition(id0, at) catch |cause| return cause;
                if (src.op != .slot) return error.address;
                if (writing and !src.op.slot.local.is_mut) return error.read_only;
            },
            .value => |base_id| {
                const base = self.use(base_id, at) catch |cause| return cause;
                if (ir.element(base) == null) return error.address;
                if (writing and ir.read_only(base)) return error.read_only;
            },
        }
        return addr.ty;
    }

    fn address(self: *Check, a: ir.Address, at: Site, t: *Type) anyerror!void {
        var elem: *Type = undefined;
        switch (a.base) {
            .variant => |p| {
                const base = self.access(p.parent, at, false) catch |cause| return cause;
                if (a.index != null or base.data != .union_ or p.index >= base.data.union_.variants.items.len) return error.variant;
                elem = base.data.union_.variants.items[p.index].payload;
                if (elem.data == .void_) return error.type;
            },
            .optional => |parent| {
                const t0 = self.access(parent, at, false) catch |cause| return cause;
                if (a.index != null or t0.data != .optional or t0.data.optional.data == .pointer) return error.address;
                elem = t0.data.optional;
            },
            .array => |parent| {
                const t0 = self.access(parent, at, false) catch |cause| return cause;
                if (t0.data != .array or a.index == null or !ir.is_usize(self.use(a.index.?, at) catch |cause| return cause)) return error.index;
                elem = t0.data.array.elem;
            },
            .slot => |id| {
                const src = self.definition(id, at) catch |cause| return cause;
                if (src.op != .slot or a.index != null) return error.address;
                elem = src.ty;
            },
            .global => |g| {
                if (a.index != null or g.shared or g.ty == null or g.ty.?.is_untyped()) return error.address;
                elem = g.ty.?;
            },
            .value => |base_id| {
                const base = self.use(base_id, at) catch |cause| return cause;
                elem = ir.element(base) orelse return error.address;
                if (a.index) |i| {
                    if (base.data == .pointer and !base.data.pointer.many) return error.address;
                    if (!ir.is_usize(self.use(i, at) catch |cause| return cause)) return error.index;
                } else if (base.data != .pointer or base.data.pointer.many) return error.address;
            },
        }
        for index in a.fields {
            if (elem.data != .struct_) return error.field;
            const st = elem.data.struct_;
            if (st.backing != null or index >= st.fields.items.len) return error.field;
            elem = st.fields.items[index].ty;
        }
        if (t != elem) return error.type;
        if (t.data == .void_ and a.fields.len != 0) return;
        if (!ir.passable(t)) return error.type;
    }

    fn view(_self: *Check, base: *Type, dest: *Type) anyerror!void {
        const elem = ir.element(base) orelse return error.type;
        const to = ir.element(dest) orelse return error.type;
        if (elem != to or (ir.read_only(base) and !ir.read_only(dest))) return error.type;
        if (ir.volatile_access(base) != ir.volatile_access(dest)) return error.type;
    }

    fn arguments(self: *Check, e: ir.Edge, at: Site) anyerror!void {
        const params = self.f.blocks.items[e.target].params.items;
        for id, i in e.args, [0..) {
            if ((self.use(id, at) catch |cause| return cause) != self.f.values.items[params[i]].ty) return error.argument_type;
        }
    }

    fn atomic(self: *Check, a: ir.Atomic, at: Site, ty: *Type) anyerror!void {
        if (a.args.len != a.op.arity()) return error.argument_count;
        if (a.args.len == 0) {
            if (ty.data != .void_) return error.type;
            if (a.op == .fence and a.op.fence == .relaxed) return error.atomic_order;
            return;
        }
        const t = self.use(a.args[0], at) catch |cause| return cause;
        if (t.data != .pointer or t.data.pointer.many) return error.address;
        const elem = t.data.pointer.elem;
        if (!ir.atomic_type(elem)) return error.type;
        if (a.op != .load and t.data.pointer.is_const) return error.read_only;
        for id in a.args[1..] {
            if ((self.use(id, at) catch |cause| return cause) != elem) return error.argument_type;
        }
        switch (a.op) {
            .load => |o| {
                if (ty != elem) return error.type;
                if (o == .release or o == .acq_rel) return error.atomic_order;
            },
            .store => |o| {
                if (ty.data != .void_) return error.type;
                if (o == .acquire or o == .acq_rel) return error.atomic_order;
            },
            .rmw => |m| {
                if (ty != elem or !hir.atomic_rmw_valid(m.op, elem)) return error.type;
            },
            .cmpxchg => |cx| {
                if (elem.is_float() or ty.data != .optional or ty.data.optional != elem) return error.type;
                if (cx.failure == .release or cx.failure == .acq_rel) return error.atomic_order;
            },
            .spin_hint, .fence => unreachable,
        }
    }

    fn call(self: *Check, c: ir.Call, at: Site, result: ?*Type) anyerror!void {
        if (!ir.callable(c.sig)) return error.signature;
        switch (c.target) {
            .direct => |f| if (f.ty == null or f.ty.? != c.sig or f.variadic) return error.signature,
            .indirect => |ptr| {
                const sig = ir.callback(self.use(ptr, at) catch |cause| return cause) orelse return error.callback;
                if (sig != c.sig) return error.signature;
            },
            .method => |m| {
                const t = self.use(m.receiver, at) catch |cause| return cause;
                if (t.data != .interface_) return error.interface_value;
                const methods = t.data.interface_.methods.items;
                if (m.slot >= methods.len) return error.slot;
                const sig = methods[m.slot].slot_sig orelse return error.slot;
                if (sig != c.sig or !has_context(sig)) return error.signature;
            },
            .closure => |id0| {
                const t = self.use(id0, at) catch |cause| return cause;
                if (!matches_closure(t, c.sig)) return error.signature;
            },
        }
        const ft = c.sig.data.function;
        if (result) |t| {
            if (t != ft.ret or ft.ret.data == .noreturn) return error.return_type;
        } else if (ft.ret.data != .noreturn) return error.return_type;
        const params = if (c.target == .method or c.target == .closure) ft.params[1..] else ft.params;
        if (c.args.len != params.len) return error.arity;
        for arg, param in c.args, params {
            if ((self.use(arg, at) catch |cause| return cause) != param) return error.argument_type;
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
            .float_bits => |bits| {
                if (v.ty.data != .float) return error.type;
                const width = v.ty.data.float.bits();
                if (width < 128 and (bits >> (width as u7)) != 0) return error.range;
            },
            .bool_ => if (v.ty.data != .bool_) return error.type,
            .layout => if (!ir.is_usize(v.ty)) return error.type,
            .bytes => if (!is_string(v.ty) or !v.ty.data.slice.is_const) return error.type,
            .static_slice => |arr| {
                if (v.ty.data != .slice or v.ty.data.slice.zero_end or arr.ty.data != .array or arr.data != .array_init) return error.type;
                const sl = v.ty.data.slice;
                const elems = arr.data.array_init;
                if (arr.ty.data.array.elem != sl.elem or arr.ty.data.array.len != elems.len) return error.type;
                // 空切片也用于初始化可增长的列表，没有可写元素。非空常量必须只读。
                if (elems.len != 0 and !sl.is_const) return error.read_only;
                for item in elems {
                    if (item.ty != sl.elem or !is_constant(item)) return error.constant;
                }
            },
            .slot => |s| {
                const l = s.local;
                if (l.ty != v.ty or !ir.passable(v.ty)) return error.type;
                if (l.align > 65536 or (l.align != 0 and l.align & (l.align - 1) != 0)) return error.alignment;
                if (s.init) |src| {
                    if ((self.use(src, at) catch |cause| return cause) != v.ty) return error.type;
                }
                if (l.is_param) {
                    const args = self.f.blocks.items[0].params.items;
                    if (at.block != 0 or l.param_index >= args.len or s.init == null or s.init.? != args[l.param_index] or l.is_mut or l.align != 0) return error.parameter;
                }
            },
            .address => |a| (self.address(a, at, v.ty) catch |cause| return cause),
            .ref => |id0| {
                if (v.ty.data != .pointer or v.ty.data.pointer.many) return error.type;
                const p = v.ty.data.pointer;
                if ((self.access(id0, at, !p.is_const) catch |cause| return cause) != p.elem) return error.type;
                if (ir.volatile_address(self.f, id0) and !p.is_volatile) return error.type;
            },
            .numeric => |n| {
                const arity = hir.numeric_arity(n.op);
                if (arity == 0 or n.args.len != arity) return error.arity;
                const t = self.use(n.args[0], at) catch |cause| return cause;
                for id0 in n.args[1..] {
                    const other = self.use(id0, at) catch |cause| return cause;
                    if (n.op == .powi) {
                        if (!ir.integer(other) or !other.data.int.is_signed or other.data.int.is_size or other.data.int.bits != 32) return error.type;
                    } else if (t != other) return error.type;
                }
                switch (n.op) {
                    .ctz, .clz, .pop_count => {
                        if (!ir.integer(t) or !ir.integer(v.ty) or v.ty.data.int.bits != 32 or v.ty.data.int.is_signed or v.ty.data.int.is_size) return error.type;
                    },
                    .byte_swap, .bit_reverse, .rotl, .rotr => {
                        if (!ir.integer(t) or v.ty != t) return error.type;
                        if (n.op == .byte_swap and (t.data.int.bits < 16 or t.data.int.bits % 8 != 0)) return error.type;
                    },
                    .min, .max, .abs => if (v.ty != t or (!ir.integer(t) and t.data != .float)) return error.type,
                    else => if (v.ty != t or t.data != .float) return error.type,
                }
            },
            .hash => |h| {
                if (!ir.integer(v.ty) or v.ty.data.int.is_signed or v.ty.data.int.is_size or v.ty.data.int.bits != 64) return error.type;
                if ((h.kind == .mix) != (h.other != null)) return error.arity;
                const t = self.use(h.input, at) catch |cause| return cause;
                switch (h.kind) {
                    .u64_ => if (!ir.scalar(t) or t.data == .float) return error.type,
                    .f64_ => if (t.data != .float) return error.type,
                    .bytes => if (!is_string(t)) return error.type,
                    .mix => if (t != v.ty or (self.use(h.other.?, at) catch |cause| return cause) != v.ty) return error.type,
                }
            },
            .atomic => |a| (self.atomic(a, at, v.ty) catch |cause| return cause),
            .load => |addr| if (v.ty.data == .void_ or (self.access(addr, at, false) catch |cause| return cause) != v.ty) return error.type,
            .store => |s| {
                if (v.ty.data != .void_ or (self.access(s.address, at, true) catch |cause| return cause) != (self.use(s.value, at) catch |cause| return cause)) return error.type;
            },
            .len => |src| if (!ir.is_usize(v.ty) or (self.use(src, at) catch |cause| return cause).data != .slice) return error.type,
            .array_len => |src| {
                if (!ir.is_usize(v.ty)) return error.type;
                const def = self.definition(src, at) catch |cause| return cause;
                const t = if (def.op == .address) self.access(src, at, false) catch |cause| return cause else self.use(src, at) catch |cause| return cause;
                if (t.data != .array) return error.type;
            },
            .ptr => |src| {
                const t = self.use(src, at) catch |cause| return cause;
                if (t.data != .slice or v.ty.data != .pointer or !v.ty.data.pointer.many) return error.type;
                self.view(t, v.ty) catch |cause| return cause;
            },
            .slice => |s| {
                const t = self.use(s.base, at) catch |cause| return cause;
                if (v.ty.data != .slice or !ir.is_usize(self.use(s.lo, at) catch |cause| return cause)) return error.type;
                self.view(t, v.ty) catch |cause| return cause;
                if (t.data == .pointer and (!t.data.pointer.many or s.hi == null)) return error.index;
                if (s.hi) |h| if (!ir.is_usize(self.use(h, at) catch |cause| return cause)) return error.index;
            },
            .assume_zero_end => |src| {
                const from = self.use(src, at) catch |cause| return cause;
                if (from.data != .slice or from.data.slice.zero_end or v.ty.data != .slice or !v.ty.data.slice.zero_end) return error.type;
                self.view(from, v.ty) catch |cause| return cause;
            },
            .ptr_cast => |src| {
                const t = self.use(src, at) catch |cause| return cause;
                if (t.data != .pointer or v.ty.data != .pointer) return error.type;
                if (t.data.pointer.is_const and !v.ty.data.pointer.is_const) return error.read_only;
                if (t.data.pointer.is_volatile and !v.ty.data.pointer.is_volatile) return error.type;
            },
            .const_cast => |src| {
                const t = self.use(src, at) catch |cause| return cause;
                if (v.ty.data == .pointer and t.data == .pointer) {
                    const p = t.data.pointer;
                    const q = v.ty.data.pointer;
                    if (q.is_const or p.elem != q.elem or p.many != q.many or p.zero_end != q.zero_end or p.is_volatile != q.is_volatile) return error.type;
                } else if (v.ty.data == .slice and t.data == .slice) {
                    const p = t.data.slice;
                    const q = v.ty.data.slice;
                    if (q.is_const or p.elem != q.elem or p.zero_end != q.zero_end) return error.type;
                } else return error.type;
            },
            .int_from_ptr => |src| if (!ir.is_usize(v.ty) or (self.use(src, at) catch |cause| return cause).data != .pointer) return error.type,
            .ptr_from_int => |src| if (v.ty.data != .pointer or !ir.is_usize(self.use(src, at) catch |cause| return cause)) return error.type,
            .closure_ctx => |src| {
                if ((self.use(src, at) catch |cause| return cause).data != .closure or v.ty.data != .pointer) return error.type;
                const p = v.ty.data.pointer;
                if (!p.many or p.zero_end or p.is_const or p.is_volatile or !ir.integer(p.elem) or p.elem.data.int.is_signed or p.elem.data.int.bits != 8) return error.type;
            },
            .offset => |o| {
                if (v.ty.data != .pointer or !v.ty.data.pointer.many or (self.use(o.base, at) catch |cause| return cause) != v.ty) return error.type;
                if (!ir.is_usize(self.use(o.count, at) catch |cause| return cause)) return error.index;
            },
            .freeze => |src| {
                const t = self.use(src, at) catch |cause| return cause;
                if (t.data == .optional and v.ty.data == .optional) {
                    if (!can_requalify(t.data.optional, v.ty.data.optional)) return error.type;
                } else if (!can_requalify(t, v.ty)) return error.type;
            },
            .resize => |c| {
                const from = self.use(c.value, at) catch |cause| return cause;
                if (!ir.integer(v.ty) or (!ir.integer(from) and !ir.enumeration(from))) return error.type;
            },
            .int_to_float => |src| if (v.ty.data != .float or !ir.integer(self.use(src, at) catch |cause| return cause)) return error.type,
            .float_to_int_sat => |src| if (!ir.integer(v.ty) or (self.use(src, at) catch |cause| return cause).data != .float) return error.type,
            .float_resize => |src| {
                const from = self.use(src, at) catch |cause| return cause;
                if (v.ty.data != .float or from.data != .float or v.ty == from) return error.type;
            },
            .bool_to_int => |src| if (!ir.integer(v.ty) or (self.use(src, at) catch |cause| return cause).data != .bool_) return error.type,
            .bit_cast => |src| if (!ir.bit_castable(self.use(src, at) catch |cause| return cause, v.ty)) return error.type,
            .enum_cast => |c| if (!ir.enumeration(v.ty) or !ir.integer(self.use(c.value, at) catch |cause| return cause)) return error.type,
            .error_number => |src| {
                if (!ir.integer(v.ty) or v.ty.data.int.is_signed or v.ty.data.int.is_size or v.ty.data.int.bits != 16) return error.type;
                if ((self.use(src, at) catch |cause| return cause).data != .error_set) return error.type;
            },
            .enum_view => |id0| {
                const from = self.use(id0, at) catch |cause| return cause;
                if (!ir.enumeration(v.ty) or !ir.enumeration(from) or (from.error_base != v.ty and v.ty.error_base != from)) return error.type;
            },
            .enum_name => |id0| {
                if (!is_string(v.ty) or !v.ty.data.slice.is_const or !ir.enumeration(self.use(id0, at) catch |cause| return cause)) return error.type;
            },
            .some => |src| if (v.ty.data != .optional or v.ty.data.optional != (self.use(src, at) catch |cause| return cause)) return error.type,
            .none => if (v.ty.data != .optional) return error.type,
            .has => |src| if (v.ty.data != .bool_ or (self.use(src, at) catch |cause| return cause).data != .optional) return error.type,
            .has_at => |src| {
                const t = self.access(src, at, false) catch |cause| return cause;
                if (v.ty.data != .bool_ or t.data != .optional or t.data.optional.data == .pointer) return error.type;
            },
            .unwrap => |u| {
                const t = self.use(u.value, at) catch |cause| return cause;
                if (t.data != .optional or t.data.optional != v.ty) return error.type;
            },
            .unit => if (v.ty.data != .void_) return error.type,
            .uninitialized => if (!ir.passable(v.ty)) return error.type,
            .error_text => |id0| {
                if ((self.use(id0, at) catch |cause| return cause).data != .error_set or v.ty.data != .slice) return error.type;
                const elem = v.ty.data.slice.elem;
                if (!v.ty.data.slice.is_const or !ir.integer(elem) or elem.data.int.bits != 8 or elem.data.int.is_signed) return error.type;
            },
            .error_name => |name| if (v.ty.data != .error_set or name.len == 0) return error.type,
            .widen_error => |src| {
                var from = self.use(src, at) catch |cause| return cause;
                var to = v.ty;
                if (from.data == .error_union and to.data == .error_union) {
                    const a = from.data.error_union;
                    const b = to.data.error_union;
                    if (a.payload != b.payload and !can_requalify(a.payload, b.payload)) return error.type;
                    from = a.set;
                    to = b.set;
                }
                if (from.data != .error_set or to.data != .error_set or !from.data.error_set.subset_of(to.data.error_set)) return error.type;
            },
            .success => |value| {
                if (v.ty.data != .error_union) return error.type;
                const payload = v.ty.data.error_union.payload;
                if (value) |src| {
                    if ((self.use(src, at) catch |cause| return cause) != payload) return error.type;
                } else if (payload.data != .void_) return error.type;
            },
            .failure => |src| if (v.ty.data != .error_union or (self.use(src, at) catch |cause| return cause) != v.ty.data.error_union.set) return error.type,
            .is_error => |src| if (v.ty.data != .bool_ or (self.use(src, at) catch |cause| return cause).data != .error_union) return error.type,
            .error_code => |src| {
                const t = self.use(src, at) catch |cause| return cause;
                if (t.data != .error_union or t.data.error_union.set != v.ty) return error.type;
            },
            .payload => |src| {
                const t = self.use(src, at) catch |cause| return cause;
                if (t.data != .error_union or t.data.error_union.payload != v.ty or v.ty.data == .void_) return error.type;
            },
            .array => |args| {
                if (v.ty.data != .array) return error.type;
                const a = v.ty.data.array;
                if (a.len != args.len) return error.arity;
                for arg in args { if (!(self.initializer(arg, at, a.elem) catch |cause| return cause)) return error.type; }
            },
            .array_item => |item| {
                const base = self.use(item.base, at) catch |cause| return cause;
                if (base.data != .array or v.ty != base.data.array.elem) return error.type;
                if (!ir.is_usize(self.use(item.index, at) catch |cause| return cause)) return error.index;
            },
            .array_view => |src| {
                if (v.ty.data != .slice) return error.type;
                const t = v.ty.data.slice;
                const base = self.definition(src, at) catch |cause| return cause;
                var arr: *Type = undefined;
                if (base.op == .address) {
                    arr = self.access(src, at, !t.is_const) catch |cause| return cause;
                    if (ir.volatile_address(self.f, src)) return error.type;
                } else {
                    const ptr = self.use(src, at) catch |cause| return cause;
                    if (ptr.data != .pointer or ptr.data.pointer.many or ir.volatile_access(ptr)) return error.type;
                    if (!t.is_const and ir.read_only(ptr)) return error.read_only;
                    arr = ptr.data.pointer.elem;
                }
                if (arr.data != .array or arr.data.array.elem != t.elem) return error.type;
            },
            .record => |args| {
                if (v.ty.data != .struct_) return error.type;
                const fields = v.ty.data.struct_.fields.items;
                if (args.len != fields.len) return error.arity;
                for arg, i in args, [0..) { if (!(self.initializer(arg, at, fields[i].ty) catch |cause| return cause)) return error.field; }
            },
            .field => |field| {
                const base = self.use(field.base, at) catch |cause| return cause;
                if (base.data != .struct_) return error.type;
                const fields = base.data.struct_.fields.items;
                if (field.index >= fields.len or fields[field.index].ty != v.ty) return error.field;
            },
            .variant => |u| {
                if (v.ty.data != .union_ or u.index >= v.ty.data.union_.variants.items.len) return error.variant;
                const pt = v.ty.data.union_.variants.items[u.index].payload;
                if (u.value) |src| {
                    if (pt.data == .void_ or (self.use(src, at) catch |cause| return cause) != pt) return error.type;
                } else if (pt.data != .void_) return error.type;
            },
            .tag => |src| {
                const base = self.use(src, at) catch |cause| return cause;
                if (base.data != .union_ or base.data.union_.tag != v.ty) return error.type;
            },
            .project => |p| {
                const base = self.use(p.base, at) catch |cause| return cause;
                if (base.data != .union_ or p.index >= base.data.union_.variants.items.len) return error.variant;
                if (v.ty.data == .void_ or base.data.union_.variants.items[p.index].payload != v.ty) return error.type;
            },
            .assertion => |ex| {
                if (v.ty.data != .error_union or v.ty.data.error_union.payload.data != .void_) return error.type;
                if (v.ty.data.error_union.set.data != .error_set) return error.type;
                const errors = v.ty.data.error_union.set.data.error_set;
                if (errors.any or errors.names.len != 1 or errors.names[0] != "expect_failed") return error.type;
                if ((self.use(ex.ok, at) catch |cause| return cause).data != .bool_) return error.type;
                if (ex.marked) |m| {
                    const result = self.use(m.result, at) catch |cause| return cause;
                    if (ex.kind != .plain or result.data != .union_ or !result.has_error_branch()) return error.type;
                    if (m.want.len != 0 and result.error_member(m.want) == .missing) return error.error_name;
                } else if (ex.kind != .plain) {
                    const op = &self.f.values.items[ex.ok].op;
                    if (op.* != .cmp) return error.type;
                    const lhs = self.use(op.cmp.lhs, at) catch |cause| return cause;
                    const kind = expect_kind(lhs);
                    if (ex.kind == .error_union) {
                        if (kind != .error_ or op.cmp.op != .eq) return error.type;
                    } else if (kind != ex.kind) return error.type;
                }
            },
            .same_len => |lengths| {
                const first = self.use(lengths.first, at) catch |cause| return cause;
                const other = self.use(lengths.other, at) catch |cause| return cause;
                if (v.ty.data != .void_ or !ir.is_usize(first) or first != other) return error.type;
            },
            .trace => if (v.ty.data != .void_ or (self.f.ret.data != .error_union and !self.f.ret.has_error_branch())) return error.type,
            .expect => |hint| if (v.ty.data != .bool_ or (self.use(hint.cond, at) catch |cause| return cause) != v.ty) return error.type,
            .unary => |u| {
                const ty = self.use(u.operand, at) catch |cause| return cause;
                if (ty != v.ty) return error.type;
                if (u.op == .not) {
                    if (ty.data != .bool_) return error.type;
                } else if (ty.data == .float) {
                    if (u.op != .neg) return error.type;
                } else if (ir.flags(ty)) {
                    if (u.op != .bnot) return error.type;
                } else if (!ir.integer(ty) or (u.op == .neg and !ty.data.int.is_signed)) return error.type;
            },
            .iface => |it| {
                if (v.ty.data != .interface_ or it.table.len == 0) return error.interface_value;
                const context = self.use(it.context, at) catch |cause| return cause;
                if (context.data != .pointer or context.data.pointer.many or context.data.pointer.elem.data == .interface_) return error.context;
                const methods = v.ty.data.interface_.methods.items;
                if (it.slots.len != methods.len) return error.slot;
                for slot, method in it.slots, methods {
                    // 只在调用处展开的方法没有函数指针，也不允许从表中调用。
                    const sig = method.slot_sig orelse {
                        if (slot != null) return error.slot;
                        continue;
                    };
                    const impl = slot orelse return error.slot;
                    const actual = impl.ty orelse return error.signature;
                    if (impl.variadic or !has_context(sig) or !matches_bound(actual, sig.data.function.params[1..], sig.data.function.ret)) return error.signature;
                    const declared = sig.data.function.params[0].data.pointer;
                    const receiver = actual.data.function.params[0].data.pointer;
                    if (receiver.elem != context.data.pointer.elem or (declared.is_const and !receiver.is_const) or
                        (context.data.pointer.is_const and !declared.is_const)) return error.context;
                }
            },
            .closure => |c| {
                const sig = c.func.ty orelse return error.signature;
                if (c.func.variadic or !matches_closure(v.ty, sig)) return error.signature;
                if (c.context) |ctx| {
                    if ((self.use(ctx, at) catch |cause| return cause) != sig.data.function.params[0]) return error.context;
                } else if (!c.func.nullable_context or c.func.captured.len != 0) return error.context;
            },
            .fn_ref => |f| {
                const sig = ir.callback(v.ty) orelse return error.callback;
                if (f.variadic or f.ty == null or f.ty.? != sig) return error.callback;
            },
            .call => |c| self.call(c, at, v.ty) catch |cause| return cause,
            .bind => |b| {
                if ((self.use(b.value, at) catch |cause| return cause) != v.ty or b.local.ty != v.ty) return error.type;
            },
            .binary => |s| {
                const lhs = self.use(s.lhs, at) catch |cause| return cause;
                const rhs = self.use(s.rhs, at) catch |cause| return cause;
                if (s.checked) {
                    if (s.op != .add and s.op != .sub and s.op != .mul) return error.type;
                    if (v.ty.data != .optional or v.ty.data.optional != lhs) return error.type;
                } else if (v.ty != lhs) return error.type;
                if (lhs.data == .float) {
                    if (s.checked or lhs != rhs) return error.type;
                    switch (s.op) {
                        .add, .sub, .mul, .div => return,
                        else => return error.type,
                    }
                }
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
                const ty = self.use(c.lhs, at) catch |cause| return cause;
                if (!ir.comparable(ty, c.op) or (self.use(c.rhs, at) catch |cause| return cause) != ty or v.ty.data != .bool_) return error.type;
            },
        }
    }

    // 按闭区间排序后检查重叠和空洞，不枚举大区间里的每个整数。
    fn dispatch(self: *Check, sw: ir.Switch, at: Site) anyerror!void {
        const t = self.use(sw.subject, at) catch |cause| return cause;
        if (!ir.switch_key(t)) return error.switch_key;
        const exhaustive = self.f.blocks.items[sw.otherwise].end == .missing_case;
        const a = self.f.a;
        var ranges: List(hir.Range) = .{};
        var names: Set([]const u8) = .{};
        const run_dispatch: Fn() anyerror!void = || => {
            for cs in sw.cases {
                if (self.f.blocks.items[cs.target].end == .missing_case) return error.target;
                if (cs.values.len == 0 and cs.ranges.len == 0 and cs.errors.len == 0) return error.empty_case;
                if (t.data == .error_set) {
                    if (cs.values.len != 0 or cs.ranges.len != 0) return error.type;
                    for name in cs.errors {
                        if (name.len == 0 or !t.data.error_set.has(name)) return error.error_name;
                        if (names.put(a, name).!) return error.overlap;
                    }
                    continue;
                }
                if (cs.errors.len != 0 or (cs.ranges.len != 0 and t.data != .int)) return error.type;
                for n in cs.values { ranges.push(a, .{ .lo = n, .hi = n }).!; }
                ranges.append_slice(a, cs.ranges).!;
            }
            if (t.data == .error_set) {
                if (exhaustive and (t.data.error_set.any or names.len() != t.data.error_set.names.len)) return error.incomplete;
                return;
            }
            ranges.items.sort_by(less_range);
            for range, i in ranges.items, [0..) {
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
                var tags: Set(u128) = .{};
                for m in t.data.enum_.members.items { _ = tags.put(a, #bit_cast(u128, m.value)).!; }
                for range in ranges.items { if (!tags.contains(#trunc(u128, range.lo))) { tags.deinit(a); return error.range; }; }
                if (exhaustive and ranges.items.len != tags.len()) { tags.deinit(a); return error.incomplete; };
                tags.deinit(a);
                return;
            }
            if (!exhaustive) return;
            if (t.data == .bool_) {
                if (ranges.items.len != 2) return error.incomplete;
                return;
            }
            const domain = t.data.int.switch_domain() orelse return error.incomplete;
            if (ranges.items.len == 0 or ranges.items[0].lo != domain.lo) return error.incomplete;
            // 已排除重叠，每个后继都严格大于前一段上限。只在确有后继时计算 +1。
            for i in [1..ranges.items.len) {
                if (ranges.items[i].lo != ranges.items[i - 1].hi + 1) return error.incomplete;
            }
            if (ranges.items[^1].hi != domain.hi) return error.incomplete;
        };
        const result = run_dispatch();
        names.deinit(a);
        ranges.deinit(a);
        return result;
    }

    fn body(self: *Check, bb: Id) anyerror!void {
        const b = &self.f.blocks.items[bb];
        for id in b.body.items { (self.instruction(id) catch |cause| return cause); }
        const at = Site{ .block = bb, .index = b.body.items.len + 1 };
        switch (b.end) {
            .open => return error.unterminated,
            .switch_ => |sw| (self.dispatch(sw, at) catch |cause| return cause),
            .unreachable_, .trap => {},
            .call_exit => |c| self.call(c, at, null) catch |cause| return cause,
            .missing_case => {
                if (self.nodes[bb].pred.items.len == 0) return error.target;
                for pred in self.nodes[bb].pred.items {
                    const end = self.f.blocks.items[pred].end;
                    if (end != .switch_ or end.switch_.otherwise != bb) return error.target;
                }
            },
            .panic => |id| if (!is_string(self.use(id, at) catch |cause| return cause)) return error.type,
            .panic_error => |id| {
                _ = self.use(id, at) catch |cause| return cause;
                if (self.f.values.items[id].op != .error_text) return error.type;
            },
            .ret_void => if (self.f.ret.data != .void_) return error.return_type,
            .ret => |id| if ((self.use(id, at) catch |cause| return cause) != self.f.ret) return error.return_type,
            .jump => |e| (self.arguments(e, at) catch |cause| return cause),
            .branch => |c| {
                if ((self.use(c.cond, at) catch |cause| return cause).data != .bool_) return error.condition;
                self.arguments(c.yes, at) catch |cause| return cause;
                self.arguments(c.no, at) catch |cause| return cause;
            },
        }
    }
};

fn less_range(x: *const hir.Range, y: *const hir.Range) bool {
    return x.lo < y.lo;
}

pub fn verify(f: *const Function) anyerror![]Id {
    if (f.blocks.items.len == 0) return error.entry;
    for scope, i in f.scopes.items, [0..) {
        if (scope.parent > i) return error.scope;
        if (scope.callee) |callee| {
            if (scope.span.unit == no_unit or scope.span.end <= scope.span.begin or callee.unit == no_unit) return error.inline_site;
            if (callee.ty == null or callee.ty.?.data != .function or callee.is_extern) return error.inline_callee;
        }
    }
    var check = Check{ .f, .sites = mem.alloc(f.a, ?Site, f.values.items.len).!, .nodes = mem.alloc(f.a, Node, f.blocks.items.len).! };
    for *s in check.sites { s.* = null; }
    for *n in check.nodes { n.* = .{}; }
    check.graph() catch |cause| return cause;
    const rpo = check.order() catch |cause| return cause;
    for bb in rpo { (check.body(bb) catch |cause| return cause); }
    return rpo;
}

import std.core.testing;
import ..sema.types.{TypeTable};

test "BIR：指针转换保留访问限定，位移按元素计数，地址整数必须是 usize" {
    var arena = mem.Arena.init(testing.allocator());
    var tt = TypeTable.init(testing.allocator());
    const result = check_pointer_casts(arena.allocator(), &tt);
    tt.deinit();
    arena.deinit();
    return result;
}

fn check_pointer_casts(a: mem.Allocator, tt: *TypeTable) anyerror!void {
    const elem = tt.int_t(32, false, false);
    const many = tt.pointer(elem, false, true, false);
    const readonly = tt.pointer(elem, true, true, false);
    const single = tt.pointer(elem, false, false, false);
    const vol = tt.pointer_of(.{ .elem, .is_const = false, .many = true, .zero_end = false, .is_volatile = true });
    const view = tt.slice(elem, true);
    const fn_t = tt.closure(tt.function(&.{}, tt.void_t));
    var f = Function{ .a, .name = "address", .args = &.{ readonly, vol, view, fn_t }, .ret = tt.void_t };
    const bb = f.block();
    const src = f.put(bb, readonly, .{}, .param);
    const reg = f.put(bb, vol, .{}, .param);
    const items = f.put(bb, view, .{}, .param);
    const cb = f.put(bb, fn_t, .{}, .param);
    const num = f.put(bb, elem, .{}, .{ .int = 1 });
    const addr = f.put(bb, tt.usize_t(), .{}, .{ .int_from_ptr = reg });
    const p = f.put(bb, single, .{}, .{ .ptr_from_int = addr });
    const base = f.put(bb, many, .{}, .{ .const_cast = src });
    const write = f.put(bb, tt.slice(elem, false), .{}, .{ .const_cast = items });
    const off = f.put(bb, many, .{}, .{ .offset = .{ .base, .count = addr, .subtract = false } });
    const cast = f.put(bb, readonly, .{}, .{ .ptr_cast = off });
    const ctx = f.put(bb, tt.pointer(tt.u8_t(), false, true, false), .{}, .{ .closure_ctx = cb });
    f.finish(bb, .{}, .ret_void);
    _ = verify(&f) catch |err| return err;
    const vs = f.values.items;
    vs[ctx].op.closure_ctx = src;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[ctx].op.closure_ctx = cb;
    vs[cast].op.ptr_cast = reg;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[cast].op.ptr_cast = src;
    vs[cast].ty = many;
    #expect_error(error.read_only, verify(&f)) catch |err| return err;
    vs[cast].ty = readonly;
    vs[off].op.offset.count = num;
    #expect_error(error.index, verify(&f)) catch |err| return err;
    vs[off].op.offset.count = addr;
    vs[off].op.offset.base = p;
    vs[off].ty = single;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[off].op.offset.base = base;
    vs[off].ty = many;
    vs[write].ty = tt.slice(tt.u8_t(), false);
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[write].ty = tt.slice(elem, false);
    vs[base].op.const_cast = reg;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[base].op.const_cast = src;
    vs[base].ty = tt.pointer(elem, false, true, true);
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[base].ty = many;
    vs[p].op.ptr_from_int = num;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[p].op.ptr_from_int = addr;
    vs[addr].ty = elem;
    #expect_error(error.type, verify(&f)) catch |err| return err;
}

test "BIR：断言检查比较的类型、来源、失败结果和支配关系" {
    var arena = mem.Arena.init(testing.allocator());
    var tt = TypeTable.init(testing.allocator());
    const result = check_assertions(arena.allocator(), &tt);
    tt.deinit();
    arena.deinit();
    return result;
}

fn check_assertions(a: mem.Allocator, tt: *TypeTable) anyerror!void {
    const word = tt.int_t(32, true, false);
    const failed = tt.error_union(tt.error_literal("expect_failed"), tt.void_t);
    var f = Function{ .a, .name = "assertions", .args = &.{word}, .ret = failed };
    const bb = f.block();
    const n = f.put(bb, word, .{}, .param);
    const ok = f.put(bb, tt.bool_t, .{}, .{ .cmp = .{ .op = .lt, .lhs = n, .rhs = n } });
    const flag = f.put(bb, tt.bool_t, .{}, .{ .bool_ = false });
    const result = f.put(bb, failed, .{}, .{ .assertion = .{ .ok, .kind = .i64_, .text = "n < n" } });
    const later = f.put(bb, tt.bool_t, .{}, .{ .bool_ = true });
    f.finish(bb, .{}, .{ .ret = result });
    _ = verify(&f) catch |err| return err;
    const v = &f.values.items[result];
    v.op.assertion.kind = .u64_;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    v.op.assertion.kind = .error_union;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    v.op.assertion.kind = .bool_;
    v.op.assertion.ok = flag;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    v.op.assertion.kind = .plain;
    _ = verify(&f) catch |err| return err;
    v.op.assertion.ok = later;
    #expect_error(error.before_definition, verify(&f)) catch |err| return err;
    v.op.assertion.ok = n;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    v.op.assertion.ok = flag;
    v.op.assertion.marked = .{ .result = n, .want = "missing" };
    #expect_error(error.type, verify(&f)) catch |err| return err;
    v.op.assertion.marked = null;
    v.ty = tt.error_union(tt.error_literal("other"), tt.void_t);
    #expect_error(error.type, verify(&f)) catch |err| return err;
}

test "BIR：哈希按输入种类检查参数，错误编号只接受错误集并产出 u16" {
    var arena = mem.Arena.init(testing.allocator());
    var tt = TypeTable.init(testing.allocator());
    const result = check_hashes(arena.allocator(), &tt);
    tt.deinit();
    arena.deinit();
    return result;
}

fn check_hashes(a: mem.Allocator, tt: *TypeTable) anyerror!void {
    const word = tt.int_t(64, false, false);
    const code = tt.int_t(16, false, false);
    const bytes = tt.slice(tt.u8_t(), true);
    const problem = tt.any_error();
    var f = Function{ .a, .name = "hashes", .args = &.{ bytes, problem }, .ret = word };
    const bb = f.block();
    const s = f.put(bb, bytes, .{}, .param);
    const failure = f.put(bb, problem, .{}, .param);
    const n = f.put(bb, code, .{}, .{ .error_number = failure });
    const lhs = f.put(bb, word, .{}, .{ .hash = .{ .kind = .bytes, .input = s } });
    const rhs = f.put(bb, word, .{}, .{ .hash = .{ .kind = .u64_, .input = n } });
    const mix = f.put(bb, word, .{}, .{ .hash = .{ .kind = .mix, .input = lhs, .other = rhs } });
    f.finish(bb, .{}, .{ .ret = mix });
    _ = verify(&f) catch |err| return err;
    const vs = f.values.items;
    vs[mix].op.hash.other = null;
    #expect_error(error.arity, verify(&f)) catch |err| return err;
    vs[mix].op.hash.other = mix;
    #expect_error(error.before_definition, verify(&f)) catch |err| return err;
    vs[mix].op.hash.other = n;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[mix].op.hash.other = rhs;
    vs[rhs].op.hash.other = lhs;
    #expect_error(error.arity, verify(&f)) catch |err| return err;
    vs[rhs].op.hash.other = null;
    vs[rhs].op.hash.kind = .f64_;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[rhs].op.hash.kind = .bytes;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[rhs].op.hash.kind = .u64_;
    vs[lhs].op.hash.kind = .u64_;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[lhs].op.hash.kind = .bytes;
    vs[lhs].ty = tt.int_t(64, true, false);
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[lhs].ty = word;
    vs[n].ty = tt.int_t(16, true, false);
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[n].ty = code;
    vs[n].op.error_number = s;
    #expect_error(error.type, verify(&f)) catch |err| return err;
}

test "BIR：常量切片不借运行时数据，非空数据只读，void 字段只收占位符" {
    var arena = mem.Arena.init(testing.allocator());
    var tt = TypeTable.init(testing.allocator());
    const result = check_static_slices(arena.allocator(), &tt);
    tt.deinit();
    arena.deinit();
    return result;
}

fn check_static_slices(a: mem.Allocator, tt: *TypeTable) anyerror!void {
    const elem = tt.u8_t();
    const view = tt.slice(elem, true);
    const writable = tt.slice(elem, false);
    var literal = hir.Expr{ .ty = elem, .span = .{}, .data = .{ .int = 12 } };
    var data = [_]*hir.Expr{&literal};
    var array = hir.Expr{ .ty = tt.array(elem, 1), .span = .{}, .data = .{ .array_init = &data } };
    var empty = hir.Expr{ .ty = tt.array(elem, 0), .span = .{}, .data = .{ .array_init = &.{} } };
    const owner = tt.tuple(&.{ view, tt.void_t });
    const ptr = tt.pointer(owner, true, false, false);
    var f = Function{ .a, .name = "slices", .args = &.{ptr}, .ret = tt.void_t };
    const bb = f.block();
    const base = f.put(bb, ptr, .{}, .param);
    const field = f.put(bb, tt.void_t, .{}, .{ .address = .{ .base = .{ .value = base }, .fields = &.{1} } });
    const addr = f.put(bb, tt.pointer(tt.void_t, true, false, false), .{}, .{ .ref = field });
    const frozen = f.put(bb, view, .{}, .{ .static_slice = &array });
    const initial = f.put(bb, writable, .{}, .{ .static_slice = &empty });
    const unit = f.put(bb, tt.void_t, .{}, .unit);
    const effect = f.put(bb, tt.void_t, .{}, .{ .atomic = .{ .op = .spin_hint, .args = &.{} } });
    const hole = f.put(bb, view, .{}, .uninitialized);
    const row = f.put(bb, owner, .{}, .{ .record = &.{ frozen, unit } });
    f.finish(bb, .{}, .ret_void);
    _ = verify(&f) catch |err| return err;
    const vs = f.values.items;
    const ref = vs[addr];
    vs[addr].ty = tt.pointer(tt.void_t, false, false, false);
    #expect_error(error.read_only, verify(&f)) catch |err| return err;
    vs[addr].ty = tt.void_t;
    vs[addr].op = .{ .load = field };
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[addr] = ref;
    vs[initial].ty = tt.slice_z(elem, true, true);
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[initial].ty = writable;
    vs[frozen].ty = writable;
    #expect_error(error.read_only, verify(&f)) catch |err| return err;
    vs[frozen].ty = tt.slice(tt.bool_t, true);
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[frozen].ty = view;
    array.ty = empty.ty;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    array.ty = tt.array(elem, 1);
    literal.ty = tt.bool_t;
    #expect_error(error.constant, verify(&f)) catch |err| return err;
    literal.ty = elem;
    var local = hir.Local{ .name = "runtime", .ty = elem, .span = .{} };
    literal.data = .{ .local = &local };
    #expect_error(error.constant, verify(&f)) catch |err| return err;
    literal.data = .{ .int = 12 };
    vs[row].op.record = &.{ hole, unit };
    _ = verify(&f) catch |err| return err;
    vs[hole].ty = tt.void_t;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[hole].ty = writable;
    #expect_error(error.field, verify(&f)) catch |err| return err;
    vs[hole].ty = view;
    const saved = vs[row];
    vs[row].ty = tt.int_t(64, false, false);
    vs[row].op = .{ .hash = .{ .kind = .bytes, .input = hole } };
    #expect_error(error.operand, verify(&f)) catch |err| return err;
    vs[row] = saved;
    vs[row].op.record = &.{ frozen, effect };
    #expect_error(error.field, verify(&f)) catch |err| return err;
}

test "BIR：原子操作保留内存序、指针权限和比较交换的结果类型" {
    var arena = mem.Arena.init(testing.allocator());
    var tt = TypeTable.init(testing.allocator());
    const result = check_atomics(arena.allocator(), &tt);
    tt.deinit();
    arena.deinit();
    return result;
}

fn check_atomics(a: mem.Allocator, tt: *TypeTable) anyerror!void {
    const t = tt.u8_t();
    const ptr = tt.pointer(t, false, false, false);
    const ro = tt.pointer(t, true, false, false);
    const flag = tt.pointer(tt.bool_t, false, false, false);
    var f = Function{ .a, .name = "atomic", .args = &.{ ptr, ro, flag, tt.bool_t }, .ret = tt.void_t };
    const bb = f.block();
    const dst = f.put(bb, ptr, .{}, .param);
    const src = f.put(bb, ro, .{}, .param);
    const bit = f.put(bb, flag, .{}, .param);
    const yes = f.put(bb, tt.bool_t, .{}, .param);
    const value = f.put(bb, t, .{}, .{ .atomic = .{ .op = .{ .load = .acquire }, .args = &.{src} } });
    const store = f.put(bb, tt.void_t, .{}, .{ .atomic = .{ .op = .{ .store = .release }, .args = &.{ dst, value } } });
    const cmp = f.put(bb, tt.optional(t), .{}, .{ .atomic = .{ .op = .{ .cmpxchg = .{ .success = .acq_rel, .failure = .acquire, .weak = true } }, .args = &.{ dst, value, value } } });
    const rmw = f.put(bb, tt.bool_t, .{}, .{ .atomic = .{ .op = .{ .rmw = .{ .op = .nand, .order = .seq_cst } }, .args = &.{ bit, yes } } });
    const fence = f.put(bb, tt.void_t, .{}, .{ .atomic = .{ .op = .{ .fence = .acquire }, .args = &.{} } });
    f.finish(bb, .{}, .ret_void);
    _ = verify(&f) catch |err| return err;
    const vs = f.values.items;
    vs[value].op.atomic.op.load = .release;
    #expect_error(error.atomic_order, verify(&f)) catch |err| return err;
    vs[value].op.atomic.op.load = .relaxed;
    const write = &vs[store].op.atomic;
    write.op.store = .acq_rel;
    #expect_error(error.atomic_order, verify(&f)) catch |err| return err;
    write.op.store = .release;
    write.args = &.{ src, value };
    #expect_error(error.read_only, verify(&f)) catch |err| return err;
    write.args = &.{ dst, yes };
    #expect_error(error.argument_type, verify(&f)) catch |err| return err;
    write.args = &.{ dst, rmw };
    #expect_error(error.before_definition, verify(&f)) catch |err| return err;
    write.args = &.{dst};
    #expect_error(error.argument_count, verify(&f)) catch |err| return err;
    write.args = &.{ dst, value };
    vs[cmp].op.atomic.op.cmpxchg.failure = .release;
    #expect_error(error.atomic_order, verify(&f)) catch |err| return err;
    vs[cmp].op.atomic.op.cmpxchg.failure = .relaxed;
    vs[cmp].ty = t;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[cmp].ty = tt.optional(t);
    vs[rmw].op.atomic.op.rmw.op = .add;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[rmw].op.atomic.op.rmw.op = .xor;
    vs[fence].op.atomic.op.fence = .relaxed;
    #expect_error(error.atomic_order, verify(&f)) catch |err| return err;
}

test "BIR：数值内建检查位宽、结果类型、实参数量与定义顺序" {
    var arena = mem.Arena.init(testing.allocator());
    var tt = TypeTable.init(testing.allocator());
    const result = check_numeric(arena.allocator(), &tt);
    tt.deinit();
    arena.deinit();
    return result;
}

fn check_numeric(a: mem.Allocator, tt: *TypeTable) anyerror!void {
    const t = tt.f32_t();
    const signed = tt.int_t(32, true, false);
    const count = tt.int_t(32, false, false);
    const word = tt.int_t(24, false, false);
    const byte = tt.u8_t();
    var f = Function{ .a, .name = "numeric", .args = &.{ t, signed, word, byte }, .ret = t };
    const bb = f.block();
    const x = f.put(bb, t, .{}, .param);
    const n = f.put(bb, signed, .{}, .param);
    const u = f.put(bb, word, .{}, .param);
    const b = f.put(bb, byte, .{}, .param);
    const swapped = f.put(bb, word, .{}, .{ .numeric = .{ .op = .byte_swap, .args = &.{u} } });
    const bits = f.put(bb, count, .{}, .{ .numeric = .{ .op = .ctz, .args = &.{swapped} } });
    const pow = f.put(bb, t, .{}, .{ .numeric = .{ .op = .powi, .args = &.{ x, n } } });
    const out = f.put(bb, t, .{}, .{ .numeric = .{ .op = .fma, .args = &.{ x, pow, x } } });
    f.finish(bb, .{}, .{ .ret = out });
    _ = verify(&f) catch |err| return err;
    const vs = f.values.items;
    vs[out].op.numeric.args = &.{ x, pow };
    #expect_error(error.arity, verify(&f)) catch |err| return err;
    vs[out].op.numeric.args = &.{ x, pow, out };
    #expect_error(error.before_definition, verify(&f)) catch |err| return err;
    vs[out].op.numeric.args = &.{ x, pow, n };
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[out].op.numeric.args = &.{ x, pow, x };
    vs[pow].op.numeric.args = &.{ x, bits };
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[pow].op.numeric.args = &.{ x, n };
    vs[bits].ty = signed;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[bits].ty = count;
    vs[swapped].op.numeric.args = &.{b};
    vs[swapped].ty = byte;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[swapped].op.numeric = .{ .op = .sqrt, .args = &.{b} };
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[swapped].op.numeric = .{ .op = .trap, .args = &.{} };
    #expect_error(error.arity, verify(&f)) catch |err| return err;
}

test "BIR：浮点位宽、运算和转换必须与声明类型一致" {
    var arena = mem.Arena.init(testing.allocator());
    var tt = TypeTable.init(testing.allocator());
    const result = check_floating(arena.allocator(), &tt);
    tt.deinit();
    arena.deinit();
    return result;
}

fn check_floating(a: mem.Allocator, tt: *TypeTable) anyerror!void {
    const t = tt.f32_t();
    const i = tt.int_t(32, true, false);
    var f = Function{ .a, .name = "float", .args = &.{t}, .ret = i };
    const entry = f.block();
    const arg = f.put(entry, t, .{}, .param);
    const lit = f.put(entry, t, .{}, .{ .float_bits = 0x80000000 });
    const sum = f.put(entry, t, .{}, .{ .binary = .{ .op = .add, .lhs = arg, .rhs = lit } });
    const output = f.put(entry, i, .{}, .{ .float_to_int_sat = sum });
    f.finish(entry, .{}, .{ .ret = output });
    _ = verify(&f) catch |err| return err;
    f.values.items[lit].op.float_bits = 0x100000000;
    #expect_error(error.range, verify(&f)) catch |err| return err;
    f.values.items[lit].op.float_bits = 0;
    f.values.items[sum].op.binary.op = .add_wrap;
    #expect_error(error.type, verify(&f)) catch |err| return err;
    f.values.items[sum].op.binary.op = .add;
    f.values.items[sum].op.binary.checked = true;
    f.values.items[sum].ty = tt.optional(t);
    #expect_error(error.type, verify(&f)) catch |err| return err;
    f.values.items[sum].ty = t;
    f.values.items[sum].op = .{ .unary = .{ .op = .bnot, .operand = arg } };
    #expect_error(error.type, verify(&f)) catch |err| return err;
    f.values.items[sum].op = .{ .float_resize = arg };
    #expect_error(error.type, verify(&f)) catch |err| return err;
    f.values.items[sum].op = .{ .int_to_float = arg };
    #expect_error(error.type, verify(&f)) catch |err| return err;
    f.values.items[sum].op = .{ .float_resize = arg };
    f.values.items[sum].ty = tt.float_t(.f64);
    _ = verify(&f) catch |err| return err;
    f.values.items[output].op = .{ .bit_cast = sum };
    #expect_error(error.type, verify(&f)) catch |err| return err;
    f.values.items[output].op = .{ .bit_cast = arg };
    _ = verify(&f) catch |err| return err;
}

test "BIR：栈槽不能充当普通值，嵌套数组不能越过只读和易变约束" {
    var arena = mem.Arena.init(testing.allocator());
    var tt = TypeTable.init(testing.allocator());
    const run_checks: Fn() anyerror!void = || => {
        const t = tt.u8_t();
        const row = tt.array(t, 2);
        const matrix = tt.array(row, 1);
        const vol = tt.pointer_of(.{ .elem = matrix, .many = false, .zero_end = false, .is_const = false, .is_volatile = true });
        var f = Function{ .a = arena.allocator(), .name = "array", .args = &.{ t, vol }, .ret = t };
        const bb = f.block();
        const n = f.put(bb, t, .{}, .param);
        const src = f.put(bb, vol, .{}, .param);
        const i = f.put(bb, tt.usize_t(), .{}, .{ .int = 0 });
        const values = [_]Id{ n, n };
        const elems = f.put(bb, row, .{}, .{ .array = &values });
        const grid = f.put(bb, matrix, .{}, .{ .array = &.{elems} });
        var local = hir.Local{ .name = "m", .span = .{}, .ty = matrix, .align = 32, .is_mut = true };
        const slot = f.put(bb, matrix, .{}, .{ .slot = .{ .local = &local, .init = grid } });
        const addr = f.put(bb, matrix, .{}, .{ .address = .{ .base = .{ .slot = slot } } });
        const line = f.put(bb, row, .{}, .{ .address = .{ .base = .{ .array = addr }, .index = i } });
        const cell = f.put(bb, t, .{}, .{ .address = .{ .base = .{ .array = line }, .index = i } });
        const ptr = f.put(bb, tt.pointer(t, false, false, false), .{}, .{ .ref = cell });
        const view = f.put(bb, tt.slice(t, false), .{}, .{ .array_view = line });
        const result = f.put(bb, t, .{}, .{ .load = cell });
        const size = f.put(bb, tt.usize_t(), .{}, .{ .array_len = line });
        const item = f.put(bb, t, .{}, .{ .array_item = .{ .base = elems, .index = i, .checked = true } });
        f.finish(bb, .{}, .{ .ret = result });
        _ = verify(&f) catch |err| return err;
        const vs = f.values.items;
        vs[item].op.array_item.index = n;
        #expect_error(error.index, verify(&f)) catch |err| return err;
        vs[item].op.array_item.index = i;
        vs[item].op.array_item.base = addr;
        #expect_error(error.operand, verify(&f)) catch |err| return err;
        vs[item].op.array_item.base = grid;
        #expect_error(error.type, verify(&f)) catch |err| return err;
        vs[item].op.array_item.base = elems;
        vs[size].op.array_len = elems;
        _ = verify(&f) catch |err| return err;
        vs[size].op.array_len = slot;
        #expect_error(error.operand, verify(&f)) catch |err| return err;
        vs[size].op.array_len = cell;
        #expect_error(error.type, verify(&f)) catch |err| return err;
        vs[size].op.array_len = view;
        #expect_error(error.type, verify(&f)) catch |err| return err;
        vs[size].op.array_len = line;
        vs[size].ty = t;
        #expect_error(error.type, verify(&f)) catch |err| return err;
        vs[size].ty = tt.usize_t();
        local.align = 3;
        #expect_error(error.alignment, verify(&f)) catch |err| return err;
        local.align = 32;
        local.is_param = true;
        #expect_error(error.parameter, verify(&f)) catch |err| return err;
        local.is_param = false;
        vs[slot].op.slot.init = elems;
        #expect_error(error.type, verify(&f)) catch |err| return err;
        vs[slot].op.slot.init = grid;
        vs[elems].op.array = values[0..1];
        #expect_error(error.arity, verify(&f)) catch |err| return err;
        vs[elems].op.array = &values;
        vs[addr].op.address.base.slot = grid;
        #expect_error(error.address, verify(&f)) catch |err| return err;
        vs[addr].op.address.base.slot = slot;
        vs[line].op.address.index = n;
        #expect_error(error.index, verify(&f)) catch |err| return err;
        vs[line].op.address.index = i;
        f.finish(bb, .{}, .{ .ret = slot });
        #expect_error(error.operand, verify(&f)) catch |err| return err;
        f.finish(bb, .{}, .{ .ret = result });
        local.is_mut = false;
        #expect_error(error.read_only, verify(&f)) catch |err| return err;
        vs[ptr].ty = tt.pointer(t, true, false, false);
        #expect_error(error.read_only, verify(&f)) catch |err| return err;
        vs[view].ty = tt.slice(t, true);
        _ = verify(&f) catch |err| return err;
        vs[addr].op.address.base = .{ .value = src };
        #expect_error(error.type, verify(&f)) catch |err| return err;
        vs[ptr].ty = tt.pointer_of(.{ .elem = t, .many = false, .zero_end = false, .is_const = true, .is_volatile = true });
        #expect_error(error.type, verify(&f)) catch |err| return err;
    };
    const result_value = run_checks();
    tt.deinit();
    arena.deinit();
    return result_value;
}

test "BIR：聚合构造、标签和投影必须符合声明，空分支没有载荷" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    var tt = TypeTable.init(a);
    const run_checks: Fn() anyerror!void = || => {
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
        _ = verify(&f) catch |cause| return cause;
        const vs = f.values.items;
        vs[result].op.field.index = 2;
        #expect_error(error.field, verify(&f)) catch |cause| return cause;
        vs[result].op.field.index = 1;
        vs[payload].op.project.index = 2;
        #expect_error(error.variant, verify(&f)) catch |cause| return cause;
        vs[payload].op.project.index = 1;
        #expect_error(error.type, verify(&f)) catch |cause| return cause;
        vs[payload].op.project.index = 0;
        vs[tag].op.tag = rec;
        #expect_error(error.type, verify(&f)) catch |cause| return cause;
        vs[tag].op.tag = value;
        vs[value].op.variant.index = 1;
        #expect_error(error.type, verify(&f)) catch |cause| return cause;
        vs[value].op.variant.value = null;
        _ = verify(&f) catch |cause| return cause;
        vs[value].op.variant.index = 0;
        #expect_error(error.type, verify(&f)) catch |cause| return cause;
        vs[value].op.variant.value = rec;
        vs[rec].op.record = fields[0..1];
        #expect_error(error.arity, verify(&f)) catch |cause| return cause;
    };
    const result_value = run_checks();
    tt.deinit();
    arena.deinit();
    return result_value;
}

test "BIR：循环回边在前驱末尾取值，拒绝漏传、跨分支使用、同块自引用和错误出口" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    var tt = TypeTable.init(a);
    const run_checks: Fn() anyerror!void = || => {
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
        const order = verify(&f) catch |cause| return cause;
        #expect(order.len == 4 and order[0] == entry and order[1] == head) catch |cause| return cause;

        f.finish(exit, .{}, .{ .ret = next });
        #expect_error(error.dominance, verify(&f)) catch |cause| return cause;
        f.finish(exit, .{}, .{ .ret = cond });
        #expect_error(error.return_type, verify(&f)) catch |cause| return cause;
        f.finish(exit, .{}, .open);
        #expect_error(error.unterminated, verify(&f)) catch |cause| return cause;
        f.finish(exit, .{}, .{ .ret = i });
        f.values.items[next].op.binary.rhs = next;
        #expect_error(error.before_definition, verify(&f)) catch |cause| return cause;
        f.values.items[next].op.binary.rhs = one;
        f.values.items[one].ty = tt.int_t(32, false, false);
        #expect_error(error.type, verify(&f)) catch |cause| return cause;
        f.values.items[one].ty = t;
        f.blocks.items[head].end.branch.cond = i;
        #expect_error(error.condition, verify(&f)) catch |cause| return cause;
        f.blocks.items[head].end.branch.cond = cond;
        f.finish(body, .{}, .{ .jump = .{ .target = head } });
        #expect_error(error.arity, verify(&f)) catch |cause| return cause;
        f.finish(body, .{}, .{ .jump = .{ .target = head, .args = &.{cond} } });
        #expect_error(error.argument_type, verify(&f)) catch |cause| return cause;
        f.finish(body, .{}, .{ .jump = .{ .target = entry } });
        #expect_error(error.target, verify(&f)) catch |cause| return cause;
        f.finish(body, .{}, .{ .jump = .{ .target = head, .args = &.{next} } });
        const dead = f.block();
        f.finish(dead, .{}, .{ .ret = zero });
        #expect_error(error.unreachable_block, verify(&f)) catch |cause| return cause;
    };
    const result = run_checks();
    tt.deinit();
    arena.deinit();
    return result;
}

test "BIR：128 位整数按完整位宽验常量，宽原子和超宽枚举仍回退" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    var tt = TypeTable.init(a);
    const run_checks: Fn() anyerror!void = || => {
        #expect(ir.passable(tt.int_t(max_int_bits, false, false))) catch |cause| return cause;
        #expect(!ir.passable(tt.int_t(max_int_bits + 1, true, false))) catch |cause| return cause;
        const too_wide = tt.new_enum();
        too_wide.data.enum_.tag = tt.int_t(129, false, false);
        #expect(!ir.passable(too_wide)) catch |cause| return cause;
        for signed in ([_]bool{ false, true }) {
            const t = tt.int_t(128, signed, false);
            const tag = tt.new_enum();
            tag.data.enum_.tag = t;
            #expect(ir.passable(t) and !ir.atomic_type(t)) catch |cause| return cause;
            #expect(ir.passable(tag) and !ir.atomic_type(tag)) catch |cause| return cause;
            const shift: u9 = if (signed) 127 else 128;
            const limit = (1 as i512) << shift;
            const min = if (signed) -limit else 0;
            var f = Function{ .a = arena.allocator(), .name = "wide", .args = &.{}, .ret = t };
            const entry = f.block();
            const lit = f.put(entry, t, .{}, .{ .int = limit - 1 });
            f.finish(entry, .{}, .{ .ret = lit });
            _ = verify(&f) catch |cause| return cause;
            f.values.items[lit].op.int = min;
            _ = verify(&f) catch |cause| return cause;
            f.values.items[lit].op.int = limit;
            #expect_error(error.range, verify(&f)) catch |cause| return cause;
            f.values.items[lit].op.int = min - 1;
            #expect_error(error.range, verify(&f)) catch |cause| return cause;
        }
    };
    const result = run_checks();
    tt.deinit();
    arena.deinit();
    return result;
}

test "BIR：检查加法必须保留可选结果及符号，拒绝越界常量、错误编号和重复定义" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    var tt = TypeTable.init(a);
    const run_checks: Fn() anyerror!void = || => {
        const t = tt.int_t(8, true, false);
        var f = Function{ .a = arena.allocator(), .name = "sum", .args = &.{t}, .ret = tt.optional(t) };
        const entry = f.block();
        const arg = f.put(entry, t, .{}, .param);
        const lit = f.put(entry, t, .{}, .{ .int = -128 });
        const sum = f.put(entry, f.ret, .{}, .{ .binary = .{ .op = .add, .checked = true, .lhs = arg, .rhs = lit } });
        f.finish(entry, .{}, .{ .ret = sum });
        _ = verify(&f) catch |cause| return cause;
        f.values.items[sum].ty = t;
        #expect_error(error.type, verify(&f)) catch |cause| return cause;
        f.values.items[sum].ty = f.ret;
        f.values.items[sum].op.binary.op = .add_wrap;
        #expect_error(error.type, verify(&f)) catch |cause| return cause;
        f.values.items[sum].op.binary.op = .add;
        f.values.items[lit].op.int = 128;
        #expect_error(error.range, verify(&f)) catch |cause| return cause;
        f.values.items[lit].op.int = 127;
        f.values.items[sum].op.binary.lhs = 100;
        #expect_error(error.operand, verify(&f)) catch |cause| return cause;
        f.values.items[sum].op.binary.lhs = arg;
        f.values.items[arg].ty = tt.int_t(8, false, false);
        #expect_error(error.signature, verify(&f)) catch |cause| return cause;
        f.blocks.items[entry].body.push(f.a, sum).!;
        #expect_error(error.definition, verify(&f)) catch |cause| return cause;
    };
    const result = run_checks();
    tt.deinit();
    arena.deinit();
    return result;
}

import ..syntax.ast;

test "BIR：展开作用域按父层排序，拒绝缺失的调用点和无效函数" {
    var arena = mem.Arena.init(testing.allocator());
    var tt = TypeTable.init(testing.allocator());
    const result = check_inline_scopes(arena.allocator(), &tt);
    tt.deinit();
    arena.deinit();
    return result;
}

fn check_inline_scopes(a: mem.Allocator, tt: *TypeTable) anyerror!void {
    var decl = ast.FnDecl{ .name = "emit", .name_span = .{} };
    var inl = hir.Function{ .decl = &decl, .display = "emit", .symbol = "emit", .unit = 2, .ty = tt.function(&.{}, tt.void_t) };
    var f = Function{ .a, .name = "caller", .args = &.{}, .ret = tt.void_t };
    const bb = f.block();
    f.enter(.{ .unit = 1, .begin = 1, .end = 6 }, &inl);
    f.enter(.{ .unit = 2, .begin = 7, .end = 10 });
    f.finish(bb, .{}, .ret_void);
    _ = verify(&f) catch |err| return err;
    const first = &f.scopes.items[0];
    first.parent = 1;
    #expect_error(error.scope, verify(&f)) catch |err| return err;
    first.parent = 0;
    first.span.unit = no_unit;
    #expect_error(error.inline_site, verify(&f)) catch |err| return err;
    first.span.unit = 1;
    inl.ty = null;
    #expect_error(error.inline_callee, verify(&f)) catch |err| return err;
}

test "BIR：接口表、方法接收者和闭包上下文必须与签名匹配" {
    var arena = mem.Arena.init(testing.allocator());
    var tt = TypeTable.init(testing.allocator());
    const result = check_dynamic(arena.allocator(), &tt);
    tt.deinit();
    arena.deinit();
    return result;
}

fn check_dynamic(a: mem.Allocator, tt: *TypeTable) anyerror!void {
    const t = tt.int_t(32, false, false);
    const ctx = tt.pointer(t, false, false, false);
    const erased = tt.pointer(tt.u8_t(), false, false, false);
    const sig = tt.function(&.{ erased, t }, t);
    const cb = tt.closure(tt.function(&.{t}, t));
    const iface = tt.new_interface();
    var decl = ast.FnDecl{ .name = "add", .name_span = .{} };
    var impl = hir.Function{ .decl = &decl, .display = "Adder.add", .symbol = "Adder.add", .unit = 0, .ty = tt.function(&.{ ctx, t }, t) };
    iface.data.interface_.methods.push(a, .{ .name = "add", .decl = &decl, .slot_sig = sig }).!;
    var f = Function{ .a, .name = "dynamic", .args = &.{ ctx, t }, .ret = t };
    const entry = f.block();
    const ptr = f.put(entry, ctx, .{}, .param);
    const arg = f.put(entry, t, .{}, .param);
    const recv = f.put(entry, iface, .{}, .{ .iface = .{ .context = ptr, .table = "I.for(Adder)", .slots = &.{&impl} } });
    const first = f.put(entry, t, .{}, .{ .call = .{ .target = .{ .method = .{ .receiver = recv, .slot = 0 } }, .sig, .args = &.{arg} } });
    const bound = f.put(entry, cb, .{}, .{ .closure = .{ .func = &impl, .context = ptr } });
    const last = f.put(entry, t, .{}, .{ .call = .{ .target = .{ .closure = bound }, .sig, .args = &.{first} } });
    f.finish(entry, .{}, .{ .ret = last });
    _ = verify(&f) catch |err| return err;
    const slots = &f.values.items[recv].op.iface;
    slots.slots = &.{null};
    #expect_error(error.slot, verify(&f)) catch |err| return err;
    slots.slots = &.{&impl};
    slots.context = arg;
    #expect_error(error.context, verify(&f)) catch |err| return err;
    slots.context = ptr;
    const method = &f.values.items[first].op.call;
    method.target.method.slot = 1;
    #expect_error(error.slot, verify(&f)) catch |err| return err;
    method.target.method.slot = 0;
    method.target.method.receiver = ptr;
    #expect_error(error.interface_value, verify(&f)) catch |err| return err;
    method.target.method.receiver = recv;
    method.sig = tt.function(&.{erased}, t);
    #expect_error(error.signature, verify(&f)) catch |err| return err;
    method.sig = sig;
    f.values.items[bound].op.closure.context = null;
    #expect_error(error.context, verify(&f)) catch |err| return err;
    f.values.items[bound].op.closure.context = last;
    #expect_error(error.before_definition, verify(&f)) catch |err| return err;
    f.values.items[bound].op.closure.context = arg;
    #expect_error(error.context, verify(&f)) catch |err| return err;
    f.values.items[bound].op.closure.context = ptr;
    f.values.items[last].op.call.sig = tt.function(&.{ erased, ctx }, t);
    #expect_error(error.signature, verify(&f)) catch |err| return err;
}

test "BIR：回调的函数指针和实参都要受定义支配，签名、个数、符号和返回值必须相符" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    var tt = TypeTable.init(a);
    const run_checks: Fn() anyerror!void = || => {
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
        _ = verify(&f) catch |cause| return cause;
        const call = &f.values.items[id].op.call;
        call.args = &.{};
        #expect_error(error.arity, verify(&f)) catch |cause| return cause;
        call.args = &.{other};
        #expect_error(error.argument_type, verify(&f)) catch |cause| return cause;
        call.args = &.{id};
        #expect_error(error.before_definition, verify(&f)) catch |cause| return cause;
        call.args = &.{arg};
        call.target.indirect = id;
        #expect_error(error.before_definition, verify(&f)) catch |cause| return cause;
        call.target.indirect = arg;
        #expect_error(error.callback, verify(&f)) catch |cause| return cause;
        call.target.indirect = cb;
        call.sig = tt.function(&.{u}, t);
        #expect_error(error.signature, verify(&f)) catch |cause| return cause;
        call.sig = sig;
        // 参数正确也不能用有返回值的调用结束基本块。
        f.finish(entry, .{}, .{ .call_exit = call.* });
        #expect_error(error.return_type, verify(&f)) catch |cause| return cause;
        f.finish(entry, .{}, .{ .ret = id });
        f.values.items[id].ty = u;
        #expect_error(error.return_type, verify(&f)) catch |cause| return cause;
    };
    const result = run_checks();
    tt.deinit();
    arena.deinit();
    return result;
}

test "BIR：切片地址必须受类型和读写权限约束，地址和写入本身不能充当数据" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    var tt = TypeTable.init(a);
    const run_checks: Fn() anyerror!void = || => {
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
        _ = verify(&f) catch |cause| return cause;
        const loc = &f.values.items[addr].op.address;
        const store = &f.values.items[write].op.store;
        loc.base = .{ .value = frozen };
        #expect_error(error.read_only, verify(&f)) catch |cause| return cause;
        loc.base = .{ .value = items };
        loc.index = value;
        #expect_error(error.index, verify(&f)) catch |cause| return cause;
        loc.index = null;
        #expect_error(error.address, verify(&f)) catch |cause| return cause;
        loc.index = i;
        loc.fields = &.{0};
        #expect_error(error.field, verify(&f)) catch |cause| return cause;
        loc.fields = &.{};
        store.address = value;
        #expect_error(error.address, verify(&f)) catch |cause| return cause;
        store.address = addr;
        store.value = addr;
        #expect_error(error.operand, verify(&f)) catch |cause| return cause;
        store.value = i;
        #expect_error(error.type, verify(&f)) catch |cause| return cause;
        store.value = value;
        f.finish(bb, .{}, .{ .ret = write });
        #expect_error(error.operand, verify(&f)) catch |cause| return cause;
        f.finish(bb, .{}, .ret_void);
        f.ret = t;
        #expect_error(error.return_type, verify(&f)) catch |cause| return cause;
    };
    const result = run_checks();
    tt.deinit();
    arena.deinit();
    return result;
}

test "BIR：嵌套载荷的访问限定、零结尾、错误集和状态不能混用" {
    var arena = mem.Arena.init(testing.allocator());
    var tt = TypeTable.init(testing.allocator());
    const result = check_payloads(arena.allocator(), &tt);
    tt.deinit();
    arena.deinit();
    return result;
}

fn check_payloads(a: mem.Allocator, tt: *TypeTable) anyerror!void {
    const bytes = tt.slice(tt.u8_t(), false);
    const text = tt.slice(tt.u8_t(), true);
    const opt = tt.optional(bytes);
    const problem = tt.new_error_set(&.{"missing"}, "ReadError");
    const local = tt.error_union(problem, bytes);
    const broad = tt.error_union(tt.any_error(), text);
    const base = tt.pointer_of(.{ .elem = opt, .many = false, .zero_end = false, .is_const = true, .is_volatile = true });
    const ref = tt.pointer_of(.{ .elem = bytes, .many = false, .zero_end = false, .is_const = true, .is_volatile = true });
    var f = Function{ .a, .name = "payloads", .args = &.{ base, opt, problem }, .ret = broad };
    const bb = f.block();
    const p = f.put(bb, base, .{}, .param);
    const arg = f.put(bb, opt, .{}, .param);
    const code = f.put(bb, problem, .{}, .param);
    const addr = f.put(bb, opt, .{}, .{ .address = .{ .base = .{ .value = p } } });
    const has = f.put(bb, tt.bool_t, .{}, .{ .has_at = addr });
    const part = f.put(bb, bytes, .{}, .{ .address = .{ .base = .{ .optional = addr } } });
    const ptr = f.put(bb, ref, .{}, .{ .ref = part });
    const frozen = f.put(bb, tt.optional(text), .{}, .{ .freeze = arg });
    const data = f.put(bb, text, .{}, .{ .unwrap = .{ .value = frozen, .checked = true } });
    const z = f.put(bb, tt.slice_z(tt.u8_t(), true, true), .{}, .{ .assume_zero_end = data });
    const failed = f.put(bb, local, .{}, .{ .failure = code });
    const result = f.put(bb, broad, .{}, .{ .widen_error = failed });
    f.finish(bb, .{}, .{ .ret = result });
    _ = verify(&f) catch |err| return err;
    const vs = f.values.items;
    vs[has].op.has_at = arg;
    #expect_error(error.address, verify(&f)) catch |err| return err;
    vs[has].op.has_at = addr;
    vs[part].op.address.index = code;
    #expect_error(error.address, verify(&f)) catch |err| return err;
    vs[part].op.address.index = null;
    vs[ptr].ty = tt.pointer(bytes, false, false, false);
    #expect_error(error.read_only, verify(&f)) catch |err| return err;
    vs[ptr].ty = tt.pointer(bytes, true, false, false);
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[ptr].ty = ref;
    vs[z].op = .{ .freeze = data };
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[z].op = .{ .assume_zero_end = data };
    vs[z].ty = tt.slice_z(tt.u8_t(), false, true);
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[z].ty = tt.slice_z(tt.u8_t(), true, true);
    vs[failed].op = .{ .success = data };
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[failed].op = .{ .failure = code };
    vs[result].ty = tt.error_union(tt.new_error_set(&.{"other"}, "Other"), text);
    #expect_error(error.type, verify(&f)) catch |err| return err;
    vs[result].ty = tt.error_union(tt.any_error(), tt.u8_t());
    #expect_error(error.type, verify(&f)) catch |err| return err;
}

test "BIR：子切片不能恢复写权限，错误联合不能当可选值解包" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    var tt = TypeTable.init(a);
    const run_checks: Fn() anyerror!void = || => {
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
        _ = verify(&f) catch |cause| return cause;
        f.values.items[sub].ty = tt.slice(t, false);
        #expect_error(error.type, verify(&f)) catch |cause| return cause;
        f.values.items[sub].ty = list;
        f.values.items[load].op = .{ .unwrap = .{ .value = result, .checked = true } };
        #expect_error(error.type, verify(&f)) catch |cause| return cause;
    };
    const result_value = run_checks();
    tt.deinit();
    arena.deinit();
    return result_value;
}

test "BIR：全局地址不能跨过只读限制，字符串常量不能当成可写切片" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    var tt = TypeTable.init(a);
    const run_checks: Fn() anyerror!void = || => {
        const t = tt.int_t(8, false, false);
        const ptr = tt.pointer(t, false, false, false);
        var g = hir.Global{ .name = "byte", .symbol = "test.byte", .unit = 0, .span = .{}, .ty = t, .is_mut = true, .is_threadlocal = true };
        var f = Function{ .a = arena.allocator(), .name = "get", .args = &.{}, .ret = ptr };
        const bb = f.block();
        const addr = f.put(bb, t, .{}, .{ .address = .{ .base = .{ .global = &g } } });
        const p = f.put(bb, ptr, .{}, .{ .ref = addr });
        f.finish(bb, .{}, .{ .ret = p });
        _ = verify(&f) catch |cause| return cause;
        g.is_mut = false;
        #expect_error(error.read_only, verify(&f)) catch |cause| return cause;
        g.ty = tt.bool_t;
        #expect_error(error.type, verify(&f)) catch |cause| return cause;
        g.ty = t;
        g.is_mut = true;
        g.shared = true;
        #expect_error(error.address, verify(&f)) catch |cause| return cause;
        g.shared = false;
        const bytes = f.put(bb, tt.slice(t, false), .{}, .{ .bytes = "abc" });
        #expect_error(error.type, verify(&f)) catch |cause| return cause;
        f.values.items[bytes].ty = tt.slice(t, true);
        _ = verify(&f) catch |cause| return cause;
    };
    const result = run_checks();
    tt.deinit();
    arena.deinit();
    return result;
}

test "BIR：位数和指数允许更宽的无符号数，普通运算保持两边类型一致" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    var tt = TypeTable.init(a);
    const run_checks: Fn() anyerror!void = || => {
        const t = tt.int_t(7, true, false);
        const u = tt.int_t(32, false, false);
        var f = Function{ .a = arena.allocator(), .name = "shift", .args = &.{ t, u }, .ret = t };
        const entry = f.block();
        const x = f.put(entry, t, .{}, .param);
        const amount = f.put(entry, u, .{}, .param);
        const out = f.put(entry, t, .{}, .{ .binary = .{ .op = .shl, .lhs = x, .rhs = amount } });
        f.finish(entry, .{}, .{ .ret = out });
        const bin = &f.values.items[out].op.binary;
        for op in ([_]hir.BinOp{ .shl, .shr, .shl_sat, .pow }) {
            bin.op = op;
            bin.rhs = amount;
            _ = verify(&f) catch |cause| return cause;
            bin.rhs = x;
            #expect_error(error.type, verify(&f)) catch |cause| return cause;
        }
        bin.op = .mul;
        _ = verify(&f) catch |cause| return cause;
        bin.rhs = amount;
        #expect_error(error.type, verify(&f)) catch |cause| return cause;
        f.values.items[out].op = .{ .unary = .{ .op = .not, .operand = x } };
        #expect_error(error.type, verify(&f)) catch |cause| return cause;
    };
    const result = run_checks();
    tt.deinit();
    arena.deinit();
    return result;
}

test "BIR：循环长度、可选指针比较和终止消息都要检查类型和定义顺序" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    var tt = TypeTable.init(a);
    const run_checks: Fn() anyerror!void = || => {
        const size = tt.usize_t();
        const ptr = tt.optional(tt.pointer(tt.u8_t(), true, false, false));
        const bytes = tt.slice(tt.u8_t(), true);
        var f = Function{ .a = arena.allocator(), .name = "guards", .args = &.{ size, ptr, bytes }, .ret = tt.void_t };
        const bb = f.block();
        const n = f.put(bb, size, .{}, .param);
        const p = f.put(bb, ptr, .{}, .param);
        const message = f.put(bb, bytes, .{}, .param);
        const guard = f.put(bb, tt.void_t, .{}, .{ .same_len = .{ .first = n, .other = n } });
        const later = f.put(bb, size, .{}, .{ .len = message });
        const eq = f.put(bb, tt.bool_t, .{}, .{ .cmp = .{ .op = .eq, .lhs = p, .rhs = p } });
        f.finish(bb, .{}, .{ .panic = message });
        _ = verify(&f) catch |cause| return cause;
        f.values.items[guard].op.same_len.other = p;
        #expect_error(error.type, verify(&f)) catch |cause| return cause;
        f.values.items[guard].op.same_len.other = later;
        #expect_error(error.before_definition, verify(&f)) catch |cause| return cause;
        f.values.items[guard].op.same_len.other = n;
        f.values.items[eq].op.cmp.op = .lt;
        #expect_error(error.type, verify(&f)) catch |cause| return cause;
        f.values.items[eq].op.cmp.op = .ne;
        f.finish(bb, .{}, .{ .panic = n });
        #expect_error(error.type, verify(&f)) catch |cause| return cause;
        f.finish(bb, .{}, .trap);
        _ = verify(&f) catch |cause| return cause;
    };
    const result = run_checks();
    tt.deinit();
    arena.deinit();
    return result;
}

test "BIR：多路分派拒绝越界、重叠、遗漏和错误分支入口" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    var tt = TypeTable.init(a);
    const run_checks: Fn() anyerror!void = || => {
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
        _ = verify(&f) catch |cause| return cause;
        cases[0].values = &.{64};
        #expect_error(error.overlap, verify(&f)) catch |cause| return cause;
        cases[0].values = &.{-1};
        #expect_error(error.range, verify(&f)) catch |cause| return cause;
        cases[0].values = &.{};
        #expect_error(error.incomplete, verify(&f)) catch |cause| return cause;
        cases[0].values = &.{0};
        cases[1].ranges = &.{.{ .lo = 65, .hi = 64 }};
        #expect_error(error.range, verify(&f)) catch |cause| return cause;
        cases[1].ranges = &.{.{ .lo = 64, .hi = 255 }};
        cases[1].target = 100;
        #expect_error(error.target, verify(&f)) catch |cause| return cause;
        cases[1].target = right;
        _ = f.put(right, t, .{}, .param);
        #expect_error(error.arity, verify(&f)) catch |cause| return cause;
    };
    const result = run_checks();
    tt.deinit();
    arena.deinit();
    return result;
}

test "BIR：错误集合按名字判重，枚举按实际标签穷尽，拒绝混用" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    var tt = TypeTable.init(a);
    const run_checks: Fn() anyerror!void = || => {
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
        _ = verify(&f) catch |cause| return cause;
        cases[0].errors = &.{ "one", "one" };
        #expect_error(error.overlap, verify(&f)) catch |cause| return cause;
        cases[0].errors = &.{"one"};
        #expect_error(error.incomplete, verify(&f)) catch |cause| return cause;
        cases[0].errors = &.{"absent"};
        #expect_error(error.error_name, verify(&f)) catch |cause| return cause;
        f.blocks.items[entry].end.switch_.subject = key;
        #expect_error(error.type, verify(&f)) catch |cause| return cause;
        cases[0] = .{ .target = branch, .values = &.{ -1, 511 } };
        _ = verify(&f) catch |cause| return cause;
        cases[0].values = &.{-1};
        #expect_error(error.incomplete, verify(&f)) catch |cause| return cause;
        cases[0].values = &.{ -1, 255 };
        #expect_error(error.range, verify(&f)) catch |cause| return cause;
        tag.data.enum_.tag = tt.int_t(128, true, false);
        // 低位相同的非成员不能冒充 511。两个实际标签仅在高位不同时仍需分别覆盖。
        cases[0].values = &.{ -1, 0x100000000000001ff };
        #expect_error(error.range, verify(&f)) catch |cause| return cause;
        tag.data.enum_.members.items[1].value = 0xffffffffffffffff;
        cases[0].values = &.{-1};
        #expect_error(error.incomplete, verify(&f)) catch |cause| return cause;
        cases[0].values = &.{ -1, 0xffffffffffffffff };
        _ = verify(&f) catch |cause| return cause;
        tag.data.enum_.flags = true;
        #expect_error(error.switch_key, verify(&f)) catch |cause| return cause;
    };
    const result = run_checks();
    tt.deinit();
    arena.deinit();
    return result;
}

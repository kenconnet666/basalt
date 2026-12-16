// 先在独立 arena 里完整转换一个函数，成功后才允许后端写指令。
// 暂不支持的语言结构放弃整个函数；不在同一函数里拼接两套局部变量语义。
import std.core.mem;
import std.core.collections.{List};
import ..sema.hir;
import ..sema.types.{Type, TypeTable, float_bits};
import ..sema.checker.{Span};
import .ir;
import .ir.{Id};

// 检查器给 switch 表达式建的隐藏结果在各分支赋值。未赋值时不能生成可读的 SSA 值。
const unbound: Id = ~(0 as Id);
const Exit = struct {
    block: Id,
    values: []Id,
    result: ?Id = null,
    short: ?bool = null, // 短路时直接使用原条件分支的边
};
// 跳转按 HIR 已解析的目标收集。快照只保留目标可见的绑定，不能把内层临时量带给外层。
const Loop = struct {
    cleanup_start: usize,
    target: *hir.While,
    count: usize,
    breaks: List(Exit) = .{},
    continues: List(Exit) = .{},
    in_step: bool = false,
    captures: List(Binding) = .{},
    capture_scope: Id = 0,
};
// 每次离开作用域时才降低清理体。记录声明位置的词法范围，变量值取退出时的 SSA 绑定。
const Cleanup = struct { action: *hir.Stmt, on_error: bool, scope: Id };
const Binding = struct { local: *hir.Local, id: Id };
const Builder = struct {
    f: *ir.Function,
    bb: Id,
    types: *const TypeTable,
    checks: bool,
    cleanups: List(Cleanup) = .{},
    locals: List(Binding) = .{},
    loops: List(Loop) = .{},

    fn find(self: *Builder, l: *hir.Local) anyerror!*Binding {
        for *b in self.locals.items { if (b.local == l) return b; }
        return error.local;
    }

    fn arguments(self: *Builder, args: []*hir.Expr, aggregate: bool = false) anyerror![]Id {
        const ids = mem.alloc(self.f.a, Id, args.len).!;
        for x, i in args, [0..) {
            // 整块未初始化的字段不用先分配一个同样大的临时值。
            if (aggregate and x.data == .undef and x.ty.data != .void_) {
                if (!ir.passable(x.ty)) return error.type;
                ids[i] = self.emit_op(x, .uninitialized);
                continue;
            }
            const id = self.expr(x) catch |cause| return cause;
            // void 字段的初值也可能调用函数。先保留副作用，构造时只交出占位符。
            if (aggregate and x.ty.data == .void_ and self.f.values.items[id].op != .unit) {
                ids[i] = self.f.put(self.bb, x.ty, x.span, .unit);
            } else ids[i] = id;
        }
        return ids;
    }

    // 表达式的值与被改写的外层局部量共同合流。每支只看见条件求值后的绑定。
    fn choose(self: *Builder, x: *hir.Expr, test: *hir.Expr, yes: ?*hir.Expr, no: ?*hir.Expr) anyerror!Id {
        if (!ir.passable(x.ty)) return error.condition_type;
        const cond = self.expr(test) catch |cause| return cause;
        const origin = self.bb;
        const before = self.snapshot();
        const join = self.f.block();
        const left = if (yes != null) self.f.block() else join;
        const right = if (no != null) self.f.block() else join;
        self.f.finish(origin, test.span, .{ .branch = .{ .cond, .yes = .{ .target = left }, .no = .{ .target = right } } });
        var exits: [2]Exit = undefined;
        var count: usize = 0;
        for side, i in ([_]?*hir.Expr{ yes, no }), [0..) {
            if (side) |expr| {
                self.restore(before);
                self.bb = if (i == 0) left else right;
                const result = (self.evaluate(expr) catch |cause| return cause) orelse continue;
                exits[count] = .{ .block = self.bb, .values = self.snapshot(), .result };
            } else {
                exits[count] = .{ .block = origin, .values = before, .result = cond, .short = i == 0 };
            }
            count += 1;
        }
        if (count == 0) return error.terminating_expression;
        const result = self.f.put(join, x.ty, x.span, .param);
        self.merge(exits[0..count], x.span, join) catch |cause| return cause;
        return result;
    }

    // 沿字段和可选载荷回到存储根。纯 SSA 的临时值不能借用其地址。
    fn stored(x: *hir.Expr) bool {
        return switch (x.data) {
            .local => |l| l.needs_storage,
            .global, .deref => true,
            .index => |ix| ix.base.ty.data != .array or stored(ix.base),
            .field => |f| stored(f.base),
            .opt_value => |o| o.opt.ty.data.optional.data != .pointer and stored(o.opt),
            else => false,
        };
    }

    fn emit_address(self: *Builder, x: *hir.Expr, span: Span, loc: ir.Address) Id {
        return self.f.put(self.bb, x.ty, span, .{ .address = loc });
    }

    fn address(self: *Builder, x: *hir.Expr, for_ref: bool = false) anyerror!Id {
        // Thread(void) 仍保存结果字段的地址。只取址，不读取 void 作为值。
        if (!ir.passable(x.ty) and !(for_ref and x.ty.data == .void_ and x.data == .field)) return error.place;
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
        switch (p.data) {
            .local => |l| {
                if (!l.needs_storage) return error.place;
                const storage = (self.find(l) catch |cause| return cause).id;
                if (storage == unbound) return error.undefined_local;
                return self.emit_address(x, p.span, .{ .base = .{ .slot = storage }, .fields });
            },
            .opt_value => |o| return self.emit_address(x, p.span, .{ .base = .{ .optional = self.address(o.opt) catch |cause| return cause }, .checked = o.checked, .fields }),
            .payload => |pl| {
                if (hir.is_volatile(pl.base)) return error.volatile_payload;
                const parent = self.address(pl.base) catch |cause| return cause;
                return self.emit_address(x, p.span, .{ .base = .{ .variant = .{ .parent, .index = pl.variant } }, .checked = pl.checked, .fields });
            },
            .global => |g| {
                if (g.shared or g.ty == null or g.ty.?.is_untyped()) return error.global;
                return self.emit_address(x, p.span, .{ .base = .{ .global = g }, .fields });
            },
            .deref => |base| return self.emit_address(x, p.span, .{ .base = .{ .value = self.expr(base) catch |cause| return cause }, .fields }),
            .index => |ix| {
                if (!ir.is_usize(ix.index.ty)) return error.index;
                if (ix.base.ty.data == .array) {
                    const array = self.address(ix.base) catch |cause| return cause;
                    return self.emit_address(x, p.span, .{ .base = .{ .array = array }, .index = self.expr(ix.index) catch |cause| return cause, .checked = ix.checked, .fields });
                }
                if (ir.element(ix.base.ty) == null) return error.index;
                const base = self.expr(ix.base) catch |cause| return cause;
                return self.emit_address(x, p.span, .{ .base = .{ .value = base }, .index = self.expr(ix.index) catch |cause| return cause, .checked = ix.checked, .fields });
            },
            else => return error.place,
        }
    }

    fn write(self: *Builder, address_id: Id, value: Id, span: Span) void {
        _ = self.f.put(self.bb, self.types.void_t, span, .{ .store = .{ .address = address_id, .value } });
    }

    // 保留仍可见变量的新值，只撤销表达式内部的声明和词法作用域。
    fn sequence(self: *Builder, x: *hir.Expr) anyerror!?Id {
        const se = x.data.stmt_expr;
        const scope = self.f.scope;
        const count = self.locals.items.len;
        const run_sequence: Fn() anyerror!?Id = || => {
            self.block(se.body) catch |cause| return cause;
            if (!self.open()) return null;
            if (se.value) |value| return self.evaluate(value);
            if (x.ty.data == .void_) return self.f.put(self.bb, x.ty, x.span, .unit);
            return error.empty_expression;
        };
        const outcome = run_sequence();
        self.locals.items = self.locals.items[0..count];
        self.f.scope = scope;
        return outcome;
    }

    fn emit_op(self: *Builder, x: *hir.Expr, op: ir.Op) Id {
        return self.f.put(self.bb, x.ty, x.span, op);
    }

    fn binary(self: *Builder, ty: *Type, op: hir.BinOp, lhs: Id, rhs: Id, span: Span) anyerror!Id {
        if (ty.data == .pointer and ty.data.pointer.many and (op == .add or op == .sub)) {
            return self.f.put(self.bb, ty, span, .{ .offset = .{ .base = lhs, .count = rhs, .subtract = op == .sub } });
        }
        if (!ir.arithmetic(ty)) return error.operation;
        return self.f.put(self.bb, ty, span, .{ .binary = .{ .op, .lhs, .rhs } });
    }

    fn call(self: *Builder, x: *hir.Expr) anyerror!ir.Call {
        switch (x.data) {
            .iface_call => |c| {
                if (!ir.callable(c.sig)) return error.call;
                const receiver = self.expr(c.iface) catch |cause| return cause;
                const target = ir.Target{ .method = .{ .receiver, .slot = c.slot } };
                return .{ .target, .sig = c.sig, .args = self.arguments(c.args) catch |cause| return cause };
            },
            .call => |c| {
                const sig = c.callee.ty.?;
                if (c.tail or c.callee.variadic or !ir.callable(sig)) return error.call;
                return .{ .target = .{ .direct = c.callee }, .sig, .args = self.arguments(c.args) catch |cause| return cause };
            },
            .call_value => |c| {
                if (c.tail or !ir.callable(c.lowered)) return error.callback;
                const id = self.expr(c.callee) catch |cause| return cause;
                const target: ir.Target = if (c.closure) .{ .closure = id } else .{ .indirect = id };
                return .{ .target, .sig = c.lowered, .args = self.arguments(c.args) catch |cause| return cause };
            },
            else => return error.call,
        }
    }

    // 只有继续执行的路径才能向合流块交值。noreturn 调用本身是终止指令。
    fn evaluate(self: *Builder, x: *hir.Expr) anyerror!?Id {
        if (x.data == .stmt_expr) return self.sequence(x);
        if (x.ty.data != .noreturn) return self.expr(x) catch |cause| return cause;
        switch (x.data) {
            .iface_call, .call, .call_value => {
                const target = self.call(x) catch |cause| return cause;
                self.f.finish(self.bb, x.span, .{ .call_exit = target });
            },
            .intrinsic => |i| switch (i.op) {
                .panic, .panic_error => {
                    const message = self.expr(i.args[0]) catch |cause| return cause;
                    self.f.finish(self.bb, x.span, if (i.op == .panic) .{ .panic = message } else .{ .panic_error = message });
                },
                .trap => self.f.finish(self.bb, x.span, .trap),
                else => return error.intrinsic,
            },
            else => return error.terminating_expression,
        }
        return null;
    }

    fn expr(self: *Builder, x: *hir.Expr) anyerror!Id {
        if (!ir.result(x.ty)) return error.type;
        switch (x.data) {
            .local => |l| {
                if (l.needs_storage) return self.emit_op(x, .{ .load = self.address(x) catch |cause| return cause });
                const id = (self.find(l) catch |cause| return cause).id;
                if (id == unbound) return error.undefined_local;
                return id;
            },
            .enum_name => |src| return self.emit_op(x, if (ir.enumeration(src.ty)) .{ .enum_name = self.expr(src) catch |cause| return cause } else return error.enum_name),
            .stmt_expr => return (self.sequence(x) catch |cause| return cause) orelse return error.terminating_expression,
            .global => |g| {
                // 常量在使用处落地，不能把导入模块的初始化行当成当前指令的位置。
                if (g.literal(x.ty)) |init| {
                    const literal: ir.Op = switch (init.data) {
                        .int => |n| .{ .int = n },
                        .float => |v| .{ .float_bits = float_bits(v, x.ty.data.float) },
                        .bool_ => |b| .{ .bool_ = b },
                        else => return error.global,
                    };
                    return self.emit_op(x, literal);
                }
                return self.emit_op(x, .{ .load = self.address(x) catch |cause| return cause });
            },
            .addr_of => |src| return self.emit_op(x, .{ .ref = self.address(src, true) catch |cause| return cause }),
            .str => |s| return self.emit_op(x, .{ .bytes = s }),
            .deref => return self.emit_op(x, .{ .load = self.address(x) catch |cause| return cause }),
            .index => |ix| {
                if (stored(x)) return self.emit_op(x, .{ .load = self.address(x) catch |cause| return cause });
                // 先算返回数组的调用，再算下标。读取临时值不授予取址或写入权限。
                const base = self.expr(ix.base) catch |cause| return cause;
                const index = self.expr(ix.index) catch |cause| return cause;
                return self.emit_op(x, .{ .array_item = .{ .base, .index, .checked = ix.checked } });
            },
            .array_init => |items| return self.emit_op(x, .{ .array = self.arguments(items, true) catch |cause| return cause }),
            .struct_init => |fields| return self.emit_op(x, .{ .record = self.arguments(fields, true) catch |cause| return cause }),
            .field => |field| {
                // 对内存中的结构只读所选字段，保留 volatile 和非自然对齐。其余来源（参数、调用、联合载荷）直接取 SSA 字段。
                if (stored(field.base)) return self.emit_op(x, .{ .load = self.address(x) catch |cause| return cause });
                if (field.base.ty.data != .struct_ or field.base.ty.data.struct_.backing != null) return error.field;
                return self.emit_op(x, .{ .field = .{ .base = self.expr(field.base) catch |cause| return cause, .index = field.index } });
            },
            .union_init => |u| return self.emit_op(x, .{ .variant = .{ .index = u.variant, .value = if (u.payload) |p| (self.expr(p) catch |cause| return cause) else null } }),
            .tag_of => |base| return self.emit_op(x, if (hir.is_volatile(base)) return error.volatile_tag else .{ .tag = self.expr(base) catch |cause| return cause }),
            .payload => |p| {
                if (hir.is_volatile(p.base)) return error.volatile_payload;
                return self.emit_op(x, .{ .project = .{ .base = self.expr(p.base) catch |cause| return cause, .index = p.variant, .checked = p.checked } });
            },
            .len => |src| {
                if (src.ty.data == .slice) return self.emit_op(x, .{ .len = self.expr(src) catch |cause| return cause });
                if (src.ty.data != .array) return error.length;
                const id = if (stored(src)) self.address(src) catch |cause| return cause else self.expr(src) catch |cause| return cause;
                return self.emit_op(x, .{ .array_len = id });
            },
            .slice => |s| {
                const base = if (s.base.ty.data == .array) self.f.put(self.bb, x.ty, s.base.span, .{ .array_view = self.address(s.base) catch |cause| return cause }) else if (ir.element(s.base.ty) != null) self.expr(s.base) catch |cause| return cause else return error.slice;
                const lo = self.expr(s.lo) catch |cause| return cause;
                return self.emit_op(x, .{ .slice = .{ .base, .lo, .hi = if (s.hi) |h| (self.expr(h) catch |cause| return cause) else null } });
            },
            .cast => |c| switch (c.kind) {
                .int_to_float => return self.emit_op(x, .{ .int_to_float = self.expr(c.value) catch |cause| return cause }),
                .float_to_int => return self.emit_op(x, .{ .float_to_int_sat = self.expr(c.value) catch |cause| return cause }),
                .float_resize => return self.emit_op(x, .{ .float_resize = self.expr(c.value) catch |cause| return cause }),
                .bool_to_int => return self.emit_op(x, .{ .bool_to_int = self.expr(c.value) catch |cause| return cause }),
                .int_to_enum => return self.emit_op(x, if (ir.enumeration(x.ty) and ir.integer(c.value.ty)) .{ .enum_cast = .{ .value = self.expr(c.value) catch |cause| return cause, .checked = c.checked } } else return error.cast),
                .int_resize => return self.emit_op(x, if (ir.integer(x.ty) and (ir.integer(c.value.ty) or ir.enumeration(c.value.ty))) .{ .resize = .{ .value = self.expr(c.value) catch |cause| return cause, .checked = c.checked } } else return error.cast),
                .reinterpret => {
                    if (c.value.ty.data == .error_set and x.ty.is_int()) return self.emit_op(x, .{ .error_number = self.expr(c.value) catch |cause| return cause });
                    if (x.ty.error_base == c.value.ty or c.value.ty.error_base == x.ty) return self.emit_op(x, .{ .enum_view = self.expr(c.value) catch |cause| return cause });
                    return error.cast;
                },
                .array_ptr_to_slice => return self.emit_op(x, .{ .array_view = self.expr(c.value) catch |cause| return cause }),
                .slice_ptr => return self.emit_op(x, .{ .ptr = self.expr(c.value) catch |cause| return cause }),
                .ptr_cast => return self.emit_op(x, .{ .ptr_cast = self.expr(c.value) catch |cause| return cause }),
                .const_cast => return self.emit_op(x, .{ .const_cast = self.expr(c.value) catch |cause| return cause }),
                .closure_ctx => return self.emit_op(x, .{ .closure_ctx = self.expr(c.value) catch |cause| return cause }),
                .slice_to_const => {
                    const id = self.expr(c.value) catch |cause| return cause;
                    if (x.ty.data == .slice and x.ty.data.slice.zero_end and c.value.ty.data == .slice and !c.value.ty.data.slice.zero_end) return self.emit_op(x, .{ .assume_zero_end = id });
                    return self.emit_op(x, .{ .freeze = id });
                },
                .error_set => return self.emit_op(x, .{ .widen_error = self.expr(c.value) catch |cause| return cause }),
                else => return error.cast,
            },
            .opt_none => return self.emit_op(x, .none),
            .opt_wrap => |src| return self.emit_op(x, .{ .some = self.expr(src) catch |cause| return cause }),
            .opt_has => |src| {
                if (src.ty.data.optional.data != .pointer and stored(src)) return self.emit_op(x, .{ .has_at = self.address(src) catch |cause| return cause });
                return self.emit_op(x, .{ .has = self.expr(src) catch |cause| return cause });
            },
            .opt_value => |o| {
                if (stored(x)) return self.emit_op(x, .{ .load = self.address(x) catch |cause| return cause });
                return self.emit_op(x, .{ .unwrap = .{ .value = self.expr(o.opt) catch |cause| return cause, .checked = o.checked } });
            },
            .undef => return self.emit_op(x, if (x.ty.data == .void_) .unit else return error.undefined_value),
            .error_name => |src| return self.emit_op(x, .{ .error_text = self.expr(src) catch |cause| return cause }),
            .error_const => |name| return self.emit_op(x, .{ .error_name = name }),
            .err_wrap_ok => |src| return self.emit_op(x, .{ .success = if (src) |item| (self.expr(item) catch |cause| return cause) else null }),
            .err_wrap_err => |src| return self.emit_op(x, .{ .failure = self.expr(src) catch |cause| return cause }),
            .err_is_err => |src| return self.emit_op(x, .{ .is_error = self.expr(src) catch |cause| return cause }),
            .err_code => |src| return self.emit_op(x, .{ .error_code = self.expr(src) catch |cause| return cause }),
            .err_value => |src| return self.emit_op(x, .{ .payload = self.expr(src) catch |cause| return cause }),
            .int => |n| return self.emit_op(x, .{ .int = n }),
            .float => |v| return self.emit_op(x, .{ .float_bits = float_bits(v, x.ty.data.float) }),
            .float_bits => |bits| return self.emit_op(x, .{ .float_bits = bits }),
            .size_of => |s| return self.emit_op(x, .{ .layout = s }),
            .bool_ => |b| return self.emit_op(x, .{ .bool_ = b }),
            .logical => |l| return self.choose(x, l.lhs, if (l.is_and) l.rhs else null, if (l.is_and) null else l.rhs),
            .if_expr => |c| return self.choose(x, c.cond, c.then, c.otherwise),
            .unary => |u| {
                if (!ir.arithmetic(x.ty)) return error.unary;
                return self.emit_op(x, .{ .unary = .{ .op = u.op, .operand = self.expr(u.operand) catch |cause| return cause } });
            },
            .make_iface => |m| return self.emit_op(x, .{ .iface = .{ .context = self.expr(m.ptr) catch |cause| return cause, .table = m.table, .slots = m.slots } }),
            .make_closure => |m| return self.emit_op(x, .{ .closure = .{ .func = m.func, .context = if (m.ctx) |ctx| self.expr(ctx) catch |cause| return cause else null } }),
            .iface_call, .call, .call_value => return self.emit_op(x, .{ .call = self.call(x) catch |cause| return cause }),
            .fn_ref => |f| {
                if (f.variadic or ir.callback(x.ty) == null or ir.callback(x.ty).? != f.ty.?) return error.callback;
                return self.emit_op(x, .{ .fn_ref = f });
            },
            .binary => |b| {
                const lhs = self.expr(b.lhs) catch |cause| return cause;
                const rhs = self.expr(b.rhs) catch |cause| return cause;
                return self.binary(x.ty, b.op, lhs, rhs, x.span);
            },
            .compare => |c| {
                if (!ir.comparable(c.lhs.ty, c.op) or c.lhs.ty != c.rhs.ty) return error.comparison;
                return self.emit_op(x, .{ .cmp = .{ .op = c.op, .lhs = self.expr(c.lhs) catch |cause| return cause, .rhs = self.expr(c.rhs) catch |cause| return cause } });
            },
            .intrinsic => |i| {
                if (i.op == .int_from_ptr) return self.emit_op(x, .{ .int_from_ptr = self.expr(i.args[0]) catch |cause| return cause });
                if (i.op == .ptr_from_int) return self.emit_op(x, .{ .ptr_from_int = self.expr(i.args[0]) catch |cause| return cause });
                if (i.atomic_op()) |op| {
                    if (op.arity() != 0 and !ir.atomic_type(i.args[0].ty.data.pointer.elem)) return error.atomic_type;
                    const args = self.arguments(i.args[0..op.arity()]) catch |cause| return cause;
                    return self.emit_op(x, .{ .atomic = .{ .op, .args } });
                }
                if (i.op == .bit_cast and i.args.len == 1 and ir.bit_castable(i.args[0].ty, x.ty)) {
                    return self.emit_op(x, .{ .bit_cast = self.expr(i.args[0]) catch |cause| return cause });
                }
                if (i.op == .expect and i.args.len == 2 and i.args[1].data == .bool_) {
                    return self.emit_op(x, .{ .expect = .{ .cond = self.expr(i.args[0]) catch |cause| return cause, .likely = i.args[1].data.bool_ } });
                }
                if (hir.numeric_arity(i.op) != 0) {
                    return self.emit_op(x, .{ .numeric = .{ .op = i.op, .args = self.arguments(i.args) catch |cause| return cause } });
                }
                const op = hir.checked_op(i.op) orelse return error.intrinsic;
                const lhs = self.expr(i.args[0]) catch |cause| return cause;
                return self.emit_op(x, .{ .binary = .{ .op, .lhs, .rhs = self.expr(i.args[1]) catch |cause| return cause, .checked = true } });
            },
            .const_slice => |arr| {
                if (x.ty.data != .slice or x.ty.data.slice.zero_end or arr.data != .array_init) return error.constant_slice;
                if (!x.ty.data.slice.is_const and arr.data.array_init.len != 0) return error.mutable_constant;
                return self.emit_op(x, .{ .static_slice = arr });
            },
            .hash => |h| {
                const input = self.expr(h.a) catch |cause| return cause;
                const other: ?Id = if (h.b) |rhs| self.expr(rhs) catch |cause| return cause else null;
                return self.emit_op(x, .{ .hash = .{ .kind = h.kind, .input, .other } });
            },
            .expect => |ex| {
                var ok = self.expr(ex.ok) catch |cause| return cause;
                if (ex.marked) |m| {
                    const result = self.expr(m.result) catch |cause| return cause;
                    return self.emit_op(x, .{ .assertion = .{ .ok, .kind = .plain, .text = ex.text, .marked = .{ .result, .want = m.want } } });
                }
                if (ex.kind != .plain) {
                    // 测试构建会先保存比较结果，在失败分支打印子表达式，最后才报告整个断言。
                    const op = &self.f.values.items[ok].op;
                    if (op.* == .bind and op.bind.local.hidden) ok = op.bind.value;
                    if (self.f.values.items[ok].op != .cmp) return error.assertion;
                }
                return self.emit_op(x, .{ .assertion = .{ .ok, .kind = ex.kind, .text = ex.text } });
            },
            .await_ => return error.await_expression,
            .asm => return error.assembly,
            .rat, .type_value, .make_type => return error.compile_time,
        }
    }

    fn bind(self: *Builder, b: *Binding, id: Id, initial: bool, span: Span) void {
        b.id = self.f.put(self.bb, b.local.ty, span, .{ .bind = .{ .local = b.local, .value = id, .initial } });
    }

    fn open(self: *Builder) bool {
        return self.bb != unbound and self.f.blocks.items[self.bb].end == .open;
    }

    fn snapshot(self: *Builder) []Id {
        const ids = mem.alloc(self.f.a, Id, self.locals.items.len).!;
        for b, i in self.locals.items, [0..) { ids[i] = b.id; }
        return ids;
    }

    fn restore(self: *Builder, ids: []const Id) void {
        for *b, i in self.locals.items, [0..) { b.id = ids[i]; }
    }

    // 清理体可以再开作用域或循环，期间列表可能扩容。只保存下标，倒序处理进入时已有的项。
    fn cleanup(self: *Builder, start: usize, errors: hir.ErrExit) anyerror!void {
        const scope = self.f.scope;
        var i = self.cleanups.items.len;
        while (i > start and self.open()) {
            i -= 1;
            const item = self.cleanups.items[i];
            if (item.on_error and errors == .no) continue;
            self.f.scope = item.scope;
            var guard: hir.Stmt = undefined;
            var action = item.action;
            if (item.on_error and errors == .when) {
                guard = .{ .span = action.span, .data = .{ .if_ = .{ .cond = errors.when, .then = action, .otherwise = null } } };
                action = &guard;
            }
            self.scoped(action) catch |cause| {
                self.f.scope = scope;
                return cause;
            };
        }
        self.f.scope = scope;
    }
    fn return_stmt(self: *Builder, span: Span, r: hir.Return) anyerror!void {
        // 返回值先求值，再执行编译器生成的作用域出口。
        var result: ?Id = null;
        if (r.value) |x| {
            const value = (self.evaluate(x) catch |cause| return cause) orelse return;
            if (x.ty.data != .void_) result = value;
        }
        self.cleanup(0, r.errors) catch |cause| return cause;
        if (self.open()) self.f.finish(self.bb, span, if (result) |id| .{ .ret = id } else .ret_void);
    }

    fn scoped(self: *Builder, s: *hir.Stmt) anyerror!void {
        const count = self.locals.items.len;
        const scope = self.f.scope;
        const start = self.cleanups.items.len;
        const run_scoped: Fn() anyerror!void = || => {
            self.stmt(s) catch |cause| return cause;
            if (self.open()) (self.cleanup(start, .no) catch |cause| return cause);
        };
        const result = run_scoped();
        self.cleanups.items = self.cleanups.items[0..start];
        self.locals.items = self.locals.items[0..count];
        self.f.scope = scope;
        return result;
    }

    // 每一支从同一组绑定开始，只有仍可继续的出口才参与合流。
    fn path(self: *Builder, entry: Id, s: ?*hir.Stmt, before: []const Id, exits: *List(Exit)) anyerror!void {
        self.restore(before);
        self.bb = entry;
        if (s) |body| (self.scoped(body) catch |cause| return cause);
        if (self.open()) exits.push(self.f.a, .{ .block = self.bb, .values = self.snapshot() }).!;
    }

    fn merge(self: *Builder, exits: []const Exit, span: Span, result_block: ?Id = null) anyerror!void {
        if (exits.len == 0) return;
        self.restore(exits[0].values);
        if (exits.len == 1 and result_block == null) {
            self.bb = exits[0].block;
            return;
        }
        const join = result_block orelse self.f.block();
        const offset: usize = if (result_block == null) 0 else 1;
        var changed: List(usize) = .{};
        for *b, i in self.locals.items, [0..) {
            for other in exits[1..] {
                if (b.id == other.values[i]) continue;
                if (b.id == unbound or other.values[i] == unbound) { changed.deinit(self.f.a); return error.undefined_local; };
                changed.push(self.f.a, i).!;
                b.id = self.f.put(join, b.local.ty, span, .param);
                break;
            }
        }
        for exit in exits {
            const args = mem.alloc(self.f.a, Id, changed.items.len + offset).!;
            if (exit.result) |id| args[0] = id;
            for i, j in changed.items, [0..) {
                if (exit.values[i] == unbound) { changed.deinit(self.f.a); return error.undefined_local; };
                args[j + offset] = exit.values[i];
            }
            if (exit.short) |yes| {
                const br = &self.f.blocks.items[exit.block].end.branch;
                if (yes) br.yes.args = args else br.no.args = args;
            } else self.f.finish(exit.block, span, .{ .jump = .{ .target = join, .args } });
        }
        self.bb = join;
        changed.deinit(self.f.a);
    }

    fn branch(self: *Builder, x: hir.If, span: Span) anyerror!void {
        // 编译期折叠的 switch 在 HIR 中只保留选中的体，包在 if (true) 里。
        if (x.cond.data == .bool_) {
            if (x.cond.data.bool_) (self.scoped(x.then) catch |cause| return cause) else if (x.otherwise) |s| (self.scoped(s) catch |cause| return cause);
            return;
        }
        const cond = self.expr(x.cond) catch |cause| return cause;
        const before = self.snapshot();
        const yes = self.f.block();
        const no = self.f.block();
        self.f.finish(self.bb, x.cond.span, .{ .branch = .{ .cond, .yes = .{ .target = yes }, .no = .{ .target = no } } });
        var exits: List(Exit) = .{};
        self.path(yes, x.then, before, &exits) catch |cause| { exits.deinit(self.f.a); return cause; };
        self.path(no, x.otherwise, before, &exits) catch |cause| { exits.deinit(self.f.a); return cause; };
        self.merge(exits.items, span) catch |cause| { exits.deinit(self.f.a); return cause; };
        exits.deinit(self.f.a);
    }

    fn dispatch(self: *Builder, sw: hir.Switch, span: Span) anyerror!void {
        if (!ir.switch_key(sw.subject.ty)) return error.switch_key;
        const subject = self.expr(sw.subject) catch |cause| return cause;
        const before = self.snapshot();
        const cases = mem.alloc(self.f.a, ir.Case, sw.cases.len).!;
        for cs, i in sw.cases, [0..) {
            cases[i] = .{ .target = self.f.block(), .values = cs.values, .errors = cs.errors, .ranges = cs.ranges, .hint = cs.hint };
        }
        const otherwise = self.f.block();
        self.f.finish(self.bb, span, .{ .switch_ = .{ .subject, .cases, .otherwise, .otherwise_hint = sw.otherwise_hint } });
        var exits: List(Exit) = .{};
        for cs, i in sw.cases, [0..) { (self.path(cases[i].target, cs.body, before, &exits) catch |cause| { exits.deinit(self.f.a); return cause; }); }
        if (sw.otherwise) |s| {
            self.path(otherwise, s, before, &exits) catch |cause| { exits.deinit(self.f.a); return cause; };
        } else {
            self.bb = otherwise;
            self.f.finish(otherwise, span, .missing_case);
        }
        self.merge(exits.items, span) catch |cause| { exits.deinit(self.f.a); return cause; };
        exits.deinit(self.f.a);
    }

    // 一个跳转的目标可能有多个前驱，等所有路径都走过后再由 merge 写出边和块参数。
    fn jump(self: *Builder, target: *hir.While, is_break: bool) anyerror!void {
        var i = self.loops.items.len;
        while (i != 0) {
            i -= 1;
            if (self.loops.items[i].target != target) continue;
            self.cleanup(self.loops.items[i].cleanup_start, .no) catch |cause| return cause;
            if (!self.open()) return;
            const active = &self.loops.items[i];
            if (!is_break and (active.in_step or target.once)) return error.continue_target;
            const exits = if (is_break) &active.breaks else &active.continues;
            exits.push(self.f.a, .{ .block = self.bb, .values = self.snapshot()[0..active.count] }).!;
            self.bb = unbound;
            return;
        }
        return error.jump_target;
    }

    fn loop(self: *Builder, w: *hir.While, span: Span) anyerror!void {
        if (w.unroll != 0 or w.vectorize != -1 or w.vector_width != 0 or w.independent) return error.loop;
        const body = w.body orelse return error.loop;
        const slot = self.loops.items.len;
        self.loops.push(self.f.a, .{ .target = w, .count = self.locals.items.len, .cleanup_start = self.cleanups.items.len }).!;
        // 字符串和带守卫的 switch 只有出口，没有回边。
        if (w.once) {
            if (w.cond != null or w.cont != null) { _ = self.loops.pop(); return error.loop; };
            self.scoped(body) catch |cause| { _ = self.loops.pop(); return cause; };
            if (self.open()) (self.jump(w, true) catch |cause| { _ = self.loops.pop(); return cause; });
            self.merge(self.loops.items[slot].breaks.items, span) catch |cause| { _ = self.loops.pop(); return cause; };
            _ = self.loops.pop();
            return;
        }
        const outer_fast = self.f.fast;
        if (w.float_mode != 0) self.f.fast = w.float_mode == 1;
        const head = self.f.block();
        var entry: List(Id) = .{};
        var carried: List(usize) = .{};
        for *b, i in self.locals.items, [0..) {
            // 分派表达式的隐藏结果只在 break 路径赋值，不能当成初始值带进循环。
            if (!b.local.is_mut or b.local.needs_storage or b.id == unbound) continue;
            entry.push(self.f.a, b.id).!;
            carried.push(self.f.a, i).!;
            b.id = self.f.put(head, b.local.ty, span, .param);
        }
        self.f.finish(self.bb, span, .{ .jump = .{ .target = head, .args = entry.to_owned_slice(self.f.a).! } });
        self.bb = head;
        if (w.cond) |test| {
            const cond = self.expr(test) catch |cause| { self.f.fast = outer_fast; carried.deinit(self.f.a); _ = self.loops.pop(); return cause; };
            const enter = self.f.block();
            const leave = self.f.block();
            self.f.finish(self.bb, test.span, .{ .branch = .{ .cond, .yes = .{ .target = enter }, .no = .{ .target = leave } } });
            self.loops.items[slot].breaks.push(self.f.a, .{ .block = leave, .values = self.snapshot() }).!;
            self.bb = enter;
        }
        self.scoped(body) catch |cause| { self.f.fast = outer_fast; carried.deinit(self.f.a); _ = self.loops.pop(); return cause; };
        if (self.open()) (self.jump(w, false) catch |cause| { self.f.fast = outer_fast; carried.deinit(self.f.a); _ = self.loops.pop(); return cause; });
        // 正常走完和显式 continue 都要恰好执行一次步进，包括闭区间的末次检查。
        if (self.loops.items[slot].continues.items.len != 0) {
            self.merge(self.loops.items[slot].continues.items, span) catch |cause| { self.f.fast = outer_fast; carried.deinit(self.f.a); _ = self.loops.pop(); return cause; };
            self.loops.items[slot].in_step = true;
            if (w.cont) |step| {
                // 每轮的捕获都在所有 continue 之前定义。只给步进恢复它们，不能把体内局部量带到下一轮。
                const count = self.locals.items.len;
                const scope = self.f.scope;
                const captures = self.loops.items[slot].captures.items;
                if (captures.len != 0) {
                    self.locals.append_slice(self.f.a, captures).!;
                    self.f.scope = self.loops.items[slot].capture_scope;
                }
                self.scoped(step) catch |cause| { self.f.fast = outer_fast; carried.deinit(self.f.a); _ = self.loops.pop(); return cause; };
                self.locals.items = self.locals.items[0..count];
                self.f.scope = scope;
            }
            if (self.open()) {
                const back = mem.alloc(self.f.a, Id, carried.items.len).!;
                for index, k in carried.items, [0..) { back[k] = self.locals.items[index].id; }
                self.f.finish(self.bb, span, .{ .jump = .{ .target = head, .args = back } });
            }
        }
        self.merge(self.loops.items[slot].breaks.items, span) catch |cause| { self.f.fast = outer_fast; carried.deinit(self.f.a); _ = self.loops.pop(); return cause; };
        self.f.fast = outer_fast;
        carried.deinit(self.f.a);
        _ = self.loops.pop();
    }

    fn block(self: *Builder, blk: *hir.Block) anyerror!void {
        if (blk.inlined) |callee| self.f.enter(blk.call_site, callee);
        const start = self.cleanups.items.len;
        for s in blk.stmts.items {
            if (!self.open()) break;
            self.stmt(s) catch |cause| { self.cleanups.items = self.cleanups.items[0..start]; return cause; };
        }
        if (self.open()) (self.cleanup(start, .no) catch |cause| { self.cleanups.items = self.cleanups.items[0..start]; return cause; });
        self.cleanups.items = self.cleanups.items[0..start];
    }

    fn stmt(self: *Builder, s: *hir.Stmt) anyerror!void {
        switch (s.data) {
            .expr => |x| _ = self.evaluate(x) catch |cause| return cause,
            .same_len => |x| {
                // 不检查时不求值额外的长度表达式，和直接生成路径保持相同的副作用。
                if (!self.checks) return;
                const first = self.expr(x.a) catch |cause| return cause;
                const other = self.expr(x.b) catch |cause| return cause;
                _ = self.f.put(self.bb, self.types.void_t, s.span, .{ .same_len = .{ .first, .other } });
            },
            .err_trace => |begin| _ = self.f.put(self.bb, self.types.void_t, s.span, .{ .trace = begin }),
            .scope_exit => |d| self.cleanups.push(self.f.a, .{ .action = d.action, .on_error = d.on_error, .scope = self.f.scope }).!,
            .return_ => |r| (self.return_stmt(s.span, r) catch |cause| return cause),
            .block => |blk| {
                const scope = self.f.scope;
                const count = self.locals.items.len;
                self.block(blk) catch |cause| { self.locals.items = self.locals.items[0..count]; self.f.scope = scope; return cause; };
                self.locals.items = self.locals.items[0..count];
                self.f.scope = scope;
            },
            .switch_ => |sw| (self.dispatch(sw, s.span) catch |cause| return cause),
            .if_ => |x| (self.branch(x, s.span) catch |cause| return cause),
            .while_ => |w| (self.loop(w, s.span) catch |cause| return cause),
            .break_ => |br| {
                self.jump(br.target, true) catch |cause| return cause;
            },
            .continue_ => |w| (self.jump(w, false) catch |cause| return cause),
            .unreachable_ => self.f.finish(self.bb, s.span, .unreachable_),
            .var_ => |v| {
                const l = v.local;
                if (!ir.passable(l.ty)) return error.local;
                const init: ?Id = if (v.init) |x| self.expr(x) catch |cause| return cause else null;
                var b = Binding{ .local = l, .id = init orelse unbound };
                // 初值表达式中的调用尚不能看见接收变量。隐藏的分支结果保持未绑定，直到各支赋值。
                if (!l.hidden and l.name != "_") self.f.enter(l.span);
                if (l.needs_storage) {
                    b.id = self.f.put(self.bb, l.ty, s.span, .{ .slot = .{ .local = l, .init } });
                } else if (init) |id| {
                    self.bind(&b, id, true, s.span);
                } else if (!l.hidden) return error.undefined_local;
                self.locals.push(self.f.a, b).!;
                if (l.step_capture) {
                    if (self.loops.items.len == 0 or l.is_mut) return error.loop;
                    const loop = &self.loops.items[^1];
                    loop.captures.push(self.f.a, b).!;
                    loop.capture_scope = self.f.scope;
                }
            },
            .assign => |x| {
                if (x.lhs.data != .local or x.lhs.data.local.needs_storage) {
                    const dst = self.address(x.lhs) catch |cause| return cause;
                    self.write(dst, self.expr(x.rhs) catch |cause| return cause, s.span);
                    return;
                }
                const rhs = self.expr(x.rhs) catch |cause| return cause;
                self.bind(self.find(x.lhs.data.local) catch |cause| return cause, rhs, false, s.span);
            },
            .compound_assign => |x| {
                const local = x.lhs.data == .local and !x.lhs.data.local.needs_storage;
                const dst = if (local) (self.find(x.lhs.data.local) catch |cause| return cause).id else self.address(x.lhs) catch |cause| return cause;
                if (dst == unbound) return error.undefined_local;
                const lhs = if (local) dst else self.f.put(self.bb, x.lhs.ty, x.lhs.span, .{ .load = dst });
                const rhs = self.expr(x.rhs) catch |cause| return cause;
                const value = self.binary(x.lhs.ty, x.op, lhs, rhs, s.span) catch |cause| return cause;
                if (local) self.bind(self.find(x.lhs.data.local) catch |cause| return cause, value, false, s.span) else self.write(dst, value, s.span);
            },
            else => return error.statement,
        }
    }
};

pub fn lower(a: mem.Allocator, src: *hir.Function, types: *const TypeTable, checks: bool) anyerror!ir.Function {
    const sig = src.ty.?.data.function;
    if ((!ir.result(sig.ret) and sig.ret.data != .noreturn) or src.naked or src.variadic or src.yields != null or src.promise != null) return error.signature;
    var f = ir.Function{ .a, .name = src.symbol, .args = sig.params, .ret = sig.ret, .fast = src.fast_math orelse false };
    var builder = Builder{ .f = &f, .bb = f.block(), .types, .checks };
    for p in src.params {
        if (!ir.passable(p.ty)) return error.parameter;
        const id = f.put(0, p.ty, p.span, .param);
        const binding = if (p.needs_storage) f.put(0, p.ty, p.span, .{ .slot = .{ .local = p, .init = id } }) else id;
        builder.locals.push(a, .{ .local = p, .id = binding }).!;
    }
    builder.block(src.body.?) catch |cause| return cause;
    if (builder.open()) {
        if (sig.ret.data != .void_) return error.fallthrough;
        f.finish(builder.bb, src.body.?.span, .ret_void);
    }
    return f;
}

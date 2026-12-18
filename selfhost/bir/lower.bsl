// 先在独立 arena 里完整转换一个函数，成功后才允许后端写指令。
// 暂不支持的语言结构放弃整个函数；不在同一函数里拼接两套局部变量语义。
import std.core.mem;
import std.core.collections.{List, RawList};
import basalt.front.hir;
import basalt.front.types.{Type, TypeTable, float_bits, type_key};
import basalt.front.checker.{Span};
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
    breaks: RawList(Exit) = .{},
    continues: RawList(Exit) = .{},
    in_step: bool = false,
    captures: RawList(Binding) = .{},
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
    cleanups: RawList(Cleanup) = .{},
    locals: RawList(Binding) = .{},
    loops: RawList(Loop) = .{},
    note: []const u8 = "", // 退回老路径时补充说明（哪个类型、哪个内建），--bir 打出来
    exits: u32 = 0, // 跳出（return / break / continue / unreachable）的次数：块里一条语句前后变了，剩下的另算一段计数
    cover: bool = false, // 这个函数插覆盖率的计数（--coverage 且是用户自己的包里的）；不插的一条 count 都不放（不改编号、块的排布）

    // 覆盖率：这里开始一段代码（同老路径 coverage.count 的位置）
    fn count(self: *Builder, key: *const anyopaque, from: Span, to: Span) void {
        if (self.cover and self.open()) _ = self.f.put(self.bb, self.types.void_t, from, .{ .count = .{ .key, .from, .to } });
    }

    // 记下是哪个类型不收
    fn unsupported(self: *Builder, t: *Type) void {
        self.note = type_key(self.f.a, t);
    }

    fn find(self: *Builder, l: *hir.Local) !*Binding {
        for *b in self.locals.items { if (b.local == l) return b; }
        self.note = l.name;
        return error.local;
    }

    fn arguments(self: *Builder, args: []*hir.Expr, aggregate: bool = false) ![]Id {
        const ids = mem.alloc(self.f.a, Id, args.len);
        for x, i in args, [0..) {
            // 整块未初始化的字段不用先分配一个同样大的临时值。
            if (aggregate and x.data == .undef and x.ty.data != .void_) {
                if (!ir.passable(x.ty)) return error.type;
                ids[i] = self.emit_op(x, .uninitialized);
                continue;
            }
            const id = try self.expr(x);
            // void 字段的初值也可能调用函数。先保留副作用，构造时只交出占位符。
            if (aggregate and x.ty.data == .void_ and self.f.values.items[id].op != .unit) {
                ids[i] = self.f.put(self.bb, x.ty, x.span, .unit);
            } else ids[i] = id;
        }
        return ids;
    }

    // 表达式的值与被改写的外层局部量共同合流。每支只看见条件求值后的绑定。
    fn choose(self: *Builder, x: *hir.Expr, test: *hir.Expr, yes: ?*hir.Expr, no: ?*hir.Expr) !Id {
        if (!ir.passable(x.ty)) return error.condition_type;
        const cond = try self.expr(test);
        const origin = self.bb;
        const before = self.snapshot();
        const join = self.f.block();
        const left = if (yes != null) self.f.block() else join;
        const right = if (no != null) self.f.block() else join;
        self.f.finish(origin, test.span, .{ .branch = .{ .cond, .yes = .{ .target = left }, .no = .{ .target = right }, .cover = test } });
        var exits: [2]Exit = undefined;
        var count: usize = 0;
        for side, i in ([_]?*hir.Expr{ yes, no }), [0..) {
            if (side) |expr| {
                self.restore(before);
                self.bb = if (i == 0) left else right;
                self.count(expr, expr.span, expr.span);
                const result = (try self.evaluate(expr)) ?? continue;
                exits[count] = .{ .block = self.bb, .values = self.snapshot(), .result };
            } else {
                exits[count] = .{ .block = origin, .values = before, .result = cond, .short = i == 0 };
            }
            count += 1;
        }
        if (count == 0) return error.terminating_expression;
        const result = self.f.put(join, x.ty, x.span, .param);
        try self.merge(exits[0..count], x.span, join);
        return result;
    }

    // 沿字段和可选载荷回到存储根。纯 SSA 的临时值不能借用其地址。
    fn stored(x: *hir.Expr) bool {
        return switch (x.data) {
            .local => |l| l.needs_storage,
            .global, .deref => true,
            .index => |ix| (ix.base.ty.data != .array and ix.base.ty.data != .vector) or stored(ix.base),
            .field => |f| stored(f.base),
            .opt_value => |o| o.opt.ty.data.optional.data != .pointer and stored(o.opt),
            else => false,
        };
    }

    fn emit_address(self: *Builder, x: *hir.Expr, span: Span, loc: ir.Address) Id {
        return self.f.put(self.bb, x.ty, span, .{ .address = loc });
    }

    fn address(self: *Builder, x: *hir.Expr, for_ref: bool = false) !Id {
        // Thread(void) 仍保存结果字段的地址。只取址，不读取 void 作为值。
        if (!ir.passable(x.ty) and !(for_ref and x.ty.data == .void_ and x.data == .field)) return error.place;
        var p = x;
        var depth: usize = 0;
        while (p.data == .field) {
            if (p.data.field.base.ty.data != .struct_ or p.data.field.base.ty.data.struct_.backing != null) return error.field;
            p = p.data.field.base;
            depth += 1;
        }
        const fields = mem.alloc(self.f.a, u32, depth);
        var part = x;
        while (depth != 0) {
            depth -= 1;
            fields[depth] = part.data.field.index;
            part = part.data.field.base;
        }
        switch (p.data) {
            .local => |l| {
                if (!l.needs_storage) return error.place;
                const storage = (try self.find(l)).id;
                if (storage == unbound) return error.undefined_local;
                return self.emit_address(x, p.span, .{ .base = .{ .slot = storage }, .fields });
            },
            .opt_value => |o| return self.emit_address(x, p.span, .{ .base = .{ .optional = try self.address(o.opt) }, .checked = o.checked, .fields }),
            .payload => |pl| {
                if (hir.is_volatile(pl.base)) return error.volatile_payload;
                const parent = try self.address(pl.base);
                return self.emit_address(x, p.span, .{ .base = .{ .variant = .{ .parent, .index = pl.variant } }, .checked = pl.checked, .fields });
            },
            .global => |g| {
                if (g.ty == null or g.ty.!.is_untyped()) return error.global; // @shared（GPU 的工作组内存）也是：生成时放在 addrspace(3)
                return self.emit_address(x, p.span, .{ .base = .{ .global = g }, .fields });
            },
            .deref => |base| return self.emit_address(x, p.span, .{ .base = .{ .value = try self.expr(base) }, .fields }),
            .index => |ix| {
                if (!ir.is_usize(ix.index.ty)) return error.index;
                if (ix.base.ty.data == .array or ix.base.ty.data == .vector) { // 向量的一个分量：同数组
                    const array = try self.address(ix.base);
                    return self.emit_address(x, p.span, .{ .base = .{ .array = array }, .index = try self.expr(ix.index), .checked = ix.checked, .fields });
                }
                if (ir.element(ix.base.ty) == null) return error.index;
                const base = try self.expr(ix.base);
                return self.emit_address(x, p.span, .{ .base = .{ .value = base }, .index = try self.expr(ix.index), .checked = ix.checked, .fields });
            },
            else => return error.place,
        }
    }

    fn write(self: *Builder, address_id: Id, value: Id, span: Span) void {
        _ = self.f.put(self.bb, self.types.void_t, span, .{ .store = .{ .address = address_id, .value } });
    }

    // 保留仍可见变量的新值，只撤销表达式内部的声明和词法作用域。
    fn sequence(self: *Builder, x: *hir.Expr) !?Id {
        const se = x.data.stmt_expr;
        const scope = self.f.scope;
        defer self.f.scope = scope;
        const count = self.locals.items.len;
        defer self.locals.items = self.locals.items[0..count];
        try self.block(se.body);
        if (!self.open()) return null;
        if (se.value) |value| return self.evaluate(value);
        if (x.ty.data == .void_) return self.f.put(self.bb, x.ty, x.span, .unit);
        return error.empty_expression;
    }

    fn emit_op(self: *Builder, x: *hir.Expr, op: ir.Op) Id {
        return self.f.put(self.bb, x.ty, x.span, op);
    }

    fn binary(self: *Builder, ty: *Type, op: hir.BinOp, lhs: Id, rhs: Id, span: Span) !Id {
        if (ty.data == .pointer and ty.data.pointer.many and (op == .add or op == .sub)) {
            return self.f.put(self.bb, ty, span, .{ .offset = .{ .base = lhs, .count = rhs, .subtract = op == .sub } });
        }
        if (!ir.arithmetic(ir.lane(ty))) return error.operation; // 向量逐分量算
        return self.f.put(self.bb, ty, span, .{ .binary = .{ .op, .lhs, .rhs } });
    }

    // 交给 intrinsics.emit 的内建：要算的实参（按先后）、它们是不是整数常量、#shuffle 的掩码、#cpu_supports 的名字
    fn intrinsic(self: *Builder, i: hir.Intrinsic) !ir.Intrinsic {
        var n: usize = 0;
        for k in [0..i.args.len) {
            if (hir.evaluated_arg(i.op, k, i.args.len)) n += 1;
        }
        const args = mem.alloc(self.f.a, Id, n);
        const consts = mem.alloc(self.f.a, ?i512, n);
        var j: usize = 0;
        for arg, k in i.args, [0..) {
            if (!hir.evaluated_arg(i.op, k, i.args.len)) continue;
            consts[j] = if (arg.data == .int) arg.data.int else null;
            args[j] = try self.expr(arg);
            j += 1;
        }
        var out = ir.Intrinsic{ .op = i.op, .args, .consts };
        if (i.op == .shuffle) {
            const lanes = i.args[^1].data.array_init;
            const mask = mem.alloc(self.f.a, u32, lanes.len);
            for l, k in lanes, [0..) { mask[k] = #trunc(u32, l.data.int); }
            out.mask = mask;
        }
        if (i.op == .cpu_supports) out.text = i.args[0].data.str;
        return out;
    }

    fn call(self: *Builder, x: *hir.Expr) !ir.Call {
        switch (x.data) {
            .iface_call => |c| {
                if (!ir.callable(c.sig)) return error.call;
                const receiver = try self.expr(c.iface);
                const target = ir.Target{ .method = .{ .receiver, .slot = c.slot } };
                return .{ .target, .sig = c.sig, .args = try self.arguments(c.args) };
            },
            .call => |c| {
                const sig = c.callee.ty.!;
                if (!ir.callable(sig)) return error.call;
                if (c.callee.variadic) { // C 的变参：多给的实参是提升过的标量
                    if (!c.callee.is_extern) return error.call;
                    for arg in c.args[sig.data.function.params.len..] {
                        if (!ir.scalar(arg.ty)) return error.call;
                    }
                }
                return .{ .target = .{ .direct = c.callee }, .sig, .args = try self.arguments(c.args), .variadic = c.callee.variadic };
            },
            .call_value => |c| {
                if (!ir.callable(c.lowered)) return error.callback;
                const id = try self.expr(c.callee);
                const target: ir.Target = if (c.closure) .{ .closure = id } else .{ .indirect = id };
                return .{ .target, .sig = c.lowered, .args = try self.arguments(c.args) };
            },
            else => return error.call,
        }
    }

    // 只有继续执行的路径才能向合流块交值。noreturn 调用本身是终止指令。
    fn evaluate(self: *Builder, x: *hir.Expr) !?Id {
        if (x.data == .stmt_expr) return self.sequence(x);
        if (x.ty.data != .noreturn) return try self.expr(x);
        switch (x.data) {
            .iface_call, .call, .call_value => {
                const target = try self.call(x);
                self.f.finish(self.bb, x.span, .{ .call_exit = target });
            },
            .intrinsic => |i| switch (i.op) {
                .panic, .panic_error => {
                    const message = try self.expr(i.args[0]);
                    self.f.finish(self.bb, x.span, if (i.op == .panic) .{ .panic = message } else .{ .panic_error = message });
                },
                .trap => self.f.finish(self.bb, x.span, .trap),
                else => return error.intrinsic,
            },
            else => return error.terminating_expression,
        }
        return null;
    }

    fn expr(self: *Builder, x: *hir.Expr) !Id {
        if (!ir.result(x.ty)) {
            self.unsupported(x.ty);
            return error.type;
        }
        switch (x.data) {
            .local => |l| {
                if (l.needs_storage) return self.emit_op(x, .{ .load = try self.address(x) });
                const id = (try self.find(l)).id;
                if (id == unbound) return error.undefined_local;
                return id;
            },
            .enum_name => |src| return self.emit_op(x, if (ir.enumeration(src.ty)) .{ .enum_name = try self.expr(src) } else return error.enum_name),
            .stmt_expr => return (try self.sequence(x)) ?? return error.terminating_expression,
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
                return self.emit_op(x, .{ .load = try self.address(x) });
            },
            .addr_of => |src| return self.emit_op(x, .{ .ref = try self.address(src, true) }),
            .str => |s| return self.emit_op(x, .{ .bytes = s }),
            .deref => return self.emit_op(x, .{ .load = try self.address(x) }),
            .index => |ix| {
                if (stored(x)) return self.emit_op(x, .{ .load = try self.address(x) });
                // 先算返回数组的调用，再算下标。读取临时值不授予取址或写入权限。
                const base = try self.expr(ix.base);
                const index = try self.expr(ix.index);
                return self.emit_op(x, .{ .array_item = .{ .base, .index, .checked = ix.checked } });
            },
            .array_init => |items| return self.emit_op(x, .{ .array = try self.arguments(items, true) }),
            .struct_init => |fields| {
                if (ir.packed_struct(x.ty)) { // packed 的字面量检查器拼成了整数，走不到这里
                    self.unsupported(x.ty);
                    return error.type;
                }
                const ids = try self.arguments(fields, true);
                // 编译期才有的字段（type、anyval：#fields / #params 的项）运行时没有内容：那一格放 poison
                for f, i in x.ty.data.struct_.fields.items, [0..) {
                    if (ir.compile_time_only(f.ty)) ids[i] = self.f.put(self.bb, f.ty, x.span, .poison);
                }
                return self.emit_op(x, .{ .record = ids });
            },
            .field => |field| {
                // 对内存中的结构只读所选字段，保留 volatile 和非自然对齐。其余来源（参数、调用、联合载荷）直接取 SSA 字段。
                if (stored(field.base)) return self.emit_op(x, .{ .load = try self.address(x) });
                if (field.base.ty.data != .struct_ or field.base.ty.data.struct_.backing != null) return error.field;
                return self.emit_op(x, .{ .field = .{ .base = try self.expr(field.base), .index = field.index } });
            },
            .union_init => |u| return self.emit_op(x, .{ .variant = .{ .index = u.variant, .value = if (u.payload) |p| (try self.expr(p)) else null } }),
            .tag_of => |base| return self.emit_op(x, if (hir.is_volatile(base)) return error.volatile_tag else .{ .tag = try self.expr(base) }),
            .payload => |p| {
                if (hir.is_volatile(p.base)) return error.volatile_payload;
                return self.emit_op(x, .{ .project = .{ .base = try self.expr(p.base), .index = p.variant, .checked = p.checked } });
            },
            .len => |src| {
                if (src.ty.data == .slice) return self.emit_op(x, .{ .len = try self.expr(src) });
                if (src.ty.data != .array) return error.length;
                const id = if (stored(src)) try self.address(src) else try self.expr(src);
                return self.emit_op(x, .{ .array_len = id });
            },
            .slice => |s| {
                const base = if (s.base.ty.data == .array) self.f.put(self.bb, x.ty, s.base.span, .{ .array_view = try self.address(s.base) }) else if (ir.element(s.base.ty) != null) try self.expr(s.base) else return error.slice;
                const lo = try self.expr(s.lo);
                return self.emit_op(x, .{ .slice = .{ .base, .lo, .hi = if (s.hi) |h| (try self.expr(h)) else null } });
            },
            .cast => |c| switch (c.kind) {
                .int_to_float => return self.emit_op(x, .{ .int_to_float = try self.expr(c.value) }),
                .float_to_int => return self.emit_op(x, .{ .float_to_int_sat = try self.expr(c.value) }),
                .float_resize => return self.emit_op(x, .{ .float_resize = try self.expr(c.value) }),
                .bool_to_int => return self.emit_op(x, .{ .bool_to_int = try self.expr(c.value) }),
                .int_to_enum => return self.emit_op(x, if (ir.enumeration(x.ty) and ir.integer(c.value.ty)) .{ .enum_cast = .{ .value = try self.expr(c.value), .checked = c.checked } } else return error.cast),
                .int_resize => return self.emit_op(x, if (ir.integer(ir.lane(x.ty)) and (ir.integer(ir.lane(c.value.ty)) or ir.enumeration(c.value.ty))) .{ .resize = .{ .value = try self.expr(c.value), .checked = c.checked } } else return error.cast),
                .reinterpret => {
                    if (c.value.ty.data == .error_set and x.ty.is_int()) return self.emit_op(x, .{ .error_number = try self.expr(c.value) });
                    if (ir.bit_castable(c.value.ty, x.ty)) return self.emit_op(x, .{ .bit_cast = try self.expr(c.value) }); // decimal / fixed ⇄ 同宽的整数
                    self.unsupported(c.value.ty);
                    return error.cast;
                },
                .array_ptr_to_slice => return self.emit_op(x, .{ .array_view = try self.expr(c.value) }),
                .slice_ptr => return self.emit_op(x, .{ .ptr = try self.expr(c.value) }),
                .ptr_cast => return self.emit_op(x, .{ .ptr_cast = try self.expr(c.value) }),
                .const_cast => return self.emit_op(x, .{ .const_cast = try self.expr(c.value) }),
                .closure_ctx => return self.emit_op(x, .{ .closure_ctx = try self.expr(c.value) }),
                .slice_to_const => {
                    const id = try self.expr(c.value);
                    if (x.ty.data == .slice and x.ty.data.slice.zero_end and c.value.ty.data == .slice and !c.value.ty.data.slice.zero_end) return self.emit_op(x, .{ .assume_zero_end = id });
                    return self.emit_op(x, .{ .freeze = id });
                },
                .error_set => return self.emit_op(x, .{ .widen_error = try self.expr(c.value) }),
                .array_vector => return self.emit_op(x, .{ .array_vector = try self.expr(c.value) }),
                else => {
                    self.note = #tag_name(c.kind);
                    return error.cast;
                },
            },
            .opt_none => return self.emit_op(x, .none),
            .opt_wrap => |src| return self.emit_op(x, .{ .some = try self.expr(src) }),
            .opt_has => |src| {
                if (src.ty.data.optional.data != .pointer and stored(src)) return self.emit_op(x, .{ .has_at = try self.address(src) });
                return self.emit_op(x, .{ .has = try self.expr(src) });
            },
            .opt_value => |o| {
                if (stored(x)) return self.emit_op(x, .{ .load = try self.address(x) });
                return self.emit_op(x, .{ .unwrap = .{ .value = try self.expr(o.opt), .checked = o.checked } });
            },
            .undef => return self.emit_op(x, if (x.ty.data == .void_) .unit else .poison),
            .error_name => |src| return self.emit_op(x, .{ .error_text = try self.expr(src) }),
            .error_const => |name| return self.emit_op(x, .{ .error_name = name }),
            .err_wrap_ok => |src| return self.emit_op(x, .{ .success = if (src) |item| (try self.expr(item)) else null }),
            .err_wrap_err => |src| return self.emit_op(x, .{ .failure = try self.expr(src) }),
            .err_is_err => |src| return self.emit_op(x, .{ .is_error = try self.expr(src) }),
            .err_code => |src| return self.emit_op(x, .{ .error_code = try self.expr(src) }),
            .err_value => |src| return self.emit_op(x, .{ .payload = try self.expr(src) }),
            .int => |n| return self.emit_op(x, .{ .int = n }),
            .float => |v| return self.emit_op(x, .{ .float_bits = float_bits(v, x.ty.data.float) }),
            .float_bits => |bits| return self.emit_op(x, .{ .float_bits = bits }),
            .size_of => |s| return self.emit_op(x, .{ .layout = s }),
            .bool_ => |b| return self.emit_op(x, .{ .bool_ = b }),
            .logical => |l| return self.choose(x, l.lhs, if (l.is_and) l.rhs else null, if (l.is_and) null else l.rhs),
            .if_expr => |c| return self.choose(x, c.cond, c.then, c.otherwise),
            .unary => |u| {
                if (!ir.arithmetic(ir.lane(x.ty))) return error.unary;
                return self.emit_op(x, .{ .unary = .{ .op = u.op, .operand = try self.expr(u.operand) } });
            },
            .make_iface => |m| return self.emit_op(x, .{ .iface = .{ .context = try self.expr(m.ptr), .table = m.table, .slots = m.slots } }),
            .make_closure => |m| return self.emit_op(x, .{ .closure = .{ .func = m.func, .context = if (m.ctx) |ctx| try self.expr(ctx) else null } }),
            .iface_call, .call, .call_value => return self.emit_op(x, .{ .call = try self.call(x) }),
            .fn_ref => |f| {
                if (f.variadic or ir.callback(x.ty) == null or ir.callback(x.ty).! != f.ty.!) return error.callback;
                return self.emit_op(x, .{ .fn_ref = f });
            },
            .binary => |b| {
                const lhs = try self.expr(b.lhs);
                const rhs = try self.expr(b.rhs);
                return self.binary(x.ty, b.op, lhs, rhs, x.span);
            },
            .compare => |c| {
                if (!ir.comparable(ir.lane(c.lhs.ty), c.op) or c.lhs.ty != c.rhs.ty) return error.comparison;
                return self.emit_op(x, .{ .cmp = .{ .op = c.op, .lhs = try self.expr(c.lhs), .rhs = try self.expr(c.rhs) } });
            },
            .intrinsic => |i| {
                if (i.op == .int_from_ptr) return self.emit_op(x, .{ .int_from_ptr = try self.expr(i.args[0]) });
                if (i.op == .ptr_from_int) return self.emit_op(x, .{ .ptr_from_int = try self.expr(i.args[0]) });
                if (i.atomic_op()) |op| {
                    if (op.arity() != 0 and !ir.atomic_type(i.args[0].ty.data.pointer.elem)) return error.atomic_type;
                    const args = try self.arguments(i.args[0..op.arity()]);
                    return self.emit_op(x, .{ .atomic = .{ .op, .args } });
                }
                if (i.op == .bit_cast and i.args.len == 1 and ir.bit_castable(i.args[0].ty, x.ty)) {
                    return self.emit_op(x, .{ .bit_cast = try self.expr(i.args[0]) });
                }
                if (i.op == .expect and i.args.len == 2 and i.args[1].data == .bool_) {
                    return self.emit_op(x, .{ .expect = .{ .cond = try self.expr(i.args[0]), .likely = i.args[1].data.bool_ } });
                }
                if (hir.numeric_arity(i.op) != 0) {
                    return self.emit_op(x, .{ .numeric = .{ .op = i.op, .args = try self.arguments(i.args) } });
                }
                if (hir.checked_op(i.op)) |op| {
                    const lhs = try self.expr(i.args[0]);
                    return self.emit_op(x, .{ .binary = .{ .op, .lhs, .rhs = try self.expr(i.args[1]), .checked = true } });
                }
                if (i.op == .trap or i.op == .panic or i.op == .panic_error) return error.intrinsic; // 终止的在 evaluate 里
                return self.emit_op(x, .{ .intrinsic = try self.intrinsic(i) });
            },
            .const_slice => |arr| {
                if (x.ty.data != .slice or x.ty.data.slice.zero_end or arr.data != .array_init) return error.constant_slice;
                if (!x.ty.data.slice.is_const and arr.data.array_init.len != 0) return error.mutable_constant;
                return self.emit_op(x, .{ .static_slice = arr });
            },
            .hash => |h| {
                const input = try self.expr(h.a);
                const other: ?Id = if (h.b) |rhs| try self.expr(rhs) else null;
                return self.emit_op(x, .{ .hash = .{ .kind = h.kind, .input, .other } });
            },
            .expect => |ex| {
                var ok = try self.expr(ex.ok);
                if (ex.kind != .plain) {
                    // 测试构建会先保存比较结果，在失败分支打印子表达式，最后才报告整个断言。
                    const op = &self.f.values.items[ok].op;
                    if (op.* == .bind and op.bind.local.hidden) ok = op.bind.value;
                    if (self.f.values.items[ok].op != .cmp) return error.assertion;
                }
                return self.emit_op(x, .{ .assertion = .{ .ok, .kind = ex.kind, .text = ex.text } });
            },
            .asm => |a| return self.emit_op(x, .{ .asm = .{ .template = a.template, .constraints = a.constraints, .args = try self.arguments(a.args), .side_effects = a.side_effects } }),
            .type_value, .make_type => return self.emit_op(x, .poison), // 只在编译期有（同老路径给 poison）
            .rat => return error.compile_time,
        }
    }

    fn bind(self: *Builder, b: *Binding, id: Id, initial: bool, span: Span) void {
        b.id = self.f.put(self.bb, b.local.ty, span, .{ .bind = .{ .local = b.local, .value = id, .initial } });
    }

    fn open(self: *Builder) bool {
        return self.bb != unbound and self.f.blocks.items[self.bb].end == .open;
    }

    fn snapshot(self: *Builder) []Id {
        const ids = mem.alloc(self.f.a, Id, self.locals.items.len);
        for b, i in self.locals.items, [0..) { ids[i] = b.id; }
        return ids;
    }

    fn restore(self: *Builder, ids: []const Id) void {
        for *b, i in self.locals.items, [0..) { b.id = ids[i]; }
    }

    // 清理体可以再开作用域或循环，期间列表可能扩容。只保存下标，倒序处理进入时已有的项。
    fn cleanup(self: *Builder, start: usize, errors: hir.ErrExit) !void {
        const scope = self.f.scope;
        var i = self.cleanups.items.len;
        while (i > start and self.open()) {
            i -= 1;
            const item = self.cleanups.items[i];
            if (item.on_error and errors == .no) continue;
            self.f.scope = item.scope;
            var guard: hir.Stmt = undefined;
            var action = item.action;
            self.count(action, action.span, action.span);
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
    fn return_stmt(self: *Builder, span: Span, r: hir.Return) !void {
        if (r.value) |x| {
            // return #tail f(…)：调用就是最后一件事（检查器查过：签名一样、没有要跑的清理）
            const tail = switch (x.data) {
                .call => |c| c.tail,
                .call_value => |c| c.tail,
                else => false,
            };
            if (tail) {
                self.f.finish(self.bb, span, .{ .tail = try self.call(x) });
                return;
            }
        }
        self.exits += 1;
        // 返回值先求值，再执行编译器生成的作用域出口。
        var result: ?Id = null;
        if (r.value) |x| {
            const value = (try self.evaluate(x)) ?? return;
            if (x.ty.data != .void_) result = value;
        }
        try self.cleanup(0, r.errors);
        if (self.open()) self.f.finish(self.bb, span, if (result) |id| .{ .ret = id } else .ret_void);
    }

    fn scoped(self: *Builder, s: *hir.Stmt) !void {
        const count = self.locals.items.len;
        defer self.locals.items = self.locals.items[0..count];
        const scope = self.f.scope;
        defer self.f.scope = scope;
        const start = self.cleanups.items.len;
        defer self.cleanups.items = self.cleanups.items[0..start];
        try self.stmt(s);
        if (self.open()) (try self.cleanup(start, .no));
    }

    // 每一支从同一组绑定开始，只有仍可继续的出口才参与合流。
    fn path(self: *Builder, entry: Id, s: ?*hir.Stmt, before: []const Id, exits: *RawList(Exit)) !void {
        self.restore(before);
        self.bb = entry;
        if (s) |body| {
            self.count(body, body.span, body.span);
            try self.scoped(body);
        }
        if (self.open()) exits.push(self.f.a, .{ .block = self.bb, .values = self.snapshot() });
    }

    fn merge(self: *Builder, exits: []const Exit, span: Span, result_block: ?Id = null) !void {
        if (exits.len == 0) return;
        self.restore(exits[0].values);
        if (exits.len == 1 and result_block == null) {
            self.bb = exits[0].block;
            return;
        }
        const join = result_block ?? self.f.block();
        const offset: usize = if (result_block == null) 0 else 1;
        var changed = List(usize).init(self.f.a);
        defer changed.deinit();
        for *b, i in self.locals.items, [0..) {
            for other in exits[1..] {
                if (b.id == other.values[i]) continue;
                if (b.id == unbound or other.values[i] == unbound) return error.undefined_local;
                changed.push(i);
                b.id = self.f.put(join, b.local.ty, span, .param);
                break;
            }
        }
        for exit in exits {
            const args = mem.alloc(self.f.a, Id, changed.items.len + offset);
            if (exit.result) |id| args[0] = id;
            for i, j in changed.items, [0..) {
                if (exit.values[i] == unbound) return error.undefined_local;
                args[j + offset] = exit.values[i];
            }
            if (exit.short) |yes| {
                const br = &self.f.blocks.items[exit.block].end.branch;
                if (yes) br.yes.args = args else br.no.args = args;
            } else self.f.finish(exit.block, span, .{ .jump = .{ .target = join, .args } });
        }
        self.bb = join;
    }

    fn branch(self: *Builder, x: hir.If, span: Span) !void {
        // 编译期折叠的 switch 在 HIR 中只保留选中的体，包在 if (true) 里。
        if (x.cond.data == .bool_) {
            if (x.cond.data.bool_) (try self.scoped(x.then)) else if (x.otherwise) |s| (try self.scoped(s));
            return;
        }
        const cond = try self.expr(x.cond);
        const before = self.snapshot();
        const yes = self.f.block();
        const no = self.f.block();
        self.f.finish(self.bb, x.cond.span, .{ .branch = .{ .cond, .yes = .{ .target = yes }, .no = .{ .target = no }, .cover = x.cond } });
        var exits: RawList(Exit) = .{};
        defer exits.deinit(self.f.a);
        try self.path(yes, x.then, before, &exits);
        try self.path(no, x.otherwise, before, &exits);
        try self.merge(exits.items, span);
    }

    fn dispatch(self: *Builder, sw: hir.Switch, span: Span) !void {
        if (!ir.switch_key(sw.subject.ty)) return error.switch_key;
        const subject = try self.expr(sw.subject);
        const before = self.snapshot();
        const cases = mem.alloc(self.f.a, ir.Case, sw.cases.len);
        for cs, i in sw.cases, [0..) {
            cases[i] = .{ .target = self.f.block(), .values = cs.values, .errors = cs.errors, .ranges = cs.ranges, .hint = cs.hint };
        }
        const otherwise = self.f.block();
        self.f.finish(self.bb, span, .{ .switch_ = .{ .subject, .cases, .otherwise, .otherwise_hint = sw.otherwise_hint } });
        var exits: RawList(Exit) = .{};
        defer exits.deinit(self.f.a);
        for cs, i in sw.cases, [0..) { (try self.path(cases[i].target, cs.body, before, &exits)); }
        if (sw.otherwise) |s| {
            try self.path(otherwise, s, before, &exits);
        } else {
            self.bb = otherwise;
            self.f.finish(otherwise, span, .missing_case);
        }
        try self.merge(exits.items, span);
    }

    // 一个跳转的目标可能有多个前驱，等所有路径都走过后再由 merge 写出边和块参数。
    fn jump(self: *Builder, target: *hir.While, is_break: bool) !void {
        self.exits += 1;
        var i = self.loops.items.len;
        while (i != 0) {
            i -= 1;
            if (self.loops.items[i].target != target) continue;
            try self.cleanup(self.loops.items[i].cleanup_start, .no);
            if (!self.open()) return;
            const active = &self.loops.items[i];
            if (!is_break and (active.in_step or target.once)) return error.continue_target;
            const exits = if (is_break) &active.breaks else &active.continues;
            exits.push(self.f.a, .{ .block = self.bb, .values = self.snapshot()[0..active.count] });
            self.bb = unbound;
            return;
        }
        return error.jump_target;
    }

    fn loop(self: *Builder, w: *hir.While, span: Span) !void {
        const body = w.body ?? return error.loop;
        const attrs: ?*hir.While = if (w.unroll != 0 or w.vectorize >= 0) w else null; // @vectorize(.independent) 的访问组老路径也不生成
        const slot = self.loops.items.len;
        self.loops.push(self.f.a, .{ .target = w, .count = self.locals.items.len, .cleanup_start = self.cleanups.items.len });
        defer _ = self.loops.pop();
        // 字符串和带守卫的 switch 只有出口，没有回边。
        if (w.once) {
            if (w.cond != null or w.cont != null) {
                self.note = "once with a condition or a step";
                return error.loop;
            }
            try self.scoped(body);
            if (self.open()) (try self.jump(w, true));
            try self.merge(self.loops.items[slot].breaks.items, span);
            return;
        }
        const outer_fast = self.f.fast;
        defer self.f.fast = outer_fast; // 循环属性的浮点模式只管循环里
        if (w.float_mode != 0) self.f.fast = w.float_mode == 1;
        const head = self.f.block();
        var entry = List(Id).init(self.f.a);
        var carried = List(usize).init(self.f.a);
        defer carried.deinit();
        for *b, i in self.locals.items, [0..) {
            // 分派表达式的隐藏结果只在 break 路径赋值，不能当成初始值带进循环。
            if (!b.local.is_mut or b.local.needs_storage or b.id == unbound) continue;
            entry.push(b.id);
            carried.push(i);
            b.id = self.f.put(head, b.local.ty, span, .param);
        }
        self.f.finish(self.bb, span, .{ .jump = .{ .target = head, .args = entry.to_owned_slice() } });
        self.bb = head;
        if (w.cond) |test| {
            const cond = try self.expr(test);
            const enter = self.f.block();
            const leave = self.f.block();
            self.f.finish(self.bb, test.span, .{ .branch = .{ .cond, .yes = .{ .target = enter }, .no = .{ .target = leave }, .cover = test } });
            self.loops.items[slot].breaks.push(self.f.a, .{ .block = leave, .values = self.snapshot() });
            self.bb = enter;
        }
        self.count(body, body.span, body.span);
        try self.scoped(body);
        if (self.open()) (try self.jump(w, false));
        // 正常走完和显式 continue 都要恰好执行一次步进，包括闭区间的末次检查。
        if (self.loops.items[slot].continues.items.len != 0) {
            try self.merge(self.loops.items[slot].continues.items, span);
            self.loops.items[slot].in_step = true;
            if (w.cont) |step| {
                // 每轮的捕获都在所有 continue 之前定义。只给步进恢复它们，不能把体内局部量带到下一轮。
                const count = self.locals.items.len;
                const scope = self.f.scope;
                const captures = self.loops.items[slot].captures.items;
                if (captures.len != 0) {
                    self.locals.append_slice(self.f.a, captures);
                    self.f.scope = self.loops.items[slot].capture_scope;
                }
                self.count(step, step.span, step.span);
                try self.scoped(step);
                self.locals.items = self.locals.items[0..count];
                self.f.scope = scope;
            }
            if (self.open()) {
                const back = mem.alloc(self.f.a, Id, carried.items.len);
                for index, k in carried.items, [0..) { back[k] = self.locals.items[index].id; }
                self.f.finish(self.bb, span, .{ .jump = .{ .target = head, .args = back, .latch = attrs } });
            }
        }
        try self.merge(self.loops.items[slot].breaks.items, span);
    }

    fn block(self: *Builder, blk: *hir.Block) !void {
        if (blk.inlined) |callee| self.f.enter(blk.call_site, callee);
        const start = self.cleanups.items.len;
        defer self.cleanups.items = self.cleanups.items[0..start];
        const items = blk.stmts.items;
        for s, i in items, [0..) {
            if (!self.open()) break;
            const before = self.exits;
            try self.stmt(s);
            // 这条语句里有跳出：后面剩下的语句另一段计数，区域从这条的末尾开始（同老路径）
            if (self.exits != before and i + 1 < items.len) self.count(&items[i + 1], .{ .unit = s.span.unit, .begin = s.span.end, .end = s.span.end }, blk.span);
        }
        if (self.open()) (try self.cleanup(start, .no));
    }

    fn stmt(self: *Builder, s: *hir.Stmt) !void {
        switch (s.data) {
            .expr => |x| _ = try self.evaluate(x),
            .same_len => |x| {
                // 不检查时不求值额外的长度表达式，和直接生成路径保持相同的副作用。
                if (!self.checks) return;
                const first = try self.expr(x.a);
                const other = try self.expr(x.b);
                _ = self.f.put(self.bb, self.types.void_t, s.span, .{ .same_len = .{ .first, .other } });
            },
            .err_trace => |begin| _ = self.f.put(self.bb, self.types.void_t, s.span, .{ .trace = begin }),
            .scope_exit => |d| self.cleanups.push(self.f.a, .{ .action = d.action, .on_error = d.on_error, .scope = self.f.scope }),
            .return_ => |r| (try self.return_stmt(s.span, r)),
            .block => |blk| {
                if (blk.flat) { // 解构声明：拆出来的变量留在这一层
                    for x in blk.stmts.items {
                        if (!self.open()) break;
                        try self.stmt(x);
                    }
                    return;
                }
                const scope = self.f.scope;
                const count = self.locals.items.len;
                defer {
                    self.locals.items = self.locals.items[0..count];
                    self.f.scope = scope;
                }
                try self.block(blk);
            },
            .switch_ => |sw| (try self.dispatch(sw, s.span)),
            .if_ => |x| (try self.branch(x, s.span)),
            .while_ => |w| (try self.loop(w, s.span)),
            .break_ => |br| {
                try self.jump(br.target, true);
            },
            .continue_ => |w| (try self.jump(w, false)),
            .unreachable_ => {
                self.exits += 1;
                self.f.finish(self.bb, s.span, .unreachable_);
            },
            .var_ => |v| {
                const l = v.local;
                if (!ir.passable(l.ty)) {
                    self.unsupported(l.ty);
                    return error.local;
                }
                const init: ?Id = if (v.init) |x| try self.expr(x) else null;
                var b = Binding{ .local = l, .id = init ?? unbound };
                // 初值表达式中的调用尚不能看见接收变量。隐藏的分支结果保持未绑定，直到各支赋值。
                if (!l.hidden and l.name != "_") self.f.enter(l.span);
                if (l.needs_storage) {
                    b.id = self.f.put(self.bb, l.ty, s.span, .{ .slot = .{ .local = l, .init } });
                } else if (init != null) {
                    self.bind(&b, init, true, s.span);
                } else if (!l.hidden) return error.undefined_local;
                self.locals.push(self.f.a, b);
                if (l.step_capture) {
                    if (self.loops.items.len == 0 or l.is_mut) {
                        self.note = "mutable step capture";
                        return error.loop;
                    }
                    const loop = &self.loops.items[^1];
                    loop.captures.push(self.f.a, b);
                    loop.capture_scope = self.f.scope;
                }
            },
            .assign => |x| {
                if (x.lhs.data != .local or x.lhs.data.local.needs_storage) {
                    const dst = try self.address(x.lhs);
                    if (x.rhs.data == .undef) return; // = undefined：不写（内存里是什么就是什么，同老路径）
                    self.write(dst, try self.expr(x.rhs), s.span);
                    return;
                }
                const rhs = try self.expr(x.rhs);
                self.bind(try self.find(x.lhs.data.local), rhs, false, s.span);
            },
            .compound_assign => |x| {
                const local = x.lhs.data == .local and !x.lhs.data.local.needs_storage;
                const dst = if (local) (try self.find(x.lhs.data.local)).id else try self.address(x.lhs);
                if (dst == unbound) return error.undefined_local;
                const lhs = if (local) dst else self.f.put(self.bb, x.lhs.ty, x.lhs.span, .{ .load = dst });
                const rhs = try self.expr(x.rhs);
                const value = try self.binary(x.lhs.ty, x.op, lhs, rhs, s.span);
                if (local) self.bind(try self.find(x.lhs.data.local), value, false, s.span) else self.write(dst, value, s.span);
            },
            else => return error.statement,
        }
    }
};

// note：退回时补充说明（哪个类型、哪个内建）；cover：插覆盖率的计数
pub fn lower(a: mem.Allocator, src: *hir.Function, types: *const TypeTable, checks: bool, note: ?*[]const u8 = null, cover: bool = false) !ir.Function {
    const sig = src.ty.!.data.function;
    if ((!ir.result(sig.ret) and sig.ret.data != .noreturn) or src.variadic) return error.signature;
    var f = ir.Function{ .a, .name = src.symbol, .args = sig.params, .ret = sig.ret, .fast = src.fast_math ?? false };
    var builder = Builder{ .f = &f, .bb = f.block(), .types, .checks, .cover };
    errdefer if (note) |n| { n.* = builder.note; };
    for p in src.params {
        if (!ir.passable(p.ty)) {
            builder.unsupported(p.ty);
            return error.parameter;
        }
        const id = f.put(0, p.ty, p.span, .param);
        const binding = if (p.needs_storage) f.put(0, p.ty, p.span, .{ .slot = .{ .local = p, .init = id } }) else id;
        builder.locals.push(a, .{ .local = p, .id = binding });
    }
    try builder.block(src.body.!);
    if (builder.open()) {
        if (src.naked) { // 裸函数：汇编自己返回，末尾是 unreachable（同 clang）
            f.finish(builder.bb, src.body.!.span, .unreachable_);
            return f;
        }
        if (sig.ret.data != .void_) return error.fallthrough;
        f.finish(builder.bb, src.body.!.span, .ret_void);
    }
    return f;
}

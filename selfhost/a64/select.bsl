// AArch64 的选指令（plan ⑨ 的第一版，照 x64 最早的做法）：每个 BIR 的值一个 8 字节的栈槽（相对序言以后的 sp：正的偏移，
// 按 8 缩放的读写够到 32 KiB；更大的帧退回 LLVM），运算时读进 x9 … x15、
// 算完存回；值在槽里都是扩展好的 64 位（有符号的符号扩展、无符号的零扩展），比较直接按 64 位比。
// 帧：stp x29, x30, [sp, #-16]!；mov x29, sp；sub sp, sp, #N …… 出口 mov sp, x29；ldp x29, x30, [sp], #16；ret（返回都跳到出口）。
// 现在收：≤ 64 位的整数（含 bool、指针、枚举、错误集）的常量、算术（debug 档查溢出、除以零、移位量，同 x64 的 binary）、比较、
// f32 / f64 的常量、加减乘除、比较、和整数之间的转换（浮点的槽里是位模式），局部变量和指针的读写、指针和整数之间的转换、
// 直接调用（AAPCS64：整数的参数、返回值在 x0 …、浮点的在 v0 …，各至多 8 个）、跳转、条件跳转、整数的 switch、返回、
// 不可达；别的给 error.unsupported、原因在 why（按函数退回 LLVM）
import std.core.mem;
import std.core.fmt;
import std.core.collections.{ArenaList, RawList};
import std.core.io.{BytesWriter};
import basalt.bir.ir;
import basalt.front.hir;
import basalt.front.types;
import basalt.front.types.{Type};
import basalt.front.checker.{Span};
import basalt.mc.env.{Env};
import basalt.mc.object.{Line, Frame};
import .encode.{Asm, Reg, Vreg, Fp, Cond, Width, Label};
import .encode;

const Int = struct { bits: u32, signed: bool };
const Kind = union(enum) { int: Int, float: Fp };
const ptr_int = Int{ .bits = 64, .signed = false };
// panic 的那一路：plain 是 bs_panic(消息, 文件, 行)；index 是 bs_panic_index(下标, 长度, 文件, 行)，下标、长度跳过去以前放在 x16、x17
const PanicKind = enum { plain, index };
const Panic = struct { label: Label, kind: PanicKind = .plain, msg: []const u8, span: Span };
const arg_regs = [_]Reg{ .x0, .x1, .x2, .x3, .x4, .x5, .x6, .x7 };
const farg_regs = [_]Vreg{ .v0, .v1, .v2, .v3, .v4, .v5, .v6, .v7 };

pub fn function(arena: *mem.Arena, env: Env, f: *const ir.Function, src: *hir.Function, order: []const ir.Id, name: []const u8, global: bool, why: *[]const u8) !void {
    var s = Sel{ .arena, .env, .f, .a = Asm.init(arena), .why, .panics = arena.list(Panic), .rows = arena.list(Line) };
    try s.run(src, order);
    const decl = env.where (env.ctx, .{ .unit = src.unit, .begin = src.decl.name_span.begin, .end = src.decl.name_span.end });
    env.module.add(name, global, s.a.bytes(), s.a.relocs.items(), s.frame(), .{ .file = decl.file, .line = decl.line, .rows = s.rows.items() });
}

const Sel = struct {
    arena: *mem.Arena,
    env: Env,
    f: *const ir.Function,
    src: *hir.Function = undefined,
    entry: ir.Id = 0,
    a: Asm,
    why: *[]const u8,
    panics: ArenaList(Panic),
    rows: ArenaList(Line),
    kinds: []?Kind = &.{}, // null：没有值（void）
    cells: []i32 = &.{}, // 值的槽：sp + cells[id]
    stores: []i32 = &.{}, // .slot（局部变量的存储）：sp + stores[id]
    blocks: []Label = &.{},
    exit: Label = 0,
    stack: u32 = 0,
    epilogue: u32 = 0,
    last_line: u32 = 0,

    fn no(self: *Sel, why: []const u8) anyerror {
        self.why.* = why;
        return error.unsupported;
    }

    fn size_of(self: *Sel, t: *Type) u32 {
        return types.type_size(self.env.layout, t) as u32;
    }

    fn kind_of(self: *Sel, t: *Type) !?Kind {
        switch (t.data) {
            .void_, .noreturn => return null,
            .bool_ => return Kind{ .int = .{ .bits = 1, .signed = false } },
            .pointer => return Kind{ .int = ptr_int },
            .error_set => return Kind{ .int = .{ .bits = 16, .signed = false } },
            .int, .enum_ => {
                const info = types.int_repr(t).!.data.int;
                if (info.bits > 64) return self.no("a64: integer wider than 64 bits");
                return Kind{ .int = .{ .bits = info.bits, .signed = info.is_signed } };
            },
            .float => |fk| return switch (fk) {
                .f32 => Kind{ .float = .s },
                .f64 => Kind{ .float = .d },
                else => self.no("a64: f16 / bf16 / f80 / f128"),
            },
            .optional => |e| {
                if (e.data == .pointer) return Kind{ .int = ptr_int };
                return self.no("a64: optional");
            },
            else => return self.no(fmt.alloc_print(self.arena.allocator(), $"a64: type {#tag_name(t.data)}")),
        }
    }

    fn run(self: *Sel, src: *hir.Function, order: []const ir.Id) !void {
        const al = self.arena.allocator();
        const n = self.f.values.items.len;
        self.kinds = mem.alloc(al, ?Kind, n);
        self.cells = mem.alloc(al, i32, n);
        self.stores = mem.alloc(al, i32, n);
        // 每个值的种类、槽；局部变量的存储另占（按它的大小，8 对齐）
        var top: u32 = 0;
        for v, id in self.f.values.items, [0..) {
            self.kinds[id] = switch (v.op) {
                .address => Kind{ .int = ptr_int }, // 值是地址（ty 是所指的值）
                .store, .slot => null,
                else => try self.kind_of(v.ty),
            };
            if (self.kinds[id] != null) {
                self.cells[id] = top as i32;
                top += 8;
            }
            if (v.op == .slot) { // 局部变量的存储：多大都行（聚合的只经地址读写里面的标量），先只认至多 8 对齐的
                if (types.type_align(self.env.layout, v.ty) > 8) return self.no("a64: local aligned to more than 8");
                self.stores[id] = top as i32;
                top += (self.size_of(v.ty) + 7) & ~(7 as u32);
            }
        }
        // 用到的值都得有槽（地址的基址是 .slot 的不算：那是局部变量的存储）
        var ops = RawList(ir.Id){};
        defer ops.deinit(al);
        for b in order {
            for id in self.f.blocks.items[b].body.items {
                ops.clear();
                const op = self.f.values.items[id].op;
                if (op == .address and op.address.base == .slot) continue;
                ir.value_operands(self.f, id, &ops, al);
                for o in ops.items {
                    if (self.kinds[o] == null) return self.no(fmt.alloc_print(al, $"a64: {#tag_name(op)} reads a value without a slot"));
                }
            }
        }
        const ret_ty = src.ty.!.data.function.ret;
        _ = try self.kind_of(ret_ty);
        self.stack = (top + 15) & ~(15 as u32);
        if (self.stack > 32752) return self.no("a64: frame larger than 32 KiB");
        self.blocks = mem.alloc(al, Label, self.f.blocks.items.len);
        for *l in self.blocks { l.* = self.a.label(); }
        self.exit = self.a.label();
        // 序言
        self.a.stp(.x29, .x30, .sp, -16, .pre);
        self.a.mov_rr(.x, .x29, .sp);
        if (self.stack != 0) self.adjust_sp(true, self.stack);
        // 形参：入口块的参数，按顺序在 x0 … x7
        self.src = src;
        self.entry = order[0];
        const entry = &self.f.blocks.items[order[0]];
        var ni: usize = 0;
        var nf: usize = 0;
        for id in entry.params.items {
            const k = self.kinds[id] ?? return self.no("a64: parameter without a value"); // void 的形参：C 的约定里不占位置，先不收
            switch (k) {
                .int => |ik| {
                    if (ni == arg_regs.len) return self.no("a64: more than 8 integer parameters");
                    self.canon(arg_regs[ni], ik); // AAPCS64 不管窄于 64 位的参数的高位：按自己的样子扩展
                    self.put(id, arg_regs[ni]);
                    ni += 1;
                },
                .float => {
                    if (nf == farg_regs.len) return self.no("a64: more than 8 float parameters");
                    self.fput(id, farg_regs[nf]);
                    nf += 1;
                },
            }
        }
        for b in order {
            self.a.bind(self.blocks[b]);
            const blk = &self.f.blocks.items[b];
            for id in blk.body.items { try self.value(id); }
            try self.term(blk.end, blk.span);
        }
        // 出口
        self.a.bind(self.exit);
        self.epilogue = self.a.pos();
        self.a.mov_rr(.x, .sp, .x29);
        self.a.ldp(.x29, .x30, .sp, 16, .post);
        self.a.ret();
        for p in self.panics.items() { self.panic_call(p); }
        self.a.finish() catch return self.no("a64: branch out of range");
    }

    // sp ± n（n 放不进立即数时经 x16）
    fn adjust_sp(self: *Sel, sub: bool, n: u32) void {
        if (if (sub) self.a.sub_imm(.x, .sp, .sp, n as u64) else self.a.add_imm(.x, .sp, .sp, n as u64)) return;
        self.a.mov_imm(.x, .x16, n as u64);
        if (sub) self.a.sub_rr(.x, .sp, .sp, .x16) else self.a.add_rr(.x, .sp, .sp, .x16);
    }

    // 展开信息：stp 以后 CFA = sp + 16、x29 在 CFA - 16、x30 在 CFA - 8；mov x29, sp 以后按 x29 算；出口的 ldp 以后回到 sp
    fn frame(self: *Sel) Frame {
        var cfi = BytesWriter.init(self.arena.allocator());
        cfi.byte(0x40 | 1); // advance 4 字节（代码对齐是 4）
        cfi.add(&.{ 0x0e, 16 }); // def_cfa_offset 16
        cfi.add(&.{ 0x9d, 2 }); // offset x29, 2 * -8
        cfi.add(&.{ 0x9e, 1 }); // offset x30, 1 * -8
        cfi.byte(0x40 | 1);
        cfi.add(&.{ 0x0c, 29, 16 }); // def_cfa x29, 16
        advance(&cfi, self.epilogue / 4); // 从第 8 字节到出口的 ldp 以后（出口 + 8）
        cfi.add(&.{ 0x0c, 31, 0 }); // def_cfa sp, 0
        return .{ .cfi = cfi.data(), .var_bias = 0, .var_dwarf_reg = 31, .dbg_start = 8 + (if (self.stack != 0) 4 else 0), .epilogue = self.epilogue };
    }

    // ------------------------------------------------------------ 槽

    fn get(self: *Sel, r: Reg, id: ir.Id) void {
        if (!self.a.load(.x, r, .sp, self.cells[id] as i64)) unreachable; // run 查过帧的大小
    }

    fn put(self: *Sel, id: ir.Id, r: Reg) void {
        if (!self.a.store(.x, r, .sp, self.cells[id] as i64)) unreachable;
    }

    // 浮点的值：槽里是位模式（s 在低 4 字节）
    fn fget(self: *Sel, v: Vreg, id: ir.Id) void {
        if (!self.a.fload(self.kinds[id].!.float, v, .sp, self.cells[id] as i64)) unreachable;
    }

    fn fput(self: *Sel, id: ir.Id, v: Vreg) void {
        if (!self.a.fstore(self.kinds[id].!.float, v, .sp, self.cells[id] as i64)) unreachable;
    }

    fn float_of(self: *Sel, id: ir.Id) ?Fp {
        const k = self.kinds[id] ?? return null;
        return if (k == .float) k.float else null;
    }

    // 整数的操作数（浮点的、没有值的给 error.unsupported）
    fn int_of(self: *Sel, id: ir.Id) !Int {
        const k = self.kinds[id] ?? return self.no("a64: operand without a value");
        return switch (k) {
            .int => |i| i,
            .float => self.no("a64: float where an integer is expected"),
        };
    }

    // r 的低 bits 位扩展回 64 位（截断：回绕的运算、移位以后）
    fn canon(self: *Sel, r: Reg, k: Int) void {
        if (k.bits >= 64) return;
        if (k.bits == 1) { // bool：只看最低位
            _ = self.a.and_imm(.x, r, r, 1);
            return;
        }
        if (k.signed) self.a.sbfx(.x, r, r, 0, k.bits) else self.a.ubfx(.x, r, r, 0, k.bits);
    }

    // r 放不进 bits 位时 panic（msg）
    fn check_fits(self: *Sel, r: Reg, k: Int, msg: []const u8, span: Span) void {
        if (k.bits >= 64) return;
        if (k.signed) {
            self.a.sbfx(.x, .x15, r, 0, k.bits);
            self.a.cmp_rr(.x, .x15, r);
            self.a.b_cond(.ne, self.panic_label(msg, span));
        } else {
            self.a.shift_ri(.x, .lsr, .x15, r, k.bits);
            self.a.cbnz(.x, .x15, self.panic_label(msg, span));
        }
    }

    fn panic_label(self: *Sel, msg: []const u8, span: Span) Label {
        const l = self.a.label();
        self.panics.push(.{ .label = l, .msg, .span });
        return l;
    }

    // bs_panic(消息, 文件, 行)：不回来
    fn panic_call(self: *Sel, p: Panic) void {
        const m = self.env.module;
        const w = self.env.where (self.env.ctx, p.span);
        self.a.bind(p.label);
        switch (p.kind) {
            .plain => {
                self.a.address_of(.x0, m.string(p.msg), 0);
                self.a.address_of(.x1, m.string(w.file), 0);
                self.a.mov_imm(.w, .x2, w.line as u64);
                self.a.bl_symbol(m.symbol("bs_panic"));
            },
            .index => {
                self.a.mov_rr(.x, .x0, .x16);
                self.a.mov_rr(.x, .x1, .x17);
                self.a.address_of(.x2, m.string(w.file), 0);
                self.a.mov_imm(.w, .x3, w.line as u64);
                self.a.bl_symbol(m.symbol("bs_panic_index"));
            },
        }
        self.a.brk(1);
    }

    // 行号：值的位置换行了就记一行
    fn mark(self: *Sel, span: Span) void {
        if (span.end == 0) return;
        const w = self.env.where (self.env.ctx, span);
        if (w.line == self.last_line or w.line == 0) return;
        self.last_line = w.line;
        self.rows.push(.{ .offset = self.a.pos(), .file = w.file, .line = w.line });
    }

    // ------------------------------------------------------------ 值

    fn value(self: *Sel, id: ir.Id) !void {
        const v = &self.f.values.items[id];
        self.mark(v.span);
        switch (v.op) {
            .int => |x| {
                self.a.mov_imm(.x, .x9, #trunc(u64, #bit_cast(u512, x)));
                self.put(id, .x9);
            },
            .bool_ => |x| {
                self.a.mov_imm(.x, .x9, if (x) 1 else 0);
                self.put(id, .x9);
            },
            .float_bits => |bits| {
                self.a.mov_imm(.x, .x9, #trunc(u64, bits)); // f32 的在低 32 位（小端：s 读低 4 字节）
                self.put(id, .x9);
            },
            .int_from_ptr, .ptr_from_int, .ptr_cast, .const_cast => |x| {
                self.get(.x9, x);
                if (self.kinds[id]) |k| if (k == .int) self.canon(.x9, k.int);
                self.put(id, .x9);
            },
            .int_to_float => |x| {
                const k = try self.int_of(x);
                const f = self.float_of(id) ?? return self.no("a64: int_to_float target");
                self.get(.x9, x);
                if (k.signed) self.a.scvtf(f, .x, .v0, .x9) else self.a.ucvtf(f, .x, .v0, .x9);
                self.fput(id, .v0);
            },
            .float_to_int_sat => |x| try self.float_to_int(id, x),
            .float_resize => |x| {
                const from = self.float_of(x) ?? return self.no("a64: float_resize source");
                const to = self.float_of(id) ?? return self.no("a64: float_resize target");
                self.fget(.v0, x);
                if (from != to) self.a.fcvt(to, from, .v0, .v0);
                self.fput(id, .v0);
            },
            .bit_cast => |x| {
                const from = self.kinds[x] ?? return self.no("a64: bit_cast operand");
                const to = self.kinds[id] ?? return self.no("a64: bit_cast target");
                if (from == .float and from.float == .s and to == .int) { // 槽里 f32 只有低 4 字节是它：零扩展再按整数的样子扩展
                    if (!self.a.load(.w, .x9, .sp, self.cells[x] as i64)) unreachable;
                } else self.get(.x9, x);
                if (to == .int) self.canon(.x9, to.int);
                self.put(id, .x9);
            },
            .ref, .freeze, .bool_to_int => |x| {
                self.get(.x9, x);
                self.put(id, .x9);
            },
            .expect => |x| {
                self.get(.x9, x.cond);
                self.put(id, .x9);
            },
            .poison, .unit => {},
            .bind => |x| if (self.kinds[id] != null) { // 绑定当值就是绑上的那个值
                self.get(.x9, x.value);
                self.put(id, .x9);
            },
            .slot => |x| {
                // 形参的存储里是传进来的值（同 bir：形参沿用序言建的槽）；debug 档没初值的填 0xAA（同 bir 的 fill）
                const init: ?ir.Id = if (x.local.is_param) self.param_value(x.local) else x.init;
                const size = self.size_of(v.ty);
                if (init) |i| {
                    if (self.kinds[i] == null) return self.no("a64: aggregate initial value");
                    self.get(.x9, i);
                    self.store_bytes(.x9, .sp, self.stores[id], size);
                } else if (self.env.checks) {
                    self.a.mov_imm(.x, .x9, 0xAAAAAAAAAAAAAAAA);
                    var off: u32 = 0;
                    while (off < size) : (off += 8) self.store_bytes(.x9, .sp, self.stores[id] + (off as i32), 8); // 存储按 8 字节取整，整格填
                }
            },
            .array_len => |x| {
                const t = self.f.values.items[x].ty;
                if (t.data != .array) return self.no("a64: array_len of a non-array");
                self.a.mov_imm(.x, .x9, t.data.array.len);
                self.put(id, .x9);
            },
            .address => |x| try self.address(id, x, v.span),
            .load => |p| {
                if (self.kinds[id] == null) return self.no("a64: aggregate load");
                const signed = if (self.kinds[id]) |k| k == .int and k.int.signed else false;
                self.get(.x10, p);
                self.load_bytes(.x9, .x10, 0, self.size_of(v.ty), signed);
                self.put(id, .x9);
            },
            .store => |x| {
                self.get(.x10, x.address);
                self.get(.x9, x.value);
                self.store_bytes(.x9, .x10, 0, self.size_of(self.f.values.items[x.value].ty));
            },
            .resize => |x| try self.resize(id, x.value, x.checked, v.span),
            .enum_cast => |x| {
                if (x.checked and self.env.checks) return self.no("a64: checked enum cast");
                try self.resize(id, x.value, false, v.span);
            },
            .binary => |x| try self.binary(id, x, v.span),
            .unary => |x| try self.unary(id, x, v.span),
            .cmp => |x| {
                if (self.float_of(x.lhs)) |f| { // 无序（NaN）时只有 != 成立：mi / ls / gt / ge 在无序时都不成立
                    self.fget(.v0, x.lhs);
                    self.fget(.v1, x.rhs);
                    self.a.fcmp(f, .v0, .v1);
                    const fc: Cond = switch (x.op) {
                        .eq => .eq,
                        .ne => .ne,
                        .lt => .mi,
                        .le => .ls,
                        .gt => .gt,
                        .ge => .ge,
                    };
                    self.a.cset(.x, .x9, fc);
                    self.put(id, .x9);
                    return;
                }
                const k = try self.int_of(x.lhs);
                self.get(.x9, x.lhs);
                self.get(.x10, x.rhs);
                self.a.cmp_rr(.x, .x9, .x10);
                const c: Cond = switch (x.op) {
                    .eq => .eq,
                    .ne => .ne,
                    .lt => if (k.signed) .lt else .lo,
                    .le => if (k.signed) .le else .ls,
                    .gt => if (k.signed) .gt else .hi,
                    .ge => if (k.signed) .ge else .hs,
                };
                self.a.cset(.x, .x9, c);
                self.put(id, .x9);
            },
            .call => |c| try self.call(id, c),
            else => return self.no(fmt.alloc_print(self.arena.allocator(), $"a64: {#tag_name(v.op)}")),
        }
    }

    // 形参 l 的值（入口块的参数）
    fn param_value(self: *Sel, l: *hir.Local) ?ir.Id {
        for p, i in self.src.params, [0..) {
            if (p == l) return self.f.blocks.items[self.entry].params.items[i];
        }
        return null;
    }

    // 整数之间：值都是扩好的 64 位，变宽、符号不变或者从无符号来就是拷贝；checked 时 debug 档查装不装得下（同 x64 的 resize、ops.resize）
    fn resize(self: *Sel, id: ir.Id, from: ir.Id, checked: bool, span: Span) !void {
        const fk = try self.int_of(from);
        const tk = try self.int_of(id);
        const check = checked and self.env.checks;
        self.get(.x9, from);
        if (check) {
            if (tk.bits < fk.bits) {
                self.check_fits(.x9, tk, "integer cast doesn't fit", span);
            } else if (fk.signed and !tk.signed) {
                self.a.tbnz(.x9, 63, self.panic_label("integer cast doesn't fit", span));
            } else if (!fk.signed and tk.signed and tk.bits == fk.bits) {
                self.check_fits(.x9, .{ .bits = tk.bits, .signed = true }, "integer cast doesn't fit", span);
            }
        }
        self.canon(.x9, tk);
        self.put(id, .x9);
    }

    // 浮点转整数：向零截断、越界饱和、NaN 取零（同 llvm.fpto[su]i.sat）。fcvtz[su] 到 32 / 64 位本来就这样；8、16 位的先到 32 位再夹住
    fn float_to_int(self: *Sel, id: ir.Id, x: ir.Id) !void {
        const f = self.float_of(x) ?? return self.no("a64: float_to_int source");
        const k = try self.int_of(id);
        self.fget(.v0, x);
        const sz: encode.Size = if (k.bits > 32) .x else .w;
        if (k.signed) self.a.fcvtzs(sz, f, .x9, .v0) else self.a.fcvtzu(sz, f, .x9, .v0);
        if (k.bits < 32) {
            const hi: i64 = if (k.signed) ((1 as i64) << ((k.bits - 1) as u6)) - 1 else ((1 as i64) << (k.bits as u6)) - 1;
            const lo: i64 = if (k.signed) -((1 as i64) << ((k.bits - 1) as u6)) else 0;
            if (k.signed) self.a.sext(.x, .x9, .x9, .w);
            self.a.mov_imm(.x, .x10, #bit_cast(u64, hi));
            self.a.cmp_rr(.x, .x9, .x10);
            self.a.csel(.x, .x9, .x10, .x9, .gt);
            self.a.mov_imm(.x, .x10, #bit_cast(u64, lo));
            self.a.cmp_rr(.x, .x9, .x10);
            self.a.csel(.x, .x9, .x10, .x9, .lt);
        } else if (k.signed and k.bits == 32) self.a.sext(.x, .x9, .x9, .w);
        self.put(id, .x9);
    }

    // 地址：基址（局部变量的存储、全局变量、指针、数组的存储），再加下标、字段的偏移（同 x64 的 address）
    fn address(self: *Sel, id: ir.Id, loc: ir.Address, span: Span) !void {
        var elem: *Type = undefined;
        switch (loc.base) {
            .slot => |sl| {
                elem = self.f.values.items[sl].ty;
                _ = self.a.add_imm(.x, .x9, .sp, self.stores[sl] as u64);
            },
            .global => |g| {
                if (g.is_threadlocal) return self.no("a64: thread-local global");
                elem = g.ty.!;
                self.a.address_of(.x9, self.env.module.symbol(self.env.global_name(self.env.ctx, g)), 0);
            },
            .value => |b| {
                const t = self.f.values.items[b].ty;
                if (t.data != .pointer) return self.no("a64: address through a non-pointer");
                elem = ir.element(t) ?? return self.no("a64: address base");
                self.get(.x9, b);
                if (loc.index) |index| {
                    self.get(.x10, index);
                    self.scaled_add(.x9, .x10, self.size_of(elem));
                }
            },
            .array => |b| { // 数组（的存储）里的第 i 个：debug 档查下标
                const t = self.f.values.items[b].ty;
                if (t.data != .array) return self.no("a64: element of a non-array");
                elem = t.data.array.elem;
                const index = loc.index ?? return self.no("a64: array base without index");
                self.get(.x9, b);
                self.get(.x10, index);
                if (loc.checked and self.env.checks) {
                    self.a.mov_imm(.x, .x17, t.data.array.len);
                    self.a.cmp_rr(.x, .x10, .x17);
                    self.a.mov_rr(.x, .x16, .x10);
                    const l = self.a.label();
                    self.panics.push(.{ .label = l, .kind = .index, .msg = "", .span });
                    self.a.b_cond(.hs, l);
                }
                self.scaled_add(.x9, .x10, self.size_of(elem));
            },
            else => return self.no("a64: address base"),
        }
        for n in loc.fields {
            if (elem.data != .struct_) return self.no("a64: field of a non-struct");
            const st = elem.data.struct_;
            if (st.backing != null) return self.no("a64: packed struct field");
            const off = types.field_offset(self.env.layout, st, n);
            if (off != 0 and !self.a.add_imm(.x, .x9, .x9, off)) {
                self.a.mov_imm(.x, .x10, off);
                self.a.add_rr(.x, .x9, .x9, .x10);
            }
            elem = st.fields.items[n].ty;
        }
        self.put(id, .x9);
    }

    // d += i * size（i 被改掉）
    fn scaled_add(self: *Sel, d: Reg, i: Reg, size: u32) void {
        if (size == 0) return;
        if (size & (size - 1) == 0) {
            self.a.add_shifted(.x, d, d, i, .lsl, #ctz(size) as u32);
            return;
        }
        self.a.mov_imm(.x, .x11, size);
        self.a.madd(.x, d, i, .x11, d);
    }

    fn load_bytes(self: *Sel, rt: Reg, base: Reg, off: i32, size: u32, signed: bool) void {
        const w = Width.of(size);
        const ok = if (signed and size < 8) self.a.load_signed(w, .x, rt, base, off as i64) else self.a.load(w, rt, base, off as i64);
        if (!ok) #panic("a64: frame too large");
    }

    fn store_bytes(self: *Sel, rt: Reg, base: Reg, off: i32, size: u32) void {
        if (!self.a.store(Width.of(size), rt, base, off as i64)) #panic("a64: frame too large");
    }

    fn binary(self: *Sel, id: ir.Id, x: ir.Binary, span: Span) !void {
        if (x.checked) return self.no("a64: checked builtin");
        if (self.f.values.items[id].ty.data == .pointer) return self.no("a64: pointer arithmetic");
        if (self.float_of(id)) |f| { // 浮点只有加减乘除（同 ops.binop）
            self.fget(.v0, x.lhs);
            self.fget(.v1, x.rhs);
            switch (x.op) {
                .add => self.a.fadd(f, .v0, .v0, .v1),
                .sub => self.a.fsub(f, .v0, .v0, .v1),
                .mul => self.a.fmul(f, .v0, .v0, .v1),
                .div => self.a.fdiv(f, .v0, .v0, .v1),
                else => return self.no(fmt.alloc_print(self.arena.allocator(), $"a64: float {x.name()}")),
            }
            self.fput(id, .v0);
            return;
        }
        const k = try self.int_of(id);
        const checks = self.env.checks;
        self.get(.x9, x.lhs);
        self.get(.x10, x.rhs);
        switch (x.op) {
            .add, .sub, .add_wrap, .sub_wrap => {
                const sub = x.op == .sub or x.op == .sub_wrap;
                const plain = x.op == .add or x.op == .sub;
                if (plain and checks and k.bits == 64) {
                    if (sub) self.a.subs_rr(.x, .x9, .x9, .x10) else self.a.adds_rr(.x, .x9, .x9, .x10);
                    // 有符号看 V；无符号的加看进位（C），减看借位（C 清）
                    const c: Cond = if (k.signed) .vs else if (sub) .lo else .hs;
                    self.a.b_cond(c, self.panic_label("integer overflow", span));
                } else {
                    if (sub) self.a.sub_rr(.x, .x9, .x9, .x10) else self.a.add_rr(.x, .x9, .x9, .x10);
                    if (plain and checks) self.check_fits(.x9, k, "integer overflow", span);
                }
                self.canon(.x9, k);
            },
            .mul, .mul_wrap => {
                const plain = x.op == .mul;
                if (plain and checks and k.bits > 32) { // 64 位放不下乘积：高 64 位不是低 64 位的扩展
                    self.a.mul(.x, .x11, .x9, .x10);
                    if (k.signed) {
                        self.a.smulh(.x12, .x9, .x10);
                        self.a.shift_ri(.x, .asr, .x13, .x11, 63);
                        self.a.cmp_rr(.x, .x12, .x13);
                        self.a.b_cond(.ne, self.panic_label("integer overflow", span));
                    } else {
                        self.a.umulh(.x12, .x9, .x10);
                        self.a.cbnz(.x, .x12, self.panic_label("integer overflow", span));
                    }
                    self.a.mov_rr(.x, .x9, .x11);
                } else {
                    self.a.mul(.x, .x9, .x9, .x10);
                }
                if (plain and checks) self.check_fits(.x9, k, "integer overflow", span);
                self.canon(.x9, k);
            },
            .div, .rem => {
                // 除以 0 所有档都查；有符号的 x / -1 按回绕（AArch64 的 sdiv 本来就给回绕的商、不出异常，同 ops.binop）
                self.a.cbz(.x, .x10, self.panic_label("division by zero", span));
                if (k.signed) self.a.sdiv(.x, .x11, .x9, .x10) else self.a.udiv(.x, .x11, .x9, .x10);
                if (x.op == .rem) self.a.msub(.x, .x9, .x11, .x10, .x9) else self.a.mov_rr(.x, .x9, .x11);
                self.canon(.x9, k);
            },
            .band => self.a.and_rr(.x, .x9, .x9, .x10),
            .bor => self.a.orr_rr(.x, .x9, .x9, .x10),
            .bxor => self.a.eor_rr(.x, .x9, .x9, .x10),
            .shl, .shr => {
                // 移位量按无符号看：debug 档 >= 位数 panic，不然按位数取模（同 ops.binop）
                if (checks) {
                    if (!self.a.cmp_imm(.x, .x10, k.bits as u64)) unreachable;
                    self.a.b_cond(.hs, self.panic_label("shift amount is too large", span));
                } else if (k.bits & (k.bits - 1) == 0) {
                    _ = self.a.and_imm(.x, .x10, .x10, (k.bits - 1) as u64);
                } else {
                    self.a.mov_imm(.x, .x11, k.bits as u64);
                    self.a.udiv(.x, .x12, .x10, .x11);
                    self.a.msub(.x, .x10, .x12, .x11, .x10);
                }
                if (x.op == .shl) {
                    self.a.shift_rr(.x, .lsl, .x9, .x9, .x10);
                    self.canon(.x9, k);
                } else {
                    self.a.shift_rr(.x, if (k.signed) .asr else .lsr, .x9, .x9, .x10);
                }
            },
            else => return self.no(fmt.alloc_print(self.arena.allocator(), $"a64: {x.name()}")),
        }
        self.put(id, .x9);
    }

    fn unary(self: *Sel, id: ir.Id, x: ir.Unary, span: Span) !void {
        if (self.float_of(id)) |f| {
            if (x.op != .neg and x.op != .neg_wrap) return self.no("a64: float unary");
            self.fget(.v0, x.operand);
            self.a.fneg(f, .v0, .v0);
            self.fput(id, .v0);
            return;
        }
        const k = try self.int_of(id);
        self.get(.x9, x.operand);
        switch (x.op) {
            .neg, .neg_wrap => {
                if (x.op == .neg and self.env.checks and k.signed) {
                    if (k.bits == 64) {
                        self.a.subs_rr(.x, .x9, .zr, .x9);
                        self.a.b_cond(.vs, self.panic_label("integer overflow", span));
                    } else {
                        self.a.neg(.x, .x9, .x9);
                        self.check_fits(.x9, k, "integer overflow", span);
                    }
                } else self.a.neg(.x, .x9, .x9);
                self.canon(.x9, k);
            },
            .not => _ = self.a.eor_imm(.x, .x9, .x9, 1), // bool
            .bnot => {
                self.a.mvn(.x, .x9, .x9);
                self.canon(.x9, k);
            },
        }
        self.put(id, .x9);
    }

    // 直接调用：整数的实参按顺序放 x0 … x7，结果在 x0
    fn call(self: *Sel, id: ir.Id, c: ir.Call) !void {
        if (c.variadic) return self.no("a64: variadic call");
        const callee = switch (c.target) {
            .direct => |fp| fp,
            else => return self.no("a64: indirect call"),
        };
        const sig = c.sig.data.function;
        _ = try self.kind_of(sig.ret);
        var ni: usize = 0;
        var nf: usize = 0;
        for arg in c.args {
            const k = self.kinds[arg] ?? return self.no("a64: argument without a value");
            if (k == .float) {
                if (nf == farg_regs.len) return self.no("a64: more than 8 float arguments");
                self.fget(farg_regs[nf], arg);
                nf += 1;
            } else {
                if (ni == arg_regs.len) return self.no("a64: more than 8 integer arguments");
                self.get(arg_regs[ni], arg);
                ni += 1;
            }
        }
        self.a.bl_symbol(self.env.module.symbol(self.env.callee_name(self.env.ctx, callee)));
        if (self.kinds[id]) |k| switch (k) {
            .int => |ik| {
                self.canon(.x0, ik); // C 的约定只保证低位：按自己的样子扩展
                self.put(id, .x0);
            },
            .float => self.fput(id, .v0),
        };
    }

    // ------------------------------------------------------------ 块的结尾

    // 边：实参放进目标块的参数（先都读出来再写：参数之间可能互相是实参），跳过去
    fn edge(self: *Sel, e: ir.Edge) !void {
        const params = self.f.blocks.items[e.target].params.items;
        const temps = [_]Reg{ .x9, .x10, .x11, .x12, .x13, .x14 };
        if (e.args.len > temps.len) return self.no("a64: more than 6 block arguments");
        for arg, i in e.args, [0..) {
            if (self.kinds[params[i]] == null) continue; // 没有值的参数（void）不搬
            if (self.kinds[arg] == null) return self.no(fmt.alloc_print(self.arena.allocator(), $"a64: block argument {#tag_name(self.f.values.items[arg].op)} without a value"));
            self.get(temps[i], arg);
        }
        for p, i in params, [0..) {
            if (self.kinds[p] != null) self.put(p, temps[i]);
        }
        self.a.b(self.blocks[e.target]);
    }

    fn term(self: *Sel, t: ir.Term, span: Span) !void {
        switch (t) {
            .jump => |e| try self.edge(e),
            .branch => |b| {
                self.get(.x9, b.cond);
                const no = self.a.label();
                self.a.cbz(.x, .x9, no);
                try self.edge(b.yes);
                self.a.bind(no);
                try self.edge(b.no);
            },
            .switch_ => |sw| {
                self.get(.x9, sw.subject);
                for c in sw.cases {
                    if (c.ranges.len != 0 or c.errors.len != 0) return self.no("a64: switch with ranges or errors");
                    for v in c.values {
                        self.a.mov_imm(.x, .x10, #trunc(u64, #bit_cast(u512, v)));
                        self.a.cmp_rr(.x, .x9, .x10);
                        self.a.b_cond(.eq, self.blocks[c.target]);
                    }
                }
                self.a.b(self.blocks[sw.otherwise]);
            },
            .ret => |v| {
                if (self.float_of(v) != null) self.fget(.v0, v) else self.get(.x0, v);
                self.a.b(self.exit);
            },
            .ret_void => self.a.b(self.exit),
            .unreachable_, .trap => self.a.brk(1),
            else => {
                _ = span;
                return self.no(fmt.alloc_print(self.arena.allocator(), $"a64: block end {#tag_name(t)}"));
            },
        }
    }
};

// DW_CFA_advance_loc：往后 units 个代码单位（4 字节）
fn advance(cfi: *BytesWriter, units: u32) void {
    if (units < 64) {
        cfi.byte(0x40 | #trunc(u8, units));
    } else if (units < 256) {
        cfi.add(&.{ 0x02, #trunc(u8, units) });
    } else if (units < 65536) {
        cfi.byte(0x03);
        cfi.word(#trunc(u16, units));
    } else {
        cfi.byte(0x04);
        cfi.dword(units);
    }
}

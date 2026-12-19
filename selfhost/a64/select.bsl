// AArch64 的选指令（plan ⑨ 的第一版，照 x64 最早的做法）：每个 BIR 的值一个 8 字节的栈槽（相对序言以后的 sp：正的偏移，
// 按 8 缩放的读写够到 32 KiB；更大的帧退回 LLVM），运算时读进 x9 … x15、
// 算完存回；值在槽里都是扩展好的 64 位（有符号的符号扩展、无符号的零扩展），比较直接按 64 位比。
// 帧：stp x29, x30, [sp, #-16]!；mov x29, sp；sub sp, sp, #N …… 出口 mov sp, x29；ldp x29, x30, [sp], #16；ret（返回都跳到出口）。
// 现在收：≤ 64 位的整数（含 bool、指针、枚举、错误集）的常量、算术（debug 档查溢出、除以零、移位量，同 x64 的 binary）、比较、
// f32 / f64 的常量、加减乘除、比较、和整数之间的转换（浮点的槽里是位模式），局部变量和指针的读写、指针和整数之间的转换、
// 直接调用（AAPCS64：整数的参数、返回值在 x0 …、浮点的在 v0 …，各至多 8 个）、跳转、条件跳转、整数的 switch、返回、
// 不可达；结构体、数组、联合的值（内存里的样子放在自己的槽里，见 Agg）；别的给 error.unsupported、原因在 why（按函数退回 LLVM）
import std.core.mem;
import std.core.fmt;
import std.core.collections.{ArenaList, RawList};
import std.core.io.{BytesWriter};
import basalt.bir.ir;
import basalt.bir.scalarize;
import basalt.front.hir;
import basalt.front.types;
import basalt.front.types.{Type};
import basalt.front.checker.{Span};
import basalt.abi.cconv;
import basalt.mc.env.{Env};
import basalt.mc.data;
import basalt.mc.divide;
import basalt.mc.object.{Line, Frame, cfi_advance};
import .encode.{Asm, Reg, Vreg, Fp, Cond, Width, Label};
import .encode;
import .cabi;

const Int = struct { bits: u32, signed: bool };
// 成对的值（切片、接口、闭包、载荷是标量的可选值和错误联合）：两格，第二格是长度 / 函数表 / 有没有 / 错误编号；
// 第一格可以是浮点（fa：载荷是 f32 / f64 的可选值、错误联合）。按 LLVM 拆一等结构体的样子传：两个寄存器（fa 的是 v 和 x）
const Pair = struct { a: Int, b: Int, fa: ?Fp = null };
// 聚合（结构体、数组、联合）：值按它在内存里的样子放在自己的一段槽里（按 8 字节取整，至多 16 对齐）；运算都是读写内存
// （load_into / store_from / copy_mem）。basalt 之间传的是调用方那份的地址（只读），返回经 x8 给的地址（LLVM 的 sret）
const Agg = struct { size: u32, align: u32 };
// wide：65～128 位的整数，两格（低 64 位、高 64 位；高半按位数扩好）。basalt 之间同 LLVM 的 i128：一对 x 寄存器（双数号起），返回在 x0、x1
const Kind = union(enum) { int: Int, float: Fp, pair: Pair, agg: Agg, wide: Int };

fn cells_of(k: Kind) u32 {
    return switch (k) {
        .pair, .wide => 2,
        .agg => |g| (g.size + 7) / 8,
        else => 1,
    };
}

// 能读聚合的值的运算（别的运算碰到聚合退回 LLVM，免得按标量读错）
fn agg_reads(op: ir.Op) bool {
    return switch (op) {
        .store, .slot, .record, .array, .field, .array_item, .array_len, .call, .ref, .freeze, .bind => true,
        .some, .success, .has, .is_error, .error_code, .payload, .unwrap => true, // 可选值、错误联合（Sel.tag_of）
        .project, .tag, .variant, .bit_cast => true, // 联合（读标签、载荷是聚合的变体）；按内存里的样子换类型
        else => false,
    };
}

// 能出聚合的值的运算
fn agg_makes(op: ir.Op) bool {
    return switch (op) {
        .load, .record, .array, .field, .array_item, .call, .param, .ref, .freeze, .bind, .poison, .uninitialized => true,
        .some, .none, .success, .failure, .payload, .unwrap => true,
        .variant, .project, .bit_cast => true,
        else => false,
    };
}
const ptr_int = Int{ .bits = 64, .signed = false };
// panic 的那一路：plain 是 bs_panic(消息, 文件, 行)；index 是 bs_panic_index(下标, 长度, 文件, 行)，下标、长度跳过去以前放在 x16、x17；
// slice 是 bs_panic_slice(lo, hi, 长度, 文件, 行)：在 x16、x17、x15
const PanicKind = enum { plain, index, slice };
const Panic = struct { label: Label, kind: PanicKind = .plain, msg: []const u8, span: Span };
const arg_regs = [_]Reg{ .x0, .x1, .x2, .x3, .x4, .x5, .x6, .x7 };

// 自己的约定里一个参数（一到两格）的位置：x / v 寄存器的号，或者栈上（相对调用时的 sp 的字节）。
// 照 LLVM 在 AArch64 上排 emit 给的参数（AAPCS64，Linux）：整数、指针（聚合传地址）、浮点各按各的寄存器排，用完的上栈，
// 栈上的一个占 8 字节；成对的两格是两个参数、各排各的；128 位整数是一对 x 寄存器、双数号起，放不下就整个上栈（16 对齐）、
// 之后的整数也都上栈（同 LLVM 的 CC_AArch64_Custom_Block）
const Spot = union(enum) { x: u32, v: u32, stack: u32 };
const ArgSpots = struct { a: Spot, b: Spot = .{ .x = 0 } };

const Spots = struct {
    ni: u32 = 0,
    nf: u32 = 0,
    nsaa: u32 = 0, // 栈上用到哪了

    fn int(self: *Spots) Spot {
        if (self.ni == arg_regs.len) return self.slot(8);
        self.ni += 1;
        return .{ .x = self.ni - 1 };
    }

    fn float(self: *Spots) Spot {
        if (self.nf == farg_regs.len) return self.slot(8);
        self.nf += 1;
        return .{ .v = self.nf - 1 };
    }

    fn slot(self: *Spots, al: u32) Spot {
        self.nsaa = (self.nsaa + al - 1) & ~(al - 1);
        self.nsaa += 8;
        return .{ .stack = self.nsaa - 8 };
    }

    fn of(self: *Spots, k: Kind) ArgSpots {
        return switch (k) {
            .int, .agg => .{ .a = self.int() },
            .float => .{ .a = self.float() },
            .pair => |pk| if (pk.fa != null) .{ .a = self.float(), .b = self.int() } else .{ .a = self.int(), .b = self.int() },
            .wide => self.pair_of_x(),
        };
    }

    fn pair_of_x(self: *Spots) ArgSpots {
        const n = (self.ni + 1) & ~(1 as u32);
        if (n + 2 <= arg_regs.len) {
            self.ni = n + 2;
            return .{ .a = .{ .x = n }, .b = .{ .x = n + 1 } };
        }
        self.ni = arg_regs.len as u32;
        const a = self.slot(16);
        return .{ .a = a, .b = self.slot(8) };
    }
};

// 放实参用的寄存器：上栈的先放进 x9 / v16 再存
fn spot_reg(at: Spot) Reg {
    return if (at == .x) arg_regs[at.x] else .x9;
}

fn spot_vreg(at: Spot) Vreg {
    return if (at == .v) farg_regs[at.v] else .v16;
}
const edge_temps = [_]Reg{ .x9, .x10, .x11, .x12, .x13, .x14, .x15, .x16, .x17 }; // 块的边上搬实参用的
const farg_regs = [_]Vreg{ .v0, .v1, .v2, .v3, .v4, .v5, .v6, .v7 };

pub fn function(arena: *mem.Arena, env: Env, f0: *const ir.Function, src: *hir.Function, order: []const ir.Id, name: []const u8, global: bool, why: *[]const u8) !void {
    const f = scalarize.run(arena.allocator(), f0, |_| => false) ?? f0; // 向量的运算拆成分量（bir/scalarize.bsl，同 x64）
    var s = Sel{ .arena, .env, .f, .a = Asm.init(arena), .why, .panics = arena.list(Panic), .rows = arena.list(Line) };
    try s.run(src, order);
    const decl = env.where (env.ctx, .{ .unit = src.unit, .begin = src.decl.name_span.begin, .end = src.decl.name_span.end });
    env.module.add(name, global, s.a.bytes(), s.a.relocs.items(), s.frame(), .{ .file = decl.file, .line = decl.line, .rows = s.rows.items() });
}

// 签名两边传法一样（同 x64/centry.needs_thunk）：每个参数、返回值 C 那边都是直接传的一个标量，和自己收、放的寄存器一样——
// 自己的约定本来就是 AAPCS64 的寄存器（整数 x0 …、浮点 v0 …），窄的整数收的一方扩展（参数入口、调用的结果都 canon）。
// 这样的签名不用转接函数（*fn 直接给函数本身），给 C 调的入口也只是“调 名字.impl、返回”
pub fn plain_c(arena: *mem.Arena, env: Env, sig: *Type) bool {
    const c = cconv.classify_sig(&env.cconv, sig, false) ?? return false;
    const ft = sig.data.function;
    var why: []const u8 = "";
    var g = ir.Function{ .a = arena.allocator(), .name = "", .args = &.{}, .ret = ft.ret };
    var s = Sel{ .arena, .env, .f = &g, .a = Asm.init(arena), .why = &why, .panics = arena.list(Panic), .rows = arena.list(Line) };
    if (!same_cell(&s, c.ret, ft.ret, true)) return false;
    for p, i in ft.params, [0..) {
        if (!same_cell(&s, c.args[i], p, false)) return false;
    }
    return true;
}

fn same_cell(s: *Sel, a: cconv.Arg, t: *Type, ret: bool) bool {
    if (t.data == .void_ or t.data == .noreturn) return ret and a.kind == .ignore;
    if (a.flatten or a.pad != null or a.inreg) return false;
    if (a.kind != .direct and (ret or a.kind != .extend)) return false;
    if (ret and (a.sext or a.zext)) return false; // darwin 上返回的小整数要被调的一方扩展：还不做
    const k = (s.kind_of(t) catch return false) ?? return false;
    const part = switch (a.coerce ?? return false) {
        .one => |p| p,
        else => return false,
    };
    const pointer = t.data == .pointer or (t.data == .optional and t.data.optional.data == .pointer);
    return switch (part) {
        .value => |v| v == t and (k == .int or k == .float),
        .scalar => |sc| switch (sc) {
            .ptr => pointer,
            .int => |bits| !pointer and k == .int and (k.int.bits == bits or (k.int.bits == 1 and bits == 8)),
            .float => |fk| k == .float and t.data == .float and t.data.float == fk,
        },
        else => false,
    };
}

// 给 C 调的入口，参数要挪的签名（plain_c 不成立时；cabi.plan 放得下的）：先把 C 传进来的寄存器都存进帧（x0 … x8、v0 … v7），
// 拆进寄存器的聚合在帧里拼回去，再按 basalt 之间的约定放实参（聚合给地址、返回聚合给 x8）调 名字.impl，
// 返回的聚合按 C 的样子放回 x0 / x1 或 v0 …。函数体就是这些，照常有自己的帧和展开信息
pub fn c_entry(arena: *mem.Arena, env0: Env, f: *hir.Function, name: []const u8, global: bool, why: *[]const u8) !void {
    var env = env0;
    env.debug = false;
    const p = cabi.plan(&env.cconv, f.ty.!) ?? {
        why.* = "a64: C signature that doesn't fit in registers";
        return error.unsupported;
    };
    const ft = f.ty.!.data.function;
    var g = ir.Function{ .a = arena.allocator(), .name = "", .args = &.{}, .ret = ft.ret };
    var s = Sel{ .arena, .env, .f = &g, .src = f, .a = Asm.init(arena), .why, .panics = arena.list(Panic), .rows = arena.list(Line) };
    try s.entry_thunk(f, p);
    const decl = env.where (env.ctx, .{ .unit = f.unit, .begin = f.decl.name_span.begin, .end = f.decl.name_span.end });
    env.module.add(name, global, s.a.bytes(), s.a.relocs.items(), s.frame(), .{ .file = decl.file, .line = decl.line, .rows = s.rows.items() });
    if (global) env.module.pin_last();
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
    ret_ptr: ?i32 = null, // 返回聚合：调用方给的地址（入口的 x8）存在 sp + ret_ptr
    scratch: i32 = 0, // 块的参数格数多于临时寄存器时经这一段搬：sp + scratch
    c_copies: i32 = 0, // 按地址传给 C 函数的聚合的副本（被调的可以改它）：sp + c_copies 起
    stack: u32 = 0,
    epilogue: u32 = 0,
    last_line: u32 = 0,
    cur_op: []const u8 = "", // 正在选的值的运算（退回 LLVM 的原因里带上，量覆盖时看得出是哪种）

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
                if (info.bits > 128) return self.agg_of(t); // basalt 之间按地址传（emit.by_ref）：当内存里的聚合，只搬不算
                if (info.bits > 64) return Kind{ .wide = .{ .bits = info.bits, .signed = info.is_signed } };
                return Kind{ .int = .{ .bits = info.bits, .signed = info.is_signed } };
            },
            .float => |fk| return switch (fk) {
                .f32 => Kind{ .float = .s },
                .f64 => Kind{ .float = .d },
                else => self.agg_of(t), // f16 / bf16 / f80 / f128：按地址传（emit.by_ref），只搬不算
            },
            .vector => return self.agg_of(t), // 向量、矩阵：同上
            .slice, .interface_, .closure => return Kind{ .pair = .{ .a = ptr_int, .b = ptr_int } },
            .optional => |e| {
                if (e.data == .pointer) return Kind{ .int = ptr_int };
                const flag = Int{ .bits = 1, .signed = false };
                return switch ((try self.kind_of(e)) ?? return self.no("a64: optional of void")) {
                    .int => |k| Kind{ .pair = .{ .a = k, .b = flag } },
                    .float => |f| Kind{ .pair = .{ .a = ptr_int, .b = flag, .fa = f } },
                    .pair, .agg => self.agg_of(t), // { 载荷, i8 }
                    .wide => |w| if (w.bits == 128) self.agg_of(t) else self.no("a64: optional of a 65～127-bit integer"), // ?u128 按聚合（同 emit.abi_cat）
                };
            },
            .struct_ => |st| {
                if (st.backing) |bk| return self.kind_of(bk); // packed struct：就是它底下的整数
                return self.agg_of(t);
            },
            .array, .union_ => return self.agg_of(t),
            .error_union => |u| {
                const code = Int{ .bits = 16, .signed = false };
                if (u.payload.data == .void_) return Kind{ .int = code };
                return switch ((try self.kind_of(u.payload)) ?? return self.no("a64: error union payload")) {
                    .int => |k| Kind{ .pair = .{ .a = k, .b = code } },
                    .float => |f| Kind{ .pair = .{ .a = ptr_int, .b = code, .fa = f } },
                    .pair, .agg => self.agg_of(t), // { 载荷, u16 }
                    .wide => |w| if (w.bits == 128) self.agg_of(t) else self.no("a64: error union of a 65～127-bit integer"),
                };
            },
            else => return self.no(fmt.alloc_print(self.arena.allocator(), $"a64: type {#tag_name(t.data)}")),
        }
    }

    fn agg_of(self: *Sel, t: *Type) !?Kind {
        const al = types.type_align(self.env.layout, t);
        if (al > 16) return self.no("a64: aggregate aligned to more than 16");
        return Kind{ .agg = .{ .size = self.size_of(t), .align = al as u32 } };
    }

    fn run(self: *Sel, src: *hir.Function, order: []const ir.Id) !void {
        const al = self.arena.allocator();
        const n = self.f.values.items.len;
        self.kinds = mem.alloc(al, ?Kind, n);
        self.cells = mem.alloc(al, i32, n);
        self.stores = mem.alloc(al, i32, n);
        // 每个值的种类、槽；局部变量的存储另占（按它的大小，8 对齐）。帧的最底下是调别的函数时栈上传的参数（调用时的 sp 起）
        for v, id in self.f.values.items, [0..) {
            self.kinds[id] = switch (v.op) {
                .address => Kind{ .int = ptr_int }, // 值是地址（ty 是所指的值）
                .store, .slot => null,
                else => try self.kind_of(v.ty),
            };
        }
        var top = self.outgoing_size();
        self.c_copies = top as i32;
        top += self.c_copies_size();
        for v, id in self.f.values.items, [0..) {
            if (self.kinds[id]) |k| {
                if (k == .agg and k.agg.align > 8) top = (top + 15) & ~(15 as u32);
                self.cells[id] = top as i32;
                top += 8 * cells_of(k);
            }
            if (v.op == .slot) { // 局部变量的存储：多大都行，至多 16 对齐
                const la = types.type_align(self.env.layout, v.ty);
                if (la > 16) return self.no("a64: local aligned to more than 16");
                if (la > 8) top = (top + 15) & ~(15 as u32);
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
                    const k = self.kinds[o] ?? return self.no(fmt.alloc_print(al, $"a64: {#tag_name(op)} reads a value without a slot"));
                    if (k == .agg and !agg_reads(op)) return self.no(fmt.alloc_print(al, $"a64: {#tag_name(op)} of an aggregate"));
                }
                if (self.kinds[id]) |k| if (k == .agg and !agg_makes(op)) return self.no(fmt.alloc_print(al, $"a64: {#tag_name(op)} making an aggregate"));
            }
            const end = self.f.blocks.items[b].end;
            switch (end) {
                .branch => |br| if (self.kinds[br.cond] == null) return self.no("a64: branch on a value without a slot"),
                .switch_ => |sw| if (self.kinds[sw.subject] == null or self.kinds[sw.subject].! == .agg or self.kinds[sw.subject].! == .wide) return self.no("a64: switch on an aggregate or a 128-bit integer"),
                else => {},
            }
        }
        // 块的参数格数多于临时寄存器（聚合）时的暂存：最多的那条边
        var most: u32 = 0;
        for b in order {
            switch (self.f.blocks.items[b].end) {
                .jump => |e| most = #max(most, self.edge_cells(e)),
                .branch => |br| most = #max(most, #max(self.edge_cells(br.yes), self.edge_cells(br.no))),
                else => {},
            }
        }
        if (most > edge_temps.len) {
            self.scratch = top as i32;
            top += 8 * most;
        }
        const ret_ty = src.ty.!.data.function.ret;
        if ((try self.kind_of(ret_ty))) |rk| if (rk == .agg) {
            self.ret_ptr = top as i32;
            top += 8;
        };
        self.stack = (top + 15) & ~(15 as u32);
        if (self.stack > 32752) return self.no("a64: frame larger than 32 KiB");
        self.blocks = mem.alloc(al, Label, self.f.blocks.items.len);
        for *l in self.blocks { l.* = self.a.label(); }
        self.exit = self.a.label();
        // 序言
        self.a.stp(.x29, .x30, .sp, -16, .pre);
        self.a.mov_rr(.x, .x29, .sp);
        if (self.stack != 0) self.adjust_sp(true, self.stack);
        // 形参：入口块的参数，按顺序在 x0 … x7（返回聚合的地址在 x8）
        self.src = src;
        self.entry = order[0];
        if (self.ret_ptr) |o| {
            if (!self.a.store(.x, .x8, .sp, o as i64)) unreachable;
        }
        const entry = &self.f.blocks.items[order[0]];
        var spots = Spots{};
        var aggs = RawList(ir.Id){};
        defer aggs.deinit(al);
        for id in entry.params.items {
            const k = self.kinds[id] ?? return self.no("a64: parameter without a value"); // void 的形参：C 的约定里不占位置，先不收
            const at = spots.of(k);
            switch (k) {
                .int => |ik| {
                    const r = self.incoming(at.a);
                    self.canon(r, ik); // AAPCS64 不管窄于 64 位的参数的高位：按自己的样子扩展
                    self.put(id, r);
                },
                .float => |f| self.fput(id, self.incoming_f(at.a, f)),
                .pair => |pk| {
                    if (pk.fa) |f| {
                        if (!self.a.fstore(f, self.incoming_f(at.a, f), .sp, self.cells[id] as i64)) unreachable;
                    } else {
                        const r = self.incoming(at.a);
                        self.canon(r, pk.a);
                        self.put_cell(id, 0, r);
                    }
                    const r = self.incoming(at.b);
                    self.canon(r, pk.b);
                    self.put_cell(id, 1, r);
                },
                .wide => |wk| { // 一对 x 寄存器，双数号起（同 LLVM 的 i128）
                    self.put_cell(id, 0, self.incoming(at.a));
                    const r = self.incoming(at.b);
                    if (wk.bits < 128) self.canon(r, .{ .bits = wk.bits - 64, .signed = wk.signed });
                    self.put_cell(id, 1, r);
                },
                .agg => |g| { // 传的是调用方那份的地址：先存在自己的第一格，整块等寄存器都收完再拷（大的调 memcpy，会冲掉参数寄存器）
                    const r = self.incoming(at.a);
                    if (g.size != 0) {
                        self.put(id, r);
                        aggs.push(al, id);
                    }
                },
            }
        }
        for id in aggs.items {
            self.get(.x10, id);
            self.copy_mem(.sp, self.cells[id], .x10, 0, self.kinds[id].!.agg.size);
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

    // c_entry 的体：帧里 [0, 72) 存 x0 … x8，[80, 208) 存 v0 … v7（整个 q：f128 要 16 字节），后面是拼回去的聚合、返回的聚合（各按 16 对齐）
    fn entry_thunk(self: *Sel, f: *hir.Function, p: cabi.Plan) !void {
        const ft = f.ty.!.data.function;
        const vsave: i64 = 80;
        var top: u32 = 208;
        const al = self.arena.allocator();
        const kinds = mem.alloc(al, ?Kind, ft.params.len);
        const regions = mem.alloc(al, u32, ft.params.len);
        for t, i in ft.params, [0..) {
            kinds[i] = try self.kind_of(t);
            regions[i] = 0;
            if (kinds[i]) |k| if (k == .agg and (p.args[i] == .gpr or p.args[i] == .gprs or p.args[i] == .hfa or p.args[i] == .qreg)) {
                regions[i] = top;
                top += #max(16, (k.agg.size + 15) & ~(15 as u32));
            };
        }
        const rk = try self.kind_of(ft.ret);
        const ret_agg = if (rk) |k| k == .agg else false;
        var ret_region: u32 = 0;
        if (ret_agg and p.ret != .indirect) {
            ret_region = top;
            top += #max(16, (rk.!.agg.size + 15) & ~(15 as u32));
        }
        self.stack = (top + 15) & ~(15 as u32);
        if (self.stack > 4080) return self.no("a64: C entry frame larger than 4 KiB");
        self.a.stp(.x29, .x30, .sp, -16, .pre);
        self.a.mov_rr(.x, .x29, .sp);
        self.adjust_sp(true, self.stack);
        for r, i in arg_regs, [0..) {
            if (!self.a.store(.x, r, .sp, (8 * i) as i64)) unreachable;
            if (!self.a.store_q(farg_regs[i], .sp, vsave + (16 * i) as i64)) unreachable;
        }
        if (!self.a.store(.x, .x8, .sp, 64)) unreachable;
        // 实参：从存下的寄存器、拼回去的聚合里按 basalt 之间的约定放
        var bni: usize = 0;
        var bnf: usize = 0;
        for k0, i in kinds, [0..) {
            const loc = p.args[i];
            const k = k0 ?? {
                if (loc != .ignore) return self.no("a64: C entry parameter without a value");
                continue;
            };
            switch (k) {
                .wide => { // C 的 __int128：一对、双数号起，同 basalt 之间
                    bni = (bni + 1) & ~(1 as usize);
                    if (loc != .gprs or loc.gprs.n != 2 or bni + 2 > arg_regs.len) return self.no("a64: C entry 128-bit parameter");
                    for j in [0..2) {
                        if (!self.a.load(.x, arg_regs[bni + j], .sp, (8 * (loc.gprs.first + j)) as i64)) unreachable;
                    }
                    bni += 2;
                },
                .int => {
                    if (loc != .gpr or bni == arg_regs.len) return self.no("a64: C entry integer parameter");
                    if (!self.a.load(.x, arg_regs[bni], .sp, (8 * loc.gpr) as i64)) unreachable;
                    bni += 1;
                },
                .float => |fk| {
                    if (loc != .fpr or loc.fpr.fp != fk or bnf == farg_regs.len) return self.no("a64: C entry float parameter");
                    if (!self.a.fload(fk, farg_regs[bnf], .sp, vsave + (16 * loc.fpr.reg) as i64)) unreachable;
                    bnf += 1;
                },
                .pair => |pk| {
                    if (pk.fa != null or loc != .gprs or loc.gprs.n != 2 or bni + 2 > arg_regs.len) return self.no("a64: C entry pair parameter");
                    for j in [0..2) {
                        if (!self.a.load(.x, arg_regs[bni + j], .sp, (8 * (loc.gprs.first + j)) as i64)) unreachable;
                    }
                    bni += 2;
                },
                .agg => {
                    if (bni == arg_regs.len) return self.no("a64: more than 8 integer parameters");
                    const rg = regions[i] as i64;
                    switch (loc) {
                        .indirect => |r| if (!self.a.load(.x, arg_regs[bni], .sp, (8 * r) as i64)) unreachable,
                        .ignore => _ = self.a.add_imm(.x, arg_regs[bni], .sp, 0),
                        .gpr => |r| {
                            if (!self.a.load(.x, .x9, .sp, (8 * r) as i64)) unreachable;
                            if (!self.a.store(.x, .x9, .sp, rg)) unreachable;
                            self.addr_into(arg_regs[bni], .sp, rg);
                        },
                        .gprs => |gs| {
                            for j in [0..gs.n) {
                                if (!self.a.load(.x, .x9, .sp, (8 * (gs.first + j)) as i64)) unreachable;
                                if (!self.a.store(.x, .x9, .sp, rg + (8 * j) as i64)) unreachable;
                            }
                            self.addr_into(arg_regs[bni], .sp, rg);
                        },
                        .hfa => |h| {
                            for m in [0..h.n) {
                                if (!self.a.fload(h.fp, .v16, .sp, vsave + (16 * (h.first + m)) as i64)) unreachable;
                                if (!self.a.fstore(h.fp, .v16, .sp, rg + (m * h.size) as i64)) unreachable;
                            }
                            self.addr_into(arg_regs[bni], .sp, rg);
                        },
                        .qreg => |r| { // f128：整个 q 拷进去
                            if (!self.a.load_q(.v16, .sp, vsave + (16 * r) as i64)) unreachable;
                            if (!self.a.store_q(.v16, .sp, rg)) unreachable;
                            self.addr_into(arg_regs[bni], .sp, rg);
                        },
                        .fpr => return self.no("a64: C entry aggregate in a float register"),
                    }
                    bni += 1;
                },
            }
        }
        if (ret_agg) {
            switch (p.ret) {
                .indirect => if (!self.a.load(.x, .x8, .sp, 64)) unreachable,
                .fpr => return self.no("a64: C entry aggregate returned in a float register"),
                else => self.addr_into(.x8, .sp, ret_region as i64),
            }
        } else if (rk) |k| {
            const ok = switch (k) {
                .int => p.ret == .gpr,
                .float => |fk| p.ret == .fpr and p.ret.fpr.fp == fk,
                .pair => |pk| pk.fa == null and p.ret == .gprs and p.ret.gprs.n == 2,
                .wide => p.ret == .gprs and p.ret.gprs.n == 2,
                .agg => false,
            };
            if (!ok) return self.no("a64: C entry return value");
        }
        self.a.bl_symbol(self.env.module.symbol(self.env.callee_name(self.env.ctx, f)));
        if (ret_agg) {
            const rg = ret_region as i64;
            switch (p.ret) {
                .gpr => if (!self.a.load(.x, .x0, .sp, rg)) unreachable,
                .gprs => |gs| for j in [0..gs.n) {
                    if (!self.a.load(.x, arg_regs[j], .sp, rg + (8 * j) as i64)) unreachable;
                },
                .hfa => |h| for m in [0..h.n) {
                    if (!self.a.fload(h.fp, farg_regs[m], .sp, rg + (m * h.size) as i64)) unreachable;
                },
                .qreg => if (!self.a.load_q(.v0, .sp, rg)) unreachable,
                else => {},
            }
        }
        self.epilogue = self.a.pos();
        self.a.mov_rr(.x, .sp, .x29);
        self.a.ldp(.x29, .x30, .sp, 16, .post);
        self.a.ret();
        self.a.finish() catch return self.no("a64: branch out of range");
    }

    // 调 C 的函数、实参或者返回值里有聚合（cabi.plan 放得下的）：16 字节以内的聚合拆进 x 寄存器、HFA 进 v 寄存器，返回的按样子收进自己的槽。
    // 传地址的（C 那边可以改它那份）还不做
    // 跳过去：直接的按符号；*fn、Fn 的函数、接口方法表里的那格读进 x17 再 blr（实参都放好了，x16 可能被 addr_into 用过）
    fn call_target(self: *Sel, t: ir.Target) void {
        switch (t) {
            .direct => |fp| self.a.bl_symbol(self.env.module.symbol(self.env.callee_name(self.env.ctx, fp))),
            .indirect => |p| {
                self.get(.x17, p);
                self.a.blr(.x17);
            },
            .method => |m| {
                self.get_cell(.x17, m.receiver, 1);
                if (!self.a.load(.x, .x17, .x17, (m.slot * 8) as i64)) unreachable;
                self.a.blr(.x17);
            },
            .closure => |cb| {
                self.get_cell(.x17, cb, 0);
                self.a.blr(.x17);
            },
        }
    }

    // 按 C 的约定（extern 的函数、*fn）、又有聚合的实参或结果的调用：C 那边传聚合不一样（小的拆进寄存器），按 cabi 的位置（c_call）；
    // 标量的两边一样
    fn by_c_plan(self: *Sel, res: ?ir.Id, c: ir.Call) bool {
        const c_conv = switch (c.target) {
            .direct => |fp| fp.is_extern,
            .indirect => true,
            else => false,
        };
        if (!c_conv) return false;
        if (res) |r| if (self.is_agg(r)) return true;
        for arg in c.args { if (self.is_agg(arg)) return true; }
        return false;
    }

    // 函数里按 C 的约定的调用要的副本区最多多大（每个调用的按地址传的聚合各占一份，16 对齐）
    fn c_copies_size(self: *Sel) u32 {
        var most: u32 = 0;
        for v, id in self.f.values.items, [0..) {
            if (v.op != .call or !self.by_c_plan(id, v.op.call)) continue;
            const p = cabi.plan(&self.env.cconv, v.op.call.sig) ?? continue;
            var n: u32 = 0;
            for arg, i in v.op.call.args, [0..) {
                if (i < p.args.len and p.args[i] == .indirect and self.is_agg(arg)) n += (self.kinds[arg].!.agg.size + 15) & ~(15 as u32);
            }
            most = #max(most, n);
        }
        return most;
    }

    fn c_call(self: *Sel, res: ?ir.Id, c: ir.Call) !void {
        const p = cabi.plan(&self.env.cconv, c.sig) ?? return self.no("a64: C call that doesn't fit in registers");
        // 按地址传的先拷进副本区（大的调 memcpy，会冲掉参数寄存器：在放寄存器以前）
        const copies = mem.alloc(self.arena.allocator(), i32, c.args.len);
        var at = self.c_copies;
        for arg, i in c.args, [0..) {
            if (p.args[i] != .indirect) continue;
            const g = if (self.kinds[arg]) |k| (if (k == .agg) k.agg else return self.no("a64: non-aggregate passed by address to a C function")) else continue;
            self.copy_mem(.sp, at, .sp, self.cells[arg], g.size);
            copies[i] = at;
            at += ((g.size + 15) & ~(15 as u32)) as i32;
        }
        for arg, i in c.args, [0..) {
            const k = self.kinds[arg] ?? continue;
            switch (p.args[i]) {
                .ignore => {},
                .gpr => |r| switch (k) {
                    .int => self.get(arg_regs[r], arg),
                    .agg => self.get_cell(arg_regs[r], arg, 0), // 槽按 8 字节取整：整格读
                    else => return self.no("a64: C call argument in an integer register"),
                },
                .gprs => |gs| switch (k) {
                    .agg, .pair, .wide => for j in [0..gs.n) { self.get_cell(arg_regs[gs.first + j], arg, j as u32); },
                    else => return self.no("a64: C call argument in integer registers"),
                },
                .fpr => |fr| {
                    if (k != .float) return self.no("a64: C call argument in a float register");
                    self.fget(farg_regs[fr.reg], arg);
                },
                .hfa => |h| {
                    if (k != .agg) return self.no("a64: C call HFA argument");
                    for m in [0..h.n) {
                        if (!self.a.fload(h.fp, farg_regs[h.first + m], .sp, (self.cells[arg] as i64) + (m * h.size) as i64)) unreachable;
                    }
                },
                .qreg => |r| {
                    if (k != .agg) return self.no("a64: C call f128 argument");
                    if (!self.a.load_q(farg_regs[r], .sp, self.cells[arg] as i64)) unreachable;
                },
                .indirect => |r| self.addr_into(arg_regs[r], .sp, copies[i] as i64),
            }
        }
        const id = res ?? return self.call_target(c.target);
        const rk = self.kinds[id];
        if (self.is_agg(id) and p.ret == .indirect) self.addr_into(.x8, .sp, self.cells[id] as i64);
        self.call_target(c.target);
        const k = rk ?? return;
        switch (k) {
            .wide => self.put2(id, .x0, .x1),
            .int => |ik| {
                self.canon(.x0, ik);
                self.put(id, .x0);
            },
            .float => self.fput(id, .v0),
            .pair => |pk| self.receive_pair(id, pk, .x0, .x1),
            .agg => switch (p.ret) {
                .indirect, .ignore => {},
                .gpr => self.put_cell(id, 0, .x0),
                .gprs => |gs| for j in [0..gs.n) { self.put_cell(id, j as u32, arg_regs[j]); },
                .hfa => |h| for m in [0..h.n) {
                    if (!self.a.fstore(h.fp, farg_regs[m], .sp, (self.cells[id] as i64) + (m * h.size) as i64)) unreachable;
                },
                .qreg => if (!self.a.store_q(.v0, .sp, self.cells[id] as i64)) unreachable,
                .fpr => return self.no("a64: C function returning an aggregate in a float register"),
            },
        }
    }

    // ------------------------------------------------------------ 128 位的整数（Kind.wide）

    fn is_wide(self: *Sel, id: ir.Id) bool {
        return self.kinds[id] != null and self.kinds[id].! == .wide;
    }

    // 一个整数读进 lo、hi：128 位的两格；64 位以内的按自己的符号扩出高半
    fn get2(self: *Sel, lo: Reg, hi: Reg, id: ir.Id) void {
        switch (self.kinds[id].!) {
            .wide => {
                self.get_cell(lo, id, 0);
                self.get_cell(hi, id, 1);
            },
            .int => |k| {
                self.get(lo, id);
                if (k.signed) self.a.shift_ri(.x, .asr, hi, lo, 63) else self.a.mov_imm(.x, hi, 0);
            },
            else => unreachable,
        }
    }

    // 写回：不到 128 位的高半按位数扩好
    fn put2(self: *Sel, id: ir.Id, lo: Reg, hi: Reg) void {
        const k = self.kinds[id].!.wide;
        if (k.bits < 128) self.canon(hi, .{ .bits = k.bits - 64, .signed = k.signed });
        self.put_cell(id, 0, lo);
        self.put_cell(id, 1, hi);
    }

    // 加减、位运算、乘、除、移位（同 x64 的 binary_wide）：左边 x9:x10，右边 x11:x12（移位量在 x11）。
    // debug 档：加减按标志查溢出（不到 128 位的看高半装不装得下）；乘、带查溢出的退回 LLVM；除调 __[u]divti3 / __[u]modti3
    fn binary_wide(self: *Sel, id: ir.Id, x: ir.Binary, span: Span) !void {
        const k = self.kinds[id].!.wide;
        const checks = self.env.checks;
        const hi_k = Int{ .bits = k.bits - 64, .signed = k.signed };
        switch (x.op) {
            .add, .sub, .add_wrap, .sub_wrap => {
                const sub = x.op == .sub or x.op == .sub_wrap;
                const plain = x.op == .add or x.op == .sub;
                self.get2(.x9, .x10, x.lhs);
                self.get2(.x11, .x12, x.rhs);
                if (sub) {
                    self.a.subs_rr(.x, .x9, .x9, .x11);
                    self.a.sbcs(.x, .x10, .x10, .x12);
                } else {
                    self.a.adds_rr(.x, .x9, .x9, .x11);
                    self.a.adcs(.x, .x10, .x10, .x12);
                }
                if (plain and checks) {
                    if (k.bits == 128) {
                        const c: Cond = if (k.signed) .vs else if (sub) .lo else .hs;
                        self.a.b_cond(c, self.panic_label("integer overflow", span));
                    } else self.check_fits(.x10, hi_k, "integer overflow", span);
                }
                self.put2(id, .x9, .x10);
            },
            .mul, .mul_wrap => {
                if (x.op == .mul and checks) return self.no("a64: checked 128-bit multiply");
                self.get2(.x9, .x10, x.lhs);
                self.get2(.x11, .x12, x.rhs);
                // 低 128 位：lo = a.lo * b.lo；hi = umulh(a.lo, b.lo) + a.lo * b.hi + a.hi * b.lo
                self.a.mul(.x, .x13, .x9, .x11);
                self.a.umulh(.x14, .x9, .x11);
                self.a.madd(.x, .x14, .x9, .x12, .x14);
                self.a.madd(.x, .x14, .x10, .x11, .x14);
                self.put2(id, .x13, .x14);
            },
            .div, .rem => {
                self.get2(.x0, .x1, x.lhs);
                self.get2(.x2, .x3, x.rhs);
                self.a.orr_rr(.x, .x16, .x2, .x3);
                self.a.cbz(.x, .x16, self.panic_label("division by zero", span));
                const name = if (k.signed) (if (x.op == .div) "__divti3" else "__modti3") else (if (x.op == .div) "__udivti3" else "__umodti3");
                self.a.bl_symbol(self.env.module.symbol(name));
                self.put2(id, .x0, .x1);
            },
            .band, .bor, .bxor => {
                self.get2(.x9, .x10, x.lhs);
                self.get2(.x11, .x12, x.rhs);
                switch (x.op) {
                    .band => {
                        self.a.and_rr(.x, .x9, .x9, .x11);
                        self.a.and_rr(.x, .x10, .x10, .x12);
                    },
                    .bor => {
                        self.a.orr_rr(.x, .x9, .x9, .x11);
                        self.a.orr_rr(.x, .x10, .x10, .x12);
                    },
                    else => {
                        self.a.eor_rr(.x, .x9, .x9, .x11);
                        self.a.eor_rr(.x, .x10, .x10, .x12);
                    },
                }
                self.put2(id, .x9, .x10);
            },
            .shl, .shr => {
                self.get2(.x9, .x10, x.lhs);
                if (self.is_wide(x.rhs)) self.get_cell(.x11, x.rhs, 0) else self.get(.x11, x.rhs);
                // 移位量：debug 档 >= 位数 panic，不然按位数取模（同 binary）
                if (checks) {
                    if (!self.a.cmp_imm(.x, .x11, k.bits as u64)) unreachable;
                    self.a.b_cond(.hs, self.panic_label("shift amount is too large", span));
                } else if (k.bits == 128) {
                    if (!self.a.and_imm(.x, .x11, .x11, 127)) unreachable;
                } else {
                    self.a.mov_imm(.x, .x12, k.bits);
                    self.a.udiv(.x, .x13, .x11, .x12);
                    self.a.msub(.x, .x11, .x13, .x12, .x11);
                }
                // n 在 0～127：按寄存器的移位本来就按 64 取模；n < 64 时另一半移进来的是 (x >> 1) >> (63 - n)（63 - n 就是 ~n 的低 6 位：
                // 免得移 64 位），n >= 64（tst #64）时选整半移过去的那个
                self.a.mvn(.x, .x15, .x11);
                if (x.op == .shl) {
                    self.a.shift_rr(.x, .lsl, .x13, .x9, .x11); // lo << n：小的时候是新的低半，大的时候是新的高半
                    self.a.shift_rr(.x, .lsl, .x14, .x10, .x11);
                    self.a.shift_ri(.x, .lsr, .x12, .x9, 1);
                    self.a.shift_rr(.x, .lsr, .x12, .x12, .x15);
                    self.a.orr_rr(.x, .x14, .x14, .x12);
                    if (!self.a.tst_imm(.x, .x11, 64)) unreachable;
                    self.a.csel(.x, .x10, .x13, .x14, .ne);
                    self.a.csel(.x, .x9, .zr, .x13, .ne);
                } else {
                    const sar = k.signed;
                    self.a.shift_rr(.x, if (sar) .asr else .lsr, .x13, .x10, .x11); // hi >> n：小的时候是新的高半，大的时候是新的低半
                    self.a.shift_rr(.x, .lsr, .x14, .x9, .x11);
                    self.a.shift_ri(.x, .lsl, .x12, .x10, 1);
                    self.a.shift_rr(.x, .lsl, .x12, .x12, .x15);
                    self.a.orr_rr(.x, .x14, .x14, .x12);
                    if (sar) self.a.shift_ri(.x, .asr, .x12, .x10, 63) else self.a.mov_imm(.x, .x12, 0);
                    if (!self.a.tst_imm(.x, .x11, 64)) unreachable;
                    self.a.csel(.x, .x9, .x13, .x14, .ne);
                    self.a.csel(.x, .x10, .x12, .x13, .ne);
                }
                self.put2(id, .x9, .x10);
            },
            else => return self.no(fmt.alloc_print(self.arena.allocator(), $"a64: 128-bit {x.name()}")),
        }
    }

    // 128 位的 #ctz / #clz / #pop_count / #min / #max / #abs / #byte_swap / #bit_reverse（两半分开算再拼；后两种只认正好 128 位的）
    fn numeric_wide(self: *Sel, id: ir.Id, op: hir.Intr, args: []const ir.Id) !void {
        const k = self.kinds[args[0]].!.wide;
        self.get2(.x9, .x10, args[0]);
        switch (op) {
            .clz, .ctz, .pop_count => {
                if (k.signed and k.bits < 128) self.a.ubfx(.x, .x10, .x10, 0, k.bits - 64); // 只看 bits 位
                switch (op) {
                    .clz => { // 高半不是 0：clz(高半)；不然 64 + clz(低半)；减去高出的 128 - bits 位
                        self.a.clz(.x, .x11, .x10);
                        self.a.clz(.x, .x12, .x9);
                        if (!self.a.add_imm(.x, .x12, .x12, 64)) unreachable;
                        self.a.cmp_rr(.x, .x10, .zr);
                        self.a.csel(.x, .x9, .x11, .x12, .ne);
                        if (k.bits < 128 and !self.a.sub_imm(.x, .x9, .x9, 128 - k.bits)) unreachable;
                    },
                    .ctz => { // 第 bits 位置 1（0 的是 bits）；低半不是 0：ctz(低半)，不然 64 + ctz(高半)
                        if (k.bits < 128 and !self.a.orr_imm(.x, .x10, .x10, (1 as u64) << #trunc(u6, k.bits - 64))) unreachable;
                        self.a.rbit(.x, .x11, .x9);
                        self.a.clz(.x, .x11, .x11);
                        self.a.rbit(.x, .x12, .x10);
                        self.a.clz(.x, .x12, .x12);
                        if (!self.a.add_imm(.x, .x12, .x12, 64)) unreachable;
                        self.a.cmp_rr(.x, .x9, .zr);
                        self.a.csel(.x, .x9, .x11, .x12, .ne);
                    },
                    else => { // 两半各数一遍（按位并行，同 numeric）再加
                        self.swar_popcount(.x9);
                        self.swar_popcount(.x10);
                        self.a.add_rr(.x, .x9, .x9, .x10);
                    },
                }
                self.put(id, .x9); // 结果是小的无符号数
                return;
            },
            .min, .max => {
                self.get2(.x11, .x12, args[1]);
                self.a.subs_rr(.x, .zr, .x9, .x11);
                self.a.sbcs(.x, .zr, .x10, .x12);
                const c: Cond = if (op == .min) (if (k.signed) .lt else .lo) else (if (k.signed) .ge else .hs);
                self.a.csel(.x, .x9, .x9, .x11, c);
                self.a.csel(.x, .x10, .x10, .x12, c);
            },
            .abs => if (k.signed) { // 负的取反（最小的负数回绕）
                self.a.subs_rr(.x, .x11, .zr, .x9);
                self.a.sbc(.x, .x12, .zr, .x10);
                self.a.cmp_rr(.x, .x10, .zr);
                self.a.csel(.x, .x9, .x11, .x9, .lt);
                self.a.csel(.x, .x10, .x12, .x10, .lt);
            },
            .byte_swap, .bit_reverse => {
                if (k.bits != 128) return self.no("a64: byte swap / bit reverse of a narrow 128-bit integer");
                if (op == .byte_swap) {
                    self.a.rev(.x, .x11, .x10);
                    self.a.rev(.x, .x10, .x9);
                } else {
                    self.a.rbit(.x, .x11, .x10);
                    self.a.rbit(.x, .x10, .x9);
                }
                self.a.mov_rr(.x, .x9, .x11);
            },
            else => return self.no(fmt.alloc_print(self.arena.allocator(), $"a64: 128-bit numeric {#tag_name(op)}")),
        }
        self.put2(id, .x9, .x10);
    }

    // 切片的 == / !=（同 x64 和 ops.str_equal）：长度一样再调 memcmp 按字节比
    fn cmp_slices(self: *Sel, id: ir.Id, x: ir.Compare) !void {
        if (x.op != .eq and x.op != .ne) return self.no("a64: slice ordering");
        const done = self.a.label();
        self.get_cell(.x2, x.lhs, 1);
        self.get_cell(.x3, x.rhs, 1);
        self.a.mov_imm(.x, .x9, 0);
        self.a.cmp_rr(.x, .x2, .x3);
        self.a.b_cond(.ne, done);
        self.get_cell(.x0, x.lhs, 0);
        self.get_cell(.x1, x.rhs, 0);
        self.a.bl_symbol(self.env.module.symbol("memcmp"));
        self.a.cmp_rr(.w, .x0, .zr);
        self.a.cset(.x, .x9, .eq);
        self.a.bind(done);
        if (x.op == .ne and !self.a.eor_imm(.x, .x9, .x9, 1)) unreachable;
        self.put(id, .x9);
    }

    // 比较（一边可以是 64 位以内的：按自己的符号扩开）：== / != 看两半异或以后或起来是不是 0；
    // 大小按 128 位的减法（subs、sbcs）的标志，> 和 <= 换两边
    fn cmp_wide(self: *Sel, id: ir.Id, x: ir.Compare) !void {
        const signed = if (self.is_wide(x.lhs)) self.kinds[x.lhs].!.wide.signed else (try self.int_of(x.lhs)).signed;
        self.get2(.x9, .x10, x.lhs);
        self.get2(.x11, .x12, x.rhs);
        if (x.op == .eq or x.op == .ne) {
            self.a.eor_rr(.x, .x9, .x9, .x11);
            self.a.eor_rr(.x, .x10, .x10, .x12);
            self.a.orr_rr(.x, .x9, .x9, .x10);
            self.a.cmp_rr(.x, .x9, .zr);
            self.a.cset(.x, .x9, if (x.op == .eq) .eq else .ne);
            self.put(id, .x9);
            return;
        }
        if (x.op == .gt or x.op == .le) { // b < a、b >= a
            self.a.subs_rr(.x, .zr, .x11, .x9);
            self.a.sbcs(.x, .zr, .x12, .x10);
        } else {
            self.a.subs_rr(.x, .zr, .x9, .x11);
            self.a.sbcs(.x, .zr, .x10, .x12);
        }
        const less = x.op == .lt or x.op == .gt;
        const c: Cond = if (less) (if (signed) .lt else .lo) else (if (signed) .ge else .hs);
        self.a.cset(.x, .x9, c);
        self.put(id, .x9);
    }

    // 128 位和别的整数之间（同 resize：截断的看高半是不是低半扩出来的、符号不同的看是不是负数）
    fn resize_wide(self: *Sel, id: ir.Id, from: ir.Id, checked: bool, span: Span) !void {
        const check = checked and self.env.checks;
        const fk = if (self.is_wide(from)) self.kinds[from].!.wide else try self.int_of(from);
        const tk = if (self.is_wide(id)) self.kinds[id].!.wide else try self.int_of(id);
        self.get2(.x9, .x10, from);
        const msg = "integer cast doesn't fit";
        if (!self.is_wide(id)) { // 到 64 位以内：低半；查的时候高半得是低半（按目标扩好的）扩出来的
            if (check) {
                self.a.mov_rr(.x, .x11, .x9);
                self.canon(.x11, tk);
                self.a.cmp_rr(.x, .x11, .x9);
                self.a.b_cond(.ne, self.panic_label(msg, span));
                if (tk.signed) self.a.shift_ri(.x, .asr, .x12, .x11, 63) else self.a.mov_imm(.x, .x12, 0);
                self.a.cmp_rr(.x, .x12, .x10);
                self.a.b_cond(.ne, self.panic_label(msg, span));
            }
            self.canon(.x9, tk);
            self.put(id, .x9);
            return;
        }
        if (check) {
            if (fk.signed and !tk.signed) {
                self.a.tbnz(.x10, 63, self.panic_label(msg, span)); // 负数到无符号
            } else if (!fk.signed and tk.signed and tk.bits <= fk.bits) {
                self.check_fits(.x10, .{ .bits = tk.bits - 64, .signed = true }, msg, span);
            }
            if (tk.bits < fk.bits) self.check_fits(.x10, .{ .bits = tk.bits - 64, .signed = tk.signed }, msg, span);
        }
        self.put2(id, .x9, .x10);
    }

    // 取反（-x：subs / sbc 从 0 减）、按位取反；debug 档 -最小的有符号数 panic
    fn unary_wide(self: *Sel, id: ir.Id, x: ir.Unary, span: Span) !void {
        const k = self.kinds[id].!.wide;
        self.get2(.x9, .x10, x.operand);
        switch (x.op) {
            .bnot => {
                self.a.mvn(.x, .x9, .x9);
                self.a.mvn(.x, .x10, .x10);
            },
            .neg, .neg_wrap => {
                if (x.op == .neg and self.env.checks) {
                    if (!k.signed) return self.no("a64: negating an unsigned 128-bit integer");
                    if (k.bits != 128) return self.no("a64: checked negation of a narrow 128-bit integer");
                    // -最小值：低半是 0、高半是 0x8000…（负的里唯一取反还是负的）
                    self.a.mov_imm(.x, .x11, 0x8000000000000000);
                    self.a.cmp_rr(.x, .x10, .x11);
                    const ok = self.a.label();
                    self.a.b_cond(.ne, ok);
                    self.a.cbz(.x, .x9, self.panic_label("integer overflow", span));
                    self.a.bind(ok);
                }
                self.a.subs_rr(.x, .x9, .zr, .x9);
                self.a.sbc(.x, .x10, .zr, .x10);
            },
            else => return self.no(fmt.alloc_print(self.arena.allocator(), $"a64: 128-bit unary {#tag_name(x.op)}")),
        }
        self.put2(id, .x9, .x10);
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
        cfi_advance(&cfi, self.epilogue / 4); // 从第 8 字节到出口的 ldp 以后（出口 + 8）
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

    fn get_cell(self: *Sel, r: Reg, id: ir.Id, i: u32) void {
        if (!self.a.load(.x, r, .sp, (self.cells[id] + 8 * (i as i32)) as i64)) unreachable;
    }

    fn put_cell(self: *Sel, id: ir.Id, i: u32, r: Reg) void {
        if (!self.a.store(.x, r, .sp, (self.cells[id] + 8 * (i as i32)) as i64)) unreachable;
    }

    // 整个值原样拷（各格）
    fn copy(self: *Sel, id: ir.Id, from: ir.Id) void {
        const k = self.kinds[id] ?? return;
        for i in [0..cells_of(k)) {
            self.get_cell(.x9, from, i as u32);
            self.put_cell(id, i as u32, .x9);
        }
    }

    fn pair_of(self: *Sel, id: ir.Id) ?Pair {
        const k = self.kinds[id] ?? return null;
        return if (k == .pair) k.pair else null;
    }

    // 浮点的值：槽里是位模式（s 在低 4 字节）
    // 散列（同 x64 的 Sel.hash、intrinsics 的 bs_hash_*）：整数按 64 位（128 位的两段异或）、浮点按 f64 的位（±0 当 0）
    // 和种子异或再乘混；字节调 bs_hash_bytes；mix 是两个散列值合起来
    fn hash(self: *Sel, id: ir.Id, kind: hir.HashKind, input: ir.Id, other: ?ir.Id) !void {
        const k = self.kinds[input] ?? return self.no("a64: hash of a value without a slot");
        switch (kind) {
            .u64_ => {
                switch (k) {
                    .int => |ik| {
                        self.get(.x9, input);
                        if (ik.bits < 64) self.a.ubfx(.x, .x9, .x9, 0, ik.bits);
                    },
                    .wide => |wk| {
                        if (wk.bits != 128) return self.no("a64: hash of a wide int");
                        self.get_cell(.x9, input, 0);
                        self.get_cell(.x10, input, 1);
                        self.a.eor_rr(.x, .x9, .x9, .x10);
                    },
                    else => return self.no("a64: hash of a wide int"),
                }
                self.hash_u64();
            },
            .f64_ => {
                const f = switch (k) {
                    .float => |f| f,
                    else => return self.no("a64: hash of a wide float"),
                };
                if (f != .s and f != .d) return self.no("a64: hash of a half float");
                self.fget(.v0, input);
                if (f == .s) self.a.fcvt(.d, .s, .v0, .v0);
                self.a.fmov_to_gp(.d, .x9, .v0);
                self.a.shift_ri(.x, .lsl, .x10, .x9, 1); // 清掉符号位以后是 0 的（±0）按 0
                _ = self.a.cmp_imm(.x, .x10, 0);
                self.a.csel(.x, .x9, .x10, .x9, .eq);
                self.hash_u64();
            },
            .bytes => {
                self.get_cell(.x0, input, 0);
                self.get_cell(.x1, input, 1);
                self.a.bl_symbol(self.env.module.symbol("bs_hash_bytes"));
                self.a.mov_rr(.x, .x9, .x0);
            },
            .mix => {
                self.get(.x9, input);
                self.get(.x10, other.!);
                self.a.eor_rr(.x, .x9, .x9, .x10);
                self.mix64(0x4b33a62ed433d4a3);
            },
        }
        self.put(id, .x9);
    }

    fn hash_u64(self: *Sel) void {
        self.a.address_of(.x10, self.env.module.symbol("bs_hash_seed"), 0);
        if (!self.a.load(.x, .x10, .x10, 0)) unreachable;
        self.a.eor_rr(.x, .x9, .x9, .x10);
        self.mix64(0x8bb84b93962eacc9);
    }

    // x9 = 低 64 位 ^ 高 64 位（x9 * k 的 128 位乘积）
    fn mix64(self: *Sel, k: u64) void {
        self.a.mov_imm(.x, .x10, k);
        self.a.mul(.x, .x11, .x9, .x10);
        self.a.umulh(.x12, .x9, .x10);
        self.a.eor_rr(.x, .x9, .x11, .x12);
    }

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
        const what = switch (k) {
            .int => |i| return i,
            .float => "float",
            .pair => "pair",
            .agg => "aggregate",
            .wide => "128-bit integer",
        };
        return self.no(fmt.alloc_print(self.arena.allocator(), $"a64: {what} where an integer is expected ({self.cur_op})"));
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

    // 除以常量（不是 0、1，有符号的不是 -1、最小值）：x9 是 n，商放进 x11——2 的幂移位，别的乘魔数取高位再移位
    // （mc/divide.bsl，同 x64 的 div_by_const；按 64 位算，值已经按自己的符号扩好）
    fn div_by_const(self: *Sel, x: ir.Binary, k: Int) bool {
        const c = if (self.f.values.items[x.rhs].op is .int v) v else return false;
        if (c == 0 or c == 1) return false;
        if (k.signed and (c == -1 or c < -(1 as i512 << 63) + 1 or c > (1 as i512 << 63) - 1)) return false;
        if (!k.signed and (c < 0 or c > (~(0 as u64) as i512))) return false;
        if (k.signed) {
            const d = #trunc(i64, c);
            const ad: u64 = if (d < 0) (0 -% #bit_cast(u64, d)) else #bit_cast(u64, d);
            if (divide.log2_exact(ad)) |sh| { // (n + (n < 0 ? 2^sh - 1 : 0)) >> sh，除数是负的再取负
                self.a.shift_ri(.x, .asr, .x13, .x9, 63);
                self.a.shift_ri(.x, .lsr, .x13, .x13, 64 - sh);
                self.a.add_rr(.x, .x13, .x9, .x13);
                self.a.shift_ri(.x, .asr, .x11, .x13, sh);
                if (d < 0) self.a.neg(.x, .x11, .x11);
                return true;
            }
            const m = divide.signed(d);
            self.a.mov_imm(.x, .x12, #bit_cast(u64, m.magic));
            self.a.smulh(.x11, .x9, .x12);
            if (d > 0 and m.magic < 0) self.a.add_rr(.x, .x11, .x11, .x9);
            if (d < 0 and m.magic > 0) self.a.sub_rr(.x, .x11, .x11, .x9);
            if (m.shift != 0) self.a.shift_ri(.x, .asr, .x11, .x11, m.shift);
            self.a.add_shifted(.x, .x11, .x11, .x11, .lsr, 63); // 往零取整：负的加 1
            return true;
        }
        const d = #trunc(u64, #bit_cast(u512, c));
        if (divide.log2_exact(d)) |sh| {
            self.a.shift_ri(.x, .lsr, .x11, .x9, sh);
            return true;
        }
        const m = divide.unsigned(d);
        self.a.mov_imm(.x, .x12, m.magic);
        self.a.umulh(.x11, .x9, .x12);
        if (!m.add) {
            if (m.shift != 0) self.a.shift_ri(.x, .lsr, .x11, .x11, m.shift);
        } else {
            self.a.sub_rr(.x, .x13, .x9, .x11);
            self.a.shift_ri(.x, .lsr, .x13, .x13, 1);
            self.a.add_rr(.x, .x11, .x13, .x11);
            if (m.shift > 1) self.a.shift_ri(.x, .lsr, .x11, .x11, m.shift - 1);
        }
        return true;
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
            .slice => {
                self.a.mov_rr(.x, .x0, .x16);
                self.a.mov_rr(.x, .x1, .x17);
                self.a.mov_rr(.x, .x2, .x15);
                self.a.address_of(.x3, m.string(w.file), 0);
                self.a.mov_imm(.w, .x4, w.line as u64);
                self.a.bl_symbol(m.symbol("bs_panic_slice"));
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
        self.cur_op = #tag_name(v.op);
        self.mark(v.span);
        switch (v.op) {
            .int => |x| {
                const bits = #bit_cast(u512, x);
                self.a.mov_imm(.x, .x9, #trunc(u64, bits));
                self.put_cell(id, 0, .x9);
                if (self.is_wide(id)) { // 高半（已经是按位数扩好的常量）
                    self.a.mov_imm(.x, .x9, #trunc(u64, bits >> 64));
                    self.put_cell(id, 1, .x9);
                }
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
                self.get(.x9, x); // 128 位的整数当地址：低半
                if (self.is_wide(id)) { // 地址当 128 位的整数：高半是 0
                    self.a.mov_imm(.x, .x10, 0);
                    self.put2(id, .x9, .x10);
                    return;
                }
                if (self.kinds[id]) |k| if (k == .int) self.canon(.x9, k.int);
                self.put(id, .x9);
            },
            .int_to_float => |x| {
                if (self.is_wide(x)) { // 128 位的：调 std 的 __float[un]ti[sd]f
                    const f = self.float_of(id) ?? return self.no("a64: int_to_float target");
                    const signed = self.kinds[x].!.wide.signed;
                    self.get2(.x0, .x1, x);
                    const name = if (signed) (if (f == .s) "__floattisf" else "__floattidf") else (if (f == .s) "__floatuntisf" else "__floatuntidf");
                    self.a.bl_symbol(self.env.module.symbol(name));
                    self.fput(id, .v0);
                    return;
                }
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
                if (from == .agg or to == .agg) { // 按内存里的样子：写进聚合的槽、从聚合的槽里读出来（两边一样大）
                    if (to == .agg) self.store_from(x, .sp, self.cells[id] as i64) else self.load_into(id, .sp, self.cells[x] as i64);
                    return;
                }
                if (from == .wide and to == .wide) { // i128 ⇄ u128：两格照搬（按目标的位数扩）
                    self.get2(.x9, .x10, x);
                    self.put2(id, .x9, .x10);
                    return;
                }
                if (from == .wide or to == .wide or from == .pair or to == .pair) return self.no("a64: bit_cast of a 128-bit integer or a pair");
                if (from == .float and from.float == .s and to == .int) { // 槽里 f32 只有低 4 字节是它：零扩展再按整数的样子扩展
                    if (!self.a.load(.w, .x9, .sp, self.cells[x] as i64)) unreachable;
                } else self.get(.x9, x);
                if (to == .int) self.canon(.x9, to.int);
                self.put(id, .x9);
            },
            .ref, .freeze, .bool_to_int, .assume_zero_end, .widen_error => |x| self.copy(id, x),
            .expect => |x| {
                self.get(.x9, x.cond);
                self.put(id, .x9);
            },
            .poison, .unit, .uninitialized => {}, // 没有初值（undefined）：槽里是什么就是什么
            .bind => |x| self.copy(id, x.value), // 绑定当值就是绑上的那个值
            .slot => |x| {
                // 形参的存储里是传进来的值（同 bir：形参沿用序言建的槽）；debug 档没初值的填 0xAA（同 bir 的 fill）
                const init: ?ir.Id = if (x.local.is_param) self.param_value(x.local) else x.init;
                const size = self.size_of(v.ty);
                if (init) |i| {
                    if (self.kinds[i] == null) return self.no("a64: initial value without a value");
                    self.store_from(i, .sp, self.stores[id] as i64);
                } else if (self.env.checks) {
                    self.a.mov_imm(.x, .x9, 0xAAAAAAAAAAAAAAAA);
                    var off: u32 = 0;
                    while (off < size) : (off += 8) self.store_bytes(.x9, .sp, self.stores[id] + (off as i32), 8); // 存储按 8 字节取整，整格填
                }
            },
            .bytes => |str| { // 字符串字面量：（地址, 长度）
                self.a.address_of(.x9, self.env.module.string(str), 0);
                self.put_cell(id, 0, .x9);
                self.a.mov_imm(.x, .x9, str.len);
                self.put_cell(id, 1, .x9);
            },
            .error_name => |name| {
                self.a.mov_imm(.x, .x9, self.env.error_code(self.env.ctx, name));
                self.put(id, .x9);
            },
            .layout => |q| { // 没有值的类型（void）是 0（同 ops.layout_value）
                const empty = q.of.data == .void_ or q.of.data == .noreturn;
                const n: u64 = if (empty) 0 else if (q.align) types.type_align(self.env.layout, q.of) as u64 else self.size_of(q.of);
                self.a.mov_imm(.x, .x9, n);
                self.put(id, .x9);
            },
            .len, .closure_ctx => |x| {
                if (self.pair_of(x) == null) return self.no("a64: len of a non-slice");
                self.get_cell(.x9, x, 1);
                self.put(id, .x9);
            },
            .ptr => |x| {
                if (self.pair_of(x) == null) return self.no("a64: ptr of a non-slice");
                self.get_cell(.x9, x, 0);
                self.put(id, .x9);
            },
            .slice => |x| try self.slice(id, x, v),
            .iface => |it| { // 接口值：（上下文, 函数表）；表由 mc.data 建（同 x64）
                self.get(.x9, it.context);
                self.put_cell(id, 0, .x9);
                self.a.address_of(.x9, data.iface_table(self.cx(), it.table, it.slots), 0);
                self.put_cell(id, 1, .x9);
            },
            .error_text => |x| { // 错误名：表里第 code 项（一项 16 字节：指针、长度；同 x64）
                self.get(.x10, x);
                self.a.address_of(.x9, data.error_slices(self.cx()), 0);
                self.a.add_shifted(.x, .x9, .x9, .x10, .lsl, 4);
                for c in [0..2) {
                    if (!self.a.load(.x, .x11, .x9, (c * 8) as i64)) unreachable;
                    self.put_cell(id, c as u32, .x11);
                }
            },
            .enum_name => |x| try self.enum_name(id, x),
            .fn_ref => |fd| { // 函数当 *fn 的值：按 C 约定的入口（两边传法不一样时是转接函数 名字.cfn，Env.fn_pointer）
                const sig = ir.callback(v.ty) ?? return self.no("a64: fn_ref type");
                self.a.address_of(.x9, self.env.module.symbol(self.env.fn_pointer(self.env.ctx, fd, sig)), 0);
                self.put(id, .x9);
            },
            .closure => |cl| { // Fn：（函数, 环境）；函数按 basalt 之间的约定（同 x64）
                self.a.address_of(.x9, self.env.module.symbol(self.env.callee_name(self.env.ctx, cl.func)), 0);
                self.put_cell(id, 0, .x9);
                if (cl.context) |c| self.get(.x9, c) else self.a.mov_imm(.x, .x9, 0);
                self.put_cell(id, 1, .x9);
            },
            .has_at => |x| { // 按地址读可选值有没有（同 x64：?*T 看指针，别的看载荷后面那个字节）
                const t = self.f.values.items[x].ty;
                if (t.data != .optional) return self.no("a64: has_at of a non-optional");
                self.get(.x10, x);
                if (t.data.optional.data == .pointer) {
                    if (!self.a.load(.x, .x9, .x10, 0)) unreachable;
                    self.a.cmp_rr(.x, .x9, .zr);
                    self.a.cset(.x, .x9, .ne);
                } else {
                    self.addr_into(.x10, .x10, self.size_of(t.data.optional) as i64);
                    self.load_bytes(.x9, .x10, 0, 1, false);
                }
                self.put(id, .x9);
            },
            .tag => |x| { // 联合的值的标签（在开头）
                if (self.f.values.items[x].ty.data != .union_ or !self.is_agg(x)) return self.no("a64: tag of a non-union");
                self.load_into(id, .sp, self.cells[x] as i64);
            },
            .hash => |h| try self.hash(id, h.kind, h.input, h.other),
            .tag_at => |x| { // 按地址读联合的标签（在开头）
                if (self.f.values.items[x].ty.data != .union_) return self.no("a64: tag of a non-union");
                self.get(.x10, x);
                self.load_into(id, .x10, 0);
            },
            .project => |pj| { // 联合的值里第 index 个变体的载荷；debug 档查是不是当前的那个
                const t = self.f.values.items[pj.base].ty;
                if (t.data != .union_ or !self.is_agg(pj.base)) return self.no("a64: project of a non-union");
                const base = self.cells[pj.base] as i64;
                if (pj.checked and self.env.checks) {
                    const tt = t.data.union_.tag ?? return self.no("a64: checked project of an untagged union");
                    self.addr_into(.x10, .sp, base);
                    self.load_bytes(.x9, .x10, 0, self.size_of(tt), false);
                    self.a.mov_imm(.x, .x11, self.tag_value(tt, pj.index, true));
                    self.a.cmp_rr(.x, .x9, .x11);
                    self.a.b_cond(.ne, self.panic_label("read a union variant that isn't the active one", v.span));
                }
                if (self.kinds[id] == null) return;
                self.load_into(id, .sp, base + (types.union_payload_offset(self.env.layout, t) as i64));
            },
            .variant => |vr| { // 造联合：开头写变体的标签，后面放载荷
                const t = v.ty;
                if (t.data != .union_) return self.no("a64: variant of a non-union");
                const tt = t.data.union_.tag ?? return self.no("a64: variant of an untagged union");
                const base = self.cells[id] as i64;
                self.a.mov_imm(.x, .x9, self.tag_value(tt, vr.index, false));
                self.addr_into(.x10, .sp, base);
                self.store_bytes(.x9, .x10, 0, self.size_of(tt));
                if (vr.value) |pv| if (self.kinds[pv] != null) self.store_from(pv, .sp, base + (types.union_payload_offset(self.env.layout, t) as i64));
            },
            .offset => |o| { // 指针加减 count 个元素（同 x64）
                if (v.ty.data != .pointer) return self.no("a64: offset of a non-pointer");
                self.get(.x9, o.base);
                self.get(.x10, o.count);
                if (o.subtract) self.a.neg(.x, .x10, .x10);
                self.scaled_add(.x9, .x10, self.size_of(v.ty.data.pointer.elem));
                self.put(id, .x9);
            },
            .static_slice => |arr| { // 常量数组当切片：（地址, 长度）；收不了的常量请 LLVM 那边建（同 x64）
                const sym = data.const_array(self.cx(), arr) ?? self.env.module.symbol(self.env.const_array(self.env.ctx, arr));
                self.a.address_of(.x9, sym, 0);
                self.put_cell(id, 0, .x9);
                self.a.mov_imm(.x, .x9, arr.ty.data.array.len);
                self.put_cell(id, 1, .x9);
            },
            .array_view => |x| { // 固定数组（的地址）当切片：（地址, 长度）
                const bt = self.f.values.items[x].ty;
                const t = if (bt.data == .pointer) bt.data.pointer.elem else bt;
                if (t.data != .array) return self.no("a64: array view of a non-array");
                // 基址是指针，或者是地址（address 的值：BIR 里类型是所指的数组）；数组的值本身是聚合，预查挡掉了
                self.get(.x9, x);
                self.put_cell(id, 0, .x9);
                self.a.mov_imm(.x, .x9, t.data.array.len);
                self.put_cell(id, 1, .x9);
            },
            .some => |x| {
                if (self.is_agg(id)) { // 载荷放在开头，后面的标志写 1
                    self.store_from(x, .sp, self.cells[id] as i64);
                    self.a.mov_imm(.x, .x9, 1);
                    self.put_tag(id, .x9);
                    return;
                }
                if (self.pair_of(id) == null) return self.copy(id, x); // 可选的指针：就是指针
                self.copy_cell(id, 0, x);
                self.a.mov_imm(.x, .x9, 1);
                self.put_cell(id, 1, .x9);
            },
            .none, .success => {
                if (v.op == .success and v.op.success != null and self.is_agg(id)) {
                    self.store_from(v.op.success.!, .sp, self.cells[id] as i64);
                    self.put_tag(id, .zr);
                    return;
                }
                if (v.op == .success and v.op.success != null) {
                    if (self.pair_of(id) == null) return self.no("a64: success with a payload");
                    self.copy_cell(id, 0, v.op.success.!);
                    self.put_cell(id, 1, .zr);
                    return;
                }
                for i in [0..cells_of(self.kinds[id].!)) { self.put_cell(id, i as u32, .zr); }
            },
            .failure => |x| {
                if (self.is_agg(id)) { // 载荷清零、后面写错误编号
                    for i in [0..cells_of(self.kinds[id].!)) { self.put_cell(id, i as u32, .zr); }
                    self.get(.x9, x);
                    self.put_tag(id, .x9);
                    return;
                }
                self.get(.x9, x);
                if (self.pair_of(id) != null) {
                    self.put_cell(id, 0, .zr); // 载荷清零（不留上次的）
                    self.put_cell(id, 1, .x9);
                } else self.put(id, .x9);
            },
            .has, .is_error => |x| { // 可选值：有没有；错误联合：是不是错误（编号不是 0）
                if (self.is_agg(x)) self.get_tag(.x9, x) else if (self.pair_of(x) != null) self.get_cell(.x9, x, 1) else self.get(.x9, x);
                self.a.cmp_rr(.x, .x9, .zr);
                self.a.cset(.x, .x9, .ne);
                self.put(id, .x9);
            },
            .error_code => |x| {
                if (self.is_agg(x)) self.get_tag(.x9, x) else if (self.pair_of(x) != null) self.get_cell(.x9, x, 1) else self.get(.x9, x);
                self.put(id, .x9);
            },
            .payload => |x| {
                if (self.is_agg(x)) return self.load_into(id, .sp, self.cells[x] as i64);
                if (self.pair_of(x) == null) return self.no("a64: payload of a non-pair");
                self.copy_cell(id, 0, x);
            },
            .unwrap => |u| {
                if (self.is_agg(u.value)) {
                    if (u.checked) {
                        self.get_tag(.x9, u.value);
                        self.a.cbz(.x, .x9, self.panic_label("unwrapped an empty optional ('.!')", v.span));
                    }
                    return self.load_into(id, .sp, self.cells[u.value] as i64);
                }
                const pair = self.pair_of(u.value) != null;
                if (u.checked) {
                    self.get_cell(.x9, u.value, if (pair) 1 else 0);
                    self.a.cbz(.x, .x9, self.panic_label(if (pair) "unwrapped an empty optional ('.!')" else "unwrapped a null pointer ('.!')", v.span));
                }
                self.copy_cell(id, 0, u.value);
            },
            .array_len => |x| {
                const t = self.f.values.items[x].ty;
                if (t.data != .array) return self.no("a64: array_len of a non-array");
                self.a.mov_imm(.x, .x9, t.data.array.len);
                self.put(id, .x9);
            },
            .address => |x| try self.address(id, x, v.span),
            .load => |p| {
                if (self.kinds[id] == null) return self.no("a64: load without a value");
                self.get(.x10, p);
                self.load_into(id, .x10, 0);
            },
            .store => |x| {
                if (self.kinds[x.value] == null) return;
                self.get(.x10, x.address);
                self.store_from(x.value, .x10, 0);
            },
            .record => |fields| {
                const t = v.ty;
                if (t.data != .struct_ or t.data.struct_.backing != null) return self.no("a64: record of a non-struct");
                for fv, i in fields, [0..) {
                    if (self.kinds[fv] == null) continue;
                    const off = types.field_offset(self.env.layout, t.data.struct_, i);
                    self.store_from(fv, .sp, (self.cells[id] as i64) + (off as i64));
                }
            },
            .array => |items| { // 数组、向量（scalarize 拼回来的）的值
                const el = elems_of(v.ty) ?? return self.no("a64: array of a non-array type");
                const es = self.size_of(el.elem);
                for x, i in items, [0..) {
                    if (self.kinds[x] == null) continue;
                    self.store_from(x, .sp, (self.cells[id] as i64) + ((i * es) as i64));
                }
            },
            .field => |x| {
                const bt = self.f.values.items[x.base].ty;
                if (self.kinds[x.base].! != .agg or bt.data != .struct_) return self.no("a64: field of a non-struct value");
                if (self.kinds[id] == null) return;
                const off = types.field_offset(self.env.layout, bt.data.struct_, x.index);
                self.load_into(id, .sp, (self.cells[x.base] as i64) + (off as i64));
            },
            .array_item => |x| { // 数组、向量的值里的第 i 个：debug 档查下标
                const bt = self.f.values.items[x.base].ty;
                const el = elems_of(bt) ?? return self.no("a64: element of a non-array value");
                if (self.kinds[x.base].! != .agg) return self.no("a64: element of a non-aggregate value");
                self.addr_into(.x9, .sp, self.cells[x.base] as i64);
                self.get(.x10, x.index);
                if (x.checked and self.env.checks) {
                    self.a.mov_imm(.x, .x17, el.len);
                    self.a.cmp_rr(.x, .x10, .x17);
                    self.a.mov_rr(.x, .x16, .x10);
                    const l = self.a.label();
                    self.panics.push(.{ .label = l, .kind = .index, .msg = "", .span = v.span });
                    self.a.b_cond(.hs, l);
                }
                self.scaled_add(.x9, .x10, self.size_of(el.elem));
                if (self.kinds[id] == null) return;
                self.load_into(id, .x9, 0);
            },
            .resize => |x| try self.resize(id, x.value, x.checked, v.span),
            .enum_cast => |x| {
                if (x.checked and self.env.checks) return self.no("a64: checked enum cast");
                try self.resize(id, x.value, false, v.span);
            },
            .numeric => |x| try self.numeric(id, x.op, x.args),
            .atomic => |x| try self.atomic(id, x),
            .trace => |begin| { // 错误的返回追踪（同 x64）：bs_err_trace(begin, 文件, 行, 函数名)，release 档没有
                if (!self.env.checks) return;
                const w = self.env.where (self.env.ctx, v.span);
                const m = self.env.module;
                self.a.mov_imm(.x, .x0, if (begin) 1 else 0);
                self.a.address_of(.x1, m.string(w.file), 0);
                self.a.mov_imm(.x, .x2, w.line);
                self.a.address_of(.x3, m.string(self.src.display), 0);
                self.a.bl_symbol(m.symbol("bs_err_trace"));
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
                if (self.is_wide(x.lhs) or self.is_wide(x.rhs)) return self.cmp_wide(id, x);
                if (self.pair_of(x.lhs) != null and self.f.values.items[x.lhs].ty.data == .slice) return self.cmp_slices(id, x);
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

    // 两个寄存器收回来的一对（调用的结果）：fa 的第一格在 v0、第二格在 r0
    fn receive_pair(self: *Sel, id: ir.Id, pk: Pair, r0: Reg, r1: Reg) void {
        if (pk.fa) |f| {
            if (!self.a.fstore(f, .v0, .sp, self.cells[id] as i64)) unreachable;
            self.canon(r0, pk.b);
            self.put_cell(id, 1, r0);
            return;
        }
        self.canon(r0, pk.a);
        self.put_cell(id, 0, r0);
        self.canon(r1, pk.b);
        self.put_cell(id, 1, r1);
    }

    // 第一格拷成 id（浮点的照位模式）
    fn copy_cell(self: *Sel, id: ir.Id, i: u32, from: ir.Id) void {
        self.get_cell(.x9, from, 0);
        self.put_cell(id, i, .x9);
    }

    // a[lo..hi]：debug 档查 lo <= hi <= len（同 x64 的 slice、ops.slice_value；基址是指向数组的指针的用数组的长度）
    fn slice(self: *Sel, id: ir.Id, x: ir.Slice, v: *const ir.Value) !void {
        if (v.ty.data != .slice) return self.no("a64: slice of a non-slice type");
        const elem = v.ty.data.slice.elem;
        const bt = self.f.values.items[x.base].ty;
        const from_slice = self.pair_of(x.base) != null;
        const to_array = bt.data == .pointer and bt.data.pointer.elem.data == .array;
        const many = !from_slice and !to_array and bt.data == .pointer; // [*]T：没有长度，要写到哪儿，只查 lo <= hi
        if (!from_slice and !to_array and !many) return self.no("a64: slice base");
        if (many and x.hi == null) return self.no("a64: slice of a many-pointer without an end");
        self.get(.x16, x.lo);
        if (from_slice) self.get_cell(.x12, x.base, 1) else if (to_array) self.a.mov_imm(.x, .x12, bt.data.pointer.elem.data.array.len);
        if (x.hi) |hi| self.get(.x17, hi) else self.a.mov_rr(.x, .x17, .x12);
        if (many) self.a.mov_rr(.x, .x12, .x17);
        if (self.env.checks) {
            self.a.mov_rr(.x, .x15, .x12); // 长度（panic 的第三个参数；[*]T 的是 hi）
            const bad = self.a.label();
            self.panics.push(.{ .label = bad, .kind = .slice, .msg = "", .span = v.span });
            self.a.cmp_rr(.x, .x16, .x17);
            self.a.b_cond(.hi, bad);
            if (!many) {
                self.a.cmp_rr(.x, .x17, .x12);
                self.a.b_cond(.hi, bad);
            }
        }
        if (from_slice) self.get_cell(.x9, x.base, 0) else self.get(.x9, x.base);
        self.a.mov_rr(.x, .x10, .x16);
        self.scaled_add(.x9, .x10, self.size_of(elem));
        self.put_cell(id, 0, .x9);
        self.a.sub_rr(.x, .x9, .x17, .x16);
        self.put_cell(id, 1, .x9);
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
        if (self.is_wide(id) or self.is_wide(from)) return self.resize_wide(id, from, checked, span);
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
                self.addr_into(.x9, .sp, self.stores[sl] as i64); // 帧大于 4 KiB 时放不进立即数
            },
            .global => |g| {
                elem = g.ty.!;
                const sym = self.env.module.symbol(self.env.global_name(self.env.ctx, g));
                if (g.is_threadlocal) self.a.tls_le(.x9, sym) else self.a.address_of(.x9, sym, 0);
            },
            .value => |b| {
                const t = self.f.values.items[b].ty;
                if (t.data != .pointer and t.data != .slice) return self.no("a64: address through a non-pointer");
                elem = ir.element(t) ?? return self.no("a64: address base");
                if (t.data == .slice) { // 切片：第一格是地址；下标 debug 档按第二格（长度）查
                    self.get_cell(.x9, b, 0);
                    if (loc.index) |index| {
                        self.get(.x10, index);
                        if (loc.checked and self.env.checks) {
                            self.get_cell(.x17, b, 1);
                            self.a.cmp_rr(.x, .x10, .x17);
                            self.a.mov_rr(.x, .x16, .x10);
                            const l = self.a.label();
                            self.panics.push(.{ .label = l, .kind = .index, .msg = "", .span });
                            self.a.b_cond(.hs, l);
                        }
                        self.scaled_add(.x9, .x10, self.size_of(elem));
                    }
                    for n in loc.fields {
                        if (elem.data != .struct_ or elem.data.struct_.backing != null) return self.no("a64: field of a non-struct");
                        const off = types.field_offset(self.env.layout, elem.data.struct_, n);
                        if (off != 0 and !self.a.add_imm(.x, .x9, .x9, off)) return self.no("a64: large field offset");
                        elem = elem.data.struct_.fields.items[n].ty;
                    }
                    self.put(id, .x9);
                    return;
                }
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
            .variant => |vb| { // 联合（的存储）里第 index 个变体的载荷：debug 档查它是不是现在的（同 x64）
                const t = self.f.values.items[vb.parent].ty;
                if (t.data != .union_) return self.no("a64: variant base of a non-union");
                elem = t.data.union_.variants.items[vb.index].payload;
                self.get(.x9, vb.parent);
                if (loc.checked and self.env.checks) {
                    const tt = t.data.union_.tag ?? return self.no("a64: checked variant of an untagged union");
                    self.load_bytes(.x10, .x9, 0, self.size_of(tt), false);
                    self.a.mov_imm(.x, .x11, self.tag_value(tt, vb.index, true));
                    self.a.cmp_rr(.x, .x10, .x11);
                    self.a.b_cond(.ne, self.panic_label("read a union variant that isn't the active one", span));
                }
                self.addr_into(.x9, .x9, types.union_payload_offset(self.env.layout, t) as i64);
            },
            .optional => |b| { // 可选值（的存储）里的载荷：checked 时两档都查有没有（同 x64）
                const t = self.f.values.items[b].ty;
                const payload = t.data.optional;
                if (payload.data == .pointer) return self.no("a64: optional pointer base");
                elem = payload;
                self.get(.x9, b);
                if (loc.checked) {
                    self.addr_into(.x10, .x9, self.size_of(payload) as i64);
                    self.load_bytes(.x10, .x10, 0, 1, false);
                    self.a.cbz(.x, .x10, self.panic_label("unwrapped an empty optional ('.!')", span));
                }
            },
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

    // 联合第 index 个变体的标签值（标签枚举的那个成员的值，同 x64 的 check_variant）；loaded：和按无符号读进来的比（截到标签的宽度）
    fn tag_value(self: *Sel, tt: *Type, index: u32, loaded: bool) u64 {
        const v = #trunc(u64, #bit_cast(u128, tt.data.enum_.members.items[index].value));
        const bits = self.size_of(tt) * 8;
        return if (loaded and bits < 64) v & (((1 as u64) << #trunc(u6, bits)) - 1) else v;
    }

    // 写常量数据（mc.data）用的
    fn cx(self: *Sel) data.Cx {
        return .{ .env = &self.env, .arena = self.arena };
    }

    // 枚举值的名字（同 x64）：一个个比成员的值，对上的给它的名字；不认识的给 "?"
    fn enum_name(self: *Sel, id: ir.Id, x: ir.Id) !void {
        const t = self.f.values.items[x].ty;
        if (t.data != .enum_) return self.no("a64: enum_name of a non-enum");
        const k = try self.int_of(x);
        const done = self.a.label();
        self.get(.x9, x);
        var seen = self.arena.list(i128);
        for m in t.data.enum_.members.items {
            var dup = false;
            for v in seen.items() { dup = dup or v == m.value; }
            if (dup) continue;
            seen.push(m.value);
            const next = self.a.label();
            self.a.mov_imm(.x, .x10, #trunc(u64, #bit_cast(u128, m.value)));
            self.canon(.x10, k);
            self.a.cmp_rr(.x, .x9, .x10);
            self.a.b_cond(.ne, next);
            self.a.address_of(.x11, self.env.module.string(m.name), 0);
            self.a.mov_imm(.x, .x12, m.name.len);
            self.a.b(done);
            self.a.bind(next);
        }
        self.a.address_of(.x11, self.env.module.string("?"), 0);
        self.a.mov_imm(.x, .x12, 1);
        self.a.bind(done);
        self.put_cell(id, 0, .x11);
        self.put_cell(id, 1, .x12);
    }

    fn is_agg(self: *Sel, id: ir.Id) bool {
        return self.kinds[id] != null and self.kinds[id].! == .agg;
    }

    // 可选值、错误联合在内存里的样子（types.type_size）：载荷在开头，后面是标志（i8）/ 错误编号（u16，2 对齐）。给（偏移, 大小）
    fn tag_of(self: *Sel, t: *Type) struct { off: u32, size: u32 } {
        return switch (t.data) {
            .optional => |e| .{ .off = self.size_of(e), .size = 1 },
            .error_union => |u| .{ .off = (self.size_of(u.payload) + 1) & ~(1 as u32), .size = 2 },
            else => unreachable,
        };
    }

    // 聚合的可选值、错误联合的标志 / 错误编号：读进 r（零扩展）、从 r 写
    fn get_tag(self: *Sel, r: Reg, id: ir.Id) void {
        const tg = self.tag_of(self.f.values.items[id].ty);
        self.addr_into(.x10, .sp, (self.cells[id] as i64) + (tg.off as i64));
        self.load_bytes(r, .x10, 0, tg.size, false);
    }

    fn put_tag(self: *Sel, id: ir.Id, r: Reg) void {
        const tg = self.tag_of(self.f.values.items[id].ty);
        self.addr_into(.x10, .sp, (self.cells[id] as i64) + (tg.off as i64));
        self.store_bytes(r, .x10, 0, tg.size);
    }

    // r = base + off（放不进立即数时经 x16）
    fn addr_into(self: *Sel, r: Reg, base: Reg, off: i64) void {
        if (off >= 0 and self.a.add_imm(.x, r, base, off as u64)) return;
        self.a.mov_imm(.x, .x16, #bit_cast(u64, off));
        if (base == .sp) {
            _ = self.a.add_imm(.x, r, .sp, 0);
            self.a.add_rr(.x, r, r, .x16);
        } else self.a.add_rr(.x, r, base, .x16);
    }

    // 拷 size 个字节：dst + doff ← src + soff（先算 x12 = dst + doff，再算 x11 = src + soff：dst 不能是 x11）。
    // 大的调 memcpy（冲掉 x0 … x18：值都在槽里，这时没有拿着的寄存器）
    fn copy_mem(self: *Sel, dst: Reg, doff: i64, src: Reg, soff: i64, size: u32) void {
        if (size == 0) return;
        self.addr_into(.x12, dst, doff);
        self.addr_into(.x11, src, soff);
        if (size > 256) {
            self.a.mov_rr(.x, .x0, .x12);
            self.a.mov_rr(.x, .x1, .x11);
            self.a.mov_imm(.x, .x2, size);
            self.a.bl_symbol(self.env.module.symbol("memcpy"));
            return;
        }
        var off: u32 = 0;
        const widths = [_]u32{ 8, 4, 2, 1 };
        for w in widths {
            while (off + w <= size) : (off += w) {
                self.load_bytes(.x9, .x11, off as i32, w, false);
                self.store_bytes(.x9, .x12, off as i32, w);
            }
        }
    }

    // 内存里 base + off 的一个值读进 id 的槽：标量按大小（有符号的扩展）、两个 8 字节的成对值、聚合整块
    fn load_into(self: *Sel, id: ir.Id, base: Reg, off: i64) void {
        const t = self.f.values.items[id].ty;
        switch (self.kinds[id] ?? return) {
            .agg => |g| self.copy_mem(.sp, self.cells[id] as i64, base, off, g.size),
            .wide => { // 内存里是 16 个字节（小端：低半在前）
                self.addr_into(.x10, base, off);
                if (!self.a.load(.x, .x9, .x10, 0)) unreachable;
                if (!self.a.load(.x, .x11, .x10, 8)) unreachable;
                self.put2(id, .x9, .x11);
            },
            .pair => |pk| {
                self.addr_into(.x10, base, off);
                if (two_words(t)) {
                    for c in [0..2) {
                        if (!self.a.load(.x, .x9, .x10, (c * 8) as i64)) unreachable;
                        self.put_cell(id, c as u32, .x9);
                    }
                    return;
                }
                // 载荷是标量的可选值、错误联合：载荷（按大小、有符号的扩展；浮点是位模式）、后面的标志 / 错误编号
                const payload = payload_of(t);
                self.load_bytes(.x9, .x10, 0, self.size_of(payload), pk.fa == null and pk.a.signed);
                self.put_cell(id, 0, .x9);
                const tg = self.tag_of(t);
                self.load_bytes(.x9, .x10, tg.off as i32, tg.size, false);
                self.put_cell(id, 1, .x9);
            },
            .int => |ik| {
                self.addr_into(.x10, base, off);
                self.load_bytes(.x9, .x10, 0, self.size_of(t), ik.signed);
                self.put(id, .x9);
            },
            .float => {
                self.addr_into(.x10, base, off);
                self.load_bytes(.x9, .x10, 0, self.size_of(t), false);
                self.put(id, .x9);
            },
        }
    }

    // id 的值写到内存里 base + off（base 不能是 x9、x11）
    fn store_from(self: *Sel, id: ir.Id, base: Reg, off: i64) void {
        const t = self.f.values.items[id].ty;
        switch (self.kinds[id] ?? return) {
            .agg => |g| self.copy_mem(base, off, .sp, self.cells[id] as i64, g.size),
            .wide => {
                self.addr_into(.x10, base, off);
                for c in [0..2) {
                    self.get_cell(.x9, id, c as u32);
                    if (!self.a.store(.x, .x9, .x10, (c * 8) as i64)) unreachable;
                }
            },
            .pair => {
                self.addr_into(.x10, base, off);
                if (two_words(t)) {
                    for c in [0..2) {
                        self.get_cell(.x9, id, c as u32);
                        if (!self.a.store(.x, .x9, .x10, (c * 8) as i64)) unreachable;
                    }
                    return;
                }
                const payload = payload_of(t);
                self.get_cell(.x9, id, 0);
                self.store_bytes(.x9, .x10, 0, self.size_of(payload));
                const tg = self.tag_of(t);
                self.get_cell(.x9, id, 1);
                self.store_bytes(.x9, .x10, tg.off as i32, tg.size);
            },
            .int, .float => {
                self.addr_into(.x10, base, off);
                self.get(.x9, id);
                self.store_bytes(.x9, .x10, 0, self.size_of(t));
            },
        }
    }

    fn load_bytes(self: *Sel, rt: Reg, base: Reg, off: i32, size: u32, signed: bool) void {
        const w = Width.of(size);
        const ok = if (signed and size < 8) self.a.load_signed(w, .x, rt, base, off as i64) else self.a.load(w, rt, base, off as i64);
        if (!ok) #panic("a64: frame too large");
    }

    fn store_bytes(self: *Sel, rt: Reg, base: Reg, off: i32, size: u32) void {
        if (!self.a.store(Width.of(size), rt, base, off as i64)) #panic("a64: frame too large");
    }

    // r 里 64 位的 1 的个数放回 r（没有 SIMD 的 cnt：按位并行数，SWAR）；借 x15、x16
    fn swar_popcount(self: *Sel, r: Reg) void {
        self.a.shift_ri(.x, .lsr, .x15, r, 1);
        if (!self.a.and_imm(.x, .x15, .x15, 0x5555555555555555)) unreachable;
        self.a.sub_rr(.x, r, r, .x15);
        self.a.shift_ri(.x, .lsr, .x15, r, 2);
        if (!self.a.and_imm(.x, .x15, .x15, 0x3333333333333333)) unreachable;
        if (!self.a.and_imm(.x, r, r, 0x3333333333333333)) unreachable;
        self.a.add_rr(.x, r, r, .x15);
        self.a.shift_ri(.x, .lsr, .x15, r, 4);
        self.a.add_rr(.x, r, r, .x15);
        if (!self.a.and_imm(.x, r, r, 0x0F0F0F0F0F0F0F0F)) unreachable;
        self.a.mov_imm(.x, .x16, 0x0101010101010101);
        self.a.mul(.x, r, r, .x16);
        self.a.shift_ri(.x, .lsr, r, r, 56);
    }

    // #ctz / #clz / #pop_count / #min / #max / #abs / #rotl / #rotr / #bit_reverse / #byte_swap（同 x64 的 numeric）：值都是扩好的 64 位，
    // 只看低 bits 位的先零扩展；浮点的 #sqrt / #abs / #min / #max / #fma（fminnm / fmaxnm：有 NaN 取另一个，-0 比 +0 小，同 llvm.minimumnum）
    fn numeric(self: *Sel, id: ir.Id, op: hir.Intr, args: []const ir.Id) !void {
        if (self.float_of(args[0])) |f| {
            self.fget(.v0, args[0]);
            switch (op) {
                .sqrt => self.a.fsqrt(f, .v0, .v0),
                .abs => self.a.fabs(f, .v0, .v0),
                .min, .max => {
                    self.fget(.v1, args[1]);
                    if (op == .min) self.a.fminnm(f, .v0, .v0, .v1) else self.a.fmaxnm(f, .v0, .v0, .v1);
                },
                .fma => {
                    self.fget(.v1, args[1]);
                    self.fget(.v2, args[2]);
                    self.a.fmadd(f, .v0, .v0, .v1, .v2);
                },
                else => return self.no(fmt.alloc_print(self.arena.allocator(), $"a64: float numeric {#tag_name(op)}")),
            }
            self.fput(id, .v0);
            return;
        }
        if (self.is_wide(args[0])) return self.numeric_wide(id, op, args);
        const k = try self.int_of(args[0]);
        const bits = k.bits;
        const unsigned = Int{ .bits, .signed = false };
        self.get(.x9, args[0]);
        switch (op) {
            .ctz => { // 第 bits 位置 1：0 的结果是 bits
                self.canon(.x9, unsigned);
                if (bits < 64 and !self.a.orr_imm(.x, .x9, .x9, (1 as u64) << #trunc(u6, bits))) unreachable;
                self.a.rbit(.x, .x9, .x9);
                self.a.clz(.x, .x9, .x9);
            },
            .clz => { // 64 位的 clz 减去高出的 64 - bits 位
                self.canon(.x9, unsigned);
                self.a.clz(.x, .x9, .x9);
                if (bits < 64 and !self.a.sub_imm(.x, .x9, .x9, 64 - bits)) unreachable;
            },
            .pop_count => {
                self.canon(.x9, unsigned);
                self.swar_popcount(.x9);
            },
            .min, .max => {
                self.get(.x10, args[1]);
                self.a.cmp_rr(.x, .x9, .x10);
                const c: Cond = if (op == .min) (if (k.signed) .lt else .lo) else (if (k.signed) .gt else .hi);
                self.a.csel(.x, .x9, .x9, .x10, c);
            },
            .abs => {
                if (k.signed) {
                    self.a.cmp_rr(.x, .x9, .zr);
                    self.a.csneg(.x, .x9, .x9, .x9, .ge);
                    self.canon(.x9, k); // 最小的负数取反回绕
                }
            },
            .rotl, .rotr => {
                self.get(.x10, args[1]);
                if (bits == 64 or bits == 32) { // 按寄存器的 ror（转的位数按宽度取模）；左转是右转 -n
                    const sz: encode.Size = if (bits == 64) .x else .w;
                    if (op == .rotl) self.a.neg(.x, .x10, .x10);
                    self.a.shift_rr(sz, .ror, .x9, .x9, .x10);
                    self.canon(.x9, k);
                } else {
                    // n % bits；左转 (x << n) | (x >> (bits - n))，右转反过来；n 是 0 时另一边移 bits 位得 0（x 只有 bits 位）
                    self.canon(.x9, unsigned);
                    self.a.mov_imm(.x, .x11, bits);
                    self.a.udiv(.x, .x12, .x10, .x11);
                    self.a.msub(.x, .x10, .x12, .x11, .x10);
                    self.a.sub_rr(.x, .x11, .x11, .x10); // bits - n
                    const first: encode.Shift = if (op == .rotl) .lsl else .lsr;
                    const second: encode.Shift = if (op == .rotl) .lsr else .lsl;
                    self.a.shift_rr(.x, first, .x12, .x9, .x10);
                    self.a.shift_rr(.x, second, .x9, .x9, .x11);
                    self.a.orr_rr(.x, .x9, .x9, .x12);
                    self.canon(.x9, k);
                }
            },
            .bit_reverse => { // 64 位倒过来，窄的再右移
                self.a.rbit(.x, .x9, .x9);
                if (bits < 64) self.a.shift_ri(.x, .lsr, .x9, .x9, 64 - bits);
                self.canon(.x9, k);
            },
            .byte_swap => {
                if (bits % 8 != 0) return self.no("a64: byte swap width");
                if (bits > 8) {
                    self.a.rev(.x, .x9, .x9);
                    if (bits < 64) self.a.shift_ri(.x, .lsr, .x9, .x9, 64 - bits);
                }
                self.canon(.x9, k);
            },
            else => return self.no(fmt.alloc_print(self.arena.allocator(), $"a64: numeric {#tag_name(op)}")),
        }
        self.put(id, .x9); // #ctz 这些的结果是 u32：已经是非负的小数
    }

    fn binary(self: *Sel, id: ir.Id, x: ir.Binary, span: Span) !void {
        if (x.checked) return self.checked_arith(id, x);
        if (self.is_wide(id)) return self.binary_wide(id, x, span);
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
                if (!self.div_by_const(x, k)) { // 除以常量的乘魔数（商进 x11）
                    self.a.cbz(.x, .x10, self.panic_label("division by zero", span));
                    if (k.signed) self.a.sdiv(.x, .x11, .x9, .x10) else self.a.udiv(.x, .x11, .x9, .x10);
                }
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
                    if (!self.a.and_imm(.x, .x10, .x10, (k.bits - 1) as u64)) self.a.mov_imm(.x, .x10, 0); // 1 位的：按 1 取模就是 0（掩码 0 不是逻辑立即数）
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

    // #checked_add / sub / mul（结果 ?T 成对：装得下是 some(结果)，溢出是 null、载荷清零；同 x64）。64 位的按标志 / 高半，窄的按扩回来还是不是它
    fn checked_arith(self: *Sel, id: ir.Id, x: ir.Binary) !void {
        const pk = self.pair_of(id) ?? return self.no("a64: checked builtin of a 128-bit integer");
        if (pk.fa != null) return self.no("a64: checked builtin of a float");
        const k = pk.a;
        self.get(.x9, x.lhs);
        self.get(.x10, x.rhs);
        switch (x.op) {
            .add, .sub => {
                const sub = x.op == .sub;
                if (k.bits == 64) {
                    if (sub) self.a.subs_rr(.x, .x9, .x9, .x10) else self.a.adds_rr(.x, .x9, .x9, .x10);
                    const ok: Cond = if (k.signed) .vc else if (sub) .hs else .lo;
                    self.a.cset(.x, .x11, ok);
                } else {
                    if (sub) self.a.sub_rr(.x, .x9, .x9, .x10) else self.a.add_rr(.x, .x9, .x9, .x10);
                    self.fits_flag(.x11, .x9, k);
                }
            },
            .mul => {
                if (k.bits > 32) { // 积可能超过 64 位：高半得是低半扩出来的
                    self.a.mul(.x, .x12, .x9, .x10);
                    if (k.signed) {
                        self.a.smulh(.x13, .x9, .x10);
                        self.a.shift_ri(.x, .asr, .x14, .x12, 63);
                        self.a.cmp_rr(.x, .x13, .x14);
                    } else {
                        self.a.umulh(.x13, .x9, .x10);
                        self.a.cmp_rr(.x, .x13, .zr);
                    }
                    self.a.cset(.x, .x11, .eq);
                    self.a.mov_rr(.x, .x9, .x12);
                    if (k.bits < 64) {
                        self.fits_flag(.x15, .x9, k);
                        self.a.and_rr(.x, .x11, .x11, .x15);
                    }
                } else {
                    self.a.mul(.x, .x9, .x9, .x10);
                    self.fits_flag(.x11, .x9, k);
                }
            },
            else => return self.no(fmt.alloc_print(self.arena.allocator(), $"a64: checked {x.name()}")),
        }
        self.canon(.x9, k);
        self.a.cmp_rr(.x, .x11, .zr);
        self.a.csel(.x, .x9, .x9, .zr, .ne); // 溢出时载荷清零
        self.put_cell(id, 0, .x9);
        self.put_cell(id, 1, .x11);
    }

    // 原子操作（armv8.0，没有 LSE）：读 ldar、写 stlr（顺序一致）；读改写、cmpxchg 是 ldaxr / stlxr 的循环（独占写没成就重来）；
    // 栅栏 dmb ish、自旋提示 yield。各种内存序都按最强的给（同 x64 的 lock 前缀）。只认 1、2、4、8 字节对齐的整数
    fn atomic(self: *Sel, id: ir.Id, x: ir.Atomic) !void {
        switch (x.op) {
            .fence => {
                self.a.dmb_ish();
                return;
            },
            .spin_hint => {
                self.a.yield();
                return;
            },
            else => {},
        }
        const t = self.f.values.items[x.args[0]].ty.data.pointer.elem;
        const size = self.size_of(t);
        if (size != 1 and size != 2 and size != 4 and size != 8) return self.no("a64: atomic size");
        if (types.type_align(self.env.layout, t) < size) return self.no("a64: under-aligned atomic");
        const k = switch ((try self.kind_of(t)) ?? return self.no("a64: atomic of void")) {
            .int => |k| k,
            else => return self.no("a64: atomic of a non-integer"),
        };
        const sz: u32 = #ctz(size) as u32;
        self.get(.x10, x.args[0]);
        switch (x.op) {
            .load => {
                self.a.ldar(sz, .x9, .x10);
                self.canon(.x9, k);
                self.put(id, .x9);
            },
            .store => {
                self.get(.x9, x.args[1]);
                self.a.stlr(sz, .x9, .x10);
            },
            .rmw => |r| {
                if (t.data == .bool_ and r.op == .nand) return self.no("a64: atomic nand of a bool");
                self.get(.x11, x.args[1]);
                const again = self.a.label();
                self.a.bind(again);
                self.a.ldaxr(sz, .x9, .x10);
                self.canon(.x9, k); // 旧值（结果）
                switch (r.op) {
                    .xchg => self.a.mov_rr(.x, .x12, .x11),
                    .add => self.a.add_rr(.x, .x12, .x9, .x11),
                    .sub => self.a.sub_rr(.x, .x12, .x9, .x11),
                    .and_ => self.a.and_rr(.x, .x12, .x9, .x11),
                    .or_ => self.a.orr_rr(.x, .x12, .x9, .x11),
                    .xor => self.a.eor_rr(.x, .x12, .x9, .x11),
                    .nand => {
                        self.a.and_rr(.x, .x12, .x9, .x11);
                        self.a.mvn(.x, .x12, .x12);
                    },
                    .min, .max => { // 两个都按自己的符号扩到 64 位，按 64 位比
                        self.a.cmp_rr(.x, .x11, .x9);
                        const take: Cond = if (r.op == .min) (if (k.signed) .lt else .lo) else (if (k.signed) .gt else .hi);
                        self.a.csel(.x, .x12, .x11, .x9, take);
                    },
                }
                self.a.stlxr(sz, .x13, .x12, .x10);
                self.a.cbnz(.w, .x13, again);
                self.put(id, .x9);
            },
            .cmpxchg => { // 结果是可选值：失败时是内存里的旧值，成功时是空
                self.get(.x11, x.args[1]);
                self.get(.x12, x.args[2]);
                const again = self.a.label();
                const fail = self.a.label();
                const done = self.a.label();
                self.a.bind(again);
                self.a.ldaxr(sz, .x9, .x10);
                self.canon(.x9, k);
                self.a.cmp_rr(.x, .x9, .x11);
                self.a.b_cond(.ne, fail);
                self.a.stlxr(sz, .x13, .x12, .x10);
                self.a.cbnz(.w, .x13, again);
                self.a.mov_imm(.x, .x14, 0); // 成了：没有旧值
                self.a.b(done);
                self.a.bind(fail);
                self.a.clrex();
                self.a.mov_imm(.x, .x14, 1);
                self.a.bind(done);
                switch (self.kinds[id] ?? return self.no("a64: cmpxchg result")) {
                    .int => { // ?*T：成了是空指针
                        self.a.cmp_rr(.x, .x14, .zr);
                        self.a.csel(.x, .x9, .x9, .zr, .ne);
                        self.put(id, .x9);
                    },
                    .pair => {
                        self.put_cell(id, 0, .x9);
                        self.put_cell(id, 1, .x14);
                    },
                    else => return self.no("a64: cmpxchg result"),
                }
            },
            .fence, .spin_hint => unreachable,
        }
    }

    // flag = r 按 k 扩回来还是不是它（装得下 k 就是 1）
    fn fits_flag(self: *Sel, flag: Reg, r: Reg, k: Int) void {
        self.a.mov_rr(.x, .x16, r);
        self.canon(.x16, k);
        self.a.cmp_rr(.x, .x16, r);
        self.a.cset(.x, flag, .eq);
    }

    fn unary(self: *Sel, id: ir.Id, x: ir.Unary, span: Span) !void {
        if (self.is_wide(id)) return self.unary_wide(id, x, span);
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
    // res：结果的值（块结尾的 call_exit 没有）
    fn call(self: *Sel, res: ?ir.Id, c: ir.Call) !void {
        if (c.variadic) { // 变参：Linux 的 AAPCS64 里多给的和具名的排法一样（检查时按 C 的默认提升做好了）；Darwin 的多给的全上栈，还没做
            if (self.env.cconv.platform.os != .linux) return self.no("a64: variadic call");
            for arg in c.args { if (self.is_agg(arg)) return self.no("a64: aggregate passed to a variadic C function"); }
            if (res) |r| if (self.is_agg(r)) return self.no("a64: variadic C function returning an aggregate");
        }
        const sig = c.sig.data.function;
        _ = try self.kind_of(sig.ret);
        if (self.by_c_plan(res, c)) return self.c_call(res, c);
        var spots = Spots{};
        switch (c.target) { // 接口的方法：上下文是第一个参数；Fn：环境是第一个参数
            .method => |m| {
                self.get_cell(.x0, m.receiver, 0);
                spots.ni = 1;
            },
            .closure => |cb| {
                self.get_cell(.x0, cb, 1);
                spots.ni = 1;
            },
            else => {},
        }
        for arg in c.args {
            const k = self.kinds[arg] ?? return self.no("a64: argument without a value");
            const at = spots.of(k);
            switch (k) {
                .agg => { // 传值的地址（调用方的一份：被调的只读）
                    const r = spot_reg(at.a);
                    self.addr_into(r, .sp, self.cells[arg] as i64);
                    self.outgoing(at.a, r);
                },
                .float => |f| {
                    const v = spot_vreg(at.a);
                    self.fget(v, arg);
                    self.outgoing_f(at.a, f, v);
                },
                .int => {
                    const r = spot_reg(at.a);
                    self.get(r, arg);
                    self.outgoing(at.a, r);
                },
                .wide, .pair => {
                    const fa = if (k == .pair) k.pair.fa else null;
                    if (fa) |f| {
                        const v = spot_vreg(at.a);
                        if (!self.a.fload(f, v, .sp, self.cells[arg] as i64)) unreachable;
                        self.outgoing_f(at.a, f, v);
                    } else {
                        const r = spot_reg(at.a);
                        self.get_cell(r, arg, 0);
                        self.outgoing(at.a, r);
                    }
                    const r = spot_reg(at.b);
                    self.get_cell(r, arg, 1);
                    self.outgoing(at.b, r);
                },
            }
        }
        const id = res ?? return self.call_target(c.target);
        if (self.kinds[id]) |k| if (k == .agg) self.addr_into(.x8, .sp, self.cells[id] as i64); // 返回聚合：结果直接写进自己的槽
        self.call_target(c.target);
        if (self.kinds[id]) |k| switch (k) {
            .agg => {},
            .wide => self.put2(id, .x0, .x1),
            .int => |ik| {
                self.canon(.x0, ik); // C 的约定只保证低位：按自己的样子扩展
                self.put(id, .x0);
            },
            .float => self.fput(id, .v0),
            .pair => |pk| self.receive_pair(id, pk, .x0, .x1),
        };
    }

    // ------------------------------------------------------------ 块的结尾

    // 栈上传的参数：调用时的 sp 起（帧的最底下，outgoing_size 留的）；进来的在 x29 + 16 起（存过的 x29、x30 上面）
    fn outgoing(self: *Sel, at: Spot, r: Reg) void {
        if (at == .stack) if (!self.a.store(.x, r, .sp, at.stack as i64)) unreachable;
    }

    fn outgoing_f(self: *Sel, at: Spot, f: Fp, v: Vreg) void {
        if (at == .stack) if (!self.a.fstore(f, v, .sp, at.stack as i64)) unreachable;
    }

    fn incoming(self: *Sel, at: Spot) Reg {
        switch (at) {
            .x => |n| return arg_regs[n],
            .stack => |off| {
                if (!self.a.load(.x, .x9, .x29, 16 + (off as i64))) unreachable;
                return .x9;
            },
            .v => unreachable,
        }
    }

    fn incoming_f(self: *Sel, at: Spot, f: Fp) Vreg {
        switch (at) {
            .v => |n| return farg_regs[n],
            .stack => |off| {
                if (!self.a.fload(f, .v16, .x29, 16 + (off as i64))) unreachable;
                return .v16;
            },
            .x => unreachable,
        }
    }

    // 函数里的调用在栈上传的参数最多占多少（16 对齐）：帧的最底下留这么多
    fn outgoing_size(self: *Sel) u32 {
        var most: u32 = 0;
        for v in self.f.values.items {
            if (v.op == .call) most = #max(most, self.stack_args(v.op.call));
        }
        for b in self.f.blocks.items {
            if (b.end == .call_exit) most = #max(most, self.stack_args(b.end.call_exit));
        }
        return (most + 15) & ~(15 as u32);
    }

    fn stack_args(self: *Sel, c: ir.Call) u32 {
        var spots = Spots{};
        if (c.target == .method or c.target == .closure) spots.ni = 1;
        for arg in c.args { _ = spots.of(self.kinds[arg] ?? continue); }
        return spots.nsaa;
    }

    // 边：实参放进目标块的参数（先都读出来再写：参数之间可能互相是实参），跳过去
    fn edge_cells(self: *Sel, e: ir.Edge) u32 {
        var n: u32 = 0;
        for p in self.f.blocks.items[e.target].params.items {
            if (self.kinds[p]) |k| n += cells_of(k);
        }
        return n;
    }

    fn edge(self: *Sel, e: ir.Edge) !void {
        const params = self.f.blocks.items[e.target].params.items;
        const temps = edge_temps;
        if (self.edge_cells(e) > temps.len) { // 格数多（聚合）：先都拷进暂存，再拷进参数（参数之间可能互相是实参）
            var at = self.scratch;
            for arg, i in e.args, [0..) {
                const k = self.kinds[params[i]] ?? continue;
                if (self.kinds[arg] == null) return self.no("a64: block argument without a value");
                for c in [0..cells_of(k)) {
                    self.get_cell(.x9, arg, c as u32);
                    if (!self.a.store(.x, .x9, .sp, at as i64)) unreachable;
                    at += 8;
                }
            }
            at = self.scratch;
            for p in params {
                const k = self.kinds[p] ?? continue;
                for c in [0..cells_of(k)) {
                    if (!self.a.load(.x, .x9, .sp, at as i64)) unreachable;
                    self.put_cell(p, c as u32, .x9);
                    at += 8;
                }
            }
            self.a.b(self.blocks[e.target]);
            return;
        }
        var n: usize = 0;
        for arg, i in e.args, [0..) {
            const k = self.kinds[params[i]] ?? continue; // 没有值的参数（void）不搬
            if (self.kinds[arg] == null) return self.no(fmt.alloc_print(self.arena.allocator(), $"a64: block argument {#tag_name(self.f.values.items[arg].op)} without a value"));
            for c in [0..cells_of(k)) {
                if (n == temps.len) return self.no("a64: more than 9 cells of block arguments");
                self.get_cell(temps[n], arg, c as u32);
                n += 1;
            }
        }
        n = 0;
        for p in params {
            const k = self.kinds[p] ?? continue;
            for c in [0..cells_of(k)) {
                self.put_cell(p, c as u32, temps[n]);
                n += 1;
            }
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
                if (self.kinds[v] != null and self.kinds[v].! == .agg) {
                    if (!self.a.load(.x, .x10, .sp, self.ret_ptr.! as i64)) unreachable;
                    self.copy_mem(.x10, 0, .sp, self.cells[v] as i64, self.kinds[v].!.agg.size);
                    self.a.b(self.exit);
                    return;
                }
                if (self.is_wide(v)) {
                    self.get_cell(.x0, v, 0);
                    self.get_cell(.x1, v, 1);
                    self.a.b(self.exit);
                    return;
                }
                if (self.pair_of(v)) |pk| {
                    if (pk.fa) |f| {
                        if (!self.a.fload(f, .v0, .sp, self.cells[v] as i64)) unreachable;
                        self.get_cell(.x0, v, 1);
                    } else {
                        self.get_cell(.x0, v, 0);
                        self.get_cell(.x1, v, 1);
                    }
                } else if (self.float_of(v) != null) self.fget(.v0, v) else self.get(.x0, v);
                self.a.b(self.exit);
            },
            .ret_void => self.a.b(self.exit),
            .unreachable_, .trap => self.a.brk(1),
            .call_exit => |c| { // 调不返回的函数（exit 这些）
                try self.call(null, c);
                self.a.brk(1);
            },
            .panic, .panic_error => |msg| { // #panic(消息) / 没接住的错误：bs_panic_bytes / bs_panic_unwrap(指针, 长度, 文件, 行)（同 x64）
                const w = self.env.where (self.env.ctx, span);
                const m = self.env.module;
                self.get_cell(.x0, msg, 0);
                self.get_cell(.x1, msg, 1);
                self.a.address_of(.x2, m.string(w.file), 0);
                self.a.mov_imm(.x, .x3, w.line);
                self.a.bl_symbol(m.symbol(if (t == .panic_error) "bs_panic_unwrap" else "bs_panic_bytes"));
                self.a.brk(1);
            },
            .missing_case => { // switch 拿到不认识的值（同 bir.missing_case）
                if (self.env.checks) self.a.b(self.panic_label("switch got a value it doesn't handle (an enum or union holding a value that isn't one of its members)", span)) else self.a.brk(1);
            },
            else => {
                return self.no(fmt.alloc_print(self.arena.allocator(), $"a64: block end {#tag_name(t)}"));
            },
        }
    }
};

// 数组、向量的元素和个数（同 x64）
const Elems = struct { elem: *Type, len: u64 };

fn elems_of(t: *Type) ?Elems {
    return switch (t.data) {
        .array => |x| .{ .elem = x.elem, .len = x.len },
        .vector => |x| .{ .elem = x.elem, .len = x.len },
        else => null,
    };
}

// 可选值、错误联合的载荷类型
fn payload_of(t: *Type) *Type {
    return switch (t.data) {
        .optional => |e| e,
        .error_union => |u| u.payload,
        else => unreachable,
    };
}

// 内存里就是两个 8 字节的（切片、接口、闭包）：成对的值原样读写
fn two_words(t: *Type) bool {
    return t.data == .slice or t.data == .interface_ or t.data == .closure;
}

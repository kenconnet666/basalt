// BIR → x86-64 的机器码（toolchain.md 第 3 节的 ⑤）。先求对：每个 BIR 值一个栈槽——标量 8 字节、成对的（切片、标量的可选值和
// 错误联合、接口、Fn）两个 8 字节的格，格里是按类型的符号零扩展 / 符号扩展到 64 位的值；局部变量的存储（BIR 的 slot）按类型的布局另占一块。
// 一条指令把操作数搬进 rax、rcx、rdx 这几个调用方保存的寄存器算完再写回槽。整数运算都按 64 位做，窄的再看装不装得下
// （debug 档的检查，消息和运行时的调用同 llvm/ops.bsl：溢出、除以零、移位量调 bs_panic，下标、切片调 bs_panic_index / bs_panic_slice）。
// 帧：push rbp；mov rbp, rsp；sub rsp, N。槽在 rbp 下面，出参区在栈底（Windows 另有 32 字节的影子区）；panic 的那几段放在函数末尾、
// 尾声之前（展开信息只要描述一种帧，object.bsl）。调用约定照 emit.lower_fn：标量一个参数、成对的两个、返回的成对的在 rax、rdx。
// 收不了的（还没做的类型、运算）返回 error.unsupported，原因写进 why：这个函数照旧走 LLVM（emit.define_x64）。
import std.core.mem;
import std.core.fmt;
import std.core.collections.{ArenaList, ArenaMap, RawList};
import basalt.bir.ir;
import basalt.front.hir;
import basalt.front.types;
import basalt.front.types.{Type};
import basalt.front.checker.{Span};
import basalt.platform.target as platform;
import basalt.abi.cconv;
import .encode.{Asm, Reg, Xmm, Mem, Cond, Width, Label};
import .object.{Module, Prologue, Line, Var};

// 外面给的：目标文件、符号名、源码位置（panic 的消息带文件和行）、错误编号、类型的布局
pub const Env = struct {
    module: *Module,
    windows: bool,
    checks: bool,
    debug: bool, // 出变量的调试信息
    layout: *const platform.Layout,
    ctx: *anyopaque,
    callee_name: *fn (*anyopaque, *hir.Function) []const u8, // 调这个函数用的符号名（export 的体是 名字.impl）
    global_name: *fn (*anyopaque, *hir.Global) []const u8, // 全局变量的符号名（LLVM 那边按它定义）
    error_code: *fn (*anyopaque, []const u8) u16,
    const_array: *fn (*anyopaque, *hir.Expr) []const u8, // 编译期算好的常量数组（BIR 的 static_slice）：LLVM 那边建好，给它的符号名
    fn_pointer: *fn (*anyopaque, *hir.Function, *Type) []const u8,
    iface_table: *fn (*anyopaque, []const u8, []const ?*hir.Function) []const u8, // 接口的函数表（LLVM 那边建，同 ops.iface_value）
    error_table: *fn (*anyopaque) []const u8, // 错误名的表（{ 指针, 长度 }，按错误编号，同 emit.error_slices） // 函数当 *fn 的值：按 C 的约定的入口（两边传法不一样时是 LLVM 那边的转接函数，同 LLVM 那边的 cabi.c_fn_ptr）
    where: *fn (*anyopaque, Span) Where,
    error_names: *fn (*anyopaque) []const []const u8, // 按编号的错误名（调试信息里错误集的枚举）
    cconv: cconv.Cx, // C 的调用约定的分类（abi/cconv.bsl，不碰 LLVM）：照它放寄存器、栈
    error_cstrings: *fn (*anyopaque) []const u8, // 按编号的错误名（C 字符串）的表的符号名（#expect 比错误时打名字）
};

pub const Where = struct { file: []const u8, line: u32 };

// 值在槽里的样子
const Kind = union(enum) {
    none, // void、noreturn、没有值的指令：没有槽
    int: Int, // 整数、枚举、bool（1 位无符号）、指针（64 位无符号）、错误编号（u16）
    pair: Pair, // 两个格（emit.cat 的 pair）
    frame: Frame, // 局部变量的存储（BIR 的 slot）：值是它的地址
    float: Fl, // f32 / f64：槽里是位模式（f32 在低 32 位，高的不管）；算的时候经 xmm0、xmm1
    agg: Frame, // 聚合的值（结构体、数组、载荷是聚合的可选值和错误联合）：值本身占一块存储，按字节拷（同 emit.cat 的 aggregate）
};

const Int = struct { bits: u32, signed: bool };
// 两个格各自在内存里的类型（读写内存时按它们的布局）；fa：第一个格是浮点（?f64、!f32 的载荷，格里是位模式；double 与否），按约定进出 xmm
const Pair = struct { a: Int, b: Int, a_ty: *Type, b_ty: *Type, fa: ?bool = null };
const Frame = struct { size: u32, alignment: u32 };
const Fl = struct { double: bool };

const ptr_int = Int{ .bits = 64, .signed = false };
const BitStep = struct { shift: u8, mask: u64 }; // #bit_reverse 的一步：按 mask 交换相距 shift 位的两组位
const Huge = struct { bits: u32, signed: bool, limbs: u32 }; // 比 128 位宽的整数：64 位一段，limbs 段
const WideArg = union(enum) { addr: ir.Id, amount }; // bs_wide_* 的第三个参数：另一个数的地址，或者移位量（在 rax 里）

// 调试器里看得到的变量（编译器造的、叫 _ 的不算）
fn visible(l: *hir.Local) bool {
    return !l.hidden and l.name.len != 0 and l.name != "_";
}
const sysv_args = [_]Reg{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };
const win_args = [_]Reg{ .rcx, .rdx, .r8, .r9 };

pub fn function(arena: *mem.Arena, env: Env, f: *const ir.Function, src: *hir.Function, order: []const ir.Id, name: []const u8, global: bool, why: *[]const u8) !void {
    var s = Sel{ .arena, .env, .f, .src, .a = Asm.init(arena), .why, .rows = arena.list(Line), .homes = arena.map(*hir.Local, i32), .vars = arena.list(Var), .var_locals = arena.list(?*hir.Local) };
    try s.run(src, order);
    const decl = env.where (env.ctx, .{ .unit = src.unit, .begin = src.decl.name_span.begin, .end = src.decl.name_span.end });
    env.module.add(name, global, &s.a, s.prologue, s.epilogue, .{ .file = decl.file, .line = decl.line, .rows = s.rows.items(), .vars = s.vars.items(), .body = s.body, .ret = s.ret_type, .params = s.param_types });
}

const Panic = struct { label: Label, kind: PanicKind, msg: []const u8 = "", span: Span };
// bs_panic；bs_panic_index(i, len)、bs_panic_slice(lo, hi, len)、bs_panic_same_len(a, b)：参数先放好在 r10、r11、rax
const PanicKind = enum { plain, index, slice, same_len };

const Sel = struct {
    arena: *mem.Arena,
    env: Env,
    f: *const ir.Function,
    src: *hir.Function,
    a: Asm,
    why: *[]const u8,
    slots: []i32 = &.{}, // 值的槽（相对 rbp；0 是没有）；frame 的是存储的起点
    kinds: []Kind = &.{},
    blocks: []Label = &.{},
    panics: ArenaList(Panic) = undefined,
    frame: u32 = 0,
    outgoing: u32 = 0,
    temp: i32 = 0, // 块参数平行复制的临时区的起点（相对 rbp）
    copies: i32 = 0, // 调用时聚合实参的副本区
    sret_slot: i32 = 0, // 返回聚合时调用方给的地址存在这
    prologue: Prologue = undefined,
    epilogue: u32 = 0,
    exit: Label = 0,
    rows: ArenaList(Line), // 行号：哪段机器码是源码的哪一行（调试信息、栈回溯的符号化）
    term_span: Span = .{}, // 当前块的结尾在源码里的位置（missing_case 的 panic）
    // 调试信息：没有存储的变量（绑定的、形参）各有一个固定的家，每次绑定时值也存一份过去（同 LLVM 那边 debug 档的做法），调试器在这里看
    homes: ArenaMap(*hir.Local, i32),
    body: u32 = 0, // 函数体（第一个块）的开头
    val_end: []u32 = &.{}, // 每个值的机器码在哪结束（变量从哪开始有值、作用域到哪）
    block_end: []u32 = &.{},
    var_locals: ArenaList(?*hir.Local) = undefined, // 和 vars 一一对应：局部变量（形参、抓到的是 null，整个函数里都在）
    // 最后一次存进槽：存完的位置、用的寄存器、槽（相对 rbp）——紧接着读同一格时直接用寄存器
    held_pos: u32 = 0xffffffff,
    held_reg: Reg = .rax,
    held_disp: i32 = 0,
    ret_type: ?u32 = null, // 签名（调试信息的类型表的下标）
    param_types: []const u32 = &.{},
    vars: ArenaList(Var),
    last_line: u32 = 0,
    last_file: []const u8 = "",

    // 从这里起的机器码是 span 那一行的（和上一行一样就不记）
    fn mark(self: *Sel, span: Span) void {
        if (span.begin == 0 and span.end == 0) return;
        const w = self.env.where (self.env.ctx, span);
        if (w.line == 0 or (w.line == self.last_line and w.file == self.last_file)) return;
        self.last_line = w.line;
        self.last_file = w.file;
        self.rows.push(.{ .offset = self.a.pos(), .file = w.file, .line = w.line });
    }

    fn no(self: *Sel, what: []const u8) anyerror {
        self.why.* = what;
        return error.unsupported;
    }

    fn no_op(self: *Sel, op: []const u8) anyerror {
        self.why.* = fmt.alloc_print(self.arena.allocator(), $"op {op}");
        return error.unsupported;
    }

    fn size_of(self: *Sel, t: *Type) u32 {
        return types.type_size(self.env.layout, t) as u32;
    }

    fn align_of(self: *Sel, t: *Type) u32 {
        return types.type_align(self.env.layout, t) as u32;
    }

    fn int_kind(self: *Sel, t: *Type) !Int {
        switch (t.data) {
            .bool_ => return .{ .bits = 1, .signed = false },
            .pointer => return ptr_int,
            .error_set => return .{ .bits = 16, .signed = false },
            .int, .enum_ => {
                const info = types.int_repr(t).!.data.int;
                if (info.bits > 64) return self.no(fmt.alloc_print(self.arena.allocator(), $"integer of {info.bits} bits"));
                return .{ .bits = info.bits, .signed = info.is_signed };
            },
            .optional => |e| {
                if (e.data == .pointer) return ptr_int;
                return self.no("optional as an integer");
            },
            .error_union => |u| {
                if (u.payload.data == .void_) return .{ .bits = 16, .signed = false };
                return self.no("error union as an integer");
            },
            .struct_ => |s| {
                const bt = s.backing ?? return self.no("struct");
                return self.int_kind(bt);
            },
            else => return self.no(fmt.alloc_print(self.arena.allocator(), $"type {#tag_name(t.data)}")),
        }
    }

    fn kind_of(self: *Sel, t: *Type) !Kind {
        switch (t.data) {
            .void_, .noreturn => return .none,
            .slice => return .{ .pair = .{ .a = ptr_int, .b = ptr_int, .a_ty = t, .b_ty = t } },
            .interface_, .closure => return .{ .pair = .{ .a = ptr_int, .b = ptr_int, .a_ty = t, .b_ty = t } },
            .optional => |e| {
                if (e.data == .pointer) return .{ .int = ptr_int };
                if (self.int_kind(e)) |k| return .{ .pair = .{ .a = k, .b = .{ .bits = 1, .signed = false }, .a_ty = e, .b_ty = t } } else |_| {}
                // 载荷收得了才行；载荷是浮点、128 位整数的在 emit.cat 里是成对的（{ 载荷, i1 }，按寄存器传、返回），不是聚合
                switch (try self.kind_of(e)) {
                    .float => |fl| return .{ .pair = .{ .a = .{ .bits = 64, .signed = false }, .b = .{ .bits = 1, .signed = false }, .a_ty = e, .b_ty = t, .fa = fl.double } },
                    .pair => if (types.int_repr(e) != null) return self.agg_kind(t), // ?u128：按聚合（同 emit.abi_cat）
                    else => {},
                }
                return self.agg_kind(t);
            },
            .error_union => |u| {
                if (u.payload.data == .void_) return .{ .int = .{ .bits = 16, .signed = false } };
                if (self.int_kind(u.payload)) |k| return .{ .pair = .{ .a = k, .b = .{ .bits = 16, .signed = false }, .a_ty = u.payload, .b_ty = t } } else |_| {}
                switch (try self.kind_of(u.payload)) {
                    .float => |fl| return .{ .pair = .{ .a = .{ .bits = 64, .signed = false }, .b = .{ .bits = 16, .signed = false }, .a_ty = u.payload, .b_ty = t, .fa = fl.double } },
                    .pair => if (types.int_repr(u.payload) != null) return self.agg_kind(t),
                    else => {},
                }
                return self.agg_kind(t);
            },
            .float => |fk| {
                if (fk == .f32) return .{ .float = .{ .double = false } };
                if (fk == .f64) return .{ .float = .{ .double = true } };
                return self.no("float kind");
            },
            .int, .enum_ => {
                const info = types.int_repr(t).!.data.int;
                if (self.huge_of(t) != null) return self.agg_kind(t); // 值在一块存储里（见 huge_of）
                if (info.bits == 128) return .{ .pair = .{ .a = .{ .bits = 64, .signed = false }, .b = .{ .bits = 64, .signed = info.is_signed }, .a_ty = t, .b_ty = t } };
                return .{ .int = try self.int_kind(t) };
            },
            .struct_ => |st| {
                if (st.backing != null) return .{ .int = try self.int_kind(t) };
                return self.agg_kind(t);
            },
            .array => return self.agg_kind(t),
            .union_ => |u| {
                if (u.tag == null) return self.no("untagged union");
                return self.agg_kind(t);
            },
            else => return .{ .int = try self.int_kind(t) },
        }
    }

    fn agg_kind(self: *Sel, t: *Type) !Kind {
        const alignment = #max(self.align_of(t), 1);
        if (alignment > 16) return self.no("over-aligned aggregate");
        return .{ .agg = .{ .size = self.size_of(t), .alignment } };
    }

    // 块参数、实参的拷贝占多少字节（8 对齐）
    fn bytes(k: Kind) u32 {
        return switch (k) {
            .int, .float => 8,
            .pair => 16,
            .agg => |g| mem.align_forward(g.size, 8) as u32,
            else => 0,
        };
    }

    fn cells(k: Kind) u32 {
        return switch (k) {
            .int, .float => 1,
            .pair => 2,
            else => 0,
        };
    }

    fn run(self: *Sel, src: *hir.Function, order: []const ir.Id) !void {
        const al = self.arena.allocator();
        const f = self.f;
        if (src.naked or src.is_extern) return self.no("naked / extern");
        const n = f.values.items.len;
        self.slots = mem.alloc(al, i32, n);
        self.kinds = mem.alloc(al, Kind, n);
        self.panics = self.arena.list(Panic);
        // 栈槽：在定义它的块里用完的值（多数临时值）按块共用一块区域（块之间互不重叠地复用）；块参数、局部变量的存储、
        // 在别的块里用到的、做地址基址的（有指针指着它的存储）各占专用的。每个值都占专用的槽时，大函数的帧太大（协程的栈不够）
        const dedicated = self.dedicated_values();
        for i in [0..n) {
            self.slots[i] = 0;
            self.kinds[i] = .none;
        }
        var top: u32 = 0;
        for i in [0..n) {
            if (!dedicated[i]) continue;
            top = try self.place_value(i, &f.values.items[i], top);
        }
        const shared = top;
        var most_local: u32 = 0;
        for b in f.blocks.items {
            var local = shared;
            for id in b.body.items {
                if (dedicated[id]) continue;
                local = try self.place_value(id, &f.values.items[id], local);
            }
            most_local = #max(most_local, local);
        }
        top = #max(top, most_local);
        if (self.env.debug) {
            top = self.place_homes(src, top);
            self.signature(src);
        }
        // 块参数平行复制的临时区、调用时聚合实参的副本（basalt 的参数是 noalias 的：各传一份副本，同 bir.native_call）
        var most: u32 = 0;
        for b, bi in f.blocks.items, [0..) {
            var c: u32 = 0;
            for p in b.params.items { c += if (bi == 0 and self.kinds[p] == .agg) 8 else bytes(self.kinds[p]); } // 第一个块：序言里放聚合参数的地址
            if (bi == 0) {
                var d: u32 = 0;
                for p in b.params.items { d += bytes(self.kinds[p]); }
                c = #max(c, d);
            }
            most = #max(most, c);
        }
        var copies: u32 = 0;
        for v in f.values.items {
            if (v.op != .call) continue;
            if (c_target(v.op.call)) {
                copies = #max(copies, self.c_needs(v.op.call).scratch);
                continue;
            }
            var c: u32 = 0;
            for arg in v.op.call.args {
                if (self.kinds[arg] == .agg) c += bytes(self.kinds[arg]);
            }
            copies = #max(copies, c);
        }
        for b in f.blocks.items {
            if (b.end != .call_exit) continue;
            var c: u32 = 0;
            for arg in b.end.call_exit.args {
                if (self.kinds[arg] == .agg) c += bytes(self.kinds[arg]);
            }
            copies = #max(copies, c);
        }
        top = mem.align_forward(top + copies, 16) as u32;
        self.copies = -(top as i32);
        top = mem.align_forward(top + 8, 8) as u32;
        self.sret_slot = -(top as i32); // 返回聚合时调用方给的地址
        top += most;
        top = mem.align_forward(top, 8) as u32;
        self.temp = -(top as i32);
        self.frame = top;
        const shadow: u32 = if (self.env.windows) 32 else 0;
        var outgoing: u32 = if (self.env.windows) 48 else 0; // Windows：bs_panic_slice 的第 5 个参数在影子区后面
        for v in f.values.items {
            if (v.op == .call) outgoing = #max(outgoing, shadow + self.call_stack(v.op.call));
            if (v.op == .assertion) outgoing = #max(outgoing, shadow + 48); // bs_expect_str 有 10 个参数
        }
        for b in f.blocks.items {
            if (b.end == .call_exit) outgoing = #max(outgoing, shadow + self.call_stack(b.end.call_exit));
        }
        self.outgoing = outgoing;
        const stack = mem.align_forward(self.frame + self.outgoing, 16) as u32;
        // 序言
        self.a.push(.rbp);
        const push_end = self.a.pos() as u8;
        self.a.mov_rr(.q, .rbp, .rsp);
        const frame_end = self.a.pos() as u8;
        if (self.env.windows and stack >= 4096) self.probe_stack(stack);
        if (stack != 0) self.a.alu_ri(.sub, .q, .rsp, stack as i32);
        self.prologue = .{ .push_end, .frame_end, .alloc_end = self.a.pos() as u8, .stack };
        // 参数：从约定的寄存器 / 栈拿进第一个块的参数槽（窄的规整一下：LLVM 不保证高位）
        const entry = &f.blocks.items[0];
        if (entry.params.items.len != src.params.len) return self.no("parameter count");
        var arg = ArgCursor{ .windows = self.env.windows };
        var agg_params: u32 = 0;
        const ret_ty = src.ty.!.data.function.ret;
        if (ret_ty.data != .void_ and ret_ty.data != .noreturn and (try self.kind_of(ret_ty)) == .agg) {
            self.receive_raw(&arg, .rax); // sret：第一个参数是放结果的地址
            self.a.store(.q, Mem.at(.rbp, self.sret_slot), .rax);
        }
        for id in entry.params.items {
            switch (self.kinds[id]) {
                .none => {},
                .int => |k| self.receive(&arg, id, 0, k),
                .float => self.receive_float(&arg, id),
                .pair => |p| {
                    if (self.wide(id) != null and !arg.two_left()) return self.no("128-bit argument on the stack");
                    if (p.fa != null) self.receive_float(&arg, id) else self.receive(&arg, id, 0, p.a);
                    self.receive(&arg, id, 1, p.b);
                },
                .agg => { // 传的是地址：先存下来，所有参数寄存器都收完再拷（大的调 memcpy，会冲掉还没收的参数寄存器）
                    self.receive_raw(&arg, .rax);
                    self.a.store(.q, Mem.at(.rbp, self.temp + (agg_params * 8) as i32), .rax); // 临时区这时还没用：一个参数一格
                    agg_params += 1;
                },
                .frame => return self.no("aggregate parameter"),
            }
        }
        // 聚合的参数：从存下的地址拷进自己的存储（调用方给的是副本，同 bir.native_call）
        var k: u32 = 0;
        for id in entry.params.items {
            if (self.kinds[id] != .agg) continue;
            self.a.load(.q, .r11, Mem.at(.rbp, self.temp + (k * 8) as i32));
            self.copy_bytes(self.storage(id), Mem.at(.r11, 0), self.kinds[id].agg.size);
            self.canon(id);
            k += 1;
        }
        // 没有存储的形参：值存进它的家
        for p, i in src.params, [0..) {
            if (self.homes.get(p)) |h| try self.store_value(Mem.at(.rbp, h), p.ty, entry.params.items[i]);
        }
        // lambda 抓到的外层变量：它的地址存进它的家（上下文的字段是地址就拿出来，#fn_box 的字段就是值就取字段的地址；同 debug.captured_vars）
        if (self.captured_context(src)) |ct| {
            self.get(.r11, entry.params.items[0]);
            for l, j in src.captured, [0..) {
                const h = self.homes.get(l) ?? continue;
                const off = types.field_offset(self.env.layout, ct.data.struct_, j) as i32;
                if (src.captured_by_value) self.a.lea(.rax, Mem.at(.r11, off)) else self.a.load(.q, .rax, Mem.at(.r11, off));
                self.a.store(.q, Mem.at(.rbp, h), .rax);
            }
        }
        self.blocks = mem.alloc(al, Label, f.blocks.items.len);
        for i in [0..f.blocks.items.len) { self.blocks[i] = self.a.label(); }
        self.exit = self.a.label();
        self.body = self.a.pos();
        self.val_end = mem.alloc(al, u32, f.values.items.len);
        for *e in self.val_end { e.* = 0; }
        self.block_end = mem.alloc(al, u32, f.blocks.items.len);
        for *e in self.block_end { e.* = 0; }
        for bb in order {
            self.a.bind(self.blocks[bb]);
            const b = &f.blocks.items[bb];
            for id in b.body.items {
                self.mark(f.values.items[id].span);
                try self.value(id);
                self.val_end[id] = self.a.pos();
            }
            self.mark(b.span);
            self.term_span = b.span;
            try self.term(b.end);
            self.block_end[bb] = self.a.pos();
        }
        for p in self.panics.items() {
            self.a.bind(p.label);
            self.mark(p.span);
            self.panic_call(p);
        }
        self.a.bind(self.exit);
        self.epilogue = self.a.pos();
        if (self.env.windows) { // Windows 的展开器只认 add rsp, n；pop；ret 这样的尾声（不认 leave；展开信息里没有帧寄存器，见 object.unwind_info）
            if (self.prologue.stack != 0) self.a.alu_ri(.add, .q, .rsp, self.prologue.stack as i32);
            self.a.pop(.rbp);
        } else self.a.code.push(0xC9); // leave
        self.a.ret();
        try self.a.finish();
        if (self.env.debug) self.live_ranges();
    }

    // 调试信息里的变量：有存储的（局部变量的存储、要取地址的形参）就在存储里；别的（绑定的、形参）各分一个家。返回新的 top
    fn place_homes(self: *Sel, src: *hir.Function, top0: u32) u32 {
        var top = top0;
        const f = self.f;
        var stored = self.arena.map(*hir.Local, bool);
        for v, i in f.values.items, [0..) {
            if (v.op != .slot or !visible(v.op.slot.local) or self.kinds[i] != .frame) continue;
            const l = v.op.slot.local;
            stored.put(l, true);
            self.add_var(l, self.slots[i]);
        }
        var want = self.arena.list(*hir.Local);
        for p in src.params {
            if (visible(p) and !stored.contains(p)) want.push(p);
        }
        for v, i in f.values.items, [0..) {
            if (v.op != .bind or !visible(v.op.bind.local)) continue;
            const k = self.kinds[i];
            if (k == .none or k == .frame) continue;
            want.push(v.op.bind.local);
        }
        if (self.captured_context(src)) |ct| {
            for l, j in src.captured, [0..) {
                if (j >= ct.data.struct_.fields.items.len or !visible(l) or self.homes.contains(l)) continue;
                top = mem.align_forward(top + 8, 8) as u32;
                self.homes.put(l, -(top as i32));
                self.add_captured(l, -(top as i32));
            }
        }
        for l in want.items() {
            if (self.homes.contains(l) or stored.contains(l)) continue;
            const size = #max(self.size_of(l.ty), 1);
            const alignment = #max(self.align_of(l.ty), 1);
            if (alignment > 16) continue;
            top = mem.align_forward(top + size, #max(alignment, 8)) as u32;
            self.homes.put(l, -(top as i32));
            self.add_var(l, -(top as i32));
        }
        return top;
    }

    // 函数的签名进调试信息的类型表
    fn signature(self: *Sel, src: *hir.Function) void {
        const tt = self.env.module.debug_types(self.env.layout, self.env.error_names(self.env.ctx));
        const ft = src.ty.!.data.function;
        if (ft.ret.data != .void_ and ft.ret.data != .noreturn) self.ret_type = tt.of(ft.ret);
        var ps = self.arena.list(u32);
        for p in src.params { ps.push(tt.of(p.ty)); }
        self.param_types = ps.items();
    }

    // lambda 的上下文（第一个形参指着的结构体）；不是这样的（查询当值的生成器按值传上下文）不管
    fn captured_context(self: *Sel, src: *hir.Function) ?*Type {
        if (!self.env.debug or src.captured.len == 0 or src.params.len == 0) return null;
        const cp = src.params[0].ty;
        if (cp.data != .pointer or cp.data.pointer.elem.data != .struct_) return null;
        if (self.kinds[self.f.blocks.items[0].params.items[0]] != .int) return null;
        return cp.data.pointer.elem;
    }

    fn add_captured(self: *Sel, l: *hir.Local, offset: i32) void {
        const ti = self.env.module.debug_types(self.env.layout, self.env.error_names(self.env.ctx)).of(l.ty);
        self.vars.push(.{ .name = l.name, .type_index = ti, .offset, .param = false, .deref = true });
        self.var_locals.push(null);
    }

    fn add_var(self: *Sel, l: *hir.Local, offset: i32) void {
        const ti = self.env.module.debug_types(self.env.layout, self.env.error_names(self.env.ctx)).of(l.ty);
        self.vars.push(.{ .name = l.name, .type_index = ti, .offset, .param = l.is_param });
        self.var_locals.push(if (l.is_param) null else l);
    }

    // 局部变量在哪段机器码里看得到（同 LLVM 那边：初始化完才显示、出了它的作用域就没了）：从第一次存进它的家 / 存储以后，
    // 到它所在作用域（含里面的作用域）的最后一段机器码。代码按块的顺序排，作用域的代码大体连着，按最远的算
    fn live_ranges(self: *Sel) void {
        const f = self.f;
        const n_scopes = f.scopes.items.len + 1;
        const scope_end = mem.alloc(self.arena.allocator(), u32, n_scopes);
        for *e in scope_end { e.* = 0; }
        for v, i in f.values.items, [0..) { scope_end[v.scope] = #max(scope_end[v.scope], self.val_end[i]); }
        for b, bb in f.blocks.items, [0..) { scope_end[b.scope] = #max(scope_end[b.scope], self.block_end[bb]); }
        var k = n_scopes - 1;
        while (k > 0) : (k -= 1) {
            const parent = f.scopes.items[k - 1].parent;
            scope_end[parent] = #max(scope_end[parent], scope_end[k]);
        }
        scope_end[0] = self.a.pos();
        // 每个局部变量：最早一次存（绑定、存储的初始化）以后，作用域是那一次的
        var begin = self.arena.map(*hir.Local, u32);
        var scope = self.arena.map(*hir.Local, ir.Id);
        for v, i in f.values.items, [0..) {
            const l = switch (v.op) {
                .bind => |b| b.local,
                .slot => |s| s.local,
                else => continue,
            };
            if (self.val_end[i] == 0) continue; // 没生成（走不到的块）
            if (begin.get(l)) |b| {
                if (b <= self.val_end[i]) continue;
            }
            begin.put(l, self.val_end[i]);
            scope.put(l, v.scope);
        }
        var kept = self.arena.list(Var);
        for v, j in self.vars.items(), [0..) {
            var out = v;
            if (self.var_locals.items()[j]) |l| {
                const b = begin.get(l) ?? continue; // 从来没存过：看不到
                const e = scope_end[scope.get(l).!];
                if (b >= e) continue;
                out.live_begin = b;
                out.live_end = e;
            }
            kept.push(out);
        }
        self.vars = kept;
    }

    // Windows 的栈一次只提交一页（下面是保护页）：帧超过一页时从上往下每页碰一下（同 __chkstk，不动 rsp），再一次减掉。
    // 这时参数还在寄存器里：只用 rax、r10、r11
    fn probe_stack(self: *Sel, stack: u32) void {
        const again = self.a.label();
        self.a.lea(.r11, Mem.at(.rsp, -(stack as i32)));
        self.a.mov_rr(.q, .r10, .rsp);
        self.a.bind(again);
        self.a.alu_ri(.sub, .q, .r10, 4096);
        self.a.load(.q, .rax, Mem.at(.r10, 0));
        self.a.alu_rr(.cmp, .q, .r10, .r11);
        self.a.jcc(.a, again);
    }

    // 给值 i 分槽，从 top 往下长；返回新的 top
    fn place_value(self: *Sel, i: usize, v: *const ir.Value, top0: u32) !u32 {
        var top = top0;
        switch (v.op) {
            .slot => { // 局部变量的存储：按类型的大小、对齐另占一块
                const size = #max(self.size_of(v.ty), 1);
                const alignment = #max(self.align_of(v.ty), 1);
                if (alignment > 16) return self.no("over-aligned local");
                top = mem.align_forward(top + size, alignment) as u32;
                self.kinds[i] = .{ .frame = .{ .size, .alignment } };
                self.slots[i] = -(top as i32);
                return top;
            },
            .store, .count, .same_len, .trace => { // 没有值（#expect 的值是错误编号，照类型分槽）
                self.kinds[i] = .none;
                return top;
            },
            .address => { // 地址：值是指针（BIR 里它的类型是所指的值的类型，同 ir.Address 的说明）
                self.kinds[i] = .{ .int = ptr_int };
                top = mem.align_forward(top + 8, 8) as u32;
                self.slots[i] = -(top as i32);
                return top;
            },
            else => {},
        }
        self.kinds[i] = try self.kind_of(v.ty);
        if (self.kinds[i] == .agg) {
            const g = self.kinds[i].agg;
            top = mem.align_forward(top + #max(g.size, 1), g.alignment) as u32;
            self.slots[i] = -(top as i32);
            return top;
        }
        const c = cells(self.kinds[i]);
        if (c == 0) return top;
        top = mem.align_forward(top + c * 8, 8) as u32;
        self.slots[i] = -(top as i32);
        return top;
    }

    // 哪些值要专用的槽（见 run）
    fn dedicated_values(self: *Sel) []bool {
        const al = self.arena.allocator();
        const f = self.f;
        const n = f.values.items.len;
        const out = mem.alloc(al, bool, n);
        const home = mem.alloc(al, u32, n);
        for i in [0..n) {
            out[i] = true; // 不在任何块里的（不会生成）也当专用的
            home[i] = 0xffffffff;
        }
        for b, bb in f.blocks.items, [0..) {
            for p in b.params.items { home[p] = bb as u32; } // 块参数：前面的块写、这个块读，专用
            for id in b.body.items {
                home[id] = bb as u32;
                out[id] = false;
            }
        }
        var ops: RawList(ir.Id) = .{};
        defer ops.deinit(al);
        for b, bb in f.blocks.items, [0..) {
            for id in b.body.items {
                const v = &f.values.items[id];
                if (v.op == .slot) out[id] = true; // 局部变量的存储：可能有指针指着
                ops.clear();
                ir.operands(v.op, &ops, al);
                for o in ops.items {
                    if (home[o] != bb) out[o] = true;
                }
                if (v.op == .address) {
                    switch (v.op.address.base) {
                        .slot, .array, .optional => |base| out[base] = true,
                        .variant => |vb| out[vb.parent] = true,
                        else => {},
                    }
                }
            }
            ops.clear();
            ir.term_operands(b.end, &ops, al);
            for o in ops.items {
                if (home[o] != bb) out[o] = true;
            }
        }
        return out;
    }

    // 收一个参数格：寄存器的或者栈上的（返回地址 + 保存的 rbp 以后；Windows 还有 32 字节的影子区）
    fn receive(self: *Sel, arg: *ArgCursor, id: ir.Id, cell: u32, k: Int) void {
        self.receive_raw(arg, .rax);
        self.extend(.rax, k.bits, k.signed);
        self.put_cell(id, cell, .rax);
    }

    // 收一个浮点（或者成对的值里浮点的那格）：xmm 的或者栈上的，位模式放进第一个格
    fn receive_float(self: *Sel, arg: *ArgCursor, id: ir.Id) void {
        switch (arg.next_float()) {
            .xmm => |x| self.a.fstore(true, self.cell(id, 0), x),
            .stack => |i| {
                self.a.load(.q, .rax, Mem.at(.rbp, 16 + (if (self.env.windows) 32 else 0) + (i * 8) as i32));
                self.put(id, .rax);
            },
            .reg => unreachable,
        }
    }

    fn receive_raw(self: *Sel, arg: *ArgCursor, dst: Reg) void {
        switch (arg.next()) {
            .reg => |r| self.a.mov_rr(.q, dst, r),
            .stack => |i| self.a.load(.q, dst, Mem.at(.rbp, 16 + (if (self.env.windows) 32 else 0) + (i * 8) as i32)),
            .xmm => unreachable,
        }
    }

    // 调用在栈上要的字节（出参区，影子区不算）
    fn call_stack(self: *Sel, c: ir.Call) u32 {
        if (c_target(c)) return self.c_needs(c).stack;
        return self.stack_args(c) * 8;
    }

    fn stack_args(self: *Sel, c: ir.Call) u32 {
        var n: u32 = 2; // sret、上下文最多两个
        for arg in c.args { n += if (self.kinds[arg] == .agg) 1 else cells(self.kinds[arg]); }
        const regs: u32 = if (self.env.windows) 4 else 6;
        return if (n > regs) n - regs else 0;
    }

    // ------------------------------------------------------------ 槽

    fn cell(self: *Sel, id: ir.Id, i: u32) Mem {
        return Mem.at(.rbp, self.slots[id] + (i * 8) as i32);
    }

    fn get(self: *Sel, r: Reg, id: ir.Id) void {
        self.get_cell(r, id, 0);
    }

    // 聚合的值所在的存储
    fn storage(self: *Sel, id: ir.Id) Mem {
        return Mem.at(.rbp, self.slots[id]);
    }

    fn get_cell(self: *Sel, r: Reg, id: ir.Id, i: u32) void {
        if (self.kinds[id] == .frame or self.kinds[id] == .agg) { // 存储的地址
            self.a.lea(r, Mem.at(.rbp, self.slots[id]));
            return;
        }
        const m = self.cell(id, i);
        // 刚存进这一格（中间没有别的指令、也不是跳进来的地方）：值还在那个寄存器里，不用再读
        if (self.held_pos == self.a.pos() and self.a.bound_at != self.a.pos() and self.held_disp == m.disp) {
            if (r != self.held_reg) self.a.mov_rr(.q, r, self.held_reg);
            return;
        }
        self.a.load(.q, r, m);
    }

    fn put(self: *Sel, id: ir.Id, r: Reg) void {
        self.put_cell(id, 0, r);
    }

    fn put_cell(self: *Sel, id: ir.Id, i: u32, r: Reg) void {
        if (self.slots[id] == 0 or self.kinds[id] == .frame or self.kinds[id] == .agg) return;
        const m = self.cell(id, i);
        self.a.store(.q, m, r);
        self.held_pos = self.a.pos();
        self.held_reg = r;
        self.held_disp = m.disp;
    }

    // 整个值从一个槽拷到另一个（同样的形状）
    fn copy(self: *Sel, dst: ir.Id, src: ir.Id) void {
        if (self.kinds[dst] == .agg) {
            self.copy_bytes(self.storage(dst), self.storage(src), self.kinds[dst].agg.size);
            return;
        }
        for i in [0..cells(self.kinds[dst])) {
            self.get_cell(.rax, src, i as u32);
            self.put_cell(dst, i as u32, .rax);
        }
    }

    // 拷 n 个字节：小的按 8、4、2、1 字节展开（经 rax），大的调 memcpy（经 r10、r11 先算好两个地址：基址可能就是参数寄存器）
    fn copy_bytes(self: *Sel, dst: Mem, src: Mem, n: u32) void {
        if (n <= 128) {
            var at: u32 = 0;
            while (at < n) {
                const left = n - at;
                const w: Width = if (left >= 8) .q else if (left >= 4) .d else if (left >= 2) .w else .b;
                const step: u32 = w as u32;
                self.a.load(w, .rax, .{ .base = src.base, .disp = src.disp + at as i32 });
                self.a.store(w, .{ .base = dst.base, .disp = dst.disp + at as i32 }, .rax);
                at += step;
            }
            return;
        }
        self.a.lea(.r10, dst);
        self.a.lea(.r11, src);
        const regs: []const Reg = if (self.env.windows) &win_args else &sysv_args;
        self.a.mov_rr(.q, regs[0], .r10);
        self.a.mov_rr(.q, regs[1], .r11);
        self.a.mov_ri(.q, regs[2], n as i64);
        self.a.call(self.env.module.symbol("memcpy"));
    }

    // 形参 l 在第一个块里的参数值
    fn param_value(self: *Sel, l: *hir.Local) ?ir.Id {
        for p, i in self.src.params, [0..) {
            if (p == l) return self.f.blocks.items[0].params.items[i];
        }
        return null;
    }

    fn fill_bytes(self: *Sel, dst: Mem, n: u32, byte: u8) void {
        if (byte == 0) {
            self.zero_bytes(dst, n);
            return;
        }
        var at: u32 = 0;
        while (at < n) : (at += 1) {
            self.a.store_imm(.b, .{ .base = dst.base, .disp = dst.disp + at as i32 }, byte as i32);
        }
    }

    fn zero_bytes(self: *Sel, dst: Mem, n: u32) void {
        if (n <= 128) {
            var at: u32 = 0;
            while (at < n) {
                const left = n - at;
                const w: Width = if (left >= 8) .q else if (left >= 4) .d else if (left >= 2) .w else .b;
                self.a.store_imm(w, .{ .base = dst.base, .disp = dst.disp + at as i32 }, 0);
                at += w as u32;
            }
            return;
        }
        self.a.lea(.r10, dst);
        const regs: []const Reg = if (self.env.windows) &win_args else &sysv_args;
        self.a.mov_rr(.q, regs[0], .r10);
        self.a.alu_rr(.xor, .d, regs[1], regs[1]);
        self.a.mov_ri(.q, regs[2], n as i64);
        self.a.call(self.env.module.symbol("memset"));
    }

    fn int_of(self: *Sel, id: ir.Id) !Int {
        return switch (self.kinds[id]) {
            .int => |k| k,
            .frame => ptr_int,
            .float => |fl| .{ .bits = if (fl.double) 64 else 32, .signed = false }, // 只在按位模式搬的地方（读写内存）
            else => self.no("operand kind"),
        };
    }

    // 寄存器里是 64 位算出来的结果：规整成 bits 位（截掉高位，再按符号扩展回 64 位）
    fn extend(self: *Sel, r: Reg, bits: u32, signed: bool) void {
        if (bits >= 64) return;
        if (signed) {
            const n = #trunc(u8, 64 - bits);
            self.a.shift_ri(.shl, .q, r, n);
            self.a.shift_ri(.sar, .q, r, n);
        } else if (bits == 32) {
            self.a.mov_rr(.d, r, r);
        } else if (bits < 32) {
            self.a.alu_ri(.and_, .q, r, #bit_cast(i32, ((1 as u32) << (bits as u5)) - 1));
        } else {
            const n = #trunc(u8, 64 - bits);
            self.a.shift_ri(.shl, .q, r, n);
            self.a.shift_ri(.shr, .q, r, n);
        }
    }

    // r 里的 64 位值装不装得下 bits 位（按 signed）：装不下跳到 panic
    fn check_fits(self: *Sel, r: Reg, bits: u32, signed: bool, msg: []const u8, span: Span) void {
        if (bits >= 64) return;
        self.a.mov_rr(.q, .r11, r);
        self.extend(.r11, bits, signed);
        self.a.alu_rr(.cmp, .q, .r11, r);
        self.a.jcc(.ne, self.panic_label(.plain, msg, span));
    }

    fn panic_label(self: *Sel, kind: PanicKind, msg: []const u8, span: Span) Label {
        const l = self.a.label();
        self.panics.push(.{ .label = l, .kind, .msg, .span });
        return l;
    }

    // panic 的那一路：bs_panic(消息, 文件, 行)；bs_panic_index(i, len, 文件, 行)、bs_panic_slice(lo, hi, len, 文件, 行) 的数在 r10、r11、rax
    fn panic_call(self: *Sel, p: Panic) void {
        const w = self.env.where (self.env.ctx, p.span);
        const m = self.env.module;
        const regs: []const Reg = if (self.env.windows) &win_args else &sysv_args;
        var next: usize = 0;
        switch (p.kind) {
            .plain => {
                self.a.lea(regs[0], Mem.global(m.string(p.msg), 0));
                next = 1;
            },
            .index, .same_len => {
                self.a.mov_rr(.q, regs[0], .r10);
                self.a.mov_rr(.q, regs[1], .r11);
                next = 2;
            },
            .slice => {
                self.a.mov_rr(.q, regs[0], .r10);
                self.a.mov_rr(.q, regs[1], .r11);
                self.a.mov_rr(.q, regs[2], .rax);
                next = 3;
            },
        }
        // 文件、行：Windows 上第 5 个参数放影子区后面
        if (next + 1 < regs.len) {
            self.a.lea(regs[next], Mem.global(m.string(w.file), 0));
            self.a.mov_ri(.d, regs[next + 1], w.line as i64);
        } else {
            self.a.lea(regs[next], Mem.global(m.string(w.file), 0));
            self.a.store_imm(.d, Mem.at(.rsp, 32), w.line as i32);
        }
        const name = switch (p.kind) {
            .plain => "bs_panic",
            .index => "bs_panic_index",
            .slice => "bs_panic_slice",
            .same_len => "bs_panic_same_len",
        };
        self.a.call(m.symbol(name));
        self.a.ud2();
    }

    // ------------------------------------------------------------ 值

    fn value(self: *Sel, id: ir.Id) !void {
        const v = &self.f.values.items[id];
        switch (v.op) {
            .param, .unit, .poison, .uninitialized => {},
            .bind => |b| { // 变量的绑定本身也是值（块参数、调用拿它）；调试信息里变量在它的家
                self.copy(id, b.value);
                if (self.homes.get(b.local)) |h| try self.store_value(Mem.at(.rbp, h), v.ty, id);
            },
            .ref => |x| self.copy(id, x),
            .freeze, .ptr_cast, .const_cast, .int_from_ptr, .ptr_from_int, .bool_to_int, .widen_error, .error_number, .assume_zero_end => |x| self.copy(id, x),
            .expect => |x| self.copy(id, x.cond),
            .int => |x| {
                if (self.huge(id)) |h| {
                    var rest = x; // 按段写，算术右移：超出 512 位的段是符号
                    for i in [0..h.limbs) {
                        self.a.mov_ri(.q, .rax, #bit_cast(i64, #trunc(u64, #bit_cast(u512, rest))));
                        self.a.store(.q, self.limb(self.storage(id), i as u32), .rax);
                        rest >>= 64;
                    }
                    return;
                }
                self.a.mov_ri(.q, .rax, #bit_cast(i64, #trunc(u64, #bit_cast(u512, x))));
                self.put(id, .rax);
                if (self.wide(id) != null) {
                    self.a.mov_ri(.q, .rax, #bit_cast(i64, #trunc(u64, #bit_cast(u512, x) >> 64)));
                    self.put_cell(id, 1, .rax);
                }
            },
            .float_bits => |bits| {
                if (self.kinds[id] != .float) return self.no("float constant kind");
                self.a.mov_ri(.q, .rax, #bit_cast(i64, #trunc(u64, bits)));
                self.put(id, .rax);
            },
            .int_to_float => |x| try self.int_to_float(id, x),
            .float_to_int_sat => |x| try self.float_to_int(id, x),
            .float_resize => |x| {
                const from = self.kinds[x];
                const to = self.kinds[id];
                if (from != .float or to != .float) return self.no("float resize kind");
                self.a.fload(from.float.double, .xmm0, self.cell(x, 0));
                if (from.float.double != to.float.double) self.a.float_resize(to.float.double, .xmm0, .xmm0);
                self.a.fstore(to.float.double, self.cell(id, 0), .xmm0);
            },
            .bit_cast => |x| { // 同样大小的值之间：位模式原样（结果是整数时按它的符号规整）
                const fk = self.kinds[x];
                const tk = self.kinds[id];
                if (cells(fk) != 1 or cells(tk) != 1) { // 有一边是聚合（[8]u8 ⇄ u64、结构体 ⇄ 整数这些）：按内存里的样子拷
                    self.copy_bytes(try self.c_image(id), try self.c_image(x), self.size_of(v.ty));
                    self.c_normalize(id);
                    return;
                }
                self.get(.rax, x);
                if (tk == .int) self.extend(.rax, tk.int.bits, tk.int.signed);
                self.put(id, .rax);
            },
            .bool_ => |b| {
                const one: i64 = if (b) 1 else 0;
                self.a.mov_ri(.d, .rax, one);
                self.put(id, .rax);
            },
            .error_name => |name| {
                self.a.mov_ri(.d, .rax, self.env.error_code(self.env.ctx, name) as i64);
                self.put(id, .rax);
            },
            .bytes => |s| {
                self.a.lea(.rax, Mem.global(self.env.module.string(s), 0));
                self.put_cell(id, 0, .rax);
                self.a.mov_ri(.q, .rax, s.len as i64);
                self.put_cell(id, 1, .rax);
            },
            .fn_ref => |fd| {
                const sig = ir.callback(v.ty) ?? return self.no("fn_ref type");
                self.a.lea(.rax, Mem.global(self.env.module.symbol(self.env.fn_pointer(self.env.ctx, fd, sig)), 0));
                self.put(id, .rax);
            },
            .len, .closure_ctx => |x| {
                self.get_cell(.rax, x, 1);
                self.put(id, .rax);
            },
            .ptr => |x| {
                self.get_cell(.rax, x, 0);
                self.put(id, .rax);
            },
            .layout => |q| { // 没有值的类型（void）是 0（同 ops.layout_value）
                const empty = q.of.data == .void_ or q.of.data == .noreturn;
                const n: u32 = if (empty) 0 else if (q.align) self.align_of(q.of) else self.size_of(q.of);
                self.a.mov_ri(.q, .rax, n as i64);
                self.put(id, .rax);
            },
            .some => |x| {
                if (self.kinds[id] == .agg) {
                    try self.wrap_agg(id, v.ty, x, 1);
                } else if (self.kinds[id] == .int) {
                    self.copy(id, x);
                } else {
                    self.get(.rax, x);
                    self.put_cell(id, 0, .rax);
                    self.a.mov_ri(.d, .rax, 1);
                    self.put_cell(id, 1, .rax);
                }
            },
            .none => {
                if (self.kinds[id] == .agg) {
                    self.zero_bytes(self.storage(id), self.kinds[id].agg.size);
                } else {
                    self.a.alu_rr(.xor, .d, .rax, .rax);
                    for i in [0..cells(self.kinds[id])) { self.put_cell(id, i as u32, .rax); }
                }
            },
            .has => |x| {
                if (self.kinds[x] == .agg) {
                    const t = self.f.values.items[x].ty;
                    self.a.movzx(.q, .b, .rax, .{ .mem = self.at(self.storage(x), self.size_of(t.data.optional)) });
                } else if (self.kinds[x] == .int) {
                    self.get(.rax, x);
                    self.a.test_rr(.q, .rax, .rax);
                    self.a.setcc(.ne, .rax);
                    self.a.movzx(.d, .b, .rax, .{ .reg = 0 });
                } else self.get_cell(.rax, x, 1);
                self.put(id, .rax);
            },
            .unwrap => |u| {
                if (self.kinds[u.value] == .agg) {
                    const t = self.f.values.items[u.value].ty;
                    if (u.checked) {
                        self.a.movzx(.q, .b, .rax, .{ .mem = self.at(self.storage(u.value), self.size_of(t.data.optional)) });
                        self.a.test_rr(.q, .rax, .rax);
                        self.a.jcc(.e, self.panic_label(.plain, "unwrapped an empty optional ('.!')", v.span));
                    }
                    try self.load_from(id, v.ty, self.storage(u.value));
                    return;
                }
                const pair = self.kinds[u.value] == .pair;
                self.get_cell(.rax, u.value, if (pair) 1 else 0);
                if (u.checked) {
                    self.a.test_rr(.q, .rax, .rax);
                    self.a.jcc(.e, self.panic_label(.plain, if (pair) "unwrapped an empty optional ('.!')" else "unwrapped a null pointer ('.!')", v.span));
                }
                self.get_cell(.rax, u.value, 0);
                self.put(id, .rax);
            },
            .success => |item| {
                if (self.kinds[id] == .agg) {
                    try self.wrap_agg(id, v.ty, item.!, 0);
                } else if (self.kinds[id] == .pair) {
                    self.get(.rax, item.!);
                    self.put_cell(id, 0, .rax);
                    self.a.alu_rr(.xor, .d, .rax, .rax);
                    self.put_cell(id, 1, .rax);
                } else {
                    self.a.alu_rr(.xor, .d, .rax, .rax);
                    self.put(id, .rax);
                }
            },
            .failure => |x| {
                self.get(.rcx, x);
                if (self.kinds[id] == .agg) { // 载荷清零（不留上次的），错误编号写进去
                    self.zero_bytes(self.storage(id), self.kinds[id].agg.size);
                    self.get(.rcx, x);
                    self.a.store(.w, self.at(self.storage(id), self.code_at(v.ty)), .rcx);
                } else if (self.kinds[id] == .pair) {
                    self.a.alu_rr(.xor, .d, .rax, .rax);
                    self.put_cell(id, 0, .rax);
                    self.put_cell(id, 1, .rcx);
                } else self.put(id, .rcx);
            },
            .is_error, .error_code => |x| {
                if (self.kinds[x] == .agg) {
                    self.a.movzx(.q, .w, .rax, .{ .mem = self.at(self.storage(x), self.code_at(self.f.values.items[x].ty)) });
                } else self.get_cell(.rax, x, if (self.kinds[x] == .pair) 1 else 0);
                if (v.op == .is_error) {
                    self.a.test_rr(.q, .rax, .rax);
                    self.a.setcc(.ne, .rax);
                    self.a.movzx(.d, .b, .rax, .{ .reg = 0 });
                }
                self.put(id, .rax);
            },
            .payload => |x| {
                if (self.kinds[x] == .agg) {
                    try self.load_from(id, v.ty, self.storage(x));
                } else {
                    self.get_cell(.rax, x, 0);
                    self.put(id, .rax);
                }
            },
            // 聚合的构造和投影（同 bir 的 record / array / field / array_item）
            .record => |fields| {
                if (self.kinds[id] != .agg or v.ty.data != .struct_) return self.no("record of a packed struct"); // packed struct 的值是底下的整数
                const st = v.ty.data.struct_;
                for fid, i in fields, [0..) {
                    const ft = st.fields.items[i].ty;
                    if (self.f.values.items[fid].op == .uninitialized or self.kinds[fid] == .none) continue;
                    try self.store_into(self.at(self.storage(id), types.field_offset(self.env.layout, st, i) as u32), ft, fid);
                }
            },
            .array => |elems| {
                const et = v.ty.data.array.elem;
                const size = self.size_of(et);
                for eid, i in elems, [0..) {
                    if (self.f.values.items[eid].op == .uninitialized or self.kinds[eid] == .none) continue;
                    try self.store_into(self.at(self.storage(id), (i as u32) * size), et, eid);
                }
            },
            .field => |fx| {
                const bt = self.f.values.items[fx.base].ty;
                if (self.kinds[fx.base] != .agg or bt.data != .struct_) return self.no("field of a non-aggregate");
                const st = bt.data.struct_;
                try self.load_from(id, st.fields.items[fx.index].ty, self.at(self.storage(fx.base), types.field_offset(self.env.layout, st, fx.index) as u32));
            },
            .array_item => |ax| {
                const bt = self.f.values.items[ax.base].ty;
                if (self.kinds[ax.base] != .agg or bt.data != .array) return self.no("item of a non-array");
                const et = bt.data.array.elem;
                self.get(.rcx, ax.index);
                if (ax.checked and self.env.checks) self.bounds(.rcx, bt.data.array.len, v.span);
                self.scale(.rcx, self.size_of(et));
                self.a.lea(.rdx, self.storage(ax.base));
                self.a.alu_rr(.add, .q, .rdx, .rcx);
                try self.load_from(id, et, Mem.at(.rdx, 0));
            },
            .variant => |u| { // 联合：标签在开头，载荷在后面（同 emit.union_type 的 { 标签, 最严对齐的载荷 }）
                if (self.kinds[id] != .agg) return self.no("variant kind");
                const ut = v.ty.data.union_;
                self.zero_bytes(self.storage(id), self.kinds[id].agg.size);
                const tag_t = ut.tag.!;
                self.a.mov_ri(.q, .rax, #bit_cast(i64, #trunc(u64, #bit_cast(u128, tag_t.data.enum_.members.items[u.index].value))));
                self.a.store(try self.mem_width(tag_t), self.storage(id), .rax);
                if (u.value) |pv| {
                    if (self.kinds[pv] != .none) try self.store_into(self.at(self.storage(id), self.payload_at(v.ty)), ut.variants.items[u.index].payload, pv);
                }
            },
            .tag => |x| {
                const t = self.f.values.items[x].ty;
                if (t.data != .union_) return self.no("tag of a non-union");
                try self.load_from(id, t.data.union_.tag.!, self.storage(x));
            },
            .project => |pj| {
                const t = self.f.values.items[pj.base].ty;
                if (t.data != .union_ or self.kinds[pj.base] != .agg) return self.no("project of a non-union");
                self.a.lea(.rdx, self.storage(pj.base));
                if (pj.checked and self.env.checks) try self.check_variant(t, pj.index, v.span);
                try self.load_from(id, t.data.union_.variants.items[pj.index].payload, Mem.at(.rdx, self.payload_at(t) as i32));
            },
            .iface => |it| { // 接口值：（上下文, 函数表）
                self.get(.rax, it.context);
                self.put_cell(id, 0, .rax);
                self.a.lea(.rax, Mem.global(self.env.module.symbol(self.env.iface_table(self.env.ctx, it.table, it.slots)), 0));
                self.put_cell(id, 1, .rax);
            },
            .enum_name => |x| try self.enum_name(id, x),
            .error_text => |x| { // 错误名：表里第 code 项（同 ops.error_text）
                self.get(.rcx, x);
                self.a.shift_ri(.shl, .q, .rcx, 4);
                self.a.lea(.rdx, Mem.global(self.env.module.symbol(self.env.error_table(self.env.ctx)), 0));
                self.a.alu_rr(.add, .q, .rdx, .rcx);
                self.a.load(.q, .rax, Mem.at(.rdx, 0));
                self.put_cell(id, 0, .rax);
                self.a.load(.q, .rax, Mem.at(.rdx, 8));
                self.put_cell(id, 1, .rax);
            },
            .closure => |cl| { // Fn：（函数, 环境）；函数按 basalt 的约定（同 bir：declare 的那个）
                self.a.lea(.rax, Mem.global(self.env.module.symbol(self.env.callee_name(self.env.ctx, cl.func)), 0));
                self.put_cell(id, 0, .rax);
                if (cl.context) |c| self.get(.rax, c) else self.a.alu_rr(.xor, .d, .rax, .rax);
                self.put_cell(id, 1, .rax);
            },
            .has_at => |x| { // 按地址读可选值有没有（同 emit.read_status：?*T 看指针，别的看载荷后面那个字节）
                const t = self.f.values.items[x].ty;
                if (t.data != .optional) return self.no("has_at type");
                self.get(.rdx, x);
                if (t.data.optional.data == .pointer) {
                    self.a.load(.q, .rax, Mem.at(.rdx, 0));
                    self.a.test_rr(.q, .rax, .rax);
                    self.a.setcc(.ne, .rax);
                    self.a.movzx(.d, .b, .rax, .{ .reg = 0 });
                } else {
                    self.a.movzx(.d, .b, .rax, .{ .mem = Mem.at(.rdx, self.size_of(t.data.optional) as i32) });
                }
                self.put(id, .rax);
            },
            .hash => |h| try self.hash(id, h.kind, h.input, h.other),
            .atomic => |x| try self.atomic(id, x),
            .array_len => |x| {
                const t = self.f.values.items[x].ty;
                if (t.data != .array) return self.no("array_len of a non-array");
                self.a.mov_ri(.q, .rax, t.data.array.len as i64);
                self.put(id, .rax);
            },
            .slot => |s| {
                // 形参的存储里是传进来的值（同 bir：形参沿用序言建的槽）；debug 档没初值的填 0xAA（同 bir 的 fill）
                if (s.local.align > 16) return self.no("over-aligned local");
                const init: ?ir.Id = if (s.local.is_param) self.param_value(s.local) else s.init;
                if (init) |src| {
                    try self.store_value(Mem.at(.rbp, self.slots[id]), v.ty, src);
                } else if (self.env.checks) {
                    self.fill_bytes(Mem.at(.rbp, self.slots[id]), self.kinds[id].frame.size, 0xAA);
                }
            },
            .static_slice => |arr| {
                self.a.lea(.rax, Mem.global(self.env.module.symbol(self.env.const_array(self.env.ctx, arr)), 0));
                self.put_cell(id, 0, .rax);
                self.a.mov_ri(.q, .rax, arr.ty.data.array.len as i64);
                self.put_cell(id, 1, .rax);
            },
            .array_view => |x| { // 固定数组（的地址）当切片：（地址, 长度）
                const bt = self.f.values.items[x].ty;
                const t = if (bt.data == .pointer) bt.data.pointer.elem else bt;
                if (t.data != .array) return self.no("array view");
                self.get(.rax, x);
                self.put_cell(id, 0, .rax);
                self.a.mov_ri(.q, .rax, t.data.array.len as i64);
                self.put_cell(id, 1, .rax);
            },
            .address => |loc| try self.address(id, loc, v.span),
            .load => |addr| {
                self.get(.rdx, addr);
                try self.load_value(id, v.ty, Mem.at(.rdx, 0));
            },
            .store => |st| {
                self.get(.rdx, st.address);
                try self.store_value(Mem.at(.rdx, 0), self.f.values.items[st.value].ty, st.value);
            },
            .offset => |o| {
                const elem = v.ty.data.pointer.elem;
                self.get(.rax, o.base);
                self.get(.rcx, o.count);
                self.scale(.rcx, self.size_of(elem));
                self.a.alu_rr(if (o.subtract) .sub else .add, .q, .rax, .rcx);
                self.put(id, .rax);
            },
            .slice => |s| self.slice(id, s, v),
            .resize => |x| try self.resize(id, x.value, x.checked, v.span),
            .enum_cast => |x| {
                if (x.checked and self.env.checks) try self.check_enum(x.value, v.ty, v.span);
                try self.resize(id, x.value, false, v.span);
            },
            .assertion => |x| try self.assertion(id, x.ok, x.kind, x.text, v.span),
            .same_len => |x| { // for 走几个序列：长度要一样（同 bir.same_len）
                self.get(.r10, x.first);
                self.get(.r11, x.other);
                self.a.alu_rr(.cmp, .q, .r10, .r11);
                self.a.jcc(.ne, self.panic_label(.same_len, "", v.span));
            },
            .binary => |x| try self.binary(id, x, v.span),
            .unary => |x| try self.unary(id, x, v.span),
            .cmp => |x| try self.compare(id, x),
            .call => |x| try self.call(id, x),
            .trace => |begin| self.trace(begin, v.span),
            .numeric => |x| try self.numeric(id, x.op, x.args),
            else => return self.no_op(#tag_name(v.op)),
        }
    }

    // r *= n（元素大小）：不借别的寄存器（切片的时候 r10、r11 里放着上下界）
    fn scale(self: *Sel, r: Reg, n: u32) void {
        if (n == 1) return;
        if (n & (n - 1) == 0) {
            self.a.shift_ri(.shl, .q, r, #trunc(u8, #ctz(n)));
        } else {
            self.a.imul_rri(.q, r, r, n as i32);
        }
    }

    // ------------------------------------------------------------ 内存

    // 一个格在内存里的宽度和扩展：按它的类型的大小（bool 一个字节）
    fn mem_width(self: *Sel, t: *Type) !Width {
        const n = self.size_of(t);
        return switch (n) {
            1 => .b,
            2 => .w,
            4 => .d,
            8 => .q,
            else => self.no("memory width"),
        };
    }

    fn load_int(self: *Sel, r: Reg, t: *Type, k: Int, m: Mem) !void {
        const w = try self.mem_width(t);
        if (w == .q) {
            self.a.load(.q, r, m);
        } else if (k.signed) {
            self.a.movsx(.q, w, r, .{ .mem = m });
        } else {
            self.a.movzx(.q, w, r, .{ .mem = m });
        }
        self.extend(r, k.bits, k.signed); // 内存里多出来的位（u3 这种）不保证是干净的
    }

    fn store_int(self: *Sel, m: Mem, t: *Type, r: Reg) !void {
        const w = try self.mem_width(t);
        self.a.store(w, m, r);
    }

    // m 偏 n 个字节
    fn at(self: *Sel, m: Mem, n: u32) Mem {
        _ = self;
        return .{ .base = m.base, .index = m.index, .scale = m.scale, .disp = m.disp + n as i32, .symbol = m.symbol };
    }

    // 错误联合（聚合的）里错误编号的位置：载荷后面按 2 对齐（同 LLVM 的 { T, i16 }）
    fn code_at(self: *Sel, t: *Type) u32 {
        return mem.align_forward(self.size_of(t.data.error_union.payload), 2) as u32;
    }

    // 聚合的可选值 / 错误联合：载荷放开头，后面是有没有（u8）/ 错误编号（u16）
    fn wrap_agg(self: *Sel, id: ir.Id, t: *Type, item: ir.Id, flag: i32) !void {
        const g = self.kinds[id].agg;
        self.zero_bytes(self.storage(id), g.size);
        if (t.data == .optional) {
            try self.store_into(self.storage(id), t.data.optional, item);
            self.a.store_imm(.b, self.at(self.storage(id), self.size_of(t.data.optional)), flag);
        } else {
            try self.store_into(self.storage(id), t.data.error_union.payload, item);
        }
    }

    // 枚举的成员名（同 ops.enum_name：一样的值只认第一个，别的是 "?"）
    fn enum_name(self: *Sel, id: ir.Id, x: ir.Id) !void {
        const t = self.f.values.items[x].ty;
        if (t.data != .enum_) return self.no("enum_name type");
        const et = t.data.enum_;
        const k = try self.int_of(x);
        const done = self.a.label();
        self.get(.rcx, x);
        var seen = self.arena.list(i128);
        for m in et.members.items {
            var dup = false;
            for v in seen.items() { dup = dup or v == m.value; }
            if (dup) continue;
            seen.push(m.value);
            const next = self.a.label();
            self.a.mov_ri(.q, .rax, #bit_cast(i64, #trunc(u64, #bit_cast(u128, m.value))));
            self.extend(.rax, k.bits, k.signed);
            self.a.alu_rr(.cmp, .q, .rcx, .rax);
            self.a.jcc(.ne, next);
            self.a.lea(.rax, Mem.global(self.env.module.string(m.name), 0));
            self.a.mov_ri(.q, .rdx, m.name.len as i64);
            self.a.jmp(done);
            self.a.bind(next);
        }
        self.a.lea(.rax, Mem.global(self.env.module.string("?"), 0));
        self.a.mov_ri(.q, .rdx, 1);
        self.a.bind(done);
        self.put_cell(id, 0, .rax);
        self.put_cell(id, 1, .rdx);
    }

    // #hash（同 ops.hash_value）：整数零扩展到 64 位、浮点 -0 换成 0 按 f64 的位，都和种子 bs_hash_seed 异或再 mix64；字节调 bs_hash_bytes；
    // 两个哈希合并是 mix64(a ^ b, 另一个常数)
    fn hash(self: *Sel, id: ir.Id, kind: hir.HashKind, input: ir.Id, other: ?ir.Id) !void {
        switch (kind) {
            .u64_ => {
                const k = try self.int_of(input);
                self.get(.rax, input);
                self.extend(.rax, k.bits, false);
                self.hash_u64();
            },
            .f64_ => {
                if (self.kinds[input] != .float) return self.no("hash of a wide float");
                self.a.fload(self.kinds[input].float.double, .xmm0, self.cell(input, 0));
                if (!self.kinds[input].float.double) self.a.float_resize(true, .xmm0, .xmm0);
                self.a.xmm_to_gpr(.q, .rax, .xmm0);
                // 等于 0 的（含 -0）按 0：清掉符号位以后是 0 的就是
                self.a.mov_rr(.q, .rcx, .rax);
                self.a.shift_ri(.shl, .q, .rcx, 1);
                self.a.cmov(.e, .q, .rax, .rcx);
                self.hash_u64();
            },
            .bytes => {
                const regs: []const Reg = if (self.env.windows) &win_args else &sysv_args;
                self.get_cell(regs[0], input, 0);
                self.get_cell(regs[1], input, 1);
                self.a.call(self.env.module.symbol("bs_hash_bytes"));
            },
            .mix => {
                self.get(.rax, input);
                self.get(.rcx, other.!);
                self.a.alu_rr(.xor, .q, .rax, .rcx);
                self.mix64(0x4b33a62ed433d4a3);
            },
        }
        self.put(id, .rax);
    }

    fn hash_u64(self: *Sel) void {
        self.a.alu_rm(.xor, .q, .rax, Mem.global(self.env.module.symbol("bs_hash_seed"), 0));
        self.mix64(0x8bb84b93962eacc9);
    }

    // rax = 低 64 位 ^ 高 64 位（rax * k 的 128 位乘积）
    fn mix64(self: *Sel, k: u64) void {
        self.a.mov_ri(.q, .rcx, #bit_cast(i64, k));
        self.a.unary(.mul, .q, .{ .reg = 1 });
        self.a.alu_rr(.xor, .q, .rax, .rdx);
    }

    // ------------------------------------------------------------ 128 位的整数：两格，低 64 位在前（同 LLVM 的 i128 在 x86_64 上：寄存器对、内存里小端）

    // 是 128 位的整数时给出有没有符号
    fn wide(self: *Sel, id: ir.Id) ?bool {
        const t = self.f.values.items[id].ty;
        if (self.kinds[id] != .pair or (t.data != .int and t.data != .enum_)) return null;
        return self.kinds[id].pair.b.signed;
    }

    // 一个 128 位的值读进 lo、hi；只有 64 位的按自己的符号扩展
    fn get_wide(self: *Sel, lo: Reg, hi: Reg, id: ir.Id) void {
        self.get_cell(lo, id, 0);
        if (self.kinds[id] == .pair) {
            self.get_cell(hi, id, 1);
        } else {
            const k = self.kinds[id].int;
            self.a.mov_rr(.q, hi, lo);
            if (k.signed) self.a.shift_ri(.sar, .q, hi, 63) else self.a.alu_rr(.xor, .d, hi, hi);
        }
    }

    fn put_wide(self: *Sel, id: ir.Id, lo: Reg, hi: Reg) void {
        self.put_cell(id, 0, lo);
        self.put_cell(id, 1, hi);
    }

    // 128 位和别的整数之间（同 ops.resize：截断的看扩回来是不是原值，符号不同的看是不是负数）
    fn resize_wide(self: *Sel, id: ir.Id, from: ir.Id, checked: bool, span: Span) !void {
        const msg = "integer cast doesn't fit";
        const checks = checked and self.env.checks;
        if (self.kinds[from] != .pair and self.kinds[from] != .int) return self.no("operand kind");
        const fs = if (self.wide(from)) |s| s else self.kinds[from].int.signed;
        self.get_wide(.rax, .rdx, from);
        if (self.wide(id)) |ts| { // 扩到 128 位，或者 128 位之间换符号
            if (checks and fs != ts) {
                self.a.test_rr(.q, .rdx, .rdx);
                self.a.jcc(.s, self.panic_label(.plain, msg, span));
            }
            self.put_wide(id, .rax, .rdx);
            return;
        }
        const tk = try self.int_of(id);
        if (checks) { // 截完再扩回 128 位要等于原值（按目标的符号扩）；源有符号、目标无符号时负数的高半不是 0，一样查得出
            self.a.mov_rr(.q, .rcx, .rax);
            self.extend(.rcx, tk.bits, tk.signed);
            self.a.alu_rr(.cmp, .q, .rcx, .rax);
            self.a.jcc(.ne, self.panic_label(.plain, msg, span));
            if (tk.signed) self.a.shift_ri(.sar, .q, .rcx, 63) else self.a.alu_rr(.xor, .d, .rcx, .rcx);
            self.a.alu_rr(.cmp, .q, .rcx, .rdx);
            self.a.jcc(.ne, self.panic_label(.plain, msg, span));
            if (fs and !tk.signed) { // 有符号的 -1 截成 u64：两半都是全 1，上面查不出
                self.a.test_rr(.q, .rdx, .rdx);
                self.a.jcc(.s, self.panic_label(.plain, msg, span));
            }
        }
        self.extend(.rax, tk.bits, tk.signed);
        self.put(id, .rax);
    }

    fn binary_wide(self: *Sel, id: ir.Id, x: ir.Binary, signed: bool, span: Span) !void {
        const checks = self.env.checks;
        const over = "integer overflow";
        // 左边 rax:rdx，右边 rcx:r8
        self.get_wide(.rax, .rdx, x.lhs);
        self.get_wide(.rcx, .r8, x.rhs);
        switch (x.op) {
            .add, .sub, .add_wrap, .sub_wrap => {
                const sub = x.op == .sub or x.op == .sub_wrap;
                self.a.alu_rr(if (sub) .sub else .add, .q, .rax, .rcx);
                self.a.alu_rr(if (sub) .sbb else .adc, .q, .rdx, .r8);
                if ((x.op == .add or x.op == .sub) and checks) self.a.jcc(if (signed) .o else .b, self.panic_label(.plain, over, span));
            },
            .band, .bor, .bxor => {
                const op: Asm.Alu = switch (x.op) {
                    .band => .and_,
                    .bor => .or_,
                    else => .xor,
                };
                self.a.alu_rr(op, .q, .rax, .rcx);
                self.a.alu_rr(op, .q, .rdx, .r8);
            },
            .mul_wrap => self.mul_wide(null),
            .mul => {
                if (!checks) {
                    self.mul_wide(null);
                } else {
                    const bad = self.panic_label(.plain, over, span);
                    if (signed) self.mul_wide_signed(bad) else self.mul_wide(bad);
                }
            },
            .div, .rem => { // 除以 0 所有档都查；调 __divti3 这几个（std.core.math.soft_int_abi；有符号的 MIN / -1 按回绕）。Windows 上的 128 位走 binary_huge
                self.a.mov_rr(.q, .r9, .rcx);
                self.a.alu_rr(.or_, .q, .r9, .r8);
                self.a.jcc(.e, self.panic_label(.plain, "division by zero", span));
                self.a.mov_rr(.q, .rdi, .rax);
                self.a.mov_rr(.q, .rsi, .rdx);
                self.a.mov_rr(.q, .rdx, .rcx);
                self.a.mov_rr(.q, .rcx, .r8);
                const f = if (x.op == .div) (if (signed) "__divti3" else "__udivti3") else (if (signed) "__modti3" else "__umodti3");
                self.a.call(self.env.module.symbol(f));
            },
            .shl, .shr => {
                // 移位量按无符号看：debug 档 >= 128 panic，不然取模 128（同 ops.binop）
                if (checks) {
                    self.a.test_rr(.q, .r8, .r8);
                    self.a.jcc(.ne, self.panic_label(.plain, "shift amount is too large", span));
                    self.a.alu_ri(.cmp, .q, .rcx, 128);
                    self.a.jcc(.ae, self.panic_label(.plain, "shift amount is too large", span));
                }
                // shld / shrd 和 shl / shr 只认 cl 的低 6 位：移 64 位以上时再把一半挪过去
                const done = self.a.label();
                if (x.op == .shl) {
                    self.a.shld_cl(.q, .rdx, .rax);
                    self.a.shift_cl(.shl, .q, .rax);
                    self.a.alu_ri(.and_, .d, .rcx, 64);
                    self.a.jcc(.e, done);
                    self.a.mov_rr(.q, .rdx, .rax);
                    self.a.alu_rr(.xor, .d, .rax, .rax);
                } else {
                    self.a.shrd_cl(.q, .rax, .rdx);
                    self.a.shift_cl(if (signed) .sar else .shr, .q, .rdx);
                    self.a.alu_ri(.and_, .d, .rcx, 64);
                    self.a.jcc(.e, done);
                    self.a.mov_rr(.q, .rax, .rdx);
                    if (signed) self.a.shift_ri(.sar, .q, .rdx, 63) else self.a.alu_rr(.xor, .d, .rdx, .rdx);
                }
                self.a.bind(done);
            },
            else => return self.no_op(x.name()),
        }
        self.put_wide(id, .rax, .rdx);
    }

    // rax:rdx × rcx:r8 的低 128 位放回 rax:rdx。over 不是 null 时按无符号查溢出（两个高半都不是 0、交叉项或者进位出了 128 位就跳过去）
    fn mul_wide(self: *Sel, over: ?Label) void {
        self.a.mov_rr(.q, .r9, .rax); // a.lo
        self.a.mov_rr(.q, .r10, .rdx); // a.hi
        self.a.mov_rr(.q, .r11, .rcx); // b.lo
        if (over) |bad| {
            // 交叉项 a.hi * b.lo + a.lo * b.hi 只能有一个不是 0，而且不能超过 64 位
            const a_low = self.a.label();
            const cross = self.a.label();
            self.a.alu_rr(.xor, .d, .rsi, .rsi);
            self.a.test_rr(.q, .r10, .r10);
            self.a.jcc(.e, a_low);
            self.a.test_rr(.q, .r8, .r8);
            self.a.jcc(.ne, bad);
            self.a.mov_rr(.q, .rax, .r10);
            self.a.unary(.mul, .q, .{ .reg = 11 });
            self.a.jcc(.o, bad);
            self.a.mov_rr(.q, .rsi, .rax);
            self.a.jmp(cross);
            self.a.bind(a_low);
            self.a.test_rr(.q, .r8, .r8);
            self.a.jcc(.e, cross);
            self.a.mov_rr(.q, .rax, .r9);
            self.a.unary(.mul, .q, .{ .reg = 8 });
            self.a.jcc(.o, bad);
            self.a.mov_rr(.q, .rsi, .rax);
            self.a.bind(cross);
            self.a.mov_rr(.q, .rax, .r9);
            self.a.unary(.mul, .q, .{ .reg = 11 });
            self.a.alu_rr(.add, .q, .rdx, .rsi);
            self.a.jcc(.b, bad);
            return;
        }
        self.a.mov_rr(.q, .rsi, .r9);
        self.a.imul_rr(.q, .rsi, .r8); // a.lo * b.hi
        self.a.imul_rr(.q, .r10, .r11); // a.hi * b.lo
        self.a.alu_rr(.add, .q, .rsi, .r10);
        self.a.mov_rr(.q, .rax, .r9);
        self.a.unary(.mul, .q, .{ .reg = 11 });
        self.a.alu_rr(.add, .q, .rdx, .rsi);
    }

    // 有符号的：两边取绝对值按无符号乘（查溢出），积的符号是两边符号的异或；负的积的绝对值最大 2^127，正的最大 2^127 - 1
    fn mul_wide_signed(self: *Sel, bad: Label) void {
        self.a.mov_rr(.q, .rdi, .rdx);
        self.a.alu_rr(.xor, .q, .rdi, .r8); // 符号位是积的符号
        self.abs_wide(.rax, .rdx);
        self.abs_wide(.rcx, .r8);
        self.mul_wide(bad);
        const neg = self.a.label();
        const done = self.a.label();
        self.a.test_rr(.q, .rdi, .rdi);
        self.a.jcc(.s, neg);
        self.a.test_rr(.q, .rdx, .rdx);
        self.a.jcc(.s, bad);
        self.a.jmp(done);
        self.a.bind(neg);
        self.neg_wide(.rax, .rdx);
        // 取负以后应当是负数或者 0：符号位是 0 又不是 0 的，是绝对值超过了 2^127
        self.a.test_rr(.q, .rdx, .rdx);
        self.a.jcc(.s, done);
        self.a.mov_rr(.q, .r9, .rax);
        self.a.alu_rr(.or_, .q, .r9, .rdx);
        self.a.jcc(.ne, bad);
        self.a.bind(done);
    }

    fn neg_wide(self: *Sel, lo: Reg, hi: Reg) void {
        self.a.unary(.neg, .q, .{ .reg = lo as u8 });
        self.a.alu_ri(.adc, .q, hi, 0);
        self.a.unary(.neg, .q, .{ .reg = hi as u8 });
    }

    fn abs_wide(self: *Sel, lo: Reg, hi: Reg) void {
        const done = self.a.label();
        self.a.test_rr(.q, hi, hi);
        self.a.jcc(.ns, done);
        self.neg_wide(lo, hi);
        self.a.bind(done);
    }

    fn unary_wide(self: *Sel, id: ir.Id, x: ir.Unary, signed: bool, span: Span) !void {
        self.get_wide(.rax, .rdx, x.operand);
        switch (x.op) {
            .bnot => {
                self.a.unary(.not, .q, .{ .reg = 0 });
                self.a.unary(.not, .q, .{ .reg = 2 });
            },
            .neg, .neg_wrap => {
                if (x.op == .neg and self.env.checks) { // 有符号的最小值取负溢出；无符号的只有 0 能取负
                    if (!signed) return self.no("negating an unsigned 128-bit integer");
                    const ok = self.a.label();
                    self.a.mov_ri(.q, .rcx, #bit_cast(i64, 0x8000000000000000 as u64));
                    self.a.alu_rr(.cmp, .q, .rdx, .rcx);
                    self.a.jcc(.ne, ok);
                    self.a.test_rr(.q, .rax, .rax);
                    self.a.jcc(.e, self.panic_label(.plain, "integer overflow", span));
                    self.a.bind(ok);
                }
                self.neg_wide(.rax, .rdx);
            },
            else => return self.no("128-bit unary"),
        }
        self.put_wide(id, .rax, .rdx);
    }

    // == / != 看两半异或以后是不是都是 0；< 是 lo 相减再带借位减 hi 以后的标志（> 换两边，<= / >= 是反过来的 <）
    fn compare_wide(self: *Sel, id: ir.Id, x: ir.Compare, signed: bool) !void {
        var lhs = x.lhs;
        var rhs = x.rhs;
        var cc: Cond = .e;
        switch (x.op) {
            .eq, .ne => {
                self.get_wide(.rax, .rdx, lhs);
                self.get_wide(.rcx, .r8, rhs);
                self.a.alu_rr(.xor, .q, .rax, .rcx);
                self.a.alu_rr(.xor, .q, .rdx, .r8);
                self.a.alu_rr(.or_, .q, .rax, .rdx);
                cc = if (x.op == .eq) .e else .ne;
            },
            .lt, .gt, .le, .ge => {
                if (x.op == .gt or x.op == .le) {
                    lhs = x.rhs;
                    rhs = x.lhs;
                }
                const less = x.op == .lt or x.op == .gt;
                cc = if (less) (if (signed) .l else .b) else (if (signed) .ge else .ae);
                self.get_wide(.rax, .rdx, lhs);
                self.get_wide(.rcx, .r8, rhs);
                self.a.alu_rr(.cmp, .q, .rax, .rcx);
                self.a.alu_rr(.sbb, .q, .rdx, .r8);
            },
            else => return self.no("128-bit comparison"),
        }
        self.a.setcc(cc, .rax);
        self.a.movzx(.d, .b, .rax, .{ .reg = 0 });
        self.put(id, .rax);
    }

    // ------------------------------------------------------------ 比 128 位宽的整数（i256、i512 这些；Windows 上 128 位的也是，同 emit.by_ref）：值在一块存储里（kind 是 agg），
    // 64 位一段、小端，最高段按自己的符号扩展（同 LLVM 的 iN 在内存里）。加减、按位、比较逐段展开（进位、借位接着走），
    // 乘、除、移位调 std.core.math.soft_int_abi 的 bs_wide_*（不够 64 位整数倍的，算完再规整最高段）

    fn huge_of(self: *Sel, t: *Type) ?Huge {
        if (t.data != .int and t.data != .enum_) return null;
        const info = types.int_repr(t).!.data.int;
        if (info.bits < 128 or (info.bits == 128 and !self.env.windows)) return null;
        return .{ .bits = info.bits, .signed = info.is_signed, .limbs = (info.bits + 63) / 64 };
    }

    fn huge(self: *Sel, id: ir.Id) ?Huge {
        if (self.kinds[id] != .agg) return null;
        return self.huge_of(self.f.values.items[id].ty);
    }

    fn limb(self: *Sel, m: Mem, i: u32) Mem {
        return self.at(m, i * 8);
    }

    // x 的第 i 段读进 r（任何整数都行：段数不够的按自己的符号补）。会动标志位，不能放在进位链里
    fn get_limb(self: *Sel, r: Reg, x: ir.Id, i: u32) !void {
        if (self.huge(x)) |h| {
            self.a.load(.q, r, self.limb(self.storage(x), #min(i, h.limbs - 1)));
            if (i >= h.limbs) self.fill(r, h.signed);
            return;
        }
        if (self.wide(x)) |signed| {
            self.get_cell(r, x, #min(i, 1));
            if (i >= 2) self.fill(r, signed);
            return;
        }
        const k = try self.int_of(x);
        self.get(r, x);
        if (i >= 1) self.fill(r, k.signed);
    }

    // r 换成 r 的符号铺满（无符号的是 0）
    fn fill(self: *Sel, r: Reg, signed: bool) void {
        if (signed) self.a.shift_ri(.sar, .q, r, 63) else self.a.alu_rr(.xor, .d, r, r);
    }

    // 从别处来的值（读内存、收参数、调用的结果）：LLVM 写 iN 只写 N/8 向上取整个字节（i200 写 25 个），最高段多出来的字节是没定义的，
    // 先规整（这边自己算出来的、写出去的都是规整的）
    fn canon(self: *Sel, id: ir.Id) void {
        if (self.huge(id)) |h| self.huge_top(self.storage(id), h, null);
    }

    // 最高段规整成 bits 位（不是 64 的整数倍时）：over 不是 null 时装不下就跳过去（不然按回绕截掉）
    fn huge_top(self: *Sel, dst: Mem, h: Huge, over: ?Label) void {
        const rest = h.bits % 64;
        if (rest == 0) return;
        const top = self.limb(dst, h.limbs - 1);
        self.a.load(.q, .rax, top);
        self.a.mov_rr(.q, .rcx, .rax);
        self.extend(.rcx, rest, h.signed);
        if (over) |l| {
            self.a.alu_rr(.cmp, .q, .rcx, .rax);
            self.a.jcc(.ne, l);
        }
        self.a.store(.q, top, .rcx);
    }

    // dst = lhs op rhs；over 不是 null 时查溢出（加、减、乘）
    fn binary_huge(self: *Sel, dst: Mem, x: ir.Binary, h: Huge, over: ?Label, span: Span) !void {
        if (h.limbs > 16) return self.no("integer wider than 1024 bits");
        const lhs = self.storage(x.lhs);
        switch (x.op) {
            .add, .sub, .add_wrap, .sub_wrap => {
                if (self.huge(x.rhs) == null) return self.no("operand kind");
                const sub = x.op == .sub or x.op == .sub_wrap;
                const rhs = self.storage(x.rhs);
                for i in [0..h.limbs) {
                    const at = i as u32;
                    self.a.load(.q, .rax, self.limb(lhs, at));
                    self.a.load(.q, .rcx, self.limb(rhs, at));
                    const op: Asm.Alu = if (sub) (if (at == 0) .sub else .sbb) else (if (at == 0) .add else .adc);
                    self.a.alu_rr(op, .q, .rax, .rcx);
                    self.a.store(.q, self.limb(dst, at), .rax); // mov 不动标志位：进位接着传
                }
                if (over) |l| if (h.bits % 64 == 0) self.a.jcc(if (h.signed) .o else .b, l);
                self.huge_top(dst, h, over);
            },
            .band, .bor, .bxor => { // 两边都是规整的，结果也是
                if (self.huge(x.rhs) == null) return self.no("operand kind");
                const op: Asm.Alu = switch (x.op) {
                    .band => .and_,
                    .bor => .or_,
                    else => .xor,
                };
                const rhs = self.storage(x.rhs);
                for i in [0..h.limbs) {
                    self.a.load(.q, .rax, self.limb(lhs, i as u32));
                    self.a.load(.q, .rcx, self.limb(rhs, i as u32));
                    self.a.alu_rr(op, .q, .rax, .rcx);
                    self.a.store(.q, self.limb(dst, i as u32), .rax);
                }
            },
            .mul, .mul_wrap => {
                if (self.huge(x.rhs) == null) return self.no("operand kind");
                self.wide_call("bs_wide_mul", dst, x.lhs, .{ .addr = x.rhs }, h, 0);
                if (over) |l| {
                    self.a.movzx(.d, .b, .rax, .{ .reg = 0 });
                    self.a.test_rr(.d, .rax, .rax);
                    self.a.jcc(.ne, l);
                }
                self.huge_top(dst, h, over);
            },
            .div, .rem => { // 除以 0 所有档都查；有符号的 MIN / -1 按回绕（同 128 位的）
                if (self.huge(x.rhs) == null) return self.no("operand kind");
                const rhs = self.storage(x.rhs);
                self.a.load(.q, .rax, self.limb(rhs, 0));
                for i in [1..h.limbs) { self.a.alu_rm(.or_, .q, .rax, self.limb(rhs, i as u32)); }
                self.a.test_rr(.q, .rax, .rax);
                self.a.jcc(.e, self.panic_label(.plain, "division by zero", span));
                self.wide_call("bs_wide_divmod", dst, x.lhs, .{ .addr = x.rhs }, h, if (x.op == .rem) 1 else 0);
                self.huge_top(dst, h, null);
            },
            .shl, .shr => {
                // 移位量按无符号看（同 ops.binop）：debug 档 >= 位宽 panic，不然取模
                const too_large = "shift amount is too large";
                if (self.huge(x.rhs)) |rh| {
                    if (!self.env.checks) return self.no("unchecked shift by a wide integer");
                    const rhs = self.storage(x.rhs);
                    self.a.load(.q, .rax, self.limb(rhs, 1));
                    for i in [2..rh.limbs) { self.a.alu_rm(.or_, .q, .rax, self.limb(rhs, i as u32)); }
                    self.a.test_rr(.q, .rax, .rax); // 只有两段时上面一条 or 都没有：load 不动标志位
                    self.a.jcc(.ne, self.panic_label(.plain, too_large, span));
                    self.a.load(.q, .rax, self.limb(rhs, 0));
                } else if (self.wide(x.rhs) != null) {
                    if (!self.env.checks) return self.no("unchecked shift by a 128-bit integer");
                    self.get_cell(.rax, x.rhs, 1);
                    self.a.test_rr(.q, .rax, .rax);
                    self.a.jcc(.ne, self.panic_label(.plain, too_large, span));
                    self.get_cell(.rax, x.rhs, 0);
                } else {
                    const k = try self.int_of(x.rhs);
                    self.get(.rax, x.rhs);
                    if (k.signed) self.extend(.rax, k.bits, false);
                }
                if (self.env.checks) {
                    self.a.alu_ri(.cmp, .q, .rax, h.bits as i32);
                    self.a.jcc(.ae, self.panic_label(.plain, too_large, span));
                } else {
                    if (h.bits & (h.bits - 1) != 0) return self.no("unchecked shift of an odd-width integer");
                    self.a.alu_ri(.and_, .q, .rax, (h.bits - 1) as i32);
                }
                const kind: u32 = if (x.op == .shl) 0 else if (h.signed) 2 else 1;
                self.wide_call("bs_wide_shift", dst, x.lhs, .amount, h, kind);
                self.huge_top(dst, h, null);
            },
            else => return self.no_op(x.name()),
        }
    }

    // 调 bs_wide_*(dst, a, b 的地址或者移位量（在 rax 里）, shape)：shape 见 soft_int_abi
    fn wide_call(self: *Sel, name: []const u8, dst: Mem, a: ir.Id, b: WideArg, h: Huge, option: u32) void {
        const regs: []const Reg = if (self.env.windows) &win_args else &sysv_args;
        switch (b) {
            .addr => |id| self.a.lea(regs[2], self.storage(id)),
            .amount => self.a.mov_rr(.q, regs[2], .rax),
        }
        self.a.lea(regs[0], dst);
        self.a.lea(regs[1], self.storage(a));
        const shape = h.limbs | (if (h.signed) 0x100 else 0) | (option << 9);
        self.a.mov_ri(.d, regs[3], shape as i64);
        self.a.call(self.env.module.symbol(name));
    }

    fn unary_huge(self: *Sel, id: ir.Id, x: ir.Unary, h: Huge, span: Span) !void {
        const src = self.storage(x.operand);
        const dst = self.storage(id);
        switch (x.op) {
            .bnot => {
                for i in [0..h.limbs) {
                    self.a.load(.q, .rax, self.limb(src, i as u32));
                    self.a.unary(.not, .q, .{ .reg = 0 });
                    self.a.store(.q, self.limb(dst, i as u32), .rax);
                }
                self.huge_top(dst, h, null); // 无符号的：高出 bits 的位翻成了 1
            },
            .neg, .neg_wrap => { // ~x + 1，进位逐段传（not 不动标志位）
                for i in [0..h.limbs) {
                    self.a.load(.q, .rax, self.limb(src, i as u32));
                    self.a.unary(.not, .q, .{ .reg = 0 });
                    self.a.alu_ri(if (i == 0) .add else .adc, .q, .rax, if (i == 0) 1 else 0);
                    self.a.store(.q, self.limb(dst, i as u32), .rax);
                }
                // 有符号的最小值取负溢出；无符号的只有 0 能取负（0 取负时最后一段有进位出来）
                const over: ?Label = if (x.op == .neg and self.env.checks) self.panic_label(.plain, "integer overflow", span) else null;
                if (over) |l| if (h.bits % 64 == 0) self.a.jcc(if (h.signed) .o else .ae, l);
                self.huge_top(dst, h, over);
            },
            else => return self.no_op(#tag_name(x.op)),
        }
    }

    // == / != 看逐段异或以后都是 0；< 是逐段带借位减以后的标志（同 128 位的）
    fn compare_huge(self: *Sel, id: ir.Id, x: ir.Compare, h: Huge) !void {
        if (self.huge(x.rhs) == null) return self.no("operand kind");
        var lhs = self.storage(x.lhs);
        var rhs = self.storage(x.rhs);
        var cc: Cond = .e;
        switch (x.op) {
            .eq, .ne => {
                self.a.alu_rr(.xor, .d, .rdx, .rdx);
                for i in [0..h.limbs) {
                    self.a.load(.q, .rax, self.limb(lhs, i as u32));
                    self.a.alu_rm(.xor, .q, .rax, self.limb(rhs, i as u32));
                    self.a.alu_rr(.or_, .q, .rdx, .rax);
                }
                cc = if (x.op == .eq) .e else .ne;
            },
            .lt, .gt, .le, .ge => {
                if (x.op == .gt or x.op == .le) {
                    const t = lhs;
                    lhs = rhs;
                    rhs = t;
                }
                const less = x.op == .lt or x.op == .gt;
                cc = if (less) (if (h.signed) .l else .b) else (if (h.signed) .ge else .ae);
                for i in [0..h.limbs) {
                    self.a.load(.q, .rax, self.limb(lhs, i as u32));
                    self.a.alu_rm(if (i == 0) .cmp else .sbb, .q, .rax, self.limb(rhs, i as u32));
                }
            },
            else => return self.no_op(#tag_name(x.op)),
        }
        self.a.setcc(cc, .rax);
        self.a.movzx(.d, .b, .rax, .{ .reg = 0 });
        self.put(id, .rax);
    }

    // 有一边比 128 位宽的整数转换：低处照抄、不够的按源的符号补；checked 的看转完再扩回共同的宽度和原值一样、符号对得上（同 ops.resize）
    fn resize_huge(self: *Sel, id: ir.Id, from: ir.Id, checked: bool, span: Span) !void {
        const to = self.int_shape(id) ?? return self.no("operand kind");
        const src = self.int_shape(from) ?? return self.no("operand kind");
        if (to.limbs > 16 or src.limbs > 16) return self.no("integer wider than 1024 bits");
        // 结果
        if (self.huge(id)) |h| {
            for i in [0..h.limbs) {
                try self.get_limb(.rax, from, i as u32);
                self.a.store(.q, self.limb(self.storage(id), i as u32), .rax);
            }
            self.huge_top(self.storage(id), h, null);
        } else if (self.wide(id) != null) {
            try self.get_limb(.rax, from, 0);
            self.put_cell(id, 0, .rax);
            try self.get_limb(.rax, from, 1);
            self.put_cell(id, 1, .rax);
        } else {
            try self.get_limb(.rax, from, 0);
            self.extend(.rax, to.bits, to.signed);
            self.put(id, .rax);
        }
        if (!(checked and self.env.checks)) return;
        const bad = self.panic_label(.plain, "integer cast doesn't fit", span);
        for i in [0..#max(to.limbs, src.limbs)) {
            try self.get_limb(.rax, from, i as u32);
            try self.get_limb(.rcx, id, i as u32);
            self.a.alu_rr(.cmp, .q, .rax, .rcx);
            self.a.jcc(.ne, bad);
        }
        // 变宽、一样宽时还要看符号（同 ops.resize）：有符号转无符号的源不能是负数，一样宽的无符号转有符号的结果不能是负数。
        // 变窄的只看上面截完扩回来是不是原样（(0 -% t) as i64 这种回绕出来的负数照样收）
        if (to.bits >= src.bits and src.signed != to.signed) {
            if (src.signed) {
                try self.get_limb(.rax, from, src.limbs - 1);
            } else if (to.bits == src.bits) {
                try self.get_limb(.rax, id, to.limbs - 1);
            } else return;
            self.a.test_rr(.q, .rax, .rax);
            self.a.jcc(.s, bad);
        }
    }

    // 整数值的样子（段数按 64 位一段）
    fn int_shape(self: *Sel, id: ir.Id) ?Huge {
        if (self.huge(id)) |h| return h;
        if (self.wide(id)) |signed| return .{ .bits = 128, .signed, .limbs = 2 };
        const k = self.int_of(id) catch return null;
        return .{ .bits = k.bits, .signed = k.signed, .limbs = 1 };
    }

    // 原子操作（同 intrinsics.emit_atomic，照 LLVM 在 x86_64 上的映射）：对齐的读写本身是原子的，
    // seq_cst 的写用 xchg、seq_cst 的栅栏用 mfence；加减用 lock xadd，交换用 xchg，别的读改写和 cmpxchg 用 lock cmpxchg（读改写是循环）
    fn atomic(self: *Sel, id: ir.Id, x: ir.Atomic) !void {
        switch (x.op) {
            .fence => |o| {
                if (o == .seq_cst) self.a.mfence();
                return;
            },
            .spin_hint => {
                self.a.pause();
                return;
            },
            else => {},
        }
        const t = self.f.values.items[x.args[0]].ty.data.pointer.elem;
        const size = self.size_of(t);
        if (size != 1 and size != 2 and size != 4 and size != 8) return self.no("atomic size");
        if (self.align_of(t) < size) return self.no("under-aligned atomic");
        const k = switch (try self.kind_of(t)) {
            .int => |k| k,
            else => return self.no("atomic of a non-integer"),
        };
        const w: Width = switch (size) {
            1 => .b,
            2 => .w,
            4 => .d,
            else => .q,
        };
        const m = Mem.at(.rdx, 0);
        self.get(.rdx, x.args[0]);
        switch (x.op) {
            .load => {
                try self.load_int(.rax, t, k, m);
                self.put(id, .rax);
            },
            .store => |o| {
                self.get(.rax, x.args[1]);
                if (o == .seq_cst) self.a.xchg(w, m, .rax) else try self.store_int(m, t, .rax);
            },
            .rmw => |r| {
                self.get(.rcx, x.args[1]);
                switch (r.op) {
                    .add, .sub => {
                        self.a.mov_rr(.q, .rax, .rcx);
                        if (r.op == .sub) self.a.unary(.neg, .q, .{ .reg = 0 });
                        self.a.lock_xadd(w, m, .rax);
                    },
                    .xchg => {
                        self.a.mov_rr(.q, .rax, .rcx);
                        self.a.xchg(w, m, .rax);
                    },
                    else => {
                        if (t.data == .bool_ and r.op == .nand) return self.no("atomic nand of a bool");
                        // rax = 旧值（扩展好的）；r8 = 新值；不相等时 rax 拿到内存里现在的值，扩展以后再来
                        try self.load_int(.rax, t, k, m);
                        const again = self.a.label();
                        const done = self.a.label();
                        self.a.bind(again);
                        self.a.mov_rr(.q, .r8, .rax);
                        switch (r.op) {
                            .and_ => self.a.alu_rr(.and_, .q, .r8, .rcx),
                            .or_ => self.a.alu_rr(.or_, .q, .r8, .rcx),
                            .xor => self.a.alu_rr(.xor, .q, .r8, .rcx),
                            .nand => {
                                self.a.alu_rr(.and_, .q, .r8, .rcx);
                                self.a.unary(.not, .q, .{ .reg = 8 });
                            },
                            .min, .max => {
                                self.a.alu_rr(.cmp, .q, .rcx, .rax); // 两个都按自己的符号扩展到 64 位，按 64 位比
                                const take: Cond = if (r.op == .min) (if (k.signed) .l else .b) else (if (k.signed) .g else .a);
                                self.a.cmov(take, .q, .r8, .rcx);
                            },
                            else => unreachable,
                        }
                        self.a.lock_cmpxchg(w, m, .r8);
                        self.a.jcc(.e, done);
                        self.extend(.rax, k.bits, k.signed);
                        self.a.jmp(again);
                        self.a.bind(done);
                    },
                }
                self.extend(.rax, k.bits, k.signed);
                self.put(id, .rax);
            },
            .cmpxchg => { // 结果是可选值：失败时是内存里的旧值，成功时是空
                self.get(.rax, x.args[1]);
                self.get(.rcx, x.args[2]);
                self.a.lock_cmpxchg(w, m, .rcx);
                self.a.setcc(.ne, .r8);
                self.a.movzx(.d, .b, .r8, .{ .reg = 8 });
                self.extend(.rax, k.bits, k.signed);
                switch (self.kinds[id]) {
                    .int => { // ?*T：成功时是空指针
                        self.a.alu_rr(.xor, .d, .rcx, .rcx);
                        self.a.test_rr(.d, .r8, .r8);
                        self.a.cmov(.e, .q, .rax, .rcx);
                        self.put(id, .rax);
                    },
                    .pair => {
                        self.put_cell(id, 0, .rax);
                        self.put_cell(id, 1, .r8);
                    },
                    else => return self.no("cmpxchg result"),
                }
            },
            .fence, .spin_hint => unreachable,
        }
    }

    // 联合的载荷在哪：标签后面按变体里最严的对齐（同 emit.union_type）
    fn payload_at(self: *Sel, t: *Type) u32 {
        const ut = t.data.union_;
        var alignment: u32 = 1;
        for v in ut.variants.items {
            if (v.payload.data == .void_ or v.payload.data == .error_) continue;
            alignment = #max(alignment, self.align_of(v.payload));
        }
        return mem.align_forward(self.size_of(ut.tag.!), alignment) as u32;
    }

    // rdx 指着联合：标签不是第 index 个变体的就 panic（同 ops.variant_addr）
    fn check_variant(self: *Sel, t: *Type, index: u32, span: Span) !void {
        const tag_t = t.data.union_.tag.!;
        const k = try self.int_kind(tag_t);
        try self.load_int(.rax, tag_t, k, Mem.at(.rdx, 0));
        self.a.mov_ri(.q, .rcx, #bit_cast(i64, #trunc(u64, #bit_cast(u128, tag_t.data.enum_.members.items[index].value))));
        self.extend(.rcx, k.bits, k.signed);
        self.a.alu_rr(.cmp, .q, .rax, .rcx);
        self.a.jcc(.ne, self.panic_label(.plain, "read a union variant that isn't the active one", span));
    }

    // 下标检查：r 里的下标 >= len 时 bs_panic_index(i, len)
    fn bounds(self: *Sel, r: Reg, len: u64, span: Span) void {
        self.a.mov_ri(.q, .r11, len as i64);
        self.a.alu_rr(.cmp, .q, r, .r11);
        const ok = self.a.label();
        self.a.jcc(.b, ok);
        self.a.mov_rr(.q, .r10, r);
        self.a.jmp(self.panic_label(.index, "", span));
        self.a.bind(ok);
    }

    // 值（id 的）写到内存 m（类型 t 的布局）；读出来放进 id 的槽
    fn store_into(self: *Sel, m: Mem, t: *Type, src: ir.Id) !void {
        try self.store_value(m, t, src);
    }

    fn load_from(self: *Sel, id: ir.Id, t: *Type, m: Mem) !void {
        try self.load_value(id, t, m);
    }

    fn load_value(self: *Sel, id: ir.Id, t: *Type, m: Mem) !void {
        switch (self.kinds[id]) {
            .agg => |g| {
                self.copy_bytes(self.storage(id), m, g.size);
                self.canon(id);
            },
            .float => |fl| {
                self.a.load(if (fl.double) .q else .d, .rax, m);
                self.put(id, .rax);
            },
            .int => |k| {
                try self.load_int(.rax, t, k, m);
                self.put(id, .rax);
            },
            .pair => |p| {
                const parts = try self.pair_parts(t, p);
                try self.load_int(.rax, parts.a_ty, p.a, m);
                self.put_cell(id, 0, .rax);
                try self.load_int(.rax, parts.b_ty, p.b, .{ .base = m.base, .disp = m.disp + parts.b_at });
                self.put_cell(id, 1, .rax);
            },
            else => return self.no("load of an aggregate"),
        }
    }

    fn store_value(self: *Sel, m: Mem, t: *Type, src: ir.Id) !void {
        switch (self.kinds[src]) {
            .agg => |g| self.copy_bytes(m, self.storage(src), g.size),
            .float => |fl| {
                self.get(.rax, src);
                self.a.store(if (fl.double) .q else .d, m, .rax);
            },
            .int => {
                self.get(.rax, src);
                try self.store_int(m, t, .rax);
            },
            .pair => |p| {
                const parts = try self.pair_parts(t, p);
                self.get_cell(.rax, src, 0);
                try self.store_int(m, parts.a_ty, .rax);
                self.get_cell(.rax, src, 1);
                try self.store_int(.{ .base = m.base, .disp = m.disp + parts.b_at }, parts.b_ty, .rax);
            },
            else => return self.no("store of an aggregate"),
        }
    }

    // 成对的类型的两个分量：切片、接口、Fn 是两个指针宽的；可选值是 { T, i8 }、错误联合是 { T, u16 }
    fn pair_parts(self: *Sel, t: *Type, p: Pair) !Parts {
        switch (t.data) {
            .slice, .interface_, .closure, .int, .enum_ => return .{ .a_ty = self.usize_t(t), .b_ty = self.usize_t(t), .b_at = 8 }, // 128 位整数：低 64 位在前
            .optional => {
                const at = self.size_of(p.a_ty);
                return .{ .a_ty = p.a_ty, .b_ty = self.bool_t(t), .b_at = at as i32 };
            },
            .error_union => {
                const at = mem.align_forward(self.size_of(p.a_ty), 2) as u32;
                return .{ .a_ty = p.a_ty, .b_ty = self.u16_t(t), .b_at = at as i32 };
            },
            else => return self.no("pair layout"),
        }
    }

    // 布局要的几个基本类型：从这个类型里找不到现成的对象，按大小造一个临时的（只用来查大小）
    fn usize_t(self: *Sel, t: *Type) *Type {
        _ = t;
        return self.basic(8);
    }

    fn bool_t(self: *Sel, t: *Type) *Type {
        _ = t;
        return self.basic(1);
    }

    fn u16_t(self: *Sel, t: *Type) *Type {
        _ = t;
        return self.basic(2);
    }

    fn basic(self: *Sel, bytes: u32) *Type {
        const t = mem.create(self.arena.allocator(), Type);
        t.* = .{ .data = .{ .int = .{ .bits = bytes * 8, .is_signed = false, .is_size = false } } };
        return t;
    }

    // 地址：基址（栈上的存储、全局变量、指针或切片的值）+ 下标 * 元素的大小 + 字段的偏移
    fn address(self: *Sel, id: ir.Id, loc: ir.Address, span: Span) !void {
        var elem: *Type = undefined;
        switch (loc.base) {
            .slot => |s| {
                elem = self.f.values.items[s].ty;
                self.a.lea(.rax, Mem.at(.rbp, self.slots[s]));
            },
            .global => |g| {
                elem = g.ty.!;
                const sym = self.env.module.symbol(self.env.global_name(self.env.ctx, g));
                if (g.is_threadlocal) {
                    if (self.env.windows) {
                        self.a.tls_windows(.rax, .r11, self.env.module.symbol("_tls_index"), sym);
                    } else { // 程序静态链接：local-exec（同 LLVM 的 PIE Level 2）
                        self.a.thread_pointer(.rax);
                        self.a.lea_tpoff(.rax, .rax, sym);
                    }
                } else self.a.lea(.rax, Mem.global(sym, 0));
            },
            .value => |b| {
                const t = self.f.values.items[b].ty;
                elem = ir.element(t) ?? return self.no("address base");
                if (t.data == .gpu_buffer) return self.no("gpu buffer");
                self.get_cell(.rax, b, 0);
                if (loc.index) |index| {
                    self.get(.rcx, index);
                    if (loc.checked and self.env.checks and t.data == .slice) {
                        self.get_cell(.rdx, b, 1);
                        self.a.alu_rr(.cmp, .q, .rcx, .rdx);
                        const ok = self.a.label();
                        self.a.jcc(.b, ok);
                        self.a.mov_rr(.q, .r10, .rcx);
                        self.a.mov_rr(.q, .r11, .rdx);
                        self.a.jmp(self.panic_label(.index, "", span));
                        self.a.bind(ok);
                    }
                    self.scale(.rcx, self.size_of(elem));
                    self.a.alu_rr(.add, .q, .rax, .rcx);
                }
            },
            .variant => |vb| { // 联合（的存储）里第 index 个变体的载荷：debug 档查它是不是现在的（同 ops.variant_addr）
                const t = self.f.values.items[vb.parent].ty;
                if (t.data != .union_) return self.no("variant base");
                elem = t.data.union_.variants.items[vb.index].payload;
                self.get(.rdx, vb.parent);
                if (loc.checked and self.env.checks) try self.check_variant(t, vb.index, span);
                self.a.lea(.rax, Mem.at(.rdx, self.payload_at(t) as i32));
            },
            .array => |b| { // 数组（的存储）里的第 i 个（同 ops.array_element：debug 档查下标）
                const t = self.f.values.items[b].ty;
                if (t.data != .array) return self.no("vector element address");
                elem = t.data.array.elem;
                const index = loc.index ?? return self.no("array base without index");
                self.get(.rax, b);
                self.get(.rcx, index);
                if (loc.checked and self.env.checks) self.bounds(.rcx, t.data.array.len, span);
                self.scale(.rcx, self.size_of(elem));
                self.a.alu_rr(.add, .q, .rax, .rcx);
            },
            .optional => |b| { // 可选值（的存储）里的载荷：checked 时两档都查有没有（同 ops.optional_addr）
                const t = self.f.values.items[b].ty;
                const payload = t.data.optional;
                if (payload.data == .pointer) return self.no("optional pointer base");
                elem = payload;
                self.get(.rax, b);
                if (loc.checked) {
                    self.a.movzx(.d, .b, .rcx, .{ .mem = Mem.at(.rax, self.size_of(payload) as i32) });
                    self.a.test_rr(.d, .rcx, .rcx);
                    self.a.jcc(.e, self.panic_label(.plain, "unwrapped an empty optional ('.!')", span));
                }
            },
            else => return self.no("address base"),
        }
        for n in loc.fields {
            if (elem.data != .struct_) return self.no("field of a non-struct");
            const s = elem.data.struct_;
            if (s.backing != null) return self.no("packed struct field");
            const off = types.field_offset(self.env.layout, s, n);
            if (off != 0) self.a.alu_ri(.add, .q, .rax, off as i32);
            elem = s.fields.items[n].ty;
        }
        self.put(id, .rax);
    }

    // a[lo..hi]：debug 档查 lo <= hi <= len（同 ops.slice_value，len 没有的只查 lo <= hi）
    fn slice(self: *Sel, id: ir.Id, s: ir.Slice, v: *const ir.Value) void {
        const base = s.base;
        const has_len = self.kinds[base] == .pair;
        const elem = v.ty.data.slice.elem;
        self.get(.r10, s.lo);
        if (s.hi) |hi| self.get(.r11, hi) else self.get_cell(.r11, base, 1);
        if (has_len) self.get_cell(.rax, base, 1) else self.a.mov_rr(.q, .rax, .r11);
        if (self.env.checks) {
            const bad = self.panic_label(.slice, "", v.span);
            self.a.alu_rr(.cmp, .q, .r10, .r11);
            self.a.jcc(.a, bad);
            if (has_len) {
                self.a.alu_rr(.cmp, .q, .r11, .rax);
                self.a.jcc(.a, bad);
            }
        }
        self.get_cell(.rax, base, 0);
        self.a.mov_rr(.q, .rcx, .r10);
        self.scale(.rcx, self.size_of(elem));
        self.a.alu_rr(.add, .q, .rax, .rcx);
        self.put_cell(id, 0, .rax);
        self.a.mov_rr(.q, .rax, .r11);
        self.a.alu_rr(.sub, .q, .rax, .r10);
        self.put_cell(id, 1, .rax);
    }

    // ------------------------------------------------------------ 算术

    fn resize(self: *Sel, id: ir.Id, from: ir.Id, checked: bool, span: Span) !void {
        if (self.huge(id) != null or self.huge(from) != null) return self.resize_huge(id, from, checked, span);
        if (self.wide(id) != null or self.wide(from) != null) return self.resize_wide(id, from, checked, span);
        const fk = try self.int_of(from);
        const tk = try self.int_of(id);
        self.get(.rax, from);
        if (checked and self.env.checks) {
            // 截断的看截完扩回来是不是原值；符号不同的看是不是负数（同 ops.resize）
            if (tk.bits < fk.bits) {
                self.check_fits(.rax, tk.bits, tk.signed, "integer cast doesn't fit", span);
            } else if (fk.signed and !tk.signed) {
                self.a.test_rr(.q, .rax, .rax);
                self.a.jcc(.s, self.panic_label(.plain, "integer cast doesn't fit", span));
            } else if (!fk.signed and tk.signed and tk.bits == fk.bits) {
                self.check_fits(.rax, tk.bits, true, "integer cast doesn't fit", span);
            }
        }
        self.extend(.rax, tk.bits, tk.signed);
        self.put(id, .rax);
    }

    fn binary(self: *Sel, id: ir.Id, x: ir.Binary, span: Span) !void {
        if (x.checked) return self.checked_op(id, x, span);
        if (self.huge(id)) |h| {
            const checked = self.env.checks and (x.op == .add or x.op == .sub or x.op == .mul);
            const over: ?Label = if (checked) self.panic_label(.plain, "integer overflow", span) else null;
            return self.binary_huge(self.storage(id), x, h, over, span);
        }
        if (self.wide(id)) |signed| return self.binary_wide(id, x, signed, span);
        const v = &self.f.values.items[id];
        if (self.kinds[id] == .float) { // 浮点只有加减乘除（同 ops.binop）
            const d = self.kinds[id].float.double;
            const op: Asm.Fop = switch (x.op) {
                .add => .add,
                .sub => .sub,
                .mul => .mul,
                .div => .div,
                else => return self.no_op(x.name()),
            };
            self.a.fload(d, .xmm0, self.cell(x.lhs, 0));
            self.a.fload(d, .xmm1, self.cell(x.rhs, 0));
            self.a.farith(op, d, .xmm0, .xmm1);
            self.a.fstore(d, self.cell(id, 0), .xmm0);
            return;
        }
        if (v.ty.data == .pointer) { // [*]T 的加减按元素偏移
            self.get(.rax, x.lhs);
            self.get(.rcx, x.rhs);
            self.scale(.rcx, self.size_of(v.ty.data.pointer.elem));
            self.a.alu_rr(if (x.op == .sub) .sub else .add, .q, .rax, .rcx);
            self.put(id, .rax);
            return;
        }
        const k = try self.int_of(id);
        const checks = self.env.checks;
        self.get(.rax, x.lhs);
        self.get(.rcx, x.rhs);
        switch (x.op) {
            .add, .sub, .add_wrap, .sub_wrap => {
                const sub = x.op == .sub or x.op == .sub_wrap;
                self.a.alu_rr(if (sub) .sub else .add, .q, .rax, .rcx);
                const plain = x.op == .add or x.op == .sub;
                if (plain and checks) {
                    if (k.bits == 64) {
                        self.a.jcc(if (k.signed) .o else .b, self.panic_label(.plain, "integer overflow", span));
                    } else {
                        self.check_fits(.rax, k.bits, k.signed, "integer overflow", span);
                    }
                }
                self.extend(.rax, k.bits, k.signed);
            },
            .mul, .mul_wrap => {
                const plain = x.op == .mul;
                if (plain and checks and k.bits > 32) {
                    // 64 位以内放不下乘积：一操作数的乘法得出 rdx:rax，OF 表示高半不是低半的扩展
                    if (k.signed) self.a.unary(.imul, .q, .{ .reg = 1 }) else self.a.unary(.mul, .q, .{ .reg = 1 });
                    self.a.jcc(.o, self.panic_label(.plain, "integer overflow", span));
                    if (k.bits < 64) self.check_fits(.rax, k.bits, k.signed, "integer overflow", span);
                } else {
                    self.a.imul_rr(.q, .rax, .rcx);
                    if (plain and checks) self.check_fits(.rax, k.bits, k.signed, "integer overflow", span);
                }
                self.extend(.rax, k.bits, k.signed);
            },
            .div, .rem => {
                // 除以 0 所有档都查；有符号的 x / -1 按回绕（商是 -x、余数 0），不让 idiv 出异常（同 ops.binop）
                self.a.test_rr(.q, .rcx, .rcx);
                self.a.jcc(.e, self.panic_label(.plain, "division by zero", span));
                if (k.signed) {
                    const normal = self.a.label();
                    const done = self.a.label();
                    self.a.alu_ri(.cmp, .q, .rcx, -1);
                    self.a.jcc(.ne, normal);
                    if (x.op == .div) self.a.unary(.neg, .q, .{ .reg = 0 }) else self.a.alu_rr(.xor, .d, .rax, .rax);
                    self.a.jmp(done);
                    self.a.bind(normal);
                    self.a.sign_extend_rdx(.q);
                    self.a.unary(.idiv, .q, .{ .reg = 1 });
                    if (x.op == .rem) self.a.mov_rr(.q, .rax, .rdx);
                    self.a.bind(done);
                } else {
                    self.a.alu_rr(.xor, .d, .rdx, .rdx);
                    self.a.unary(.div, .q, .{ .reg = 1 });
                    if (x.op == .rem) self.a.mov_rr(.q, .rax, .rdx);
                }
                self.extend(.rax, k.bits, k.signed);
            },
            .add_sat, .sub_sat => self.saturate(x.op == .sub_sat, k), // +| -|：越界的取类型的最大 / 最小值（同 llvm.[su]{add,sub}.sat）
            .mul_sat => try self.mul_saturate(k), // *|
            .band => self.a.alu_rr(.and_, .q, .rax, .rcx),
            .bor => self.a.alu_rr(.or_, .q, .rax, .rcx),
            .bxor => self.a.alu_rr(.xor, .q, .rax, .rcx),
            .shl, .shr => {
                // 移位量按无符号看：debug 档 >= 位数 panic，不然按位数取模（同 ops.binop）
                if (checks) {
                    self.a.mov_ri(.q, .r11, k.bits as i64);
                    self.a.alu_rr(.cmp, .q, .rcx, .r11);
                    self.a.jcc(.ae, self.panic_label(.plain, "shift amount is too large", span));
                } else if (k.bits & (k.bits - 1) == 0) {
                    self.a.alu_ri(.and_, .q, .rcx, (k.bits - 1) as i32);
                } else {
                    self.a.mov_rr(.q, .r11, .rax);
                    self.a.mov_rr(.q, .rax, .rcx);
                    self.a.alu_rr(.xor, .d, .rdx, .rdx);
                    self.a.mov_ri(.q, .rcx, k.bits as i64);
                    self.a.unary(.div, .q, .{ .reg = 1 });
                    self.a.mov_rr(.q, .rcx, .rdx);
                    self.a.mov_rr(.q, .rax, .r11);
                }
                if (x.op == .shl) {
                    self.a.shift_cl(.shl, .q, .rax);
                    self.extend(.rax, k.bits, k.signed);
                } else {
                    self.a.shift_cl(if (k.signed) .sar else .shr, .q, .rax);
                }
            },
            else => return self.no_op(x.name()),
        }
        self.put(id, .rax);
    }

    // 整数转枚举（as 写的，debug 档查）：得是枚举的一个成员（同 ops.enum_cast）
    fn check_enum(self: *Sel, x: ir.Id, to: *Type, span: Span) !void {
        const src = self.f.values.items[x].ty;
        const repr = types.int_repr(src) ?? return self.no("enum cast source");
        _ = try self.int_of(x);
        const ok = self.a.label();
        self.get(.rax, x);
        for m in to.data.enum_.members.items {
            if (!types.fits(m.value, repr)) continue;
            self.a.mov_ri(.q, .rcx, #bit_cast(i64, #trunc(u64, #bit_cast(u128, m.value))));
            self.a.alu_rr(.cmp, .q, .rax, .rcx);
            self.a.jcc(.e, ok);
        }
        self.a.jmp(self.panic_label(.plain, "the integer is not a value of the enum ('as' to an enum)", span));
        self.a.bind(ok);
    }

    // rax * rcx 饱和到 k 的范围（同 llvm.[su]mul.fix.sat 的整数版）：32 位以内 64 位的积是准的，夹到范围里；64 位的看溢出标志
    fn mul_saturate(self: *Sel, k: Int) !void {
        if (k.bits <= 32) {
            self.a.imul_rr(.q, .rax, .rcx);
            self.clamp(k);
            return;
        }
        if (k.bits != 64) return self.no("saturating multiply width");
        if (k.signed) { // 溢出时按两边符号的异或：负的取最小值，正的取最大值
            self.a.mov_rr(.q, .r11, .rax);
            self.a.alu_rr(.xor, .q, .r11, .rcx);
            self.a.shift_ri(.sar, .q, .r11, 63);
            self.a.mov_ri(.q, .r10, #bit_cast(i64, 0x7fffffffffffffff as u64));
            self.a.alu_rr(.xor, .q, .r11, .r10);
            self.a.imul_rr(.q, .rax, .rcx);
            self.a.cmov(.o, .q, .rax, .r11);
        } else {
            self.a.unary(.mul, .q, .{ .reg = 1 });
            self.a.mov_ri(.q, .r11, -1);
            self.a.cmov(.o, .q, .rax, .r11);
        }
    }

    // rax 夹到 k 的范围（rax 是准的 64 位值）
    fn clamp(self: *Sel, k: Int) void {
        const lo: i64 = if (k.signed) -(1 as i64 << #trunc(u6, k.bits - 1)) else 0;
        const hi: i64 = if (k.signed) (1 as i64 << #trunc(u6, k.bits - 1)) - 1 else (1 as i64 << #trunc(u6, k.bits)) - 1;
        self.a.mov_ri(.q, .r11, hi);
        self.a.alu_rr(.cmp, .q, .rax, .r11);
        self.a.cmov(.g, .q, .rax, .r11);
        self.a.mov_ri(.q, .r11, lo);
        self.a.alu_rr(.cmp, .q, .rax, .r11);
        self.a.cmov(.l, .q, .rax, .r11);
    }

    // rax ± rcx 饱和到 k 的范围（两边都已按自己的符号扩展到 64 位）
    fn saturate(self: *Sel, sub: bool, k: Int) void {
        if (k.bits < 64) { // 64 位里算得准：和或差再夹到 [最小, 最大]
            self.a.alu_rr(if (sub) .sub else .add, .q, .rax, .rcx);
            self.clamp(k);
            return;
        }
        if (k.signed) { // 溢出时和左边同号的那一端：左边负是最小值，不然最大值
            self.a.mov_rr(.q, .r11, .rax);
            self.a.shift_ri(.sar, .q, .r11, 63);
            self.a.mov_ri(.q, .r10, #bit_cast(i64, 0x7fffffffffffffff as u64));
            self.a.alu_rr(.xor, .q, .r11, .r10);
            self.a.alu_rr(if (sub) .sub else .add, .q, .rax, .rcx);
            self.a.cmov(.o, .q, .rax, .r11);
        } else {
            self.a.mov_ri(.q, .r11, if (sub) 0 else -1);
            self.a.alu_rr(if (sub) .sub else .add, .q, .rax, .rcx);
            self.a.cmov(.b, .q, .rax, .r11);
        }
    }

    // #checked_add / sub / mul：装得下是 some(结果)，溢出是 null（载荷清零）
    fn checked_op(self: *Sel, id: ir.Id, x: ir.Binary, span: Span) !void {
        const payload = self.f.values.items[id].ty.data.optional;
        if (self.huge_of(payload)) |h| { // #checked_add 这些：结果是可选值（载荷在前、有没有的标志在载荷后面）
            const over = self.a.label();
            const done = self.a.label();
            try self.binary_huge(self.storage(id), x, h, over, span);
            self.a.store_imm(.b, self.at(self.storage(id), self.size_of(payload)), 1);
            self.a.jmp(done);
            self.a.bind(over);
            self.zero_bytes(self.storage(id), self.kinds[id].agg.size);
            self.a.bind(done);
            return;
        }
        if (self.kinds[id] != .pair) return self.no("checked builtin kind");
        const k = self.kinds[id].pair.a;
        const over = self.a.label();
        const done = self.a.label();
        self.get(.rax, x.lhs);
        self.get(.rcx, x.rhs);
        switch (x.op) {
            .add, .sub => {
                self.a.alu_rr(if (x.op == .sub) .sub else .add, .q, .rax, .rcx);
                if (k.bits == 64) self.a.jcc(if (k.signed) .o else .b, over) else self.fits_or(.rax, k.bits, k.signed, over);
            },
            .mul => {
                if (k.bits > 32) {
                    if (k.signed) self.a.unary(.imul, .q, .{ .reg = 1 }) else self.a.unary(.mul, .q, .{ .reg = 1 });
                    self.a.jcc(.o, over);
                } else self.a.imul_rr(.q, .rax, .rcx);
                if (k.bits < 64) self.fits_or(.rax, k.bits, k.signed, over);
            },
            else => return self.no_op(x.name()),
        }
        self.extend(.rax, k.bits, k.signed);
        self.put_cell(id, 0, .rax);
        self.a.mov_ri(.d, .rax, 1);
        self.put_cell(id, 1, .rax);
        self.a.jmp(done);
        self.a.bind(over);
        self.a.alu_rr(.xor, .d, .rax, .rax);
        self.put_cell(id, 0, .rax);
        self.put_cell(id, 1, .rax);
        self.a.bind(done);
    }

    // r 装不下 bits 位时跳到 l
    fn fits_or(self: *Sel, r: Reg, bits: u32, signed: bool, l: Label) void {
        self.a.mov_rr(.q, .r11, r);
        self.extend(.r11, bits, signed);
        self.a.alu_rr(.cmp, .q, .r11, r);
        self.a.jcc(.ne, l);
    }

    fn unary(self: *Sel, id: ir.Id, x: ir.Unary, span: Span) !void {
        if (self.huge(id)) |h| return self.unary_huge(id, x, h, span);
        if (self.kinds[id] == .float) { // 取负：翻符号位（0 变 -0，同 fneg）
            if (x.op != .neg and x.op != .neg_wrap) return self.no("float unary");
            self.get(.rax, x.operand);
            self.flip_sign(self.kinds[id].float.double);
            self.put(id, .rax);
            return;
        }
        if (self.wide(id)) |signed| return self.unary_wide(id, x, signed, span);
        const k = try self.int_of(id);
        self.get(.rax, x.operand);
        switch (x.op) {
            .not => self.a.alu_ri(.xor, .q, .rax, 1), // bool
            .bnot => {
                self.a.unary(.not, .q, .{ .reg = 0 });
                self.extend(.rax, k.bits, k.signed);
            },
            .neg, .neg_wrap => {
                self.a.unary(.neg, .q, .{ .reg = 0 });
                if (x.op == .neg and self.env.checks) {
                    if (k.bits == 64) self.a.jcc(.o, self.panic_label(.plain, "integer overflow", span)) else self.check_fits(.rax, k.bits, k.signed, "integer overflow", span);
                }
                self.extend(.rax, k.bits, k.signed);
            },
        }
        self.put(id, .rax);
    }

    fn compare(self: *Sel, id: ir.Id, x: ir.Compare) !void {
        if (self.huge(x.lhs)) |h| return self.compare_huge(id, x, h);
        if (self.wide(x.lhs)) |signed| return self.compare_wide(id, x, signed);
        if (self.kinds[x.lhs] == .pair and self.f.values.items[x.lhs].ty.data == .slice) { // []const u8 的 == / !=：长度一样再按字节比（同 ops.str_equal）
            if (x.op != .eq and x.op != .ne) return self.no("slice ordering");
            const done = self.a.label();
            self.get_cell(.rax, x.lhs, 1);
            self.get_cell(.rcx, x.rhs, 1);
            self.a.alu_rr(.cmp, .q, .rax, .rcx);
            self.a.mov_ri(.d, .rax, 0);
            self.a.jcc(.ne, done);
            const regs: []const Reg = if (self.env.windows) &win_args else &sysv_args;
            self.get_cell(regs[0], x.lhs, 0);
            self.get_cell(regs[1], x.rhs, 0);
            self.get_cell(regs[2], x.lhs, 1);
            self.a.call(self.env.module.symbol("memcmp"));
            self.a.test_rr(.d, .rax, .rax);
            self.a.setcc(.e, .rax);
            self.a.movzx(.d, .b, .rax, .{ .reg = 0 });
            self.a.bind(done);
            if (x.op == .ne) self.a.alu_ri(.xor, .d, .rax, 1);
            self.put(id, .rax);
            return;
        }
        if (self.kinds[x.lhs] == .float) {
            self.float_compare(x, self.kinds[x.lhs].float.double);
            self.put(id, .rax);
            return;
        }
        const k = try self.int_of(x.lhs);
        self.get(.rax, x.lhs);
        self.get(.rcx, x.rhs);
        self.a.alu_rr(.cmp, .q, .rax, .rcx);
        const c: Cond = switch (x.op) {
            .eq => .e,
            .ne => .ne,
            .lt => if (k.signed) .l else .b,
            .le => if (k.signed) .le else .be,
            .gt => if (k.signed) .g else .a,
            .ge => if (k.signed) .ge else .ae,
        };
        self.a.setcc(c, .rax);
        self.a.movzx(.d, .b, .rax, .{ .reg = 0 });
        self.put(id, .rax);
    }

    // ------------------------------------------------------------ 调用

    // 实参的格按约定放寄存器、多的放栈底的出参区（先放栈上的：用 rax 中转，参数寄存器里不放别的）
    // sret：结果的存储（返回聚合时）；context：接口的接收者 / Fn 的环境（同 bir.native_call：sret、上下文、实参）。
    // 聚合的实参先各拷一份进副本区，传副本的地址
    // 返回用了几个 xmm 寄存器（SysV 的变参调用放进 al）
    fn pass_args(self: *Sel, c: ir.Call, sret: ?ir.Id, context: ?Place) !usize {
        var cur = ArgCursor{ .windows = self.env.windows };
        var places = self.arena.list(Place);
        if (sret) |r| places.push(.{ .id = r, .cell = 0, .at = cur.next() }); // 结果的存储的地址（get_cell 给 lea）
        if (context) |ctx| places.push(.{ .id = ctx.id, .cell = ctx.cell, .at = cur.next() });
        var copy_at = self.copies;
        for arg in c.args {
            const k = self.kinds[arg];
            if (k == .frame) return self.no("aggregate argument");
            if (k == .float) {
                places.push(.{ .id = arg, .cell = 0, .at = cur.next_float() });
                continue;
            }
            if (k == .agg) {
                self.copy_bytes(Mem.at(.rbp, copy_at), self.storage(arg), k.agg.size);
                places.push(.{ .id = arg, .cell = 0, .at = cur.next(), .copy = copy_at });
                copy_at += bytes(k) as i32;
                continue;
            }
            if (self.wide(arg) != null and !cur.two_left()) return self.no("128-bit argument on the stack");
            for i in [0..cells(k)) {
                const float = i == 0 and k == .pair and k.pair.fa != null;
                places.push(.{ .id = arg, .cell = i as u32, .at = if (float) cur.next_float() else cur.next() });
            }
        }
        const shadow: i32 = if (self.env.windows) 32 else 0;
        for p in places.items() {
            if (p.at == .stack) {
                self.place(.rax, p);
                self.a.store(.q, Mem.at(.rsp, shadow + (p.at.stack * 8) as i32), .rax);
            }
        }
        for p in places.items() {
            if (p.at == .reg) self.place(p.at.reg, p);
            if (p.at == .xmm) self.a.fload(true, p.at.xmm, self.cell(p.id, p.cell));
        }
        return #min(cur.used_xmm, 8);
    }

    fn place(self: *Sel, r: Reg, p: Place) void {
        if (p.copy) |at| self.a.lea(r, Mem.at(.rbp, at)) else self.get_cell(r, p.id, p.cell);
    }

    fn call(self: *Sel, id: ir.Id, x: ir.Call) !void {
        if (c_target(x)) return self.c_call(x, if (self.kinds[id] == .none) null else id);
        try self.emit_call(x, if (self.kinds[id] == .agg) id else null);
        switch (self.kinds[id]) {
            .none => {},
            .agg => self.canon(id), // 聚合的结果被调的直接写进了 id 的存储（sret）
            .int => |k| {
                self.extend(.rax, k.bits, k.signed);
                self.put(id, .rax);
            },
            .float => self.a.fstore(true, self.cell(id, 0), .xmm0),
            .pair => |p| { // { a, b } 在 rax、rdx（LLVM 把两个整数类的返回值放 rax、rdx 那一组）；浮点的载荷在 xmm0、另一格在 rax
                if (p.fa != null) {
                    self.a.fstore(true, self.cell(id, 0), .xmm0);
                    self.extend(.rax, p.b.bits, p.b.signed);
                    self.put_cell(id, 1, .rax);
                    return;
                }
                self.extend(.rax, p.a.bits, p.a.signed);
                self.put_cell(id, 0, .rax);
                self.extend(.rdx, p.b.bits, p.b.signed);
                self.put_cell(id, 1, .rdx);
            },
            .frame => return self.no("aggregate result"),
        }
    }

    // basalt 的约定（同 bir.native_call）。sret：结果是聚合时放结果的值（它的存储的地址当第一个参数）；call_exit 调的是 noreturn 的，没有结果
    fn emit_call(self: *Sel, x: ir.Call, sret: ?ir.Id) !void {
        const ft = x.sig.data.function;
        if (ft.ret.data != .void_ and ft.ret.data != .noreturn) {
            const rk = try self.kind_of(ft.ret);
            if (rk == .agg and sret == null) return self.no("aggregate result without storage");
        }
        switch (x.target) {
            .direct => |callee| {
                _ = try self.pass_args(x, sret, null);
                self.a.call(self.env.module.symbol(self.env.callee_name(self.env.ctx, callee)));
            },
            .indirect => return self.no("C call through the basalt convention"), // c_target 的走 c_call
            .method => |m| { // 接口：（上下文, 方法表），方法表里第 slot 个；上下文是第一个参数
                _ = try self.pass_args(x, sret, .{ .id = m.receiver, .cell = 0, .at = .{ .stack = 0 } });
                self.get_cell(.r11, m.receiver, 1);
                self.a.load(.q, .r11, Mem.at(.r11, (m.slot * 8) as i32));
                self.a.call_r(.r11);
            },
            .closure => |cb| { // Fn：（函数, 环境）；环境是第一个参数
                _ = try self.pass_args(x, sret, .{ .id = cb, .cell = 1, .at = .{ .stack = 0 } });
                self.get_cell(.r11, cb, 0);
                self.a.call_r(.r11);
            },
        }
    }

    // ------------------------------------------------------------ C 的调用约定：照 cconv 的分类放（同 LLVM 那边 bir.call 走的 cabi.c_call）。
    // 值按 C 的布局在内存里的样子（c_image）分段读进寄存器 / 压栈；按地址传的先拷一份进副本区；结果按段从 rax、rdx、xmm0、xmm1 写回去

    // 实参、结果在 C 里的样子：聚合是它的存储；一个格的标量是它的格（小端：低处就是值）；切片、接口、Fn 的两个格正好是 C 的 { 指针, 指针 }
    fn c_image(self: *Sel, id: ir.Id) !Mem {
        switch (self.kinds[id]) {
            .agg => return self.storage(id),
            .int, .float => return self.cell(id, 0),
            .pair => {
                const t = self.f.values.items[id].ty;
                if (t.data == .slice or t.data == .interface_ or t.data == .closure) return self.cell(id, 0);
                return self.no("C value of a pair kind");
            },
            else => return self.no("C value kind"),
        }
    }

    // 一个参数 / 返回值按 cabi 的分类拆成的几段（direct / extend 的；拆开传的记录一段一段的，别的就一段）
    fn c_parts(self: *Sel, a: cconv.Arg, out: *ArenaList(CPart)) !void {
        if (a.pad != null) return self.no("C argument padding");
        const c = a.coerce ?? return self.no("C argument without a type");
        switch (c) {
            .one => |p| out.push(try self.c_part(p, 0)),
            .record => |r| {
                if (r.packed) return self.no("packed C record");
                var off: u32 = 0;
                for p in r.parts {
                    if (cconv.is_padding(a.padded, p)) {
                        off += p.pad as u32;
                        continue;
                    }
                    var part = try self.c_part(p, 0);
                    off = mem.align_forward(off, part.align) as u32;
                    part.off = off;
                    out.push(part);
                    off += part.size;
                }
            },
            .array => return self.no("C array coercion"),
        }
    }

    fn c_part(self: *Sel, p: cconv.Part, off: u32) !CPart {
        switch (p) {
            .scalar => |s| switch (s) {
                .ptr => return .{ .off, .size = 8, .align = 8 },
                .int => |bits| {
                    if (bits > 64) return self.no("C integer wider than 64 bits");
                    const size = (bits + 7) / 8;
                    var al: u32 = 1;
                    while (al < size) al *= 2;
                    return .{ .off, .size, .align = al };
                },
                .float => |k| return self.c_float(k, off),
            },
            .value, .mem => |t| {
                if (t.data == .float) return self.c_float(t.data.float, off);
                if (cells(try self.kind_of(t)) != 1) return self.no("C value part kind");
                const size = self.size_of(t);
                return .{ .off, .size, .align = #max(self.align_of(t), 1) };
            },
            else => return self.no("C part kind"),
        }
    }

    fn c_float(self: *Sel, k: types.FloatKind, off: u32) !CPart {
        return switch (k) {
            .f32 => .{ .off, .size = 4, .align = 4, .float = false },
            .f64 => .{ .off, .size = 8, .align = 8, .float = true },
            else => self.no("C float kind"),
        };
    }

    // 帧里要留的（宽松的上界）：出参区，按地址传的副本和放结果的临时区
    fn c_needs(self: *Sel, c: ir.Call) CNeeds {
        const ft = c.sig.data.function;
        var stack: u32 = 8 * ((c.args.len as u32) + 1);
        var scratch: u32 = 0;
        for p in ft.params {
            const n = mem.align_forward(self.size_of(p), 16) as u32;
            stack += n;
            scratch += n;
        }
        if (ft.ret.data != .void_ and ft.ret.data != .noreturn) scratch += mem.align_forward(self.size_of(ft.ret), 16) as u32;
        return .{ .stack, .scratch };
    }

    fn c_call(self: *Sel, x: ir.Call, result: ?ir.Id) !void {
        const ft = x.sig.data.function;
        const l = cconv.classify_sig(&self.env.cconv, x.sig, x.variadic) ?? return self.no("C signature");
        var cur = ArgCursor{ .windows = self.env.windows };
        var items = self.arena.list(CItem);
        var scratch = self.copies; // 副本区：按地址传的参数的副本，再后面是放结果的临时区
        // 结果经 sret：聚合的直接写进它的存储，别的（切片这些）先写临时区再拷回去
        var ret_at: ?Mem = null;
        if (l.ret.kind == .indirect) {
            const r = result ?? return self.no("C result without a value");
            var dst = Mem.at(.rbp, scratch);
            if (self.kinds[r] == .agg) {
                dst = self.storage(r);
            } else {
                scratch += mem.align_forward(self.size_of(ft.ret), 16) as i32;
            }
            ret_at = dst;
            items.push(.{ .src = dst, .addr = true, .at = cur.next() });
        }
        var parts = self.arena.list(CPart);
        for arg, i in x.args, [0..) {
            if (i >= ft.params.len) { // 变参多给的：检查时按 C 的默认提升做好了，一个格的照常传（Win64 上浮点在整数寄存器里也放一份）
                const k = self.kinds[arg];
                if (k == .float) {
                    const at = cur.next_float();
                    const dup: ?Reg = if (self.env.windows and at == .xmm) win_args[at.xmm as usize] else null;
                    items.push(.{ .src = self.cell(arg, 0), .float = k.float.double, .at, .dup });
                } else if (cells(k) == 1) {
                    items.push(.{ .src = self.cell(arg, 0), .at = cur.next() });
                } else return self.no("variadic argument kind");
                continue;
            }
            const a = l.args[i];
            switch (a.kind) {
                .ignore => {},
                .indirect => {
                    const size = self.size_of(ft.params[i]);
                    const src = try self.c_image(arg);
                    if (a.byval) { // SysV：整个按值压栈（按它的对齐，至少 8）
                        const slot = cur.block(size, #max(a.align, 8));
                        items.push(.{ .src, .at = .{ .stack = slot }, .block = size });
                    } else { // Win64：调用方拷一份，传副本的地址
                        const copy = Mem.at(.rbp, scratch);
                        self.copy_bytes(copy, src, size);
                        scratch += mem.align_forward(size, 16) as i32;
                        items.push(.{ .src = copy, .addr = true, .at = cur.next() });
                    }
                },
                .direct, .extend => {
                    const src = try self.c_image(arg);
                    const whole = self.kinds[arg] == .int; // 一个格的整数：整格读（已按自己的符号扩展到 64 位，extend 的不用再扩）
                    parts.clear();
                    try self.c_parts(a, &parts);
                    for p in parts.items() {
                        const at = if (p.float != null) cur.next_float() else cur.next();
                        items.push(.{ .src = self.at(src, p.off), .size = if (whole) 8 else p.size, .float = p.float, .at });
                    }
                },
            }
        }
        // 先放栈上的（经 rax 中转；整块的拷，大的调 memcpy），再放寄存器：参数寄存器里不放别的
        const shadow: i32 = if (self.env.windows) 32 else 0;
        for it in items.items() {
            if (it.at != .stack) continue;
            const dst = Mem.at(.rsp, shadow + (it.at.stack * 8) as i32);
            if (it.block != 0) {
                self.copy_bytes(dst, it.src, it.block);
            } else if (it.addr) {
                self.a.lea(.rax, it.src);
                self.a.store(.q, dst, .rax);
            } else {
                self.load_bytes(.rax, it.src, it.size);
                self.a.store(.q, dst, .rax);
            }
        }
        for it in items.items() {
            switch (it.at) {
                .reg => |r| if (it.addr) self.a.lea(r, it.src) else self.load_bytes(r, it.src, it.size),
                .xmm => |xr| {
                    self.a.fload(it.float.!, xr, it.src);
                    if (it.dup) |r| self.a.load(.q, r, it.src);
                },
                .stack => {},
            }
        }
        if (x.variadic and !self.env.windows) self.a.mov_ri(.d, .rax, #min(cur.used_xmm, 8) as i64); // al：用了几个 xmm 寄存器
        switch (x.target) {
            .direct => |callee| self.a.call(self.env.module.symbol(self.env.callee_name(self.env.ctx, callee))),
            .indirect => |fp| {
                self.get(.r11, fp);
                self.a.call_r(.r11);
            },
            else => return self.no("C call target"),
        }
        const r = result ?? return;
        switch (l.ret.kind) {
            .ignore => {},
            .indirect => {
                if (self.kinds[r] == .agg) {
                    self.canon(r);
                } else {
                    self.copy_bytes(try self.c_image(r), ret_at.!, self.size_of(ft.ret));
                    self.c_normalize(r);
                }
            },
            .direct, .extend => {
                const dst = try self.c_image(r);
                parts.clear();
                try self.c_parts(l.ret, &parts);
                var ints: u32 = 0;
                var sse: u32 = 0;
                for p in parts.items() {
                    if (p.float) |d| {
                        self.a.fstore(d, self.at(dst, p.off), if (sse == 0) .xmm0 else .xmm1);
                        sse += 1;
                    } else {
                        const src: Reg = if (ints == 0) .rax else .rdx;
                        if (self.kinds[r] == .int) self.a.store(.q, dst, src) else self.store_bytes(self.at(dst, p.off), src, p.size);
                        ints += 1;
                    }
                }
                if (ints > 2 or sse > 2) return self.no("C result in more than two registers");
                self.c_normalize(r);
            },
        }
    }

    // C 写回来的整数：高处没有定义（返回 bool 只管 al），按值的类型规整
    fn c_normalize(self: *Sel, id: ir.Id) void {
        switch (self.kinds[id]) {
            .int => |k| {
                self.a.load(.q, .rax, self.cell(id, 0));
                self.extend(.rax, k.bits, k.signed);
                self.put(id, .rax);
            },
            .agg => self.canon(id),
            else => {},
        }
    }

    // 从 m 读 size 个字节（零扩展）进 r：1、2、4、8 一条指令，别的从高到低一个字节一个字节拼（经 r11）
    fn load_bytes(self: *Sel, r: Reg, m: Mem, size: u32) void {
        switch (size) {
            1 => self.a.movzx(.d, .b, r, .{ .mem = m }),
            2 => self.a.movzx(.d, .w, r, .{ .mem = m }),
            4 => self.a.load(.d, r, m),
            8 => self.a.load(.q, r, m),
            else => {
                self.a.alu_rr(.xor, .d, r, r);
                var i = size;
                while (i > 0) {
                    i -= 1;
                    self.a.shift_ri(.shl, .q, r, 8);
                    self.a.movzx(.d, .b, .r11, .{ .mem = self.at(m, i) });
                    self.a.alu_rr(.or_, .q, r, .r11);
                }
            },
        }
    }

    // r 的低 size 个字节写到 m（r 会被改掉）
    fn store_bytes(self: *Sel, m: Mem, r: Reg, size: u32) void {
        switch (size) {
            1 => self.a.store(.b, m, r),
            2 => self.a.store(.w, m, r),
            4 => self.a.store(.d, m, r),
            8 => self.a.store(.q, m, r),
            else => for i in [0..size) {
                self.a.store(.b, self.at(m, i as u32), r);
                self.a.shift_ri(.shr, .q, r, 8);
            },
        }
    }

    // #expect：调 bs_expect*(ok, error.expect_failed, 源码, [左边, 比较, 右边,] 文件, 行)，结果是错误编号（同 ops.emit_assertion）
    fn assertion(self: *Sel, id: ir.Id, ok: ir.Id, kind: hir.ExpectKind, text: []const u8, span: Span) !void {
        const m = self.env.module;
        const w = self.env.where (self.env.ctx, span);
        var args = self.arena.list(RtArg);
        args.push(.{ .cell = .{ .id = ok } });
        args.push(.{ .imm = self.env.error_code(self.env.ctx, "expect_failed") as i64 });
        args.push(.{ .addr = Mem.global(m.string(text), 0) });
        var name: []const u8 = "bs_expect";
        if (kind != .plain) {
            const cmp = self.f.values.items[ok].op.cmp;
            const op = Mem.global(m.string(switch (cmp.op) {
                .eq => "==",
                .ne => "!=",
                .lt => "<",
                .le => "<=",
                .gt => ">",
                .ge => ">=",
            }), 0);
            const l = cmp.lhs;
            const r = cmp.rhs;
            switch (kind) {
                .plain => {},
                .i64_, .u64_, .bool_, .ptr => {
                    _ = try self.int_of(l);
                    _ = try self.int_of(r);
                    name = switch (kind) {
                        .i64_ => "bs_expect_i64",
                        .u64_ => "bs_expect_u64",
                        .bool_ => "bs_expect_bool",
                        else => "bs_expect_ptr",
                    };
                    args.append_slice(&.{ .{ .cell = .{ .id = l } }, .{ .addr = op }, .{ .cell = .{ .id = r } } });
                },
                .f64_ => {
                    if (self.kinds[l] != .float or self.kinds[r] != .float) return self.no("float assertion kind");
                    name = "bs_expect_f64";
                    args.append_slice(&.{ .{ .double = l }, .{ .addr = op }, .{ .double = r } });
                },
                .str => {
                    if (self.kinds[l] != .pair or self.kinds[r] != .pair) return self.no("string assertion kind");
                    name = "bs_expect_str";
                    args.append_slice(&.{ .{ .cell = .{ .id = l } }, .{ .cell = .{ .id = l, .cell = 1 } }, .{ .addr = op }, .{ .cell = .{ .id = r } }, .{ .cell = .{ .id = r, .cell = 1 } } });
                },
                .error_ => {
                    name = "bs_expect_error_cmp";
                    args.append_slice(&.{ .{ .cell = .{ .id = l } }, .{ .addr = op }, .{ .cell = .{ .id = r } }, .{ .addr = self.error_cstrings() } });
                },
                .error_union => {
                    name = "bs_expect_error";
                    args.append_slice(&.{ .{ .cell = .{ .id = l } }, .{ .cell = .{ .id = r } }, .{ .addr = self.error_cstrings() } });
                },
            }
        }
        args.append_slice(&.{ .{ .addr = Mem.global(m.string(w.file), 0) }, .{ .imm = w.line as i64 } });
        self.rt_call(name, args.items());
        self.extend(.rax, 16, false);
        self.put(id, .rax);
    }

    fn error_cstrings(self: *Sel) Mem {
        return Mem.global(self.env.module.symbol(self.env.error_cstrings(self.env.ctx)), 0);
    }

    // 调运行时的函数（C 的约定，参数都是一个格的）：整数的格、浮点（按 double 传）、立即数、全局的地址；多的放栈上（先放，经 rax / xmm0）
    fn rt_call(self: *Sel, name: []const u8, args: []const RtArg) void {
        var cur = ArgCursor{ .windows = self.env.windows };
        var at = self.arena.list(At);
        for a in args { at.push(if (a == .double) cur.next_float() else cur.next()); }
        const shadow: i32 = if (self.env.windows) 32 else 0;
        for a, w in args, at.items() {
            if (w != .stack) continue;
            const dst = Mem.at(.rsp, shadow + (w.stack * 8) as i32);
            if (a is .double d) {
                self.load_double(.xmm0, d);
                self.a.fstore(true, dst, .xmm0);
            } else {
                self.rt_value(.rax, a);
                self.a.store(.q, dst, .rax);
            }
        }
        for a, w in args, at.items() {
            switch (w) {
                .reg => |r| self.rt_value(r, a),
                .xmm => |xr| self.load_double(xr, a.double),
                .stack => {},
            }
        }
        self.a.call(self.env.module.symbol(name));
    }

    fn rt_value(self: *Sel, r: Reg, a: RtArg) void {
        switch (a) {
            .cell => |c| self.get_cell(r, c.id, c.cell),
            .imm => |v| self.a.mov_ri(.q, r, v),
            .addr => |m| self.a.lea(r, m),
            .double => unreachable,
        }
    }

    // 浮点的值读进 xmm，f32 的转成 double
    fn load_double(self: *Sel, x: Xmm, id: ir.Id) void {
        const fl = self.kinds[id].float;
        self.a.fload(fl.double, x, self.cell(id, 0));
        if (!fl.double) self.a.float_resize(true, x, x);
    }

    // 错误返回追踪（debug 档）：bs_err_trace(begin, 文件, 行, 函数名)（同 bir.err_trace）
    fn trace(self: *Sel, begin: bool, span: Span) void {
        if (!self.env.checks) return;
        const w = self.env.where (self.env.ctx, span);
        const m = self.env.module;
        const regs: []const Reg = if (self.env.windows) &win_args else &sysv_args;
        self.a.mov_ri(.d, regs[0], if (begin) 1 else 0);
        self.a.lea(regs[1], Mem.global(m.string(w.file), 0));
        self.a.mov_ri(.d, regs[2], w.line as i64);
        self.a.lea(regs[3], Mem.global(m.string(self.src.display), 0));
        self.a.call(m.symbol("bs_err_trace"));
    }

    // 整数的 #ctz、#clz、#pop_count（结果 u32）、#min、#max、#abs、#rotl、#rotr、#byte_swap（同 intrinsics.emit_numeric）。
    // 操作数是规整过的 64 位值：有符号的负数高位是 1，算位数的先截到 bits 位
    fn numeric(self: *Sel, id: ir.Id, op: hir.Intr, args: []const ir.Id) !void {
        if (self.kinds[args[0]] == .float) return self.float_numeric(id, op, args);
        const k = try self.int_of(args[0]);
        const bits = k.bits;
        self.get(.rax, args[0]);
        switch (op) {
            .ctz, .clz, .pop_count => {
                if (k.signed) self.extend(.rax, bits, false); // 只看 bits 位
                switch (op) {
                    .ctz => { // 0 的是 bits
                        self.a.mov_ri(.q, .rcx, bits as i64);
                        self.a.bsf(.q, .rax, .rax);
                        self.a.cmov(.e, .q, .rax, .rcx);
                    },
                    .clz => { // bits - 1 - 最高位的位置；0 的是 bits
                        self.a.mov_ri(.q, .rcx, -1);
                        self.a.bsr(.q, .rax, .rax);
                        self.a.cmov(.e, .q, .rax, .rcx);
                        self.a.mov_ri(.q, .rcx, (bits as i64) - 1);
                        self.a.alu_rr(.sub, .q, .rcx, .rax);
                        self.a.mov_rr(.q, .rax, .rcx);
                    },
                    else => self.popcount(),
                }
            },
            .min, .max => {
                self.get(.rcx, args[1]);
                self.a.alu_rr(.cmp, .q, .rax, .rcx);
                const take_rcx: Cond = if (op == .min) (if (k.signed) .g else .a) else if (k.signed) .l else .b;
                self.a.cmov(take_rcx, .q, .rax, .rcx);
            },
            .abs => {
                if (k.signed) { // 最小值的绝对值回绕成它自己（规整时又扩回来）
                    self.a.mov_rr(.q, .rcx, .rax);
                    self.a.unary(.neg, .q, .{ .reg = 1 });
                    self.a.test_rr(.q, .rax, .rax);
                    self.a.cmov(.s, .q, .rax, .rcx);
                    self.extend(.rax, bits, true);
                }
            },
            .rotl, .rotr => {
                // 移位量按位数取模；8、16、32、64 位直接 rol / ror，别的宽度拼：(x << n) | (x >> (bits - n))
                if (k.signed) self.extend(.rax, bits, false);
                self.get(.rcx, args[1]);
                if (bits == 8 or bits == 16 or bits == 32 or bits == 64) {
                    self.a.shift_cl(if (op == .rotl) .rol else .ror, Width.of(bits / 8), .rax);
                } else {
                    self.a.mov_rr(.q, .r11, .rax);
                    self.a.mov_rr(.q, .rax, .rcx);
                    self.a.alu_rr(.xor, .d, .rdx, .rdx);
                    self.a.mov_ri(.q, .rcx, bits as i64);
                    self.a.unary(.div, .q, .{ .reg = 1 }); // rdx = n % bits
                    self.a.mov_rr(.q, .rax, .r11);
                    if (op == .rotr) { // 右转 n 就是左转 bits - n
                        self.a.mov_ri(.q, .rcx, bits as i64);
                        self.a.alu_rr(.sub, .q, .rcx, .rdx);
                        self.a.mov_rr(.q, .rdx, .rcx);
                        self.a.mov_ri(.q, .rcx, bits as i64);
                        self.a.alu_rr(.cmp, .q, .rdx, .rcx);
                        const keep = self.a.label();
                        self.a.jcc(.ne, keep);
                        self.a.alu_rr(.xor, .d, .rdx, .rdx);
                        self.a.bind(keep);
                    }
                    self.a.mov_rr(.q, .r10, .rax); // x
                    self.a.mov_rr(.q, .rcx, .rdx);
                    self.a.shift_cl(.shl, .q, .rax); // x << n
                    self.a.mov_ri(.q, .rcx, bits as i64);
                    self.a.alu_rr(.sub, .q, .rcx, .rdx); // bits - n（n 是 0 时右移 bits 位：x86 按 64 取模，bits < 64 时得 0）
                    self.a.shift_cl(.shr, .q, .r10);
                    self.a.alu_rr(.or_, .q, .rax, .r10);
                }
                self.extend(.rax, bits, k.signed);
            },
            .bit_reverse => { // 先按字节倒、再在字节里换：半字节、两位、一位（同 LLVM 展开 llvm.bitreverse），窄的再右移
                self.a.bswap(.q, .rax);
                for step in ([_]BitStep{ .{ .shift = 4, .mask = 0x0f0f0f0f0f0f0f0f }, .{ .shift = 2, .mask = 0x3333333333333333 }, .{ .shift = 1, .mask = 0x5555555555555555 } }) {
                    self.a.mov_ri(.q, .r11, #bit_cast(i64, step.mask));
                    self.a.mov_rr(.q, .rcx, .rax);
                    self.a.shift_ri(.shr, .q, .rcx, step.shift);
                    self.a.alu_rr(.and_, .q, .rcx, .r11);
                    self.a.alu_rr(.and_, .q, .rax, .r11);
                    self.a.shift_ri(.shl, .q, .rax, step.shift);
                    self.a.alu_rr(.or_, .q, .rax, .rcx);
                }
                if (bits < 64) self.a.shift_ri(.shr, .q, .rax, #trunc(u8, 64 - bits));
                self.extend(.rax, bits, k.signed);
            },
            .byte_swap => {
                if (bits % 8 != 0) return self.no("byte swap width");
                if (bits == 16) {
                    self.a.shift_ri(.rol, .w, .rax, 8);
                } else if (bits > 8) {
                    self.a.bswap(.q, .rax);
                    if (bits < 64) self.a.shift_ri(.shr, .q, .rax, #trunc(u8, 64 - bits));
                }
                self.extend(.rax, bits, k.signed);
            },
            else => return self.no_op(#tag_name(op)),
        }
        self.put(id, .rax); // #ctz 这些的结果是 u32：已经是非负的小数
    }

    // 浮点的 #sqrt（指令）、#abs（清符号位）、#min / #max（同 llvm.minimumnum：有 NaN 取另一个，-0 比 +0 小）、
    // 别的调 C 库的同名函数（不链 C 库时是 std/crt/libm/ 的：floor、sin……；f32 的加 f）
    fn float_numeric(self: *Sel, id: ir.Id, op: hir.Intr, args: []const ir.Id) !void {
        const d = self.kinds[args[0]].float.double;
        switch (op) {
            .sqrt => {
                self.a.fload(d, .xmm0, self.cell(args[0], 0));
                self.a.farith(.sqrt, d, .xmm0, .xmm0);
                self.a.fstore(d, self.cell(id, 0), .xmm0);
            },
            .abs => {
                self.get(.rax, args[0]);
                if (d) {
                    self.a.mov_ri(.q, .rcx, 0x7fffffffffffffff);
                    self.a.alu_rr(.and_, .q, .rax, .rcx);
                } else self.a.alu_ri(.and_, .d, .rax, 0x7fffffff);
                self.put(id, .rax);
            },
            .min, .max => {
                const take_a = self.a.label();
                const take_b = self.a.label();
                const done = self.a.label();
                self.a.fload(d, .xmm0, self.cell(args[0], 0));
                self.a.fload(d, .xmm1, self.cell(args[1], 0));
                self.a.ucomi(d, .xmm0, .xmm0);
                self.a.jcc(.p, take_b); // a 是 NaN
                self.a.ucomi(d, .xmm1, .xmm1);
                self.a.jcc(.p, take_a); // b 是 NaN
                self.a.ucomi(d, .xmm0, .xmm1);
                const equal = self.a.label();
                self.a.jcc(.e, equal);
                self.a.jcc(if (op == .min) .b else .a, take_a);
                self.a.jmp(take_b);
                self.a.bind(equal); // 相等（含 ±0）：min 按位或（有 -0 就是 -0）、max 按位与
                self.get(.rax, args[0]);
                self.get(.rcx, args[1]);
                self.a.alu_rr(if (op == .min) .or_ else .and_, .q, .rax, .rcx);
                self.a.jmp(done);
                self.a.bind(take_a);
                self.get(.rax, args[0]);
                self.a.jmp(done);
                self.a.bind(take_b);
                self.get(.rax, args[1]);
                self.a.bind(done);
                self.put(id, .rax);
            },
            .floor, .ceil, .trunc, .round, .sin, .cos, .tan, .asin, .acos, .atan, .exp, .exp2, .log, .log2, .log10, .atan2, .pow => {
                const name = fmt.alloc_print(self.arena.allocator(), $"{#tag_name(op)}{if (d) "" else "f"}");
                self.a.fload(d, .xmm0, self.cell(args[0], 0));
                if (args.len > 1) self.a.fload(d, .xmm1, self.cell(args[1], 0));
                self.a.call(self.env.module.symbol(name));
                self.a.fstore(d, self.cell(id, 0), .xmm0);
            },
            else => return self.no_op(#tag_name(op)),
        }
    }

    // rax 里的位模式翻符号位
    fn flip_sign(self: *Sel, double: bool) void {
        if (double) {
            self.a.mov_ri(.q, .rcx, #bit_cast(i64, 0x8000000000000000 as u64));
            self.a.alu_rr(.xor, .q, .rax, .rcx);
        } else {
            self.a.alu_ri(.xor, .d, .rax, #bit_cast(i32, 0x80000000 as u32));
        }
    }

    // 浮点的比较（同 ops.scalar_compare：不等包含无序，别的遇到 NaN 都是假）：ucomis 以后看 CF、ZF、PF，结果 0 / 1 在 rax
    fn float_compare(self: *Sel, x: ir.Compare, d: bool) void {
        const swap = x.op == .lt or x.op == .le; // a < b 就是 b > a
        self.a.fload(d, .xmm0, self.cell(if (swap) x.rhs else x.lhs, 0));
        self.a.fload(d, .xmm1, self.cell(if (swap) x.lhs else x.rhs, 0));
        self.a.ucomi(d, .xmm0, .xmm1);
        switch (x.op) {
            .gt, .lt => self.a.setcc(.a, .rax),
            .ge, .le => self.a.setcc(.ae, .rax),
            .eq => { // 相等且有序
                self.a.setcc(.e, .rax);
                self.a.setcc(.np, .rcx);
                self.a.alu_rr(.and_, .b, .rax, .rcx);
            },
            .ne => { // 不等或无序
                self.a.setcc(.ne, .rax);
                self.a.setcc(.p, .rcx);
                self.a.alu_rr(.or_, .b, .rax, .rcx);
            },
        }
        self.a.movzx(.d, .b, .rax, .{ .reg = 0 });
    }

    // 整数转浮点：64 位有符号的直接 cvtsi2s*（窄的扩到 64 位了，无符号的也在范围里）；u64 的高位是 1 时先折半（保住最低位）再加倍
    fn int_to_float(self: *Sel, id: ir.Id, x: ir.Id) !void {
        const k = try self.int_of(x);
        if (self.kinds[id] != .float) return self.no("int to float kind");
        const d = self.kinds[id].float.double;
        self.get(.rax, x);
        if (!k.signed and k.bits == 64) {
            const big = self.a.label();
            const done = self.a.label();
            self.a.test_rr(.q, .rax, .rax);
            self.a.jcc(.s, big);
            self.a.int_to_float(d, .q, .xmm0, .rax);
            self.a.jmp(done);
            self.a.bind(big);
            self.a.mov_rr(.q, .rcx, .rax);
            self.a.shift_ri(.shr, .q, .rcx, 1);
            self.a.alu_ri(.and_, .d, .rax, 1);
            self.a.alu_rr(.or_, .q, .rcx, .rax);
            self.a.int_to_float(d, .q, .xmm0, .rcx);
            self.a.farith(.add, d, .xmm0, .xmm0);
            self.a.bind(done);
        } else {
            self.a.int_to_float(d, .q, .xmm0, .rax);
        }
        self.a.fstore(d, self.cell(id, 0), .xmm0);
    }

    // 浮点转整数：向零截断，越界饱和，NaN 是 0（同 ops 的 llvm.fpto*i.sat）。先都转成 f64 比上下界
    fn float_to_int(self: *Sel, id: ir.Id, x: ir.Id) !void {
        const k = try self.int_of(id);
        if (self.kinds[x] != .float or self.kinds[id] != .int) return self.no("float to int kind");
        if (k.bits > 64) return self.no("float to wide int");
        self.a.fload(self.kinds[x].float.double, .xmm0, self.cell(x, 0));
        if (!self.kinds[x].float.double) self.a.float_resize(true, .xmm0, .xmm0);
        const nan = self.a.label();
        const high = self.a.label();
        const low = self.a.label();
        const done = self.a.label();
        self.a.ucomi(true, .xmm0, .xmm0);
        self.a.jcc(.p, nan);
        // 上界：有符号的 2^(bits-1)，无符号的 2^bits；下界：有符号的 -2^(bits-1)，无符号的 0（都能用 f64 准确表示）
        const hi_exp: u64 = if (k.signed) k.bits - 1 else k.bits;
        self.a.mov_ri(.q, .rax, #bit_cast(i64, (1023 + hi_exp) << 52));
        self.a.gpr_to_xmm(.q, .xmm1, .rax);
        self.a.ucomi(true, .xmm0, .xmm1);
        self.a.jcc(.ae, high);
        if (k.signed) {
            self.a.mov_ri(.q, .rax, #bit_cast(i64, ((1023 + hi_exp) << 52) | (1 << 63)));
        } else {
            self.a.alu_rr(.xor, .d, .rax, .rax);
        }
        self.a.gpr_to_xmm(.q, .xmm1, .rax);
        self.a.ucomi(true, .xmm1, .xmm0);
        self.a.jcc(.ae, low);
        if (!k.signed and k.bits == 64) { // [2^63, 2^64)：减掉 2^63 再转，最高位补回来
            const small = self.a.label();
            self.a.mov_ri(.q, .rax, #bit_cast(i64, (1023 + 63 as u64) << 52));
            self.a.gpr_to_xmm(.q, .xmm1, .rax);
            self.a.ucomi(true, .xmm0, .xmm1);
            self.a.jcc(.b, small);
            self.a.farith(.sub, true, .xmm0, .xmm1);
            self.a.float_to_int(true, .q, .rax, .xmm0);
            self.a.mov_ri(.q, .rcx, #bit_cast(i64, 1 as u64 << 63));
            self.a.alu_rr(.xor, .q, .rax, .rcx);
            self.a.jmp(done);
            self.a.bind(small);
        }
        self.a.float_to_int(true, .q, .rax, .xmm0);
        self.a.jmp(done);
        self.a.bind(nan);
        self.a.alu_rr(.xor, .d, .rax, .rax);
        self.a.jmp(done);
        self.a.bind(high); // 最大值
        if (k.signed) {
            self.a.mov_ri(.q, .rax, #bit_cast(i64, (1 as u64 << #trunc(u6, k.bits - 1)) - 1));
        } else if (k.bits == 64) {
            self.a.mov_ri(.q, .rax, -1);
        } else {
            self.a.mov_ri(.q, .rax, #bit_cast(i64, (1 as u64 << #trunc(u6, k.bits)) - 1));
        }
        self.a.jmp(done);
        self.a.bind(low); // 最小值
        if (k.signed) {
            self.a.mov_ri(.q, .rax, #bit_cast(i64, (0 as u64) -% (1 as u64 << #trunc(u6, k.bits - 1))));
        } else {
            self.a.alu_rr(.xor, .d, .rax, .rax);
        }
        self.a.bind(done);
        self.extend(.rax, k.bits, k.signed);
        self.put(id, .rax);
    }

    // rax 里 1 的个数（不用 popcnt：x86-64 的基础档没有它）：两位、四位、八位一组加起来，再乘 0x0101… 把各字节加到最高字节
    fn popcount(self: *Sel) void {
        self.a.mov_rr(.q, .rcx, .rax);
        self.a.shift_ri(.shr, .q, .rcx, 1);
        self.a.mov_ri(.q, .rdx, 0x5555555555555555);
        self.a.alu_rr(.and_, .q, .rcx, .rdx);
        self.a.alu_rr(.sub, .q, .rax, .rcx);
        self.a.mov_ri(.q, .rdx, 0x3333333333333333);
        self.a.mov_rr(.q, .rcx, .rax);
        self.a.alu_rr(.and_, .q, .rcx, .rdx);
        self.a.shift_ri(.shr, .q, .rax, 2);
        self.a.alu_rr(.and_, .q, .rax, .rdx);
        self.a.alu_rr(.add, .q, .rax, .rcx);
        self.a.mov_rr(.q, .rcx, .rax);
        self.a.shift_ri(.shr, .q, .rcx, 4);
        self.a.alu_rr(.add, .q, .rax, .rcx);
        self.a.mov_ri(.q, .rdx, 0x0f0f0f0f0f0f0f0f);
        self.a.alu_rr(.and_, .q, .rax, .rdx);
        self.a.mov_ri(.q, .rdx, 0x0101010101010101);
        self.a.imul_rr(.q, .rax, .rdx);
        self.a.shift_ri(.shr, .q, .rax, 56);
    }

    // ------------------------------------------------------------ 块的结尾

    fn edge(self: *Sel, e: ir.Edge) void {
        const params = self.f.blocks.items[e.target].params.items;
        // 平行复制：先都拷进临时区，再拷进目标块的参数槽（参数可能互相引用：循环里交换）
        var at: i32 = self.temp;
        for arg in e.args {
            const k = self.kinds[arg];
            if (k == .agg) {
                self.copy_bytes(Mem.at(.rbp, at), self.storage(arg), k.agg.size);
            } else {
                for i in [0..cells(k)) {
                    self.get_cell(.rax, arg, i as u32);
                    self.a.store(.q, Mem.at(.rbp, at + (i * 8) as i32), .rax);
                }
            }
            at += bytes(k) as i32;
        }
        at = self.temp;
        for p, j in params, [0..) {
            if (j >= e.args.len) break;
            const k = self.kinds[e.args[j]];
            if (k == .agg) {
                self.copy_bytes(self.storage(p), Mem.at(.rbp, at), k.agg.size);
            } else {
                for i in [0..cells(k)) {
                    self.a.load(.q, .rax, Mem.at(.rbp, at + (i * 8) as i32));
                    self.put_cell(p, i as u32, .rax);
                }
            }
            at += bytes(k) as i32;
        }
        self.a.jmp(self.blocks[e.target]);
    }

    fn term(self: *Sel, t: ir.Term) !void {
        switch (t) {
            .jump => |e| self.edge(e),
            .branch => |b| {
                self.get(.rax, b.cond);
                self.a.test_rr(.q, .rax, .rax);
                const no = self.a.label();
                self.a.jcc(.e, no);
                self.edge(b.yes);
                self.a.bind(no);
                self.edge(b.no);
            },
            .switch_ => |sw| {
                _ = try self.int_of(sw.subject);
                self.get(.rax, sw.subject);
                for c in sw.cases {
                    if (c.errors.len != 0) {
                        for name in c.errors {
                            self.a.mov_ri(.q, .rcx, self.env.error_code(self.env.ctx, name) as i64);
                            self.a.alu_rr(.cmp, .q, .rax, .rcx);
                            self.a.jcc(.e, self.blocks[c.target]);
                        }
                    }
                    for val in c.values {
                        self.a.mov_ri(.q, .rcx, #bit_cast(i64, #trunc(u64, #bit_cast(u512, val))));
                        self.a.alu_rr(.cmp, .q, .rax, .rcx);
                        self.a.jcc(.e, self.blocks[c.target]);
                    }
                    if (c.ranges.len != 0) return self.no("switch ranges");
                }
                self.a.jmp(self.blocks[sw.otherwise]);
            },
            .ret => |v| {
                switch (self.kinds[v]) {
                    .int => self.get(.rax, v),
                    .float => self.a.fload(true, .xmm0, self.cell(v, 0)),
                    .pair => |p| {
                        if (p.fa != null) {
                            self.a.fload(true, .xmm0, self.cell(v, 0));
                            self.get_cell(.rax, v, 1);
                        } else {
                            self.get_cell(.rax, v, 0);
                            self.get_cell(.rdx, v, 1);
                        }
                    },
                    .agg => |g| { // 写进调用方给的地址，rax 照约定是这个地址
                        self.a.load(.q, .r11, Mem.at(.rbp, self.sret_slot));
                        self.copy_bytes(Mem.at(.r11, 0), self.storage(v), g.size);
                        self.a.load(.q, .rax, Mem.at(.rbp, self.sret_slot));
                    },
                    .frame => return self.no("aggregate return"),
                    .none => {},
                }
                self.a.jmp(self.exit);
            },
            .ret_void => self.a.jmp(self.exit),
            .call_exit => |c| {
                if (c_target(c)) try self.c_call(c, null) else try self.emit_call(c, null);
                self.a.ud2();
            },
            .unreachable_, .trap => self.a.ud2(),
            .panic, .panic_error => |msg| { // #panic(消息) / 没接住的错误：bs_panic_bytes / bs_panic_unwrap(指针, 长度, 文件, 行)（同 intrinsics.stop）
                const w = self.env.where (self.env.ctx, self.term_span);
                const m = self.env.module;
                const regs: []const Reg = if (self.env.windows) &win_args else &sysv_args;
                self.get_cell(regs[0], msg, 0);
                self.get_cell(regs[1], msg, 1);
                self.a.lea(regs[2], Mem.global(m.string(w.file), 0));
                self.a.mov_ri(.d, regs[3], w.line as i64);
                self.a.call(m.symbol(if (t == .panic_error) "bs_panic_unwrap" else "bs_panic_bytes"));
                self.a.ud2();
            },
            .missing_case => { // switch 拿到不认识的值（同 bir.missing_case）
                if (self.env.checks) self.a.jmp(self.panic_label(.plain, "switch got a value it doesn't handle (an enum or union holding a value that isn't one of its members)", self.term_span)) else self.a.ud2();
            },
            else => return self.no_op(#tag_name(t)),
        }
    }
};

const Parts = struct { a_ty: *Type, b_ty: *Type, b_at: i32 };

// 实参 / 形参的格一个个排：寄存器用完了排栈（SysV 6 个、Win64 4 个；每格 8 字节）
const At = union(enum) { reg: Reg, xmm: Xmm, stack: u32 };
const Place = struct { id: ir.Id, cell: u32, at: At, copy: ?i32 = null }; // copy：聚合实参的副本（传它的地址）

// C 的调用：一个参数 / 返回值按分类拆出来的一段（在值的样子里的偏移、几个字节；浮点的放 xmm：double 与否）
const CPart = struct { off: u32, size: u32, align: u32, float: ?bool = null };
// 放一段实参：从 src 读 size 个字节（addr：传 src 的地址），放进 at；block 不是 0 时整块拷到栈上（SysV 的按值压栈）；
// dup：Win64 变参的浮点在整数寄存器里也放一份
const CItem = struct { src: Mem, addr: bool = false, size: u32 = 8, float: ?bool = null, at: At, block: u32 = 0, dup: ?Reg = null };
const CNeeds = struct { stack: u32, scratch: u32 };
// 调运行时的函数的一个参数（rt_call）
const RtArg = union(enum) { cell: struct { id: ir.Id, cell: u32 = 0 }, double: ir.Id, imm: i64, addr: Mem };

// 调的是不是按 C 的约定（extern 的函数、函数指针）
fn c_target(x: ir.Call) bool {
    return switch (x.target) {
        .direct => |callee| callee.is_extern,
        .indirect => true,
        else => false,
    };
}

// SysV：整数类的、浮点的各数各的（6 个、8 个）；Win64 按位置（第 i 个参数用第 i 个寄存器，整数的或 xmm 的，共 4 个）
const ArgCursor = struct {
    windows: bool,
    used: usize = 0,
    used_xmm: usize = 0,
    stacked: u32 = 0,

    fn next(self: *ArgCursor) At {
        const regs: []const Reg = if (self.windows) &win_args else &sysv_args;
        if (self.used < regs.len) {
            self.used += 1;
            if (self.windows) self.used_xmm += 1;
            return .{ .reg = regs[self.used - 1] };
        }
        self.stacked += 1;
        return .{ .stack = self.stacked - 1 };
    }

    // 还有两个整数寄存器（128 位的整数两半都放寄存器；Win64 按地址传，先不做）
    fn two_left(self: *ArgCursor) bool {
        return !self.windows and self.used + 2 <= sysv_args.len;
    }

    // 整块压栈的（SysV 的按值传的聚合）：按 align 对齐的起点（第几格），占 size 向上取整到 8 的格
    fn block(self: *ArgCursor, size: u32, align: u32) u32 {
        const per = align / 8;
        if (per > 1) self.stacked = mem.align_forward(self.stacked, per) as u32;
        const at = self.stacked;
        self.stacked += (mem.align_forward(size, 8) / 8) as u32;
        return at;
    }

    fn next_float(self: *ArgCursor) At {
        const limit: usize = if (self.windows) 4 else 8;
        const i = if (self.windows) self.used else self.used_xmm;
        if (i < limit) {
            if (self.windows) self.used += 1;
            self.used_xmm += 1;
            return .{ .xmm = (i as u8) as Xmm };
        }
        self.stacked += 1;
        return .{ .stack = self.stacked - 1 };
    }
};

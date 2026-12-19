// BIR → x86-64 的机器码（toolchain.md 第 3 节的 ⑤）。先求对：每个 BIR 值一个栈槽——标量 8 字节、成对的（切片、标量的可选值和
// 错误联合、接口、Fn）两个 8 字节的格，格里是按类型的符号零扩展 / 符号扩展到 64 位的值；局部变量的存储（BIR 的 slot）按类型的布局另占一块。
// 一条指令把操作数搬进 rax、rcx、rdx 这几个调用方保存的寄存器算完再写回槽。整数运算都按 64 位做，窄的再看装不装得下
// （debug 档的检查，消息和运行时的调用同 llvm/ops.bsl：溢出、除以零、移位量调 bs_panic，下标、切片调 bs_panic_index / bs_panic_slice）。
// 帧：push rbp；mov rbp, rsp；sub rsp, N。槽在 rbp 下面，出参区在栈底（Windows 另有 32 字节的影子区）；有超过 16 字节对齐的槽时帧重新对齐（realigned_prologue），槽按 rsp 算；panic 的那几段放在函数末尾、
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
import basalt.abi.cconv;
import .encode.{Asm, Reg, Xmm, Mem, Cond, Width, Label, AesOp};
import basalt.mc.object.{Line, Var};
import .unwind.{Prologue, Save, XSave};
import .unwind;
import basalt.mc.regalloc;
import basalt.bir.scalarize;
import .combine;
import basalt.front.builtins.{cpu_feature_bit};
import std.io.process;
import std.io;
import basalt.mc.env.{Env};
import basalt.mc.divide;
import basalt.mc.data as mcdata;
import basalt.mc.data.{Cx, const_array, error_slices, iface_table};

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
pub const Huge = struct { bits: u32, signed: bool, limbs: u32 }; // 比 128 位宽的整数：64 位一段，limbs 段
pub const WideArg = union(enum) { addr: ir.Id, amount }; // bs_wide_* 的第三个参数：另一个数的地址，或者移位量（在 rax 里）

// 数组和向量（矩阵）：元素的类型和个数（内存里都是一个挨一个，同 LLVM 的布局）
const Elems = struct { elem: *Type, len: u64 };
fn elems_of(t: *Type) ?Elems {
    return switch (t.data) {
        .array => |x| .{ .elem = x.elem, .len = x.len },
        .vector => |x| .{ .elem = x.elem, .len = x.len },
        else => null,
    };
}

// 调试器里看得到的变量（编译器造的、叫 _ 的不算）
fn visible(l: *hir.Local) bool {
    return !l.hidden and l.name.len != 0 and l.name != "_";
}
pub const sysv_args = [_]Reg{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };
pub const win_args = [_]Reg{ .rcx, .rdx, .r8, .r9 };

pub fn function(arena: *mem.Arena, env: Env, f: *const ir.Function, src: *hir.Function, order: []const ir.Id, name: []const u8, global: bool, why: *[]const u8) !void {
    // 向量的运算：AVX2 能直接算的（vector.bsl）留着，别的拆成分量（scalarize.bsl）
    const natives = mem.alloc(arena.allocator(), bool, f.values.items.len);
    for *x, id in natives, [0..) { x.* = native_vector(&env, f, id as ir.Id); }
    const g = scalarize.run(arena.allocator(), f, |id| => natives[id]) ?? f;
    var s = Sel{ .arena, .env, .f = g, .natives, .src, .a = Asm.init(arena), .why, .rows = arena.list(Line), .homes = arena.map(*hir.Local, i32), .vars = arena.list(Var), .var_locals = arena.list(?*hir.Local) };
    try s.run(src, order);
    const decl = env.where (env.ctx, .{ .unit = src.unit, .begin = src.decl.name_span.begin, .end = src.decl.name_span.end });
    env.module.add(name, global, s.a.bytes(), s.a.relocs.items(), unwind.frame(arena.allocator(), s.prologue, s.epilogue, s.body, env.windows), .{ .file = decl.file, .line = decl.line, .rows = s.rows.items(), .vars = s.vars.items(), .body = s.body, .ret = s.ret_type, .params = s.param_types });
}

const Panic = struct { label: Label, kind: PanicKind, msg: []const u8 = "", span: Span };
// bs_panic；bs_panic_index(i, len)、bs_panic_slice(lo, hi, len)、bs_panic_same_len(a, b)：参数先放好在 r10、r11、rax
const PanicKind = enum { plain, index, slice, same_len };

pub const Sel = struct {
    arena: *mem.Arena,
    env: Env,
    f: *const ir.Function,
    natives: []const bool = &.{}, // 直接用 AVX2 算的向量运算（vector.bsl；按 scalarize 以前的编号，后面追加的都不是）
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
    regs: []?Reg = &.{}, // 分到寄存器的值（regalloc.bsl；null 的用槽）
    xregs: []?Xmm = &.{}, // 分到 xmm 的浮点值（同上：见 run 里分的地方）
    xsaves: []XSave = &.{}, // Windows 上用到的被调用方保存的 xmm6～15（序言里存整个 128 位）
    regs2: []?Reg = &.{}, // 成对的值第二格分到的寄存器
    current: ir.Id = 0, // 正在选的那条（退回 LLVM 的原因里说是哪种指令）
    saves: []Save = &.{}, // 序言里存、尾声里取的被调用方保存的寄存器
    c_sig: ?cconv.Sig = null, // 给 C 调的转接函数（centry.bsl）：入口、返回照 C 的约定
    // 有超过 16 字节对齐的槽（向量、@align 的局部变量）时帧重新对齐到这么多（0 是不用）：槽都按 rsp 算（见 frame_at），
    // 被调用方保存的寄存器改成 push（见 run 的序言）
    realign: u32 = 0,
    stack: u32 = 0, // 序言减掉的字节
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
    // 选指令的小优化（同 LLVM 的 -O0 以上都做的）：常量在用的地方直接是立即数、比较和分支合成 cmp; jcc、跳转接到终点、下一个块顺着走
    consts: []bool = &.{}, // 一个格的整数常量（.int、.bool_）：get_cell 直接 mov 立即数，不进寄存器分配
    uses: []u32 = &.{}, // 每个值被用了几次（值的操作数、块的结尾）
    direct_zext: []bool = &.{}, // u64 → u128 的扩展，紧挨着只给后面一条 128 位的乘用：不生成，乘直接读 64 位的源（wide.fast_128）
    fused: ?ir.Id = null, // 合成进分支的比较：值本身不生成，分支直接按比较的标志位跳
    // 按字节拼的读并成一条（release 档，combine.bsl）：根记着基址和起始的下标，中间的值不生成；merge_pos 是扫描时块里的位置
    merged: []?combine.Merge = &.{},
    skip: []bool = &.{},
    merge_pos: []u32 = &.{},
    folded: ?ir.Id = null, // 并进下一条读写的地址（fold_address）：值本身不生成，读写直接用 [指针 + folded_off]
    folded_off: i32 = 0,
    folded_index: ?ir.Id = null, // 并进来的地址带的下标（[指针 + 下标 * folded_scale + folded_off]）
    folded_scale: u8 = 1,
    next_id: ?ir.Id = null, // 块里的下一个值（选当前这个时看）
    cur_block: ir.Id = 0,
    next_block: ir.Id = 0xffffffff, // 按生成的先后下一个块：跳到它的不用 jmp
    held_pos: u32 = 0xffffffff,
    held_reg: Reg = .rax,
    held_disp: i32 = 0,
    // 刚 mov 进分配到的寄存器（put_cell）：home 和 src 这时一样，紧接着读 home 进 src 不用 mov（同上面的 held_*）
    mirror_pos: u32 = 0xffffffff,
    mirror_home: Reg = .rax,
    mirror_src: Reg = .rax,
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

    pub fn no(self: *Sel, what: []const u8) anyerror {
        self.why.* = what;
        return error.unsupported;
    }

    pub fn no_op(self: *Sel, op: []const u8) anyerror {
        self.why.* = fmt.alloc_print(self.arena.allocator(), $"op {op}");
        return error.unsupported;
    }

    pub fn size_of(self: *Sel, t: *Type) u32 {
        return types.type_size(self.env.layout, t) as u32;
    }

    pub fn align_of(self: *Sel, t: *Type) u32 {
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

    pub fn kind_of(self: *Sel, t: *Type) !Kind {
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
                return self.agg_kind(t); // f16 / bf16 / f80 / f128：basalt 之间按地址传（emit.by_ref），值在内存里，运算的退回 LLVM
            },
            .int, .enum_ => {
                const info = types.int_repr(t).!.data.int;
                if (huge_of(self, t) != null) return self.agg_kind(t); // 值在一块存储里（见 huge_of）
                if (info.bits == 128) return .{ .pair = .{ .a = .{ .bits = 64, .signed = false }, .b = .{ .bits = 64, .signed = info.is_signed }, .a_ty = t, .b_ty = t } };
                return .{ .int = try self.int_kind(t) };
            },
            .struct_ => |st| {
                if (st.backing != null) return .{ .int = try self.int_kind(t) };
                return self.agg_kind(t);
            },
            .array, .vector => return self.agg_kind(t), // 向量、矩阵：内存里的样子同数组（运算由 scalarize.bsl 拆成分量）
            .union_ => |u| {
                if (u.tag == null) return self.no("untagged union");
                return self.agg_kind(t);
            },
            else => return .{ .int = try self.int_kind(t) },
        }
    }

    fn agg_kind(self: *Sel, t: *Type) Kind {
        const alignment = #max(self.align_of(t), 1);
        return .{ .agg = .{ .size = self.size_of(t), .alignment } };
    }

    // 块参数、实参的拷贝占多少字节（8 对齐）
    pub fn bytes(k: Kind) u32 {
        return switch (k) {
            .int, .float => 8,
            .pair => 16,
            .agg => |g| mem.align_forward(g.size, 8) as u32,
            else => 0,
        };
    }

    pub fn cells(k: Kind) u32 {
        return switch (k) {
            .int, .float => 1,
            .pair => 2,
            else => 0,
        };
    }

    pub fn run(self: *Sel, src: *hir.Function, order: []const ir.Id) !void {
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
        // 局部变量存储的整个地址（address slot，不带下标、字段）就是那块存储：当 .frame 共用它的位置，用到时现算 lea、
        // 读写时直接是 [rbp + 偏移]，不占寄存器、不存槽（lowering 每处用到都新建一个这样的地址）
        for v, i in f.values.items, [0..) {
            const loc = if (v.op is .address l) l else continue;
            const s = if (loc.base is .slot sl) sl else continue;
            if (loc.index != null or loc.fields.len != 0 or self.kinds[s] != .frame) continue;
            self.kinds[i] = self.kinds[s];
            self.slots[i] = self.slots[s];
        }
        self.share_slots(order, dedicated);
        if (self.env.debug) {
            top = self.place_homes(src, top);
            self.signature(src);
        }
        // 块参数平行复制的临时区、C 调用的临时区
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
        var copies: u32 = 0; // C 调用要的临时区（c_needs：按 C 的约定摆的实参、结果）；basalt 之间的聚合实参直接传自己的存储
        for v in f.values.items {
            if (v.op == .call and c_target(v.op.call)) copies = #max(copies, c_needs(self, v.op.call).scratch);
        }
        // 寄存器分配（默认开，BASALT_X64_REGS=0 关：查后端的错时对照）：存储没被取地址的单格整数，成对的值（pair_in_regs 说可以的）两格各一个；
        // 用到的被调用方保存的寄存器在帧里各占一格
        self.count_uses(al);
        if (regs_enabled()) {
            const taken = self.address_taken();
            const kinds = self.kinds;
            const consts = self.consts;
            const pairs = self.pairs_in_regs(taken);
            const ptr_only = self.ptr_only(pairs); // 只读第一格（指针）的切片：只给第一格分寄存器，和单格的一起分
            // 被调用方保存的：Windows 上还有 rsi、rdi（System V 上它们是传参的，调用方保存）；排在后面，先分 rbx、r12～r15。
            // 调用方保存的（System V 上的 rsi、rdi，两边的 r8、r9：选指令只在调用、原子、宽整数、#asm 里用它们）给区间里
            // 不碰会写掉它们的指令的值（clobbers）
            const pool: []const Reg = if (self.env.windows) &.{ .rbx, .r12, .r13, .r14, .r15, .rsi, .rdi } else &.{ .rbx, .r12, .r13, .r14, .r15 };
            const caller_saved: []const Reg = if (self.env.windows) &.{ .r8, .r9 } else &.{ .rsi, .rdi, .r8, .r9 };
            const clob = self.clobbers(al);
            const ra = regalloc.allocate(Reg, al, f, order, pool, caller_saved, clob, |id| => if (kinds[id] == .int and !taken[id] and !consts[id]) 1 else if (pairs[id]) (if (ptr_only[id]) 1 else 2) else 0);
            self.regs = ra.regs;
            self.regs2 = ra.regs2;
            self.realign = self.frame_alignment();
            // 浮点（toolchain.md 第六阶段的第 1 步；选指令的临时寄存器是 xmm0～3）：调用方保存的给区间里没有会写掉它们的指令（调用这些，
            // 同上面的 clobbers）的值——System V 上 xmm4～15 都是，Windows 上只有 xmm4、xmm5；Windows 上被调用方保存的 xmm6～15
            // 跨调用也能用，在序言里存整个 128 位（展开信息 UWOP_SAVE_XMM128；重新对齐的帧不用它们，序言是另一种）
            const xcaller: []const Xmm = if (self.env.windows) &.{ .xmm4, .xmm5 } else &.{ .xmm4, .xmm5, .xmm6, .xmm7, .xmm8, .xmm9, .xmm10, .xmm11, .xmm12, .xmm13, .xmm14, .xmm15 };
            const xcallee: []const Xmm = if (self.env.windows and self.realign == 0) &.{ .xmm6, .xmm7, .xmm8, .xmm9, .xmm10, .xmm11, .xmm12, .xmm13, .xmm14, .xmm15 } else &.{};
            const slots = self.slots;
            const xa = regalloc.allocate(Xmm, al, f, order, xcallee, xcaller, self.xmm_clobbers(al, clob), |id| => if (kinds[id] == .float and !taken[id] and !consts[id] and slots[id] != 0) 1 else 0);
            self.xregs = xa.regs;
            self.xsaves = mem.alloc(al, XSave, xa.used.len);
            for r, i in xa.used, [0..) {
                top = mem.align_forward(top + 16, 16) as u32; // rbp 是 16 对齐的：rbp - off 也是
                self.xsaves[i] = .{ .reg = r, .off = top, .end = 0 };
            }
            if (stats_on()) self.print_stats(taken);
            self.saves = mem.alloc(al, Save, ra.used.len);
            for r, i in ra.used, [0..) {
                if (self.realign != 0) { // push 进去的：不占槽（Linux 上在 rbp - off，见序言）
                    self.saves[i] = .{ .reg = r, .off = (i as u32 + 1) * 8, .end = 0 };
                    continue;
                }
                top = mem.align_forward(top + 8, 8) as u32;
                self.saves[i] = .{ .reg = r, .off = top, .end = 0 };
            }
        }
        top = mem.align_forward(top + copies, 16) as u32;
        self.copies = -(top as i32);
        top = mem.align_forward(top + 8, 8) as u32;
        self.sret_slot = -(top as i32); // 返回聚合时调用方给的地址
        for v in f.values.items { // #asm 存、取寄存器和放输出用临时区（inline_asm.bsl）
            if (v.op == .asm) most = #max(most, scratch_bytes);
        }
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
        if (self.realign == 0) self.realign = self.frame_alignment(); // 没开寄存器分配时在这里定
        // 槽从 rsp + stack 往下排（没重新对齐时那里就是 rbp）：重新对齐的帧 stack 是对齐的倍数，槽的对齐就对了
        const stack = mem.align_forward(self.frame + self.outgoing, #max(self.realign, 16)) as u32;
        self.stack = stack;
        if (self.realign != 0) {
            self.realigned_prologue(stack);
        } else {
            self.a.push(.rbp);
            const push_end = self.a.pos() as u8;
            self.a.mov_rr(.q, .rbp, .rsp);
            const frame_end = self.a.pos() as u8;
            if (self.env.windows and stack >= 4096) self.probe_stack(stack);
            if (stack != 0) self.a.alu_ri(.sub, .q, .rsp, stack as i32);
            const alloc_end = self.a.pos() as u8;
            for *s in self.saves {
                self.a.store(.q, Mem.at(.rbp, -(s.off as i32)), s.reg);
                s.end = self.a.pos() as u8;
            }
            for *s in self.xsaves {
                self.a.movdqu_store(Mem.at(.rbp, -(s.off as i32)), s.reg);
                s.end = self.a.pos() as u8;
            }
            self.prologue = .{ .push_end, .frame_end, .alloc_end, .stack, .saves = self.saves, .xsaves = self.xsaves };
        }
        if (self.realign != 0) { // 调试信息的变量：按 rsp 算（object.bsl 看 prologue.realign）
            for *v in self.vars.items() { v.offset += stack as i32; }
        }
        // 参数：从约定的寄存器 / 栈拿进第一个块的参数槽（窄的规整一下：LLVM 不保证高位）
        const entry = &f.blocks.items[0];
        if (entry.params.items.len != src.params.len) return self.no("parameter count");
        if (self.c_sig) |sig| try receive_c(self, entry, sig) else try self.receive_params(src, entry); // 转接函数按 C 的约定收（centry.bsl）
        // 没有存储的形参：值存进它的家
        for p, i in src.params, [0..) {
            if (self.homes.get(p)) |h| try self.store_value(self.frame_at(h), p.ty, entry.params.items[i]);
        }
        // lambda 抓到的外层变量：它的地址存进它的家（上下文的字段是地址就拿出来，#fn_box 的字段就是值就取字段的地址；同 debug.captured_vars）
        if (self.captured_context(src)) |ct| {
            self.get(.r11, entry.params.items[0]);
            for l, j in src.captured, [0..) {
                const h = self.homes.get(l) ?? continue;
                const off = types.field_offset(self.env.layout, ct.data.struct_, j) as i32;
                if (src.captured_by_value) self.a.lea(.rax, Mem.at(.r11, off)) else self.a.load(.q, .rax, Mem.at(.r11, off));
                self.a.store(.q, self.frame_at(h), .rax);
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
        if (self.env.inline_body != null) combine.init(self);
        const emitted = if (self.env.inline_body != null) self.without_forwarders(order) else order;
        for bb, oi in emitted, [0..) {
            self.cur_block = bb;
            self.next_block = if (oi + 1 < emitted.len) emitted[oi + 1] else 0xffffffff;
            self.a.bind(self.blocks[bb]);
            const b = &f.blocks.items[bb];
            combine.scan(self, b);
            for id, k in b.body.items, [0..) {
                self.mark(f.values.items[id].span);
                self.next_id = if (k + 1 < b.body.items.len) b.body.items[k + 1] else null;
                try self.value(id);
                self.val_end[id] = self.a.pos();
            }
            self.mark(b.span);
            self.term_span = b.span;
            try term(self, b.end);
            self.block_end[bb] = self.a.pos();
        }
        for p in self.panics.items() {
            self.a.bind(p.label);
            self.mark(p.span);
            self.panic_call(p);
        }
        self.a.bind(self.exit);
        if (self.realign != 0) { // rsp 从 rbp 算回来（Windows 的展开器认 lea rsp, [rbp + n]；pop；ret 这样的尾声）
            self.epilogue = self.a.pos();
            const ns = self.saves.len as i32;
            self.a.lea(.rsp, Mem.at(.rbp, if (self.env.windows) stack as i32 else -8 * ns));
            var j = self.saves.len;
            while (j > 0) {
                j -= 1;
                self.a.pop(self.saves[j].reg);
            }
            self.a.pop(.rbp);
            self.prologue.restore = self.a.pos();
        } else {
            for s in self.xsaves { self.a.movdqu_load(s.reg, Mem.at(.rbp, -(s.off as i32))); }
            for s in self.saves { self.a.load(.q, s.reg, Mem.at(.rbp, -(s.off as i32))); }
            self.epilogue = self.a.pos();
            if (self.env.windows) { // Windows 的展开器只认 add rsp, n；pop；ret 这样的尾声（不认 leave；展开信息里没有帧寄存器，见 object.unwind_info）
                if (self.prologue.stack != 0) self.a.alu_ri(.add, .q, .rsp, self.prologue.stack as i32);
                self.a.pop(.rbp);
            } else self.a.code.push(0xC9); // leave
            self.prologue.restore = self.a.pos();
        }
        self.a.ret();
        try self.a.finish();
        if (self.env.debug) self.live_ranges();
    }

    // 按 basalt 之间的约定收参数（同 emit.lower_fn）：标量一格、成对的两格、聚合传地址（拷进自己的存储）、返回聚合时第一个是 sret
    fn receive_params(self: *Sel, src: *hir.Function, entry: *const ir.Block) !void {
        var arg = ArgCursor{ .windows = self.env.windows };
        var agg_params: u32 = 0;
        const ret_ty = src.ty.!.data.function.ret;
        if (ret_ty.data != .void_ and ret_ty.data != .noreturn and (try self.kind_of(ret_ty)) == .agg) {
            self.receive_raw(&arg, .rax); // sret：第一个参数是放结果的地址
            self.a.store(.q, self.frame_at(self.sret_slot), .rax);
        }
        for id in entry.params.items {
            switch (self.kinds[id]) {
                .none => {},
                .int => |k| self.receive(&arg, id, 0, k),
                .float => self.receive_float(&arg, id),
                .pair => |p| {
                    if (wide(self, id) != null and !arg.two_left()) return self.no("128-bit argument on the stack");
                    if (p.fa != null) self.receive_float(&arg, id) else self.receive(&arg, id, 0, p.a);
                    self.receive(&arg, id, 1, p.b);
                },
                .agg => { // 传的是地址：先存下来，所有参数寄存器都收完再拷（大的调 memcpy，会冲掉还没收的参数寄存器）
                    self.receive_raw(&arg, .rax);
                    self.a.store(.q, self.frame_at(self.temp + (agg_params * 8) as i32), .rax); // 临时区这时还没用：一个参数一格
                    agg_params += 1;
                },
                .frame => return self.no("aggregate parameter"),
            }
        }
        // 聚合的参数：从存下的地址拷进自己的存储（调用方给的是副本，同 bir.native_call）
        var k: u32 = 0;
        for id in entry.params.items {
            if (self.kinds[id] != .agg) continue;
            self.a.load(.q, .r11, self.frame_at(self.temp + (k * 8) as i32));
            self.copy_bytes(self.storage(id), Mem.at(.r11, 0), self.kinds[id].agg.size);
            canon(self, id);
            k += 1;
        }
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

    // 帧要的对齐：超过 16 字节对齐的槽（局部变量的存储、聚合的值）里最大的，没有是 0
    fn frame_alignment(self: *const Sel) u32 {
        var most: u32 = 0;
        for k in self.kinds {
            const a: u32 = switch (k) {
                .frame, .agg => |g| g.alignment,
                else => 0,
            };
            if (a > 16) most = #max(most, a);
        }
        return most;
    }

    // 重新对齐的帧的序言（同 LLVM 的做法）：被调用方保存的寄存器 push，rsp 对齐到 realign、在体里不动，槽按 rsp 算。
    // Linux：push rbp；mov rbp, rsp；push 存的；sub rsp, N；and rsp, -A（CFA 一直按 rbp 算，存的在 rbp - 8k）。
    // Windows：push rbp；push 存的；sub rsp, N；mov rbp, rsp；and rsp, -A——帧寄存器在分配以后才设（展开码 UWOP_SET_FPREG，
    // lldb 的 PE 展开也只认这个顺序），体里展开时 rsp 从 rbp 算回来，and 不用记
    fn realigned_prologue(self: *Sel, stack: u32) void {
        const win = self.env.windows;
        self.a.push(.rbp);
        const push_end = self.a.pos() as u8;
        var frame_end: u8 = 0;
        if (!win) {
            self.a.mov_rr(.q, .rbp, .rsp);
            frame_end = self.a.pos() as u8;
        }
        for *s in self.saves {
            self.a.push(s.reg);
            s.end = self.a.pos() as u8;
        }
        if (win and stack >= 4096) self.probe_stack(stack);
        self.a.alu_ri(.sub, .q, .rsp, stack as i32);
        const alloc_end = self.a.pos() as u8;
        if (win) {
            self.a.mov_rr(.q, .rbp, .rsp);
            frame_end = self.a.pos() as u8;
        }
        self.a.alu_ri(.and_, .q, .rsp, -(self.realign as i32));
        self.prologue = .{ .push_end, .frame_end, .alloc_end, .stack, .saves = self.saves, .realign = self.realign };
    }

    // 帧里的位置：off 相对帧的基址（rsp + stack；没重新对齐的帧那里就是 rbp）
    pub fn frame_at(self: *const Sel, off: i32) Mem {
        return if (self.realign != 0) Mem.at(.rsp, (self.stack as i32) + off) else Mem.at(.rbp, off);
    }

    // 栈上传进来的第 i 个参数（Windows 的在影子区后面；重新对齐的 Windows 帧 rbp 在分配以后，要加上分配的和 push 的）
    pub fn incoming(self: *const Sel, i: u32) Mem {
        var base: i32 = 16 + (if (self.env.windows) 32 else 0) + (i * 8) as i32;
        if (self.realign != 0 and self.env.windows) base += (self.stack as i32) + 8 * (self.saves.len as i32);
        return Mem.at(.rbp, base);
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
                ir.value_operands(f, id, &ops, al); // 断言借比较读的两边也算（它们得活到断言那里）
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
    // 分到寄存器的直接收进它（分的都是被调方保存的，和传参的寄存器不重）
    fn receive(self: *Sel, arg: *ArgCursor, id: ir.Id, cell: u32, k: Int) void {
        // 没分到寄存器的 64 位：从传参的寄存器直接存进槽（不经 rax）
        if (self.cell_reg(id, cell) == null and k.bits == 64 and self.slots[id] != 0) {
            switch (arg.next()) {
                .reg => |r| self.a.store(.q, self.cell(id, cell), r),
                .stack => |i| {
                    self.a.load(.q, .rax, self.incoming(i));
                    self.put_cell(id, cell, .rax);
                },
                .xmm => unreachable,
            }
            return;
        }
        const d = self.cell_reg(id, cell) ?? Reg.rax;
        self.receive_raw(arg, d);
        self.extend(d, k.bits, k.signed);
        self.put_cell(id, cell, d);
    }

    // 收一个浮点（或者成对的值里浮点的那格）：xmm 的或者栈上的，位模式放进第一个格
    fn receive_float(self: *Sel, arg: *ArgCursor, id: ir.Id) void {
        switch (arg.next_float()) {
            .xmm => |x| self.fput(true, id, x),
            .stack => |i| {
                const d = self.dst(id);
                self.a.load(.q, d, self.incoming(i));
                self.put(id, d);
            },
            .reg => unreachable,
        }
    }

    pub fn receive_raw(self: *Sel, arg: *ArgCursor, dst: Reg) void {
        switch (arg.next()) {
            .reg => |r| self.a.mov_rr(.q, dst, r),
            .stack => |i| self.a.load(.q, dst, self.incoming(i)),
            .xmm => unreachable,
        }
    }

    // 调用在栈上要的字节（出参区，影子区不算）
    fn call_stack(self: *Sel, c: ir.Call) u32 {
        if (c_target(c)) return c_needs(self, c).stack;
        return self.stack_args(c) * 8;
    }

    fn stack_args(self: *Sel, c: ir.Call) u32 {
        var n: u32 = 2; // sret、上下文最多两个
        for arg in c.args { n += if (self.kinds[arg] == .agg) 1 else cells(self.kinds[arg]); }
        const regs: u32 = if (self.env.windows) 4 else 6;
        return if (n > regs) n - regs else 0;
    }

    // ------------------------------------------------------------ 槽

    pub fn cell(self: *Sel, id: ir.Id, i: u32) Mem {
        return self.frame_at(self.slots[id] + (i * 8) as i32);
    }

    pub fn get(self: *Sel, r: Reg, id: ir.Id) void {
        self.get_cell(r, id, 0);
    }

    // 聚合的值所在的存储
    pub fn storage(self: *Sel, id: ir.Id) Mem {
        return self.frame_at(self.slots[id]);
    }

    pub fn get_cell(self: *Sel, r: Reg, id: ir.Id, i: u32) void {
        if (i == 0) if (self.xreg_of(id)) |x| { // 分到 xmm 的浮点：位模式搬进通用寄存器
            self.a.xmm_to_gpr(.q, r, x);
            return;
        };
        if (i == 0) if (self.const_of(id)) |v| { // 常量：直接是立即数（mov 不动标志位：夹在算术和条件跳转中间也行）
            self.a.mov_ri(.q, r, v);
            return;
        };
        if (self.cell_reg(id, i)) |home| {
            if (r == home) return;
            if (self.mirror_pos == self.a.pos() and self.a.bound_at != self.a.pos() and self.mirror_home == home and self.mirror_src == r) return;
            self.a.mov_rr(.q, r, home);
            return;
        }
        if (self.kinds[id] == .frame or self.kinds[id] == .agg) { // 存储的地址
            self.a.lea(r, self.frame_at(self.slots[id]));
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

    // r 里算好的整数（高处可能没扩）放进 id：分到寄存器的、宽度正好是 8 / 16 / 32 的，一条 movzx / movsx / movl 直接扩进去
    // （以前先在 r 里扩、再 mov 过去：两条）；别的照旧先扩再放
    pub fn put_int(self: *Sel, id: ir.Id, r: Reg, bits: u32, signed: bool) void {
        if (self.reg_of(id)) |d| if (d != r and (bits == 8 or bits == 16 or bits == 32)) {
            const w: Width = if (bits == 8) .b else if (bits == 16) .w else .d;
            if (signed) {
                self.a.movsx(.q, w, d, .{ .reg = r as u8 });
            } else if (bits == 32) {
                self.a.mov_rr(.d, d, r); // 写 32 位的寄存器把高 32 位清零
            } else {
                self.a.movzx(.d, w, d, .{ .reg = r as u8 });
            }
            self.mirror_pos = 0xffffffff; // d 和 r 不一样了（r 没扩）
            return;
        };
        self.extend(r, bits, signed);
        self.put(id, r);
    }

    pub fn put(self: *Sel, id: ir.Id, r: Reg) void {
        self.put_cell(id, 0, r);
    }

    pub fn put_cell(self: *Sel, id: ir.Id, i: u32, r: Reg) void {
        if (i == 0) if (self.xreg_of(id)) |x| {
            self.a.gpr_to_xmm(.q, x, r);
            return;
        };
        if (self.cell_reg(id, i)) |home| {
            if (r != home) {
                self.a.mov_rr(.q, home, r);
                self.mirror_pos = self.a.pos();
                self.mirror_home = home;
                self.mirror_src = r;
            }
            return;
        }
        if (self.slots[id] == 0 or self.kinds[id] == .frame or self.kinds[id] == .agg) return;
        const m = self.cell(id, i);
        self.a.store(.q, m, r);
        self.held_pos = self.a.pos();
        self.held_reg = r;
        self.held_disp = m.disp;
    }

    // 分到 xmm 的浮点值的寄存器
    pub fn xreg_of(self: *const Sel, id: ir.Id) ?Xmm {
        if (self.xregs.len == 0) return null;
        return self.xregs[id];
    }

    // 值分到的就是 xmm x
    fn in_xmm(self: *const Sel, id: ir.Id, x: Xmm) bool {
        const h = self.xreg_of(id) ?? return false;
        return h == x;
    }

    // 浮点值读进 x：分到 xmm 的整个寄存器拷过去，不然从槽里读（d：f64，不然 f32）
    pub fn fget(self: *Sel, d: bool, x: Xmm, id: ir.Id) void {
        if (self.xreg_of(id)) |home| {
            if (home != x) self.a.fmov(x, home);
            return;
        }
        if (self.kinds[id] == .float) if (self.const_of(id)) |v| { // 浮点常量：0 清零，别的从常量区读（同 LLVM 的常量池）
            if (v == 0) {
                self.a.pxor(x, x);
                return;
            }
            var bytes: [8]u8 = undefined;
            for k in [0..8) { bytes[k] = #trunc(u8, #bit_cast(u64, v) >> (k * 8) as u6); }
            self.a.fload(d, x, Mem.global(self.env.module.literal(&bytes, 8), 0));
            return;
        };
        self.a.fload(d, x, self.cell(id, 0));
    }

    // x 里算好的浮点值放进 id
    pub fn fput(self: *Sel, d: bool, id: ir.Id, x: Xmm) void {
        if (self.xreg_of(id)) |home| {
            if (home != x) self.a.fmov(home, x);
            return;
        }
        self.a.fstore(d, self.cell(id, 0), x);
    }

    // 分到寄存器的值的寄存器（一个格的值；成对的值的第一格）
    pub fn reg_of(self: *const Sel, id: ir.Id) ?Reg {
        if (self.regs.len == 0) return null;
        return self.regs[id];
    }

    // 值的第 i 格分到的寄存器（成对的值两格各一个，regalloc 一起分）
    pub fn cell_reg(self: *const Sel, id: ir.Id, i: u32) ?Reg {
        if (self.regs.len == 0) return null;
        return if (i == 0) self.regs[id] else self.regs2[id];
    }

    // 分到寄存器的成对的值写回它的两格（直接拿槽当内存用的地方：C 的实参、按字节的 bit_cast）
    pub fn sync_pair(self: *Sel, id: ir.Id) void {
        for i in [0..2) {
            if (self.cell_reg(id, i as u32)) |r| self.a.store(.q, self.cell(id, i as u32), r);
        }
    }

    // 值在内存里的那格（直接拿它当内存操作数的地方用：C 调用的实参）；分到寄存器的先写回槽里，常量（定义时不写槽，见 value 的 .int）
    // 这时才写：按两个 32 位的立即数，不动寄存器（这时参数寄存器可能已经装好了）
    pub fn synced_cell(self: *Sel, id: ir.Id) Mem {
        const m = self.cell(id, 0);
        if (self.reg_of(id)) |home| self.a.store(.q, m, home);
        if (self.xreg_of(id)) |x| self.a.fstore(true, m, x);
        if (self.const_of(id)) |v| {
            const bits = #bit_cast(u64, v);
            self.a.store_imm(.d, m, #bit_cast(i32, #trunc(u32, bits)));
            self.a.store_imm(.d, .{ .base = m.base, .index = m.index, .scale = m.scale, .disp = m.disp + 4, .symbol = m.symbol }, #bit_cast(i32, #trunc(u32, bits >> 32)));
        }
        return m;
    }

    // 存储被取了地址的值（address 的基址是槽、数组、可选、变体的）：得在内存里，不分寄存器。
    // 基址是 .value 的（指针、切片：地址是它指向的那块）只读它自己的格，可以在寄存器里
    fn address_taken(self: *Sel) []bool {
        const out = mem.alloc(self.arena.allocator(), bool, self.f.values.items.len);
        for *x in out { x.* = false; }
        for v in self.f.values.items {
            if (v.op != .address) continue;
            switch (v.op.address.base) {
                .slot, .array, .optional => |b| out[b] = true,
                .variant => |vb| out[vb.parent] = true,
                else => {},
            }
        }
        return out;
    }

    // 能分寄存器的成对的值：两格都是整数（第一格是浮点的走 xmm，不分）、不是 128 位的整数（按段算，直接读写槽）、没被取地址、
    // 槽没和别的值共用（share_slots：共用的拷贝不生成，分了寄存器就对不上了）
    fn pairs_in_regs(self: *Sel, taken: []const bool) []bool {
        const n = self.f.values.items.len;
        const out = mem.alloc(self.arena.allocator(), bool, n);
        for i in [0..n) {
            const k = self.kinds[i];
            out[i] = k == .pair and k.pair.fa == null and !taken[i] and self.slots[i] != 0 and !self.direct_zext[i]; // 128 位的整数也是（wide.bsl 经 get_cell / put_cell 读写；按内存读写的经 c_image / c_normalize 同步）
        }
        for i in [0..n) {
            const from = regalloc.copy_of(self.f, i) ?? continue;
            if (self.kinds[i] == .pair and self.kinds[from] == .pair and self.slots[i] == self.slots[from]) {
                out[i] = false;
                out[from] = false;
            }
        }
        return out;
    }

    // 能分寄存器的成对的值里第二格（长度、标志）从来不单独读的：只用第一格的读（.ptr、不查下标的地址的基址）。
    // 这样的只给第一格分寄存器（当一个格的值和单格的一起线性扫描，不再排在后面、常常分不到），第二格留在槽里
    fn ptr_only(self: *Sel, pairs: []const bool) []bool {
        const al = self.arena.allocator();
        const n = self.f.values.items.len;
        const out = mem.alloc(al, bool, n);
        for i in [0..n) { out[i] = pairs[i] and self.f.values.items[i].ty.data == .slice; }
        var ops = RawList(ir.Id){};
        defer ops.deinit(al);
        for blk in self.f.blocks.items {
            for id in blk.body.items {
                const op = self.f.values.items[id].op;
                ops.clear();
                ir.value_operands(self.f, id, &ops, al);
                for o in ops.items {
                    if (!out[o]) continue;
                    const first_only = switch (op) {
                        .ptr => true,
                        .address => |loc| (if (loc.base is .value b) b == o else false) and (loc.index == null or loc.index.! != o) and !(loc.index != null and loc.checked and self.env.checks),
                        else => false,
                    };
                    if (!first_only) out[o] = false;
                }
            }
            ops.clear();
            ir.term_operands(blk.end, &ops, al);
            for o in ops.items { out[o] = false; }
        }
        return out;
    }

    // 拷贝一类的 pair、agg（regalloc.copy_of：换个类型、换个名字）和源共用一块槽，不再一格格地拷：SSA 的值定义以后不变
    // （块参数每次跳进来重写，但按支配关系，块里拷出来的值到下一次跳进来时已经死了）。槽会被别的块复用的只有块内的临时值：
    // 结果在别的块里也用（专用的）时源也得是专用的。按块的顺序走，源（支配着结果）先定好
    // 反过来：结果是专用的、源是块内的临时值（多半是调用的结果、刚搭好的聚合）时，源直接用结果的槽——调用、sret 直接写到最后的地方。
    // 专用的槽只有结果的定义写；循环里源再定义时，按支配关系上一轮的结果已经死了。先做这一遍，再让拷贝的结果共用源的
    fn share_slots(self: *Sel, order: []const ir.Id, dedicated: []const bool) void {
        const al = self.arena.allocator();
        const moved = mem.alloc(al, bool, self.f.values.items.len); // 已经挪到别的结果的槽里的源
        for *m in moved { m.* = false; }
        for bb in order {
            for id in self.f.blocks.items[bb].body.items {
                const from = regalloc.copy_of(self.f, id) ?? continue;
                if (!self.same_shape(id, from) or self.slots[id] == 0 or self.slots[from] == 0) continue;
                if (dedicated[id] and !dedicated[from] and !moved[from]) {
                    self.slots[from] = self.slots[id];
                    moved[from] = true;
                }
            }
        }
        for bb in order {
            for id in self.f.blocks.items[bb].body.items {
                // 取聚合的一部分（字段、可选值 / 错误联合的载荷、联合的变体）：就是源的那一段，不拷（值定义以后不变）
                if (self.part_of(id)) |pt| {
                    if (self.slots[pt.base] == 0 or (dedicated[id] and !dedicated[pt.base])) continue;
                    self.slots[id] = self.slots[pt.base] + pt.off;
                    continue;
                }
                const from = regalloc.copy_of(self.f, id) ?? continue;
                if (!self.same_shape(id, from) or self.slots[from] == 0 or (dedicated[id] and !dedicated[from])) continue;
                self.slots[id] = self.slots[from];
            }
        }
    }

    // 结果是聚合、取的是聚合的源的一段：源和偏移
    const Part = struct { base: ir.Id, off: i32 };

    fn part_of(self: *Sel, id: ir.Id) ?Part {
        if (self.kinds[id] != .agg or self.slots[id] == 0) return null;
        const p: Part = switch (self.f.values.items[id].op) {
            .field => |fx| self.field_part(fx.base, fx.index) ?? return null,
            .payload => |x| .{ .base = x, .off = 0 },
            .unwrap => |u| .{ .base = u.value, .off = 0 },
            .project => |pj| .{ .base = pj.base, .off = self.payload_at(self.f.values.items[pj.base].ty) as i32 },
            else => return null,
        };
        return if (self.kinds[p.base] == .agg) p else null;
    }

    fn field_part(self: *Sel, base: ir.Id, index: u32) ?Part {
        const bt = self.f.values.items[base].ty;
        if (bt.data != .struct_) return null;
        return .{ .base, .off = types.field_offset(self.env.layout, bt.data.struct_, index) as i32 };
    }

    // 值 id 已经和 base 的那一段共用（part_of、share_slots）：不用拷
    fn shared_part(self: *const Sel, id: ir.Id, base: ir.Id, off: u32) bool {
        return self.slots[id] != 0 and self.slots[id] == self.slots[base] + off as i32;
    }

    // 两个 pair，或者一样大的两个 agg：槽可以共用
    fn same_shape(self: *Sel, a: ir.Id, b: ir.Id) bool {
        return switch (self.kinds[a]) {
            .pair => self.kinds[b] == .pair,
            .agg => |g| self.kinds[b] == .agg and self.kinds[b].agg.size == g.size,
            else => false,
        };
    }

    // 整个值从一个槽拷到另一个（同样的形状）；共用一块槽的（share_slots）什么都不用做
    pub fn copy(self: *Sel, dst: ir.Id, src: ir.Id) void {
        if ((self.kinds[dst] == .agg or self.kinds[dst] == .pair) and self.slots[dst] != 0 and self.slots[dst] == self.slots[src] and self.cell_reg(dst, 0) == null and self.cell_reg(src, 0) == null) return;
        if (self.kinds[dst] == .agg) {
            self.copy_bytes(self.storage(dst), self.storage(src), self.kinds[dst].agg.size);
            return;
        }
        if (self.kinds[dst] == .float) if (self.xreg_of(dst)) |d| { // 浮点在 xmm 里：直接读进它 / 直接写出去
            self.fget(true, d, src);
            return;
        };
        if (self.kinds[dst] == .float) if (self.xreg_of(src)) |s| {
            self.fput(true, dst, s);
            return;
        };
        if (cells(self.kinds[dst]) == 1) if (self.reg_of(dst)) |d| { // 分到寄存器的：直接读进它
            self.get_cell(d, src, 0);
            return;
        };
        if (cells(self.kinds[dst]) == 1 and self.kinds[dst] == .int and self.slots[dst] != 0) if (self.imm32(src)) |v| { // 常量写进槽：直接写立即数
            self.a.store_imm(.q, self.cell(dst, 0), v);
            return;
        };
        if (cells(self.kinds[dst]) == 2) {
            // 目标在寄存器里、源的第二格不在目标的第一个寄存器里：直接读进去（先写的那个不会盖掉还没读的）
            if (self.cell_reg(dst, 0)) |d0| if (self.cell_reg(dst, 1)) |d1| if (self.cell_reg(src, 1) == null or self.cell_reg(src, 1).! != d0) {
                self.get_cell(d0, src, 0);
                self.get_cell(d1, src, 1);
                return;
            };
            // 不然两格都读出来再写：块参数的两个寄存器可能正好是实参的那两个对调
            self.get_cell(.rax, src, 0);
            self.get_cell(.rcx, src, 1);
            self.put_cell(dst, 0, .rax);
            self.put_cell(dst, 1, .rcx);
            return;
        }
        for i in [0..cells(self.kinds[dst])) {
            self.get_cell(.rax, src, i as u32);
            self.put_cell(dst, i as u32, .rax);
        }
    }

    // 装得进 32 位的整数常量（当立即数用）
    fn imm32(self: *Sel, id: ir.Id) ?i32 {
        const v = self.const_of(id) ?? return null;
        return if (v >= -0x80000000 and v <= 0x7fffffff) v as i32 else null;
    }

    // 拷 n 个字节：小的按 8、4、2、1 字节展开（经 rax），大的调 memcpy（经 r10、r11 先算好两个地址：基址可能就是参数寄存器）
    // 16 字节以上的整段经 xmm0 一次 16 个（movdqu；调用点都不在 xmm0 还有用的时候：参数寄存器收完、放之前），剩下的经 rax
    pub fn copy_bytes(self: *Sel, dst: Mem, src: Mem, n: u32) void {
        if (n <= 256) {
            var at: u32 = 0;
            while (n - at >= 16) : (at += 16) {
                self.a.movdqu_load(.xmm0, .{ .base = src.base, .disp = src.disp + at as i32 });
                self.a.movdqu_store(.{ .base = dst.base, .disp = dst.disp + at as i32 }, .xmm0);
            }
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

    pub fn zero_bytes(self: *Sel, dst: Mem, n: u32) void {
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

    pub fn int_of(self: *Sel, id: ir.Id) !Int {
        return switch (self.kinds[id]) {
            .int => |k| k,
            .frame => ptr_int,
            .float => |fl| .{ .bits = if (fl.double) 64 else 32, .signed = false }, // 只在按位模式搬的地方（读写内存）
            else => self.no(fmt.alloc_print(self.arena.allocator(), $"operand kind {#tag_name(self.kinds[id])} in op {#tag_name(self.f.values.items[self.current].op)}")),
        };
    }

    // 寄存器里是 64 位算出来的结果：规整成 bits 位（截掉高位，再按符号扩展回 64 位）
    pub fn extend(self: *Sel, r: Reg, bits: u32, signed: bool) void {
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

    pub fn panic_label(self: *Sel, kind: PanicKind, msg: []const u8, span: Span) Label {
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
        self.current = id;
        if (self.merged.len != 0) { // 并成一条读的（combine.bsl）：中间的值不生成，根读一次
            if (self.skip[id]) return;
            if (self.merged[id]) |m| return combine.emit(self, id, m);
        }
        switch (v.op) {
            .param, .unit, .poison, .uninitialized => {},
            .bind => |b| { // 变量的绑定本身也是值（块参数、调用拿它）；调试信息里变量在它的家
                self.copy(id, b.value);
                if (self.homes.get(b.local)) |h| try self.store_value(self.frame_at(h), v.ty, id);
            },
            .ref => |x| self.copy(id, x),
            .freeze, .ptr_cast, .const_cast, .int_from_ptr, .ptr_from_int, .bool_to_int, .widen_error, .error_number, .assume_zero_end => |x| self.copy(id, x),
            .expect => |x| self.copy(id, x.cond),
            .int => |x| {
                if (huge(self, id)) |h| {
                    var rest = x; // 按段写，算术右移：超出 512 位的段是符号
                    for i in [0..h.limbs) {
                        self.a.mov_ri(.q, .rax, #bit_cast(i64, #trunc(u64, #bit_cast(u512, rest))));
                        self.a.store(.q, limb(self, self.storage(id), i as u32), .rax);
                        rest >>= 64;
                    }
                    return;
                }
                if (self.consts[id]) return; // 一个格的常量：用到的地方直接是立即数（get_cell），不写槽
                const d = self.dst(id);
                self.a.mov_ri(.q, d, #bit_cast(i64, #trunc(u64, #bit_cast(u512, x))));
                self.put(id, d);
                if (wide(self, id) != null) {
                    self.a.mov_ri(.q, .rax, #bit_cast(i64, #trunc(u64, #bit_cast(u512, x) >> 64)));
                    self.put_cell(id, 1, .rax);
                }
            },
            .float_bits => |bits| {
                if (self.kinds[id] != .float) return self.no("float constant kind");
                if (self.consts[id]) return; // 用到的地方从常量区读（fget）
                self.a.mov_ri(.q, .rax, #bit_cast(i64, #trunc(u64, bits)));
                self.put(id, .rax);
            },
            .int_to_float => |x| try self.int_to_float(id, x),
            .float_to_int_sat => |x| try self.float_to_int(id, x),
            .float_resize => |x| {
                const from = self.kinds[x];
                const to = self.kinds[id];
                if (from != .float or to != .float) return self.no("float resize kind");
                self.fget(from.float.double, .xmm0, x);
                if (from.float.double != to.float.double) self.a.float_resize(to.float.double, .xmm0, .xmm0);
                self.fput(to.float.double, id, .xmm0);
            },
            .bit_cast => |x| try self.bit_cast(id, x),
            .bool_ => |b| {
                if (self.consts[id]) return; // 同 .int 的常量
                const one: i64 = if (b) 1 else 0;
                const d = self.dst(id);
                self.a.mov_ri(.d, d, one);
                self.put(id, d);
            },
            .error_name => |name| {
                const d = self.dst(id);
                self.a.mov_ri(.d, d, self.env.error_code(self.env.ctx, name) as i64);
                self.put(id, d);
            },
            .bytes => |s| {
                const d0 = self.cell_reg(id, 0) ?? Reg.rax;
                self.a.lea(d0, Mem.global(self.env.module.string(s), 0));
                self.put_cell(id, 0, d0);
                if (self.cell_reg(id, 1)) |d1| {
                    self.a.mov_ri(.q, d1, s.len as i64);
                } else if (self.slots[id] != 0 and s.len <= 0x7fffffff) {
                    self.a.store_imm(.q, self.cell(id, 1), s.len as i32); // 长度直接写立即数
                } else {
                    self.a.mov_ri(.q, .rax, s.len as i64);
                    self.put_cell(id, 1, .rax);
                }
            },
            .fn_ref => |fd| {
                const sig = ir.callback(v.ty) ?? return self.no("fn_ref type");
                const d = self.dst(id);
                self.a.lea(d, Mem.global(self.env.module.symbol(self.env.fn_pointer(self.env.ctx, fd, sig)), 0));
                self.put(id, d);
            },
            .len, .closure_ctx => |x| {
                const d = self.dst(id);
                self.get_cell(d, x, 1);
                self.put(id, d);
            },
            .ptr => |x| {
                const d = self.dst(id);
                self.get_cell(d, x, 0);
                self.put(id, d);
            },
            .layout => |q| { // 没有值的类型（void）是 0（同 ops.layout_value）
                const empty = q.of.data == .void_ or q.of.data == .noreturn;
                const n: u32 = if (empty) 0 else if (q.align) self.align_of(q.of) else self.size_of(q.of);
                const d = self.dst(id);
                self.a.mov_ri(.q, d, n as i64);
                self.put(id, d);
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
                if (self.fusable(id)) { // 只给本块的分支用：分支直接测
                    self.fused = id;
                    return;
                }
                if (self.kinds[x] == .agg) {
                    const t = self.f.values.items[x].ty;
                    self.a.movzx(.q, .b, .rax, .{ .mem = self.at(self.storage(x), self.size_of(t.data.optional)) });
                } else if (self.kinds[x] == .int) {
                    self.get(.rax, x);
                    self.a.test_rr(.q, .rax, .rax);
                    self.a.setcc(.ne, .rax);
                } else self.get_cell(.rax, x, 1);
                self.put_int(id, .rax, 8, false); // setcc 只写了 al：一条 movzx 扩进结果
            },
            .unwrap => |u| {
                if (self.kinds[u.value] == .agg) {
                    const t = self.f.values.items[u.value].ty;
                    if (u.checked) {
                        self.a.movzx(.q, .b, .rax, .{ .mem = self.at(self.storage(u.value), self.size_of(t.data.optional)) });
                        self.a.test_rr(.q, .rax, .rax);
                        self.a.jcc(.e, self.panic_label(.plain, "unwrapped an empty optional ('.!')", v.span));
                    }
                    if (self.kinds[id] == .agg and self.shared_part(id, u.value, 0)) return;
                    try self.load_from(id, v.ty, self.storage(u.value));
                    return;
                }
                const pair = self.kinds[u.value] == .pair;
                if (u.checked) {
                    const r = self.cell_in_reg(u.value, if (pair) 1 else 0, .rax);
                    self.a.test_rr(.q, r, r);
                    self.a.jcc(.e, self.panic_label(.plain, if (pair) "unwrapped an empty optional ('.!')" else "unwrapped a null pointer ('.!')", v.span));
                }
                const d = self.dst(id);
                self.get_cell(d, u.value, 0);
                self.put(id, d);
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
                    self.put_int(id, .rax, 8, false); // setcc 只写了 al
                } else self.put(id, .rax); // 错误编号（u16）照原样
            },
            .payload => |x| {
                if (self.kinds[x] == .agg) {
                    if (self.kinds[id] == .agg and self.shared_part(id, x, 0)) return;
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
                const et = (elems_of(v.ty) ?? return self.no("array of a non-array")).elem;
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
                const off = types.field_offset(self.env.layout, st, fx.index) as u32;
                if (self.kinds[id] == .agg and self.shared_part(id, fx.base, off)) return;
                try self.load_from(id, st.fields.items[fx.index].ty, self.at(self.storage(fx.base), off));
            },
            .array_item => |ax| {
                const bt = self.f.values.items[ax.base].ty;
                const es = elems_of(bt) ?? return self.no("item of a non-array");
                if (self.kinds[ax.base] != .agg) return self.no("item of a non-array");
                const et = es.elem;
                self.get(.rcx, ax.index);
                if (ax.checked and self.env.checks) self.bounds(.rcx, es.len, v.span);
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
            .tag_at => |x| { // 按地址读联合的标签（在开头）：地址的值就是指针
                const t = self.f.values.items[x].ty;
                if (t.data != .union_) return self.no("tag of a non-union");
                try self.load_from(id, t.data.union_.tag.!, Mem.at(self.in_reg(x, .rdx), 0));
            },
            .project => |pj| {
                const t = self.f.values.items[pj.base].ty;
                if (t.data != .union_ or self.kinds[pj.base] != .agg) return self.no("project of a non-union");
                self.a.lea(.rdx, self.storage(pj.base));
                if (pj.checked and self.env.checks) try self.check_variant(t, pj.index, v.span);
                if (self.kinds[id] == .agg and self.shared_part(id, pj.base, self.payload_at(t))) return;
                try self.load_from(id, t.data.union_.variants.items[pj.index].payload, Mem.at(.rdx, self.payload_at(t) as i32));
            },
            .iface => |it| { // 接口值：（上下文, 函数表）
                self.get(.rax, it.context);
                self.put_cell(id, 0, .rax);
                self.a.lea(.rax, Mem.global(iface_table(self.cx(), it.table, it.slots), 0));
                self.put_cell(id, 1, .rax);
            },
            .enum_name => |x| try self.enum_name(id, x),
            .error_text => |x| { // 错误名：表里第 code 项（同 ops.error_text）
                self.get(.rcx, x);
                self.a.shift_ri(.shl, .q, .rcx, 4);
                self.a.lea(.rdx, Mem.global(error_slices(self.cx()), 0));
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
                const init: ?ir.Id = if (s.local.is_param) self.param_value(s.local) else s.init;
                if (init) |src| {
                    try self.store_value(self.frame_at(self.slots[id]), v.ty, src);
                } else if (self.env.checks) {
                    self.fill_bytes(self.frame_at(self.slots[id]), self.kinds[id].frame.size, 0xAA);
                }
            },
            .static_slice => |arr| {
                self.a.lea(.rax, Mem.global(const_array(self.cx(), arr) ?? self.env.module.symbol(self.env.const_array(self.env.ctx, arr)), 0)); // 收不了的常量请 LLVM 那边建（data.bsl）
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
            .address => |loc| if (self.kinds[id] == .frame) {
                // 局部变量存储的整个地址：用到时现算（run 里换成 .frame 的）
            } else if (self.fold_address(id, loc)) |fa| {
                self.folded = id;
                self.folded_off = fa.off;
                self.folded_index = fa.index;
                self.folded_scale = fa.scale;
            } else try self.address(id, loc, v.span),
            .load => |addr| try self.load_value(id, v.ty, self.mem_of(addr)),
            .store => |st| try self.store_value(self.mem_of(st.address), self.f.values.items[st.value].ty, st.value),
            .offset => |o| {
                const elem = v.ty.data.pointer.elem;
                const d = self.dst(id);
                if (self.const_offset(o.count, self.size_of(elem), false)) |off| { // 常量个元素：直接加减 个数 * 大小（结果直接算进分到的寄存器）
                    self.get(d, o.base);
                    if (off != 0) self.a.alu_ri(if (o.subtract) .sub else .add, .q, d, off);
                    self.put(id, d);
                    return;
                }
                self.get(.rax, o.base);
                self.get(.rcx, o.count);
                self.scale(.rcx, self.size_of(elem));
                self.a.alu_rr(if (o.subtract) .sub else .add, .q, .rax, .rcx);
                self.put(id, .rax);
            },
            .slice => |s| self.slice(id, s, v),
            .resize => |x| if (!self.direct_zext[id]) try self.resize(id, x.value, x.checked, v.span),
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
            .cmp => |x| if (self.fusable(id)) {
                self.fused = id;
            } else try self.compare(id, x),
            .call => |x| try self.call(id, x),
            .trace => |begin| self.trace(begin, v.span),
            .numeric => |x| try self.numeric(id, x.op, x.args),
            .asm => |x| try inline_asm(self, id, x.template, x.constraints, x.args),
            .intrinsic => |c| try self.intrinsic(id, c, v.span),
            else => return self.no_op(#tag_name(v.op)),
        }
    }

    // 目标 CPU 档一定有这个特性
    fn has_feature(self: *const Sel, name: []const u8) bool {
        for f in self.env.cpu_features {
            if (f == name) return true;
        }
        return false;
    }

    // #clmul（同 llvm.clmul：无进位乘的低 N 位）：64 位以内的一条 pclmulqdq 取低 64 位；128 位的低 128 位 =
    // a低·b低 ^ ((a低·b高 ^ a高·b低) << 64)（两段在内存里挨着：Linux 成对的两格、Windows 的存储）
    fn clmul(self: *Sel, id: ir.Id, args: []const ir.Id) !void {
        if (self.kinds[id] == .int) {
            self.get(.rax, args[0]);
            self.get(.rcx, args[1]);
            self.a.gpr_to_xmm(.q, .xmm0, .rax);
            self.a.gpr_to_xmm(.q, .xmm1, .rcx);
            self.a.pclmulqdq(.xmm0, .xmm1, 0);
            self.a.xmm_to_gpr(.q, .rax, .xmm0);
            const k = self.kinds[id].int;
            self.put_int(id, .rax, k.bits, k.signed);
            return;
        }
        if (!exactly_128(self, id)) return self.no("clmul width");
        const a = try c_image(self, args[0]); // 分到寄存器的两格先写回槽
        const b = try c_image(self, args[1]);
        self.a.movdqu_load(.xmm0, a);
        self.a.movdqu_load(.xmm1, b);
        self.a.fmov(.xmm2, .xmm0);
        self.a.pclmulqdq(.xmm2, .xmm1, 0x00); // a低·b低
        self.a.fmov(.xmm3, .xmm0);
        self.a.pclmulqdq(.xmm3, .xmm1, 0x10); // a低·b高
        self.a.pclmulqdq(.xmm0, .xmm1, 0x01); // a高·b低
        self.a.pxor(.xmm3, .xmm0);
        self.a.pslldq(.xmm3, 8);
        self.a.pxor(.xmm2, .xmm3);
        self.a.movdqu_store(try c_image(self, id), .xmm2);
        c_normalize(self, id); // 分到寄存器的从写好的两格读回去
    }

    // 放数据的环境（data.bsl）
    pub fn cx(self: *Sel) Cx {
        return .{ .env = &self.env, .arena = self.arena };
    }

    // 同样大小的值之间（#bit_cast）：位模式原样（结果是整数时按它的符号规整）
    fn bit_cast(self: *Sel, id: ir.Id, x: ir.Id) !void {
        const fk = self.kinds[x];
        const tk = self.kinds[id];
        if (cells(fk) != 1 or cells(tk) != 1) { // 有一边是聚合（[8]u8 ⇄ u64、结构体 ⇄ 整数、向量这些）：按内存里的样子拷
            self.copy_bytes(try c_image(self, id), try c_image(self, x), self.size_of(self.f.values.items[id].ty));
            c_normalize(self, id);
            return;
        }
        self.get(.rax, x);
        if (tk == .int) self.put_int(id, .rax, tk.int.bits, tk.int.signed) else self.put(id, .rax);
    }

    // 别的内建（同 intrinsics.emit）：标量的 #select（向量的由 scalarize.bsl 拆成按分量的）、#load / #store、#bit_cast、
    // #black_box、#expect、#bounds、#breakpoint、MXCSR 的读写；别的退回 LLVM
    fn intrinsic(self: *Sel, id: ir.Id, c: ir.Intrinsic, span: Span) !void {
        switch (c.op) {
            .vec_load, .vec_store => try self.vec_access(id, c, span),
            .bit_cast => try self.bit_cast(id, c.args[0]),
            .black_box, .expect => self.copy(id, c.args[0]), // 不优化，原样就是不知道的值；#expect 只是给优化器的提示
            .bounds => { // 下标 < 长度（debug 档查），值是下标
                if (self.env.checks) {
                    self.get(.rcx, c.args[0]);
                    self.get(.r11, c.args[1]);
                    self.bounds_r11(.rcx, span);
                }
                self.copy(id, c.args[0]);
            },
            .breakpoint => self.a.int3(), // 同 llvm.debugtrap
            .aes_round, .aes_last_round, .aes_inv_round, .aes_inv_last_round, .aes_inv_mix, .aes_keygen_assist => { // AES-NI（同 LLVM：直接用指令，std 先查过 CPU）
                self.a.movdqu_load(.xmm0, self.storage(c.args[0]));
                switch (c.op) {
                    .aes_inv_mix => self.a.aes(.imc, .xmm0, .xmm0),
                    .aes_keygen_assist => self.a.aeskeygenassist(.xmm0, .xmm0, #trunc(u8, #bit_cast(u512, c.consts[1] ?? return self.no("aes_keygen_assist round constant")))),
                    else => {
                        self.a.movdqu_load(.xmm1, self.storage(c.args[1]));
                        const op: AesOp = switch (c.op) {
                            .aes_round => .enc,
                            .aes_last_round => .enc_last,
                            .aes_inv_round => .dec,
                            else => .dec_last,
                        };
                        self.a.aes(op, .xmm0, .xmm1);
                    },
                }
                self.a.movdqu_store(self.storage(id), .xmm0);
            },
            .clmul => try self.clmul(id, c.args),
            .cpu_supports => { // 读 compiler-rt 启动时填的 __cpu_model / __cpu_features2（同 intrinsics.cpu_supports；CPU 档一定有的检查时折成 true 了）
                const bit = cpu_feature_bit(c.text) ?? {
                    self.a.alu_rr(.xor, .d, .rax, .rax);
                    self.put(id, .rax);
                    return;
                };
                const word = bit / 32;
                const at = if (word == 0) Mem.global(self.env.module.symbol("__cpu_model"), 12) else Mem.global(self.env.module.symbol("__cpu_features2"), ((word - 1) * 4) as i32);
                self.a.load(.d, .rax, at);
                self.a.mov_ri(.d, .rcx, ((1 as u64) << ((bit % 32) as u6)) as i64);
                self.a.alu_rr(.and_, .d, .rax, .rcx);
                self.a.alu_rr(.cmp, .d, .rax, .rcx);
                self.a.setcc(.e, .rax);
                self.put_int(id, .rax, 8, false);
            },
            .read_mxcsr => { // 经临时区（块参数的平行复制才用它，这时空着）
                self.a.stmxcsr(self.frame_at(self.temp));
                self.a.load(.d, .rax, self.frame_at(self.temp));
                self.put(id, .rax);
            },
            .write_mxcsr => {
                self.get(.rax, c.args[0]);
                self.a.store(.d, self.frame_at(self.temp), .rax);
                self.a.ldmxcsr(self.frame_at(self.temp));
            },
            .select => { // 一个格的值（整数、浮点的位模式）：条件是 0 的取第二个
                if (cells(self.kinds[id]) != 1 or self.kinds[c.args[0]] != .int) return self.no("select of this kind");
                self.get(.rax, c.args[1]);
                self.get(.rcx, c.args[2]);
                self.get(.rdx, c.args[0]);
                self.a.test_rr(.d, .rdx, .rdx);
                self.a.cmov(.e, .q, .rax, .rcx);
                self.put(id, .rax);
            },
            else => return self.no(fmt.alloc_print(self.arena.allocator(), $"op intrinsic {#tag_name(c.op)}")),
        }
    }

    // #load / #store（同 intrinsics.load_store）：向量在内存里就是分量一个挨一个，直接拷；切片的 debug 档查够不够长，
    // _aligned 的查地址按向量的大小（取 2 的幂）对齐。矩阵带步长的退回 LLVM
    fn vec_access(self: *Sel, id: ir.Id, c: ir.Intrinsic, span: Span) !void {
        const load = c.op == .vec_load;
        const vt = if (load) self.f.values.items[id].ty else self.f.values.items[c.args[1]].ty;
        const vi = vt.data.vector;
        const at: usize = if (load) 1 else 2; // 标志在这一格（1 aligned、2 nontemporal），后面跟着的是矩阵的步长
        if (c.args.len > at + 1) return self.no("strided #load / #store");
        const flags = c.consts[at] ?? return self.no("#load / #store flags");
        const size = self.size_of(vi.elem) * (vi.len as u32);
        self.get_cell(.r11, c.args[0], 0);
        if (self.env.checks) {
            if (self.f.values.items[c.args[0]].ty.data == .slice) {
                self.get_cell(.rcx, c.args[0], 1);
                self.a.alu_ri(.cmp, .q, .rcx, vi.len as i32);
                self.a.jcc(.b, self.panic_label(.plain, if (load) "#load: the slice is shorter than the vector" else "#store: the slice is shorter than the vector", span));
            }
            if (flags & 1 != 0) {
                var al: u32 = 1;
                while (al < size) al *= 2;
                self.a.mov_rr(.q, .rcx, .r11);
                self.a.alu_ri(.and_, .q, .rcx, (al - 1) as i32);
                self.a.jcc(.ne, self.panic_label(.plain, "the address isn't aligned for the vector (#load_aligned / #store_aligned)", span));
            }
        }
        if (load) self.copy_bytes(self.storage(id), Mem.at(.r11, 0), size) else self.copy_bytes(Mem.at(.r11, 0), self.storage(c.args[1]), size);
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

    pub fn load_int(self: *Sel, r: Reg, t: *Type, k: Int, m: Mem) !void {
        const w = try self.mem_width(t);
        if (w == .q) {
            self.a.load(.q, r, m);
        } else if (k.signed) {
            self.a.movsx(.q, w, r, .{ .mem = m });
        } else {
            self.a.movzx(.q, w, r, .{ .mem = m });
        }
        // 内存里多出来的位（u3 这种）不保证是干净的；位数正好是读的宽度时 movzx / movsx / movl 已经扩好了
        const wb: u32 = switch (w) {
            .b => 8,
            .w => 16,
            .d => 32,
            .q => 64,
        };
        if (k.bits != wb) self.extend(r, k.bits, k.signed);
    }

    fn store_int(self: *Sel, m: Mem, t: *Type, r: Reg) !void {
        const w = try self.mem_width(t);
        self.a.store(w, m, r);
    }

    // m 偏 n 个字节
    pub fn at(self: *Sel, m: Mem, n: u32) Mem {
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
                if (self.kinds[input] == .pair or self.kinds[input] == .agg) {
                    if (!hash_wide(self, input)) return self.no("hash of a wide int");
                } else {
                    const k = try self.int_of(input);
                    self.get(.rax, input);
                    self.extend(.rax, k.bits, false);
                }
                self.hash_u64();
            },
            .f64_ => {
                if (self.kinds[input] != .float) return self.no("hash of a wide float");
                self.fget(self.kinds[input].float.double, .xmm0, input);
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

    // ------------------------------------------------------------ 比 128 位宽的整数（i256、i512 这些；Windows 上 128 位的也是，同 emit.by_ref）：值在一块存储里（kind 是 agg），
    // 64 位一段、小端，最高段按自己的符号扩展（同 LLVM 的 iN 在内存里）。加减、按位、比较逐段展开（进位、借位接着走），
    // 乘、除、移位调 std.core.math.soft_int_abi 的 bs_wide_*（不够 64 位整数倍的，算完再规整最高段）

    // 整数值的样子（段数按 64 位一段）
    pub fn int_shape(self: *Sel, id: ir.Id) ?Huge {
        if (huge(self, id)) |h| return h;
        if (wide(self, id)) |signed| return .{ .bits = 128, .signed, .limbs = 2 };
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
                self.put_int(id, .rax, k.bits, k.signed);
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

    pub fn payload_at(self: *Sel, t: *Type) u32 {
        return types.union_payload_offset(self.env.layout, t) as u32;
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
        self.bounds_r11(r, span);
    }

    // 长度已经在 r11 里
    fn bounds_r11(self: *Sel, r: Reg, span: Span) void {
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
                canon(self, id);
            },
            .float => |fl| {
                if (self.xreg_of(id)) |x| { // 在 xmm 里：直接读进去
                    self.a.fload(fl.double, x, m);
                    return;
                }
                self.a.load(if (fl.double) .q else .d, .rax, m);
                self.put(id, .rax);
            },
            .int => |k| { // 分到寄存器的直接读进它
                const d = self.reg_of(id) ?? Reg.rax;
                try self.load_int(d, t, k, m);
                self.put(id, d);
            },
            .pair => |p| {
                const parts = try self.pair_parts(t, p);
                const m1 = self.at(m, parts.b_at as u32);
                // 两格都分到了寄存器：直接读进去，m 的基址（或下标）正是其中一个的那格放后面读（地址并进来时指针的区间在地址那里就结束了）
                if (self.cell_reg(id, 0)) |d0| if (self.cell_reg(id, 1)) |d1| if (!(uses_reg(m, d0) and uses_reg(m, d1))) {
                    if (uses_reg(m, d0)) {
                        try self.load_int(d1, parts.b_ty, p.b, m1);
                        try self.load_int(d0, parts.a_ty, p.a, m);
                    } else {
                        try self.load_int(d0, parts.a_ty, p.a, m);
                        try self.load_int(d1, parts.b_ty, p.b, m1);
                    }
                    return;
                };
                // 不然两格都读出来再写
                try self.load_int(.rax, parts.a_ty, p.a, m);
                try self.load_int(.rcx, parts.b_ty, p.b, m1);
                self.put_cell(id, 0, .rax);
                self.put_cell(id, 1, .rcx);
            },
            else => return self.no("load of an aggregate"),
        }
    }

    fn store_value(self: *Sel, m: Mem, t: *Type, src: ir.Id) !void {
        switch (self.kinds[src]) {
            .agg => |g| self.copy_bytes(m, self.storage(src), g.size),
            .float => |fl| {
                if (self.xreg_of(src)) |x| {
                    self.a.fstore(fl.double, m, x);
                    return;
                }
                self.get(.rax, src);
                self.a.store(if (fl.double) .q else .d, m, .rax);
            },
            .int => { // 常量直接写立即数，分到寄存器的直接写出去
                if (self.imm32(src)) |v| {
                    self.a.store_imm(try self.mem_width(t), m, v);
                    return;
                }
                try self.store_int(m, t, self.in_reg(src, .rax));
            },
            .pair => |p| {
                const parts = try self.pair_parts(t, p);
                try self.store_int(m, parts.a_ty, self.cell_in_reg(src, 0, .rax));
                try self.store_int(self.at(m, parts.b_at as u32), parts.b_ty, self.cell_in_reg(src, 1, .rax));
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
    // 直接算进结果分到的寄存器 d（没分到是 rax）：d 可能正是基址、下标这次最后一次用的寄存器，先读下标、再写 d
    fn address(self: *Sel, id: ir.Id, loc: ir.Address, span: Span) !void {
        var elem: *Type = undefined;
        var d = self.dst(id);
        switch (loc.base) {
            .slot => |s| {
                elem = self.f.values.items[s].ty;
                self.a.lea(d, self.frame_at(self.slots[s]));
            },
            .global => |g| {
                elem = g.ty.!;
                const sym = self.env.module.symbol(self.env.global_name(self.env.ctx, g));
                if (g.is_threadlocal) {
                    d = .rax;
                    if (self.env.windows) {
                        self.a.tls_windows(.rax, .r11, self.env.module.symbol("_tls_index"), sym);
                    } else { // 程序静态链接：local-exec（同 LLVM 的 PIE Level 2）
                        self.a.thread_pointer(.rax);
                        self.a.lea_tpoff(.rax, .rax, sym);
                    }
                } else self.a.lea(d, Mem.global(sym, 0));
            },
            .value => |b| {
                const t = self.f.values.items[b].ty;
                elem = ir.element(t) ?? return self.no("address base");
                if (t.data == .gpu_buffer) return self.no("gpu buffer");
                if (loc.index) |index| {
                    if (self.const_offset(index, self.size_of(elem), loc.checked and self.env.checks and t.data == .slice)) |off| { // 常量下标：基址 + 下标 * 大小
                        self.get_cell(d, b, 0);
                        if (off != 0) self.a.alu_ri(.add, .q, d, off);
                    } else {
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
                        const es = self.size_of(elem);
                        if (es == 1 or es == 2 or es == 4 or es == 8) { // 一条 lea d, [基址 + 下标 * 大小]（基址在寄存器里就直接用）
                            const base = self.cell_in_reg(b, 0, .rdx);
                            self.a.lea(d, .{ .base = base, .index = .rcx, .scale = #trunc(u8, es) });
                        } else {
                            self.scale(.rcx, es);
                            self.get_cell(d, b, 0);
                            self.a.alu_rr(.add, .q, d, .rcx);
                        }
                    }
                } else self.get_cell(d, b, 0);
            },
            .variant => |vb| { // 联合（的存储）里第 index 个变体的载荷：debug 档查它是不是现在的（同 ops.variant_addr）
                const t = self.f.values.items[vb.parent].ty;
                if (t.data != .union_) return self.no("variant base");
                elem = t.data.union_.variants.items[vb.index].payload;
                self.get(.rdx, vb.parent);
                if (loc.checked and self.env.checks) try self.check_variant(t, vb.index, span);
                self.a.lea(d, Mem.at(.rdx, self.payload_at(t) as i32));
            },
            .array => |b| { // 数组（的存储）里的第 i 个（同 ops.array_element：debug 档查下标）
                const t = self.f.values.items[b].ty;
                const es = elems_of(t) ?? return self.no("element address of a non-array");
                elem = es.elem;
                const index = loc.index ?? return self.no("array base without index");
                if (self.const_offset(index, self.size_of(elem), loc.checked and self.env.checks and !self.const_below(index, es.len))) |off| {
                    self.get(d, b);
                    if (off != 0) self.a.alu_ri(.add, .q, d, off);
                } else {
                    self.get(.rcx, index);
                    if (loc.checked and self.env.checks) self.bounds(.rcx, es.len, span);
                    self.scale(.rcx, self.size_of(elem));
                    self.get(d, b);
                    self.a.alu_rr(.add, .q, d, .rcx);
                }
            },
            .optional => |b| { // 可选值（的存储）里的载荷：checked 时两档都查有没有（同 ops.optional_addr）
                const t = self.f.values.items[b].ty;
                const payload = t.data.optional;
                if (payload.data == .pointer) return self.no("optional pointer base");
                elem = payload;
                self.get(d, b);
                if (loc.checked) {
                    self.a.movzx(.d, .b, .rcx, .{ .mem = Mem.at(d, self.size_of(payload) as i32) });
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
            if (off != 0) self.a.alu_ri(.add, .q, d, off as i32);
            elem = s.fields.items[n].ty;
        }
        self.put(id, d);
    }

    // 除以常量（不是 0、有符号的不是 ±1、不是最小值）：2 的幂移位，别的乘魔数取高位再移位（mc/divide.bsl）；余数 = n - 商 * d。
    // 按 64 位算（值在寄存器里已经按自己的符号扩好），商、余数不会溢出，不用查
    fn div_by_const(self: *Sel, id: ir.Id, x: ir.Binary, k: Int) bool {
        const c = if (self.f.values.items[x.rhs].op is .int v) v else return false;
        if (c == 0 or c == 1) return false;
        if (k.signed and (c == -1 or c < -(1 as i512 << 63) + 1 or c > (1 as i512 << 63) - 1)) return false;
        if (!k.signed and (c < 0 or c > (~(0 as u64) as i512))) return false;
        self.get(.rcx, x.lhs); // n
        if (k.signed) {
            const d = #trunc(i64, c);
            const ad: u64 = if (d < 0) (0 -% #bit_cast(u64, d)) else #bit_cast(u64, d);
            if (divide.log2_exact(ad)) |sh| { // (n + (n < 0 ? 2^sh - 1 : 0)) >> sh，除数是负的再取负
                self.a.mov_rr(.q, .rax, .rcx);
                self.a.shift_ri(.sar, .q, .rax, 63);
                self.a.shift_ri(.shr, .q, .rax, #trunc(u8, 64 - sh));
                self.a.alu_rr(.add, .q, .rax, .rcx);
                self.a.shift_ri(.sar, .q, .rax, #trunc(u8, sh));
                if (d < 0) self.a.unary(.neg, .q, .{ .reg = 0 });
            } else {
                const m = divide.signed(d);
                self.a.mov_ri(.q, .rax, m.magic);
                self.a.unary(.imul, .q, .{ .reg = 1 }); // rdx:rax = magic * n（有符号）
                self.a.mov_rr(.q, .rax, .rdx);
                if (d > 0 and m.magic < 0) self.a.alu_rr(.add, .q, .rax, .rcx);
                if (d < 0 and m.magic > 0) self.a.alu_rr(.sub, .q, .rax, .rcx);
                if (m.shift != 0) self.a.shift_ri(.sar, .q, .rax, #trunc(u8, m.shift));
                self.a.mov_rr(.q, .rdx, .rax);
                self.a.shift_ri(.shr, .q, .rdx, 63);
                self.a.alu_rr(.add, .q, .rax, .rdx);
            }
        } else {
            const d = #trunc(u64, #bit_cast(u512, c));
            if (divide.log2_exact(d)) |sh| {
                self.a.mov_rr(.q, .rax, .rcx);
                if (x.op == .rem) { // 余数就是低 sh 位
                    if (sh <= 31) {
                        self.a.alu_ri(.and_, .q, .rax, #trunc(i32, (1 as i64 << sh) - 1));
                    } else {
                        self.a.mov_ri(.q, .rdx, #bit_cast(i64, d - 1));
                        self.a.alu_rr(.and_, .q, .rax, .rdx);
                    }
                    self.extend(.rax, k.bits, k.signed);
                    self.put(id, .rax);
                    return true;
                }
                self.a.shift_ri(.shr, .q, .rax, #trunc(u8, sh));
            } else {
                const m = divide.unsigned(d);
                self.a.mov_ri(.q, .rax, #bit_cast(i64, m.magic));
                self.a.unary(.mul, .q, .{ .reg = 1 }); // rdx = 高 64 位
                if (!m.add) {
                    self.a.mov_rr(.q, .rax, .rdx);
                    if (m.shift != 0) self.a.shift_ri(.shr, .q, .rax, #trunc(u8, m.shift));
                } else {
                    self.a.mov_rr(.q, .rax, .rcx);
                    self.a.alu_rr(.sub, .q, .rax, .rdx);
                    self.a.shift_ri(.shr, .q, .rax, 1);
                    self.a.alu_rr(.add, .q, .rax, .rdx);
                    if (m.shift > 1) self.a.shift_ri(.shr, .q, .rax, #trunc(u8, m.shift - 1));
                }
            }
        }
        if (x.op == .rem) { // n - 商 * d
            self.a.mov_ri(.q, .rdx, if (k.signed) #trunc(i64, c) else #bit_cast(i64, #trunc(u64, #bit_cast(u512, c))));
            self.a.imul_rr(.q, .rax, .rdx);
            self.a.mov_rr(.q, .rdx, .rcx);
            self.a.alu_rr(.sub, .q, .rdx, .rax);
            self.a.mov_rr(.q, .rax, .rdx);
        }
        self.extend(.rax, k.bits, k.signed);
        self.put(id, .rax);
        return true;
    }

    // 值是放得进 i64 的整数常量时给出它（const_of 只认一个格、不写槽的那些）
    fn int_const(self: *const Sel, id: ir.Id) ?i64 {
        const k = if (self.f.values.items[id].op is .int v) v else return null;
        return if (k >= -(1 as i512 << 63) and k < (1 as i512 << 63)) #trunc(i64, k) else null;
    }

    // 下标是常量、不用在运行时查时，下标 * 大小（放得进 32 位的立即数）
    fn const_offset(self: *const Sel, index: ir.Id, size: u32, needs_check: bool) ?i32 {
        if (needs_check) return null;
        const k = if (self.f.values.items[index].op is .int v) v else return null;
        const off = k * (size as i512);
        return if (off >= 0 and off <= 0x7fffffff) #trunc(i32, off) else null;
    }

    // 常量下标在数组的长度以内（编译期就知道不越界：不用查）
    fn const_below(self: *const Sel, index: ir.Id, len: u64) bool {
        const k = if (self.f.values.items[index].op is .int v) v else return false;
        return k >= 0 and k < (len as i512);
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
        if (huge(self, id) != null or huge(self, from) != null) return resize_huge(self, id, from, checked, span);
        if (wide(self, id) != null or wide(self, from) != null) return resize_wide(self, id, from, checked, span);
        const fk = try self.int_of(from);
        const tk = try self.int_of(id);
        const check = checked and self.env.checks;
        // 规整的值（按自己的位数扩到 64 位）变宽、符号不变或者从无符号来：64 位的样子不变，就是拷贝
        const same = tk.bits >= fk.bits and (!fk.signed or tk.signed);
        if (same and !(check and fk.signed != tk.signed and tk.bits == fk.bits)) return self.copy(id, from);
        const d = self.reg_of(id) ?? Reg.rax;
        self.get(d, from);
        if (check) {
            // 截断的看截完扩回来是不是原值；符号不同的看是不是负数（同 ops.resize）
            if (tk.bits < fk.bits) {
                self.check_fits(d, tk.bits, tk.signed, "integer cast doesn't fit", span);
            } else if (fk.signed and !tk.signed) {
                self.a.test_rr(.q, d, d);
                self.a.jcc(.s, self.panic_label(.plain, "integer cast doesn't fit", span));
            } else if (!fk.signed and tk.signed and tk.bits == fk.bits) {
                self.check_fits(d, tk.bits, true, "integer cast doesn't fit", span);
            }
        }
        self.extend(d, tk.bits, tk.signed);
        self.put(id, d);
    }

    // 加减、位运算：直接在结果的寄存器里算（没分到寄存器的在 rax）：mov 结果, 左; op 结果, 右（右边是立即数或者先放进 rcx——
    // 结果可能和死在这里的右边分到同一个寄存器）。以前一律 mov rax, 左; mov rcx, 右; op; mov 结果, rax
    fn simple_binary(self: *Sel, id: ir.Id, x: ir.Binary, k: Int, span: Span) void {
        const d = self.reg_of(id) ?? Reg.rax;
        const imm = self.imm32(x.rhs);
        // 右边已经在别的寄存器里：直接用（和结果同一个寄存器的要先挪进 rcx：mov 结果, 左 会盖掉它）
        var rhs: Reg = .rcx;
        if (imm == null) {
            if (self.reg_of(x.rhs)) |r| (if (r != d) {
                rhs = r;
            } else self.get(.rcx, x.rhs)) else self.get(.rcx, x.rhs);
        }
        self.get(d, x.lhs);
        const op: Asm.Alu = switch (x.op) {
            .add, .add_wrap => .add,
            .sub, .sub_wrap => .sub,
            .band => .and_,
            .bor => .or_,
            else => .xor,
        };
        const arith = x.op == .add or x.op == .sub or x.op == .add_wrap or x.op == .sub_wrap;
        // 无符号 32 位的加减：32 位的指令本来就把高 32 位清零（结果是规整的），溢出就是进位 / 借位
        if (arith and k.bits == 32 and !k.signed) {
            if (imm) |v| self.a.alu_ri(op, .d, d, v) else self.a.alu_rr(op, .d, d, rhs);
            if ((x.op == .add or x.op == .sub) and self.env.checks) self.a.jcc(.b, self.panic_label(.plain, "integer overflow", span));
            return self.put(id, d);
        }
        if (imm) |v| self.a.alu_ri(op, .q, d, v) else self.a.alu_rr(op, .q, d, rhs);
        if (arith) { // 位运算的结果本来就是规整的
            if ((x.op == .add or x.op == .sub) and self.env.checks) {
                if (k.bits == 64) {
                    self.a.jcc(if (k.signed) .o else .b, self.panic_label(.plain, "integer overflow", span));
                } else {
                    self.check_fits(d, k.bits, k.signed, "integer overflow", span);
                }
            }
            self.extend(d, k.bits, k.signed);
        }
        self.put(id, d);
    }

    fn binary(self: *Sel, id: ir.Id, x: ir.Binary, span: Span) !void {
        if (self.is_native(id)) return vector_binary(self, id, x);
        if (x.checked) return self.checked_op(id, x, span);
        if (huge(self, id)) |h| {
            const checked = self.env.checks and (x.op == .add or x.op == .sub or x.op == .mul);
            const over: ?Label = if (checked) self.panic_label(.plain, "integer overflow", span) else null;
            return binary_huge(self, self.storage(id), x, h, over, span);
        }
        if (wide(self, id)) |signed| return binary_wide(self, id, x, signed, span);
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
            // 结果直接算进它分到的 xmm（没分到用 xmm0）；右边在 xmm 里就直接用。结果的寄存器正好是右边的：可交换的换两边，不然右边先拷进 xmm1
            const dst = self.xreg_of(id) ?? Xmm.xmm0;
            var lhs = x.lhs;
            var rhs = x.rhs;
            if (self.in_xmm(rhs, dst) and !self.in_xmm(lhs, dst) and (op == .add or op == .mul)) {
                lhs = x.rhs;
                rhs = x.lhs;
            }
            var r = self.xreg_of(rhs) ?? Xmm.xmm1;
            if (r == dst and !self.in_xmm(lhs, dst)) {
                self.a.fmov(.xmm1, r);
                r = .xmm1;
            } else if (self.xreg_of(rhs) == null) self.fget(d, .xmm1, rhs);
            self.fget(d, dst, lhs);
            self.a.farith(op, d, dst, r);
            if (self.xreg_of(id) == null) self.fput(d, id, .xmm0);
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
        switch (x.op) {
            .add, .sub, .add_wrap, .sub_wrap, .band, .bor, .bxor => return self.simple_binary(id, x, k, span),
            .div, .rem => if (self.div_by_const(id, x, k)) return,
            .shl, .shr => if (self.const_of(x.rhs) ?? self.int_const(x.rhs)) |c| if (c >= 0 and c < (k.bits as i64)) { // 常量的移位量（在位数以内）：立即数的移位
                self.get(.rax, x.lhs);
                if (c != 0) self.a.shift_ri(if (x.op == .shl) .shl else if (k.signed) .sar else .shr, .q, .rax, #trunc(u8, c as u64));
                if (x.op == .shl) self.extend(.rax, k.bits, k.signed);
                self.put(id, .rax);
                return;
            },
            else => {},
        }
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
        if (self.kinds[x] == .pair or self.kinds[x] == .agg) {
            if (!check_enum_wide(self, x, to, repr, span)) return self.no("enum cast source");
            return;
        }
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
        if (huge_of(self, payload)) |h| { // #checked_add 这些：结果是可选值（载荷在前、有没有的标志在载荷后面）
            const over = self.a.label();
            const done = self.a.label();
            try binary_huge(self, self.storage(id), x, h, over, span);
            self.a.store_imm(.b, self.at(self.storage(id), self.size_of(payload)), 1);
            self.a.jmp(done);
            self.a.bind(over);
            self.zero_bytes(self.storage(id), self.kinds[id].agg.size);
            self.a.bind(done);
            return;
        }
        if (self.kinds[id] == .agg and wide(self, x.lhs) != null) return checked_wide(self, id, x, wide(self, x.lhs).!); // ?u128 / ?i128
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

    fn is_native(self: *const Sel, id: ir.Id) bool {
        return id < self.natives.len and self.natives[id];
    }

    fn unary(self: *Sel, id: ir.Id, x: ir.Unary, span: Span) !void {
        if (self.is_native(id)) return vector_unary(self, id, x);
        if (huge(self, id)) |h| return unary_huge(self, id, x, h, span);
        if (self.kinds[id] == .float) { // 取负：翻符号位（0 变 -0，同 fneg）
            if (x.op != .neg and x.op != .neg_wrap) return self.no("float unary");
            self.get(.rax, x.operand);
            self.flip_sign(self.kinds[id].float.double);
            self.put(id, .rax);
            return;
        }
        if (wide(self, id)) |signed| return unary_wide(self, id, x, signed, span);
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

    // 值的用到次数、一个格的整数常量（run 开头算一次）
    // BASALT_X64_STATS 的一行：int 在寄存器、int 取了地址、int 常量、int 没分到、pair、agg、float、frame、none、块参数的个数
    fn print_stats(self: *Sel, taken: []const bool) void {
        var c: [10]u64 = #zero([10]u64);
        for k, id in self.kinds, [0..) {
            const w = (self.uses[id] + 1) as u64;
            switch (k) {
                .int => {
                    if (self.regs[id] != null) c[0] += w else if (taken[id]) c[1] += w else if (self.consts[id]) c[2] += w else c[3] += w;
                },
                .pair => c[4] += w,
                .agg => c[5] += w,
                .float => c[6] += w,
                .frame => c[7] += w,
                .none => c[8] += w,
            }
        }
        for b in self.f.blocks.items { c[9] += b.params.items.len as u64; }
        var buf: [256]u8 = undefined;
        var fa = mem.FixedBuffer.init(&buf);
        const line = fmt.alloc_print(fa.allocator(), $"x64stats {c[0]} {c[1]} {c[2]} {c[3]} {c[4]} {c[5]} {c[6]} {c[7]} {c[8]} {c[9]}\n");
        io.eprint(line); // 一次写出：几个线程同时选指令
    }

    fn count_uses(self: *Sel, al: mem.Allocator) void {
        const f = self.f;
        self.uses = mem.alloc(al, u32, f.values.items.len);
        self.consts = mem.alloc(al, bool, f.values.items.len);
        for *u in self.uses { u.* = 0; }
        for v, id in f.values.items, [0..) {
            // 常量：一个格的整数、浮点（f32 / f64）不分寄存器也不写槽，用到时是立即数 / 从常量区读（fget）
            self.consts[id] = (self.kinds[id] == .int and (v.op == .int or v.op == .bool_)) or (self.kinds[id] == .float and v.op == .float_bits);
        }
        var ops: RawList(ir.Id) = .{};
        defer ops.deinit(al);
        for b in f.blocks.items {
            for id in b.body.items {
                ops.clear();
                ir.value_operands(f, id, &ops, al);
                for x in ops.items { self.uses[x] += 1; }
            }
            ops.clear();
            ir.term_operands(b.end, &ops, al);
            for x in ops.items { self.uses[x] += 1; }
        }
        // (a as u128) * (b as u128)：两个扩展紧挨在乘的前面、只给它用（中间没有别的值定义，源的寄存器不会给别人）
        self.direct_zext = mem.alloc(al, bool, f.values.items.len);
        for *x in self.direct_zext { x.* = false; }
        for b in f.blocks.items {
            const body = b.body.items;
            for m, k in body, [0..) {
                const x = if (f.values.items[m].op is .binary bx) bx else continue;
                if ((x.op != .mul and x.op != .mul_wrap) or x.checked or wide(self, m) == null or wide(self, m).!) continue;
                if (!zext64(self, x.lhs) or !zext64(self, x.rhs)) continue;
                const near = if (x.lhs == x.rhs) (k >= 1 and body[k - 1] == x.lhs and self.uses[x.lhs] == 2) else
                    (k >= 2 and ((body[k - 1] == x.lhs and body[k - 2] == x.rhs) or (body[k - 1] == x.rhs and body[k - 2] == x.lhs)) and self.uses[x.lhs] == 1 and self.uses[x.rhs] == 1);
                if (!near) continue;
                self.direct_zext[x.lhs] = true;
                self.direct_zext[x.rhs] = true;
            }
        }
    }

    // 一个格的整数常量在格里的样子（同 value 里 .int、.bool_ 写进去的）
    pub fn const_of(self: *Sel, id: ir.Id) ?i64 {
        if (id >= self.consts.len or !self.consts[id]) return null;
        return switch (self.f.values.items[id].op) {
            .int => |x| #bit_cast(i64, #trunc(u64, #bit_cast(u512, x))),
            .bool_ => |b| if (b) 1 else 0,
            .float_bits => |b| #bit_cast(i64, #trunc(u64, b)), // 浮点常量：格里的位模式（f32 在低 32 位）
            else => null,
        };
    }

    // 能并进下一条读写的地址：基址是指针（一个格的整数）、没有下标、只选普通结构体的字段，只用一次、用它的正是紧接着的那条 load / store
    // （紧接着：指针的区间在这里就结束了，隔开了它的寄存器可能分给别的值）。给出字段的偏移
    fn fold_address(self: *Sel, id: ir.Id, loc: ir.Address) ?Folded {
        if (self.uses[id] != 1) return null;
        if (loc.index != null and loc.checked and self.env.checks) return null; // 要查下标：照旧先算地址
        const next = self.next_id ?? return null;
        switch (self.f.values.items[next].op) {
            .load => |a| if (a != id) return null,
            .store => |st| if (st.address != id or st.value == id) return null,
            else => return null,
        }
        var elem: *Type = undefined;
        switch (loc.base) {
            .value => |b| { // 基址：指针（一个格），或者切片（第一格是指针）
                const bt = self.f.values.items[b].ty;
                if (self.kinds[b] != .int and !(self.kinds[b] == .pair and bt.data == .slice)) return null;
                elem = ir.element(bt) ?? return null;
            },
            .array => |b| { // 数组的元素：局部数组（.frame 的整块地址）或者指针值（全局数组 lea 出来的地址这些）
                if ((self.kinds[b] != .frame and self.kinds[b] != .int) or loc.index == null) return null;
                const es = elems_of(self.f.values.items[b].ty) ?? return null;
                elem = es.elem;
            },
            else => return null,
        }
        var off: u64 = 0;
        var index: ?ir.Id = null;
        var scale: u8 = 1;
        const moved = switch (self.f.values.items[next].op) { // 读、写的值（聚合的经 copy_bytes 拷：它不认下标，也用 r10）
            .load => next,
            .store => |st| st.value,
            else => unreachable,
        };
        if (loc.index) |ix| { // 下标：元素 1 / 2 / 4 / 8 字节的并进寻址；常量的直接并进偏移
            if (self.kinds[moved] == .agg and self.const_of(ix) == null) return null;
            const es = self.size_of(elem);
            if (es != 1 and es != 2 and es != 4 and es != 8) return null;
            if (self.const_of(ix)) |k| {
                if (k < 0 or k > 0x7fffffff / (es as i64)) return null;
                off = (k as u64) * es;
            } else {
                if (self.kinds[ix] != .int) return null;
                index = ix;
                scale = #trunc(u8, es);
            }
        }
        for n in loc.fields {
            if (elem.data != .struct_) return null;
            const s = elem.data.struct_;
            if (s.backing != null) return null;
            off += types.field_offset(self.env.layout, s, n);
            elem = s.fields.items[n].ty;
        }
        return if (off <= 0x7fffffff) Folded{ .off = off as i32, .index, .scale } else null;
    }

    // 并进读写的地址：偏移、下标（null 是没有）和下标的倍数
    const Folded = struct { off: i32, index: ?ir.Id, scale: u8 };

    // load / store 的那块内存：并进来的地址是 [指针 + 偏移]（指针在寄存器里直接用，不然先读进 rdx），别的地址先读进 rdx
    fn mem_of(self: *Sel, addr: ir.Id) Mem {
        if (self.folded != null and self.folded.! == addr) {
            self.folded = null;
            const off = self.folded_off;
            var m = switch (self.f.values.items[addr].op.address.base) {
                .array => |b| if (self.kinds[b] == .frame) self.frame_at(self.slots[b] + off) else Mem.at(self.cell_in_reg(b, 0, .rdx), off), // 局部数组：[rbp + 存储的偏移 + …]
                .value => |b| Mem.at(self.cell_in_reg(b, 0, .rdx), off), // 指针、切片的第一格
                else => unreachable,
            };
            const index = self.folded_index ?? return m;
            self.folded_index = null;
            m.index = self.in_reg(index, .r10); // 下标经 r10：读写的路上不用它
            m.scale = self.folded_scale;
            return m;
        }
        if (self.kinds[addr] == .frame) return self.frame_at(self.slots[addr]); // 局部变量的整块
        self.get(.rdx, addr);
        return Mem.at(.rdx, 0);
    }

    // 合成进分支：只给本块的分支用一次、是块里最后一个值的（一个格的整数比较、不在内存里的可选值的 has）
    fn fusable(self: *Sel, id: ir.Id) bool {
        const b = &self.f.blocks.items[self.cur_block];
        if (self.uses[id] != 1 or b.end != .branch or b.end.branch.cond != id) return false;
        if (b.body.items.len == 0 or b.body.items[b.body.items.len - 1] != id) return false;
        return switch (self.f.values.items[id].op) {
            .cmp => |x| (self.kinds[x.lhs] == .int and self.kinds[x.rhs] == .int and huge(self, x.lhs) == null and wide(self, x.lhs) == null) or
                (self.kinds[x.lhs] == .float and (x.op != .eq and x.op != .ne or x.lhs == x.rhs)), // 浮点：一个条件码就能跳的（float_flags）
            .has => |x| self.kinds[x] == .int or self.kinds[x] == .pair,
            else => false,
        };
    }

    // 合成进分支的浮点比较：ucomis 以后按一个条件码跳（a > b 是 a、>= 是 ae，小于换两边；x != x 是 p（无序）、x == x 是 np）。
    // 在 xmm 里的直接比，不先拷进 xmm0、xmm1
    pub fn float_flags(self: *Sel, x: ir.Compare) Cond {
        const d = self.kinds[x.lhs].float.double;
        if (x.lhs == x.rhs and (x.op == .eq or x.op == .ne)) {
            const r = self.xreg_of(x.lhs) ?? Xmm.xmm0;
            if (self.xreg_of(x.lhs) == null) self.fget(d, .xmm0, x.lhs);
            self.a.ucomi(d, r, r);
            return if (x.op == .ne) .p else .np;
        }
        const swap = x.op == .lt or x.op == .le; // a < b 就是 b > a
        const a = if (swap) x.rhs else x.lhs;
        const b = if (swap) x.lhs else x.rhs;
        const ra = self.xreg_of(a) ?? Xmm.xmm0;
        if (self.xreg_of(a) == null) self.fget(d, .xmm0, a);
        const rb = self.xreg_of(b) ?? Xmm.xmm1;
        if (self.xreg_of(b) == null) self.fget(d, .xmm1, b);
        self.a.ucomi(d, ra, rb);
        return if (x.op == .gt or x.op == .lt) .a else .ae;
    }

    // release 档生成的块：去掉只是跳转的空块（没有实参的边都接到了终点：term.thread），除非 switch 拿它当目标（跳转表、otherwise
    // 按块的标签跳）。不然跳到“终点”的 jmp 正好落在下一条（空块不生成代码）
    fn without_forwarders(self: *Sel, order: []const ir.Id) []const ir.Id {
        const al = self.arena.allocator();
        const f = self.f;
        const keep = mem.alloc(al, bool, f.blocks.items.len);
        for *k in keep { k.* = false; }
        for bb in order {
            const b = &f.blocks.items[bb];
            keep[bb] = bb == order[0] or b.params.items.len != 0 or b.body.items.len != 0 or b.end != .jump or b.end.jump.args.len != 0 or b.end.jump.target == bb;
        }
        for bb in order { keep[thread(self, bb)] = true; } // 接到的终点（thread 至多走 16 步：停在半路的空块也是终点）
        for bb in order {
            if (f.blocks.items[bb].end is .switch_ sw) {
                for c in sw.cases { keep[c.target] = true; }
                keep[sw.otherwise] = true;
            }
        }
        var out = self.arena.list(ir.Id);
        for bb in order { if (keep[bb]) out.push(bb); }
        return out.items();
    }

    // 合成进分支的 has：测可选值的指针（或成对的第二格），有值是 ne
    pub fn has_flags(self: *Sel, x: ir.Id) Cond {
        const r = self.cell_in_reg(x, if (self.kinds[x] == .pair) 1 else 0, .rax);
        self.a.test_rr(.q, r, r);
        return .ne;
    }

    // 哪些值、块的结尾生成时会写掉调用方保存的寄存器（regalloc 的 clobbers）：只认一张白名单里的简单指令（结果、操作数都是
    // 一个格的或者不是宽整数的成对的值）不会；调用、聚合（拷贝可能调 memcpy）、宽整数（wide.bsl 借 rsi、rdi）、内建、原子、
    // #asm 这些都算会。结尾：跳转、分支、多路分派不会（带聚合实参的跳转除外），别的（返回、尾调用……）算会
    fn clobbers(self: *Sel, al: mem.Allocator) regalloc.Clobbers {
        const f = self.f;
        const values = mem.alloc(al, bool, f.values.items.len);
        var ops: RawList(ir.Id) = .{};
        defer ops.deinit(al);
        for v, id in f.values.items, [0..) {
            values[id] = !self.keeps_volatile(id, v.op, &ops, al);
        }
        const ends = mem.alloc(al, bool, f.blocks.items.len);
        for b, bb in f.blocks.items, [0..) {
            ends[bb] = switch (b.end) {
                .jump => |e| self.agg_args(e.args),
                .branch => |br| self.agg_args(br.yes.args) or self.agg_args(br.no.args),
                .switch_ => false,
                else => true,
            };
        }
        return .{ .values, .ends };
    }

    // 会写掉 xmm4～15 的（调用方保存的 xmm 的 clobbers）：同上，只是浮点的运算不算——它们只用 xmm0～3、不调函数
    // （上面的规则是给 rsi、rdi、r8、r9 定的，浮点的运算都算进去了）
    fn xmm_clobbers(self: *Sel, al: mem.Allocator, clob: regalloc.Clobbers) regalloc.Clobbers {
        const values = mem.alloc(al, bool, clob.values.len);
        for v, id in self.f.values.items, [0..) {
            values[id] = clob.values[id] and !self.float_inline(id, v.op);
        }
        return .{ .values, .ends = clob.ends };
    }

    // 只用 xmm0～3、不调函数的浮点运算
    fn float_inline(self: *const Sel, id: ir.Id, op: ir.Op) bool {
        if (self.is_native(id)) return true; // AVX2 的向量运算只用 xmm0、xmm1（vzeroupper 不动 xmm 的低 128 位）
        return switch (op) {
            .binary, .unary => self.kinds[id] == .float,
            .cmp => |c| self.kinds[c.lhs] == .float,
            .float_resize => true,
            .int_to_float => |x| self.kinds[x] == .int,
            .float_to_int_sat => self.kinds[id] == .int,
            .numeric => |nm| nm.args.len != 0 and self.kinds[nm.args[0]] == .float,
            else => false,
        };
    }

    fn agg_args(self: *const Sel, args: []const ir.Id) bool {
        for x in args {
            if (self.kinds[x] == .agg) return true;
        }
        return false;
    }

    // 一个格的整数、浮点，或者不是 128 位整数的成对的值（局部变量的存储当操作数时也行：只取地址）
    fn plain_kind(self: *Sel, id: ir.Id, operand: bool) bool {
        return switch (self.kinds[id]) {
            .int, .float, .none => true,
            .pair => wide(self, id) == null and huge(self, id) == null,
            .frame => operand,
            else => false,
        };
    }

    fn keeps_volatile(self: *Sel, id: ir.Id, op: ir.Op, ops: *RawList(ir.Id), al: mem.Allocator) bool {
        if (!self.plain_kind(id, false) or huge(self, id) != null) return false;
        ops.clear();
        ir.value_operands(self.f, id, ops, al);
        for o in ops.items {
            if (!self.plain_kind(o, true) or huge(self, o) != null) return false;
        }
        return switch (op) {
            .param, .int, .bool_, .bytes, .unit, .poison, .uninitialized, .bind, .ref, .freeze, .ptr_cast, .const_cast, .int_from_ptr, .ptr_from_int,
            .bool_to_int, .widen_error, .error_number, .assume_zero_end, .expect, .resize, .address, .load, .store, .len, .ptr, .some, .none, .has,
            .unwrap, .field, .slice, .layout, .error_name, .fn_ref, .offset, .closure_ctx, .is_error, .error_code, .payload, .success, .failure, .tag_at => true,
            .binary => |b| self.kinds[id] == .int and switch (b.op) {
                .add, .sub, .mul, .div, .rem, .add_wrap, .sub_wrap, .mul_wrap, .band, .bor, .bxor, .shl, .shr => true,
                else => false,
            },
            .cmp => |c| self.kinds[c.lhs] == .int, // 切片的 == 调 memcmp
            .unary => self.kinds[id] == .int,
            .numeric => |nm| self.kinds[id] == .int and nm.args.len != 0 and self.kinds[nm.args[0]] == .int and switch (nm.op) { // 只用 rax、rcx、rdx、r10、r11（numeric）
                .rotl, .rotr, .byte_swap, .ctz, .clz, .min, .max, .abs => true,
                else => false,
            },
            else => false,
        };
    }

    // 一个格的结果直接算进哪个寄存器：分到的那个，没分到是 rax（再由 put 写回槽）
    pub fn dst(self: *const Sel, id: ir.Id) Reg {
        return self.reg_of(id) ?? .rax;
    }

    // 一个格的值所在的寄存器：分到寄存器的就是它，不然读进 r
    pub fn in_reg(self: *Sel, id: ir.Id, r: Reg) Reg {
        return self.cell_in_reg(id, 0, r);
    }

    // 值的第 i 格所在的寄存器：分到寄存器的就是它，不然读进 r
    fn cell_in_reg(self: *Sel, id: ir.Id, i: u32, r: Reg) Reg {
        if (self.cell_reg(id, i)) |home| return home;
        self.get_cell(r, id, i);
        return r;
    }

    // 一个格的整数比较：比完的标志位，给出“成立”的条件码（右边是装得进 32 位的常量时直接比立即数）。
    // 格里的值都按类型扩到了 64 位：分到寄存器的直接拿寄存器比，右边在槽里的直接比内存（不先搬进 rax、rcx）
    pub fn int_compare(self: *Sel, x: ir.Compare) !Cond {
        const k = try self.int_of(x.lhs);
        const l = self.in_reg(x.lhs, .rax);
        if (self.imm32(x.rhs)) |v| {
            self.a.alu_ri(.cmp, .q, l, v);
        } else if (self.reg_of(x.rhs)) |r| {
            self.a.alu_rr(.cmp, .q, l, r);
        } else if (self.const_of(x.rhs) == null and self.slots[x.rhs] != 0) {
            self.a.alu_rm(.cmp, .q, l, self.cell(x.rhs, 0));
        } else {
            self.get(.rcx, x.rhs);
            self.a.alu_rr(.cmp, .q, l, .rcx);
        }
        return switch (x.op) {
            .eq => .e,
            .ne => .ne,
            .lt => if (k.signed) .l else .b,
            .le => if (k.signed) .le else .be,
            .gt => if (k.signed) .g else .a,
            .ge => if (k.signed) .ge else .ae,
        };
    }

    fn compare(self: *Sel, id: ir.Id, x: ir.Compare) !void {
        if (huge(self, x.lhs)) |h| return compare_huge(self, id, x, h);
        if (wide(self, x.lhs)) |signed| return compare_wide(self, id, x, signed);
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
        const c = try self.int_compare(x);
        const d = self.reg_of(id) ?? Reg.rax;
        self.a.setcc(c, d);
        self.a.movzx(.d, .b, d, .{ .reg = d as u8 });
        self.put(id, d);
    }

    // ------------------------------------------------------------ 调用

    // 实参的格按约定放寄存器、多的放栈底的出参区（先放栈上的：用 rax 中转，参数寄存器里不放别的）
    // sret：结果的存储（返回聚合时）；context：接口的接收者 / Fn 的环境（同 bir.native_call：sret、上下文、实参）。
    // 聚合的实参直接传它自己的存储的地址：SSA 的值定义以后不变，被调的不会写它（自己的后端收参数时拷进自己的存储，
    // LLVM 那边这个参数是 noalias readonly captures(none)），以前先各拷一份进副本区是多拷的
    // 返回用了几个 xmm 寄存器（SysV 的变参调用放进 al）
    fn pass_args(self: *Sel, c: ir.Call, sret: ?ir.Id, context: ?Place) !usize {
        var cur = ArgCursor{ .windows = self.env.windows };
        var places = self.arena.list(Place);
        if (sret) |r| places.push(.{ .id = r, .cell = 0, .at = cur.next() }); // 结果的存储的地址（get_cell 给 lea）
        if (context) |ctx| places.push(.{ .id = ctx.id, .cell = ctx.cell, .at = cur.next() });
        for arg in c.args {
            const k = self.kinds[arg];
            if (k == .frame) return self.no("aggregate argument");
            if (k == .float) {
                places.push(.{ .id = arg, .cell = 0, .at = cur.next_float() });
                continue;
            }
            if (k == .agg) {
                places.push(.{ .id = arg, .cell = 0, .at = cur.next() }); // get_cell 给 lea
                continue;
            }
            if (wide(self, arg) != null and !cur.two_left()) return self.no("128-bit argument on the stack");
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
            if (p.at == .xmm) {
                if (p.cell == 0) self.fget(true, p.at.xmm, p.id) else self.a.fload(true, p.at.xmm, self.cell(p.id, p.cell));
            }
        }
        return #min(cur.used_xmm, 8);
    }

    fn place(self: *Sel, r: Reg, p: Place) void {
        self.get_cell(r, p.id, p.cell);
    }

    fn call(self: *Sel, id: ir.Id, x: ir.Call) !void {
        if (c_target(x)) return c_call(self, x, if (self.kinds[id] == .none) null else id);
        try self.emit_call(x, if (self.kinds[id] == .agg) id else null);
        switch (self.kinds[id]) {
            .none => {},
            .agg => canon(self, id), // 聚合的结果被调的直接写进了 id 的存储（sret）
            .int => |k| {
                self.put_int(id, .rax, k.bits, k.signed);
            },
            .float => self.fput(true, id, .xmm0),
            .pair => |p| { // { a, b } 在 rax、rdx（LLVM 把两个整数类的返回值放 rax、rdx 那一组）；浮点的载荷在 xmm0、另一格在 rax
                if (p.fa != null) {
                    self.fput(true, id, .xmm0);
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
    pub fn emit_call(self: *Sel, x: ir.Call, sret: ?ir.Id) !void {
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
        self.put_int(id, .rax, 16, false);
    }

    fn error_cstrings(self: *Sel) Mem {
        return Mem.global(mcdata.error_cstrings(self.cx()), 0);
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
        self.fget(fl.double, x, id);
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

    // r 的 64 位倒过来：先按字节倒、再在字节里换半字节、两位、一位（同 LLVM 展开 llvm.bitreverse）；借 rcx、r11
    pub fn reverse_bits(self: *Sel, r: Reg) void {
        self.a.bswap(.q, r);
        for step in ([_]BitStep{ .{ .shift = 4, .mask = 0x0f0f0f0f0f0f0f0f }, .{ .shift = 2, .mask = 0x3333333333333333 }, .{ .shift = 1, .mask = 0x5555555555555555 } }) {
            self.a.mov_ri(.q, .r11, #bit_cast(i64, step.mask));
            self.a.mov_rr(.q, .rcx, r);
            self.a.shift_ri(.shr, .q, .rcx, step.shift);
            self.a.alu_rr(.and_, .q, .rcx, .r11);
            self.a.alu_rr(.and_, .q, r, .r11);
            self.a.shift_ri(.shl, .q, r, step.shift);
            self.a.alu_rr(.or_, .q, r, .rcx);
        }
    }

    // 整数的 #ctz、#clz、#pop_count（结果 u32）、#min、#max、#abs、#rotl、#rotr、#byte_swap（同 intrinsics.emit_numeric）。
    // 操作数是规整过的 64 位值：有符号的负数高位是 1，算位数的先截到 bits 位
    fn numeric(self: *Sel, id: ir.Id, op: hir.Intr, args: []const ir.Id) !void {
        if (self.kinds[args[0]] == .float) return self.float_numeric(id, op, args);
        if (self.kinds[args[0]] != .int and numeric_wide(self, id, op, args)) return; // 128 位的（wide.bsl）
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
                if (bits == 8 or bits == 16 or bits == 32 or bits == 64) if (self.int_const(args[1])) |n| { // 常量的转动量：立即数
                    const m = #trunc(u8, #bit_cast(u64, n) & (bits - 1));
                    if (m != 0) self.a.shift_ri(if (op == .rotl) .rol else .ror, Width.of(bits / 8), .rax, m);
                    self.extend(.rax, bits, k.signed);
                    self.put(id, .rax);
                    return;
                };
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
            .bit_reverse => { // 64 位倒过来，窄的再右移
                self.reverse_bits(.rax);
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
            .fma => { // a * b + c 只舍入一次：CPU 档有 FMA 才用指令（同 LLVM：没有时它调 C 库的 fma）
                if (!self.has_feature("fma")) return self.no("fma without the fma feature");
                self.fget(d, .xmm0, args[0]);
                self.fget(d, .xmm1, args[1]);
                self.fget(d, .xmm2, args[2]);
                self.a.vfmadd213(d, .xmm0, .xmm1, .xmm2);
                self.fput(d, id, .xmm0);
            },
            .sqrt => {
                self.fget(d, .xmm0, args[0]);
                self.a.farith(.sqrt, d, .xmm0, .xmm0);
                self.fput(d, id, .xmm0);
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
                self.fget(d, .xmm0, args[0]);
                self.fget(d, .xmm1, args[1]);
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
                self.fget(d, .xmm0, args[0]);
                if (args.len > 1) self.fget(d, .xmm1, args[1]);
                self.a.call(self.env.module.symbol(name));
                self.fput(d, id, .xmm0);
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
        self.fget(d, .xmm0, if (swap) x.rhs else x.lhs);
        self.fget(d, .xmm1, if (swap) x.lhs else x.rhs);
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

    // 整数转浮点：64 位有符号的直接 cvtsi2s*（窄的扩到 64 位了，无符号的也在范围里）；u64 的见 u64_to_float，128 位的见 wide.bsl
    fn int_to_float(self: *Sel, id: ir.Id, x: ir.Id) !void {
        if (self.kinds[id] != .float) return self.no("int to float kind");
        const d = self.kinds[id].float.double;
        if (self.kinds[x] == .pair or self.kinds[x] == .agg) {
            if (!int_to_float_wide(self, x, d)) return self.no("int to float operand");
        } else {
            const k = try self.int_of(x);
            self.get(.rax, x);
            if (!k.signed and k.bits == 64) self.u64_to_float(d) else self.a.int_to_float(d, .q, .xmm0, .rax);
        }
        self.fput(d, id, .xmm0);
    }

    // rax 按 u64 转进 xmm0：高位是 1 时先折半（保住最低位，舍入照样对）再加倍；借 rcx
    pub fn u64_to_float(self: *Sel, d: bool) void {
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
    }

    // 浮点转整数：向零截断，越界饱和，NaN 是 0（同 ops 的 llvm.fpto*i.sat）。先都转成 f64 比上下界
    fn float_to_int(self: *Sel, id: ir.Id, x: ir.Id) !void {
        if (self.kinds[x] == .float and (self.kinds[id] == .pair or self.kinds[id] == .agg)) return float_to_wide(self, id, x);
        const k = try self.int_of(id);
        if (self.kinds[x] != .float or self.kinds[id] != .int) return self.no("float to int kind");
        if (k.bits > 64) return self.no("float to wide int");
        self.fget(self.kinds[x].float.double, .xmm0, x);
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
        self.put_int(id, .rax, k.bits, k.signed);
    }

    // rax 里 1 的个数（不用 popcnt：x86-64 的基础档没有它）：两位、四位、八位一组加起来，再乘 0x0101… 把各字节加到最高字节
    pub fn popcount(self: *Sel) void {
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
};

const Parts = struct { a_ty: *Type, b_ty: *Type, b_at: i32 };

// 实参 / 形参的格一个个排：寄存器用完了排栈（SysV 6 个、Win64 4 个；每格 8 字节）
const At = union(enum) { reg: Reg, xmm: Xmm, stack: u32 };
const Place = struct { id: ir.Id, cell: u32, at: At };

// C 的调用：一个参数 / 返回值按分类拆出来的一段（在值的样子里的偏移、几个字节；浮点的放 xmm：double 与否）
// half：f16 / bf16（xmm 的低 16 位）；vec：16 个字节都在 xmm 里（Win64 返回的 i128，<2 x i64>）
pub const CPart = struct { off: u32, size: u32, align: u32, float: ?bool = null, half: bool = false, vec: bool = false };
// 放一段实参：从 src 读 size 个字节（addr：传 src 的地址），放进 at；block 不是 0 时整块拷到栈上（SysV 的按值压栈）；
// dup：Win64 变参的浮点在整数寄存器里也放一份
pub const CItem = struct { src: Mem, addr: bool = false, size: u32 = 8, float: ?bool = null, half: bool = false, vec: bool = false, at: At, block: u32 = 0, dup: ?Reg = null };
pub const CNeeds = struct { stack: u32, scratch: u32 };
// 调运行时的函数的一个参数（rt_call）
const RtArg = union(enum) { cell: struct { id: ir.Id, cell: u32 = 0 }, double: ir.Id, imm: i64, addr: Mem };

// SysV：整数类的、浮点的各数各的（6 个、8 个）；Win64 按位置（第 i 个参数用第 i 个寄存器，整数的或 xmm 的，共 4 个）
pub const ArgCursor = struct {
    windows: bool,
    used: usize = 0,
    used_xmm: usize = 0,
    stacked: u32 = 0,

    pub fn next(self: *ArgCursor) At {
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
    pub fn two_left(self: *ArgCursor) bool {
        return !self.windows and self.used + 2 <= sysv_args.len;
    }

    // 整块压栈的（SysV 的按值传的聚合）：按 align 对齐的起点（第几格），占 size 向上取整到 8 的格
    pub fn block(self: *ArgCursor, size: u32, align: u32) u32 {
        const per = align / 8;
        if (per > 1) self.stacked = mem.align_forward(self.stacked, per) as u32;
        const at = self.stacked;
        self.stacked += (mem.align_forward(size, 8) / 8) as u32;
        return at;
    }

    pub fn next_float(self: *ArgCursor) At {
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

// 寄存器分配开没开（默认开；BASALT_X64_REGS=0 关，查后端的错时对照；只读一次）
// BASALT_X64_STATS：每个函数打一行值的构成（种类、在不在寄存器，按用到的次数加权，定义算一次），找栈上的读写从哪来用
var stats_mode: u8 = 0;
fn stats_on() bool {
    if (stats_mode == 0) {
        var buf: [64]u8 = undefined;
        var fa = mem.FixedBuffer.init(&buf);
        const v = process.env_var(fa.allocator(), "BASALT_X64_STATS") catch null;
        stats_mode = if (v != null) 2 else 1;
    }
    return stats_mode == 2;
}

var regs_mode: u8 = 0; // 0 没读、1 关、2 开

fn regs_enabled() bool {
    if (regs_mode == 0) {
        var buf: [64]u8 = undefined;
        var fa = mem.FixedBuffer.init(&buf);
        const v = process.env_var(fa.allocator(), "BASALT_X64_REGS") catch null;
        const on = v == null or v != "0";
        regs_mode = if (on) 2 else 1;
    }
    return regs_mode == 2;
}

// 地址 m 用到了寄存器 r（基址或下标）
fn uses_reg(m: Mem, r: Reg) bool {
    return (m.base != null and m.base.! == r) or (m.index != null and m.index.! == r);
}

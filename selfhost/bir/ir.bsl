// 函数级 BIR。编号只在本函数内有效，类型借用检查器已经驻留的类型。
// 所有列表由调用方的函数级 arena 一次释放。图中没有 LLVM 对象，也不以打印结果传递语义。
import std.core.mem;
import std.core.collections.{RawList};
import basalt.front.hir;
import basalt.front.types.{Type, int_repr, is_string, max_int_bits};
import basalt.front.checker.{Span};

// 持久化结果的命名空间。更改 BIR 语义或降低规则时递增，诊断文本变动不需要修改。
pub const cache_version: u32 = 30;

pub const Id = usize;
// 直接调用保留检查器解析出的具体实例。间接调用的目标本身是 SSA 值，必须先于实参求值。
// 接口的接收者、闭包的上下文都占签名的第一个参数，实际调用时由目标补入。
pub const Target = union(enum) {
    direct: *hir.Function,
    indirect: Id,
    method: struct { receiver: Id, slot: u32 },
    closure: Id,
};
// variadic：C 的变参函数，sig 之外多给的实参检查时按 C 的默认提升做好了
pub const Call = struct { target: Target, sig: *Type, args: []const Id, variadic: bool = false };
// 普通、回绕、饱和沿用 HIR 运算符。只有三个检查内建产生 ?T。
pub const Binary = struct {
    op: hir.BinOp,
    lhs: Id,
    rhs: Id,
    checked: bool = false,

    pub fn name(self: Binary) []const u8 {
        return switch (self.op) {
            .add => if (self.checked) "add.checked" else "add.plain",
            .sub => if (self.checked) "sub.checked" else "sub.plain",
            .mul => if (self.checked) "mul.checked" else "mul.plain",
            .add_wrap => "add.wrap",
            .sub_wrap => "sub.wrap",
            .mul_wrap => "mul.wrap",
            .add_sat => "add.sat",
            .sub_sat => "sub.sat",
            .mul_sat => "mul.sat",
            .shl_sat => "shl.sat",
            else => #tag_name(self.op),
        };
    }
};
pub const Unary = struct { op: hir.UnOp, operand: Id };
pub const Compare = struct { op: hir.CmpOp, lhs: Id, rhs: Id };
// 记录源变量的位置变化，供调试器使用。计算仍只读 SSA 值。
pub const Bind = struct { local: *hir.Local, value: Id, initial: bool };
// 地址只供 load / store 消费，ty 表示所指的值。索引、字段选择、检查都在右侧表达式之前完成。
// 基址的类型决定只读和 volatile 属性，结构体本身的布局决定字段对齐。
// 栈槽描述整个局部对象。指令定义位置就是初值生效的位置，之后只能经 address 使用。
pub const Slot = struct { local: *hir.Local, init: ?Id };
// 位置可以串接多维下标、可选和联合载荷。每层都保留自己的检查位置和顺序。
pub const Base = union(enum) {
    value: Id,
    global: *hir.Global,
    slot: Id,
    array: Id,
    optional: Id,
    variant: struct { parent: Id, index: u32 },
};
pub const Address = struct {
    base: Base,
    index: ?Id = null,
    checked: bool = true,
    fields: []const u32 = &.{},
};

pub const Slice = struct { base: Id, lo: Id, hi: ?Id };
pub const Checked = struct { value: Id, checked: bool };
pub const Atomic = struct { op: hir.AtomicOp, args: []const Id };
// 别的内建（向量、定点、#prefetch、#black_box、#clmul……；生成同 intrinsics.emit）：实参按 HIR 的先后、只有要算的那些
// （hir.evaluated_arg），consts 和它们一一对应（整数常量的值），mask 是 #shuffle 的掩码，text 是 #cpu_supports 的特性名
pub const Intrinsic = struct { op: hir.Intr, args: []const Id, consts: []const ?i512, mask: []const u32 = &.{}, text: []const u8 = "" };
pub const Op = union(enum) {
    param,
    int: i512,
    float_bits: u128, // 目标格式的位模式，保留负零和超过 f64 精度的常量
    bool_: bool,
    bytes: []const u8,
    static_slice: *hir.Expr, // 已求值的常量数组，按原对象标识复用静态存储，不生成求值指令。
    ref: Id,
    layout: hir.SizeOf,
    slot: Slot,
    address: Address,
    load: Id,
    atomic: Atomic,
    numeric: struct { op: hir.Intr, args: []const Id },
    intrinsic: Intrinsic,
    // --coverage 的一段代码的计数（区域 [from 的开头, to 的末尾)；key 认同一段：清理体每个出口抄一份用同一个计数）；没开覆盖率时不生成
    count: struct { key: *const anyopaque, from: Span, to: Span },
    asm: struct { template: []const u8, constraints: []const u8, args: []const Id, side_effects: bool }, // #asm：模板、约束串已经是 LLVM 的写法
    hash: struct { kind: hir.HashKind, input: Id, other: ?Id = null }, // 只有字段合并需要第二个 u64
    store: struct { address: Id, value: Id },
    len: Id,
    array_len: Id, // 操作数是数组值或数组地址，只保留求值和边界检查。
    ptr: Id,
    ptr_cast: Id, // 指针间转换保留访问限定。去掉只读必须有单独的操作。
    const_cast: Id,
    int_from_ptr: Id,
    ptr_from_int: Id,
    closure_ctx: Id,
    offset: struct { base: Id, count: Id, subtract: bool }, // 单位是所指元素，大小由目标布局决定。
    slice: Slice,
    freeze: Id,
    assume_zero_end: Id, // 字符串字面量或显式 as [:0]，保持长度，调用方保证末尾是零
    resize: Checked,
    enum_cast: Checked,
    int_to_float: Id,
    float_to_int_sat: Id, // 向零截断，越界饱和，NaN 取零
    float_resize: Id,
    bit_cast: Id,
    array_vector: Id, // [N]T ⇄ #Vector(N, T)：按内存里的样子读写
    bool_to_int: Id,
    error_number: Id, // 错误的全程序编号，固定为 u16。
    enum_name: Id,
    some: Id,
    none,
    has: Id,
    has_at: Id, // 只读原存储的标记，不提前读取可能为 volatile 的载荷
    tag_at: Id, // 按地址读联合的标签（不先把整个联合读出来：bir/narrow.bsl 换的；同 has_at）
    unwrap: Checked,
    // 聚合值的构造和投影不产生可写地址，标签编号是类型内的变体下标，不是枚举值。
    record: []const Id,
    array: []const Id,
    array_item: struct { base: Id, index: Id, checked: bool },
    array_view: Id, // 固定数组的位置或指向固定数组的单指针
    field: struct { base: Id, index: u32 },
    variant: struct { index: u32, value: ?Id },
    tag: Id,
    project: struct { base: Id, index: u32, checked: bool },
    unit,
    uninitialized, // 只占结构体字段或数组元素的位置，不能作为已求值的操作数。
    poison, // undefined 当值（没有用的值：读它的结果不定）
    error_name: []const u8,
    error_text: Id,
    widen_error: Id,
    success: ?Id,
    failure: Id,
    is_error: Id,
    error_code: Id,
    payload: Id,
    // 带值的断言只引用已经算过的比较，操作数和比较符都从该指令取得。
    assertion: struct {
        ok: Id,
        kind: hir.ExpectKind,
        text: []const u8,
    },
    trace: bool,
    same_len: struct { first: Id, other: Id },
    expect: struct { cond: Id, likely: bool },
    binary: Binary,
    unary: Unary,
    fn_ref: *hir.Function,
    iface: struct { context: Id, table: []const u8, slots: []const ?*hir.Function },
    closure: struct { func: *hir.Function, context: ?Id },
    call: Call,
    cmp: Compare,
    bind: Bind,
};
// 值 id 读的值：operands，再加上断言借它的比较读的那些（assertion 只记着比较，比较的两边在生成时从那条取，活跃性要算上；
// 多算了比较本身别的操作数也没事）。活跃性、复用栈槽、寄存器分配都用这个，不直接用 operands
pub fn value_operands(f: *const Function, id: Id, out: *RawList(Id), a: mem.Allocator) void {
    const op = f.values.items[id].op;
    operands(op, out, a);
    if (op == .assertion) operands(f.values.items[op.assertion.ok].op, out, a);
}

// 一条指令读的值（按出现的先后；不含常量、类型这些）：活跃性、复用栈槽、以后的寄存器分配用
pub fn operands(op: Op, out: *RawList(Id), a: mem.Allocator) void {
    switch (op) {
        .param, .int, .float_bits, .bool_, .bytes, .static_slice, .layout, .count, .none, .unit, .uninitialized, .poison, .error_name, .trace, .fn_ref => {},
        .ref, .load, .len, .array_len, .ptr, .ptr_cast, .const_cast, .int_from_ptr, .ptr_from_int, .closure_ctx, .freeze, .assume_zero_end,
        .int_to_float, .float_to_int_sat, .float_resize, .bit_cast, .array_vector, .bool_to_int, .error_number, .enum_name, .some, .has, .has_at,
        .array_view, .tag, .tag_at, .error_text, .widen_error, .failure, .is_error, .error_code, .payload => |x| out.push(a, x),
        .slot => |x| if (x.init) |i| out.push(a, i),
        .address => |x| {
            switch (x.base) {
                .value, .slot, .array, .optional => |b| out.push(a, b),
                .variant => |v| out.push(a, v.parent),
                .global => {},
            }
            if (x.index) |i| out.push(a, i);
        },
        .atomic => |x| out.append_slice(a, x.args),
        .numeric => |x| out.append_slice(a, x.args),
        .intrinsic => |x| out.append_slice(a, x.args),
        .asm => |x| out.append_slice(a, x.args),
        .hash => |x| {
            out.push(a, x.input);
            if (x.other) |o| out.push(a, o);
        },
        .store => |x| {
            out.push(a, x.address);
            out.push(a, x.value);
        },
        .offset => |x| {
            out.push(a, x.base);
            out.push(a, x.count);
        },
        .slice => |x| {
            out.push(a, x.base);
            out.push(a, x.lo);
            if (x.hi) |h| out.push(a, h);
        },
        .resize, .enum_cast, .unwrap => |x| out.push(a, x.value),
        .record, .array => |xs| out.append_slice(a, xs),
        .array_item => |x| {
            out.push(a, x.base);
            out.push(a, x.index);
        },
        .field => |x| out.push(a, x.base),
        .variant => |x| if (x.value) |v| out.push(a, v),
        .project => |x| out.push(a, x.base),
        .success => |x| if (x) |v| out.push(a, v),
        .assertion => |x| out.push(a, x.ok),
        .same_len => |x| {
            out.push(a, x.first);
            out.push(a, x.other);
        },
        .expect => |x| out.push(a, x.cond),
        .binary => |x| {
            out.push(a, x.lhs);
            out.push(a, x.rhs);
        },
        .unary => |x| out.push(a, x.operand),
        .iface => |x| out.push(a, x.context),
        .closure => |x| if (x.context) |c| out.push(a, c),
        .call => |x| call_operands(x, out, a),
        .cmp => |x| {
            out.push(a, x.lhs);
            out.push(a, x.rhs);
        },
        .bind => |x| out.push(a, x.value),
    }
}

fn call_operands(c: Call, out: *RawList(Id), a: mem.Allocator) void {
    switch (c.target) {
        .direct => {},
        .indirect, .closure => |x| out.push(a, x),
        .method => |m| out.push(a, m.receiver),
    }
    out.append_slice(a, c.args);
}

// 块的结尾读的值（边带给下一个块的实参也在里面）
pub fn term_operands(t: Term, out: *RawList(Id), a: mem.Allocator) void {
    switch (t) {
        .open, .missing_case, .unreachable_, .ret_void, .trap => {},
        .jump => |e| out.append_slice(a, e.args),
        .branch => |b| {
            out.push(a, b.cond);
            out.append_slice(a, b.yes.args);
            out.append_slice(a, b.no.args);
        },
        .switch_ => |sw| out.push(a, sw.subject),
        .ret, .panic, .panic_error => |x| out.push(a, x),
        .call_exit, .tail => |c| call_operands(c, out, a),
    }
}

// 指令发射顺序与源码顺序不同。作用域零是整个函数，其他编号在 scopes 中从一开始。
// 普通层的 span 指向局部声明，展开层指向调用点，callee 提供函数名和定义文件。
pub const Scope = struct { parent: Id, span: Span, callee: ?*hir.Function = null };
pub const Value = struct { ty: *Type, span: Span, op: Op, scope: Id, fast: bool };
// latch：回到循环开头的那条边带着循环（每个循环的回边都标；@unroll / @vectorize 的属性挂在它上面，同老路径的 llvm.loop；展开、跳转穿透看它）
pub const Edge = struct { target: Id, args: []const Id = &.{}, latch: ?*hir.While = null };

// 带循环属性（@unroll / @vectorize）的回边：跳转穿透不穿、展开不动（属性要交给 LLVM 的 loop 元数据）
pub fn pinned(e: Edge) bool {
    const w = e.latch ?? return false;
    return w.unroll != 0 or w.vectorize >= 0;
}
// cover：条件的那段源码（--coverage 时两条边各插计数、映射里记分支区域；#unpredictable 的跳转标 !unpredictable）
pub const Branch = struct { cond: Id, yes: Edge, no: Edge, cover: ?*hir.Expr = null };
// 同一组常量或闭区间共用一个分支入口。入口不接收块参数，在分支末尾向合流块传值。
pub const Case = struct {
    target: Id,
    values: []const i512 = &.{},
    ranges: []const hir.Range = &.{},
    errors: []const []const u8 = &.{},
    hint: hir.Hint = .none,
};
pub const Switch = struct { subject: Id, cases: []const Case, otherwise: Id, otherwise_hint: hir.Hint = .none };
// tail：return #tail f(…)，强制尾调用（musttail）后原样返回它的结果
pub const Term = union(enum) { open, jump: Edge, branch: Branch, switch_: Switch, missing_case, unreachable_, ret: Id, ret_void, call_exit: Call, tail: Call, panic: Id, panic_error: Id, trap };

// 结尾跳到的块：var it = ir.successors(t); while (it.next()) |s| …（跳转一个、条件跳转两个、switch 各分支再加 otherwise）
pub fn successors(t: Term) Successors {
    return .{ .t = t };
}

pub const Successors = struct {
    t: Term,
    i: usize = 0,

    pub fn next(self: *Successors) ?Id {
        const k = self.i;
        self.i += 1;
        return switch (self.t) {
            .jump => |e| if (k == 0) e.target else null,
            .branch => |b| if (k == 0) b.yes.target else if (k == 1) b.no.target else null,
            .switch_ => |sw| if (k < sw.cases.len) sw.cases[k].target else if (k == sw.cases.len) sw.otherwise else null,
            else => null,
        };
    }
};

pub const Block = struct {
    params: RawList(Id) = .{},
    body: RawList(Id) = .{},
    end: Term = .open,
    scope: Id = 0,
    span: Span = .{},
};

pub const Function = struct {
    a: mem.Allocator,
    name: []const u8,
    args: []const *Type,
    ret: *Type,
    blocks: RawList(Block) = .{},
    values: RawList(Value) = .{},
    scopes: RawList(Scope) = .{},
    scope: Id = 0,
    fast: bool = false, // 构造时的浮点模式，按指令记下，生成时不依赖块顺序

    pub fn enter(self: *Function, span: Span, callee: ?*hir.Function = null) void {
        self.scopes.push(self.a, .{ .parent = self.scope, .span, .callee });
        self.scope = self.scopes.items.len;
    }

    pub fn block(self: *Function) Id {
        const id = self.blocks.items.len;
        self.blocks.push(self.a, .{});
        return id;
    }

    pub fn put(self: *Function, bb: Id, ty: *Type, span: Span, op: Op) Id {
        const id = self.values.items.len;
        self.values.push(self.a, .{ .ty, .span, .op, .scope = self.scope, .fast = self.fast });
        const b = &self.blocks.items[bb];
        if (op == .param) b.params.push(self.a, id) else b.body.push(self.a, id);
        return id;
    }

    pub fn finish(self: *Function, bb: Id, span: Span, end: Term) void {
        self.blocks.items[bb].span = span;
        self.blocks.items[bb].end = end;
        self.blocks.items[bb].scope = self.scope;
    }
};

pub fn integer(t: *Type) bool {
    return t.data == .int and t.data.int.bits >= (if (t.data.int.is_signed) 2 else 1) and t.data.int.bits <= max_int_bits;
}

// 直接按位转换只接受值位宽和存储位宽都一致的数。带填充的类型仍按内存解释。
// packed struct 和它底下的整数（或者同宽的另一个 packed struct）值就是同一个 iN，宽度不必是整字节
pub fn bit_castable(from: *Type, to: *Type) bool {
    // 向量和矩阵：分量一样、个数一样就是同一个 <N x T>
    if (from.data == .vector and to.data == .vector) return from.data.vector.elem == to.data.vector.elem and from.data.vector.len == to.data.vector.len;
    if (packed_struct(from) or packed_struct(to)) return value_bits(from) != 0 and value_bits(from) == value_bits(to);
    const width = bit_width(from);
    return width != 0 and width == bit_width(to);
}

// 整数样子的值有几位（整数、枚举、packed struct；别的是 0）
fn value_bits(t: *Type) u32 {
    if (packed_struct(t)) return t.data.struct_.backing.!.data.int.bits;
    if (int_repr(t)) |r| return r.data.int.bits;
    return 0;
}

fn bit_width(t: *Type) u32 {
    if (t.data == .float and t.data.float != .f80) return t.data.float.bits();
    if (t.data == .decimal) return t.data.decimal.bits();
    if (t.data == .fixed) return bit_width(t.data.fixed.int);
    if (integer(t) and t.data.int.bits % 8 == 0) return t.data.int.bits;
    return 0;
}

// 原子操作的类型同检查器（128 位的由生成按目标落成 cmpxchg16b / casp 或者库函数，同老路径的 emit_atomic）
pub fn atomic_type(t: *Type) bool {
    return passable(t) and hir.atomic_type(t);
}

pub fn arithmetic(t: *Type) bool {
    return integer(t) or t.data == .float or t.data == .bool_ or flags(t);
}

pub fn enumeration(t: *Type) bool {
    return t.data == .enum_ and t.data.enum_.tag != null and integer(t.data.enum_.tag.!) and t.data.enum_.tag.!.data.int.bits <= 128;
}

pub fn flags(t: *Type) bool {
    return enumeration(t) and t.data.enum_.flags;
}

pub fn switch_key(t: *Type) bool {
    return integer(t) or (enumeration(t) and !flags(t)) or t.data == .bool_ or t.data == .error_set;
}

// 大小比较：整数、浮点、枚举（按它的整数，derive 的 operator< 用）；== / != 还收别的标量、可空的指针、字符串
pub fn comparable(t: *Type, op: hir.CmpOp) bool {
    return integer(t) or t.data == .float or enumeration(t) or ((op == .eq or op == .ne) and (scalar(t) or t.is_optional_pointer() or is_string(t)));
}

pub fn callback(t: *Type) ?*Type {
    if (t.data == .pointer and !t.data.pointer.many and t.data.pointer.elem.data == .function) return t.data.pointer.elem;
    return null;
}

pub fn callable(sig: *Type) bool {
    if (sig.data != .function) return false;
    const ret = sig.data.function.ret;
    if (!result(ret) and ret.data != .noreturn) return false;
    for p in sig.data.function.params { if (!passable(p)) return false; }
    return true;
}

// 按分量看：向量 / 矩阵是它的分量类型，别的是它自己（逐分量的运算、比较、转换按分量查）
pub fn lane(t: *Type) *Type {
    return if (t.data == .vector) t.data.vector.elem else t;
}

// 一样的形状：都不是向量，或者分量一样多、行数一样的向量 / 矩阵
pub fn same_shape(a: *Type, b: *Type) bool {
    if (a.data != .vector or b.data != .vector) return a.data != .vector and b.data != .vector;
    return a.data.vector.len == b.data.vector.len and a.data.vector.rows == b.data.vector.rows;
}

// decimal（d64…）、fixed、packed struct 的值是同宽的整数（运算在 std 里按位模式做；packed 的字段读写检查器拆成了位运算）
pub fn scalar(t: *Type) bool {
    return integer(t) or t.data == .float or enumeration(t) or t.data == .bool_ or t.data == .pointer or t.data == .error_set or t.data == .decimal or t.data == .fixed or packed_struct(t);
}

pub fn compile_time_only(t: *Type) bool {
    return t.data == .meta or t.data == .anyval;
}

pub fn packed_struct(t: *Type) bool {
    return t.data == .struct_ and t.data.struct_.backing != null;
}

pub fn passable(t: *Type) bool {
    return switch (t.data) {
        .array => true,
        .struct_ => true, // packed 的（有 backing）是标量
        .union_ => |u| u.tag != null and enumeration(u.tag.!) and u.variants.items.len == u.tag.!.data.enum_.members.items.len,
        .slice, .interface_, .closure => true,
        .optional => |inner| passable(inner),
        .error_union => |u| passable(u.payload) or u.payload.data == .void_,
        .vector => |v| scalar(v.elem), // 向量、矩阵：按值（SSA），分量是标量
        .gpu_buffer => true, // GPU 的存储缓冲：句柄（target("spirv.VulkanBuffer")）
        .meta, .anyval => true, // type、anyval 的值：只在编译期有，运行时没有内容（展开的 for 里 #params 的项带着它）
        else => scalar(t),
    };
}

pub fn result(t: *Type) bool {
    return passable(t) or t.data == .void_;
}

pub fn is_usize(t: *Type) bool {
    return integer(t) and t.data.int.is_size and !t.data.int.is_signed;
}

// 按下标取元素的：切片、指针、GPU 的存储缓冲
pub fn element(t: *Type) ?*Type {
    return switch (t.data) {
        .slice => |s| s.elem,
        .pointer => |p| p.elem,
        .gpu_buffer => |g| g.elem,
        else => null,
    };
}

pub fn read_only(t: *Type) bool {
    return switch (t.data) {
        .slice => |s| s.is_const,
        .gpu_buffer => |g| !g.writable,
        else => t.data.pointer.is_const,
    };
}

// 仅供验证过基址及支配关系的地址使用。数组元素继承整个存储的 volatile 属性。
pub fn volatile_address(f: *const Function, address: Id) bool {
    var base = f.values.items[address].op.address.base;
    while (true) {
        const parent = switch (base) {
            .array, .optional => |id| id,
            .variant => |v| v.parent,
            else => break,
        };
        base = f.values.items[parent].op.address.base;
    }
    return base == .value and volatile_access(f.values.items[base.value].ty);
}

pub fn volatile_access(t: *Type) bool {
    return t.data == .pointer and t.data.pointer.is_volatile;
}

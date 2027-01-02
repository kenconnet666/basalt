//*
类型：结构上一样的类型只有一个对象（TypeTable 里驻留），比较就是比指针；结构体、枚举、联合按声明各是各的。
名字（type_name 给报错、type_key 给符号）、布局（type_size / type_align / field_offset，照生成时的 LLVM 类型和 x86-64 的 DataLayout 算）。
所有类型从 TypeTable 自己的 Arena 分配，表放掉时一起放。

    var tt = TypeTable.init(a);
    const s = tt.slice(tt.u8_t(), true);        // []const u8，再要一次还是同一个对象
    const name = type_name(a, s);                // "[]const u8"
    tt.deinit();
*//

import builtin;
import std.core.mem;
import std.core.num;
import std.core.math;
import std.core.fmt;
import std.core.collections.{List, HashMap, RawList};
import std.core.text.{ascii};
import std.core.hash;
import basalt.syntax.ast;
import basalt.platform.target as platform;
import .hir;

// distinct 类型：和底下的类型一样表示、另一个类型对象
pub const DistinctName = struct {
    name: []const u8, // geo.Meters
    display: []const u8, // Meters
};

pub const StructField = struct {
    name: []const u8,
    ty: *Type,
    span: ast.Span = .{},
    deprecated: ?[]const u8 = null, // @deprecated("…")：用到时警告 S105
    align: u32 = 0, // @align(n)：至少按 n 对齐（0 是按类型自己的）
    arena: bool = false, // @arena：里面的分配器是区的（regions.bsl）
    also: []const *ast.Node = &.{}, // @also_called("…")：别处管它叫什么（文字的节点），写错字段名时认
    fed: ?Span = null, // 有个地方往里放了区的分配器（Store{ .a = arena.allocator() }）：几个线程一起拿它要内存时说（S121）
    default: ?*hir.Expr = null, // 默认值（编译期常量）；要用时经 resolve.default_of 读
    late: u32 = 0, // 默认值还在排队：是 World.late_defaults 的第几个（从 1 起）
    udas: []*hir.Expr = &.{}, // 库定义的属性的值（编译期常量，#attr / #attrs 读）
    origin: Span = .{}, // #Struct 造的字段：名字抄自哪个写在源码里的字段（LSP 跳到那里；只在有代码索引时记）
};

pub const EnumMember = struct {
    name: []const u8,
    value: i128, // 标签类型的位宽里的值（有符号的按有符号存）
    span: ast.Span = .{},
    deprecated: ?[]const u8 = null,
    udas: []*hir.Expr = &.{}, // 库定义的属性的值
    also: []const *ast.Node = &.{}, // 同 StructField.also
    origin: Span = .{}, // 同 StructField.origin
};

pub const UnionVariant = struct {
    name: []const u8,
    payload: *Type, // 没有载荷的是 void
    span: ast.Span = .{},
    deprecated: ?[]const u8 = null, // 造它的地方警告 S105；switch、is 里还得列着它，不说
    udas: []*hir.Expr = &.{}, // 库定义的属性的值
    also: []const *ast.Node = &.{}, // 同 StructField.also
    origin: Span = .{}, // 同 StructField.origin
};

pub const NamedState = enum { unresolved, resolving, resolved };

// 整数最宽多少位：LLVM 的上限 2^23（用户 2026-12-12 定只做 LLVM 支持的、不做模拟）
pub const max_int_bits = 1 << 23;

// 按声明各是各的类型（结构体、枚举、联合）共有的
pub const Named = struct {
    clear_of: ?*const Type = null, // 查过：里面没有按值套着它（resolve.contains_by_value 记的，只为不重复走）
    name: []const u8 = "", // 符号里的名字：geo.Vec2
    display: []const u8 = "", // 报错里的名字：Vec2
    made_as: []const u8 = "", // display 让别名顶替以前的那个（HashMap(u32, Row)）；没顶替过是空的
    known_as: []const u8 = "", // 没有声明的、用户自己的包起了别名的实例：带着模块的那个别名（store.Product），名字太长时调试器里叫它
    alias: []const u8 = "", // 泛型的实例在定义它的模块里起的名字（导出给 C 时叫它）
    alias_init: ?*ast.Node = null, // 类型函数的实例第一次起别名时别名的右边（const App = query.Schema(…) 的调用）：LSP 按它找写在实参里的项
    alias_unit: u32 = 0, // alias_init 在哪个模块
    decl: ?*ast.Node = null, // 它的 struct { … }
    span: ast.Span = .{},
    name_span: ast.Span = .{},
    state: NamedState = .unresolved,
    partial: bool = false, // 字段、变体正定到一半
    // 解析时填的（selfhost/front/sema/resolve.bsl）。
    // 这里跟着类型走（自己定的：查的时候不用再按类型找一遍）
    unit: u32 = 0, // 在哪个模块里声明（它的成员、方法在那个模块的检查器里解析）
    attrs: []ast.Attr = &.{}, // 声明上的属性（@flags、@align……）
    udas: []*hir.Expr = &.{}, // 声明上库定义的属性的值（编译期常量，#attr / #attrs 读）
    env: ?*hir.Env = null, // 泛型类型的实例：实参的绑定
    site: Span = .{}, // 泛型类型的实例：在哪里造的（它的方法里报的错，附注指到这里）
    depth: u32 = 0, // 泛型类型的实例：实参里最多套着几层实例，加一（自己套自己没完的按它发现）；元组这些是元素里最深的
    ctor: ?*ast.VarDecl = null, // 泛型类型的实例：哪个构造器（RawList($T) 按它的参数推）
    maker: ?*ast.FnDecl = null, // 类型函数（fn Tabs(T: type) type）造的：哪个函数，同上
    outer: ?*Type = null, // 套在类型里的类型（Mutex.Guard）：外面那个，直接写的名字也查它
    members: RawList(Symbol) = .{}, // 类型里的 const / var / 套的类型（用到才解析）
    generic_fns: HashMap([]const u8, *ast.FnDecl) = .{}, // 泛型的方法：调用时按实参造
    methods: HashMap([]const u8, Method) = .{},
    ops: HashMap([]const u8, RawList(*hir.Function)) = .{}, // operator+ 这些：同一个运算符按参数的类型能有几份
    generic_ops: RawList(*ast.FnDecl) = .{}, // 参数里有推断变量的运算符（operator*(a: Self, b: Mat(C, $K))）：用到时按实参造；ops 里有它的名字
};

/// 类型上的一个方法。泛型类型的实例上，func 用到才造（resolve.method_of）：一个实例几十上百个方法，多半没人调，
/// 每个都造的话函数对象和两份全名占了分析内存的一大半
pub const Method = struct { decl: *ast.FnDecl, func: ?*hir.Function = null };

pub const Shape = enum { declared, tuple, anon };

pub const StructInfo = struct {
    named: Named = .{},
    fields: RawList(StructField) = .{},
    shape: Shape = .declared, // 编译器造的（结构一样就是同一个类型）：位置元组、没写类型的结构体字面量
    by_place: bool = false, // #Struct 造的，字段名正好是 "0"、"1"……，只是带着默认值、属性：不是元组类型，照样能一个个走、按编译期的下标取
    backing: ?*Type = null, // packed struct(u8)：按位排，整个就是这个整数
    bit_offset: RawList(u16) = .{},
    byte_packed: bool = false, // @layout(.packed)：按字节紧排
    gpu: u8 = 0, // @layout(.std430 / .std140 / .scalar)：1、2、3，按 GPU 缓冲的规则排（0 是不是）
    align: u32 = 0, // 类型上的 @align(n)
    ct_only: u8 = 0, // comptime_only 的结果：0 没记，1 不是，2 是
    @align(8) extent: u64 = 0, // 算过的大小和对齐（extent_of 记的），0 没记；原子地读写：8 对齐，i386 上 u64 只按 4

    /// 一格一格按位置的：元组、#Struct 照元组的样子造的
    pub fn positional(self: *const StructInfo) bool {
        return self.shape == .tuple or self.by_place;
    }

    pub fn structural(self: *const StructInfo) bool {
        return self.shape != .declared;
    }

    pub fn field_index(self: *const StructInfo, n: []const u8) ?usize {
        for f, i in self.fields.items, [0..) {
            if (f.name == n) return i;
        }
        return null;
    }
};

pub const EnumInfo = struct {
    named: Named = .{},
    tag: ?*Type = null, // 标签的整数类型
    members: RawList(EnumMember) = .{},
    flags: bool = false, // @flags

    /// v 是不是这个枚举的值：某个成员的；位标志的是成员的组合（没有定义以外的位）
    pub fn takes(self: *const EnumInfo, v: i512) bool {
        if (self.flags) return v >= 0 and (v & ~self.all_bits()) == 0;
        for m in self.members.items { if (m.value as i512 == v) return true; }
        return false;
    }

    /// 位标志定义了的位
    pub fn all_bits(self: *const EnumInfo) i512 {
        var out: i512 = 0;
        for m in self.members.items { out |= m.value as i512; }
        return out;
    }

    pub fn member_index(self: *const EnumInfo, n: []const u8) ?usize {
        for m, i in self.members.items, [0..) {
            if (m.name == n) return i;
        }
        return null;
    }
};

pub const UnionInfo = struct {
    choice: bool = false, // 按类型区分的 A | B，每支载荷的类型唯一
    named: Named = .{},
    tag: ?*Type = null, // 标签是一个枚举（union(enum) 时是编译器造的）
    variants: RawList(UnionVariant) = .{},
    @align(8) extent: u64 = 0, // 同 StructInfo.extent

    pub fn variant_index(self: *const UnionInfo, n: []const u8) ?usize {
        for v, i in self.variants.items, [0..) {
            if (v.name == n) return i;
        }
        return null;
    }
};

pub const InterfaceMethod = struct {
    name: []const u8,
    decl: *ast.FnDecl,
    owner_unit: u32 = 0, // 声明它的模块
    slot_sig: ?*Type = null, // 运行时调用使用的签名，首参抹去具体接收者类型
};

pub const InterfaceInfo = struct {
    name: []const u8 = "",
    display: []const u8 = "",
    span: ast.Span = .{},
    attrs: []const ast.Attr = &.{}, // 声明上的属性（@instead）
    methods: RawList(InterfaceMethod) = .{},
    assoc: RawList([]const u8) = .{},
    // 绑了关联类型的接口（Iterator(.{ .Item = u32 })）：关联类型的绑定，方法的签名里照它解析；原来的接口在 bound 里记着各个绑法（同样的绑法是同一个类型）
    env: ?*hir.Env = null,
    bound: HashMap([]const u8, *Type) = .{},
    resolving: bool = false,
    resolved: bool = false,

    pub fn method_index(self: *const InterfaceInfo, n: []const u8) ?usize {
        for m, i in self.methods.items, [0..) {
            if (m.name == n) return i;
        }
        return null;
    }
};

pub const IntInfo = struct {
    bits: u32,
    is_signed: bool,
    is_size: bool,

    // 无界模式和穷尽性检查共用闭区间。u511 的上界已经是 i512 最大值，不能再加一。
    pub fn switch_domain(self: IntInfo) ?hir.Range {
        if (self.bits == 0 or self.bits > 511) return null;
        const magnitude = self.bits - (if (self.is_signed) 1 else 0);
        const top = (1 as i512) << (magnitude as u9);
        return .{ .lo = if (self.is_signed) -top else 0, .hi = top -% 1 };
    }
};

// 内建的十进制（syntax.md 第 2 节，数的类型 ③）：N 位里是系数、小数位数、符号（std/core/math/decimal.bsl）；IR 里就是 iN，
// 运算符、转换、插值由检查器换成调 std.core.decimal 的泛型函数（sema/decimals.bsl）
pub const DecimalKind = enum {
    d64,
    d128,
    d256,
    d512,

    pub fn bits(self: DecimalKind) u32 {
        return switch (self) {
            .d64 => 64,
            .d128 => 128,
            .d256 => 256,
            .d512 => 512,
        };
    }

    pub fn name(self: DecimalKind) []const u8 {
        return switch (self) {
            .d64 => "d64",
            .d128 => "d128",
            .d256 => "d256",
            .d512 => "d512",
        };
    }

    // 系数的位数（低 N - 8 位）
    pub fn coef_bits(self: DecimalKind) u32 {
        return self.bits() - 8;
    }
};

// 浮点的种类（同 LLVM 的 half / bfloat / float / double / x86_fp80 / fp128）：f16 和 bf16 同是 16 位，所以按种类、不按位宽；
// f80 是 x87 的扩展精度（C 的 long double，存的时候占 16 字节），f128 是 IEEE 的四精度（C 的 __float128）
pub const FloatKind = enum {
    f16,
    bf16,
    f32,
    f64,
    f80,
    f128,

    pub fn name(self: FloatKind) []const u8 {
        return switch (self) {
            .f16 => "f16",
            .bf16 => "bf16",
            .f32 => "f32",
            .f64 => "f64",
            .f80 => "f80",
            .f128 => "f128",
        };
    }

    // 值占的位数（f80 存的时候占 16 字节，见 size）
    pub fn bits(self: FloatKind) u32 {
        return switch (self) {
            .f16, .bf16 => 16,
            .f32 => 32,
            .f64 => 64,
            .f80 => 80,
            .f128 => 128,
        };
    }

    // 内存里占的字节（也是对齐）
    pub fn size(self: FloatKind) u64 {
        return if (self == .f80) 16 else self.bits() / 8;
    }

    // 有效位数（含隐含的那一位；f80 的整数位是显式存的）
    pub fn precision(self: FloatKind) u32 {
        return switch (self) {
            .f16 => 11,
            .bf16 => 8,
            .f32 => 24,
            .f64 => 53,
            .f80 => 64,
            .f128 => 113,
        };
    }

    // 指数占的位数
    pub fn exponent_bits(self: FloatKind) u32 {
        return switch (self) {
            .f16 => 5,
            .bf16, .f32 => 8,
            .f64 => 11,
            .f80, .f128 => 15,
        };
    }

    // 每个值都能不丢信息地变成 to（有效位数和指数范围都不比它少）：f16 → f32，bf16 → f32，f64 → f80 → f128；f16 和 bf16 互相不行
    pub fn widens_to(self: FloatKind, to: FloatKind) bool {
        return self.precision() <= to.precision() and self.exponent_bits() <= to.exponent_bits();
    }

    // f64 装得下它的每个值（编译期的浮点按 f64 存，eval.bsl）
    pub fn fits_f64(self: FloatKind) bool {
        return self.widens_to(.f64);
    }

    // 位模式的格式（math.RatBig.to_float_bits 舍入用）
    pub fn format(self: FloatKind) math.Format {
        return switch (self) {
            .f16 => math.f16_format,
            .bf16 => math.bf16_format,
            .f32 => math.f32_format,
            .f64 => math.f64_format,
            .f80 => math.f80_format,
            .f128 => math.f128_format,
        };
    }
};

const Double = math.soft_float.Soft(f64);

// 编译期的浮点值（按 f64 存，eval.bsl）舍入到 k 的精度：f64 / f80 / f128 原样（f80 / f128 的值都是 f64 装得下的）
pub fn round_float(k: FloatKind, z: f64) f64 {
    return switch (k) {
        .f32 => (z as f32) as f64,
        .f16 => Double.from_rep(Double.extend(f16, Double.trunc(f16, Double.rep(z)))),
        .bf16 => Double.from_rep(Double.extend(bf16, Double.trunc(bf16, Double.rep(z)))),
        else => z,
    };
}

// 2^n（-1022 <= n <= 1023）
pub fn pow2(n: i32) f64 {
    return #bit_cast(f64, ((n + 1023) as u64) << 52);
}

// f64 转换为目标格式的位模式。窄格式直接舍入，宽格式精确扩展。
pub fn float_bits(x: f64, k: FloatKind) u128 {
    switch (k) {
        .f64 => return #bit_cast(u64, x),
        .f32 => return #bit_cast(u32, x as f32),
        .f16 => return Double.trunc(f16, Double.rep(x)),
        .bf16 => return Double.trunc(bf16, Double.rep(x)),
        else => {},
    }
    const p = k.precision();
    const eb = k.exponent_bits();
    const emax: i32 = (1 << ((eb - 1) as u5)) - 1;
    const frac_bits: u32 = if (k == .f80) 63 else p - 1; // f80 的整数位显式存在第 63 位
    const sign: u128 = if (#bit_cast(u64, x) >> 63 != 0) (1 as u128) << ((frac_bits + (if (k == .f80) 1
        else 0) + eb) as u7)
        else 0;
    const exp_shift: u7 = (frac_bits + (if (k == .f80) 1 else 0)) as u7;
    const all_ones: u128 = ((1 as u128) << (eb as u7)) - 1;
    const int_bit: u128 = if (k == .f80) (1 as u128) << 63 else 0;
    if (x != x) return (all_ones << exp_shift) | int_bit | ((1 as u128) << ((frac_bits - 1) as u7));
    const a = if (x < 0) -x else x;
    if (a == 0) return sign;
    if (a == #bit_cast(f64, (0x7ff0_0000_0000_0000 as u64))) return sign | (all_ones << exp_shift) | int_bit;
    // a = m × 2^e，m 是 53 位以内的整数
    const raw = #bit_cast(u64, a);
    const biased = ((raw >> 52) & 0x7ff) as i32;
    var m: u64 = raw & ((1 << 52) - 1);
    var e: i32 = 0;
    if (biased == 0) {
        e = -1074;
    } else {
        m |= 1 << 52;
        e = biased - 1075;
    }
    const top = 63 - (#clz(m) as i32); // m 的最高位
    const ex = e + top; // a = 1.xxx × 2^ex
    // 这里只剩 f80 和 f128。即使是最小的非零 f64，扩大后也能用规格化数精确表示。
    const mant = (m as u128) << ((frac_bits as i32 - top) as u7);
    const field = if (k == .f80) mant else mant & (((1 as u128) << (frac_bits as u7)) - 1);
    return sign | (((ex + emax) as u128) << exp_shift) | field;
}

// k 的位模式 → 值；f64 装不下时（f80 / f128）是 null
pub fn float_from_bits(raw: u128, k: FloatKind) ?f64 {
    switch (k) {
        .f64 => return #bit_cast(f64, #trunc(u64, raw)),
        .f32 => return #bit_cast(f32, #trunc(u32, raw)) as f64,
        .f16 => return Double.from_rep(Double.extend(f16, #trunc(u16, raw))),
        .bf16 => return Double.from_rep(Double.extend(bf16, #trunc(u16, raw))),
        else => {},
    }
    const p = k.precision();
    const eb = k.exponent_bits();
    const emax: i32 = (1 << ((eb - 1) as u5)) - 1;
    const frac_bits: u32 = if (k == .f80) 63 else p - 1;
    const exp_shift: u7 = (frac_bits + (if (k == .f80) 1 else 0)) as u7;
    const neg = ((raw >> (exp_shift + (eb as u7))) & 1) != 0;
    const biased = ((raw >> exp_shift) & (((1 as u128) << (eb as u7)) - 1)) as i32;
    const frac = raw & (((1 as u128) << (frac_bits as u7)) - 1);
    const inf = #bit_cast(f64, (0x7ff0_0000_0000_0000 as u64));
    if (biased == (1 << (eb as u5)) - 1) {
        if (frac != 0) return #bit_cast(f64, (0x7ff8_0000_0000_0000 as u64));
        return if (neg) -inf else inf;
    }
    // 值 = m × 2^e
    var m: u128 = frac;
    var e: i32 = 0;
    if (k == .f80) {
        m = raw & ((1 << 64) - 1);
        if (biased != 0 and (m >> 63) == 0) return null; // 没有整数位的“非正规数”：x87 不认
        e = (if (biased == 0) 1 else biased) - emax - 63;
    } else if (biased == 0) {
        e = 1 - emax - frac_bits as i32;
    } else {
        m |= (1 as u128) << (frac_bits as u7);
        e = biased - emax - frac_bits as i32;
    }
    if (m == 0) return if (neg) -0.0 else 0.0;
    const tz = #ctz(m) as i32;
    m >>= tz as u7;
    e += tz;
    if (m >> 53 != 0) return null; // 有效位数比 f64 多
    // 2^e 分两步乘，免得中间溢出；结果不精确时（太大、太小）不认
    // 上面已限制到 53 位。经 u64 转换可避免 32 位宿主依赖缺失的 __floatuntidf。
    const d = (m as u64) as f64;
    var y = d;
    var left = e;
    while (left > 1000) {
        y *= pow2(1000);
        left -= 1000;
    }
    while (left < -1000) {
        y *= pow2(-1000);
        left += 1000;
    }
    y *= pow2(left);
    if (y == inf or float_bits(y, k) != (raw & ~((1 as u128) << (exp_shift + (eb as u7))))) return null;
    return if (neg) -y else y;
}
// is_volatile：*volatile T，经它的读写是 volatile 的（syntax.md 第 19.3 节）
pub const PointerInfo = struct { elem: *Type, is_const: bool, many: bool, zero_end: bool, is_volatile: bool = false };
pub const SliceInfo = struct { elem: *Type, is_const: bool, zero_end: bool };

// 只调整指针或切片的访问限定，不改变表示。检查器要拒绝恢复写权限、丢失 volatile 或凭空增加零结尾保证。
pub fn can_requalify(from: *Type, to: *Type) bool {
    if (from.data == .pointer and to.data == .pointer) {
        const a = from.data.pointer;
        const b = to.data.pointer;
        return behind_ok(a.elem, b.elem, b.is_const)
            and a.many == b.many
            and (b.is_const or !a.is_const)
            and (b.is_volatile or !a.is_volatile)
            and (a.zero_end or !b.zero_end);
    }
    if (from.data == .slice and to.data == .slice) {
        const a = from.data.slice;
        const b = to.data.slice;
        return behind_ok(a.elem, b.elem, b.is_const) and (b.is_const or !a.is_const) and (a.zero_end or !b.zero_end);
    }
    return false;
}

/// 指着的东西 a 当 b 看行不行：一样；或者外面这层只读时里面也能变成只读的——[][]u8 当 []const []const u8、*[]u8 当 *const []const u8。
/// 外面能写的不行（同 C++ 的 T** 不能当 const T**）：经它放进去一个只读的，原来那边就能写它了
pub fn behind_ok(a: *Type, b: *Type, read_only: bool) bool {
    return a == b or (read_only and can_requalify(a, b));
}

pub const ArrayInfo = struct { elem: *Type, len: u64 };
pub const VectorInfo = struct { elem: *Type, len: u32, rows: u32 }; // rows > 0 是矩阵（按列主序）
pub const GpuTexInfo = struct { elem: ?*Type, dim: u8 = 0 }; // dim：0 = 2D、1 = 3D、2 = 2D 数组（x、y、层）、3 = 1D（坐标是标量）； // gpu.Texture2D(T)（elem = T）、gpu.Sampler（elem = null）：着色器的资源句柄
pub const GpuBufferInfo = struct { elem: *Type, writable: bool, uniform: bool = false }; // gpu.Buffer(T) / gpu.RwBuffer(T) / gpu.Uniform(T)（uniform：一个 T，按 std140 的布局，只读；下标 0 取它）
// 二进制定点 #Fixed(i32, 16)（数的类型 ④）：存的就是整数 raw，值是 raw / 2^frac；IR 里是那个整数类型
pub const FixedInfo = struct { int: *Type, frac: u32 };
pub const ErrorUnionInfo = struct { payload: *Type }; // !T：错误都是 anyerror
pub const FnInfo = struct { params: []*Type, ret: *Type, variadic: bool = false }; // variadic：C 的变参函数（printf）

// 类型的种类和内容：标签的名字撞关键字的后面加 _
pub const Data = union(enum) {
    void_,
    noreturn,
    bool_,
    int: IntInfo,
    float: FloatKind,
    decimal: DecimalKind,
    fixed: FixedInfo,
    pointer: PointerInfo,
    slice: SliceInfo,
    array: ArrayInfo,
    struct_: *StructInfo,
    enum_: *EnumInfo,
    union_: *UnionInfo,
    optional: *Type,
    error_set, // anyerror：一个错误值（全程序的错误编号）
    error_union: ErrorUnionInfo,
    function: FnInfo,
    interface_: *InterfaceInfo,
    closure: *Type, // 签名（function）
    vector: VectorInfo,
    gpu_tex: GpuTexInfo, // 纹理、采样器的句柄（只在 @group @binding 的模块变量里）
    gpu_buffer: GpuBufferInfo, // GPU 的存储缓冲（syntax.md 第 19.2 节）：句柄，下标是元素
    meta, // type
    anyval, // #StructField 的 .default
    untyped_int,
    untyped_float,
    enum_literal, // 没有类型可落的 .名字（同 Zig 的 enum literal）：只在编译期有，#tag_name 读名字，碰到枚举时转成它的成员
    error_, // 出过错的地方：和什么都兼容
};

pub const Type = struct {
    data: Data,
    distinct_name: ?*const DistinctName = null,
    /// 是指针、可空的指针：是怎样的指针
    pub fn any_pointer(self: *const Type) ?PointerInfo {
        const t = if (self.data == .optional) self.data.optional else self;
        return if (t.data is .pointer p) p else null;
    }

    pub fn is_optional_pointer(self: *const Type) bool {
        return self.data == .optional and self.data.optional.data == .pointer;
    }

    pub fn is_int(self: *const Type) bool {
        return self.data == .int;
    }

    pub fn is_float(self: *const Type) bool {
        return self.data == .float;
    }

    pub fn is_decimal(self: *const Type) bool {
        return self.data == .decimal;
    }

    pub fn is_fixed(self: *const Type) bool {
        return self.data == .fixed;
    }

    pub fn is_numeric(self: *const Type) bool {
        return switch (self.data) {
            .int, .float, .decimal, .fixed, .untyped_int, .untyped_float => true,
            else => false,
        };
    }

    pub fn is_untyped(self: *const Type) bool {
        return self.data == .untyped_int or self.data == .untyped_float;
    }

    // 具名类型（结构体、枚举、联合）共有的部分；别的是 null
    pub fn named(self: *Type) ?*Named {
        return switch (self.data) {
            .struct_ => |s| &s.named,
            .enum_ => |e| &e.named,
            .union_ => |u| &u.named,
            else => null,
        };
    }
};

// 驻留用的键
@derive(.eq, .hash)
const IntKey = struct { bits: u32, is_signed: bool, is_size: bool };
@derive(.eq, .hash)
const PtrKey = struct { elem: *Type, is_const: bool, many: bool, zero_end: bool, is_volatile: bool };
@derive(.eq, .hash)
const SliceKey = struct { elem: *Type, is_const: bool, zero_end: bool };
@derive(.eq, .hash)
const ArrayKey = struct { elem: *Type, len: u64 };
@derive(.eq, .hash)
const VecKey = struct { elem: *Type, len: u32, rows: u32 };
@derive(.eq, .hash)
const GpuBufferKey = struct { elem: *Type, writable: bool, uniform: bool };
@derive(.eq, .hash)
const FixedKey = struct { int: *Type, frac: u32 };

pub const TypeTable = struct {
    arena: mem.Arena,
    frozen: bool = false, // 正在生成代码：几个线程一起读，不许再添（make 看着）
    void_t: *Type,
    noreturn_t: *Type,
    bool_t: *Type,
    untyped_int_t: *Type,
    untyped_float_t: *Type,
    enum_literal_t: *Type,
    error_t: *Type,
    meta_t: *Type,
    anyval_t: *Type,
    floats: [6]*Type, // 按 FloatKind 的次序
    decimals: [4]*Type, // 按 DecimalKind 的次序
    any_error_t: *Type,
    named_types: RawList(*Type) = .{}, // 造过的结构体、枚举、联合：增量检查平移它们的位置
    ints: HashMap(IntKey, *Type) = .{},
    pointers: HashMap(PtrKey, *Type) = .{},
    slices: HashMap(SliceKey, *Type) = .{},
    arrays: HashMap(ArrayKey, *Type) = .{},
    vectors: HashMap(VecKey, *Type) = .{},
    gpu_buffers: HashMap(GpuBufferKey, *Type) = .{},
    gpu_texs: HashMap(u64, *Type) = .{}, // 纹理：按（分量类型, 维度）
    gpu_sampler: ?*Type = null,
    fixeds: HashMap(FixedKey, *Type) = .{},
    optionals: HashMap(*Type, *Type) = .{},
    error_unions: HashMap(*Type, *Type) = .{},
    functions: HashMap([]const u8, *Type) = .{}, // 键：参数和返回类型的地址连起来
    closures: HashMap(*Type, *Type) = .{},
    tuples: HashMap([]const u8, *Type) = .{},
    choices: HashMap([]const u8, *Type) = .{},
    anon_structs: HashMap([]const u8, *Type) = .{},
    // 用到时才建的
    struct_field: ?*Type = null,
    enum_field: ?*Type = null,
    decl_rec: ?*Type = null,
    decl_kind: ?*Type = null,
    param_rec: ?*Type = null,
    part_rec: ?*Type = null,
    src: ?*Type = null,
    os: ?*Type = null,
    mode: ?*Type = null,
    sanitize: ?*Type = null,
    type_kind: ?*Type = null,
    anyopaque_t: ?*Type = null,
    per_paste_t: ?*Type = null,
    layout: platform.Layout = .{}, // 目标的数据布局（World.setup 按 opts.target 设）：usize 的宽度、type_size 这些

    pub fn init(a: mem.Allocator) TypeTable {
        const arena = mem.Arena.init(a);
        var t = TypeTable{
            .arena,
            .void_t = undefined,
            .noreturn_t = undefined,
            .bool_t = undefined,
            .untyped_int_t = undefined,
            .untyped_float_t = undefined,
            .enum_literal_t = undefined,
            .error_t = undefined,
            .meta_t = undefined,
            .anyval_t = undefined,
            .floats = undefined,
            .decimals = undefined,
            .any_error_t = undefined,
        };
        t.void_t = t.make(.void_);
        t.noreturn_t = t.make(.noreturn);
        t.bool_t = t.make(.bool_);
        t.untyped_int_t = t.make(.untyped_int);
        t.untyped_float_t = t.make(.untyped_float);
        t.enum_literal_t = t.make(.enum_literal);
        t.error_t = t.make(.error_);
        t.meta_t = t.make(.meta);
        t.anyval_t = t.make(.anyval);
        const kinds = [6]FloatKind{ .f16, .bf16, .f32, .f64, .f80, .f128 };
        for k, i in kinds, [0..) { t.floats[i] = t.make(.{ .float = k }); }
        const dkinds = [4]DecimalKind{ .d64, .d128, .d256, .d512 };
        for k, i in dkinds, [0..) { t.decimals[i] = t.make(.{ .decimal = k }); }
        t.any_error_t = t.make(.error_set);
        return t;
    }

    pub fn deinit(self: *TypeTable) void {
        // 表里的键和值都在 Arena 里；表本身的数组也从 Arena 分配
        self.arena.deinit();
    }

    @arena
    fn al(self: *TypeTable) mem.Allocator {
        return self.arena.allocator();
    }

    fn make(self: *TypeTable, data: Data) *Type {
        // 几个线程一起读着的时候添一个就是竞态：平常没事、偶尔崩（2026-12-30 撞到过一处）。带检查的版本每次都报
        if (builtin.mode == .debug and self.frozen)
            #panic("a type is made while the code is being generated: several threads are reading the table");
        const t = mem.create(self.al(), Type);
        t.* = .{ .data };
        return t;
    }

    fn dup(self: *TypeTable, s: []const u8) []const u8 {
        return mem.dupe(self.al(), u8, s);
    }

    pub fn int_t(self: *TypeTable, bits: u32, is_signed: bool, is_size: bool) *Type {
        const k = IntKey{ .bits, .is_signed, .is_size };
        if (self.ints.get(k)) |t| return t;
        const t = self.make(.{ .int = .{ .bits, .is_signed, .is_size } });
        self.ints.put(self.al(), k, t);
        return t;
    }

    pub fn usize_t(self: *TypeTable) *Type {
        return self.int_t((self.layout.ptr * 8) as u32, false, true);
    }

    pub fn u8_t(self: *TypeTable) *Type {
        return self.int_t(8, false, false);
    }

    pub fn float_t(self: *TypeTable, k: FloatKind) *Type {
        return self.floats[switch (k) {
            .f16 => 0,
            .bf16 => 1,
            .f32 => 2,
            .f64 => 3,
            .f80 => 4,
            .f128 => 5,
        }];
    }

    pub fn decimal_t(self: *TypeTable, k: DecimalKind) *Type {
        return self.decimals[switch (k) {
            .d64 => 0,
            .d128 => 1,
            .d256 => 2,
            .d512 => 3,
        }];
    }

    pub fn f32_t(self: *TypeTable) *Type {
        return self.float_t(.f32);
    }

    pub fn f64_t(self: *TypeTable) *Type {
        return self.float_t(.f64);
    }

    pub fn pointer(self: *TypeTable, elem: *Type, is_const: bool, many: bool, zero_end: bool) *Type {
        return self.pointer_of(.{ .elem, .is_const, .many, .zero_end });
    }

    // 指着、装着出错的类型的（*T、[]T、[n]T、?T、!T，T 没解析出来）还是出错的类型：报过一次了，
    // 后面在它上面取字段、调方法不再连带报“*<error> has no method …”
    pub fn pointer_of(self: *TypeTable, p: PointerInfo) *Type {
        if (p.elem.data == .error_) return self.error_t;
        const z = p.zero_end and p.many; // 只有 [*]T 能带结束符
        const k = PtrKey{
            .elem = p.elem,
            .is_const = p.is_const,
            .many = p.many,
            .zero_end = z,
            .is_volatile = p.is_volatile
        };
        if (self.pointers.get(k)) |t| return t;
        const t = self.make(.{ .pointer = .{
            .elem = p.elem,
            .is_const = p.is_const,
            .many = p.many,
            .zero_end = z,
            .is_volatile = p.is_volatile
        } });
        self.pointers.put(self.al(), k, t);
        return t;
    }

    pub fn slice(self: *TypeTable, elem: *Type, is_const: bool) *Type {
        return self.slice_z(elem, is_const, false);
    }

    pub fn slice_z(self: *TypeTable, elem: *Type, is_const: bool, zero_end: bool) *Type {
        if (elem.data == .error_) return self.error_t;
        const k = SliceKey{ .elem, .is_const, .zero_end };
        if (self.slices.get(k)) |t| return t;
        const t = self.make(.{ .slice = .{ .elem, .is_const, .zero_end } });
        self.slices.put(self.al(), k, t);
        return t;
    }

    pub fn array(self: *TypeTable, elem: *Type, len: u64) *Type {
        if (elem.data == .error_) return self.error_t;
        const k = ArrayKey{ .elem, .len };
        if (self.arrays.get(k)) |t| return t;
        const t = self.make(.{ .array = .{ .elem, .len } });
        self.arrays.put(self.al(), k, t);
        return t;
    }

    // rows > 0 是矩阵
    pub fn vector(self: *TypeTable, elem: *Type, len: u32, rows: u32) *Type {
        const k = VecKey{ .elem, .len, .rows };
        if (self.vectors.get(k)) |t| return t;
        const t = self.make(.{ .vector = .{ .elem, .len, .rows } });
        self.vectors.put(self.al(), k, t);
        return t;
    }

    // 纹理 gpu.Texture2D(T)、采样器 gpu.Sampler（elem 是 null）
    pub fn gpu_tex(self: *TypeTable, elem: ?*Type, dim: u8) *Type {
        const e = elem ?? {
            if (self.gpu_sampler) |t| return t;
            const t = self.make(.{ .gpu_tex = .{ .elem = null, .dim = 0 } });
            self.gpu_sampler = t;
            return t;
        };
        const key = (#int_from_ptr(e) as u64) * 4 + (dim as u64);
        if (self.gpu_texs.get(key)) |t| return t;
        const t = self.make(.{ .gpu_tex = .{ .elem = e, .dim = dim } });
        self.gpu_texs.put(self.al(), key, t);
        return t;
    }

    // GPU 的存储缓冲：gpu.Buffer(T)（只读）、gpu.RwBuffer(T)
    pub fn gpu_buffer(self: *TypeTable, elem: *Type, writable: bool, uniform: bool) *Type {
        const k = GpuBufferKey{ .elem, .writable, .uniform };
        if (self.gpu_buffers.get(k)) |t| return t;
        const t = self.make(.{ .gpu_buffer = .{ .elem, .writable, .uniform } });
        self.gpu_buffers.put(self.al(), k, t);
        return t;
    }

    // #Fixed(int, frac)：int 是整数类型，0 <= frac <= 位宽（调用方查）
    pub fn fixed(self: *TypeTable, int: *Type, frac: u32) *Type {
        const k = FixedKey{ .int, .frac };
        if (self.fixeds.get(k)) |t| return t;
        const t = self.make(.{ .fixed = .{ .int, .frac } });
        self.fixeds.put(self.al(), k, t);
        return t;
    }

    pub fn optional(self: *TypeTable, elem: *Type) *Type {
        if (elem.data == .error_) return self.error_t;
        if (self.optionals.get(elem)) |t| return t;
        const t = self.make(.{ .optional = elem });
        self.optionals.put(self.al(), elem, t);
        return t;
    }

    pub fn any_error(self: *TypeTable) *Type {
        return self.any_error_t;
    }

    // !T
    pub fn error_union(self: *TypeTable, payload: *Type) *Type {
        if (payload.data == .error_) return self.error_t;
        if (self.error_unions.get(payload)) |t| return t;
        const t = self.make(.{ .error_union = .{ .payload } });
        self.error_unions.put(self.al(), payload, t);
        return t;
    }

    // 一串类型的地址连成键
    fn addr_key(self: *TypeTable, types: []const *Type, extra: ?*Type) []const u8 {
        var k: RawList(u8) = .{};
        for t in types { put_addr(self.al(), &k, t); }
        if (extra != null) {
            k.push(self.al(), '>');
            put_addr(self.al(), &k, extra);
        }
        return k.to_owned_slice(self.al());
    }

    pub fn function(self: *TypeTable, params: []const *Type, ret: *Type, variadic: bool = false) *Type {
        const fixed = self.addr_key(params, ret);
        const k = if (variadic) fmt.alloc_print(self.al(), $"{fixed}...") else fixed;
        if (self.functions.get(k)) |t| return t;
        const ps = mem.dupe(self.al(), *Type, params);
        const t = self.make(.{ .function = .{ .params = ps, .ret, .variadic } });
        self.functions.put(self.al(), k, t);
        return t;
    }

    pub fn closure(self: *TypeTable, sig: *Type) *Type {
        if (self.closures.get(sig)) |t| return t;
        const t = self.make(.{ .closure = sig });
        self.closures.put(self.al(), sig, t);
        return t;
    }

    pub fn new_struct(self: *TypeTable) *Type {
        const s = mem.create(self.al(), StructInfo);
        s.* = .{};
        return self.listed(self.make(.{ .struct_ = s }));
    }

    pub fn new_enum(self: *TypeTable) *Type {
        const e = mem.create(self.al(), EnumInfo);
        e.* = .{};
        return self.listed(self.make(.{ .enum_ = e }));
    }

    pub fn new_union(self: *TypeTable) *Type {
        const u = mem.create(self.al(), UnionInfo);
        u.* = .{};
        return self.listed(self.make(.{ .union_ = u }));
    }

    fn listed(self: *TypeTable, t: *Type) *Type {
        self.named_types.push(self.al(), t);
        return t;
    }

    pub fn new_interface(self: *TypeTable) *Type {
        const i = mem.create(self.al(), InterfaceInfo);
        i.* = .{};
        return self.make(.{ .interface_ = i });
    }

    // 编译器自己建的、已经解析好的结构体
    fn builtin_struct(self: *TypeTable, name: []const u8, fields: []const StructField) *Type {
        const t = self.new_struct();
        const s = t.data.struct_;
        s.named.name = name;
        s.named.display = name;
        s.named.state = .resolved;
        s.fields.append_slice(self.al(), fields);
        return t;
    }

    fn builtin_enum(self: *TypeTable, name: []const u8, members: []const []const u8) *Type {
        const t = self.new_enum();
        const e = t.data.enum_;
        e.named.name = name;
        e.named.display = name;
        e.tag = self.int_t(8, false, false);
        for m, i in members, [0..) { e.members.push(self.al(), .{ .name = m, .value = i as i128 }); }
        e.named.state = .resolved;
        return t;
    }

    // 反射的记录：#StructField .{ .name, .type, .default }、#EnumField .{ .name, .value }
    pub fn struct_field_t(self: *TypeTable) *Type {
        if (self.struct_field) |t| return t;
        const str = self.slice(self.u8_t(), true);
        const none = mem.create(self.al(), hir.Expr); // .default 不写是“没有默认值”（一个 anyval 的 undef）
        none.* = .{ .ty = self.anyval_t, .span = .{}, .data = .undef };
        // .attrs：字段上库定义的属性的编号（World.attr_sets 的下标，0 是没有；#attr(f, T) 按它读，#Struct 造的字段也带着）
        const no_attrs = mem.create(self.al(), hir.Expr);
        no_attrs.* = .{ .ty = self.int_t(32, false, false), .span = .{}, .data = .{ .int = 0 } };
        const fields = [5]StructField{
            .{ .name = "name", .ty = str },
            .{ .name = "type", .ty = self.meta_t },
            .{ .name = "default", .ty = self.anyval_t, .default = none },
            .{ .name = "attrs", .ty = no_attrs.ty, .default = no_attrs },
            .{ .name = "doc", .ty = str, .default = self.empty_str() }
        };
        const t = self.builtin_struct("#StructField", &fields);
        self.struct_field = t;
        return t;
    }

    pub fn enum_field_t(self: *TypeTable) *Type {
        if (self.enum_field) |t| return t;
        const str = self.slice(self.u8_t(), true);
        const no_attrs = mem.create(self.al(), hir.Expr); // .attrs：同 #StructField 的
        no_attrs.* = .{ .ty = self.int_t(32, false, false), .span = .{}, .data = .{ .int = 0 } };
        const fields = [4]StructField{
            .{ .name = "name", .ty = str },
            .{ .name = "value", .ty = self.int_t(64, true, false) },
            .{ .name = "attrs", .ty = no_attrs.ty, .default = no_attrs },
            .{ .name = "doc", .ty = str, .default = self.empty_str() }
        };
        const t = self.builtin_struct("#EnumField", &fields);
        self.enum_field = t;
        return t;
    }

    // #decls(T) 的一项：类型里（或者模块里）的一个声明——名字、哪种、是不是 pub、库定义的属性（编号同 #StructField 的 .attrs）、文档注释
    pub fn decl_t(self: *TypeTable) *Type {
        if (self.decl_rec) |t| return t;
        const str = self.slice(self.u8_t(), true);
        const u32_t = self.int_t(32, false, false);
        const fields = [5]StructField{
            .{ .name = "name", .ty = str },
            .{ .name = "kind", .ty = self.decl_kind_t() },
            .{ .name = "is_pub", .ty = self.bool_t },
            .{ .name = "attrs", .ty = u32_t },
            .{ .name = "doc", .ty = str }
        };
        const t = self.builtin_struct("#Decl", &fields);
        self.decl_rec = t;
        return t;
    }

    pub fn decl_kind_t(self: *TypeTable) *Type {
        if (self.decl_kind) |t| return t;
        self.decl_kind = self.builtin_enum("#DeclKind", &.{ "function", "constant", "variable", "type" });
        return self.decl_kind;
    }

    // #parts(s) 的一段：字面的文字（.hole 是 false），或者一个洞（.text 是它的源码、.spec 是冒号后面的格式）
    pub fn part_t(self: *TypeTable) *Type {
        if (self.part_rec) |t| return t;
        const str = self.slice(self.u8_t(), true);
        const fields = [3]StructField{
            .{ .name = "text", .ty = str },
            .{ .name = "hole", .ty = self.bool_t },
            .{ .name = "spec", .ty = str }
        };
        const t = self.builtin_struct("#Part", &fields);
        self.part_rec = t;
        return t;
    }

    // #params(f) 的一项：参数的名字、类型、默认值（没有是 undef）、文档注释里 @param 那条
    pub fn param_t(self: *TypeTable) *Type {
        if (self.param_rec) |t| return t;
        const str = self.slice(self.u8_t(), true);
        const none = mem.create(self.al(), hir.Expr);
        none.* = .{ .ty = self.anyval_t, .span = .{}, .data = .undef };
        const fields = [4]StructField{
            .{ .name = "name", .ty = str },
            .{ .name = "type", .ty = self.meta_t },
            .{ .name = "default", .ty = self.anyval_t, .default = none },
            .{ .name = "doc", .ty = str }
        };
        const t = self.builtin_struct("#Param", &fields);
        self.param_rec = t;
        return t;
    }

    fn empty_str(self: *TypeTable) *hir.Expr {
        const e = mem.create(self.al(), hir.Expr);
        e.* = .{ .ty = self.slice(self.u8_t(), true), .span = .{}, .data = .{ .str = "" } };
        return e;
    }

    // import builtin 里的：Src .{ .file, .line, .func }、Os、Mode、Sanitize
    pub fn src_t(self: *TypeTable) *Type {
        if (self.src) |t| return t;
        const str = self.slice(self.u8_t(), true);
        const fields = [3]StructField{
            .{ .name = "file", .ty = str },
            .{ .name = "line", .ty = self.int_t(32, false, false) },
            .{ .name = "func", .ty = str }
        };
        const t = self.builtin_struct("builtin.Src", &fields);
        self.src = t;
        return t;
    }

    pub fn os_t(self: *TypeTable) *Type {
        if (self.os) |t| return t;
        self.os = self.builtin_enum("builtin.Os", &.{
            "windows", "linux", "macos", "android", "wasi", "vulkan", "amdhsa", "webgpu", "none"
        }); // 次序同 selfhost/platform/target.bsl 的 Os
        return self.os;
    }

    pub fn mode_t(self: *TypeTable) *Type {
        if (self.mode) |t| return t;
        self.mode = self.builtin_enum("builtin.Mode", &.{ "debug", "release" });
        return self.mode;
    }

    pub fn sanitize_t(self: *TypeTable) *Type {
        if (self.sanitize) |t| return t;
        self.sanitize = self.builtin_enum("builtin.Sanitize", &.{ "none", "address", "thread" });
        return self.sanitize;
    }

    // #type_kind(T) 的结果：和关键字同名的后面加 _
    pub fn type_kind_t(self: *TypeTable) *Type {
        if (self.type_kind) |t| return t;
        self.type_kind = self.builtin_enum("#TypeKind", &.{
            "void", "noreturn", "bool", "int", "float", "pointer", "slice", "array", "struct_", "enum_", "union_",
            "optional", "error_set", "error_union", "function", "interface_", "closure", "type",
            "decimal", "fixed", "vector", "matrix"
        });
        return self.type_kind;
    }

    // 不知道是什么的一块内存（C 的 void * 指着的）：没有字段的结构体
    pub fn anyopaque(self: *TypeTable) *Type {
        if (self.anyopaque_t) |t| return t;
        self.anyopaque_t = self.builtin_struct("anyopaque", &.{});
        return self.anyopaque_t;
    }

    // fn 的回调参数里只在那里出现的 $X：每次贴的时候按实参定，实例里先绑这个占位的类型
    pub fn per_paste(self: *TypeTable) *Type {
        if (self.per_paste_t) |t| return t;
        self.per_paste_t = self.builtin_struct("(inferred at each callback call)", &.{});
        return self.per_paste_t;
    }

    // 错误集和其他类型一样，null 是没有载荷的独立标签。
    pub fn choice(self: *TypeTable, elems: []const *Type, nullable: bool) *Type {
        const k = self.addr_key(elems, if (nullable) self.void_t else null);
        if (self.choices.get(k)) |t| return t;
        const t = self.new_union();
        const u = t.data.union_;
        u.choice = true;
        const tag = self.new_enum();
        const et = tag.data.enum_;
        const count = elems.len + (if (nullable) 1 else 0);
        et.tag = self.int_t(if (count <= 256) 8 else if (count <= 65536) 16 else 32, false, false);
        u.tag = tag;
        var key = List(u8).init(self.al());
        defer key.deinit();
        var text = List(u8).init(self.al());
        defer text.deinit();
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const absent = i == elems.len;
            const ty = if (absent) self.void_t else elems[i];
            const name = if (absent) "null" else type_name(self.al(), ty);
            const id = if (absent) "null" else type_key(self.al(), ty);
            if (i > 0) text.append_slice(" | ");
            text.append_slice(name);
            key.append_slice(fmt.alloc_print(self.al(), $"{id.len}:{id}"));
            u.variants.push(self.al(), .{ .name, .payload = ty });
            et.members.push(self.al(), .{ .name, .value = i as i128 });
        }
        u.named = .{
            .state = .resolved,
            .name = fmt.alloc_print(self.al(), $"choice({bounded(self.al(), key.items)})"),
            .display = shown(self.al(), text.items)
        };
        et.named = .{
            .state = .resolved,
            .name = fmt.alloc_print(self.al(), $"{u.named.name}.Tag"),
            .display = fmt.alloc_print(self.al(), $"{u.named.display}.Tag")
        };
        u.named.depth = deepest(elems);
        self.choices.put(self.al(), k, t);
        return t;
    }

    // 元组：元素的类型一样就是同一个对象；字段名 0、1……
    pub fn tuple(self: *TypeTable, elems: []const *Type) *Type {
        const k = self.addr_key(elems, null);
        if (self.tuples.get(k)) |t| return t;
        const t = self.new_struct();
        const s = t.data.struct_;
        s.shape = .tuple;
        s.named.state = .resolved;
        var key = List(u8).init(self.al());
        defer key.deinit();
        var text = List(u8).init(self.al());
        defer text.deinit();
        for e, i in elems, [0..) {
            const name = fmt.alloc_print(self.al(), $"{i}");
            s.fields.push(self.al(), .{ .name, .ty = e });
            if (i > 0) {
                key.push(',');
                text.append_slice(", ");
            }
            key.append_slice(type_key(self.al(), e));
            text.append_slice(type_name(self.al(), e));
        }
        s.named.name = fmt.alloc_print(self.al(), $"tuple({bounded(self.al(), key.items)})");
        s.named.depth = deepest(elems);
        s.named.display = if (elems.len == 0) ".{}"
            else fmt.alloc_print(self.al(), $".{{ {shown(self.al(), text.items)} }}");
        self.tuples.put(self.al(), k, t);
        return t;
    }

    // 没写类型的结构体字面量：字段名和类型一样就是同一个对象
    pub fn anon_struct(self: *TypeTable, names: []const []const u8, types: []const *Type) *Type {
        var kb = List(u8).init(self.al());
        for n in names {
            kb.append_slice(n);
            kb.push(0);
        }
        kb.append_slice(self.addr_key(types, null));
        const k = kb.to_owned_slice();
        if (self.anon_structs.get(k)) |t| return t;
        const t = self.new_struct();
        const s = t.data.struct_;
        s.shape = .anon;
        s.named.state = .resolved;
        var key = List(u8).init(self.al());
        defer key.deinit();
        var text = List(u8).init(self.al());
        defer text.deinit();
        for n, i in names, [0..) {
            s.fields.push(self.al(), .{ .name = self.dup(n), .ty = types[i] });
            if (i > 0) {
                key.push(',');
                text.append_slice(", .");
            } else {
                text.push('.');
            }
            key.append_slice(n);
            key.push(':');
            key.append_slice(type_key(self.al(), types[i]));
            text.append_slice(n);
            text.append_slice(": ");
            text.append_slice(type_name(self.al(), types[i]));
        }
        s.named.name = fmt.alloc_print(self.al(), $"struct({bounded(self.al(), key.items)})");
        s.named.depth = deepest(types);
        s.named.display = if (names.len == 0) ".{}"
            else fmt.alloc_print(self.al(), $".{{ {shown(self.al(), text.items)} }}");
        self.anon_structs.put(self.al(), k, t);
        return t;
    }

    // const Meters = distinct f32;：底下的类型的一份拷贝（数、bool、指针），每次都是新的类型
    pub fn make_distinct(self: *TypeTable, base: *Type, name: []const u8, display: []const u8) *Type {
        const dn = mem.create(self.al(), DistinctName);
        dn.* = .{ .name = self.dup(name), .display = self.dup(display) };
        const t = self.make(base.data);
        t.distinct_name = dn;
        return t;
    }

    // void / bool / i32 / usize 这样的名字；不是基本类型是 null
    pub fn builtin(self: *TypeTable, name: []const u8) ?*Type {
        if (name == "void") return self.void_t;
        if (name == "noreturn") return self.noreturn_t;
        if (name == "bool") return self.bool_t;
        if (name == "anyerror") return self.any_error_t;
        if (name == "type") return self.meta_t;
        if (name == "anyopaque") return self.anyopaque();
        if (float_kind(name)) |k| return self.float_t(k);
        if (decimal_kind(name)) |k| return self.decimal_t(k);
        if (name == "usize") return self.int_t((self.layout.ptr * 8) as u32, false, true);
        if (name == "isize") return self.int_t((self.layout.ptr * 8) as u32, true, true);
        // u1 … u8388608、i2 … i8388608 任意位宽
        if (name.len >= 2 and (name[0] == 'u' or name[0] == 'i')) {
            if (name[1] == '0') return null;
            var bits: u32 = 0;
            for c in name[1..] {
                if (c < '0' or c > '9') return null;
                bits = bits * 10 + (c - '0');
                if (bits > max_int_bits) return null;
            }
            const is_signed = name[0] == 'i';
            const min: u32 = if (is_signed) 2 else 1;
            if (bits >= min and bits <= max_int_bits) return self.int_t(bits, is_signed, false);
        }
        return null;
    }
};

// d64 / d128 / d256 / d512 这几个名字
pub fn decimal_kind(name: []const u8) ?DecimalKind {
    if (name == "d64") return .d64;
    if (name == "d128") return .d128;
    if (name == "d256") return .d256;
    if (name == "d512") return .d512;
    return null;
}

// f16 / bf16 / f32 / f64 / f80 / f128 这几个名字
pub fn float_kind(name: []const u8) ?FloatKind {
    if (name == "f16") return .f16;
    if (name == "bf16") return .bf16;
    if (name == "f32") return .f32;
    if (name == "f64") return .f64;
    if (name == "f80") return .f80;
    if (name == "f128") return .f128;
    return null;
}

fn put_addr(a: mem.Allocator, k: *RawList(u8), t: *Type) void {
    const v: u64 = #int_from_ptr(t);
    for i in [0..8) { k.push(a, #trunc(u8, v >> ((8 * i) as u6))); }
}

// ---------------------------------------------------------------- 名字

// 报错里的名字，照 basalt 的写法；结果从 a 分配
// 认它是哪个类型函数造的（HashMap(…)、List(…)）时用：显示的名字可能是用户起的别名（const Registry = HashMap(…)），
// 照显示的认就认不出——for k, v in registry 报过“下标要另一条序列”（2027-01-01）。没有名字的类型是空的
pub fn made_name(t: *Type) []const u8 {
    if (t.data is .interface_ it) return it.display;
    const nd = t.named() ?? return "";
    return if (nd.made_as.len != 0) nd.made_as else nd.display;
}

// 是 names 里的哪个造的（写成 "HashMap("）
pub fn made_by(t: *Type, names: []const []const u8) bool {
    const own = made_name(t);
    return names.any(|x| => own.starts_with(x));
}

pub fn type_name(a: mem.Allocator, t: *const Type) []u8 {
    var out: RawList(u8) = .{};
    write_name(a, &out, t, false);
    return out.to_owned_slice(a);
}

// 符号里用的名字：不会撞（结构体按它的符号名）；泛型实例、元组、重载的符号名用
pub fn type_key(a: mem.Allocator, t: *const Type) []u8 {
    var out: RawList(u8) = .{};
    write_name(a, &out, t, true);
    return out.to_owned_slice(a);
}

/// type_key 接着写进 out（拼大的键时不另外分配）
pub fn type_key_into(a: mem.Allocator, out: *RawList(u8), t: *const Type) void {
    write_name(a, out, t, true);
}

// 符号名里实参那一段（泛型实例的实参、元组的元素）最多这么长。方法、lambda、别的实例的名字里又带着它，不设上限会一层层放大：
// basalt-query 的一个测试文件里最长的符号名 27 万字节，一个目标文件 515 MB 里符号名占 194 MB（2026-12-21 量的）
const max_args_text = 256;
const max_shown_text = 512;

/// LSP 的占位实例的符号名里带着的记号（code_index.placeholder_fn 写，body.in_placeholder 认）：名字截短了也留着
pub const placeholder_mark = "<placeholder";

/// 符号名里的一段：太长的留开头（看得出是什么），后面接整段的 128 位哈希（内容一样名字就一样，不同的不会撞）
pub fn bounded(a: mem.Allocator, text: []const u8) []const u8 {
    if (text.len <= max_args_text) return text;
    var cut: usize = 96;
    while (text[cut] & 0xC0 == 0x80) cut -= 1; // 不切开一个码点
    const mark: []const u8 = if (text.index_of(placeholder_mark) != null) placeholder_mark ++ ">" else "";
    return fmt.alloc_print(
        a, $"{text[0..cut]}~{hash.rapidhash(text, 0):016x}{hash.rapidhash(text, 0x9e37_79b9_7f4a_7c15):016x}{mark}"
    );
}

/// 报错、悬停里给人看的一段实参：太长的截短（同 bounded：外面的名字又带着它，不截会一层层放大）；只给人看，不用来认类型
pub fn shown(a: mem.Allocator, text: []const u8) []const u8 {
    if (text.len <= max_shown_text) return text;
    var cut: usize = max_shown_text - 8;
    while (text[cut] & 0xC0 == 0x80) cut -= 1;
    return fmt.alloc_print(a, $"{text[0..cut]}…");
}

/// 报错里用的短名：泛型实例里面又是泛型实例的只留最里面那一个（Adapter(Db).SessionOf(App).Insert(User) → Insert(User)），
/// 外面几层是库怎么搭出来的，不是写的人要看的。只有一层的不动（List(u32).Iter）；括号对不上的原样还
pub fn brief(a: mem.Allocator, text: []const u8) []const u8 {
    if (text.index_of(").") == null) return text;
    @allow(.deinit) // 从 a 分配，切片就是结果
    var out: RawList(u8) = .{};
    var i: usize = 0;
    while (i < text.len) {
        if (!ascii.is_ident_start(text[i])) {
            out.push(a, text[i]);
            i += 1;
            continue;
        }
        var from = i; // 留下的从哪起
        var made = false; // 前面有过带括号的一段
        while (true) {
            const part = i;
            while (i < text.len and ascii.is_ident(text[i])) i += 1;
            if (i < text.len and text[i] == '(') {
                if (made) from = part;
                made = true;
                i = closing(text, i) ?? return text;
            }
            if (i + 1 >= text.len or text[i] != '.' or !ascii.is_ident_start(text[i + 1])) break;
            i += 1;
        }
        const kept = text[from..i];
        const open = kept.index_of("(") ?? kept.len;
        out.append_slice(a, kept[0..open]);
        if (open == kept.len) continue;
        const end = closing(kept, open) ?? return text;
        out.push(a, '(');
        out.append_slice(a, brief(a, kept[open + 1 .. end - 1]));
        out.append_slice(a, kept[end - 1 ..]);
    }
    return out.items;
}

// text[open] 是左括号：和它配的右括号后面一个的位置
fn closing(text: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    for ch, k in text[open..], [0..) {
        if (ch == '(') depth += 1;
        if (ch != ')') continue;
        depth -= 1;
        if (depth == 0) return open + k + 1;
    }
    return null;
}

/// 外面套着几层指针、切片、?、!：****u8 是 4
pub fn wraps(t0: *const Type) u32 {
    var t = t0;
    var n: u32 = 0;
    while (true) : (n += 1) {
        t = switch (t.data) {
            .pointer => |p| p.elem, .slice => |s| s.elem, .array => |x| x.elem, .optional => |e| e,
            .error_union => |u| u.payload, else => return n
        };
    }
}

/// 类型里最多套着几层泛型实例
pub fn instance_depth(t: *const Type) u32 {
    return switch (t.data) {
        .pointer => |p| instance_depth(p.elem),
        .slice => |s| instance_depth(s.elem),
        .array => |x| instance_depth(x.elem),
        .optional => |e| instance_depth(e),
        .error_union => |u| instance_depth(u.payload),
        .closure => |sig| instance_depth(sig),
        .function => |f| {
            return #max(deepest(f.params), instance_depth(f.ret));
        },
        .struct_ => |s| s.named.depth,
        .union_ => |u| u.named.depth,
        .enum_ => |e| e.named.depth,
        else => 0,
    };
}

fn deepest(ts: []const *Type) u32 {
    var d: u32 = 0;
    for t in ts { d = #max(d, instance_depth(t)); }
    return d;
}

fn put(a: mem.Allocator, out: *RawList(u8), s: []const u8) void {
    out.append_slice(a, s);
}

fn put_num(a: mem.Allocator, out: *RawList(u8), v: u64) void {
    var buf: [24]u8 = undefined;
    var n: usize = 0;
    var x = v;
    while (true) {
        buf[23 - n] = #trunc(u8, '0' + x % 10);
        n += 1;
        x /= 10;
        if (x == 0) break;
    }
    put(a, out, buf[24 - n ..]);
}

// key 是 type_key（符号用：结构体写符号名、函数和向量的逗号后面不空格），不然是 type_name
fn write_name(a: mem.Allocator, out: *RawList(u8), t: *const Type, key: bool) void {
    if (t.distinct_name) |d| {
        put(a, out, if (key) d.name else d.display);
        return;
    }
    switch (t.data) {
        .void_ => put(a, out, "void"),
        .noreturn => put(a, out, "noreturn"),
        .bool_ => put(a, out, "bool"),
        .untyped_int => put(a, out, "integer literal"),
        .untyped_float => put(a, out, "float literal"),
        .enum_literal => put(a, out, "enum literal"),
        .error_ => put(a, out, "<error>"),
        .meta => put(a, out, "type"),
        .anyval => put(a, out, "anyval"),
        .int => |i| {
            if (i.is_size) {
                put(a, out, if (i.is_signed) "isize" else "usize");
                return;
            }
            put(a, out, if (i.is_signed) "i" else "u");
            put_num(a, out, i.bits);
        },
        .float => |k| put(a, out, k.name()),
        .decimal => |k| put(a, out, k.name()),
        .pointer => |p| {
            put(a, out, if (p.zero_end) "[*:0]" else if (p.many) "[*]" else "*");
            if (p.is_const) put(a, out, "const ");
            if (p.is_volatile) put(a, out, "volatile ");
            write_name(a, out, p.elem, key);
        },
        .slice => |s| {
            put(a, out, if (s.zero_end) "[:0]" else "[]");
            if (s.is_const) put(a, out, "const ");
            write_name(a, out, s.elem, key);
        },
        .array => |x| {
            put(a, out, "[");
            put_num(a, out, x.len);
            put(a, out, "]");
            write_name(a, out, x.elem, key);
        },
        .gpu_tex => |g| {
            if (g.elem) |e| {
                put(
                    a, out,
                    if (g.dim == 1) "gpu.Texture3D("
                        else if (g.dim == 2) "gpu.Texture2DArray("
                        else if (g.dim == 3) "gpu.Texture1D("
                        else if (g.dim == 4) "gpu.TextureCube("
                        else "gpu.Texture2D("
                );
                write_name(a, out, e, key);
                put(a, out, ")");
            } else {
                put(a, out, "gpu.Sampler");
            }
        },
        .gpu_buffer => |g| {
            put(a, out, if (g.uniform) "gpu.Uniform(" else if (g.writable) "gpu.RwBuffer(" else "gpu.Buffer(");
            write_name(a, out, g.elem, key);
            put(a, out, ")");
        },
        .vector => |v| {
            const sep = if (key) "," else ", ";
            if (v.rows > 0) {
                put(a, out, "#Matrix(");
                put_num(a, out, v.rows);
                put(a, out, sep);
                put_num(a, out, v.len / v.rows);
            } else {
                put(a, out, "#Vector(");
                put_num(a, out, v.len);
            }
            put(a, out, sep);
            write_name(a, out, v.elem, key);
            put(a, out, ")");
        },
        .fixed => |f| {
            put(a, out, "#Fixed(");
            write_name(a, out, f.int, key);
            put(a, out, if (key) "," else ", ");
            put_num(a, out, f.frac);
            put(a, out, ")");
        },
        .struct_ => |s| put(a, out, if (key) s.named.name else s.named.display),
        .enum_ => |e| put(a, out, if (key) e.named.name else e.named.display),
        .union_ => |u| put(a, out, if (key) u.named.name else u.named.display),
        .interface_ => |i| put(a, out, if (key) i.name else i.display),
        .optional => |e| {
            put(a, out, "?");
            write_name(a, out, e, key);
        },
        .error_set => put(a, out, "anyerror"),
        .error_union => |u| {
            put(a, out, "!");
            write_name(a, out, u.payload, key);
        },
        .function => |f| write_fn(a, out, &f, key, if (key) "fn(" else "fn ("),
        .closure => |sig| write_fn(a, out, &sig.data.function, key, "Fn("),
    }
}

fn write_fn(a: mem.Allocator, out: *RawList(u8), f: *const FnInfo, key: bool, open: []const u8) void {
    put(a, out, open);
    for p, i in f.params, [0..) {
        if (i > 0) put(a, out, if (key) "," else ", ");
        write_name(a, out, p, key);
    }
    if (f.variadic) put(a, out, if (f.params.len == 0) "..." else if (key) ",..." else ", ...");
    put(a, out, if (key) ")" else ") ");
    write_name(a, out, f.ret, key);
}

// 类型里有没有 <error>（具名类型不往里看）
pub fn has_error(t: ?*const Type) bool {
    const x = t ?? return false;
    switch (x.data) {
        .error_ => return true,
        .pointer => |p| return has_error(p.elem),
        .vector => |v| return has_error(v.elem),
        .gpu_buffer => |g| return has_error(g.elem),
        .gpu_tex => |g| return if (g.elem) |e| has_error(e) else false,
        .slice => |s| return has_error(s.elem),
        .array => |r| return has_error(r.elem),
        .optional => |e| return has_error(e),
        .error_union => |u| return has_error(u.payload),
        .closure => |sig| return has_error(sig),
        .function => |f| {
            if (has_error(f.ret)) return true;
            for p in f.params {
                if (has_error(p)) return true;
            }
            return false;
        },
        .struct_ => |s| { // 元组、没写类型的结构体字面量：按字段的类型
            if (!s.structural()) return false;
            for f in s.fields.items {
                if (has_error(f.ty)) return true;
            }
            return false;
        },
        else => return false,
    }
}

// 没落地的常量（有符号）在不在整数类型的范围里
pub fn fits(v: i512, t: *const Type) bool {
    const i = t.data.int;
    if (i.is_signed and i.bits >= 512) return true;
    if (!i.is_signed and i.bits >= 511) return v >= 0;
    if (i.is_signed) {
        const half = (1 as i512) << ((i.bits - 1) as u9);
        return v >= -half and v < half;
    }
    return v >= 0 and v < (1 as i512) << (i.bits as u9);
}

// 表示用的整数类型：整数就是它自己，枚举是它的标签类型；别的是 null
pub fn int_repr(t: *Type) ?*Type {
    return switch (t.data) {
        .int => t,
        .enum_ => |e| e.tag,
        else => null,
    };
}

/// 按值到不了 C 的：里面的哪个类型、为什么
pub const NotInC = struct { ty: *Type, why: enum { odd_int, array, matrix, bool_vector, nothing, basalt_only } };

/// t 按值到不了 C 的话说为什么（S030；调用约定照它分类，abi/cconv.bsl）。切片、可空、错误联合、带标签的联合当同样布局的
/// C 结构体传，都行；field：是结构体的字段（数组也行）
pub fn not_in_c(t: *Type, field: bool) ?NotInC {
    switch (t.data) {
        .void_, .noreturn => return if (field) .{ .ty = t, .why = .nothing } else null,
        .bool_, .pointer, .error_set, .slice, .interface_, .closure, .float => return null,
        .int, .enum_ => return odd_int(t, int_repr(t).!.data.int.bits),
        .array => |a| return if (field) not_in_c(a.elem, true) else .{ .ty = t, .why = .array },
        .vector => |v| {
            if (v.rows != 0) return .{ .ty = t, .why = .matrix };
            if (v.elem.data == .bool_) return .{ .ty = t, .why = .bool_vector };
            return not_in_c(v.elem, true);
        },
        .optional => |o| return if (o.data == .pointer) null else not_in_c(o, true),
        .error_union => |u| return if (u.payload.data == .void_) null else not_in_c(u.payload, true),
        .struct_ => |s| {
            if (s.backing) |b| return odd_int(t, b.data.int.bits);
            for f in s.fields.items { if (f.ty.data != .void_) if (not_in_c(f.ty, true)) |x| return x; }
            return null;
        },
        .union_ => |u| {
            for v in u.variants.items { if (v.payload.data != .void_) if (not_in_c(v.payload, true)) |x| return x; }
            return null;
        },
        else => return .{ .ty = t, .why = .basalt_only },
    }
}

fn odd_int(t: *Type, bits: u32) ?NotInC {
    return if (bits in .{ 8, 16, 32, 64, 128 }) null else .{ .ty = t, .why = .odd_int };
}

/// packed struct 底下的整数；别的类型是 null
pub fn packed_int(t: *const Type) ?*Type {
    return if (t.data is .struct_ s) s.backing else null;
}

// 向量 / 矩阵的分量类型，别的就是它自己
pub fn scalar_of(t: *Type) *Type {
    return switch (t.data) {
        .vector => |v| v.elem,
        else => t,
    };
}

// 元素就在值里的（数组、向量）
pub fn elems_inline(t: *const Type) bool {
    return t.data == .array or t.data == .vector;
}

// 打值用哪个运行时函数：整数（枚举按标签）、浮点、bool、字符串、错误、指针；别的只打原文
pub fn expect_kind(t: *Type) hir.ExpectKind {
    if (int_repr(t)) |it| {
        if (it.data.int.bits <= 64) return if (it.data.int.is_signed) .i64_ else .u64_;
    }
    if (t.is_float()) return .f64_;
    if (t.data == .bool_) return .bool_;
    if (is_string(t)) return .str;
    if (t.data == .error_set) return .error_;
    if (t.data == .pointer) return .ptr;
    return .plain;
}

// []const u8 或 []u8
pub fn is_string(t: *const Type) bool {
    return switch (t.data) {
        .slice => |s| switch (s.elem.data) {
            .int => |i| i.bits == 8 and !i.is_signed,
            else => false,
        },
        else => false,
    };
}

// 只在编译期有的（类型、反射的记录、里面放着它们的）：不能留到运行时
pub fn comptime_only(t: *const Type) bool {
    switch (t.data) {
        .meta, .anyval, .enum_literal => return true,
        .array => |r| return comptime_only(r.elem),
        .slice => |s| return comptime_only(s.elem),
        .pointer => |p| return comptime_only(p.elem),
        .optional => |e| return comptime_only(e),
        .struct_ => |s| {
            // 结果记在类型上（StructInfo.ct_only）：每个局部变量、每次调用都问一遍，字段多、套得深的结构体（查询的计划）
            // 每次都往里走到底，在采样里占百分之三。“是”不会再变（字段只多不少）；“不是”要字段都定下来了才记
            if (s.ct_only != 0) return s.ct_only == 2;
            var sure = (s.structural() or s.named.state == .resolved) and !s.named.partial;
            var yes = false;
            for f in s.fields.items {
                if (field_comptime_only(f.ty)) {
                    yes = true;
                    break;
                }
                if (!field_settled(f.ty)) sure = false;
            }
            if (yes or sure) s.ct_only = if (yes) 2 else 1;
            return yes;
        },
        else => return false,
    }
}

// 按值套着的结构体问过、而且记下了结果（它自己的字段都定下来了）
fn field_settled(t: *const Type) bool {
    return switch (t.data) {
        .struct_ => |s| s.ct_only != 0,
        .array => |r| field_settled(r.elem),
        .optional => |e| field_settled(e),
        else => true,
    };
}

// 结构体的字段：按值套着的（结构体、数组、可空）往里看（关系图 .{ .User = .{ .posts = Relation } }）；
// 指针、切片只看元素本身（自己指自己的链表不绕圈）
fn field_comptime_only(t: *const Type) bool {
    return switch (t.data) {
        .meta, .anyval, .enum_literal => true,
        .struct_ => comptime_only(t),
        .array => |r| field_comptime_only(r.elem),
        .optional => |e| field_comptime_only(e),
        .slice => |sl| sl.elem.data == .meta or sl.elem.data == .anyval,
        .pointer => |p| p.elem.data == .meta or p.elem.data == .anyval,
        else => false,
    };
}

// ---------------------------------------------------------------- 布局（照生成时的 LLVM 类型和 x86-64 的 DataLayout）

// 整数在内存里：扩到整字节，LLVM 按不小于它的 2 的幂对齐（最多 16），大小取到对齐的倍数；33～64 位的按目标（i386 的 SysV 上 4）
fn int_align(lay: *const platform.Layout, bits: u64) u64 {
    const bytes = (bits + 7) / 8;
    var al: u64 = 1;
    while (al < bytes and al < 16) al *= 2;
    return if (al == 8) lay.i64_align else if (al == 16) lay.i128_align else al;
}

// GPU 缓冲按 GLSL 的规则排，和宿主的目标无关：标量照自然对齐（64 位目标的那一套）
const natural = platform.Layout{};

fn round_up(v: u64, al: u64) u64 {
    return if (al > 0) num.next_multiple_of(v, al) else v; // 没有对齐（0）的原样
}

// 一个值在 GPU 缓冲里占多大、按多少对齐（rule：1 std430、2 std140、3 scalar）
pub const GpuSlot = struct { size: u64, align: u64 };

pub fn gpu_slot(t: *const Type, rule: u8) GpuSlot {
    switch (t.data) {
        .vector => |v| {
            const s = type_size(&natural, v.elem);
            if (v.rows == 0) return gpu_vec(v.len, s, rule);
            const col = gpu_vec(v.rows, s, rule);
            const stride = up16(round_up(col.size, col.align), rule);
            return .{ .size = stride * (v.len / v.rows), .align = up16(col.align, rule) };
        },
        .array => |a| {
            const e = gpu_slot(a.elem, rule);
            const stride = up16(round_up(e.size, e.align), rule);
            return .{ .size = stride * a.len, .align = up16(e.align, rule) };
        },
        .struct_ => |st| {
            if (st.gpu != 0) {
                const l = gpu_layout(st, null);
                return .{ .size = l.size, .align = l.align };
            }
        },
        else => {},
    }
    return .{ .size = type_size(&natural, t), .align = type_align(&natural, t) };
}

fn gpu_vec(n: u64, s: u64, rule: u8) GpuSlot {
    const k: u64 = if (n == 1) 1 else if (n == 2) 2 else 4;
    return .{ .size = n * s, .align = if (rule == 3) s else k * s };
}

fn up16(v: u64, rule: u8) u64 {
    return if (rule == 2) round_up(v, 16) else v;
}

// GPU 上整个结构体的大小、对齐；index 不为空时 offset 是那个字段的位置
pub const GpuLayout = struct { size: u64, align: u64, offset: u64 = 0 };

pub fn gpu_layout(s: *const StructInfo, index: ?usize) GpuLayout {
    var off: u64 = 0;
    var al: u64 = 1;
    var at: u64 = 0;
    for f, i in s.fields.items, [0..) {
        const g = gpu_slot(f.ty, s.gpu);
        off = round_up(off, g.align);
        if (index != null and index == i) at = off;
        off += g.size;
        al = #max(al, g.align);
    }
    if (s.gpu == 2) al = round_up(al, 16);
    return .{ .size = round_up(off, al), .align = al, .offset = at };
}

// 装不进任何地址空间的大小：再大也只算到这里（几个这么大的相加、对齐都不溢出）
pub const too_big: u64 = 1 << 56;

pub fn type_size(lay: *const platform.Layout, t: *const Type) u64 { return extent_of(lay, t).size; }

pub fn type_align(lay: *const platform.Layout, t: *const Type) u64 { return extent_of(lay, t).align; }

// 一个类型占多大、按多少对齐。sure：里面按值放着的字段都定下来了，不会再变
const Extent = struct { size: u64, align: u64, sure: bool = true };

// 结构体、联合算过的记在类型上（StructInfo.extent）：查的时候、生成的时候到处在问，每次从头往里走到底，同一个类型按值放在几处就
// 成倍展开——Stripe 的客户端（一千五百个互相套着的类型）光算这个就占了检查的四分之三，72 秒（2027-01-01）。
// 一个数里放着大小、对齐和“照哪样算的”（目标的布局、有几个字段：lambda 的上下文、#Struct 造的先标了定下来再加字段），
// 对不上就重算；后端几个线程同时问，写进去的是同一个数。
fn remembered(memo: *const u64, key: u64) ?Extent {
    const x = #atomic_load(memo, .relaxed);
    if (x == 0 or x & 0x3ffff != key) return null;
    return .{ .size = x >> 24, .align = (1 as u64) << (x >> 18 & 63) };
}

fn remember(memo: *u64, key: u64, x: Extent) void {
    if (!x.sure or x.size >= 1 << 40 or x.align == 0 or x.align & (x.align - 1) != 0) return;
    #atomic_store(memo, x.size << 24 | #ctz(x.align) as u64 << 18 | key, .relaxed);
}

// 18 位：布局的几样（都是 4、8、12、16）、是不是紧排的（@layout 在字段定下来以后才填）、有几格；不会是 0
fn extent_key(lay: *const platform.Layout, n: usize, packed: bool) u64 {
    const on: u64 = (if (lay.ptr == 8) 1 else 0) as u64 | (if (lay.i64_align == 8) 2 else 0) as u64
        | (if (lay.f64_align == 8) 4 else 0) as u64 | (if (lay.f80_size == 16) 8 else 0) as u64
        | (if (lay.f80_align == 16) 16 else 0) as u64 | (if (lay.i128_align == 16) 32 else 0) as u64
        | (if (lay.v128_align == 16) 64 else 0) as u64;
    return 1 | on << 1 | (if (packed) 1 else 0) as u64 << 8 | (n as u64 & 0x1ff) << 9;
}

fn extent_of(lay: *const platform.Layout, t: *const Type) Extent {
    switch (t.data) {
        .void_, .noreturn, .untyped_int, .untyped_float, .enum_literal, .function, .meta, .anyval =>
            return .{ .size = 0, .align = 1 },
        .error_ => return .{ .size = 0, .align = 1, .sure = false },
        .interface_, .slice, .closure => return .{ .size = 2 * lay.ptr, .align = lay.ptr },
        .pointer, .gpu_buffer, .gpu_tex => return .{ .size = lay.ptr, .align = lay.ptr }, // 缓冲、纹理、采样器：句柄（不进内存，按指针算）
        .bool_ => return .{ .size = 1, .align = 1 },
        .int => |i| {
            const al = int_align(lay, i.bits);
            return .{ .size = round_up((i.bits + 7) / 8, al), .align = al };
        },
        .float => |k| return if (k == .f80) .{ .size = lay.f80_size, .align = lay.f80_align }
            else .{ .size = k.size(), .align = if (k == .f64) lay.f64_align else k.size() },
        .decimal => |k| return .{ .size = k.bits() / 8, .align = int_align(lay, k.bits()) },
        .fixed => |f| return extent_of(lay, f.int),
        .array => |r| {
            const one = extent_of(lay, r.elem);
            const size = if (one.size != 0 and r.len > too_big / one.size) too_big else one.size * r.len;
            return .{ ..one, .size };
        },
        .vector => |v| { // 向量同 LLVM：大小往上取 2 的幂（<3 x float> 占 16）；矩阵内存里就是按列主序的数组，按分量对齐
            const one = extent_of(lay, v.elem);
            const raw = one.size * v.len;
            if (v.rows > 0) return .{ .size = raw, .align = one.align };
            var al: u64 = 1;
            while (al < raw) al *= 2;
            if (raw == 16) al = lay.v128_align; // 正好 128 位的按目标（s390x 的 v128:64）；<3 x f32> 这类按自然对齐
            return .{ .size = round_up(raw, al), .align = al };
        },
        .enum_ => |e| return extent_of(lay, e.tag.!),
        .error_set => return .{ .size = 2, .align = 2 },
        .struct_ => |s| {
            if (s.backing) |b| return extent_of(lay, b);
            if (s.gpu != 0) {
                const g = gpu_layout(s, null);
                return .{ .size = g.size, .align = g.align, .sure = false };
            }
            const key = extent_key(lay, s.fields.items.len, s.byte_packed);
            if (remembered(&s.extent, key)) |x| return x;
            var out = Extent{ .size = 0, .align = if (s.byte_packed) 1 else #max(1, s.align as u64) };
            out.sure = (s.structural() or s.named.state == .resolved) and !s.named.partial;
            for f in s.fields.items {
                const x = extent_of(lay, f.ty);
                const al = if (s.byte_packed) 1 else #max(x.align, f.align as u64);
                out.size = #min(round_up(out.size, al) + x.size, too_big);
                out.align = #max(out.align, if (s.byte_packed) 1 else al);
                out.sure = out.sure and x.sure;
            }
            out.size = round_up(out.size, out.align);
            remember(&s.extent, key, out);
            return out;
        },
        .union_ => |u| {
            const key = extent_key(lay, u.variants.items.len, false);
            if (remembered(&u.extent, key)) |x| return x;
            const tag = extent_of(lay, u.tag.!);
            var inside = Extent{
                .size = 0,
                .align = 1,
                .sure = tag.sure and (u.choice or u.named.state == .resolved) and !u.named.partial
            };
            for v in u.variants.items {
                const x = extent_of(lay, v.payload);
                inside = .{
                    .size = #max(inside.size, x.size),
                    .align = #max(inside.align, x.align),
                    .sure = inside.sure and x.sure
                };
            }
            const al = #max(tag.align, inside.align);
            const out = Extent{
                .size = round_up(round_up(tag.size, inside.align) + inside.size, al),
                .align = al,
                .sure = inside.sure
            };
            remember(&u.extent, key, out);
            return out;
        },
        .optional => |e| {
            if (e.data == .pointer) return .{ .size = lay.ptr, .align = lay.ptr };
            const x = extent_of(lay, e); // { T, i8 }
            return .{ ..x, .size = round_up(x.size + 1, x.align) };
        },
        .error_union => |eu| {
            if (eu.payload.data == .void_) return .{ .size = 2, .align = 2 };
            const x = extent_of(lay, eu.payload);
            const al = #max(x.align, 2);
            return .{ .size = round_up(round_up(x.size, 2) + 2, al), .align = al, .sure = x.sure };
        },
    }
}

// 字段实际的对齐（类型的和 @align 取大的；@layout(.packed) 是 1）
pub fn field_align(lay: *const platform.Layout, s: *const StructInfo, index: usize) u64 {
    if (s.byte_packed) return 1;
    if (s.gpu != 0) return gpu_slot(s.fields.items[index].ty, s.gpu).align;
    return #max(type_align(lay, s.fields.items[index].ty), s.fields.items[index].align as u64);
}

pub fn field_offset(lay: *const platform.Layout, s: *const StructInfo, index: usize) u64 {
    if (s.gpu != 0) return gpu_layout(s, index).offset;
    var off: u64 = 0;
    for f, i in s.fields.items, [0..) {
        off = round_up(off, field_align(lay, s, i));
        if (i == index) return off;
        off += type_size(lay, f.ty);
    }
    return off;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "整数范围：区分符号相反的同位模式，覆盖窄标签和大整数边界" {
    var tt = TypeTable.init(testing.allocator());
    defer tt.deinit();
    const u = tt.u8_t();
    const i = tt.int_t(8, true, false);
    try #expect(!fits(-1, u) and fits(-1, i));
    try #expect(fits(255, u) and !fits(255, i));
    try #expect(fits(-128, i) and !fits(-129, i));
    const top = (1 as i512) << 126;
    try #expect(!fits(top, tt.int_t(127, true, false)) and fits(-top, tt.int_t(127, true, false)));
    try #expect(fits((1 as i512) << 510, tt.int_t(511, false, false)));
}

test "类型：结构一样的类型是同一个对象，名字照 basalt 的写法" {
    const a = testing.allocator();
    var t = TypeTable.init(a);
    defer t.deinit();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const n = arena.allocator();
    try #expect(t.builtin("u8").! == t.u8_t());
    try #expect(t.builtin("u3").! == t.int_t(3, false, false));
    try #expect(t.builtin("i1") == null and t.builtin("u8388609") == null and t.builtin("u08") == null);
    try #expect(t.builtin("u65").! == t.int_t(65, false, false)
        and t.builtin("u8388608").! == t.int_t(8388608, false, false));
    try #expect(t.slice(t.u8_t(), true) == t.slice(t.builtin("u8").!, true));
    try #expect(type_name(n, t.slice(t.u8_t(), true)) == "[]const u8");
    const i32_t = t.builtin("i32").!;
    try #expect(type_name(n, t.pointer(t.array(i32_t, 4), false, false, false)) == "*[4]i32");
    try #expect(is_string(t.slice(t.u8_t(), false)));
    try #expect(type_name(n, t.pointer(t.u8_t(), true, true, true)) == "[*:0]const u8");
    try #expect(type_name(
        n,
        t.pointer_of(.{ .elem = t.u8_t(), .is_const = true, .many = true, .zero_end = false, .is_volatile = true })
    ) == "[*]const volatile u8");
    try #expect(t.pointer_of(.{
        .elem = t.u8_t(),
        .is_const = false,
        .many = false,
        .zero_end = false,
        .is_volatile = true
    })
        != t.pointer(t.u8_t(), false, false, false));
    try #expect(t.pointer(t.u8_t(), false, false, true) == t.pointer(t.u8_t(), false, false, false)); // 只有 [*]T 能带结束符
    try #expect(type_name(n, t.optional(t.usize_t())) == "?usize");
    try #expect(type_name(n, t.error_union(i32_t)) == "!i32" and t.error_union(i32_t) == t.error_union(i32_t));
    try #expect(type_name(n, t.any_error()) == "anyerror");
    try #expect(brief(n, "[]const Adapter(Db, .{…}).SessionOf(App).Insert(User)") == "[]const Insert(User)");
    try #expect(brief(n, "A(X(1).Y(2)).B(P(1).Q(X(3).Z(4)), i32).c") == "B(Q(Z(4)), i32).c");
    try #expect(brief(n, "List(u32).Iter") == "List(u32).Iter" and brief(n, "f(a).b(") == "f(a).b(");
    const ib = [2]*Type{ i32_t, t.bool_t };
    const f = t.function(&ib, t.void_t);
    try #expect(f == t.function(&ib, t.void_t));
    try #expect(type_name(n, f) == "fn (i32, bool) void" and type_key(n, f) == "fn(i32,bool)void");
    try #expect(type_name(n, t.closure(f)) == "Fn(i32, bool) void");
    try #expect(type_name(n, t.vector(t.f32_t(), 4, 0)) == "#Vector(4, f32)"
        and type_key(n, t.vector(t.f32_t(), 16, 4)) == "#Matrix(4,4,f32)");
    const tup = t.tuple(&ib);
    try #expect(tup == t.tuple(&ib)
        and type_name(n, tup) == ".{ i32, bool }"
        and type_key(n, tup) == "tuple(i32,bool)");
    const ii = [2]*Type{ i32_t, i32_t };
    const anon = t.anon_struct(&.{ "x", "y" }, &ii);
    try #expect(type_name(n, anon) == ".{ .x: i32, .y: i32 }" and type_key(n, anon) == "struct(x:i32,y:i32)");
    const meters = t.make_distinct(t.f32_t(), "geo.Meters", "Meters");
    try #expect(meters != t.f32_t() and type_name(n, meters) == "Meters" and type_key(n, meters) == "geo.Meters");
    try #expect(has_error(t.slice(t.error_t, true)) and !has_error(tup));
}

test "套得很深的结构体：大小算过的记住（不然三十九层、每层两个，要走 2 的 39 次方步）；加了字段、换了布局重算" {
    try #expect(#align_of(StructInfo) == 8 and #align_of(UnionInfo) == 8); // 记大小的那格原子地读写：32 位上不写 @align(8) 只有 4，编译器一跑就停（r767）
    var t = TypeTable.init(testing.allocator());
    defer t.deinit();
    const a = t.arena.allocator();
    const x86 = platform.Layout{ .ptr = 4, .i64_align = 4 };
    var at = t.u8_t();
    for _ in [0 as u32 .. 39) {
        const s = t.new_struct();
        s.data.struct_.named.state = .resolved;
        s.data.struct_.fields.append_slice(a, &.{ .{ .name = "a", .ty = at }, .{ .name = "b", .ty = at } });
        at = s;
    }
    try #expect(type_size(&t.layout, at) == 1 << 39 and type_align(&t.layout, at) == 1);
    const s = t.new_struct();
    s.data.struct_.named.state = .resolved;
    s.data.struct_.fields.push(a, .{ .name = "a", .ty = t.int_t(64, false, false) });
    try #expect(type_size(&t.layout, s) == 8 and type_align(&t.layout, s) == 8 and type_align(&x86, s) == 4);
    s.data.struct_.fields.push(a, .{ .name = "b", .ty = t.u8_t() });
    try #expect(type_size(&t.layout, s) == 16 and type_size(&x86, s) == 12);
    s.data.struct_.byte_packed = true;
    try #expect(type_size(&t.layout, s) == 9 and type_align(&t.layout, s) == 1);
}

test "类型的布局（x86-64 的 DataLayout）——整数扩到 2 的幂、结构体按字段对齐、可选、错误联合、联合、向量" {
    const a = testing.allocator();
    var t = TypeTable.init(a);
    defer t.deinit();
    const lay = &t.layout; // 默认的：64 位目标的
    const u8_t = t.u8_t();
    const u32_t = t.int_t(32, false, false);
    const u24 = t.int_t(24, false, false);
    try #expect(type_size(lay, u24) == 4 and type_align(lay, u24) == 4);
    try #expect(type_size(lay, t.int_t(128, true, false)) == 16 and type_align(lay, t.int_t(128, true, false)) == 16);
    const s = t.new_struct();
    const fields = [3]StructField{
        .{ .name = "a", .ty = u8_t },
        .{ .name = "b", .ty = u32_t },
        .{ .name = "c", .ty = u8_t }
    };
    s.data.struct_.fields.append_slice(t.arena.allocator(), &fields);
    try #expect(type_size(lay, s) == 12
        and type_align(lay, s) == 4
        and field_offset(lay, s.data.struct_, 1) == 4
        and field_offset(lay, s.data.struct_, 2) == 8);
    try #expect(type_size(lay, t.optional(u32_t)) == 8
        and type_size(lay, t.optional(t.pointer(u8_t, false, false, false))) == 8);
    try #expect(type_size(lay, t.error_union(t.void_t)) == 2 and type_size(lay, t.error_union(u32_t)) == 8);
    try #expect(type_size(lay, t.vector(t.f32_t(), 3, 0)) == 16 and type_align(lay, t.vector(t.f32_t(), 3, 0)) == 16);
    try #expect(type_size(lay, t.vector(t.f32_t(), 16, 4)) == 64 and type_align(lay, t.vector(t.f32_t(), 16, 4)) == 4);
    try #expect(type_size(lay, t.slice(u8_t, true)) == 16 and type_size(lay, t.array(u32_t, 5)) == 20);
    const tag = t.new_enum();
    tag.data.enum_.tag = u8_t;
    const un = t.new_union();
    un.data.union_.tag = tag;
    const variants = [2]UnionVariant{
        .{ .name = "x", .payload = t.f64_t() },
        .{ .name = "none", .payload = t.void_t }
    };
    un.data.union_.variants.append_slice(t.arena.allocator(), &variants);
    try #expect(type_size(lay, un) == 16 and type_align(lay, un) == 8);
    try #expect(comptime_only(t.struct_field_t()) and !comptime_only(s));
    // 32 位的 i386 SysV：指针 4、i64 / f64 在结构体里按 4、f80 占 12；切片两个字
    const x86 = platform.Layout{ .ptr = 4, .i64_align = 4, .f64_align = 4, .f80_size = 12, .f80_align = 4 };
    const di = t.new_struct();
    const dfields = [2]StructField{ .{ .name = "c", .ty = u8_t }, .{ .name = "d", .ty = t.f64_t() } };
    di.data.struct_.fields.append_slice(t.arena.allocator(), &dfields);
    try #expect(type_size(&x86, di) == 12 and field_offset(&x86, di.data.struct_, 1) == 4 and type_size(lay, di) == 16);
    try #expect(type_size(&x86, t.slice(u8_t, true)) == 8
        and type_align(&x86, t.int_t(64, false, false)) == 4
        and type_size(&x86, t.float_t(.f80)) == 12);
}

test "浮点的种类：舍入到 f16 / bf16、位模式" {
    const inf = #bit_cast(f64, (0x7ff0_0000_0000_0000 as u64));
    try #expect(round_float(.f16, 0.1) == 0.0999755859375 and round_float(.bf16, 0.1) == 0.10009765625);
    try #expect(round_float(.f16, 65519.0) == 65504.0 and round_float(.f16, 65520.0) == inf); // 一样近取偶：65504 的尾数是奇数
    try #expect(round_float(.f16, 1e-9) == 0.0 and round_float(.f16, pow2(-24)) == pow2(-24)); // 最小的次正规数
    try #expect(float_bits(pow2(-134), .bf16) == 0 and float_bits(pow2(-133), .bf16) == 1);
    try #expect(float_from_bits(0x8001, .bf16).! == -pow2(-133) and float_bits(-0.0, .f16) == 0x8000);
    // 先舍入到 f32 会落在中点，丢失最后一位。
    try #expect(float_bits(1.0 + pow2(-8) + pow2(-52), .bf16) == 0x3f81);
    try #expect(float_bits(1.0, .f80) == 0x3fff_8000_0000_0000_0000
        and float_bits(-2.5, .f128) == 0xc000_4000_0000_0000_0000_0000_0000_0000);
    try #expect(float_bits(pow2(-24), .f16) == 1 and float_bits(round_float(.bf16, 0.1), .bf16) == 0x3dcd); // 给的值要是它能精确表示的
    try #expect(float_from_bits(0x3fff_8000_0000_0000_0000, .f80).! == 1.0 and float_from_bits(1, .f16).! == pow2(-24));
    // f128 的 1 + (1 - 2^-52) 恰好需要 53 个有效位，再多一位就不能精确转到 f64。
    const exact: u128 = 0x3fff_ffff_ffff_ffff_f000_0000_0000_0000;
    try #expect(float_from_bits(exact, .f128).! == #bit_cast(f64, (0x3fff_ffff_ffff_ffff as u64)));
    try #expect(float_from_bits(exact | ((1 as u128) << 59), .f128) == null);
    try #expect(float_from_bits(0x3ffd_aaaa_aaaa_aaaa_aaab, .f80) == null); // f80 的 1/3：f64 装不下
    try #expect(FloatKind.f16.widens_to(.f32)
        and !FloatKind.f16.widens_to(.bf16)
        and !FloatKind.bf16.widens_to(.f16)
        and FloatKind.f64.widens_to(.f80));
}

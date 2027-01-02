//*
编译期求值（syntax.md 第 16 节）：检查时直接解释查好的 HIR（和生成 IR 用的是同一份）。
  值：整数、浮点、bool、错误（按名字）、复合值（结构体、数组、元组、向量；可选、错误联合、联合都是两项：有没有 / 错误 / 标签，和载荷）、
  指针 / 切片（指着某个格子）、类型。格子在求值自己的 arena 上不挪；复合值存进格子、放进别的复合值时整个拷一份，读出来可以共用。
  出错（除以 0、越界、调 extern、读运行时的变量、步数超限……）报 S028：报在求值的那段里，note 指出在哪、经过哪些调用。
  整数运算同运行时（第 2.2 节：溢出是错、+% 回绕、除以 0 是错），as 装不下是错。
自己定的：值是一个标签联合；整数按 i512 存（编译期的整数最宽同没落地的常量：512 位有符号、511 位无符号，
更宽的运算报算不了）；浮点按 f64 存，f16 / bf16 / f32 的每一步舍入到自己的精度，f80 / f128 只认 f64 装得下的值（字面量、转换、取反、比较，
结果精确的加减乘除；别的报算不了，运行时照常算，同超过 512 位的整数）；检查器要帮的忙（调到的函数先查体、外层函数里初值是常量的 const）
经 `Hooks` 给，这个文件不认识检查器；求值的格子和帧放在一个 arena 里，算完整个放掉，结果做成 HIR 放进 World 的分配器。
*//

import std.core.mem;
import std.core.fmt;
import std.core.co;
import std.core.collections.{List, HashMap, RawList};
import basalt.syntax.ast;
import .hir;
import .types;
import .checker.{World, Span};

const Type = types.Type;

const step_limit: u64 = 5_000_000;
const depth_limit: usize = 200;
// 调用套得深时换一个新的栈接着跑（同 rustc 的 ensure_sufficient_stack）：看真的用掉多少，不数层数——debug 版一层要几十 KB、release 只要几 KB，
// 以前每 16 层换一个，ORM 编译期翻查询时反复建、拆栈占到检查时间的百分之几（12-23 用 basalt profile 看到的）
const first_stack_use: usize = 192 << 10; // 在调用者的栈上最多用这么多
const new_stack_size: usize = 4 << 20;
const new_stack_use: usize = 1 << 20; // 剩下的留给里面再查函数体、再求值
const no_room: u64 = 0xffff_ffff_ffff_ffff; // 不知道后面还有几个格子（单个值的地址这类）
const i512_min: i512 = -(1 << 510) * 2;
const i512_max: i512 = -(i512_min + 1);

// 编译期的值
pub const Val = union(enum) {
    undef, // 没设过（undefined）；出错以后的占位
    void_,
    int: i128, // 按类型截好的数值：有符号的在范围里，无符号的不是负数
    big: *const i512, // 128 位装不下的整数。分开放：512 位的直接放在里面，每个格子多占五十多字节，拷来拷去都是它（12-23 剖析时看到的）
    float: f64,
    bool_: bool,
    err: ?[]const u8, // 错误的名字；null 是“没错”（错误联合的第 0 项）
    agg: []Val, // 结构体、数组、元组、向量的格子；可选、错误联合、联合是两项
    ptr: Ref, // 指着的格子（at 为空是空指针）
    slice: Ref,
    ty: *Type, // 这个值就是一个类型
    func: *hir.Function, // 函数指针（*const fn）：指着一个具名的函数；能调，不能调闭包

    pub fn is_int(self: *const Val) bool {
        return self.* == .int or self.* == .big;
    }

    // is_int 的数值
    pub fn num(self: *const Val) i512 {
        return if (self.* == .big) self.big.* else self.int as i512;
    }
};

// 指着的第一个格子、切片的长度、从 at 到底子（数组的格子）结尾还有几个（[*]T 的下标、再切片时查界用）
// before 和 room 分别记录底层分配在当前位置之前和之后的格子数；len 只限制切片视图。
pub const Ref = struct { at: ?[*]Val = null, len: u64 = 0, room: u64 = no_room, before: u64 = 0 };

// 这个表达式算出来的复合值是新造的，没有别人指着：字面量、包一层的（里面的项已经是自己的）、调用返回的（return 时定过归属）
fn fresh(e: *hir.Expr) bool {
    return switch (e.data) {
        .struct_init, .array_init, .call, .union_init, .err_wrap_ok, .opt_wrap => true,
        else => false,
    };
}

// 求值时要检查器帮忙的
pub const Hooks = struct {
    ensure_body: Fn(*hir.Function) bool, // 调到的函数还没查函数体的先查；返回有没有能跑的体
    const_local: Fn(*hir.Local) ?*hir.Expr, // 外层函数里初值是常量的 const 局部变量：给它的初值，不是的给 null
};

/// --comptime-profile：编译期求值花在哪（步数是解释器数的：一句、循环的一轮、一次调用各一步）。
/// 函数：调了几次、自己的步数（不算它调的）、连它调的一起的；求值的地方（comptime 表达式、常量的初值、编译期的实参）：几次、几步
pub const CtStats = struct {
    fns: HashMap(*hir.Function, FnSteps) = .{},
    sites: HashMap(u64, SiteSteps) = .{}, // 模块和位置 →
    runs: u64 = 0,
    steps: u64 = 0,

    pub const FnSteps = struct { calls: u64 = 0, own: u64 = 0, total: u64 = 0 };
    pub const SiteSteps = struct { at: Span, runs: u64 = 0, steps: u64 = 0 };

    fn ran(self: *CtStats, a: mem.Allocator, at: Span, steps: u64) void {
        self.runs += 1;
        self.steps += steps;
        const key = (at.unit as u64) << 32 | at.begin as u64;
        const s = self.sites.get_or_put(a, key, .{ .at });
        s.runs += 1;
        s.steps += steps;
    }

    fn called(self: *CtStats, a: mem.Allocator, f: *hir.Function, own: u64, total: u64) void {
        const s = self.fns.get_or_put(a, f, .{});
        s.calls += 1;
        s.own += own;
        s.total += total;
    }
};

// 算 e 的值（要的前置语句已经在 e 里：stmt_expr）。成功给常量的 HIR（int、struct_init、str……），失败报 S028（报在 at）给 null；
// quiet 时不报（不写 comptime 也在编译期算的：全局常量的初值、数组的长度）
pub fn run(w: *World, hooks: Hooks, e: *hir.Expr, at: Span, quiet: bool) ?*hir.Expr {
    // 算的时候的草稿从堆里要、算完就还：w.a 活到整份分析结束，从它那里要的还不回去（以前是，占了一半多的内存）。留下来的都拷进 w.a
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var ip = Interp{ .w, .a = arena.allocator(), .hooks, .at, .quiet };
    ip.frames.push(ip.a, .{}); // 最外面：comptime 表达式自己的隐藏变量放这里
    const v = ip.eval(e);
    if (w.opts.ct_profile) w.ct_stats.ran(w.a, at, ip.steps);
    if (ip.failed) return null;
    if (ip.flow != .normal) {
        ip.fail(e.span, "it leaves the expression with 'return', 'break' or 'continue'");
        return null;
    }
    const r = ip.to_hir(v, e.ty, at);
    return if (ip.failed) null else r;
}

const Flow = enum { normal, brk, cont, ret };

const StackUse = struct { top: usize = 0, use: usize = first_stack_use }; // 正在用的这一段栈：从哪里开始、最多用多少

const Frame = struct {
    func: ?*hir.Function = null,
    call: Span = .{},
    locals: HashMap(*hir.Local, *Val) = .{},
    cleanups: RawList(hir.ScopeExit) = .{},
    failing: bool = false, // 正在出错返回（errdefer 做）
    ret: Val = .void_,
    inner: u64 = 0, // --comptime-profile：它调的函数花的步数（自己的 = 总的 - 这个）
};

// ---------------------------------------------------------------- 整数的位宽、范围

// 造出来的类型的名字（类型函数的实例名）、位置；已经解析完
fn made_named(t: *Type, m: *hir.MakeType, at: ast.Span, unit: u32) void {
    const nd = t.named().!;
    nd.name = m.name;
    nd.display = m.display;
    nd.span = at;
    nd.name_span = m.name_span;
    nd.unit = unit;
    nd.state = .resolved;
}

// 整数的位宽和符号（枚举按标签、packed struct 按底下的整数；没落地的常量是 512 位有符号）
fn width(t: *Type) u32 {
    if (types.int_repr(t)) |it| return it.data.int.bits;
    if (t.data == .decimal) return t.data.decimal.bits(); // 位模式
    if (t.data == .fixed) return t.data.fixed.int.data.int.bits; // raw
    if (t.data == .struct_) {
        if (t.data.struct_.backing) |bk| return bk.data.int.bits;
    }
    return 512;
}

fn signed(t: *Type) bool {
    if (types.int_repr(t)) |it| return it.data.int.is_signed;
    if (t.data == .decimal) return false;
    if (t.data == .fixed) return t.data.fixed.int.data.int.is_signed;
    return t.data != .struct_;
}

// 截到 bits 位（有符号的按有符号解释）：数值的标准形式
// 64 位以内的（几乎全部）在 u64 / i64 里截，不用 i512 的移位
fn wrap(v: i512, bits: u32, sg: bool) i512 {
    if (bits <= 64) {
        if (bits == 0) return 0;
        const sh = (64 - bits) as u6;
        const u = #trunc(u64, v) << sh;
        return if (sg) (#bit_cast(i64, u) >> sh) as i512 else (u >> sh) as i512;
    }
    if (bits >= 512) return v;
    const full = (1 as i512) << (bits as u9);
    var r = v & (full - 1);
    if (sg and r >= full >> 1) r -= full;
    return r;
}

// wrap 的 64 位以内的
fn wrap64(v: i128, bits: u32, sg: bool) i128 {
    if (bits == 0) return 0;
    const sh = (64 - bits) as u6;
    const u = #trunc(u64, v) << sh;
    return if (sg) (#bit_cast(i64, u) >> sh) as i128 else (u >> sh) as i128;
}

// 64 位以内的整数常见的几种运算，两边都在范围里、结果也在才给；溢出、除以 0、别的运算是 null（走 512 位的那条，报错也在那边）
fn narrow_op(op: hir.BinOp, l: i128, r: i128, bits: u32, sg: bool) ?i128 {
    const x = wrap64(l, bits, sg);
    const y = wrap64(r, bits, sg);
    const z: i128 = switch (op) {
        .add => x + y,
        .sub => x - y,
        .mul => #checked_mul(x, y) ?? return null,
        .add_wrap => return wrap64(x + y, bits, sg),
        .sub_wrap => return wrap64(x - y, bits, sg),
        .band => x & y,
        .bor => x | y,
        .bxor => x ^ y,
        else => return null,
    };
    return if (wrap64(z, bits, sg) == z) z else null;
}

fn fit(v: i512, t: *Type) i512 {
    return wrap(v, width(t), signed(t));
}

fn lo_of(bits: u32, sg: bool) i512 {
    if (!sg) return 0;
    if (bits >= 1 and bits <= 64) return -(((1 as u64) << ((bits - 1) as u6)) as i512);
    return if (bits >= 512) i512_min else -((1 as i512) << ((bits - 1) as u9));
}

fn hi_of(bits: u32, sg: bool) i512 {
    if (bits >= 1 and bits <= 64) {
        const top = if (sg) bits - 1 else bits;
        return (if (top == 64) ~(0 as u64) else ((1 as u64) << (top as u6)) - 1) as i512;
    }
    if (sg) return if (bits >= 512) i512_max else ((1 as i512) << ((bits - 1) as u9)) - 1;
    return if (bits >= 511) i512_max else ((1 as i512) << (bits as u9)) - 1;
}

// i512 装不下这个类型的全部值（u512、比 512 位宽的）：编译期不算它的运算
fn too_wide(bits: u32, sg: bool) bool {
    return bits > 512 or (bits == 512 and !sg);
}

// 位宽里的位模式（非负；512 位的就是它自己）
fn pattern(v: i512, bits: u32) i512 {
    return if (bits >= 512) v else v & (((1 as i512) << (bits as u9)) - 1);
}

fn kind_of(t: *Type) types.FloatKind {
    return types.scalar_of(t).data.float;
}

// 结果舍入到 t 的精度（f64 / f80 / f128 原样：f80 / f128 的值都是 f64 装得下的）
fn round_to(t: *Type, z: f64) f64 {
    return types.round_float(kind_of(t), z);
}

// x op y 的精确结果就是 z（f64 装得下，f80 / f128 的运算才能在编译期算）：加减用 TwoSum、乘除用 fma 查余项；
// NaN、无穷的规矩各种格式一样；太小（可能已经丢了位）的不认
fn exact_in_f64(op: hir.BinOp, x: f64, y: f64, z: f64) bool {
    if (z != z) return true;
    const inf = #bit_cast(f64, (0x7ff0_0000_0000_0000 as u64));
    const ax = if (x < 0) -x else x;
    const ay = if (y < 0) -y else y;
    const az = if (z < 0) -z else z;
    if (az == inf) return ax == inf or ay == inf or (op == .div and y == 0);
    switch (op) {
        .add, .sub => { // 加减的结果是次正规数时也精确
            const yy = if (op == .sub) -y else y;
            const bv = z - x;
            const av = z - bv;
            return (x - av) + (yy - bv) == 0;
        },
        .mul => {
            if (x == 0 or y == 0) return true;
            return az >= types.pow2(-960) and #fma(x, y, -z) == 0;
        },
        .div => {
            if (x == 0 and y != 0) return true;
            return az >= types.pow2(-960) and #fma(z, y, -x) == 0;
        },
        else => return false,
    }
}

// ---------------------------------------------------------------- 解释器

// 同后端的关卡（llvm/ops.bsl）：十进制的运算都该是调 std.core.math.decimal
fn no_decimal(t: *Type) void {
    if (t.is_decimal()) #panic("internal error: decimal arithmetic reached the evaluator (a compiler bug)");
}

const Interp = struct {
    w: *World,
    a: mem.Allocator, // 格子、帧、中间的字符串（求值完整个放掉）
    hooks: Hooks,
    at: Span,
    quiet: bool,
    failed: bool = false,
    flow: Flow = .normal, // 表达式里的 return / break / continue 交给外面的语句
    target: ?*hir.While = null, // break / continue 去哪个循环
    steps: u64 = 0,
    limit: u64 = step_limit, // #eval_quota 能提高
    frames: RawList(Frame) = .{},
    stack: StackUse = .{},
    globals: HashMap(*hir.Global, *Val) = .{},
    homes: HashMap(*const Val, *hir.Global) = .{}, // 反过来：格子是哪个全局常量的（home_of）
    origins: HashMap([*]Val, Span) = .{}, // LSP：名字的底子 → 它是哪个字段的（拷贝不换底子）

    // ------------------------------------------------------------ 出错、步数

    fn fail(self: *Interp, where: Span, msg: []const u8) void {
        if (self.failed) return;
        self.failed = true;
        if (self.quiet) return;
        // 出事的地方在求值的这段里（comptime rt + 1 的 rt、comptime { … } 里的一句）：直接报在那里
        const inside = where.unit == self.at.unit
            and where.begin >= self.at.begin
            and where.end <= self.at.end
            and where.end > where.begin;
        self.w.add(
            .error_, "S028", if (inside) where else self.at,
            fmt.alloc_print(self.w.a, $"this can't be computed at compile time: {msg}")
        );
        if (!inside and (where.unit != self.at.unit or where.begin != self.at.begin)) self.w.note(where, "here");
        self.call_notes();
    }

    // 经过哪些调用（最里面的先）
    fn call_notes(self: *Interp) void {
        var i = self.frames.items.len;
        while (i > 0) {
            i -= 1;
            const f = &self.frames.items[i];
            if (f.func) |fun| self.w.note(f.call, fmt.alloc_print(self.w.a, $"in the call to '{fun.display}'"));
        }
    }

    fn failf(self: *Interp, where: Span, msg: []u8) void {
        self.fail(where, msg);
    }

    // 每走一步数一次：内联进调用处（采样里它自己占检查时间的 1.6%，全是调用的开销）；超限是冷的，另放一个函数
    @inline(.always)
    fn tick(self: *Interp, s: Span) bool {
        self.steps += 1;
        if (self.steps <= self.limit) return true;
        return self.over_quota(s);
    }

    @cold
    @inline(.never)
    fn over_quota(self: *Interp, s: Span) bool {
        self.failf(
            s,
            fmt.alloc_print(
                self.a,
                $"it takes more than {self.limit} steps (an endless loop? if it really needs more, raise the limit with #eval_quota(n))"
            )
        );
        return false;
    }

    fn stop(self: *const Interp) bool {
        return self.failed or self.flow != .normal;
    }

    fn take_flow(self: *Interp) Flow {
        const f = self.flow;
        self.flow = .normal;
        return f;
    }

    fn frame(self: *Interp) *Frame {
        const fs = self.frames.items;
        return &fs[^1];
    }

    fn tname(self: *Interp, t: *const Type) []u8 {
        return types.type_name(self.a, t);
    }

    // ------------------------------------------------------------ 值

    fn cells(self: *Interp, n: u64) []Val {
        const xs = mem.alloc(self.a, Val, if (n == 0) 1 else n as usize);
        for *x in xs { x.* = .undef; }
        return xs[0 .. n as usize];
    }

    fn int(self: *Interp, v: i512) Val {
        const small = #trunc(i128, v);
        if (small as i512 == v) return .{ .int = small };
        const big = mem.create(self.a, i512);
        big.* = v;
        return .{ .big = big };
    }

    fn cell(self: *Interp, v: Val) *Val {
        const c = mem.create(self.a, Val);
        c.* = v;
        return c;
    }

    fn agg2(self: *Interp, a: Val, b: Val) Val {
        const xs = self.cells(2);
        xs[0] = a;
        xs[1] = b;
        return .{ .agg = xs };
    }

    fn str(self: *Interp, s: []const u8) Val {
        const xs = self.cells(s.len);
        for ch, i in s, [0..) { xs[i] = self.int(ch); }
        return .{ .slice = .{ .at = xs.ptr, .len = s.len, .room = s.len } };
    }

    // .attrs 的编号 → 属性的列表（0 是没有）
    fn attr_list(self: *Interp, v: Val) []*hir.Expr {
        if (!v.is_int() or v.num() <= 0) return &.{};
        const sets = self.w.attr_sets.items;
        const i = v.num() as usize;
        return if (i < sets.len) sets[i] else &.{};
    }

    fn also_list(self: *Interp, v: Val) []const *ast.Node {
        if (!v.is_int() or v.num() <= 0) return &.{};
        const sets = self.w.also_sets.items;
        const i = v.num() as usize;
        return if (i < sets.len) sets[i] else &.{};
    }

    // #attr_set(.{ a, b, … }, 已有的)：每个值落成常量（按元组的各项的类型），接在已有的那一组后面，记进 World.attr_sets，给编号
    fn attr_set(self: *Interp, v: Val, t: *Type, base: Val, s: Span) Val {
        if (v != .agg or t.data != .struct_) return .undef;
        const fs = t.data.struct_.fields.items;
        const old = self.attr_list(base);
        const out = mem.alloc(self.w.a, *hir.Expr, old.len + fs.len);
        for e, i in old, [0..) { out[i] = e; }
        for f, i in fs, [0..) {
            out[old.len + i] = self.to_hir(v.agg[i], f.ty, s) ?? return .undef;
        }
        return self.int(self.w.note_attrs(out, self.also_list(base)) as i512);
    }

    // 编译期跑的代码里 $"…{n}…" 的一个洞：整数、bool 的文字
    fn str_of(self: *Interp, v: Val, t: *Type) Val {
        if (!v.is_int()) return .undef;
        const n = v.num();
        const text = if (t.data == .bool_) (if (n != 0) "true" else "false") else fmt.alloc_print(self.a, $"{n}");
        const xs = self.cells(text.len);
        for c, i in text, [0..) { xs[i] = self.int(c as i512); }
        return .{ .slice = .{ .at = xs.ptr, .len = text.len, .room = text.len } };
    }

    // 编译期跑的代码里的 a ++ b（切片、数组）：新的一串
    fn join(self: *Interp, x: Val, y: Val, t: *Type) Val {
        const p = cells_of(x) ?? return .undef;
        const q = cells_of(y) ?? return .undef;
        const xs = self.cells(p.len + q.len);
        for v, i in p, [0..) { xs[i] = self.copy(v); }
        for v, i in q, [0..) { xs[p.len + i] = self.copy(v); }
        if (t.data == .array) return .{ .agg = xs };
        return .{ .slice = .{ .at = xs.ptr, .len = xs.len, .room = xs.len } };
    }

    fn cells_of(v: Val) ?[]Val {
        return switch (v) { .slice => |s| (s.at ?? return &.{})[0 .. s.len as usize], .agg => |xs| xs, else => null };
    }

    // 字节的切片 → 字符串（报错、#compile_error 的消息）
    fn bytes_of(self: *Interp, v: Val) []const u8 {
        if (v != .slice) return "?";
        const r = v.slice;
        const out = mem.alloc(self.a, u8, r.len as usize);
        for i in [0 .. r.len as usize) {
            const c = r.at.![i];
            out[i] = if (c.is_int()) #trunc(u8, c.num()) else '?';
        }
        return out;
    }

    // 复合值整个拷一份（存进格子、放进别的复合值时）
    fn copy(self: *Interp, v: Val) Val {
        if (v != .agg) return v;
        const xs = mem.alloc(self.a, Val, #max(v.agg.len, 1))[0..v.agg.len]; // 马上就填，不先铺 undef（cells 会）
        for x, i in v.agg, [0..) { xs[i] = self.copy(x); }
        return .{ .agg = xs };
    }

    // 算出来要存进格子、放进别的复合值、当参数和返回值的：别人还指着的（读变量、字段、元素得来的）拷一份，新造的直接用。
    // 2026-12-23：原来一律拷，return .{ … }、const x = f() 这样的值层层各拷一遍，采样里 copy 占解释执行的一成多
    fn owned(self: *Interp, e: *hir.Expr) Val {
        const v = self.eval(e);
        return if (v != .agg or fresh(e)) v else self.copy(v);
    }

    // 往格子里写 v（别人不指着它）：复合值写进原来的那几个格子，不换底子——const at = &xs[1]; xs = ys; 以后 at.* 是新的
    fn put(dst: *Val, v: Val) void {
        if (dst.* == .agg and v == .agg and dst.agg.len == v.agg.len) {
            for *x, i in dst.agg, [0..) { put(x, v.agg[i]); }
        } else dst.* = v;
    }

    // 没初始化的值：复合值也要有样子（之后按字段、元素写）
    fn undef_of(self: *Interp, t: *Type) Val {
        switch (t.data) {
            .struct_ => |st| {
                if (st.backing != null) return .undef;
                const xs = self.cells(st.fields.items.len);
                for f, i in st.fields.items, [0..) { xs[i] = self.undef_of(f.ty); }
                return .{ .agg = xs };
            },
            .array => |at| {
                const xs = self.cells(at.len);
                for *x in xs { x.* = self.undef_of(at.elem); }
                return .{ .agg = xs };
            },
            .vector => |vt| {
                const xs = self.cells(vt.len);
                for *x in xs { x.* = .undef; }
                return .{ .agg = xs };
            },
            .optional => |e| return if (pointer_like(e)) .undef else self.agg2(.undef, .undef),
            .error_union, .union_ => return self.agg2(.undef, .undef),
            else => return .undef,
        }
    }

    // ok 不成立时报：值没设过（undefined），或者是检查器的错
    fn need(self: *Interp, ok: bool, v: Val, s: Span) bool {
        if (ok) return true;
        if (v == .undef) {
            self.fail(s, "it uses a value that was never set ('undefined')");
        } else {
            self.fail(s, "unexpected value (a compiler bug)");
        }
        return false;
    }

    // 向量、矩阵在编译期就是一串分量（同数组）：逐个分量算；标量的一边当每个分量都是它
    fn lanes(self: *Interp, n: u64, f: Fn(u64) Val) Val {
        const xs = self.cells(n);
        for i in [0 .. n as usize) {
            xs[i] = f(i as u64);
            if (self.stop()) return .undef;
        }
        return .{ .agg = xs };
    }

    // ------------------------------------------------------------ 位置

    fn place(self: *Interp, e: *hir.Expr) ?*Val {
        if (self.stop() or !self.tick(e.span)) return null;
        switch (e.data) {
            .local => |l| {
                if (self.frame().locals.get(l)) |c| return c;
                if (self.frames.items.len == 1 or self.frame().func == null) {
                    if (self.hooks.const_local(l)) |init| { // 外层函数里初值是常量的 const
                        const v = self.owned(init);
                        return if (self.stop()) null else self.cell(v);
                    }
                }
                self.failf(e.span, fmt.alloc_print(self.a, $"'{l.name}' is only known at run time"));
                return null;
            },
            .global => |g| {
                if (g.is_mut) {
                    self.failf(e.span, fmt.alloc_print(self.a, $"'{g.name}' is a 'var' (only known at run time)"));
                    return null;
                }
                if (self.globals.get(g)) |c| return c;
                const init = g.init;
                if (init == null) {
                    self.failf(e.span, fmt.alloc_print(self.a, $"'{g.name}' isn't known at compile time"));
                    return null;
                }
                // 格子先摆好再算里面：两个常量互相指着时（left 里有 &right，right 里有 &left）要的只是地址
                const c = self.cell(.undef);
                self.globals.put(self.a, g, c);
                self.homes.put(self.a, c, g);
                c.* = self.owned(init);
                if (!self.stop()) return c;
                _ = self.globals.remove(g);
                return null;
            },
            .field => |f| {
                const b = self.place(f.base) ?? return null;
                if (!self.need(b.* == .agg, b.*, e.span)) return null;
                return &b.agg[f.index];
            },
            .index => |x| {
                var base: ?[*]Val = null;
                var len: u64 = 0;
                var bounded = true;
                if (x.base.ty.data in .{ .array, .vector }) {
                    const b = self.place(x.base) ?? return null;
                    if (!self.need(b.* == .agg, b.*, e.span)) return null;
                    base = b.agg.ptr;
                    len = b.agg.len;
                } else {
                    const v = self.eval(x.base);
                    if (self.stop()) return null;
                    switch (v) {
                        .slice => |r| {
                            base = r.at;
                            len = r.len;
                        },
                        .ptr => |r| { // [*]T：知道底子后面还有几个时查界
                            base = r.at;
                            bounded = r.room != no_room;
                            len = r.room;
                        },
                        else => {
                            _ = self.need(v == .slice, v, e.span);
                            return null;
                        },
                    }
                }
                const i = self.eval(x.index);
                if (self.stop() or !self.need(i.is_int(), i, e.span)) return null;
                if (i.num() < 0 or (bounded and i.num() >= len as i512)) {
                    self.failf(e.span, fmt.alloc_print(self.a, $"index {i.num()} is out of bounds (length {len})"));
                    return null;
                }
                const p = base;
                if (p == null) {
                    self.fail(e.span, "it indexes a null pointer");
                    return null;
                }
                return &p[i.num() as usize];
            },
            .deref => |ptr| {
                const p = self.eval(ptr);
                if (self.stop() or !self.need(p == .ptr, p, e.span)) return null;
                const at = p.ptr.at;
                if (at == null) {
                    self.fail(e.span, "it dereferences a null pointer");
                    return null;
                }
                return &at[0];
            },
            .payload => |pr| {
                const b = self.place(pr.base) ?? return null;
                if (!self.need(b.* == .agg, b.*, e.span)) return null;
                const ut = pr.base.ty.data.union_;
                if (pr.checked and b.agg[0].is_int()) {
                    const tag = ut.tag.!;
                    const want = fit(tag.data.enum_.members.items[pr.variant].value as i512, tag);
                    if (b.agg[0].num() != want) {
                        self.failf(
                            e.span,
                            fmt.alloc_print(
                                self.a,
                                $"it reads the union variant '{ut.variants.items[pr.variant].name}', which isn't the active one"
                            )
                        );
                        return null;
                    }
                }
                return &b.agg[1];
            },
            .opt_value => |ov| {
                if (!pointer_like(ov.opt.ty.data.optional)) {
                    const b = self.place(ov.opt) ?? return null;
                    if (!self.need(b.* == .agg, b.*, e.span)) return null;
                    if (ov.checked and !(b.agg[0] == .bool_ and b.agg[0].bool_)) {
                        self.fail(e.span, "it unwraps an empty optional ('.!')");
                        return null;
                    }
                    return &b.agg[1];
                }
                // 可以为空的指针：值就是它自己，位置也是同一个
                const b = self.place(ov.opt) ?? return null;
                if (ov.checked and b.* == .ptr and b.ptr.at == null) {
                    self.fail(e.span, "it unwraps a null pointer ('.!')");
                    return null;
                }
                return b;
            },
            .err_value => |eu| {
                const b = self.place(eu) ?? return null;
                if (!self.need(b.* == .agg, b.*, e.span)) return null;
                return &b.agg[1];
            },
            .stmt_expr => |x| {
                const f = self.exec_block(x.body);
                if (self.failed) return null;
                if (f != .normal) {
                    self.flow = f;
                    return null;
                }
                const v = x.value ?? return self.cell(.void_);
                return self.place(v);
            },
            else => {},
        }
        // 不是位置的值（字段、下标取在临时值上）：算进一个临时的格子
        const v = self.eval(e);
        if (self.stop()) return null;
        return self.cell(self.copy(v));
    }

    // ------------------------------------------------------------ 表达式

    fn eval(self: *Interp, e: *hir.Expr) Val {
        if (self.stop() or !self.tick(e.span)) return .undef;
        // 检查器在这里报过错（.{ .a = .写错的名字 } 的那个字段）：悄悄停下，不跟着再报一条“用了没设过的值”
        if (e.ty.data == .error_) {
            self.failed = true;
            return .undef;
        }
        switch (e.data) {
            .int => |v| return self.int(fit(v, e.ty)),
            .float => |v| return .{ .float = v },
            .rat => |r| return .{ .float = r.to_f64() }, // 没落地的小数常量（检查器一般先落地了）：按 f64 算
            .float_bits => |bits| { // f80 / f128 的常量里 f64 装不下的：编译期算不了（同超过 512 位的整数）
                _ = bits;
                return self.wide_float(e.ty, e.span);
            },
            .bool_ => |v| return .{ .bool_ = v },
            .str => |s| {
                const v = self.str(s);
                if (self.w.name_origins.get(e)) |from| self.origins.put(self.a, v.slice.at.!, from);
                return v;
            },
            .undef => return if (e.ty.data == .void_ or e.ty.data == .noreturn) .void_ else self.undef_of(e.ty),
            .local, .global, .field, .index, .deref, .payload, .err_value => {
                const p = self.place(e) ?? return .undef;
                return p.*;
            },
            .opt_value => |ov| {
                if (pointer_like(ov.opt.ty.data.optional)) { // 可以为空的指针：值就是它
                    const p = self.eval(ov.opt);
                    if (!self.stop() and ov.checked and p == .ptr and p.ptr.at == null)
                        self.fail(e.span, "it unwraps a null pointer ('.!')");
                    return p;
                }
                const p = self.place(e) ?? return .undef;
                return p.*;
            },
            .slice => |s| return self.slice_of(s, e.span),
            .len => |b| {
                const v = self.eval(b);
                if (self.stop()) return .undef;
                if (b.ty.data == .array) return self.int(b.ty.data.array.len as i512);
                if (!self.need(v == .slice, v, e.span)) return .undef;
                return self.int(v.slice.len as i512);
            },
            .addr_of => |p| {
                const c = self.place(p) ?? return .undef;
                return .{ .ptr = .{ .at = c as [*]Val, .len = 1 } };
            },
            .call => |c| return self.call(c, e.span),
            .binary => |b| {
                const l = self.eval(b.lhs);
                const r = self.eval(b.rhs);
                if (self.stop()) return .undef;
                if (e.ty.data is .vector vt) {
                    return self.lanes(vt.len, |i| => self.binop(b.op, vt.elem, lane(l, i), lane(r, i), e.span));
                }
                return self.binop(b.op, e.ty, l, r, e.span);
            },
            .unary => |u| {
                const v = self.eval(u.operand);
                if (self.stop()) return .undef;
                if (e.ty.data is .vector vt) {
                    return self.lanes(vt.len, |i| => self.unary(u.op, vt.elem, lane(v, i), e.span));
                }
                return self.unary(u.op, e.ty, v, e.span);
            },
            .compare => |c| {
                const l = self.eval(c.lhs);
                const r = self.eval(c.rhs);
                if (self.stop()) return .undef;
                if (c.lhs.ty.data == .vector) { // 向量的比较：bool 向量
                    const vt = c.lhs.ty.data.vector;
                    return self.lanes(vt.len, |i| => self.compare(c.op, vt.elem, lane(l, i), lane(r, i), e.span));
                }
                return self.compare(c.op, c.lhs.ty, l, r, e.span);
            },
            .logical => |l| {
                const a = self.eval(l.lhs);
                if (self.stop() or !self.need(a == .bool_, a, e.span)) return .undef;
                if (if (l.is_and) !a.bool_ else a.bool_) return a; // 短路
                const b = self.eval(l.rhs);
                if (self.stop() or !self.need(b == .bool_, b, e.span)) return .undef;
                return b;
            },
            .cast => |c| return self.cast_value(c, e.ty, e.span),
            .struct_init, .array_init => |xs| {
                if (e.ty.data == .struct_ and e.ty.data.struct_.backing != null) { // packed struct 的字面量检查时就展开了
                    self.fail(e.span, "this kind of expression isn't supported at compile time yet");
                    return .undef;
                }
                const out = self.cells(xs.len);
                for x, i in xs, [0..) {
                    out[i] = self.owned(x);
                    if (self.stop()) return .undef;
                }
                return .{ .agg = out };
            },
            .if_expr => |i| {
                const c = self.eval(i.cond);
                if (self.stop() or !self.need(c == .bool_, c, e.span)) return .undef;
                return self.eval(if (c.bool_) i.then else i.otherwise);
            },
            .tag_of => |b| {
                const p = self.place(b) ?? return .undef;
                if (!self.need(p.* == .agg, p.*, e.span)) return .undef;
                return p.agg[0];
            },
            .union_init => |u| {
                const tag = e.ty.data.union_.tag.!;
                const t = self.int(fit(tag.data.enum_.members.items[u.variant].value as i512, tag));
                const payload = if (u.payload) |p| self.owned(p) else Val.void_;
                if (self.stop()) return .undef;
                return self.agg2(t, payload);
            },
            .stmt_expr => |x| {
                const f = self.exec_block(x.body);
                if (self.failed) return .undef;
                if (f != .normal) {
                    self.flow = f; // 表达式里的 return / break：交给外面的语句
                    return .undef;
                }
                return if (x.value) |v| self.eval(v) else .void_;
            },
            .opt_wrap => |x| {
                const v = self.owned(x);
                if (self.stop()) return .undef;
                if (pointer_like(e.ty.data.optional)) return v;
                return self.agg2(.{ .bool_ = true }, v);
            },
            .opt_none => {
                if (pointer_like(e.ty.data.optional)) return .{ .ptr = .{} };
                return self.agg2(.{ .bool_ = false }, .undef);
            },
            .opt_has => |o| {
                const v = self.eval(o);
                if (self.stop()) return .undef;
                if (pointer_like(o.ty.data.optional))
                    return .{ .bool_ = v == .func or (v == .ptr and v.ptr.at != null) }; // 函数指针的值是 .func
                if (!self.need(v == .agg, v, e.span)) return .undef;
                return .{ .bool_ = v.agg[0] == .bool_ and v.agg[0].bool_ };
            },
            .error_const => |name| return .{ .err = name },
            .err_wrap_ok => |x| {
                const v = if (x) |val| self.owned(val) else Val.void_;
                if (self.stop()) return .undef;
                return self.agg2(.{ .err = null }, v);
            },
            .err_wrap_err => |code| {
                const c = self.eval(code);
                if (self.stop() or !self.need(c == .err, c, e.span)) return .undef;
                return self.agg2(c, .undef);
            },
            .err_is_err => |eu| {
                const v = self.eval(eu);
                if (self.stop() or !self.need(v == .agg, v, e.span)) return .undef;
                return .{ .bool_ = v.agg[0] == .err and v.agg[0].err != null };
            },
            .err_code => |eu| {
                const v = self.eval(eu);
                if (self.stop() or !self.need(v == .agg, v, e.span)) return .undef;
                return v.agg[0];
            },
            .size_of => |s| return self.int((if (s.align) types.type_align(&self.w.types.layout, s.of)
                else types.type_size(&self.w.types.layout, s.of)) as i512),
            .error_name => |code| {
                const v = self.eval(code);
                if (self.stop() or !self.need(v == .err, v, e.span)) return .undef;
                return self.str(v.err ?? "");
            },
            .type_value => |t| return .{ .ty = t },
            .intrinsic => |x| return self.intrinsic(x, e.ty, e.span),
            .const_slice => |arr| { // 常量数组放进格子、切片指着它
                const v = self.copy(self.eval(arr));
                if (self.stop() or !self.need(v == .agg, v, e.span)) return .undef;
                return .{ .slice = .{ .at = v.agg.ptr, .len = v.agg.len, .room = v.agg.len } };
            },
            .enum_name => |x| {
                const v = self.eval(x);
                if (self.stop() or !self.need(v.is_int(), v, e.span)) return .undef;
                for m in x.ty.data.enum_.members.items {
                    if (fit(m.value as i512, x.ty) == v.num()) return self.str(m.name);
                }
                return self.str("?");
            },
            .make_type => |m| return self.make_type(m, e.span),
            .asm => {
                self.fail(e.span, "'#asm' only runs at run time");
                return .undef;
            },
            .expect => {
                self.fail(e.span, "'#expect' only runs in tests");
                return .undef;
            },
            .make_iface => |m| { // 接口值：[指向的值, 各槽的函数…]（编译期不分虚表，调用时按槽找函数）
                const p = self.eval(m.ptr);
                if (self.stop()) return .undef;
                const xs = self.cells(1 + m.slots.len);
                xs[0] = p;
                for f, i in m.slots, [0..) { xs[1 + i] = if (f) |fn_| .{ .func = fn_ } else .undef; }
                return .{ .agg = xs };
            },
            .iface_call => |c| {
                const iv = self.eval(c.iface);
                if (self.stop() or !self.need(iv == .agg, iv, e.span)) return .undef;
                const slot = c.slot as usize + 1;
                if (slot >= iv.agg.len or iv.agg[slot] != .func) {
                    self.fail(e.span, "it calls an interface method that has no implementation at compile time");
                    return .undef;
                }
                const vals = self.cells(1 + c.args.len);
                vals[0] = iv.agg[0];
                for a, i in c.args, [0..) {
                    vals[1 + i] = self.owned(a);
                    if (self.stop()) return .undef;
                }
                return self.call_vals(iv.agg[slot].func, vals, e.span);
            },
            .fn_ref => |f| return .{ .func = f },
            .call_value => |c| {
                const callee = self.eval(c.callee);
                if (self.stop()) return .undef;
                if (c.closure) { // 第一个实参是上下文：抓到的变量都是指着外层那几格的指针（没抓东西的不看它）
                    const pair = callee == .agg and callee.agg.len == 2 and callee.agg[0] == .func;
                    if (!self.need(pair or callee == .func, callee, e.span)) return .undef;
                    const vals = self.cells(1 + c.args.len);
                    vals[0] = if (pair) callee.agg[1] else .{ .ptr = .{} };
                    for x, i in c.args, [0..) {
                        vals[1 + i] = self.owned(x);
                        if (self.stop()) return .undef;
                    }
                    return self.call_vals(if (pair) callee.agg[0].func else callee.func, vals, e.span);
                }
                if (!self.need(callee == .func, callee, e.span)) return .undef;
                return self.call_fn(callee.func, c.args, e.span);
            },
            .make_closure => |mc| {
                // 不带上下文的（函数名当 Fn：query.many(Post, .{ .where = big_post })）就是一个函数值；带的是两格：函数、上下文
                const at = mc.ctx ?? return .{ .func = mc.func };
                const pair = self.cells(2);
                pair[0] = .{ .func = mc.func };
                pair[1] = self.eval(at);
                return .{ .agg = pair };
            },
            .hash => {
                self.fail(e.span, "'#hash' depends on the hash seed of the running program");
                return .undef;
            },
        }
    }

    // ---------------------------------------------------------------- 类型函数里造类型（syntax.md 第 16.2 节）

    // #Struct / #Union / #Enum：照 #StructField / #EnumField 的列表造；名字是类型函数的实例名。造出来的类型活得比求值久（放在 World 里）
    fn make_type(self: *Interp, m: *hir.MakeType, span: Span) Val {
        const list = self.eval(m.list);
        if (self.stop()) return .undef;
        var items: []Val = &.{};
        if (list == .slice and list.slice.at != null) {
            items = list.slice.at[0 .. list.slice.len as usize];
        } else if (list == .ptr and list.ptr.at != null and list.ptr.at[0] == .agg) {
            items = list.ptr.at[0].agg;
        } else if (list != .slice) {
            _ = self.need(false, list, span);
            return .undef;
        }
        const tt = self.w.types;
        const wa = self.w.a;
        const at = ast.Span{ .begin = span.begin, .end = span.begin }; // 造出来的字段没有源码：零长度（LSP 不把整个 #Struct(…) 着成一个字段；跳转落到调用开头）
        var seen: RawList([]const u8) = .{};
        defer seen.deinit(self.a);
        switch (m.make) {
            .struct_ => {
                var fields: RawList(types.StructField) = .{};
                var positional = items.len > 0; // 字段名正好是 "0"…"n-1"（照着 #fields(元组) 造的）；都没有默认值、属性就是元组
                var bare = true;
                for f, i in items, [0..) {
                    if (!self.need(f == .agg, f, span)) return .undef;
                    const nm = self.made_name(f, "field", &seen, span) ?? return .undef;
                    if (f.agg[1] != .ty) {
                        self.fail(span, fmt.alloc_print(self.a, $"field '{nm}' has no type"));
                        return .undef;
                    }
                    const ft = f.agg[1].ty;
                    // .default：没写的没有默认值；写 null 的，字段能是 null 才是默认 null，不然就是没有（同 Zig）
                    const given = f.agg.len > 2 and f.agg[2] != .undef and (ft.data == .optional or !is_null(f.agg[2]));
                    const def: ?*hir.Expr = if (given) self.to_hir(f.agg[2], ft, span) else null;
                    const udas = if (f.agg.len > 3) self.attr_list(f.agg[3]) else &.{}; // .attrs：#fields 抄来的、#attr_set 造的
                    positional = positional and nm == fmt.alloc_print(self.a, $"{i}");
                    bare = bare and def == null and udas.len == 0;
                    fields.push(wa, .{
                        .name = nm,
                        .ty = ft,
                        .span = at,
                        .default = def,
                        .udas = udas,
                        .also = if (f.agg.len > 3) self.also_list(f.agg[3]) else &.{},
                        .origin = self.origin_of(f)
                    });
                }
                if (positional and bare) { // 同 .{ a, b } 的类型：按位置解构、元素一样就是同一个类型
                    var elems = List(*Type).init(self.a);
                    defer elems.deinit();
                    for f in fields.items { elems.push(f.ty); }
                    return .{ .ty = tt.tuple(elems.items) };
                }
                const t = tt.new_struct();
                made_named(t, m, at, span.unit);
                t.data.struct_.fields = fields;
                t.data.struct_.by_place = positional;
                if (m.attrs) |ae| { // #Struct 的第二个参数：类型上的属性
                    const av = self.eval(ae);
                    if (self.stop()) return .undef;
                    t.named().!.udas = self.attr_list(av);
                }
                return .{ .ty = t };
            },
            .enum_ => {
                const t = tt.new_enum();
                made_named(t, m, at, span.unit);
                const et = t.data.enum_;
                var lo: i128 = 0;
                var hi: i128 = 0;
                for f in items {
                    if (!self.need(f == .agg, f, span)) return .undef;
                    const nm = self.made_name(f, "member", &seen, span) ?? return .undef;
                    if (!self.need(f.agg[1].is_int(), f.agg[1], span)) return .undef;
                    const v = f.agg[1].num() as i128;
                    for x in et.members.items {
                        if (x.value == v) {
                            self.fail(
                                span,
                                fmt.alloc_print(self.a, $"members '{x.name}' and '{nm}' have the same value ({v})")
                            );
                            return .undef;
                        }
                    }
                    const known = if (f.agg.len > 2) f.agg[2] else self.int(0);
                    et.members.push(wa, .{
                        .name = nm, .value = v, .span = at, .udas = self.attr_list(known),
                        .also = self.also_list(known),
                        .origin = self.origin_of(f)
                    });
                    lo = #min(lo, v);
                    hi = #max(hi, v);
                }
                const sg = lo < 0;
                const widths = [_]u32{ 8, 16, 32, 64 };
                for bits in widths {
                    et.tag = tt.int_t(bits, sg, false);
                    if (lo >= lo_of(bits, sg) as i128 and hi <= hi_of(bits, sg) as i128) break;
                }
                return .{ .ty = t };
            },
            .union_ => {
                const t = tt.new_union();
                made_named(t, m, at, span.unit);
                const tag = tt.new_enum();
                const tn = tag.named().!;
                tn.name = fmt.alloc_print(wa, $"{m.name}.Tag");
                tn.display = fmt.alloc_print(wa, $"{m.display}.Tag");
                tn.span = at;
                tn.unit = span.unit;
                tn.state = .resolved;
                const n = items.len;
                tag.data.enum_.tag = tt.int_t(if (n <= 0x100) 8 else if (n <= 0x10000) 16 else 32, false, false);
                const ut = t.data.union_;
                for f, i in items, [0..) {
                    if (!self.need(f == .agg, f, span)) return .undef;
                    const nm = self.made_name(f, "variant", &seen, span) ?? return .undef;
                    const pt = if (f.agg[1] == .ty) f.agg[1].ty else tt.void_t;
                    const from = self.origin_of(f);
                    const known = if (f.agg.len > 3) f.agg[3] else self.int(0);
                    ut.variants.push(wa, .{
                        .name = nm, .payload = pt, .span = at, .udas = self.attr_list(known),
                        .also = self.also_list(known),
                        .origin = from
                    });
                    tag.data.enum_.members.push(wa, .{ .name = nm, .value = i as i128, .span = at, .origin = from });
                }
                ut.tag = tag;
                return .{ .ty = t };
            },
        }
    }

    // 造类型的一项的名字抄自源码里的哪个字段、成员（只在有代码索引时记着）；自己拼出来的名字没有
    fn origin_of(self: *Interp, f: Val) Span {
        return self.origins.get(f.agg[0].slice.at ?? return .{}) ?? .{};
    }

    // 写的是 null：可空的值是两格（有没有、是什么），指针是空的
    fn is_null(v: Val) bool {
        return switch (v) {
            .ptr => |p| p.at == null,
            .agg => |xs| xs.len == 2
                and xs[1] == .undef
                and (if (xs[0] is .bool_ yes) !yes else xs[0].is_int() and xs[0].num() == 0),
            else => false,
        };
    }

    // 造类型的一项的名字（#StructField / #EnumField 的第 0 个字段）：要有、不重复；复制到 World 里
    fn made_name(self: *Interp, f: Val, what: []const u8, seen: *RawList([]const u8), span: Span) ?[]const u8 {
        const nm = if (f.agg[0] == .slice) self.bytes_of(f.agg[0]) else "";
        if (nm.len == 0) {
            self.fail(span, fmt.alloc_print(self.a, $"a {what} has no name"));
            return null;
        }
        if (seen.items.contains(nm)) {
            self.fail(span, fmt.alloc_print(self.a, $"{what} name '{nm}' is used twice"));
            return null;
        }
        seen.push(self.a, nm);
        return mem.dupe(self.w.a, u8, nm);
    }

    fn slice_of(self: *Interp, s: hir.SliceOf, span: Span) Val {
        var base: ?[*]Val = null;
        var len: u64 = 0; // 能切到哪（hi 的上限）
        var before: u64 = 0;
        var room: u64 = 0; // 底子从 base 起还有几个
        if (s.base.ty.data == .array) {
            const b = self.place(s.base) ?? return .undef;
            if (!self.need(b.* == .agg, b.*, span)) return .undef;
            base = b.agg.ptr;
            len = b.agg.len;
            room = len;
        } else {
            const v = self.eval(s.base);
            if (self.stop()) return .undef;
            const many = s.base.ty.data == .pointer and s.base.ty.data.pointer.many;
            if (v == .slice) {
                base = v.slice.at;
                before = v.slice.before;
                len = v.slice.len;
                room = if (v.slice.room == no_room) len else v.slice.room;
            } else if (v == .ptr and many) { // [*]T：切多少由 room 定（s.ptr[0..n] 在底子的范围里就行）
                if (v.ptr.room == no_room) {
                    self.fail(span, "slicing this [*]T at compile time: it isn't known how much memory is behind it");
                    return .undef;
                }
                base = v.ptr.at;
                before = v.ptr.before;
                len = v.ptr.room;
                room = len;
            } else if (v == .ptr and v.ptr.at != null and v.ptr.at[0] == .agg) { // *[N]T
                const arr = v.ptr.at[0].agg;
                base = arr.ptr;
                len = arr.len;
                room = len;
            } else {
                _ = self.need(v == .slice, v, span);
                return .undef;
            }
        }
        const lo = self.eval(s.lo);
        const hi = if (s.hi) |h| self.eval(h) else self.int(len as i512);
        if (self.stop() or !self.need(lo.is_int(), lo, span) or !self.need(hi.is_int(), hi, span)) return .undef;
        if (lo.num() < 0 or lo.num() > hi.num() or hi.num() > len as i512) {
            self.failf(
                span, fmt.alloc_print(self.a, $"the slice [{lo.num()}..{hi.num()}] is out of bounds (length {len})")
            );
            return .undef;
        }
        // 长度按目标值保存，只有访问解释器的实际数组时才用宿主的指针宽度。
        const a = lo.num() as u64;
        const b = hi.num() as u64;
        return .{ .slice = .{
            .at = if (base) |p| p + (a as usize) else null,
            .len = b - a,
            .room = room - a,
            .before = before + a
        } };
    }

    fn binop(self: *Interp, op: hir.BinOp, t: *Type, l: Val, r: Val, s: Span) Val {
        no_decimal(t);
        if (l == .undef or r == .undef) {
            self.fail(s, "it uses a value that was never set ('undefined')");
            return .undef;
        }
        if (t.data == .pointer and t.data.pointer.many and (op == .add or op == .sub)) {
            if (!self.need(l == .ptr, l, s) or !self.need(r.is_int(), r, s)) return .undef;
            var ref = l.ptr;
            if (r.num() == 0) return l;
            if (ref.room == no_room or ref.at == null) {
                self.fail(s, "the bounds of this pointer are unknown at compile time");
                return .undef;
            }
            // 允许形成末尾后一位指针；取元素仍按剩余长度检查，不能解引用这一位。
            const limit = if (op == .add) ref.room else ref.before;
            if (r.num() < 0 or r.num() > limit as i512) {
                self.fail(s, "pointer arithmetic leaves the original allocation");
                return .undef;
            }
            const n = r.num() as u64;
            if (op == .add) {
                ref.at = ref.at + (n as usize);
                ref.room -= n;
                ref.before += n;
            } else {
                ref.at = ref.at.! - (n as usize);
                ref.room += n;
                ref.before -= n;
            }
            return .{ .ptr = ref };
        }
        if (l == .bool_ and r == .bool_) { // bool 向量的 & | ^
            switch (op) {
                .band => return .{ .bool_ = l.bool_ and r.bool_ },
                .bor => return .{ .bool_ = l.bool_ or r.bool_ },
                .bxor => return .{ .bool_ = l.bool_ != r.bool_ },
                else => {},
            }
        }
        if (l == .float and r == .float) {
            const x = l.float;
            const y = r.float;
            const z: f64 = switch (op) {
                .add => x + y,
                .sub => x - y,
                .mul => x * y,
                .div => x / y,
                else => {
                    self.fail(s, "unsupported float operation");
                    return .undef;
                },
            };
            if (!kind_of(t).fits_f64() and !exact_in_f64(op, x, y, z)) return self.wide_float(t, s);
            return .{ .float = round_to(t, z) };
        }
        if (!self.need(l.is_int(), l, s) or !self.need(r.is_int(), r, s)) return .undef;
        const bits = width(t);
        const sg = signed(t);
        if (too_wide(bits, sg)) return self.wide(t, s);
        if (bits <= 64 and l == .int and r == .int) {
            if (narrow_op(op, l.int, r.int, bits, sg)) |z| return .{ .int = z };
        }
        return self.wide_binop(op, t, l, r, s);
    }

    // 64 位里算不了的（更宽、溢出、**、饱和的）：按 512 位算。单独一个函数：512 位的乘除展开以后栈帧有 7 万字节，不让普通的加减也付这个代价
    @inline(.never)
    fn wide_binop(self: *Interp, op: hir.BinOp, t: *Type, l: Val, r: Val, s: Span) Val {
        const bits = width(t);
        const sg = signed(t);
        const x = wrap(l.num(), bits, sg);
        const lo = lo_of(bits, sg);
        const hi = hi_of(bits, sg);
        // 整数的 **：指数是另一个类型（无符号），按它的数值算；平方只在后面还有位时做，溢出同 *
        if (op == .pow) {
            var acc: i512 = 1;
            var p = x;
            var k = r.num();
            while (true) {
                if (k & 1 != 0) {
                    const v = #checked_mul(acc, p);
                    if (v == null or v < lo or v > hi) return self.overflow(t, s);
                    acc = v;
                }
                k >>= 1;
                if (k == 0) return self.int(acc);
                const q = #checked_mul(p, p);
                if (q == null or q < lo or q > hi) return self.overflow(t, s);
                p = q;
            }
        }
        // 移位的位数是另一个类型：按它的数值算
        if (op == .shl or op == .shr or op == .shl_sat) {
            const n = r.num();
            if (op == .shl_sat) {
                if (x == 0) return self.int(0);
                const sat: i512 = if (x < 0) lo else hi;
                if (n < 0 or n >= bits as i512) return self.int(sat);
                const z = x << (n as u9);
                return self.int(if ((z >> (n as u9)) == x and z >= lo and z <= hi) z else sat);
            }
            if (n < 0 or n >= bits as i512) {
                self.failf(s, fmt.alloc_print(self.a, $"the shift amount {n} is too large for {self.tname(t)}"));
                return .undef;
            }
            return self.int(if (op == .shl) wrap(x << (n as u9), bits, sg) else x >> (n as u9));
        }
        const y = wrap(r.num(), bits, sg);
        var z: i512 = 0;
        var ov = false;
        switch (op) {
            .add, .sub, .mul, .add_sat, .sub_sat, .mul_sat => {
                const exact: ?i512 = switch (op) {
                    .add, .add_sat => #checked_add(x, y),
                    .sub, .sub_sat => #checked_sub(x, y),
                    else => #checked_mul(x, y),
                };
                // 溢出往哪边：加看 y 的符号、减反过来、乘看两边的符号
                const up = switch (op) {
                    .add, .add_sat => y > 0,
                    .sub, .sub_sat => y < 0,
                    else => (x < 0) == (y < 0),
                };
                if (exact != null) {
                    z = exact;
                    ov = exact < lo or exact > hi;
                } else {
                    ov = true;
                }
                if (ov and (op == .add_sat or op == .sub_sat or op == .mul_sat)) {
                    z = if (exact != null) (if (exact > hi) hi else lo) else (if (up) hi else lo);
                    ov = false;
                }
            },
            .add_wrap => z = wrap(x +% y, bits, sg),
            .sub_wrap => z = wrap(x -% y, bits, sg),
            .mul_wrap => z = wrap(x *% y, bits, sg),
            .div, .rem => {
                if (y == 0) {
                    self.fail(s, "division by zero");
                    return .undef;
                }
                if (sg and x == lo and y == -1) { // INT_MIN / -1 回绕（第 2.2 节）
                    z = if (op == .div) x else 0;
                } else {
                    z = if (op == .div) x / y else x % y;
                }
            },
            .band => z = x & y,
            .bor => z = x | y,
            .bxor => z = x ^ y,
            else => {},
        }
        if (ov) return self.overflow(t, s);
        return self.int(z);
    }

    fn overflow(self: *Interp, t: *Type, s: Span) Val {
        self.failf(s, fmt.alloc_print(self.a, $"integer overflow in {self.tname(t)}"));
        return .undef;
    }

    fn wide(self: *Interp, t: *Type, s: Span) Val {
        self.failf(
            s,
            fmt.alloc_print(
                self.a,
                $"arithmetic on {self.tname(t)} (compile-time integers are at most 512 bits signed, 511 bits unsigned)"
            )
        );
        return .undef;
    }

    fn wide_float(self: *Interp, t: *Type, s: Span) Val {
        self.failf(
            s,
            fmt.alloc_print(
                self.a,
                $"this {self.tname(t)} value needs more precision than an f64 (compile-time floats are f64; it works at run time)"
            )
        );
        return .undef;
    }

    fn unary(self: *Interp, op: hir.UnOp, t: *Type, v: Val, s: Span) Val {
        switch (op) {
            .not => {
                if (!self.need(v == .bool_, v, s)) return .undef;
                return .{ .bool_ = !v.bool_ };
            },
            .bnot => {
                if (v == .bool_) return .{ .bool_ = !v.bool_ };
                if (!self.need(v.is_int(), v, s)) return .undef;
                return self.int(wrap(~v.num(), width(t), signed(t)));
            },
            .neg, .neg_wrap => {
                if (v == .float) return .{ .float = -v.float };
                if (!self.need(v.is_int(), v, s)) return .undef;
                const bits = width(t);
                const sg = signed(t);
                if (too_wide(bits, sg)) return self.wide(t, s);
                const x = wrap(v.num(), bits, sg);
                if (x == lo_of(bits, sg) and sg) {
                    if (op == .neg) {
                        self.failf(s, fmt.alloc_print(self.a, $"integer overflow in {self.tname(t)}"));
                        return .undef;
                    }
                    return self.int(x);
                }
                return self.int(wrap(-x, bits, sg));
            },
        }
    }

    fn compare(self: *Interp, op: hir.CmpOp, t: *Type, l: Val, r: Val, s: Span) Val {
        no_decimal(t);
        if (l == .undef or r == .undef) {
            self.fail(s, "it uses a value that was never set ('undefined')");
            return .undef;
        }
        const eq = op == .eq;
        switch (l) {
            .ty => |x| return .{ .bool_ = (r == .ty and r.ty == x) == eq }, // f.type == i32
            .err => |x| {
                const same = r == .err and (if (x) |a| r.err != null and r.err == a else r.err == null);
                return .{ .bool_ = same == eq };
            },
            .ptr => |x| return .{ .bool_ = (r == .ptr and r.ptr.at == x.at) == eq },
            .slice => return .{ .bool_ = (r == .slice and bytes_equal(l.slice, r.slice)) == eq }, // 字符串比内容
            .float => |x| {
                if (!self.need(r == .float, r, s)) return .undef;
                const y = r.float;
                return .{ .bool_ = switch (op) {
                    .eq => x == y,
                    .ne => x != y,
                    .lt => x < y,
                    .le => x <= y,
                    .gt => x > y,
                    .ge => x >= y,
                } };
            },
            else => {},
        }
        var x: i512 = 0;
        var y: i512 = 0;
        if (l == .bool_ and r == .bool_) { // 按整数比（@derive(.order) 的 bool）
            x = if (l.bool_) 1 else 0;
            y = if (r.bool_) 1 else 0;
        } else {
            if (!self.need(l.is_int(), l, s) or !self.need(r.is_int(), r, s)) return .undef;
            if (l == .int and r == .int and width(t) <= 64) { // 几乎都是这种
                const p = wrap64(l.int, width(t), signed(t));
                const q = wrap64(r.int, width(t), signed(t));
                return .{ .bool_ = switch (op) {
                    .eq => p == q,
                    .ne => p != q,
                    .lt => p < q,
                    .le => p <= q,
                    .gt => p > q,
                    .ge => p >= q,
                } };
            }
            x = fit(l.num(), t);
            y = fit(r.num(), t);
        }
        return .{ .bool_ = switch (op) {
            .eq => x == y,
            .ne => x != y,
            .lt => x < y,
            .le => x <= y,
            .gt => x > y,
            .ge => x >= y,
        } };
    }

    fn cast_value(self: *Interp, c: hir.Cast, to: *Type, s: Span) Val {
        const v = self.eval(c.value);
        if (self.stop()) return .undef;
        const from = c.value.ty;
        if (c.kind == .array_vector or (c.kind == .reinterpret and to.data == .vector)) return v; // 表示一样
        if (to.data is .vector vt) {
            const fe = types.scalar_of(from);
            return self.lanes(vt.len, |i| => self.convert(c, lane(v, i), fe, vt.elem, s));
        }
        return self.convert(c, v, from, to, s);
    }

    fn convert(self: *Interp, c: hir.Cast, v: Val, from: *Type, to: *Type, s: Span) Val {
        switch (c.kind) {
            .int_resize, .int_to_enum => {
                if (!self.need(v.is_int(), v, s)) return .undef;
                const exact = fit(v.num(), from);
                const bits = width(to);
                const sg = signed(to);
                if (c.checked and (exact < lo_of(bits, sg) or exact > hi_of(bits, sg))) {
                    self.failf(s, fmt.alloc_print(self.a, $"the value {exact} doesn't fit in {self.tname(to)}"));
                    return .undef;
                }
                const z = wrap(exact, bits, sg);
                if (c.kind == .int_to_enum and c.checked and to.data == .enum_ and !to.data.enum_.takes(exact)) {
                    self.failf(s, fmt.alloc_print(self.a, $"{exact} isn't a value of a member of {self.tname(to)}"));
                    return .undef;
                }
                return self.int(z);
            },
            .int_to_float => {
                if (!self.need(v.is_int(), v, s)) return .undef;
                const iv = fit(v.num(), from);
                const d = iv as f64;
                if (!kind_of(to).fits_f64() and (d - d != 0 or (d as i512) != iv)) return self.wide_float(to, s); // f64 装不下这个整数
                return .{ .float = round_to(to, d) };
            },
            .float_to_int => { // 饱和、NaN 变 0（同 llvm.fptosi.sat）
                if (!self.need(v == .float, v, s)) return .undef;
                const bits = width(to);
                const sg = signed(to);
                const d = #trunc(v.float);
                if (d != d) return self.int(0);
                const lo = lo_of(bits, sg);
                const hi = hi_of(bits, sg);
                if (d <= lo as f64) return self.int(lo);
                if (d >= hi as f64) return self.int(hi);
                return self.int(d as i512);
            },
            .float_resize => {
                if (!self.need(v == .float, v, s)) return .undef;
                return .{ .float = round_to(to, v.float) };
            },
            .bool_to_int => {
                if (!self.need(v == .bool_, v, s)) return .undef;
                return self.int(if (v.bool_) 1 else 0);
            },
            .array_ptr_to_slice => {
                if (!self.need(v == .ptr, v, s)) return .undef;
                const at = v.ptr.at ?? return .{ .slice = .{ .room = 0 } };
                if (at[0] != .agg) return .{ .slice = .{ .room = 0 } };
                return .{ .slice = .{ .at = at[0].agg.ptr, .len = at[0].agg.len, .room = at[0].agg.len } };
            },
            .reinterpret => return if (v.is_int()) self.int(fit(v.num(), to)) else v,
            .closure_ctx => {
                self.fail(s, "an 'Fn' only exists at run time");
                return .undef;
            },
            .slice_ptr => { // s.ptr：指着第一个元素的格子，记着底子后面还有几个（再切片、下标时查界）
                if (!self.need(v == .slice, v, s)) return .undef;
                var r = v.slice;
                if (r.room == no_room) r.room = r.len;
                return .{ .ptr = r };
            },
            .ptr_cast => return self.array_behind(v, from, to, s) ?? v,
            .slice_to_const, .const_cast, .error_set, .array_vector => return v,
        }
    }

    // [*]T → *[N]T（xs[0..4].*）：一个数组就是一个格子，里面是原来那几个格子（改得到原来的）；别的转换给 null
    fn array_behind(self: *Interp, v: Val, from: *Type, to: *Type, s: Span) ?Val {
        if (v != .ptr or to.data != .pointer or to.data.pointer.many or to.data.pointer.elem.data != .array)
            return null;
        const a = to.data.pointer.elem.data.array;
        if (from.data != .pointer or !from.data.pointer.many or from.data.pointer.elem != a.elem) return null;
        const at = v.ptr.at ?? return null;
        const n = a.len as usize;
        if (v.ptr.room != no_room and v.ptr.room < n) {
            self.fail(s, fmt.alloc_print(self.a, $"the array has {n} elements, and only {v.ptr.room} are left here"));
            return .undef;
        }
        const one = self.cells(1);
        one[0] = .{ .agg = at[0..n] };
        return .{ .ptr = .{ .at = one.ptr, .len = 1, .room = 1 } };
    }

    // ------------------------------------------------------------ 内建：算得了的照生成时的意思算，碰外部的（指针、地址、trap）报 S028

    fn intrinsic(self: *Interp, x: hir.Intrinsic, rt: *Type, s: Span) Val {
        const vs = self.cells(x.args.len);
        for a, i in x.args, [0..) {
            vs[i] = self.eval(a);
            if (self.stop()) return .undef;
        }
        if (x.op == .join) return self.join(vs[0], vs[1], rt);
        if (x.op == .str_of) return self.str_of(vs[0], x.args[0].ty);
        if (x.op == .int_type) {
            const n = if (vs[1].is_int()) vs[1].num() else return .undef;
            const plus_minus = vs[0] is .bool_ yes and yes;
            if (n < (if (plus_minus) 2 else 1) or n > types.max_int_bits) {
                self.fail(
                    s,
                    fmt.alloc_print(self.a, $"'#Int' makes 1 … {types.max_int_bits} bits (2 for a signed one), not {n}")
                );
                return .undef;
            }
            return .{ .ty = self.w.types.int_t(n as u32, plus_minus, false) };
        }
        if (x.op == .attr_set) return self.attr_set(vs[0], x.args[0].ty, vs[1], s);
        const t0: ?*Type = if (x.args.len == 0) null else x.args[0].ty;
        if (self.vector_intrinsic(x, vs, rt, s)) |v| return v;
        if (rt.data == .vector) { // 逐个分量的（#min、#sqrt、#fma……）：每个分量当标量算一遍
            const vt = rt.data.vector;
            const e0 = if (t0 != null) types.scalar_of(t0) else null;
            return self.lanes(vt.len, |i| => {
                const one = self.cells(vs.len);
                for v, k in vs, [0..) { one[k] = lane(v, i); }
                return self.scalar_intrinsic(x.op, one, e0, vt.elem, s);
            });
        }
        return self.scalar_intrinsic(x.op, vs, t0, rt, s);
    }

    // 向量、矩阵专有的内建：#splat、#shuffle、#select、#reduce_*、#transpose、矩阵乘、#bitmask、整个向量的 #load / #store；
    // 按掩码、按下标读写内存的只在运行时
    fn vector_intrinsic(self: *Interp, x: hir.Intrinsic, v: []Val, rt: *Type, s: Span) ?Val {
        for a, one in x.args, v { // 没给值的（那个函数漏了 return，报过了）：没有分量可取
            if (a.ty.data == .vector and one != .agg) { _ = self.need(false, one, s); return Val.undef; }
        }
        switch (x.op) {
            .splat => return self.lanes(rt.data.vector.len, |_| => self.copy(v[0])),
            .bitmask => { // bool 向量 → 每个分量一位
                var bits: i512 = 0;
                for c, i in v[0].agg, [0..) {
                    if (c == .bool_ and c.bool_) bits |= (1 as i512) << (i as u9);
                }
                return self.int(fit(bits, rt));
            },
            .select => return self.lanes(rt.data.vector.len, |i| => {
                const m = lane(v[0], i);
                if (!self.need(m == .bool_, m, s)) return Val.undef;
                return self.copy(if (m.bool_) lane(v[1], i) else lane(v[2], i));
            }),
            .shuffle => { // {a, [b], 下标}：下标在 a、b 接起来的里面数
                const idx = v[^1];
                const na = v[0].agg.len;
                return self.lanes(rt.data.vector.len, |i| => {
                    const k = idx.agg[i as usize].num() as usize;
                    return self.copy(if (k < na) v[0].agg[k] else v[1].agg[k - na]);
                });
            },
            .transpose => { // 列主序：R×C 的 (r, c) 在 r + c·R，转置后在 c + r·C
                const mt = x.args[0].ty.data.vector;
                const rows = mt.rows;
                const cols = mt.len / rows;
                return self.lanes(
                    rt.data.vector.len,
                    |i| => self.copy(v[0].agg[(i / cols + (i % cols) * rows) as usize])
                );
            },
            .mat_mul => { // 结果的 (r, c) = Σ a(r, k) · b(k, c)；向量在右边当一列、在左边当一行；整数回绕
                const va = x.args[0].ty.data.vector;
                const matrix = va.rows > 0;
                const ar: u64 = if (matrix) va.rows else 1;
                const ak: u64 = if (matrix) va.len / va.rows else va.len;
                const et = va.elem;
                const mul: hir.BinOp = if (et.is_float()) .mul else .mul_wrap;
                const add: hir.BinOp = if (et.is_float()) .add else .add_wrap;
                return self.lanes(rt.data.vector.len, |i| => {
                    const r: u64 = if (matrix) i % ar else 0;
                    const c: u64 = if (matrix) i / ar else i;
                    var sum = self.binop(mul, et, v[0].agg[r as usize], v[1].agg[(c * ak) as usize], s);
                    var k: u64 = 1;
                    while (k < ak and !self.stop()) : (k += 1) {
                        const p = self.binop(
                            mul, et, v[0].agg[(r + k * ar) as usize], v[1].agg[(k + c * ak) as usize], s
                        );
                        sum = self.binop(add, et, sum, p, s);
                    }
                    return sum;
                });
            },
            .reduce_add, .reduce_mul, .reduce_min, .reduce_max, .reduce_and, .reduce_or, .reduce_xor => {
                const et = x.args[0].ty.data.vector.elem;
                const fl = et.is_float();
                var acc = self.copy(v[0].agg[0]);
                for y in v[0].agg[1..] {
                    if (self.stop()) break;
                    switch (x.op) {
                        .reduce_add => acc = self.binop(if (fl) .add else .add_wrap, et, acc, y, s),
                        .reduce_mul => acc = self.binop(if (fl) .mul else .mul_wrap, et, acc, y, s),
                        .reduce_and => acc = self.binop(.band, et, acc, y, s),
                        .reduce_or => acc = self.binop(.bor, et, acc, y, s),
                        .reduce_xor => acc = self.binop(.bxor, et, acc, y, s),
                        else => { // min / max：同 #min / #max（浮点的 NaN 让给另一个）
                            const two = self.cells(2);
                            two[0] = acc;
                            two[1] = y;
                            acc = self.scalar_intrinsic(if (x.op == .reduce_min) .min else .max, two, et, et, s);
                        },
                    }
                }
                return acc;
            },
            .vec_load, .vec_store => {
                const load = x.op == .vec_load;
                if (x.args.len > if (load) 2 else 3) {
                    self.fail(s, "reading and writing a matrix with a stride only happens at run time");
                    return Val.undef;
                }
                const n = (if (load) rt else x.args[1].ty).data.vector.len;
                return self.lanes_at(v[0], n, s, |at| => {
                    if (load) return self.lanes(n, |i| => self.copy(at[i as usize]));
                    for i in [0 .. n as usize) { at[i] = self.copy(lane(v[1], i)); }
                    return Val.void_;
                });
            },
            .masked_load, .masked_store, .gather, .scatter => {
                self.fail(s, "reading and writing memory as vectors only happens at run time");
                return Val.undef;
            },
            else => return null,
        }
    }

    // 按向量读写的那几格：p（切片或者 [*]T）起 n 个元素，够的话交给 f
    fn lanes_at(self: *Interp, p: Val, n: u64, s: Span, f: Fn([*]Val) Val) Val {
        const r = if (p == .slice) p.slice else if (p == .ptr) p.ptr else Ref{};
        const at = r.at ?? {
            _ = self.need(false, p, s);
            return .undef;
        };
        const room = if (p == .slice) r.len else r.room;
        if (room != no_room and room < n) {
            self.fail(s, fmt.alloc_print(self.a, $"a vector of {n} is read or written here, and only {room} are left"));
            return .undef;
        }
        return f(at);
    }

    // 标量的内建：t0 是第一个实参的类型，rt 是结果的类型（向量逐个分量算时是分量的类型）
    fn scalar_intrinsic(self: *Interp, op: hir.Intr, v: []Val, t0: ?*Type, rt: *Type, s: Span) Val {
        switch (op) {
            .bounds => { // 矩阵 m[r, c] 的行、列
                if (!self.ints(v, s)) return .undef;
                if (v[0].num() < 0 or v[0].num() >= v[1].num()) {
                    self.fail(s, "index out of bounds");
                    return .undef;
                }
                return v[0];
            },
            .mul_fix, .div_fix, .mul_fix_sat => { // 定点：向下取整（同生成的 llvm.smul.fix / sdiv.fix）
                if (!self.ints(v, s)) return .undef;
                const t = t0.!;
                const bits = width(t);
                const sg = signed(t);
                if (bits > 250) return self.wide(t, s); // 两倍宽还要放进 512 位
                const a = fit(v[0].num(), t);
                const b = fit(v[1].num(), t);
                const scale: u9 = #trunc(u9, v[2].num());
                var z: i512 = 0;
                if (op == .div_fix) {
                    if (b == 0) {
                        self.fail(s, "division by zero");
                        return .undef;
                    }
                    const num = a << scale;
                    z = num / b; // 向 0 截断，再调成向下取整
                    if (num % b != 0 and ((num < 0) != (b < 0))) z -= 1;
                } else {
                    z = (a * b) >> scale; // 算术右移：向下取整
                }
                const lo = lo_of(bits, sg);
                const hi = hi_of(bits, sg);
                if (op == .mul_fix_sat) return self.int(#max(lo, #min(hi, z)));
                if (z < lo or z > hi) {
                    self.fail(s, "fixed-point overflow");
                    return .undef;
                }
                return self.int(z);
            },
            .checked_add, .checked_sub, .checked_mul => {
                if (!self.ints(v, s)) return .undef;
                const t = t0.!;
                const bits = width(t);
                const sg = signed(t);
                if (too_wide(bits, sg)) return self.wide(t, s);
                const a = fit(v[0].num(), t);
                const b = fit(v[1].num(), t);
                const exact: ?i512 = switch (op) {
                    .checked_add => #checked_add(a, b),
                    .checked_sub => #checked_sub(a, b),
                    else => #checked_mul(a, b),
                };
                if (exact != null) {
                    if (exact >= lo_of(bits, sg) and exact <= hi_of(bits, sg))
                        return self.agg2(.{ .bool_ = true }, self.int(exact));
                }
                return self.agg2(.{ .bool_ = false }, .undef);
            },
            .ctz, .clz, .pop_count => {
                if (!self.ints(v, s)) return .undef;
                const bits = width(t0.!);
                const m = pattern(v[0].num(), bits);
                const n: u32 = switch (op) {
                    .pop_count => #pop_count(m),
                    .ctz => if (m == 0) bits else #ctz(m),
                    else => if (m == 0) bits else (if (bits >= 512) #clz(m) else #clz(m) - (512 - bits)),
                };
                return self.int(n);
            },
            .min, .max => {
                const mn = op == .min;
                if (v[0] == .float and v[1] == .float) {
                    const a = v[0].float;
                    const b = v[1].float;
                    if (a != a) return .{ .float = b };
                    if (b != b) return .{ .float = a };
                    if (a == b) return .{ .float = if ((#bit_cast(i64, a) < 0) == mn) a else b }; // -0 比 +0 小（同 minimumnum）
                    return .{ .float = if ((a < b) == mn) a else b };
                }
                if (!self.ints(v, s)) return .undef;
                const a = fit(v[0].num(), t0.!);
                const b = fit(v[1].num(), t0.!);
                return self.int(if ((a < b) == mn) a else b);
            },
            .abs => {
                if (v[0] == .float) return .{ .float = #abs(v[0].float) }; // -0 也是 +0
                if (!self.ints(v, s)) return .undef;
                const t = t0.!;
                const x = fit(v[0].num(), t);
                if (x >= 0 or x == i512_min) return self.int(x);
                return self.int(fit(-x, t)); // 最小的负数回绕成它自己（同 llvm.abs）
            },
            .powi => { // x ** n：连乘，每步照类型舍入，次序同运行时（llvm/ops.bsl 的 float_pow）
                if (v[0] != .float or !v[1].is_int()) return .undef;
                const k = kind_of(t0.!);
                if (!k.fits_f64()) return self.wide_float(t0.!, s);
                const n = #trunc(i32, v[1].num());
                var left = #abs(n as i64);
                var r: f64 = 1;
                var by = v[0].float;
                while (left != 0) {
                    if (left & 1 != 0) r = types.round_float(k, r * by);
                    left >>= 1;
                    if (left != 0) by = types.round_float(k, by * by);
                }
                return .{ .float = if (n < 0) types.round_float(k, 1 / r) else r };
            },
            .sqrt, .floor, .ceil, .trunc, .round, .round_even, .copy_sign, .fma, .sin, .cos, .tan, .asin, .acos, .atan,
            .exp, .exp2, .log, .log2,
            .log10, .atan2, .pow => {
                for x in v {
                    if (x != .float) return .undef;
                }
                const k = kind_of(t0.!);
                if (!k.fits_f64()
                        and op != .floor
                        and op != .ceil
                        and op != .trunc
                        and op != .round
                        and op != .round_even
                        and op != .copy_sign)
                    return self.wide_float(t0.!, s); // 只有取整是精确的
                return .{ .float = float_fn(op, v, k) };
            },
            .bit_reverse, .byte_swap => {
                if (!self.ints(v, s)) return .undef;
                const bits = width(t0.!);
                const m = pattern(v[0].num(), bits);
                var out: i512 = 0;
                if (op == .bit_reverse) {
                    for i in [0..bits) {
                        if ((m >> (i as u9)) & 1 != 0) out |= (1 as i512) << ((bits - 1 - i) as u9);
                    }
                } else {
                    const n = bits / 8;
                    for i in [0..n) { out |= ((m >> ((i * 8) as u9)) & 0xff) << (((n - 1 - i) * 8) as u9); }
                }
                return self.int(fit(out, t0.!));
            },
            .deposit_bits, .extract_bits => { // 逐位：pdep 把 x 的低位依次放进 mask 的置位处，pext 反过来
                if (!self.ints(v, s)) return .undef;
                const bits = width(t0.!);
                const src = pattern(v[0].num(), bits);
                const mask = pattern(v[1].num(), bits);
                var out: i512 = 0;
                var k: u9 = 0;
                for b in [0..bits) {
                    if ((mask >> (b as u9)) & 1 == 0) continue;
                    if (op == .deposit_bits) {
                        if ((src >> k) & 1 != 0) out |= (1 as i512) << (b as u9);
                    } else if ((src >> (b as u9)) & 1 != 0) {
                        out |= (1 as i512) << k;
                    }
                    k += 1;
                }
                return self.int(fit(out, t0.!));
            },
            .clmul => { // 逐位：a 的第 i 位是 1 就把 b << i 异或进来（只留类型的位宽）
                if (!self.ints(v, s)) return .undef;
                const bits = width(t0.!);
                const a = pattern(v[0].num(), bits);
                const b = pattern(v[1].num(), bits);
                var out: i512 = 0;
                for i in [0..bits) {
                    if ((a >> (i as u9)) & 1 != 0) out ^= pattern(b << (i as u9), bits);
                }
                return self.int(fit(out, t0.!));
            },
            .rotl, .rotr => {
                if (!self.ints(v, s)) return .undef;
                const t = t0.!;
                const bits = width(t);
                if (bits >= 512)
                    return self.int(if (op == .rotl) #rotl(v[0].num(), v[1].num()) else #rotr(v[0].num(), v[1].num()));
                const m = pattern(v[0].num(), bits);
                const k0 = (pattern(v[1].num(), bits) % (bits as i512)) as u32;
                const k = if (op == .rotl) k0 else (bits - k0) % bits; // 右转 k 位 = 左转 bits - k 位
                if (k == 0) return self.int(fit(m, t));
                const low = m & (((1 as i512) << ((bits - k) as u9)) - 1); // 转到高处的那几位
                return self.int(fit((low << (k as u9)) | (m >> ((bits - k) as u9)), t));
            },
            .expect, .unpredictable, .black_box => return v[0], // 提示不改值；编译期没有优化器可以瞒
            .bit_cast => { // 标量之间（整数 ↔ 浮点、整数 ↔ 整数）；结构体这些要按字节排，编译期算不了
                const from = t0.!;
                var raw: i512 = 0;
                if (v[0] == .float) {
                    raw = types.float_bits(v[0].float, kind_of(from)) as i512;
                } else if (v[0].is_int() and (types.int_repr(from) != null or from.is_decimal())) {
                    raw = pattern(v[0].num(), width(from));
                } else {
                    self.fail(
                        s,
                        "this builtin touches the machine (pointers, addresses, traps or a layout in memory), so it only runs at run time"
                    );
                    return .undef;
                }
                if (rt.is_float()) {
                    const f = types.float_from_bits(#trunc(u128, raw), kind_of(rt)) ?? return self.wide_float(rt, s);
                    return .{ .float = f };
                }
                return self.int(fit(raw, rt));
            },
            .panic, .panic_error => {
                const what = if (op == .panic) "it panics: " else "'.!' got error.";
                self.failf(s, fmt.alloc_print(self.a, $"{what}{self.bytes_of(v[0])}"));
                return .undef;
            },
            .eval_quota => {
                if (v[0].is_int() and v[0].num() > self.limit as i512)
                    self.limit = if (v[0].num() > 0xffff_ffff_ffff) 0xffff_ffff_ffff else v[0].num() as u64;
                return .void_;
            },
            .compile_error => { // comptime { … } 里跑到的 #compile_error：报在它那里（S029）
                if (!self.failed and !self.quiet) {
                    self.w.add(.error_, "S029", s, mem.dupe(self.w.a, u8, self.bytes_of(v[0])));
                    self.call_notes();
                }
                self.failed = true;
                return .undef;
            },
            else => {},
        }
        self.fail(
            s,
            "this builtin touches the machine (pointers, addresses, traps or a layout in memory), so it only runs at run time"
        );
        return .undef;
    }

    fn ints(self: *Interp, v: []Val, s: Span) bool {
        for x in v {
            if (!self.need(x.is_int(), x, s)) return false;
        }
        return true;
    }

    // ------------------------------------------------------------ 调用

    fn call(self: *Interp, c: hir.Call, s: Span) Val {
        return self.call_fn(c.callee, c.args, s);
    }

    // 调一个函数：实参是表达式（先求值）；直接调用和通过函数指针调用都走这里
    fn call_fn(self: *Interp, func: *hir.Function, call_args: []*hir.Expr, s: Span) Val {
        func.ct_called = true;
        if (func.is_extern) {
            self.failf(s, fmt.alloc_print(self.a, $"it calls the extern (C) function '{func.display}'"));
            return .undef;
        }
        const args = self.cells(call_args.len);
        for a, i in call_args, [0..) {
            args[i] = self.owned(a);
            if (self.stop()) return .undef;
        }
        return self.call_vals(func, args, s);
    }

    // 实参已经求好值的调用（接口调用、内建的分配函数也走这里）
    // 这一段栈用得差不多了；头一次问时记下从哪里开始
    fn stack_low(self: *Interp) bool {
        var here: u8 = 0;
        const at = #int_from_ptr(&here);
        if (self.stack.top == 0) self.stack.top = at;
        return self.stack.top -| at > self.stack.use;
    }

    fn call_vals(self: *Interp, func: *hir.Function, args: []Val, s: Span) Val {
        func.ct_called = true;
        if (func.is_extern) {
            self.failf(s, fmt.alloc_print(self.a, $"it calls the extern (C) function '{func.display}'"));
            return .undef;
        }
        if (self.mem_builtin(func, args, s)) |r| return r;
        if (!self.hooks.ensure_body(func) or func.body == null) {
            self.failf(
                s,
                fmt.alloc_print(self.a, $"'{func.display}' has no body that can run (it has errors, or it's external)")
            );
            return .undef;
        }
        if (func.has_errors) { // 查函数体时报过错：不跑，也不连带再报
            self.failed = true;
            return .undef;
        }
        if (self.frames.items.len > depth_limit) {
            self.failf(s, fmt.alloc_print(self.a, $"calls nest deeper than {depth_limit} levels (endless recursion?)"));
            return .undef;
        }
        const before = self.steps;
        self.frames.push(self.a, .{ .func, .call = s });
        for p, i in func.params, [0..) {
            if (i < args.len) self.frame().locals.put(self.a, p, &args[i]);
        }
        if (self.stack_low()) { // 在一个新栈上的协程里跑完
            const was = self.stack;
            defer self.stack = was;
            const next = take_stack() ?? {
                self.fail(s, "out of memory for the compile-time call stack");
                self.frames.pop();
                return .undef;
            };
            next.ip = self;
            next.body = func.body;
            next.run.resume();
            give_stack(next);
        } else {
            _ = self.exec_block(func.body);
        }
        const r = self.frame().ret;
        if (self.w.opts.ct_profile) {
            const total = self.steps - before;
            self.w.ct_stats.called(self.w.a, func, total -| self.frame().inner, total);
            const fs = self.frames.items;
            if (fs.len >= 2) fs[^2].inner += total;
        }
        self.frames.pop();
        if (self.failed) return .undef;
        return r;
    }

    // std.core.mem 里按类型的分配函数在编译期是内建：分配器的实现是按字节的，这里的值是格子，所以直接在求值的 arena 上分配格子，
    // 分配器参数只是个占位（接口值照样造得出来）；放掉的格子随求值的 arena 一起放（free / destroy 什么也不做）。不是这些函数给 null
    fn mem_builtin(self: *Interp, func: *hir.Function, args: []Val, s: Span) ?Val {
        if (!func.symbol.starts_with("std.core.mem.")) return null;
        _ = s;
        const name = func.decl.name;
        if (name == "free" or name == "destroy") return .void_;
        // 元素类型从返回类型 !*T / ![]T / ?[*]u8 取（泛型实例里类型参数已经烘进去，不在实参里）
        const ret = if (func.ty) |ft| (if (ft.data == .function) ft.data.function.ret else null) else null;
        if (name == "try_alloc" or name == "try_realloc") { // (a, T, n) / (a, s, n) → ![]T
            if (ret == null or ret.data != .error_union or ret.data.error_union.payload.data != .slice or args.len < 2)
                return null;
            const nv = args[args.len - 1];
            if (!nv.is_int()) return null;
            const elem = ret.data.error_union.payload.data.slice.elem;
            const n = nv.num() as usize;
            const xs = self.cells(n);
            var keep: usize = 0;
            var src: ?[*]Val = null;
            if (name == "try_realloc" and args[1] == .slice) {
                keep = #min(n, args[1].slice.len as usize);
                src = args[1].slice.at;
            }
            for i in [0..n) { xs[i] = if (i < keep and src != null) src[i] else self.undef_of(elem); }
            return self.agg2(.{ .err = null }, .{ .slice = .{ .at = xs.ptr, .len = n as u64, .room = n as u64 } });
        }
        if (name == "try_create") { // (a, T) → !*T
            if (ret == null or ret.data != .error_union or ret.data.error_union.payload.data != .pointer) return null;
            const c = self.cell(self.undef_of(ret.data.error_union.payload.data.pointer.elem));
            return self.agg2(.{ .err = null }, .{ .ptr = .{ .at = c as [*]Val, .len = 0, .room = 1 } });
        }
        if (name == "realloc_bytes") { // (a, old, len, n, elem, align) → ?[*]u8：List / RawList 扩容走这里；一个元素一个格子，elem 和 align 用不着
            if (args.len != 6 or !args[2].is_int() or !args[3].is_int()) return null;
            const len = args[2].num() as usize;
            const n = args[3].num() as usize;
            const xs = self.cells(n);
            const keep = #min(n, len);
            const src: ?[*]Val = if (args[1] == .ptr) args[1].ptr.at
                else if (args[1] == .slice) args[1].slice.at
                else null;
            for i in [0..n) { xs[i] = if (i < keep and src != null) src[i] else .undef; }
            return .{ .ptr = .{ .at = xs.ptr, .len = 0, .room = n as u64 } };
        }
        return null;
    }

    // ------------------------------------------------------------ 语句

    fn exec(self: *Interp, s: *hir.Stmt) Flow {
        if (self.failed or !self.tick(s.span)) return .normal;
        switch (s.data) {
            .expr => |e| {
                _ = self.eval(e);
                return self.take_flow();
            },
            .var_ => |v| {
                const init = if (v.init) |e| self.owned(e) else self.undef_of(v.local.ty);
                if (self.stop()) return self.take_flow();
                self.frame().locals.put(self.a, v.local, self.cell(init));
                return .normal;
            },
            .assign => |a| { // 先定左边在哪、再算右边（同运行时：xs[bump(&i)] = i）
                const p = self.place(a.lhs) ?? return self.take_flow();
                const r = self.owned(a.rhs);
                if (self.stop()) return self.take_flow();
                put(p, r);
                return .normal;
            },
            .compound_assign => |a| {
                const p = self.place(a.lhs) ?? return self.take_flow();
                const was = self.copy(p.*); // 先读左边：x += bump(&x) 加在原来的 x 上（同运行时）
                const r = self.eval(a.rhs);
                if (self.stop()) return self.take_flow();
                const z = self.binop(a.op, a.lhs.ty, was, r, s.span);
                if (self.failed) return .normal;
                put(p, z);
                return .normal;
            },
            .block => |b| return self.exec_block(b),
            .if_ => |i| {
                const c = self.eval(i.cond);
                if (self.stop()) return self.take_flow();
                if (!self.need(c == .bool_, c, s.span)) return .normal;
                if (c.bool_) return self.exec(i.then);
                return if (i.otherwise) |o| self.exec(o) else .normal;
            },
            .while_ => |w| return self.loop(w),
            .break_ => |b| {
                self.target = b.target;
                return .brk;
            },
            .continue_ => |c| {
                self.target = c.target;
                return .cont;
            },
            .return_ => |r| {
                const v = if (r.value) |e| self.owned(e) else Val.void_;
                if (self.stop()) return self.take_flow(); // 值里面又 return 了（x ?? return 0）
                self.frame().ret = v;
                self.frame().failing = switch (r.errors) {
                    .no => false,
                    .yes => true,
                    .when => |x| self.is_true(x),
                };
                return .ret;
            },
            .scope_exit => |d| {
                if (d.failure) |l| self.frame().locals.put(self.a, l, self.cell(self.undef_of(l.ty)));
                self.frame().cleanups.push(self.a, d);
                return .normal;
            },
            .unreachable_ => {
                self.fail(s.span, "it reaches 'unreachable'");
                return .normal;
            },
            .same_len => |x| {
                const a = self.eval(x.a);
                const b = self.eval(x.b);
                if (self.stop()) return self.take_flow();
                if (a.is_int() and b.is_int() and a.num() != b.num())
                    self.fail(s.span, "the sequences of the 'for' have different lengths");
                return .normal;
            },
            .switch_ => |sw| return self.switch_stmt(sw, s.span),
            .err_trace => return .normal,
        }
    }

    fn exec_block(self: *Interp, b: *hir.Block) Flow {
        const mark = self.frame().cleanups.items.len;
        var f: Flow = .normal;
        for s in b.stmts.items {
            f = self.exec(s);
            if (self.failed or f != .normal) break;
        }
        return self.run_cleanups(mark, f);
    }

    fn is_true(self: *Interp, x: *hir.Expr) bool {
        const v = self.eval(x);
        return v == .bool_ and v.bool_;
    }

    fn run_cleanups(self: *Interp, mark: usize, f: Flow) Flow {
        const saved_target = self.target;
        while (self.frame().cleanups.items.len > mark and !self.failed) {
            const d = self.frame().cleanups.pop().!;
            if (d.on_error and (f != .ret or !self.frame().failing)) continue;
            const saved_ret = self.frame().ret;
            _ = self.exec(d.action);
            self.frame().ret = saved_ret;
        }
        const ds = &self.frame().cleanups;
        if (ds.items.len > mark) ds.items = ds.items[0..mark];
        self.target = saved_target;
        return f;
    }

    fn loop(self: *Interp, w: *hir.While) Flow {
        while (true) {
            if (w.cond) |cond| {
                const c = self.eval(cond);
                if (self.stop()) return self.take_flow();
                if (!self.need(c == .bool_, c, cond.span)) return .normal;
                if (!c.bool_) break;
            }
            const f = if (w.body) |body| self.exec(body) else Flow.normal;
            if (self.failed) return .normal;
            if (f == .brk) {
                if (self.target == w) break;
                return f;
            }
            if (f == .cont and self.target != w) return f;
            if (f == .ret) return f;
            if (w.once) break;
            if (w.cont) |cont| {
                const cf = self.exec(cont);
                if (self.failed) return .normal;
                if (cf != .normal) return cf;
            }
            if (!self.tick(self.at)) return .normal;
        }
        return .normal;
    }

    fn switch_stmt(self: *Interp, sw: hir.Switch, s: Span) Flow {
        const v = self.eval(sw.subject);
        if (self.stop()) return self.take_flow();
        const x: i512 = switch (v) {
            .int => |i| fit(i, sw.subject.ty),
            .big => |i| fit(i.*, sw.subject.ty),
            .bool_ => |b| if (b) 1 else 0,
            else => 0,
        };
        for c in sw.cases {
            var hit = false;
            if (v == .err) {
                for n in c.errors { hit = hit or (v.err != null and v.err == n); }
            } else {
                for k in c.values { hit = hit or k == x; }
                for r in c.ranges { hit = hit or (r.lo <= x and x <= r.hi); }
            }
            if (hit) return self.exec(c.body.!);
        }
        if (sw.otherwise) |o| return self.exec(o);
        self.fail(s, "no prong of the switch matches");
        return .normal;
    }

    // ------------------------------------------------------------ 结果做成常量（放进 World 的分配器）

    fn mk(self: *Interp, t: *Type, s: Span, d: hir.ExprData) *hir.Expr {
        const e = mem.create(self.w.a, hir.Expr);
        e.* = .{ .ty = t, .span = s, .data = d };
        return e;
    }

    // 格子 at 是哪个全局常量的（整个，或者它直接的一个字段、一个元素）：结果里的指针就指着原来那个，不另抄一份——
    // 两处拿到的地址是同一个，抹掉类型的（*const anyopaque，函数表）也还是它
    fn home_of(self: *Interp, at: *const Val, s: Span) ?*hir.Expr {
        if (self.homes.get(at)) |g| {
            const t = g.ty ?? return null;
            return if (t.is_untyped()) null else self.mk(t, s, .{ .global = g });
        }
        const here = #int_from_ptr(at);
        for g, c in self.globals {
            if (c.* != .agg or c.agg.len == 0) continue;
            const from = #int_from_ptr(c.agg.ptr);
            if (here < from or here >= from + c.agg.len * #size_of(Val)) continue;
            const i = (here - from) / #size_of(Val);
            const t = g.ty ?? return null;
            const whole = self.mk(t, s, .{ .global = g });
            switch (t.data) {
                .struct_ => |st| if (st.backing == null)
                    return self.mk(st.fields.items[i].ty, s, .{ .field = .{ .base = whole, .index = i as u32 } }),
                .array => |x| return self.mk(x.elem, s, .{ .index = .{
                    .base = whole, .index = self.mk(self.w.types.usize_t(), s, .{ .int = i as i512 }), .checked = false
                } }),
                else => {},
            }
            return null;
        }
        return null;
    }

    fn to_hir(self: *Interp, v: Val, t: *Type, s: Span) ?*hir.Expr {
        if (t.data == .error_) return self.mk(t, s, .undef);
        if (t.data == .closure and v == .agg) {
            self.fail(s, "the result is a closure (an 'Fn' value) that uses variables of the compile-time run");
            return null;
        }
        switch (v) {
            .undef, .void_ => return self.mk(t, s, .undef),
            .int => |i| return self.mk(t, s, .{ .int = fit(i, t) }),
            .big => |i| return self.mk(t, s, .{ .int = fit(i.*, t) }),
            .float => |f| return self.mk(t, s, .{ .float = f }),
            .bool_ => |b| return self.mk(t, s, .{ .bool_ = b }),
            .err => |n| return self.mk(t, s, .{ .error_const = n ?? "" }),
            .ty => |x| return self.mk(self.w.types.meta_t, s, .{ .type_value = x }),
            .func => |f| { // 可选的函数指针（?*const fn）：非空的包一层 opt_wrap
                if (t.data == .optional)
                    return self.mk(t, s, .{ .opt_wrap = self.mk(t.data.optional, s, .{ .fn_ref = f }) });
                return self.mk(t, s, .{ .fn_ref = f });
            },
            .slice => |r| {
                if (t.data == .enum_literal) { // 枚举字面量：编译期里的值是名字的字节
                    const items = if (r.at) |p| p[0 .. r.len as usize] else &.{};
                    const bytes = mem.alloc(self.w.a, u8, items.len);
                    for c, i in items, [0..) { bytes[i] = if (c.is_int()) #trunc(u8, c.num()) else 0; }
                    return self.mk(t, s, .{ .str = bytes });
                }
                if (t.data != .slice) {
                    self.fail(s, "the result has a shape that can't be kept from compile time");
                    return null;
                }
                const items = if (r.at) |p| p[0 .. r.len as usize] else &.{};
                if (types.is_string(t)) {
                    const bytes = mem.alloc(self.w.a, u8, items.len);
                    for c, i in items, [0..) { bytes[i] = if (c.is_int()) #trunc(u8, c.num()) else 0; }
                    const out = self.mk(t, s, .{ .str = bytes });
                    if (r.at) |p| if (self.origins.get(p)) |from| self.w.name_origins.put(self.w.a, out, from);
                    return out;
                }
                // 元素做成常量数组，切片指着它（生成时是一个私有的常量全局）
                const elem = t.data.slice.elem;
                const arr = self.array_of(items, elem, self.w.types.array(elem, items.len), s) ?? return null;
                return self.mk(t, s, .{ .const_slice = arr });
            },
            .ptr => |r| {
                if (t.data == .optional and r.at == null) return self.mk(t, s, .opt_none);
                // 指向单个值的 *const T：值做成只有一个元素的常量数组，指针指着它（生成时是一个私有的常量全局；每个指针各拷一份，
                // 不保持别名，所以只认 *const）；可选的指针包一层 opt_wrap
                const pt = if (t.data == .optional) t.data.optional else t;
                if (r.at != null and pt.data == .pointer and !pt.data.pointer.many and pt.data.pointer.is_const) {
                    const tt = self.w.types;
                    const elem = pt.data.pointer.elem;
                    const erased = elem == tt.anyopaque();
                    if (self.home_of(&r.at[0], s)) |x| if (x.ty == elem or erased) {
                        var p = self.mk(tt.pointer(x.ty, true, false, false), s, .{ .addr_of = x });
                        if (erased) p = self.mk(pt, s, .{ .cast = .{ .kind = .ptr_cast, .value = p } });
                        return if (t.data == .optional) self.mk(t, s, .{ .opt_wrap = p }) else p;
                    };
                    if (erased) { // 不知道原来是什么类型，抄不了
                        self.fail(
                            s,
                            "the result holds the address of a value made at compile time, as a '*const anyopaque': give the value a 'const' of its own and take the address of that"
                        );
                        return null;
                    }
                    const arr = self.array_of(r.at[0..1], elem, tt.array(elem, 1), s) ?? return null;
                    const cs = self.mk(tt.slice(elem, true), s, .{ .const_slice = arr });
                    const sp = self.mk(tt.pointer(elem, true, true, false), s, .{ .cast = .{
                        .kind = .slice_ptr,
                        .value = cs
                    } });
                    const pc = self.mk(pt, s, .{ .cast = .{ .kind = .ptr_cast, .value = sp } });
                    return if (t.data == .optional) self.mk(t, s, .{ .opt_wrap = pc }) else pc;
                }
                self.fail(
                    s, "the result holds a pointer (only a '*const T' to one value can be kept from compile time)"
                );
                return null;
            },
            .agg => |items| switch (t.data) {
                .struct_ => |st| {
                    const fs = mem.alloc(self.w.a, *hir.Expr, #min(st.fields.items.len, items.len));
                    for *f, i in fs, [0..) { f.* = self.to_hir(items[i], st.fields.items[i].ty, s) ?? return null; }
                    return self.mk(t, s, .{ .struct_init = fs });
                },
                .array => |at| return self.array_of(items, at.elem, t, s),
                .vector => |vt| return self.array_of(items, vt.elem, t, s), // 向量、矩阵：一串分量的常量（同 F4{ … } 的字面量）
                .optional => |elem| {
                    if (!(items[0] == .bool_ and items[0].bool_)) return self.mk(t, s, .opt_none);
                    return self.mk(t, s, .{ .opt_wrap = self.to_hir(items[1], elem, s) ?? return null });
                },
                .error_union => |eu| {
                    if (items[0] == .err and items[0].err != null) {
                        return self.mk(t, s, .{ .err_wrap_err = self.mk(
                            self.w.types.any_error(),
                            s,
                            .{ .error_const = items[0].err.! }
                        ) });
                    }
                    if (eu.payload.data == .void_) return self.mk(t, s, .{ .err_wrap_ok = null });
                    return self.mk(t, s, .{ .err_wrap_ok = self.to_hir(items[1], eu.payload, s) ?? return null });
                },
                .union_ => |ut| {
                    const tag = ut.tag.!;
                    for vr, k in ut.variants.items, [0..) {
                        if (items[0].is_int()
                                and fit(
                                    tag.data.enum_.members.items[k].value as i512, tag
                                ) == fit(items[0].num(), tag)) {
                            const p = if (vr.payload.data == .void_) null
                                else (self.to_hir(items[1], vr.payload, s) ?? return null);
                            return self.mk(t, s, .{ .union_init = .{ .variant = k as u32, .payload = p } });
                        }
                    }
                    self.fail(s, "the result has a shape that can't be kept from compile time");
                    return null;
                },
                else => {
                    self.failf(
                        s,
                        fmt.alloc_print(
                            self.a, $"the result has a shape that can't be kept from compile time ({self.tname(t)})"
                        )
                    );
                    return null;
                },
            },
        }
    }

    fn array_of(self: *Interp, items: []Val, elem: *Type, t: *Type, s: Span) ?*hir.Expr {
        const es = mem.alloc(self.w.a, *hir.Expr, items.len);
        for x, i in items, [0..) { es[i] = self.to_hir(x, elem, s) ?? return null; }
        return self.mk(t, s, .{ .array_init = es });
    }
};

// 一段备用的栈：停着的协程，填好 ip、body 叫醒它跑一次。4 MB 的栈现要现还，光系统调用和缺页就占到检查 ORM 的百分之几，留一段接着用
const SpareStack = struct {
    run: co.Coroutine(void),
    ip: ?*Interp = null,
    body: ?*hir.Block = null,

    fn work(self: *SpareStack) void {
        while (true) {
            run_body(self.ip.!, self.body.!);
            co.yield_now() catch return;
        }
    }
};

threadlocal var spare: ?*SpareStack = null; // 协程绑在线程上：每个线程一段

fn take_stack() ?*SpareStack {
    if (spare) |s| {
        spare = null;
        return s;
    }
    const a = mem.c_allocator();
    const s = mem.create(a, SpareStack);
    s.* = .{ .run = co.spawn(.{ .stack_size = new_stack_size }, SpareStack.work, .{s}) catch {
        mem.destroy(a, s);
        return null;
    } };
    return s;
}

fn give_stack(s: *SpareStack) void {
    if (spare == null) spare = s else drop_stack(s); // 套着用了几段的：留一段
}

fn drop_stack(s: *SpareStack) void {
    s.run.deinit();
    mem.destroy(mem.c_allocator(), s);
}

// 这个线程查完了：备用的栈放掉（check_world、update.edit 结束时）
pub fn drop_spare_stack() void {
    if (spare) |s| drop_stack(s);
    spare = null;
}

fn run_body(ip: *Interp, body: *hir.Block) void {
    ip.stack = .{ .use = new_stack_use };
    _ = ip.stack_low(); // 从这里开始数
    _ = ip.exec_block(body);
}

// 可选里的是指针（可以为空的指针：值就是它，空是 null）
fn pointer_like(elem: *const Type) bool {
    return elem.data == .pointer or elem.data == .function;
}

// 向量的第 i 个分量；标量的一边当每个分量都是它
fn lane(v: Val, i: u64) Val {
    return if (v == .agg and i < v.agg.len) v.agg[i as usize] else v;
}

fn bytes_equal(a: Ref, b: Ref) bool {
    if (a.len != b.len) return false;
    for i in [0 .. a.len as usize) {
        const x = a.at.![i];
        const y = b.at.![i];
        if (!x.is_int() or !y.is_int() or x.num() != y.num()) return false;
    }
    return true;
}

// 浮点的数学函数：f32 的按 f32 算（和运行时 libm 的 sinf 一样只差舍入），f16 / bf16 的按 f64 算完舍入（运行时提到 f32 算）
fn float_fn(op: hir.Intr, v: []Val, k: types.FloatKind) f64 {
    const a = v[0].float;
    const b = if (v.len > 1) v[1].float else 0;
    if (k != .f32) return types.round_float(k, float_fn64(op, v, a, b));
    const x = a as f32;
    const y = b as f32;
    const r: f32 = switch (op) {
        .sqrt => #sqrt(x),
        .floor => #floor(x),
        .ceil => #ceil(x),
        .trunc => #trunc(x),
        .round => #round(x),
        .round_even => half_even(x as f64) as f32,
        .copy_sign => with_sign(x as f64, y as f64) as f32,
        .fma => #fma(x, y, v[2].float as f32),
        .sin => #sin(x),
        .cos => #cos(x),
        .tan => #tan(x),
        .asin => #asin(x),
        .acos => #acos(x),
        .atan => #atan(x),
        .exp => #exp(x),
        .exp2 => #exp2(x),
        .log => #log(x),
        .log2 => #log2(x),
        .log10 => #log10(x),
        .atan2 => #atan2(x, y),
        else => #pow(x, y),
    };
    return r as f64;
}

// 一半的取偶数
fn half_even(x: f64) f64 {
    return if (#abs(x - #trunc(x)) == 0.5) 2 * #round(x / 2) else #round(x);
}

fn with_sign(x: f64, s: f64) f64 {
    const top: u64 = 1 << 63;
    return #bit_cast(f64, (#bit_cast(u64, x) & ~top) | (#bit_cast(u64, s) & top));
}

fn float_fn64(op: hir.Intr, v: []Val, a: f64, b: f64) f64 {
    return switch (op) {
        .sqrt => #sqrt(a),
        .floor => #floor(a),
        .ceil => #ceil(a),
        .trunc => #trunc(a),
        .round => #round(a),
        .round_even => half_even(a),
        .copy_sign => with_sign(a, b),
        .fma => #fma(a, b, v[2].float),
        .sin => #sin(a),
        .cos => #cos(a),
        .tan => #tan(a),
        .asin => #asin(a),
        .acos => #acos(a),
        .atan => #atan(a),
        .exp => #exp(a),
        .exp2 => #exp2(a),
        .log => #log(a),
        .log2 => #log2(a),
        .log10 => #log10(a),
        .atan2 => #atan2(a, b),
        else => #pow(a, b),
    };
}

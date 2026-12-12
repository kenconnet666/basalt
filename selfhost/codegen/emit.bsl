//*
HIR → LLVM IR（自举 ④，照 C++ 的 compiler/codegen/emit_ir.cpp 改写，不逐行照搬）。LLVM 经它的 C 接口：llvm.bsl 是 tools/gen_llvm_c.py
照 SDK 的头文件生成的绑定，运行时从库里按名字取函数（同 selfhost/capi.bsl 载 basalt.dll）。

照 clang -O0 的样子生成（docs/llvm.md 第 7 节）：局部变量都在入口块的栈槽里（SROA / mem2reg 收拾），不造聚合类型的值（结构体、数组按地址处理，
切片是两个标量），bool 和不整字节的整数在内存里扩成整字节。basalt 之间的调用约定（compiler.md 第 4 节）：标量直接传；成对的（切片、
标量的 ?T / E!T、接口值、Fn）拆成两个参数；结构体、数组、联合、内存里的 ?T 传调用方拷贝的地址；返回值标量直接返回，成对的返回两个值的
结构体，放在内存里的写进调用方给的 sret。debug 档的检查（溢出、下标、切片、as 装不下、移位）是内联的分支，失败的那路调运行时的 panic。

这个文件：载库、Emitter（类型、常量和全局变量、栈槽和读写、函数）；语句在 stmts.bsl，表达式在 exprs.bsl。
还没移植的写法（C 的调用约定、调试信息、协程、内建、覆盖率……）记进 Emitter.unsupported，生成照常往下走（docs/plan.md 的自举一行）。

    var e = Emitter.init(api, a, &world, module, data_layout, .{});
    defer e.deinit();
    e.emit_unit(0); // 模块 0 的函数和全局变量；用到的别的模块的只声明
*//

import builtin;
import std.core.c;
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, HashMap};
import std.core.io.process;
import ..sema.hir;
import ..sema.types;
import ..sema.checker.{World, Span};
import ..syntax.doc;
import .llvm;
import .stmts;

const Type = types.Type;

pub const Error = error{ not_found, missing_symbol, out_of_memory };

// ---------------------------------------------------------------- 载库

// LLVM 的 C 接口所在的库：Windows 是 libLLVM-<版本>.dll（和 basalt.dll 放在一起）；
// Linux 的工具链里 LLVM 静态链在 libbasalt.so 里，从它取（要它露出 LLVM* 的符号：Linux 那一步）
pub const Llvm = struct {
    lib: c.Library,
    api: llvm.Api,

    // 找库载进来：先 BASALT_LIB 指的库旁边的，再这个程序旁边的，最后按名字找（同 capi.bsl 找 basalt.dll）；缺函数是 missing_symbol
    pub fn open(a: mem.Allocator) Error!Llvm {
        const name = lib_name(a) catch return error.out_of_memory;
        defer mem.free(a, name);
        const near = process.env_var(a, "BASALT_LIB") catch return error.out_of_memory;
        defer if (near) |p| mem.free(a, p);
        const self = process.exe_path(a) catch return error.out_of_memory;
        defer if (self) |p| mem.free(a, p);
        var lib: ?c.Library = null;
        const bases = [_]?[]u8{ near, self };
        for (bases) |base| {
            const bp = base orelse continue;
            if (lib != null) break;
            const path = sibling(a, bp, name) catch return error.out_of_memory;
            defer mem.free(a, path);
            lib = c.Library.open(path) catch null;
        }
        if (lib == null) lib = c.Library.open(name) catch return error.not_found;
        var l = lib.?;
        const api = llvm.Api.load(&l) orelse {
            l.deinit();
            return error.missing_symbol;
        };
        return .{ .lib = l, .api };
    }

    pub fn deinit(self: *Llvm) void {
        self.lib.deinit();
    }
};

fn lib_name(a: mem.Allocator) mem.Error![]u8 {
    if (builtin.os == .windows) return fmt.alloc_print(a, $"libLLVM-{llvm.version_major}.dll");
    return mem.dupe(a, u8, "libbasalt.so");
}

// path 所在的目录里的 name
fn sibling(a: mem.Allocator, path: []const u8, name: []const u8) mem.Error![]u8 {
    var cut: usize = 0;
    for (path, 0..) |ch, i| {
        if (ch == '/' or ch == '\\') cut = i + 1;
    }
    return fmt.alloc_print(a, $"{path[0..cut]}{name}");
}

// ---------------------------------------------------------------- Emitter

// 值的类别：标量（一个 IR 值）、成对（两个：切片的指针 + 长度、标量 ?T 的值 + 有没有）、放在内存里的（结构体、数组、联合……）
pub const Cat = enum { none, scalar, pair, aggregate };

// 一个值：标量是 a；成对的是 a、b；放在内存里的是 a = 地址
pub const Val = struct { a: ?*llvm.Value = null, b: ?*llvm.Value = null };

// 成对的值的一半：内存里的类型、值的类型（bool 在内存里是 i8、不整字节的整数扩到整字节）
pub const Part = struct { mem: *llvm.Type, val: *llvm.Type, sext: bool = false, is_bool: bool = false };

pub const FnInfo = struct {
    func: *llvm.Value,
    ty: *llvm.Type,
    sret: bool,
    first: []u32, // 每个参数占的第一个 IR 参数
};

// break / continue 跳到哪：按 HIR 的 While 找；depth 是进循环时的作用域层数（跳出时跑它里面登记的 defer）
pub const Loop = struct { w: *hir.While, brk: *llvm.BasicBlock, cont: *llvm.BasicBlock, depth: usize };

pub const Options = struct {
    checks: bool = true, // debug 档的检查（溢出、下标、切片、as 装不下、移位、走到 unreachable）
    all_external: bool = false, // 定义的都外部可见（测试里 LLJIT 按名字取函数；热重载）
};

pub const Emitter = struct {
    api: *const llvm.Api,
    a: mem.Allocator,
    w: *World,
    ctx: *llvm.Context,
    m: *llvm.Module,
    b: *llvm.Builder,
    dl: *llvm.TargetData,
    opts: Options,
    names: mem.Arena, // 交给 LLVM 的以 0 结尾的名字、FnInfo.first 这些跟着 Emitter 走的
    fns: HashMap(*hir.Function, FnInfo) = .{},
    named: HashMap(*Type, *llvm.Type) = .{}, // 结构体、联合的命名类型
    slots: HashMap(*Type, []u32) = .{}, // 有 @align 的结构体：字段 → IR 里的元素下标
    globals: HashMap(*hir.Global, *llvm.Value) = .{},
    strings: HashMap([]const u8, *llvm.Value) = .{},
    const_arrays: HashMap(*hir.Expr, *llvm.Value) = .{}, // 编译期算出来的切片的元素（同一个节点一份）
    error_codes: HashMap([]const u8, u16) = .{},
    lines: HashMap(u32, doc.Lines) = .{}, // 每个模块的行表（panic 的行号）
    low_align: HashMap(*llvm.Value, u32) = .{}, // 实际的对齐比类型小的地址（@layout(.packed) 的字段）：读写按它
    unsupported: List([]const u8) = .{}, // 碰到的还没移植的写法
    // 正在生成的函数
    unit: u32 = 0, // 在生成哪个模块：别的模块的函数、全局变量只声明
    func: ?*llvm.Value = null,
    cur: ?*hir.Function = null,
    sret: ?*llvm.Value = null, // 放在内存里的返回值写到这里
    alloca_point: ?*llvm.Value = null, // 栈槽都插在它前面，生成完删掉
    locals: HashMap(*hir.Local, *llvm.Value) = .{},
    loops: List(Loop) = .{},
    defers: List(*hir.Stmt) = .{}, // 登记了的 defer（按作用域排；scopes 是每层作用域的第一个）
    scopes: List(usize) = .{},
    cur_err: ?*llvm.Value = null, // errdefer |e| 的 e
    last_call: ?*llvm.Value = null, // 刚生成的调用（return #tail 要给它标 musttail）
    materializing: ?*hir.Expr = null, // place() 正把哪个不是位置的值算进临时的（查互相递归）

    pub fn init(api: *const llvm.Api, a: mem.Allocator, w: *World, m: *llvm.Module, dl: *llvm.TargetData, opts: Options) Emitter {
        const ctx = api.get_module_context(m);
        var e = Emitter{ .api, .a, .w, .ctx, .m, .b = api.create_builder_in_context(ctx), .dl, .opts, .names = mem.Arena.init(a) };
        e.number_errors();
        return e;
    }

    pub fn deinit(self: *Emitter) void {
        self.api.dispose_builder(self.b);
        self.fns.deinit(self.a);
        self.named.deinit(self.a);
        self.slots.deinit(self.a);
        self.globals.deinit(self.a);
        self.strings.deinit(self.a);
        self.const_arrays.deinit(self.a);
        self.error_codes.deinit(self.a);
        self.lines.deinit(self.a);
        self.low_align.deinit(self.a);
        self.unsupported.deinit(self.a);
        self.locals.deinit(self.a);
        self.loops.deinit(self.a);
        self.defers.deinit(self.a);
        self.scopes.deinit(self.a);
        self.names.deinit();
    }

    // 模块 unit 的函数（有体的、跑的时候用得到的）和全局变量；@target 的多版本函数生成分派
    pub fn emit_unit(self: *Emitter, unit: u32) void {
        self.unit = unit;
        for (self.w.globals.items) |g| {
            if (g.unit == unit and g.ty != null) _ = self.global(g);
        }
        for (self.w.functions.items) |f| {
            if (f.unit != unit) continue;
            if (f.versions.items.len != 0) {
                self.todo("@target 的多版本分派");
                continue;
            }
            if (f.body == null or f.comptime_only or f.body_pending) continue; // body_pending 还在：只在编译期求值时查过、跑的时候没人用
            self.define(f);
        }
    }

    // 还没移植的写法：记下来（生成照常往下走，产物不能用）
    pub fn todo(self: *Emitter, what: []const u8) void {
        if (!self.unsupported.items.contains(what)) self.unsupported.push(self.a, what).!;
    }

    // 以 0 结尾的一份（交给 LLVM 的名字）
    pub fn z(self: *Emitter, s: []const u8) [*:0]const u8 {
        return c.dupe_z(self.names.allocator(), s).!.ptr;
    }

    // 错误的编号：整个程序用到的名字排好序从 1 起（同 C++ 的 Program::error_code；0 是没错）
    fn number_errors(self: *Emitter) void {
        var names: List([]const u8) = .{};
        defer names.deinit(self.a);
        var it = self.w.error_names.iter();
        while (it.next()) |n| names.push(self.a, n).!;
        names.items.sort_by(less_name);
        for (names.items, 0..) |n, i| self.error_codes.put(self.a, n, (i + 1) as u16).!;
    }

    pub fn error_code(self: *Emitter, name: []const u8) u16 {
        return self.error_codes.get(name) orelse 0;
    }

    // ------------------------------------------------------------ 类型

    pub fn cat(self: *Emitter, t: *Type) Cat {
        return switch (t.data) {
            .void_, .noreturn, .error_ => .none,
            .slice, .interface_, .closure => .pair, // 接口值：（上下文, 函数表）；Fn：（函数, 上下文）
            .optional => |e| if (e.data == .pointer) .scalar else if (self.cat(e) == .scalar) .pair else .aggregate, // ?*T 是可以为空的指针
            .error_union => |u| if (u.payload.data == .void_) .scalar else if (self.cat(u.payload) == .scalar) .pair else .aggregate, // !void 就是错误编号
            .struct_ => |s| if (s.backing != null) .scalar else .aggregate, // packed struct：就是它底下的整数
            .array, .union_ => .aggregate,
            else => .scalar,
        };
    }

    pub fn ptr_t(self: *Emitter) *llvm.Type {
        return self.api.pointer_type_in_context(self.ctx, 0);
    }

    pub fn usize_t(self: *Emitter) *llvm.Type {
        return self.api.int64_type_in_context(self.ctx);
    }

    pub fn int_t(self: *Emitter, bits: u32) *llvm.Type {
        return self.api.int_type_in_context(self.ctx, bits);
    }

    pub fn void_t(self: *Emitter) *llvm.Type {
        return self.api.void_type_in_context(self.ctx);
    }

    // 常量的整数表示：整数、枚举的标签、packed struct 底下的整数
    pub fn const_repr(t: *Type) types.IntInfo {
        return switch (t.data) {
            .struct_ => |s| s.backing.?.data.int,
            else => types.int_repr(t).?.data.int,
        };
    }

    // 值的类型（标量）：iN、i1、float、ptr
    pub fn value_type(self: *Emitter, t: *Type) *llvm.Type {
        return switch (t.data) {
            .bool_ => self.int_t(1),
            .int, .enum_ => self.int_t(types.int_repr(t).?.data.int.bits),
            .float => |bits| if (bits == 32) self.api.float_type_in_context(self.ctx) else self.api.double_type_in_context(self.ctx),
            .pointer => self.ptr_t(),
            .optional => |e| if (e.data == .pointer) self.ptr_t() else self.mem_type(t),
            .struct_ => |s| if (s.backing) |bt| self.value_type(bt) else self.mem_type(t),
            .vector => |v| self.api.vector_type(self.value_type(v.elem), v.len), // 矩阵也是 <R*C x T>
            else => self.mem_type(t),
        };
    }

    // 内存里的类型：bool 是 i8，u3 这种扩成整字节（同 clang 的 _BitInt）
    pub fn mem_type(self: *Emitter, t: *Type) *llvm.Type {
        return switch (t.data) {
            .bool_ => self.int_t(8),
            .int, .enum_ => self.int_t((types.int_repr(t).?.data.int.bits + 7) / 8 * 8),
            .float, .pointer => self.value_type(t),
            .slice, .interface_, .closure => self.pair_mem_t(t),
            .array => |r| self.api.array_type2(self.mem_type(r.elem), r.len),
            // 向量是 <N x T>（bool 在内存里是 <N x i8>）；矩阵在内存里是按列主序的数组（同 clang 的 matrix_type）
            .vector => |v| if (v.rows > 0) self.api.array_type2(self.mem_type(v.elem), v.len) else self.api.vector_type(self.mem_type(v.elem), v.len),
            .struct_ => |s| if (s.backing) |bt| self.mem_type(bt) else self.struct_type(t),
            .union_ => self.union_type(t),
            .optional => |e| if (e.data == .pointer) self.ptr_t() else self.pair2(self.mem_type(e), self.int_t(8)), // { T, 有没有 }
            .error_set => self.int_t(16),
            .error_union => |u| if (u.payload.data == .void_) self.int_t(16) else self.pair2(self.mem_type(u.payload), self.int_t(16)), // { T, 错误编号 }
            else => self.int_t(8),
        };
    }

    pub fn pair2(self: *Emitter, x: *llvm.Type, y: *llvm.Type) *llvm.Type {
        var xs = [_]?*llvm.Type{ x, y };
        return self.api.struct_type_in_context(self.ctx, &xs, 2, 0);
    }

    // 切片是（指针, 长度），标量的 ?T 是（值, 有没有），标量的 E!T 是（值, 错误编号），接口值和 Fn 是两个指针
    pub fn pair_parts(self: *Emitter, t: *Type) [2]Part {
        const p = self.ptr_t();
        return switch (t.data) {
            .slice => .{ .{ .mem = p, .val = p }, .{ .mem = self.usize_t(), .val = self.usize_t() } },
            .interface_, .closure => .{ .{ .mem = p, .val = p }, .{ .mem = p, .val = p } },
            .error_union => |u| .{ self.part_of(u.payload), .{ .mem = self.int_t(16), .val = self.int_t(16) } },
            else => .{ self.part_of(t.data.optional), self.has_part() },
        };
    }

    // ?T 里的“有没有”：内存里 i8、值是 i1
    pub fn has_part(self: *Emitter) Part {
        return .{ .mem = self.int_t(8), .val = self.int_t(1), .is_bool = true };
    }

    fn part_of(self: *Emitter, t: *Type) Part {
        const it = types.int_repr(t);
        return .{ .mem = self.mem_type(t), .val = self.value_type(t), .sext = it != null and it.?.data.int.is_signed, .is_bool = t.data == .bool_ };
    }

    pub fn pair_mem_t(self: *Emitter, t: *Type) *llvm.Type {
        const ps = self.pair_parts(t);
        return self.pair2(ps[0].mem, ps[1].mem);
    }

    // 成对的值作为返回值：两个值放寄存器返回
    pub fn pair_val_t(self: *Emitter, t: *Type) *llvm.Type {
        const ps = self.pair_parts(t);
        return self.pair2(ps[0].val, ps[1].val);
    }

    // 结构体：字段照声明的顺序。@align：在要对齐的字段前面（类型上的写在最前面）放一个零长的 [0 x <n x i8>]——大小是 0、对齐是 n，
    // LLVM 自己的布局（字段的偏移、整体的对齐和大小）就和 types.bsl 算的一样；字段在 IR 里的下标跟着挪（field_slot）
    pub fn struct_type(self: *Emitter, t: *Type) *llvm.Type {
        if (self.named.get(t)) |s| return s;
        const st = t.data.struct_;
        const s = self.api.struct_create_named(self.ctx, self.z(st.named.name));
        self.named.put(self.a, t, s).!;
        if (st.gpu != 0) self.todo("@layout 的 GPU 布局");
        var fields: List(?*llvm.Type) = .{};
        defer fields.deinit(self.a);
        var slots: List(u32) = .{};
        defer slots.deinit(self.a);
        if (st.align > 1) fields.push(self.a, self.aligner(st.align)).!;
        for (st.fields.items) |f| {
            if (f.align > 1) fields.push(self.a, self.aligner(f.align)).!;
            slots.push(self.a, fields.items.len as u32).!;
            // void 的字段不占地方（按编译档选成 void 的字段：std.core.sync 的锁 release 档里的持有者）
            fields.push(self.a, if (f.ty.data == .void_) self.pair0() else self.mem_type(f.ty)).!;
        }
        if (fields.items.len != st.fields.items.len) self.slots.put(self.a, t, mem.dupe(self.names.allocator(), u32, slots.items).!).!;
        self.api.struct_set_body(s, fields.items.ptr, fields.items.len as u32, if (st.byte_packed) 1 else 0); // @layout(.packed)：按字节紧排
        return s;
    }

    fn pair0(self: *Emitter) *llvm.Type {
        return self.api.struct_type_in_context(self.ctx, null, 0, 0);
    }

    // 大小是 0、对齐是 n 的元素
    fn aligner(self: *Emitter, n: u32) *llvm.Type {
        return self.api.array_type2(self.api.vector_type(self.int_t(8), n), 0);
    }

    // 结构体 t 的第 i 个字段在 IR 里是第几个元素
    pub fn field_slot(self: *Emitter, t: *Type, i: usize) u32 {
        if (self.slots.get(t)) |s| return s[i];
        return i as u32;
    }

    // 联合：{ 标签, 载荷 }。载荷放对齐要求最高的那个变体的类型（一样高的取大的），再补到最大的载荷那么大（同 clang 放 C 的 union）；
    // 读写载荷都是在第 1 个元素的地址上按变体自己的类型读写
    pub fn union_type(self: *Emitter, t: *Type) *llvm.Type {
        if (self.named.get(t)) |s| return s;
        const ut = t.data.union_;
        const s = self.api.struct_create_named(self.ctx, self.z(ut.named.name));
        self.named.put(self.a, t, s).!;
        var best: ?*llvm.Type = null;
        var max_size: u64 = 0;
        for (ut.variants.items) |v| {
            if (v.payload.data == .void_ or v.payload.data == .error_) continue;
            const pt = self.mem_type(v.payload);
            const sz = self.alloc_size(pt);
            max_size = #max(max_size, sz);
            if (best) |bt| {
                const al = self.api.abi_alignment_of_type(self.dl, pt);
                const bal = self.api.abi_alignment_of_type(self.dl, bt);
                if (al > bal or (al == bal and sz > self.alloc_size(bt))) best = pt;
            } else {
                best = pt;
            }
        }
        var body: List(?*llvm.Type) = .{};
        defer body.deinit(self.a);
        body.push(self.a, self.mem_type(ut.tag.?)).!;
        if (best) |bt| {
            body.push(self.a, bt).!;
            const extra = max_size - self.alloc_size(bt);
            if (extra != 0) body.push(self.a, self.api.array_type2(self.int_t(8), extra)).!;
        }
        self.api.struct_set_body(s, body.items.ptr, body.items.len as u32, 0);
        return s;
    }

    pub fn alloc_size(self: *Emitter, t: *llvm.Type) u64 {
        return self.api.abi_size_of_type(self.dl, t);
    }

    pub fn size_of(self: *Emitter, t: *Type) u64 {
        return self.alloc_size(self.mem_type(t));
    }

    pub fn align_of(self: *Emitter, t: *Type) u32 {
        return self.api.abi_alignment_of_type(self.dl, self.mem_type(t));
    }

    // ------------------------------------------------------------ 常量

    // 整数常量：v 截到 ty 的位宽（宽的拆成 64 位的字，512 位以上按符号补）
    pub fn int_const(self: *Emitter, ty: *llvm.Type, v: i512) *llvm.Value {
        const bits = self.api.get_int_type_width(ty);
        if (bits <= 64) return self.api.const_int(ty, #trunc(u64, v), 0);
        const n = (bits + 63) / 64;
        const words = mem.alloc(self.names.allocator(), u64, n).!;
        for (words, 0..) |*w, k| w.* = if (k < 8) #trunc(u64, v >> ((64 * k) as u9)) else if (v < 0) ~(0 as u64) else 0;
        return self.api.const_int_of_arbitrary_precision(ty, n, words.ptr);
    }

    pub fn i64_const(self: *Emitter, v: u64) *llvm.Value {
        return self.api.const_int(self.usize_t(), v, 0);
    }

    pub fn i32_const(self: *Emitter, v: u32) *llvm.Value {
        return self.api.const_int(self.int_t(32), v, 0);
    }

    pub fn bool_const(self: *Emitter, v: bool) *llvm.Value {
        return self.api.const_int(self.int_t(1), if (v) 1 else 0, 0);
    }

    pub fn null_ptr(self: *Emitter) *llvm.Value {
        return self.api.const_pointer_null(self.ptr_t());
    }

    // 整数 / 枚举 / packed struct 的常量在内存里的样子（扩到整字节；v 是类型的位宽里的值，截断就是按符号扩）
    pub fn mem_int(self: *Emitter, t: *Type, v: i512) *llvm.Value {
        return self.int_const(self.mem_type(t), v);
    }

    // 字符串字面量：末尾带 0 的私有常量（给 C 也能用），一样的只放一份
    pub fn string_global(self: *Emitter, s: []const u8) *llvm.Value {
        if (self.strings.get(s)) |g| return g;
        const init = self.api.const_string_in_context2(self.ctx, s.ptr, s.len, 0);
        const g = self.private_const(init, ".str", 1);
        self.strings.put(self.a, s, g).!;
        return g;
    }

    fn private_const(self: *Emitter, init: *llvm.Value, name: [*:0]const u8, align: u32) *llvm.Value {
        const g = self.api.add_global(self.m, self.api.type_of(init), name);
        self.api.set_initializer(g, init);
        self.api.set_global_constant(g, 1);
        self.api.set_linkage(g, .private);
        self.api.set_unnamed_address(g, .global);
        self.api.set_alignment(g, align);
        return g;
    }

    // 编译期算出来的切片的元素：一个私有的常量全局（同一个节点只生成一份）
    pub fn const_array(self: *Emitter, cs: *hir.Expr) *llvm.Value {
        if (self.const_arrays.get(cs)) |g| return g;
        const g = self.private_const(self.constant(cs, cs.ty), "slice", self.align_of(cs.ty));
        self.const_arrays.put(self.a, cs, g).!;
        return g;
    }

    fn const_struct(self: *Emitter, xs: []?*llvm.Value) *llvm.Value {
        return self.api.const_struct_in_context(self.ctx, xs.ptr, xs.len as u32, 0);
    }

    // 编译期常量 → 内存里的样子（全局变量的初值）
    pub fn constant(self: *Emitter, e: *hir.Expr, t: *Type) *llvm.Value {
        switch (e.data) {
            .int => |v| return self.mem_int(t, v),
            .float => |v| return self.api.const_real(self.mem_type(t), v),
            .bool_ => |v| return self.api.const_int(self.int_t(8), if (v) 1 else 0, 0),
            .str => |s| {
                var xs = [_]?*llvm.Value{ self.string_global(s), self.i64_const(s.len) };
                return self.const_struct(&xs);
            },
            .const_slice => |arr| {
                var xs = [_]?*llvm.Value{ self.const_array(arr), self.i64_const(arr.ty.data.array.len) };
                return self.const_struct(&xs);
            },
            .error_const => |name| return self.api.const_int(self.int_t(16), self.error_code(name), 0),
            .opt_wrap => |x| {
                const inner = self.constant(x, t.data.optional);
                if (t.data.optional.data == .pointer) return inner;
                var xs = [_]?*llvm.Value{ inner, self.api.const_int(self.int_t(8), 1, 0) };
                return self.const_struct(&xs);
            },
            .fn_ref => |f| {
                if (fn_ptr_type(e.ty)) self.todo("全局变量里的 *fn（按 C 约定的转接函数）");
                return self.declare(f).func;
            },
            .cast => |x| {
                if (x.kind == .slice_ptr and x.value.data == .str) return self.string_global(x.value.data.str); // "…" 当 [*:0]const u8：字面量的地址
                return self.constant(x.value, t);
            },
            .struct_init => |fields| {
                const lt = self.struct_type(t);
                const n = self.api.count_struct_element_types(lt);
                const elems = mem.alloc(self.names.allocator(), ?*llvm.Value, n).!;
                for (elems) |*x| x.* = null;
                for (fields, 0..) |x, i| elems[self.field_slot(t, i)] = self.constant(x, t.data.struct_.fields.items[i].ty);
                for (elems, 0..) |*x, j| {
                    if (x.* == null) x.* = self.api.const_null(self.api.struct_get_type_at_index(lt, j as u32)); // @align 的对齐元素
                }
                return self.api.const_named_struct(lt, elems.ptr, n);
            },
            .array_init => |xs| {
                const et = switch (t.data) {
                    .vector => |v| v.elem,
                    else => t.data.array.elem,
                };
                const elems = mem.alloc(self.names.allocator(), ?*llvm.Value, xs.len).!;
                for (xs, 0..) |x, i| elems[i] = self.constant(x, et);
                if (t.data == .vector and t.data.vector.rows == 0) return self.api.const_vector(elems.ptr, xs.len as u32);
                return self.api.const_array2(self.mem_type(et), elems.ptr, xs.len);
            },
            .union_init => {
                self.todo("含联合的常量");
                return self.api.const_null(self.mem_type(t));
            },
            else => return self.api.const_null(self.mem_type(t)), // undefined、opt_none：全 0
        }
    }

    // ------------------------------------------------------------ 全局变量

    pub fn global(self: *Emitter, g: *hir.Global) *llvm.Value {
        if (self.globals.get(g)) |gv| return gv;
        const t = g.ty.?;
        const al = #max(self.align_of(t), g.align); // @align(64)
        var gv: *llvm.Value = undefined;
        if (g.unit != self.unit or g.is_extern) { // 别的模块的、C 里定义的：只声明
            gv = self.api.add_global(self.m, self.mem_type(t), self.z(g.symbol));
            self.api.set_global_constant(gv, if (g.is_mut) 0 else 1);
        } else {
            if (contains_union(t)) self.todo("含联合的全局变量");
            const init = if (g.init) |x| self.constant(x, t) else self.api.const_null(self.mem_type(t));
            gv = self.api.add_global(self.m, self.api.type_of(init), self.z(g.symbol));
            self.api.set_initializer(gv, init);
            self.api.set_global_constant(gv, if (g.is_mut) 0 else 1);
            if (!g.is_export and !self.opts.all_external) self.api.set_linkage(gv, .internal);
            if (g.section.len != 0) self.api.set_section(gv, self.z(g.section));
        }
        self.api.set_alignment(gv, al);
        if (g.is_threadlocal) self.api.set_thread_local(gv, 1);
        self.globals.put(self.a, g, gv).!;
        return gv;
    }

    // ------------------------------------------------------------ 栈槽、读写

    pub fn new_slot(self: *Emitter, t: *Type, name: []const u8) *llvm.Value {
        const here = self.api.get_insert_block(self.b);
        self.api.position_builder_before(self.b, self.alloca_point.?);
        const slot = self.api.build_alloca(self.b, self.mem_type(t), self.z(name));
        self.api.set_alignment(slot, self.align_of(t));
        if (here) |bb| self.api.position_builder_at_end(self.b, bb);
        return slot;
    }

    // 在 addr 上按 t 读写的对齐：类型自己的，地址实际的对齐更小时取它
    pub fn align_at(self: *Emitter, addr: *llvm.Value, t: *Type) u32 {
        const al = self.align_of(t);
        if (self.low_align.get(addr)) |low| return #min(low, al);
        return al;
    }

    // 结构体 base 的第 i 个字段的地址；@layout(.packed) 的字段只按 1 字节对齐（记下），base 本身没对齐的也传下去
    pub fn field_addr(self: *Emitter, t: *Type, base: *llvm.Value, i: usize) *llvm.Value {
        const p = self.api.build_struct_gep2(self.b, self.struct_type(t), base, self.field_slot(t, i), "");
        var low: ?u32 = if (t.data.struct_.byte_packed) 1 else null;
        if (self.low_align.get(base)) |bl| low = if (low) |x| #min(x, bl) else bl;
        if (low) |x| self.low_align.put(self.a, p, x).!;
        return p;
    }

    pub fn load_part(self: *Emitter, addr: *llvm.Value, p: Part) *llvm.Value {
        const l = self.api.build_load2(self.b, p.mem, addr, "");
        self.api.set_alignment(l, self.api.abi_alignment_of_type(self.dl, p.mem));
        if (p.mem == p.val) return l;
        return self.api.build_trunc(self.b, l, p.val, "");
    }

    pub fn store_part(self: *Emitter, addr: *llvm.Value, p: Part, x0: *llvm.Value) void {
        var x = x0;
        if (self.api.type_of(x) != p.mem) x = if (p.sext) self.api.build_s_ext(self.b, x, p.mem, "") else self.api.build_z_ext(self.b, x, p.mem, "");
        const s = self.api.build_store(self.b, x, addr);
        self.api.set_alignment(s, self.api.abi_alignment_of_type(self.dl, p.mem));
    }

    pub fn load(self: *Emitter, addr: *llvm.Value, t: *Type) Val {
        switch (self.cat(t)) {
            .scalar => {
                if (t.data == .vector) self.todo("向量的读写");
                const mt = self.mem_type(t);
                const vt = self.value_type(t);
                const l = self.api.build_load2(self.b, mt, addr, "");
                self.api.set_alignment(l, self.align_at(addr, t));
                if (mt == vt) return .{ .a = l };
                return .{ .a = self.api.build_trunc(self.b, l, vt, "") };
            },
            .pair => {
                const ps = self.pair_parts(t);
                const st = self.pair_mem_t(t);
                const x = self.load_part(self.api.build_struct_gep2(self.b, st, addr, 0, ""), ps[0]);
                return .{ .a = x, .b = self.load_part(self.api.build_struct_gep2(self.b, st, addr, 1, ""), ps[1]) };
            },
            .aggregate => return .{ .a = addr },
            .none => return .{},
        }
    }

    pub fn store(self: *Emitter, addr: *llvm.Value, t: *Type, v: Val) void {
        switch (self.cat(t)) {
            .scalar => {
                if (t.data == .vector) self.todo("向量的读写");
                const mt = self.mem_type(t);
                var x = v.a.?;
                if (self.api.type_of(x) != mt) {
                    const it = types.int_repr(t);
                    x = if (it != null and it.?.data.int.is_signed) self.api.build_s_ext(self.b, x, mt, "") else self.api.build_z_ext(self.b, x, mt, "");
                }
                const s = self.api.build_store(self.b, x, addr);
                self.api.set_alignment(s, self.align_at(addr, t));
            },
            .pair => {
                const ps = self.pair_parts(t);
                const st = self.pair_mem_t(t);
                self.store_part(self.api.build_struct_gep2(self.b, st, addr, 0, ""), ps[0], v.a.?);
                self.store_part(self.api.build_struct_gep2(self.b, st, addr, 1, ""), ps[1], v.b.?);
            },
            .aggregate => {
                if (v.a.? != addr) self.copy(addr, v.a.?, t);
            },
            .none => {},
        }
    }

    pub fn copy(self: *Emitter, dst: *llvm.Value, src: *llvm.Value, t: *Type) void {
        _ = self.api.build_mem_cpy(self.b, dst, self.align_at(dst, t), src, self.align_at(src, t), self.i64_const(self.size_of(t)));
    }

    pub fn fill(self: *Emitter, dst: *llvm.Value, byte: u8, t: *Type) void {
        _ = self.api.build_mem_set(self.b, dst, self.api.const_int(self.int_t(8), byte, 0), self.i64_const(self.size_of(t)), self.align_of(t));
    }

    pub fn terminated(self: *Emitter) bool {
        const bb = self.api.get_insert_block(self.b) orelse return true;
        return self.api.get_basic_block_terminator(bb) != null;
    }

    pub fn new_block(self: *Emitter, name: [*:0]const u8) *llvm.BasicBlock {
        return self.api.append_basic_block_in_context(self.ctx, self.func.?, name);
    }

    pub fn at_end(self: *Emitter, bb: *llvm.BasicBlock) void {
        self.api.position_builder_at_end(self.b, bb);
    }

    pub fn br(self: *Emitter, to: *llvm.BasicBlock) void {
        _ = self.api.build_br(self.b, to);
    }

    pub fn cond_br(self: *Emitter, cond: *llvm.Value, yes: *llvm.BasicBlock, no: *llvm.BasicBlock) void {
        _ = self.api.build_cond_br(self.b, cond, yes, no);
    }

    // 走不到的代码（return / break 后面）：开一个没有前驱的块接着生成，LLVM 会删掉
    pub fn dead_block(self: *Emitter) void {
        self.at_end(self.new_block("dead"));
    }

    pub fn phi(self: *Emitter, t: *llvm.Type, xs: []const ?*llvm.Value, from: []const ?*llvm.BasicBlock) *llvm.Value {
        const p = self.api.build_phi(self.b, t, "");
        self.api.add_incoming(p, #const_cast(xs.ptr), #const_cast(from.ptr), xs.len as u32);
        return p;
    }

    // ------------------------------------------------------------ LLVM 的内建、运行时、检查

    // 调 LLVM 的内建（llvm.sadd.with.overflow 这些）：tys 是重载的类型
    pub fn call_intrinsic(self: *Emitter, name: []const u8, tys: []const ?*llvm.Type, args: []const ?*llvm.Value) *llvm.Value {
        const id = self.api.lookup_intrinsic_id(name.ptr, name.len);
        const decl = self.api.get_intrinsic_declaration(self.m, id, #const_cast(tys.ptr), tys.len);
        const fty = self.api.intrinsic_get_type(self.ctx, id, #const_cast(tys.ptr), tys.len);
        return self.api.build_call2(self.b, fty, decl, #const_cast(args.ptr), args.len as u32, "");
    }

    // 运行时的函数（bs_panic 这些）：没有就声明；noreturn 的标上 noreturn、cold
    pub fn runtime(self: *Emitter, name: []const u8, ret: *llvm.Type, params: []const ?*llvm.Type, noreturn: bool) RtFn {
        const fty = self.api.function_type(ret, #const_cast(params.ptr), params.len as u32, 0);
        if (self.api.get_named_function(self.m, self.z(name))) |f| return .{ .func = f, .ty = fty };
        const f = self.api.add_function(self.m, self.z(name), fty);
        if (noreturn) {
            self.fn_attr(f, "noreturn");
            self.fn_attr(f, "cold");
        }
        return .{ .func = f, .ty = fty };
    }

    pub fn call_rt(self: *Emitter, f: RtFn, args: []const ?*llvm.Value) *llvm.Value {
        return self.api.build_call2(self.b, f.ty, f.func, #const_cast(args.ptr), args.len as u32, "");
    }

    pub fn fn_attr(self: *Emitter, f: *llvm.Value, name: []const u8) void {
        self.api.add_attribute_at_index(f, attribute_function_index, self.enum_attr(name));
    }

    fn enum_attr(self: *Emitter, name: []const u8) *llvm.Attribute {
        return self.api.create_enum_attribute(self.ctx, self.api.get_enum_attribute_kind_for_name(name.ptr, name.len), 0);
    }

    // C 的 bool、uint16_t 参数同 clang 标 zeroext（k 从 0 数）：声明上、调用上各标一次
    pub fn zext_param(self: *Emitter, f: *llvm.Value, k: u32) void {
        self.api.add_attribute_at_index(f, k + 1, self.enum_attr("zeroext"));
    }

    pub fn zext_arg(self: *Emitter, call: *llvm.Value, k: u32) void {
        self.api.add_call_site_attribute(call, k + 1, self.enum_attr("zeroext"));
    }

    // ok 成立就继续；不成立的那路（冷的）跑 fail（调 panic），然后是 unreachable
    pub inline fn require(self: *Emitter, ok: *llvm.Value, fail: Fn() void) void {
        const pass = self.new_block("check.ok");
        const bad = self.new_block("check.fail");
        self.cond_br(ok, pass, bad);
        self.at_end(bad);
        fail();
        _ = self.api.build_unreachable(self.b);
        self.at_end(pass);
    }

    pub fn file_name(self: *Emitter, s: Span) *llvm.Value {
        if (s.unit >= self.w.prog.units.items.len) return self.string_global("?");
        return self.string_global(self.w.prog.units.items[s.unit].path);
    }

    pub fn line(self: *Emitter, s: Span) u32 {
        if (s.unit >= self.w.prog.units.items.len) return 0;
        if (self.lines.get_ptr(s.unit)) |ls| return ls.line_of(s.begin);
        self.lines.put(self.a, s.unit, doc.Lines.init(self.names.allocator(), self.w.prog.units.items[s.unit].text)).!;
        return self.lines.get_ptr(s.unit).?.line_of(s.begin);
    }

    // bs_panic(消息, 文件, 行)
    pub fn panic(self: *Emitter, msg: []const u8, s: Span) void {
        const p = self.ptr_t();
        const f = self.runtime("bs_panic", self.void_t(), &.{ p, p, self.int_t(32) }, true);
        _ = self.call_rt(f, &.{ self.string_global(msg), self.file_name(s), self.i32_const(self.line(s)) });
    }

    // ------------------------------------------------------------ 函数

    // basalt 之间的调用约定：标量直接传、成对的拆成两个、结构体等传地址、返回大的走 sret
    pub fn lower_fn(self: *Emitter, ft: types.FnInfo, sret: *bool, first: ?*List(u32)) *llvm.Type {
        var params: List(?*llvm.Type) = .{};
        defer params.deinit(self.a);
        var ret = self.void_t();
        sret.* = false;
        switch (self.cat(ft.ret)) {
            .scalar => ret = self.value_type(ft.ret),
            .pair => ret = self.pair_val_t(ft.ret), // 两个值放寄存器返回（{ ptr, i64 }、{ T, i1 }）
            .aggregate => {
                sret.* = true;
                params.push(self.a, self.ptr_t()).!;
            },
            .none => {},
        }
        for (ft.params) |pt| {
            if (first) |fs| fs.push(self.names.allocator(), params.items.len as u32).!;
            switch (self.cat(pt)) {
                .scalar => params.push(self.a, self.value_type(pt)).!,
                .pair => {
                    const ps = self.pair_parts(pt);
                    params.push(self.a, ps[0].val).!;
                    params.push(self.a, ps[1].val).!;
                },
                .aggregate => params.push(self.a, self.ptr_t()).!,
                .none => {},
            }
        }
        return self.api.function_type(ret, params.items.ptr, params.items.len as u32, 0);
    }

    // 外部链接：C 的（extern / export）、别的模块的（这里只声明）；其余是 internal（优化器能内联、删掉）
    fn external(self: *Emitter, f: *hir.Function) bool {
        return f.is_extern or f.is_export or f.unit != self.unit or self.opts.all_external;
    }

    pub fn declare(self: *Emitter, f: *hir.Function) *FnInfo {
        if (self.fns.get_ptr(f)) |info| return info;
        if (f.is_extern) self.todo("extern fn（C 的调用约定）");
        if (f.is_export) self.todo("export fn（按 C 约定的转接函数）");
        var sret = false;
        var first: List(u32) = .{};
        const ft = f.ty.?.data.function;
        const fty = self.lower_fn(ft, &sret, &first);
        const func = self.api.add_function(self.m, self.z(f.symbol), fty);
        if (!self.external(f)) self.api.set_linkage(func, .internal);
        if (ft.ret.data == .noreturn) self.fn_attr(func, "noreturn");
        // 属性（syntax.md 第 4.1 节）
        if (f.inline_always) self.fn_attr(func, "alwaysinline");
        if (f.inline_never) self.fn_attr(func, "noinline");
        if (f.cold) self.fn_attr(func, "cold");
        if (f.hot) self.fn_attr(func, "hot");
        if (f.section.len != 0) self.api.set_section(func, self.z(f.section));
        if (f.target_features.len != 0) self.todo("@target 的特性");
        self.fns.put(self.a, f, .{ .func, .ty = fty, .sret, .first = first.to_owned_slice(self.names.allocator()).! }).!;
        return self.fns.get_ptr(f).?;
    }

    pub fn define(self: *Emitter, f: *hir.Function) void {
        const info = self.declare(f).*;
        if (f.yields != null or f.promise != null) self.todo("协程（async fn）");
        self.func = info.func;
        self.cur = f;
        self.at_end(self.new_block("entry"));
        self.alloca_point = self.api.build_alloca(self.b, self.int_t(8), "alloca.point"); // 栈槽都插在它前面，最后删掉
        self.sret = if (info.sret) self.api.get_param(info.func, 0) else null;
        // 参数：标量、成对的存进栈槽（和局部变量一样处理）；结构体、数组直接用调用方给的地址
        for (f.params, 0..) |p, i| {
            const k = info.first[i];
            const slot: ?*llvm.Value = switch (self.cat(p.ty)) {
                .scalar => self.param_slot(p, .{ .a = self.api.get_param(info.func, k) }),
                .pair => self.param_slot(p, .{ .a = self.api.get_param(info.func, k), .b = self.api.get_param(info.func, k + 1) }),
                .aggregate => self.api.get_param(info.func, k),
                .none => null,
            };
            if (slot) |s| self.locals.put(self.a, p, s).!;
        }
        self.loops.clear();
        self.defers.clear();
        self.scopes.clear();
        stmts.block(self, f.body.?);
        if (!self.terminated()) {
            const ret = f.ty.?.data.function.ret;
            if (self.cat(ret) == .none and ret.data != .noreturn) _ = self.api.build_ret_void(self.b) else _ = self.api.build_unreachable(self.b);
        }
        self.api.instruction_erase_from_parent(self.alloca_point.?);
        self.alloca_point = null;
        self.locals.clear();
        self.low_align.clear();
        self.func = null;
        self.cur = null;
    }

    fn param_slot(self: *Emitter, p: *hir.Local, v: Val) *llvm.Value {
        const slot = self.new_slot(p.ty, p.name);
        self.store(slot, p.ty, v);
        return slot;
    }
};

// 运行时函数：调用时要它的类型
pub const RtFn = struct { func: *llvm.Value, ty: *llvm.Type };

const attribute_function_index: u32 = ~(0 as u32); // LLVMAttributeFunctionIndex

fn less_name(x: *const []const u8, y: *const []const u8) bool {
    return mem.less(x.*, y.*);
}

// *fn 类型（或者 ?*fn）：按 C 的约定调
pub fn fn_ptr_type(t: *Type) bool {
    const p = switch (t.data) {
        .optional => |e| e,
        else => t,
    };
    return p.data == .pointer and p.data.pointer.elem.data == .function;
}

// t 里有没有联合（含联合的常量要按偏移拼：还没移植）
fn contains_union(t: *Type) bool {
    return switch (t.data) {
        .union_ => true,
        .array => |a| contains_union(a.elem),
        .optional => |o| contains_union(o),
        .struct_ => |s| {
            for (s.fields.items) |f| {
                if (contains_union(f.ty)) return true;
            }
            return false;
        },
        else => false,
    };
}

import std.core.testing;
import std.core.io;
import ..load;
import ..sema.checker;

// 测试用：在 ctx 里建一个模块，里面是 fn answer() i32 { return 42; }
fn answer_module(api: *const llvm.Api, ctx: *llvm.Context) *llvm.Module {
    const m = api.module_create_with_name_in_context("smoke", ctx);
    const i32_t = api.int32_type_in_context(ctx);
    const f = api.add_function(m, "answer", api.function_type(i32_t, null, 0, 0));
    const b = api.create_builder_in_context(ctx);
    defer api.dispose_builder(b);
    api.position_builder_at_end(b, api.append_basic_block_in_context(ctx, f, "entry"));
    _ = api.build_ret(b, api.const_int(i32_t, 42, 0));
    return m;
}

test "llvm-c：载入 libLLVM，建一个返回 42 的函数，校验过，打出的 IR 里有它" {
    if (builtin.os != .windows) return; // Linux 的 libbasalt.so 还没露出 LLVM* 的符号
    const a = testing.allocator();
    var l = try Llvm.open(a);
    defer l.deinit();
    const api = &l.api;
    const ctx = api.context_create();
    defer api.context_dispose(ctx);
    const m = answer_module(api, ctx);
    defer api.dispose_module(m);
    var why: ?[*:0]u8 = null;
    try #expect(api.verify_module(m, .return_status, &why) == 0);
    if (why) |w| api.dispose_message(w);
    const ir = api.print_module_to_string(m).?;
    defer api.dispose_message(ir);
    const text = c.span(ir);
    try #expect(text.index_of("define i32 @answer()") != null);
    try #expect(text.index_of("ret i32 42") != null);
}

test "llvm-c：LLJIT 把生成的函数编成机器码、直接调（生成的测试以后这样跑）" {
    if (builtin.os != .windows) return;
    const a = testing.allocator();
    var l = try Llvm.open(a);
    defer l.deinit();
    const api = &l.api;
    api.initialize_x86_target_info();
    api.initialize_x86_target();
    api.initialize_x86_target_mc();
    api.initialize_x86_asm_printer();
    var jit: ?*llvm.OrcLljit = null;
    try #expect(api.orc_create_lljit(&jit, null) == null);
    defer _ = api.orc_dispose_lljit(jit);
    const ctx = api.context_create();
    const tsc = api.orc_create_new_thread_safe_context_from_llvm_context(ctx); // 上下文交给它管
    defer api.orc_dispose_thread_safe_context(tsc);
    const tsm = api.orc_create_new_thread_safe_module(answer_module(api, ctx), tsc);
    try #expect(api.orc_lljit_add_llvmir_module(jit, api.orc_lljit_get_main_jit_dylib(jit), tsm) == null);
    var addr: u64 = 0;
    try #expect(api.orc_lljit_lookup(jit, &addr, "answer") == null);
    const f = #ptr_from_int(*fn () i32, addr as usize);
    try #expect(f() == 42);
}

// 测试用：LLVM 和一个 LLJIT（X86 的目标先初始化）；compile 把一段源码查完、生成、交给 LLJIT，按名字取函数的地址
const TestJit = struct {
    l: Llvm,
    jit: *llvm.OrcLljit,

    fn open(a: mem.Allocator) !TestJit {
        var l = try Llvm.open(a);
        errdefer l.deinit();
        const api = &l.api;
        api.initialize_x86_target_info();
        api.initialize_x86_target();
        api.initialize_x86_target_mc();
        api.initialize_x86_asm_printer();
        var jit: ?*llvm.OrcLljit = null;
        if (api.orc_create_lljit(&jit, null) != null) return error.not_found;
        return .{ .l, .jit = jit.? };
    }

    fn deinit(self: *TestJit) void {
        _ = self.l.api.orc_dispose_lljit(self.jit);
        self.l.deinit();
    }

    // src 写成临时目录里的 <name>.bsl、查完、生成模块 0（不带检查：没有运行时）、交给 LLJIT；返回模块 0 里叫 name 的函数的地址。
    // 查出错、碰到还没移植的写法、IR 校验不过的，打出原因、返回错误
    fn compile(self: *TestJit, a: mem.Allocator, name: []const u8, src: []const u8) !u64 {
        const api = &self.l.api;
        var arena = mem.Arena.init(a);
        defer arena.deinit();
        const al = arena.allocator();
        const tmp = (try process.env_var(al, if (builtin.os == .windows) "TEMP" else "TMPDIR")) orelse try mem.dupe(al, u8, "/tmp");
        const dir = try fmt.alloc_print(al, $"{tmp}/basalt-emit-test");
        var blk = io.blocking();
        blk.make_dir(dir) catch {}; // 已经有了也行
        const path = try fmt.alloc_print(al, $"{dir}/{name}.bsl");
        try io.write_file(io.blocking(), path, src);
        var p = load.Program.init(a);
        defer p.deinit();
        if (!p.load(path)) return error.not_found;
        var tt = types.TypeTable.init(al);
        defer tt.deinit();
        var w = World{ .a = al, .prog = &p, .types = &tt };
        w.setup();
        checker.check_world(&w);
        for (w.diags.items) |d| {
            if (d.severity == .error_) io.println($"{d.code} {d.message}");
        }
        if (w.errors != 0) return error.not_found;

        const ctx = api.context_create();
        const tsc = api.orc_create_new_thread_safe_context_from_llvm_context(ctx); // 上下文交给它管
        defer api.orc_dispose_thread_safe_context(tsc);
        const m = api.module_create_with_name_in_context((try c.dupe_z(al, name)).ptr, ctx);
        const layout = api.orc_lljit_get_data_layout_str(self.jit);
        api.set_data_layout(m, layout);
        api.set_target(m, api.orc_lljit_get_triple_string(self.jit));
        const td = api.create_target_data(layout);
        defer api.dispose_target_data(td);
        var e = Emitter.init(api, a, &w, m, td, .{ .checks = false, .all_external = true });
        defer e.deinit();
        e.emit_unit(0);
        for (e.unsupported.items) |u| io.println($"unsupported: {u}");
        var why: ?[*:0]u8 = null;
        const bad = api.verify_module(m, .return_status, &why) != 0;
        if (why) |x| {
            if (bad) io.println($"invalid IR: {c.span(x)}");
            api.dispose_message(x);
        }
        if (bad) {
            const ir = api.print_module_to_string(m).?;
            defer api.dispose_message(ir);
            io.println(c.span(ir));
        }
        if (bad or e.unsupported.items.len != 0) {
            api.dispose_module(m);
            return error.not_found;
        }
        var symbol: []const u8 = "";
        for (w.functions.items) |f| {
            if (f.unit == 0 and f.display == name) symbol = f.symbol;
        }
        const tsm = api.orc_create_new_thread_safe_module(m, tsc);
        if (api.orc_lljit_add_llvmir_module(self.jit, api.orc_lljit_get_main_jit_dylib(self.jit), tsm) != null) return error.not_found;
        var addr: u64 = 0;
        if (api.orc_lljit_lookup(self.jit, &addr, (try c.dupe_z(al, symbol)).ptr) != null) return error.not_found;
        return addr;
    }
};

test "生成：整数运算、局部变量、调用" {
    if (builtin.os != .windows) return; // Linux 的 libbasalt.so 还没露出 LLVM* 的符号
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit();
    const f = #ptr_from_int(*fn (i32, i32) i32, (try j.compile(a, "add",
        \\fn twice(x: i32) i32 {
        \\    const y = x;
        \\    return y * 2;
        \\}
        \\
        \\pub fn add(x: i32, y: i32) i32 {
        \\    var s = twice(x);
        \\    s += y;
        \\    return s - 1 + (x / 3) % 2;
        \\}
        \\
    )) as usize);
    try #expect(f(20, 3) == 42);
    try #expect(f(-6, 0) == -13);
}

test "生成：循环、if、break / continue、defer" {
    if (builtin.os != .windows) return;
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit();
    const f = #ptr_from_int(*fn (u32) u64, (try j.compile(a, "sum_odd",
        \\pub fn sum_odd(n: u32) u64 {
        \\    var s: u64 = 0;
        \\    var i: u32 = 0;
        \\    while (i < n) : (i += 1) {
        \\        defer s += 1000;
        \\        if (i % 2 == 0) continue;
        \\        if (i > 10) break;
        \\        s += i;
        \\    }
        \\    return s;
        \\}
        \\
    )) as usize);
    try #expect(f(0) == 0);
    try #expect(f(4) == 4004); // 1 + 3，转了 4 圈
    try #expect(f(100) == 12025); // 1 + 3 + 5 + 7 + 9，i = 11 时 break（defer 也跑），一共 12 圈
}

test "生成：结构体、数组、切片、字符串" {
    if (builtin.os != .windows) return;
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit();
    const f = #ptr_from_int(*fn (i32) i64, (try j.compile(a, "shapes",
        \\const P = struct { x: i32, y: i32 };
        \\
        \\fn swap(p: P) P {
        \\    return .{ .x = p.y, .y = p.x };
        \\}
        \\
        \\fn count(s: []const u8, ch: u8) i64 {
        \\    var n: i64 = 0;
        \\    for (s) |x| {
        \\        if (x == ch) n += 1;
        \\    }
        \\    return n;
        \\}
        \\
        \\pub fn shapes(k: i32) i64 {
        \\    var p = P{ .x = k, .y = 2 };
        \\    p = swap(p);
        \\    var arr = [_]i64{ 1, 2, 3, 4 };
        \\    arr[1] = p.x;
        \\    var t: i64 = 0;
        \\    for (arr[1..3]) |v| t += v;
        \\    if ("abc" == "abc") t += 100;
        \\    return t * 1000 + count("hello world", 'o') * 10 + p.y;
        \\}
        \\
    )) as usize);
    try #expect(f(7) == 105027); // arr[1..3] = { 2, 3 }，+100；两个 'o'；p.y = 7
}

test "生成：可选值、错误联合、switch、枚举、联合" {
    if (builtin.os != .windows) return;
    const a = testing.allocator();
    var j = try TestJit.open(a);
    defer j.deinit();
    const f = #ptr_from_int(*fn (i32) i32, (try j.compile(a, "pick",
        \\const Color = enum { red, green, blue };
        \\const Shape = union(enum) { dot, square: i32, rect: struct { w: i32, h: i32 } };
        \\
        \\fn half(x: i32) ?i32 {
        \\    if (x % 2 != 0) return null;
        \\    return x / 2;
        \\}
        \\
        \\fn check(x: i32) !i32 {
        \\    if (x < 0) return error.negative;
        \\    return x + 1;
        \\}
        \\
        \\fn area(s: Shape) i32 {
        \\    return switch (s) {
        \\        .dot => 0,
        \\        .square => |n| n * n,
        \\        .rect => |r| r.w * r.h,
        \\    };
        \\}
        \\
        \\fn weight(c: Color) i32 {
        \\    return switch (c) {
        \\        .red => 1,
        \\        .green => 10,
        \\        .blue => 100,
        \\    };
        \\}
        \\
        \\pub fn pick(x: i32) i32 {
        \\    const h = half(x) orelse -1;
        \\    const c = check(x) catch 0;
        \\    const s: Shape = if (x > 5) .{ .rect = .{ .w = x, .h = 2 } } else .{ .square = x };
        \\    return h * 10000 + c * 100 + area(s) + weight(if (x > 0) .blue else .green);
        \\}
        \\
    )) as usize);
    try #expect(f(8) == 40000 + 900 + 16 + 100);
    try #expect(f(3) == -10000 + 400 + 9 + 100);
    try #expect(f(-4) == -20000 + 0 + 16 + 10);
}

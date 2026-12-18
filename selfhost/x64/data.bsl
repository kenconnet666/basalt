// 编译期常量放进自己的目标文件的数据节（同 LLVM 那边的 emit.constant / laid_out、const_array、error_slices、error_names、
// ops.iface_value）：按 basalt 自己的布局（types.type_size / field_offset，和 LLVM 那边的一样）写字节，指针写成要填的地址
//（DataReloc）。收不了的常量（packed 结构体、f16 这些要换算的浮点）给 null，调用的地方照旧请 LLVM 那边建。
// 函数以外也用（全局变量由 emit 直接定义）：收 Cx（环境和 arena），选指令时 Sel.cx() 给
import std.core.fmt;
import std.core.collections.{ArenaList};
import basalt.front.hir;
import basalt.front.types;
import basalt.front.types.{Type};
import std.core.mem;
import basalt.front.checker.{Span};
import .object.{DataReloc, DataKind};

// 放数据要的：环境（模块、布局、回调）和放临时东西的 arena
pub const Cx = struct {
    env: *const Env,
    arena: *mem.Arena,

    fn size_of(self: Cx, t: *Type) u32 {
        return types.type_size(self.env.layout, t) as u32;
    }

    fn align_of(self: Cx, t: *Type) u32 {
        return types.type_align(self.env.layout, t) as u32;
    }

    // 联合的载荷在哪（同 Sel.payload_at）
    fn payload_at(self: Cx, t: *Type) u32 {
        const ut = t.data.union_;
        var alignment: u32 = 1;
        for v in ut.variants.items {
            if (v.payload.data == .void_ or v.payload.data == .error_) continue;
            alignment = #max(alignment, self.align_of(v.payload));
        }
        return mem.align_forward(self.size_of(ut.tag.!), alignment) as u32;
    }
};

// 一块数据：字节和要填的地址（偏移相对这块的开头）
const Blob = struct {
    bytes: ArenaList(u8),
    relocs: ArenaList(DataReloc),

    fn grow(self: *Blob, end: u64) void {
        while ((self.bytes.len() as u64) < end) self.bytes.push(0);
    }

    // 小端的 n 个字节（至多 64 个：i512 的常量）
    fn put(self: *Blob, at: u64, v: u512, n: u32) void {
        self.grow(at + n);
        const b = self.bytes.items();
        for k in [0..n) { b[(at as usize) + k] = #trunc(u8, v >> ((8 * k) as u9)); } // 偏移在 grow 里量过：32 位的编译器上也装得下
    }

    fn addr(self: *Blob, at: u64, symbol: u32, addend: i64) void {
        self.grow(at + 8);
        self.relocs.push(.{ .offset = at as u32, .symbol, .addend });
    }
};

fn blob(cx: Cx) Blob {
    return .{ .bytes = cx.arena.list(u8), .relocs = cx.arena.list(DataReloc) };
}

// 只读的数据放进模块（本地的符号，名字在模块里唯一）：带地址的放 .data.rel.ro（PIE 里装载时要填）
fn define_rodata(cx: Cx, b: *const Blob, size: u64, alignment: u32) u32 {
    const m = cx.env.module;
    const sec = readonly_section(cx, b);
    const name = fmt.alloc_print(cx.arena.allocator(), $"bs.x64.data.{m.symbols.len()}");
    return m.define_data(name, false, sec, b.bytes.items(), size, alignment, b.relocs.items());
}

// 常量数组（切片底下的，BIR 的 static_slice）：同一个 HIR 表达式在模块里只放一份；收不了给 null
pub fn const_array(cx: Cx, arr: *hir.Expr) ?u32 {
    const m = cx.env.module;
    const key = #int_from_ptr(arr);
    if (m.consts.get(key)) |s| return s;
    var b = blob(cx);
    const size = cx.size_of(arr.ty);
    if (!constant(cx, &b, 0, arr, arr.ty)) return null;
    b.grow(size);
    const s = define_rodata(cx, &b, size, #max(cx.align_of(arr.ty), 1));
    m.consts.put(key, s);
    return s;
}

// 错误名的切片表（同 emit.error_slices）：按编号排的 { 指针, 长度 }；一个模块一份（本地的，内容各模块一样）
pub fn error_slices(cx: Cx) u32 {
    const m = cx.env.module;
    const name = "bs.x64.error_slices";
    if (m.by_name.get(name)) |s| if (m.symbols.items()[s].defined) return s;
    var b = blob(cx);
    for n, i in cx.env.error_names(cx.env.ctx), [0..) {
        b.addr(i * 16, m.string(n), 0);
        b.put(i * 16 + 8, n.len as u128, 8);
    }
    return m.define_data(name, false, readonly_section(cx, &b), b.bytes.items(), b.bytes.len() as u64, 8, b.relocs.items());
}

// 测试表的一行（运行时的 BsTest，同 emit.test_main）：名字、普通测试的函数、文件、行、表测试的函数、组数、模糊测试块的函数、
// 语料文件夹、标签（逗号分开）。函数是 basalt 之间的约定的入口（callee_name）
pub const TestRow = struct { name: []const u8, plain: ?*hir.Function = null, file: []const u8, line: u32, table: ?*hir.Function = null, cases: u32 = 0, fuzz: ?*hir.Function = null, corpus: ?[]const u8 = null, tags: []const u8 };
const test_row_size = 72; // 9 个 8 字节的格（两个 i32 后面补齐）

pub fn test_table(cx: Cx, rows: []const TestRow) u32 {
    const m = cx.env.module;
    var b = blob(cx);
    for r, i in rows, [0..) {
        const at = (i * test_row_size) as u64;
        b.addr(at, m.string(r.name), 0);
        if (r.plain) |f| b.addr(at + 8, fn_symbol(cx, f), 0);
        b.addr(at + 16, m.string(r.file), 0);
        b.put(at + 24, r.line as u512, 4);
        if (r.table) |f| b.addr(at + 32, fn_symbol(cx, f), 0);
        b.put(at + 40, r.cases as u512, 4);
        if (r.fuzz) |f| b.addr(at + 48, fn_symbol(cx, f), 0);
        if (r.corpus) |c| b.addr(at + 56, m.string(c), 0);
        b.addr(at + 64, m.string(r.tags), 0);
    }
    const size = #max(rows.len * test_row_size, 8) as u64; // 没有测试时也放一格：符号要有地方
    b.grow(size);
    return define_rodata(cx, &b, size, 8);
}

fn fn_symbol(cx: Cx, f: *hir.Function) u32 {
    return cx.env.module.symbol(cx.env.callee_name(cx.env.ctx, f));
}

// 调试器用的（runtime/basalt_lldb.py 按名字找，同 emit.debug_tables）：错误名表的地址；全局、没人引用也留着
pub fn debug_tables(cx: Cx) void {
    const m = cx.env.module;
    var b = blob(cx);
    b.addr(0, error_cstrings(cx), 0);
    _ = m.define_data("bs_debug_error_names", true, readonly_section(cx, &b), b.bytes.items(), 8, 8, b.relocs.items());
}

fn readonly_section(cx: Cx, b: *const Blob) u32 {
    const m = cx.env.module;
    return if (b.relocs.len() != 0) m.data_section(.relro, ".data.rel.ro.x64", null) else m.data_section(.rodata, ".rodata.x64", null);
}

// 按编号的 C 字符串表（同 emit.error_names）
pub fn error_cstrings(cx: Cx) u32 {
    const m = cx.env.module;
    const name = "bs.x64.error_cstrings";
    if (m.by_name.get(name)) |s| if (m.symbols.items()[s].defined) return s;
    var b = blob(cx);
    for n, i in cx.env.error_names(cx.env.ctx), [0..) { b.addr(i * 8, m.string(n), 0); }
    return m.define_data(name, false, readonly_section(cx, &b), b.bytes.items(), b.bytes.len() as u64, 8, b.relocs.items());
}

// 接口的函数表（同 ops.iface_value）：一个槽一个函数的地址（空的槽是 0）；按 COMDAT 去重，几个模块、LLVM 那边建的同名表链接时只留一份
pub fn iface_table(cx: Cx, name: []const u8, slots: []const ?*hir.Function) u32 {
    const m = cx.env.module;
    if (m.by_name.get(name)) |s| if (m.symbols.items()[s].defined) return s;
    var b = blob(cx);
    b.grow(slots.len * 8);
    for f, i in slots, [0..) {
        if (f) |fp| b.addr(i * 8, m.symbol(cx.env.callee_name(cx.env.ctx, fp)), 0);
    }
    const sec = m.data_section(.relro, fmt.alloc_print(cx.arena.allocator(), $".data.rel.ro.{name}"), name);
    return m.define_data(name, true, sec, b.bytes.items(), b.bytes.len() as u64, 8, b.relocs.items());
}

// 常量 e（类型 t）写进 b 的 at 处；收不了给 false
fn constant(cx: Cx, b: *Blob, at: u64, e: *hir.Expr, t: *Type) bool {
    const m = cx.env.module;
    switch (e.data) {
        .int => |v| b.put(at, #bit_cast(u512, v), cx.size_of(t)), // 整个 i512（以前截成 u128，宽的常量、负数都错）
        .bool_ => |v| b.put(at, if (v) 1 else 0, 1),
        .float => |v| return float(cx, b, at, v, t),
        .rat => |r| return float(cx, b, at, r.to_f64(), t),
        .float_bits => |bits| b.put(at, bits, cx.size_of(t)),
        .error_const => |name| b.put(at, cx.env.error_code(cx.env.ctx, name) as u128, 2),
        .str => |s| {
            if (t.data == .array) { // [N]u8 = "…"：字节本身
                b.grow(at + s.len);
                for c, k in s, [0..) { b.bytes.items()[(at as usize) + k] = c; }
                return true;
            }
            if (t.data != .slice) return false;
            b.addr(at, m.string(s), 0);
            b.put(at + 8, s.len as u128, 8);
        },
        .const_slice => |arr| {
            const s = const_array(cx, arr) ?? return false;
            b.addr(at, s, 0);
            b.put(at + 8, arr.ty.data.array.len as u128, 8);
        },
        .opt_wrap => |x| {
            const payload = t.data.optional;
            if (!constant(cx, b, at, x, payload)) return false;
            if (payload.data != .pointer) b.put(at + cx.size_of(payload), 1, 1); // { T, i8 }：有值
        },
        .fn_ref => |f| { // *fn 的值按 C 约定的转接函数（同 emit.constant）
            const name = if (fn_sig(e.ty)) |sig| cx.env.fn_pointer(cx.env.ctx, f, sig) else cx.env.callee_name(cx.env.ctx, f);
            b.addr(at, m.symbol(name), 0);
        },
        .cast => |x| {
            if (x.kind == .slice_ptr and x.value.data == .str) { // "…" 当 [*:0]const u8：字面量的地址
                b.addr(at, m.string(x.value.data.str), 0);
                return true;
            }
            return constant(cx, b, at, x.value, t);
        },
        .struct_init => |fields| {
            const st = t.data.struct_;
            if (st.backing != null) return false; // packed 的按整数放：交给 LLVM 那边
            for x, i in fields, [0..) {
                if (!constant(cx, b, at + types.field_offset(cx.env.layout, st, i), x, st.fields.items[i].ty)) return false;
            }
        },
        .array_init => |xs| {
            const et = switch (t.data) {
                .array => |a| a.elem,
                .vector => |v| v.elem,
                else => return false,
            };
            const stride = cx.size_of(et);
            for x, i in xs, [0..) {
                if (!constant(cx, b, at + i * stride, x, et)) return false;
            }
        },
        .union_init => |u| {
            const ut = t.data.union_;
            const tag = ut.tag ?? return false;
            b.put(at, #bit_cast(u512, tag.data.enum_.members.items[u.variant].value as i512), cx.size_of(tag));
            if (u.payload) |p| {
                if (!constant(cx, b, at + cx.payload_at(t), p, ut.variants.items[u.variant].payload)) return false;
            }
        },
        .undef, .opt_none => {}, // 全 0
        else => return false,
    }
    return true;
}

// f32 / f64 的常量（f16、bf16 这些要换算的交给 LLVM 那边）
fn float(cx: Cx, b: *Blob, at: u64, v: f64, t: *Type) bool {
    if (t.data != .float) return false;
    switch (t.data.float) {
        .f32 => b.put(at, #bit_cast(u32, v as f32) as u128, 4),
        .f64 => b.put(at, #bit_cast(u64, v) as u128, 8),
        else => return false,
    }
    _ = cx;
    return true;
}

// *fn 类型（或者 ?*fn）指着的签名（同 emit.fn_sig）
fn fn_sig(t: *Type) ?*Type {
    const p = switch (t.data) {
        .optional => |o| o,
        else => t,
    };
    if (p.data == .pointer and p.data.pointer.elem.data == .function) return p.data.pointer.elem;
    return null;
}

// 全局变量（同 emit.global / define_global）：初值写进数据节——可写的放 .data（全 0 的放 .bss），常量放只读的（带地址的 .data.rel.ro），
// 线程局部的放 .tdata / .tbss；@section 照写的节名，@align 照写的。global：别的模块用（export 的另外是默认可见性）。
// 收不了的初值给 false，照旧由 LLVM 那边定义
pub fn define_global(cx: Cx, g: *hir.Global, global: bool) bool {
    const t = g.ty.!;
    const size = cx.size_of(t);
    const alignment = #max(#max(cx.align_of(t), g.align), 1);
    var b = blob(cx);
    if (g.init) |x| {
        if (!constant(cx, &b, 0, x, t)) return false;
    }
    b.grow(size);
    var zero = b.relocs.len() == 0;
    for byte in b.bytes.items() { zero = zero and byte == 0; }
    const kind: DataKind = if (g.is_threadlocal) (if (zero) .tbss else .tdata) else if (!g.is_mut) (if (b.relocs.len() != 0) .relro else .rodata) else if (zero) .bss else .data;
    const name = if (g.section.len != 0) g.section else switch (kind) {
        .rodata => ".rodata",
        .relro => ".data.rel.ro",
        .data => ".data",
        .bss => ".bss",
        .tdata => ".tdata",
        .tbss => ".tbss",
    };
    const m = cx.env.module;
    const s = m.define_data(g.symbol, global, m.data_section(kind, name, null), b.bytes.items(), size, alignment, b.relocs.items());
    const sym = &m.symbols.items()[s];
    sym.tls = g.is_threadlocal;
    sym.exported = g.is_export;
    if (cx.env.debug) {
        const ti = m.debug_types(cx.env.layout, cx.env.error_names(cx.env.ctx)).of(t);
        const at = cx.env.where (cx.env.ctx, Span{ .unit = g.unit, .begin = g.span.begin, .end = g.span.end });
        m.globals_debug.push(.{ .symbol = s, .name = g.symbol, .type_index = ti, .tls = g.is_threadlocal, .global = global, .file = at.file, .line = at.line });
    }
    return true;
}

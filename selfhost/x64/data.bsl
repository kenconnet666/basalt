// 编译期常量放进自己的目标文件的数据节（同 LLVM 那边的 emit.constant / laid_out、const_array、error_slices、error_names、
// ops.iface_value）：按 basalt 自己的布局（types.type_size / field_offset，和 LLVM 那边的一样）写字节，指针写成要填的地址
//（DataReloc）。收不了的常量（packed 结构体、f16 这些要换算的浮点）给 null，调用的地方照旧请 LLVM 那边建。
// 从 select.bsl 拆出来的一组 Sel 的操作：收 self: *Sel 的函数，同一个文件夹里 pub 的直接看得见
import std.core.fmt;
import std.core.collections.{ArenaList};
import basalt.front.hir;
import basalt.front.types;
import basalt.front.types.{Type};
import .object.{DataReloc};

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
        for k in [0..n) { b[at + k] = #trunc(u8, v >> ((8 * k) as u9)); }
    }

    fn addr(self: *Blob, at: u64, symbol: u32, addend: i64) void {
        self.grow(at + 8);
        self.relocs.push(.{ .offset = at as u32, .symbol, .addend });
    }
};

fn blob(self: *Sel) Blob {
    return .{ .bytes = self.arena.list(u8), .relocs = self.arena.list(DataReloc) };
}

// 只读的数据放进模块（本地的符号，名字在模块里唯一）：带地址的放 .data.rel.ro（PIE 里装载时要填）
fn define_rodata(self: *Sel, b: *const Blob, size: u64, alignment: u32) u32 {
    const m = self.env.module;
    const sec = readonly_section(self, b);
    const name = fmt.alloc_print(self.arena.allocator(), $"bs.x64.data.{m.symbols.len()}");
    return m.define_data(name, false, sec, b.bytes.items(), size, alignment, b.relocs.items());
}

// 常量数组（切片底下的，BIR 的 static_slice）：同一个 HIR 表达式在模块里只放一份；收不了给 null
pub fn const_array(self: *Sel, arr: *hir.Expr) ?u32 {
    const m = self.env.module;
    const key = #int_from_ptr(arr);
    if (m.consts.get(key)) |s| return s;
    var b = blob(self);
    const size = self.size_of(arr.ty);
    if (!constant(self, &b, 0, arr, arr.ty)) return null;
    b.grow(size);
    const s = define_rodata(self, &b, size, #max(self.align_of(arr.ty), 1));
    m.consts.put(key, s);
    return s;
}

// 错误名的切片表（同 emit.error_slices）：按编号排的 { 指针, 长度 }；一个模块一份（本地的，内容各模块一样）
pub fn error_slices(self: *Sel) u32 {
    const m = self.env.module;
    const name = "bs.x64.error_slices";
    if (m.by_name.get(name)) |s| if (m.symbols.items()[s].defined) return s;
    var b = blob(self);
    for n, i in self.env.error_names(self.env.ctx), [0..) {
        b.addr(i * 16, m.string(n), 0);
        b.put(i * 16 + 8, n.len as u128, 8);
    }
    return m.define_data(name, false, readonly_section(self, &b), b.bytes.items(), b.bytes.len() as u64, 8, b.relocs.items());
}

fn readonly_section(self: *Sel, b: *const Blob) u32 {
    const m = self.env.module;
    return if (b.relocs.len() != 0) m.data_section(.relro, ".data.rel.ro.x64", null) else m.data_section(.rodata, ".rodata.x64", null);
}

// 按编号的 C 字符串表（同 emit.error_names）
pub fn error_cstrings(self: *Sel) u32 {
    const m = self.env.module;
    const name = "bs.x64.error_cstrings";
    if (m.by_name.get(name)) |s| if (m.symbols.items()[s].defined) return s;
    var b = blob(self);
    for n, i in self.env.error_names(self.env.ctx), [0..) { b.addr(i * 8, m.string(n), 0); }
    return m.define_data(name, false, readonly_section(self, &b), b.bytes.items(), b.bytes.len() as u64, 8, b.relocs.items());
}

// 接口的函数表（同 ops.iface_value）：一个槽一个函数的地址（空的槽是 0）；按 COMDAT 去重，几个模块、LLVM 那边建的同名表链接时只留一份
pub fn iface_table(self: *Sel, name: []const u8, slots: []const ?*hir.Function) u32 {
    const m = self.env.module;
    if (m.by_name.get(name)) |s| if (m.symbols.items()[s].defined) return s;
    var b = blob(self);
    b.grow(slots.len * 8);
    for f, i in slots, [0..) {
        if (f) |fp| b.addr(i * 8, m.symbol(self.env.callee_name(self.env.ctx, fp)), 0);
    }
    const sec = m.data_section(.relro, fmt.alloc_print(self.arena.allocator(), $".data.rel.ro.{name}"), name);
    return m.define_data(name, true, sec, b.bytes.items(), b.bytes.len() as u64, 8, b.relocs.items());
}

// 常量 e（类型 t）写进 b 的 at 处；收不了给 false
fn constant(self: *Sel, b: *Blob, at: u64, e: *hir.Expr, t: *Type) bool {
    const m = self.env.module;
    switch (e.data) {
        .int => |v| b.put(at, #bit_cast(u512, v), self.size_of(t)), // 整个 i512（以前截成 u128，宽的常量、负数都错）
        .bool_ => |v| b.put(at, if (v) 1 else 0, 1),
        .float => |v| return float(self, b, at, v, t),
        .rat => |r| return float(self, b, at, r.to_f64(), t),
        .float_bits => |bits| b.put(at, bits, self.size_of(t)),
        .error_const => |name| b.put(at, self.env.error_code(self.env.ctx, name) as u128, 2),
        .str => |s| {
            if (t.data == .array) { // [N]u8 = "…"：字节本身
                b.grow(at + s.len);
                for c, k in s, [0..) { b.bytes.items()[at + k] = c; }
                return true;
            }
            if (t.data != .slice) return false;
            b.addr(at, m.string(s), 0);
            b.put(at + 8, s.len as u128, 8);
        },
        .const_slice => |arr| {
            const s = const_array(self, arr) ?? return false;
            b.addr(at, s, 0);
            b.put(at + 8, arr.ty.data.array.len as u128, 8);
        },
        .opt_wrap => |x| {
            const payload = t.data.optional;
            if (!constant(self, b, at, x, payload)) return false;
            if (payload.data != .pointer) b.put(at + self.size_of(payload), 1, 1); // { T, i8 }：有值
        },
        .fn_ref => |f| { // *fn 的值按 C 约定的转接函数（同 emit.constant）
            const name = if (fn_sig(e.ty)) |sig| self.env.fn_pointer(self.env.ctx, f, sig) else self.env.callee_name(self.env.ctx, f);
            b.addr(at, m.symbol(name), 0);
        },
        .cast => |x| {
            if (x.kind == .slice_ptr and x.value.data == .str) { // "…" 当 [*:0]const u8：字面量的地址
                b.addr(at, m.string(x.value.data.str), 0);
                return true;
            }
            return constant(self, b, at, x.value, t);
        },
        .struct_init => |fields| {
            const st = t.data.struct_;
            if (st.backing != null) return false; // packed 的按整数放：交给 LLVM 那边
            for x, i in fields, [0..) {
                if (!constant(self, b, at + types.field_offset(self.env.layout, st, i), x, st.fields.items[i].ty)) return false;
            }
        },
        .array_init => |xs| {
            const et = switch (t.data) {
                .array => |a| a.elem,
                .vector => |v| v.elem,
                else => return false,
            };
            const stride = self.size_of(et);
            for x, i in xs, [0..) {
                if (!constant(self, b, at + i * stride, x, et)) return false;
            }
        },
        .union_init => |u| {
            const ut = t.data.union_;
            const tag = ut.tag ?? return false;
            b.put(at, #bit_cast(u512, tag.data.enum_.members.items[u.variant].value as i512), self.size_of(tag));
            if (u.payload) |p| {
                if (!constant(self, b, at + self.payload_at(t), p, ut.variants.items[u.variant].payload)) return false;
            }
        },
        .undef, .opt_none => {}, // 全 0
        else => return false,
    }
    return true;
}

// f32 / f64 的常量（f16、bf16 这些要换算的交给 LLVM 那边）
fn float(self: *Sel, b: *Blob, at: u64, v: f64, t: *Type) bool {
    if (t.data != .float) return false;
    switch (t.data.float) {
        .f32 => b.put(at, #bit_cast(u32, v as f32) as u128, 4),
        .f64 => b.put(at, #bit_cast(u64, v) as u128, 8),
        else => return false,
    }
    _ = self;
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

//*
export 的函数生成 C 头文件（syntax.md 第 17.6 节；同 C++ 版 compiler/cinterop/abi.cpp 的 export_header）：basalt-out/include/包名.h，
包里的 C / C++ 源文件能 include 它；std 的（"hooks": true 时读进来的 std.hooks）写进 basalt_std.h（std.md 第 9.1 节）。
类型翻成同样内存布局的 C 类型，给人看的写法：stdint 的名字、带类型的指针、字段的原名；结构体按 basalt 的符号名起名（std 的叫 bs_ 加最后一段），
每个定义包一层 #ifndef（几个生成的头文件一起 include 不重复定义）。
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.fmt;
import std.core.hash;
import std.core.collections.{List, HashMap};
import ..sema.hir;
import ..sema.types;
import ..sema.checker.{World};

const Type = types.Type;

// pick：要哪些 export 的函数（std 的进 basalt_std.h，别的进包的头文件）；没有要导出的给空
pub fn export_header(a: mem.Allocator, w: *const World, name: []const u8, pick: Fn(*const hir.Function) bool) []const u8 {
    var ct = CTypes{ .a };
    var protos: List(u8) = .{};
    const outcome: []const u8 = finish: {
        for (w.functions.items) |f| {
            if (!f.is_export or f.ty == null or f.body == null or !pick(f)) continue;
            const sig = f.ty.?.data.function;
            var why: []const u8 = "";
            var line: List(u8) = .{};
            line.append_slice(a, fmt.alloc_print(a, $"{ct.of(sig.ret, &why)} {f.symbol}(").!).!;
            for (sig.params, 0..) |p, i| {
                const pn = if (i < f.decl.params.len) c_param_name(a, f.decl.params[i].name) else fmt.alloc_print(a, $"p{i}").!;
                line.append_slice(a, fmt.alloc_print(a, $"{if (i == 0) "" else ", "}{ct.of(p, &why)} {pn}").!).!;
            }
            if (sig.params.len == 0) line.append_slice(a, "void").!;
            if (why.len == 0) protos.append_slice(a, fmt.alloc_print(a, $"{line.items});\n").!).!; // C 里没有的类型在算调用约定时报过了
            line.deinit(a);
        }
        if (protos.items.len == 0) break :finish "";
        var guard = mem.dupe(a, u8, name).!;
        for (guard) |*ch| ch.* = if (ascii.is_alnum(ch.*)) ascii.to_upper(ch.*) else '_';
        var h: List(u8) = .{};
        h.append_slice(a, fmt.alloc_print(a, $"// 生成的（basalt build）：{name} 里 export 的函数，给 C / C++ 用（syntax.md 第 17.6 节）；不要手改\n").!).!;
        h.append_slice(a, fmt.alloc_print(a, $"#ifndef {guard}_H\n#define {guard}_H\n#include <stdbool.h>\n#include <stddef.h>\n#include <stdint.h>\n\n").!).!;
        h.append_slice(a, "#ifdef __cplusplus\nextern \"C\" {\n#endif\n\n").!;
        h.append_slice(a, "typedef uint16_t bs_err; // 错误的编号，0 是没错（全程序按名字排好序编的）\n").!;
        for (error_names(a, w), 1..) |e, i| h.append_slice(a, fmt.alloc_print(a, $"#define BS_ERR_{e} {i}\n").!).!;
        h.append_slice(a, fmt.alloc_print(a, $"\n{ct.defs.items}\n{protos.items}\n#ifdef __cplusplus\n}}\n#endif\n#endif\n").!).!;
        break :finish h.to_owned_slice(a).!;
    };
    protos.deinit(a);
    return outcome;
}

// 整个程序的错误名，按名字排（编号从 1 起，同生成时）
fn error_names(a: mem.Allocator, w: *const World) [][]const u8 {
    var out: List([]const u8) = .{};
    var it = w.error_names.iter();
    while (it.next()) |n| out.push(a, n).!;
    out.items.sort();
    return out.to_owned_slice(a).!;
}

// 参数名是 C / C++ 的关键字时后面加 _（basalt 里 new、class 这些是普通的名字）
fn c_param_name(a: mem.Allocator, n: []const u8) []const u8 {
    const kw = [_][]const u8{
        "alignas",   "alignof",  "auto",   "bool",     "catch",   "char",     "class",     "const",   "constexpr", "default",  "delete",
        "do",        "double",   "explicit", "export", "extern",  "float",    "friend",    "goto",    "inline",    "int",      "long",
        "mutable",   "namespace", "new",   "operator", "private", "protected", "public",   "register", "restrict", "short",   "signed",
        "sizeof",    "static",   "template", "this",   "throw",   "typedef",  "typename",  "typeof",  "union",     "unsigned", "using",
        "virtual",   "volatile", "wchar_t",
    };
    for (kw) |k| {
        if (n == k) return fmt.alloc_print(a, $"{n}_").!;
    }
    return n;
}

// basalt 的类型 → 给人看的 C 写法（同 basalt 的内存布局）；结构体这些第一次用到时在 defs 里定义
const CTypes = struct {
    a: mem.Allocator,
    defs: List(u8) = .{},
    named: HashMap(*Type, []const u8) = .{},
    n: u32 = 0,

    // 参数 / 返回值的类型；C 里没有的给空，why 说原因
    fn of(self: *CTypes, t: *Type, why: *[]const u8) []const u8 {
        const a = self.a;
        if (self.named.get(t)) |n| return n;
        switch (t.data) {
            .pointer => |pt| { // 带类型的指针（指向数组、函数、anyopaque 的写 void *）
                const en = types.type_name(a, pt.elem);
                if (pt.zero_end and en == "u8") return if (pt.is_const) "const char *" else "char *"; // [*:0]const u8：C 的字符串
                if (pt.elem.data == .function) {
                    const fp = self.fn_ptr(pt.elem, why);
                    if (fp.len != 0) self.named.put(a, t, fp).!;
                    return fp;
                }
                const no_elem = pt.elem.data == .array or en == "anyopaque";
                var ignored: []const u8 = "";
                const e = if (no_elem) "" else self.of(pt.elem, &ignored);
                if (e.len == 0 or e == "void") return if (pt.is_const) "const void *" else "void *";
                if (!pt.is_const) return fmt.alloc_print(a, $"{e} *").!;
                // 元素本身是指针（[*]const [*:0]const u8）：const 写在它的 * 后面（const char *const *），写在前面就成了 const const char * *
                if (e.ends_with("*")) return fmt.alloc_print(a, $"{e}const *").!;
                return fmt.alloc_print(a, $"const {e} *").!;
            },
            .optional => |o| {
                if (is_ptr(o)) return self.of(o, why);
                const v = self.field(o, "value", why);
                return if (v.len == 0) "" else self.def(t, fmt.alloc_print(a, $"{v}; unsigned char has; ").!, false); // 内存里的 { T, i8 }
            },
            .bool_ => return "bool",
            .error_set => return "bs_err",
            .void_, .noreturn => return "void",
            .slice => return self.def(t, "void *ptr; unsigned long long len; ", false),
            .interface_, .closure => return self.def(t, "void *a; void *b; ", false), // 两个指针
            .array => {
                why.* = "an array goes to C by pointer (pass '&a')";
                return "";
            },
            .vector => |vt| { // clang 的 ext_vector_type：大小、对齐和 LLVM 的 <N x T> 一样
                if (vt.rows > 0) {
                    why.* = "#Matrix doesn't cross to C by value; pass a pointer to it (column-major elements)";
                    return "";
                }
                if (vt.elem.data == .bool_) {
                    why.* = "a bool vector has no C type (clang packs bool vectors into bits); use #Vector(N, u8)";
                    return "";
                }
                const e = self.of(vt.elem, why);
                if (e.len == 0) return "";
                const name = fmt.alloc_print(a, $"bs_vec{vt.len}_{types.type_name(a, vt.elem)}").!;
                self.defs.append_slice(a, guarded(a, name, fmt.alloc_print(a, $"typedef {e} {name} __attribute__((ext_vector_type({vt.len})));\n").!)).!;
                self.named.put(a, t, name).!;
                return name;
            },
            .float => |k| return switch (k) {
                .f16 => "_Float16",
                .bf16 => "__bf16",
                .f32 => "float",
                .f64 => "double",
                .f80 => "long double", // x86-64 的两个平台都是 x87 的 80 位
                .f128 => "__float128",
            },
            .enum_ => |et| { // 枚举：标签整数的 typedef
                const tag = self.of(et.tag.?, why);
                if (tag.len == 0) return "";
                const name = c_type_name(a, if (et.named.alias.len != 0) et.named.alias else et.named.name);
                self.defs.append_slice(a, guarded(a, name, fmt.alloc_print(a, $"typedef {tag} {name};\n").!)).!;
                self.named.put(a, t, name).!;
                return name;
            },
            .int => |it| {
                const tn = types.type_name(a, t);
                if (tn == "usize") return "size_t";
                if (tn == "isize") return "ptrdiff_t";
                if (it.bits >= 8 and it.bits <= 64 and (it.bits & (it.bits - 1)) == 0) return fmt.alloc_print(a, $"{if (it.is_signed) "int" else "uint"}{it.bits}_t").!;
                if (it.bits == 128) return if (it.is_signed) "__int128" else "unsigned __int128";
                why.* = fmt.alloc_print(a, $"a {it.bits}-bit integer has no C type (C has 8, 16, 32, 64 and 128)").!;
                return "";
            },
            .error_union => |eu| {
                if (eu.payload.data == .void_) return "unsigned short";
                const v = self.field(eu.payload, "value", why);
                return if (v.len == 0) "" else self.def(t, fmt.alloc_print(a, $"{v}; unsigned short err; ").!, false); // { T, i16 }
            },
            .struct_ => |st| {
                if (st.backing) |b| return self.of(b, why); // packed struct：就是它底下的整数
                var body: List(u8) = .{};
                for (st.fields.items, 0..) |f, i| {
                    if (f.ty.data == .void_) continue; // void 的字段不占地方
                    const fname = if (st.shape == .tuple) fmt.alloc_print(a, $"f{i}").! else f.name;
                    const s = self.field(f.ty, fname, why);
                    if (s.len == 0) { body.deinit(a); return ""; };
                    body.append_slice(a, fmt.alloc_print(a, $"{s}; ").!).!;
                }
                const exit_value: []const u8 = self.def(t, mem.dupe(a, u8, body.items).!, st.byte_packed);
                body.deinit(a);
                return exit_value;
            },
            .union_ => |ut| { // { 标签, 载荷 }：载荷是各变体的 union
                const tag = self.of(ut.tag.?, why);
                if (tag.len == 0) return "";
                var vs: List(u8) = .{};
                for (ut.variants.items, 0..) |v, i| {
                    if (v.payload.data == .void_) continue;
                    const s = self.field(v.payload, fmt.alloc_print(a, $"v{i}").!, why);
                    if (s.len == 0) { vs.deinit(a); return ""; };
                    vs.append_slice(a, fmt.alloc_print(a, $"{s}; ").!).!;
                }
                const pl = if (vs.items.len == 0) "" else fmt.alloc_print(a, $"union {{ {vs.items}}} payload;").!;
                const exit_value: []const u8 = self.def(t, fmt.alloc_print(a, $"{tag} tag; {pl}").!, false);
                vs.deinit(a);
                return exit_value;
            },
            else => {},
        }
        why.* = fmt.alloc_print(a, $"{types.type_name(a, t)} only exists in basalt").!;
        return "";
    }

    // 结构体里的一个字段：数组写成 T name[N][M]
    fn field(self: *CTypes, t0: *Type, name: []const u8, why: *[]const u8) []const u8 {
        var t = t0;
        var dims: List(u8) = .{};
        while (t.data == .array) {
            dims.append_slice(self.a, fmt.alloc_print(self.a, $"[{t.data.array.len}]").!).!;
            t = t.data.array.elem;
        }
        const c = self.of(t, why);
        const exit_value: []const u8 = if (c.len == 0) "" else fmt.alloc_print(self.a, $"{c} {name}{dims.items}").!;
        dims.deinit(self.a);
        return exit_value;
    }

    // typedef struct 名字 { … } 名字;（声明的结构体 / 联合 / 接口按符号名，编译器造的叫 bs_tN）
    fn def(self: *CTypes, t: *Type, body: []const u8, packed: bool) []const u8 {
        const a = self.a;
        var sym: []const u8 = "";
        switch (t.data) {
            .struct_ => |st| if (!st.structural()) {
                sym = if (st.named.alias.len != 0) st.named.alias else st.named.name;
            },
            .union_ => |ut| sym = if (ut.named.alias.len != 0) ut.named.alias else ut.named.name,
            .interface_ => |it| sym = it.name,
            else => {},
        }
        var name: []const u8 = "";
        if (sym.len == 0) {
            self.n += 1;
            name = fmt.alloc_print(a, $"bs_t{self.n}").!;
        } else {
            name = c_type_name(a, sym);
        }
        const pk = if (packed) " __attribute__((packed))" else "";
        self.defs.append_slice(a, guarded(a, name, fmt.alloc_print(a, $"typedef struct{pk} {name} {{ {body}}} {name};\n").!)).!;
        self.named.put(a, t, name).!;
        return name;
    }

    // 函数指针（*fn）：按签名起个 typedef，名字是签名的哈希（几个生成的头文件里一样）；C++ 不把函数指针隐式转成 void *
    fn fn_ptr(self: *CTypes, ft: *Type, why: *[]const u8) []const u8 {
        const a = self.a;
        const sig = ft.data.function;
        var ps: List(u8) = .{};
        const outcome: []const u8 = finish: {
            for (sig.params, 0..) |p, i| {
                const s = self.of(p, why);
                if (s.len == 0) break :finish "";
                if (i != 0) ps.append_slice(a, ", ").!;
                ps.append_slice(a, s).!;
            }
            const r = self.of(sig.ret, why);
            if (r.len == 0) break :finish "";
            if (sig.params.len == 0) ps.append_slice(a, "void").!;
            const text = fmt.alloc_print(a, $"{r}(*)({ps.items})").!;
            const name = fmt.alloc_print(a, $"bs_fn_{hash.xxh64(text, 0) & 0xffffffff:X}").!;
            self.defs.append_slice(a, guarded(a, name, fmt.alloc_print(a, $"typedef {r} (*{name})({ps.items});\n").!)).!;
            break :finish name;
        };
        ps.deinit(a);
        return outcome;
    }
};

fn is_ptr(t: *const Type) bool {
    return t.data == .pointer;
}

// 类型的定义包一层 #ifndef：同一个类型在几个生成的头文件里都有时一起 include 不重复定义
fn guarded(a: mem.Allocator, name: []const u8, d: []const u8) []const u8 {
    return fmt.alloc_print(a, $"#ifndef BS_DEF_{name}\n#define BS_DEF_{name}\n{d}#endif\n").!;
}

// basalt 的符号名 → C 的名字：不是字母数字的换成 _（cpkg.main.Vec2 → cpkg_main_Vec2）
fn c_name(a: mem.Allocator, s: []const u8) []const u8 {
    const out = mem.dupe(a, u8, s).!;
    for (out) |*ch| {
        if (!ascii.is_alnum(ch.*)) ch.* = '_';
    }
    return out;
}

// 生成的头文件里类型的名字：std 的叫 bs_ 加最后一段（std.core.mem.Allocator → bs_Allocator，basalt_std.h 和各包的头文件里一样，
// std.md 第 9.1 节），别的照符号名；泛型实例的实参里的 . 不算段
fn c_type_name(a: mem.Allocator, sym: []const u8) []const u8 {
    if (!sym.starts_with("std.")) return c_name(a, sym);
    const open = sym.index_of("(") orelse sym.len;
    var dot: usize = 0;
    for (sym[0..open], 0..) |ch, i| {
        if (ch == '.') dot = i;
    }
    return fmt.alloc_print(a, $"bs_{c_name(a, sym[dot + 1 ..])}").!;
}

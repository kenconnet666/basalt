//*
export 的函数、变量给 C 用的头文件（syntax.md 第 17.6 节、build.md 第 4.7 节）。三种用处，差的只是外框和类型叫什么（Use）：
包里的 C / C++ 源文件 include 的 basalt-out/include/包名.h；标准库的钩子 basalt_std.h（std.md 第 9.1 节）；编成库时放在库旁边的那份。

- 类型翻成同样内存布局的 C 类型，给人看的写法：stdint 的名字、带类型的指针、字段的原名。枚举是它的整数类型加一串常量（C 的 enum 多大由编译器定，
  对不上）。[]T、?T 这些没有名字的照里面是什么起：bs_slice_const_u8、bs_opt_f32。
- 结构体都先声明（typedef struct X X;）。按值用到的一定把字段写出来；只有指针指着的，pub 的、里面都是 C 说得出来的东西才写，别的（不是 pub 的、
  里面有列表、分配器的）只留名字，C 那边拿着指针当句柄用。自己指自己、互相指着的结构照这样不会没完没了（2027-01-01 以前包里那份把指针指着的都
  展开，碰到就栈溢出；编库那份是另写的一遍，这天并成这一份）。
- 说不出来的签名（u3、#Matrix……）整个函数不写，留一句注释说为什么。
- 声明、字段、枚举的值上面的文档注释跟过来。
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.fmt;
import std.core.hash;
import std.core.collections.{List, HashMap, Set};
import basalt.front.hir;
import basalt.front.types;
import basalt.front.checker.{World};

const Type = types.Type;

/// 给谁用
pub const Use = enum {
    package, // 包里的 C / C++：类型带着模块的名字（cpkg_main_Vec2），不和 C 那边自己的撞
    hooks, // basalt_std.h：只有 std.hooks 的
    library // 编出来的库：类型用短名字（Vec2），函数前面有 dllimport
};

/// 一份头文件的文字。name 是包、库的名字，source 是从哪来的（写在第一行）。包里的、钩子的没有要导出的给空
pub fn c_header(@arena al: mem.Allocator, w: *World, use: Use, name: []const u8, source: []const u8) []const u8 {
    var h = Header{
        .al, .w, .use, .macro = macro_name(al, name), .shapes = .init(al), .calls = .init(al), .order = .init(al),
        .later = .init(al)
    };
    for g in w.globals.items { if (g.is_export and h.picked(g.unit)) h.variable(g); }
    for f in w.functions.items {
        if (f.is_export and f.ty != null and f.body != null and h.picked(f.unit)) h.function(f);
    }
    if (h.calls.items.len == 0 and use != .library) return "";
    h.finish();
    return frame.replace(al, "FILE", name)
        .replace(al, "SOURCE", source)
        .replace(al, "LINKAGE\n", if (use == .library) linkage else "")
        .replace(al, "MACRO", h.macro)
        .replace(al, "BODY\n", fmt.alloc_print(al, $"{h.error_numbers()}{h.names()}{h.shapes.items}{h.calls.items}"));
}

const frame =
    \\/* FILE.h: made by basalt from SOURCE; build again instead of editing it */
    \\#ifndef MACRO_H
    \\#define MACRO_H
    \\
    \\#include <stdbool.h>
    \\#include <stddef.h>
    \\#include <stdint.h>
    \\
    \\LINKAGE
    \\#ifdef __cplusplus
    \\extern "C" {
    \\#endif
    \\
    \\BODY
    \\#ifdef __cplusplus
    \\}
    \\#endif
    \\
    \\#endif
    \\
;

const linkage =
    \\#if defined(_WIN32) && !defined(MACRO_STATIC) /* define MACRO_STATIC when linking the static library */
    \\#define MACRO_API __declspec(dllimport)
    \\#else
    \\#define MACRO_API
    \\#endif
    \\
    \\
;

/// 程序自己的（不是标准库、运行时的）export：要给 C 看的
pub fn own(w: *const World, unit: u32) bool {
    const u = &w.prog.units.items[unit];
    return !u.runtime and !w.prog.is_std(u.package);
}

fn macro_name(al: mem.Allocator, name: []const u8) []const u8 {
    const out = name.to_upper_ascii(al);
    for *c in out { if (!ascii.is_alnum(c.*)) c.* = '_'; }
    return if (out.len == 0 or ascii.is_digit(out[0])) fmt.alloc_print(al, $"LIB_{out}") else out;
}

const Due = struct { t: *Type, always: bool };

const Header = struct {
    @arena al: mem.Allocator,
    w: *World,
    use: Use,
    macro: []const u8,
    shapes: List(u8), // 类型
    calls: List(u8), // 函数、变量
    told: HashMap(*Type, []const u8) = .{}, // 起好的名字
    taken: HashMap([]const u8, *Type) = .{}, // 名字给了谁：两个模块各有一个 Status 时后来的用带模块的名字
    order: List(*Type), // 声明过的结构体，照先后
    full: Set(*Type) = .{}, // 写出来了的
    later: List(Due), // 只有指针指着的：最后再看写不写（always：回调按值收的，一定要写）
    errors: bool = false, // 哪个签名里有错误：写上它们的编号
    why: []const u8 = "", // 哪个类型 C 说不出来、为什么

    fn say(self: *Header, to: *List(u8), s: fmt.Interp) void {
        to.append_slice(fmt.alloc_print(self.al, s));
    }

    fn picked(self: *const Header, unit: u32) bool {
        if (self.use != .hooks) return own(self.w, unit);
        // 只放 std.hooks 的导出：std 里别的 export（测试运行器的 bs_test_main、soft_f128_abi 的 __addtf3 这些）是给生成的代码、运行时用的
        const u = &self.w.prog.units.items[unit];
        return self.w.prog.is_std(u.package) and u.prefix.starts_with("std.hooks");
    }

    fn function(self: *Header, f: *hir.Function) void {
        const sig = f.ty.!.data.function;
        self.why = "";
        var args = List(u8).init(self.al);
        for p, i in sig.params, [0..) {
            const name = if (i < f.decl.params.len and f.decl.params[i].name != "_") f.decl.params[i].name else "";
            const one = self.value(p, safe(self.al, name)) ?? break;
            self.say(&args, $"{if (i == 0) "" else ", "}{one}");
        }
        const line = if (self.why.len != 0) null else self.value(
            sig.ret, fmt.alloc_print(self.al, $"{f.symbol}({if (args.items.len == 0) "void" else args.items})")
        );
        self.declared(f.unit, f.decl.name_span.begin, f.symbol, "", line);
    }

    fn variable(self: *Header, g: *hir.Global) void {
        self.why = "";
        const t = g.ty ?? return;
        self.declared(
            g.unit, g.span.begin, g.symbol, if (g.is_mut) "extern " else "extern const ", self.spell(t, g.symbol)
        );
    }

    fn declared(
        self: *Header, unit: u32, begin: u32, symbol: []const u8, kind: []const u8, line: ?[]const u8
    ) void {
        self.calls.append_slice(self.note(unit, begin, ""));
        const api = if (self.use == .library) fmt.alloc_print(self.al, $"{self.macro}_API ") else "";
        if (line) |x| {
            const head = if (kind.ends_with("const ")) fmt.alloc_print(self.al, $"extern {api}const ")
                else fmt.alloc_print(self.al, $"{kind}{api}");
            self.say(&self.calls, $"{head}{x};\n\n");
        } else self.say(&self.calls, $"/* {symbol}: {self.why}, so it isn't declared here */\n\n");
    }

    // 声明前面的文档注释 → /* … */，没有是空的
    fn note(self: *Header, unit: u32, begin: u32, indent: []const u8) []const u8 {
        const al = self.al;
        const d = self.w.doc_at(al, unit, begin) ?? return "";
        var out = List(u8).init(al);
        out.append_slice(d.summary);
        if (d.body.len != 0) self.say(&out, $"\n\n{d.body}");
        for t, i in d.tags, [0..) {
            self.say(
                &out, $"{if (i == 0) "\n\n" else "\n"}@{t.tag}{if (t.name.len == 0) "" else " "}{t.name} {t.text}"
            );
        }
        const pad = fmt.alloc_print(al, $"\n{indent}   ");
        const text = out.items.trim().replace(al, "*/", "* /").replace(al, "\n", pad)
            .replace(al, fmt.alloc_print(al, $"{pad}\n"), "\n\n"); // 空行不留空格
        return if (text.len == 0) "" else fmt.alloc_print(al, $"{indent}/* {text} */\n");
    }

    fn note_type(self: *Header, t: *Type) []const u8 {
        const n = t.named() ?? return "";
        return if (n.name_span.end == 0) "" else self.note(n.unit, n.name_span.begin, "");
    }

    fn no(self: *Header, t: *Type, why: []const u8) ?[]const u8 {
        if (self.why.len == 0) self.why = fmt.alloc_print(
            self.al, $"{types.type_name(self.al, t)} {if (why.len == 0) "has no C spelling" else why}"
        );
        return null;
    }

    // ------------------------------------------------------------ 怎么写

    // 参数、返回值：数组在 C 里按值传不了（写成参数就成了指针）
    fn value(self: *Header, t: *Type, name: []const u8) ?[]const u8 {
        return if (t.data == .array) self.no(t, "goes to C by pointer") else self.spell(t, name);
    }

    /// C 的声明：类型 t、名字（或者 名字(参数)、*名字）是 name。C 说不出来的是 null（why 记着是哪个）
    fn spell(self: *Header, t: *Type, name: []const u8) ?[]const u8 {
        if (t.data is .array a) return self.spell(a.elem, fmt.alloc_print(self.al, $"{name}[{a.len}]"));
        if (behind(t)) |p| return self.pointer(p, name);
        const base = self.base(t) ?? return null;
        return if (name.len == 0) base else fmt.alloc_print(self.al, $"{base} {name}");
    }

    fn pointer(self: *Header, p: types.PointerInfo, name: []const u8) ?[]const u8 {
        const al = self.al;
        if (p.elem.data is .function sig) {
            var args = List(u8).init(al);
            for x, i in sig.params, [0..) {
                const one = self.far(x, "") ?? return null;
                self.say(&args, $"{if (i == 0) "" else ", "}{one}");
            }
            return self.far(
                sig.ret, fmt.alloc_print(al, $"(*{name})({if (args.items.len == 0) "void" else args.items})")
            );
        }
        const hold = fmt.alloc_print(al, $"{if (p.is_const) "const " else ""}{if (p.is_volatile) "volatile " else ""}");
        // 指着指针的：const 跟着里面那个 *（const char *const *x），写在最前面说的就是字了
        if (behind(p.elem)) |q| return self.pointer(q, fmt.alloc_print(al, $"{hold}*{name}"));
        if (p.elem.data == .array) { // 指着数组的：括起来，不然是指针的数组
            const was = self.why;
            if (self.spell(p.elem, fmt.alloc_print(al, $"(*{name})"))) |x| return fmt.alloc_print(al, $"{hold}{x}");
            self.why = was;
            return fmt.alloc_print(al, $"{hold}void *{name}");
        }
        return fmt.alloc_print(al, $"{hold}{self.pointee(p)} *{name}");
    }

    // 指针指着的叫什么：结构体只要先有名字；C 说不出来的写 void
    fn pointee(self: *Header, p: types.PointerInfo) []const u8 {
        if (p.zero_end and p.elem.data is .int i and i.bits == 8 and !i.is_signed) return "char"; // [*:0]const u8：C 的字符串
        if (types.type_name(self.al, p.elem) == "anyopaque") return "void";
        if (aggregate(p.elem)) return self.handle(p.elem, false);
        const was = self.why;
        const x = self.base(p.elem);
        self.why = was;
        return x ?? "void";
    }

    // 函数指针的参数、返回值：结构体只要先有名字，可 C 要写得出这样的函数，所以里面一定要写
    fn far(self: *Header, t: *Type, name: []const u8) ?[]const u8 {
        if (!aggregate(t)) return self.value(t, name);
        const base = self.handle(t, true);
        return if (name.len == 0) base else fmt.alloc_print(self.al, $"{base} {name}");
    }

    // 不带名字就写得出来的类型
    fn base(self: *Header, t: *Type) ?[]const u8 {
        switch (t.data) {
            .void_, .noreturn => return "void",
            .bool_ => return "bool",
            .int => |i| {
                if (i.is_size) return if (i.is_signed) "ptrdiff_t" else "size_t";
                if (i.bits in .{ 8, 16, 32, 64 })
                    return fmt.alloc_print(self.al, $"{if (i.is_signed) "" else "u"}int{i.bits}_t");
                if (i.bits == 128 and self.has_int128()) return if (i.is_signed) "__int128" else "unsigned __int128";
                return self.no(t, "");
            },
            .float => |f| return self.float(f) ?? self.no(t, ""),
            .error_set => {
                self.errors = true;
                return "bs_err";
            },
            .enum_ => |e| return self.enumeration(t, e),
            .vector => |v| return self.vector(t, v),
            .struct_ => |s| if (s.backing) |b| return self.base(b), // packed struct：就是它底下的整数
            else => {},
        }
        return if (aggregate(t)) self.whole(t) else self.no(t, "");
    }

    fn float(self: *const Header, f: types.FloatKind) ?[]const u8 {
        const to = self.w.opts.target;
        return switch (f) {
            .f16 => "_Float16",
            .bf16 => "__bf16",
            .f32 => "float",
            .f64 => "double",
            .f80 => if (to.is_x86()) "long double" else null,
            .f128 => if (to.is_x86() or to.arch == .powerpc64le) "__float128"
                else if (to.is_windows() or to.os == .macos or to.arch == .armv7) null // 那边的 long double 就是 double
                else "long double",
        };
    }

    // 32 位的目标上 clang 没有 __int128（wasm 的有）
    fn has_int128(self: *const Header) bool {
        return self.w.types.layout.ptr == 8 or self.w.opts.target.is_wasm();
    }

    fn enumeration(self: *Header, t: *Type, e: *types.EnumInfo) ?[]const u8 {
        const al = self.al;
        const tag = self.base(e.tag ?? return self.no(t, "")) ?? return null;
        const name = self.name_of(t);
        if (self.full.contains(t)) return name;
        self.full.put(al, t);
        // 都放得进 int 的写成 enum，有放不下的写成宏
        const small = e.members.items.all(|m| => m.value >= -0x8000_0000 and m.value <= 0x7fff_ffff);
        var out = List(u8).init(al);
        self.say(&out, $"{self.note_type(t)}typedef {tag} {name};\n");
        const last = e.members.items.len;
        if (small and last != 0) out.append_slice("enum {\n");
        for m, i in e.members.items, [1..) {
            const one = fmt.alloc_print(al, $"{name}_{plain_word(al, m.name)}");
            out.append_slice(self.note(e.named.unit, m.span.begin, if (small) "    " else ""));
            if (small) self.say(&out, $"    {one} = {m.value}{if (i == last) "" else ","}\n")
            else self.say(&out, $"#define {one} (({name}){m.value}{if (m.value < 0) "LL" else "ULL"})\n");
        }
        if (small and last != 0) out.append_slice("};\n");
        self.put(name, out.items);
        return name;
    }

    // clang 的 ext_vector_type：大小、对齐和 LLVM 的 <N x T> 一样
    fn vector(self: *Header, t: *Type, v: types.VectorInfo) ?[]const u8 {
        if (v.rows > 0) return self.no(t, "goes to C by pointer (column-major elements)");
        if (v.elem.data == .bool_)
            return self.no(t, "has no C type (clang packs bool vectors into bits; use #Vector(N, u8))");
        const e = self.base(v.elem) ?? return null;
        const name = fmt.alloc_print(self.al, $"bs_vec{v.len}_{types.type_name(self.al, v.elem)}");
        if (!self.full.contains(t)) {
            self.full.put(self.al, t);
            self.put(
                name, fmt.alloc_print(self.al, $"typedef {e} {name} __attribute__((ext_vector_type({v.len})));\n")
            );
        }
        return name;
    }

    // ------------------------------------------------------------ 结构体

    // 先有名字就行的：里面的排到最后再看写不写
    fn handle(self: *Header, t: *Type, always: bool) []const u8 {
        if (!self.full.contains(t) and (always or !self.told.contains(t))) self.later.push(.{ .t, .always });
        return self.declare(t);
    }

    fn declare(self: *Header, t: *Type) []const u8 {
        const known = self.told.contains(t);
        const name = self.name_of(t);
        if (!known) self.order.push(t);
        return name;
    }

    // 排着的都写出来：写的时候又会排上新的
    fn finish(self: *Header) void {
        var i: usize = 0;
        while (i < self.later.items.len) {
            const x = self.later.items[i];
            i += 1;
            if (x.always or self.shown(x.t)) _ = self.whole(x.t); // 里面有 C 说不出来的：只留名字
        }
    }

    // 只有指针指着的，要不要给外面看里面
    fn shown(self: *Header, t: *Type) bool {
        if (!self.plain(t, 8)) return false;
        const n = t.named() ?? return true;
        if (n.env != null or n.unit >= self.w.mods.len) return true;
        for s in self.w.mods[n.unit].symbols.items {
            if (s.ty == t and !s.is_import) return s.is_pub;
        }
        return true;
    }

    // 里面按值放着的全是 C 那边也说得通的：数、指针、枚举、它们的数组和结构体。列表、分配器、闭包写得出来，C 那边没法用
    fn plain(self: *Header, t: *Type, depth: u32) bool {
        if (depth == 0) return false;
        return switch (t.data) {
            .int => |i| i.bits in .{ 8, 16, 32, 64 } or i.bits == 128 and self.has_int128(),
            .float => |f| self.float(f) != null,
            .bool_, .pointer, .error_set, .void_, .slice => true,
            .enum_ => |e| if (e.tag) |x| self.plain(x, depth - 1) else false,
            .optional => |o| self.plain(o, depth - 1),
            .array => |a| self.plain(a.elem, depth - 1),
            .vector => |v| v.rows == 0 and v.elem.data != .bool_,
            .struct_ => |s| s.backing != null
                or s.gpu == 0
                and s.fields.items.len != 0
                and (s.structural() or self.use == .hooks or own(self.w, s.named.unit))
                and s.fields.items.all(|f| => self.plain(f.ty, depth - 1)),
            .union_ => |u| u.variants.items.all(|v| => self.plain(v.payload, depth - 1)),
            else => false
        };
    }

    // 里面写出来，给名字；写不出来是 null
    fn whole(self: *Header, t: *Type) ?[]const u8 {
        if (self.full.contains(t)) return self.declare(t);
        const body = self.inside(t) ?? return null;
        const attr = if (t.data is .struct_ s) (if (s.byte_packed) " __attribute__((packed))"
            else if (s.align != 0) fmt.alloc_print(self.al, $" __attribute__((aligned({s.align})))") else "") else "";
        const name = self.declare(t);
        self.full.put(self.al, t);
        self.put(name, fmt.alloc_print(self.al, $"{self.note_type(t)}struct{attr} {name} {{\n{body}}};\n"));
        return name;
    }

    fn inside(self: *Header, t: *Type) ?[]const u8 {
        const al = self.al;
        switch (t.data) {
            .optional => |o| return fmt.alloc_print(
                al, $"    {self.spell(o, "value") ?? return null};\n    bool has;\n"
            ), // { T, i8 }
            .error_union => |u| {
                self.errors = true;
                return fmt.alloc_print(al, $"    {self.spell(u.payload, "value") ?? return null};\n    bs_err err;\n"); // { T, i16 }
            },
            .slice => |s| {
                const p = self.pointer(
                    .{ .elem = s.elem, .is_const = s.is_const, .many = true, .zero_end = false }, "ptr"
                ) ?? return null;
                return fmt.alloc_print(al, $"    {p};\n    size_t len;\n");
            },
            .interface_, .closure => return "    void *a;\n    void *b;\n", // 两个指针
            .union_ => |u| { // { 标签, 载荷 }：载荷是各变体的 union
                var out = List(u8).init(al);
                self.say(&out, $"    {self.spell(u.tag ?? return self.no(t, ""), "tag") ?? return null};\n");
                if (!u.variants.items.all(|v| => v.payload.data == .void_)) {
                    out.append_slice("    union {\n");
                    for v in u.variants.items {
                        if (v.payload.data == .void_) continue;
                        self.say(&out, $"        {self.spell(v.payload, safe(al, v.name)) ?? return null};\n");
                    }
                    out.append_slice("    } payload;\n");
                }
                return out.items;
            },
            .struct_ => |s| {
                if (s.gpu != 0) return self.no(t, "is laid out for the GPU, not the way C does it");
                var out = List(u8).init(al);
                for f, i in s.fields.items, [0..) {
                    if (f.ty.data == .void_) continue; // void 的字段不占地方
                    const name = if (s.shape == .tuple) fmt.alloc_print(al, $"f{i}") else safe(al, f.name);
                    const line = self.spell(f.ty, name) ?? return null;
                    if (!s.structural()) out.append_slice(self.note(s.named.unit, f.span.begin, "    "));
                    const attr = if (f.align == 0) "" else fmt.alloc_print(al, $" __attribute__((aligned({f.align})))");
                    self.say(&out, $"    {line}{attr};\n");
                }
                return out.items;
            },
            else => return self.no(t, ""),
        }
    }

    // ------------------------------------------------------------ 名字

    // 一段类型的定义。bs_ 开头的（切片、可空的、std 的）几份头文件里一样：包一层 #ifndef，一起 include 不重复定义
    fn put(self: *Header, name: []const u8, text: []const u8) void {
        if (name.starts_with("bs_"))
            self.say(&self.shapes, $"#ifndef BS_DEF_{name}\n#define BS_DEF_{name}\n{text}#endif\n\n")
        else self.say(&self.shapes, $"{text}\n");
    }

    // typedef struct X X;（都在最前面：谁先谁后都指得着）。里面不给看的，说明写在这里
    fn names(self: *Header) []const u8 {
        var out = List(u8).init(self.al);
        for t in self.order.items {
            const name = self.name_of(t);
            self.say(&out, $"{if (self.full.contains(t)) "" else self.note_type(t)}typedef struct {name} {name};\n");
        }
        if (out.items.len != 0) out.push('\n');
        return out.items;
    }

    // 整个程序的错误名，按名字排（编号从 1 起，同生成时）。钩子里的宏（BS_ERR_TRACE）总用得着，别的哪个签名里有错误才写
    fn error_numbers(self: *Header) []const u8 {
        if (!self.errors and self.use != .hooks) return "";
        var found = List([]const u8).init(self.al);
        var it = self.w.error_names.iter();
        while (it.next()) |n| found.push(n);
        found.items.sort();
        var out = List(u8).init(self.al);
        out.append_slice("typedef uint16_t bs_err; /* an error's number; 0 means no error */\n");
        for n, i in found.items, [1..) { self.say(&out, $"#define BS_ERR_{n} {i}\n"); }
        out.push('\n');
        return out.items;
    }

    fn name_of(self: *Header, t: *Type) []const u8 {
        if (self.told.get(t)) |n| return n;
        var name = self.word(t, self.use != .library);
        if (self.taken.get(name)) |other| { if (other != t) name = self.word(t, true); }
        self.told.put(self.al, t, name);
        self.taken.put(self.al, name, t);
        return name;
    }

    // 声明过的照名字：long 带着模块（cpkg.main.Vec2 → cpkg_main_Vec2），短的是 Vec2、Config_server（套在里面的）；std 的总是 bs_ 加最后一段
    //（std.core.mem.Allocator → bs_Allocator；泛型实例的实参里的 . 不算段）。编译器造的照里面是什么起
    fn word(self: *Header, t: *Type, long: bool) []const u8 {
        const al = self.al;
        if (t.data is .interface_ i) return std_name(al, i.name) ?? plain_word(al, i.name);
        if (t.named()) |n| if (n.name.len != 0) {
            const full = if (n.alias.len != 0) n.alias else n.name;
            return std_name(al, full) ?? plain_word(al, if (long or n.alias.len != 0) full else n.display);
        };
        switch (t.data) {
            .slice => |s| return fmt.alloc_print(al, $"bs_slice_{if (s.is_const) "const_" else ""}{self.part(s.elem)}"),
            .optional => |o| return fmt.alloc_print(al, $"bs_opt_{self.part(o)}"),
            .error_union => |u| return fmt.alloc_print(al, $"bs_res_{self.part(u.payload)}"),
            .closure => return fmt.alloc_print(
                al, $"bs_closure_{hash.xxh64(types.type_name(al, t), 0) & 0xffffffff:X}"
            ),
            .pointer => |p| return fmt.alloc_print(al, $"{if (p.is_const) "const_" else ""}ptr_{self.part(p.elem)}"),
            .array => |a| return fmt.alloc_print(al, $"arr{a.len}_{self.part(a.elem)}"),
            .struct_ => |s| { // 元组、没起名字的
                var out = List(u8).init(al);
                out.append_slice(if (s.shape == .tuple) "bs_tuple" else "bs_anon");
                for f in s.fields.items {
                    self.say(
                        &out,
                        $"{if (s.shape == .tuple) "" else "_"}{if (s.shape == .tuple) "" else f.name}_{self.part(f.ty)}"
                    );
                }
                return plain_word(al, out.items);
            },
            else => return plain_word(al, types.type_name(al, t)),
        }
    }

    // 拼进别的名字里的一段：太长的（一层套一层）换成散列
    fn part(self: *Header, t: *Type) []const u8 {
        const w = if (self.told.get(t)) |n| n else self.word(t, self.use != .library);
        return if (w.len <= 48) w else fmt.alloc_print(self.al, $"{hash.xxh64(w, 0):X}");
    }
};

// 指针、可空的指针：指着什么
fn behind(t: *const Type) ?types.PointerInfo {
    if (t.data is .pointer p) return p;
    if (t.data is .optional o and o.data is .pointer p) return p;
    return null;
}

// C 那边是一个 struct 的
fn aggregate(t: *const Type) bool {
    return switch (t.data) {
        .struct_ => |s| s.backing == null,
        .union_, .slice, .interface_, .closure, .error_union => true,
        .optional => behind(t) == null,
        else => false,
    };
}

fn std_name(al: mem.Allocator, sym: []const u8) ?[]const u8 {
    if (!sym.starts_with("std.")) return null;
    const open = sym.index_of("(") ?? sym.len;
    const dot = sym[0..open].last_index_of(".") ?? 0;
    return fmt.alloc_print(al, $"bs_{plain_word(al, sym[dot + 1 ..])}");
}

fn plain_word(al: mem.Allocator, s: []const u8) []const u8 {
    const out = mem.dupe(al, u8, s);
    for *c in out { if (!ascii.is_alnum(c.*)) c.* = '_'; }
    return out;
}

// 参数、字段的名字是 C / C++ 的关键字时后面加 _（basalt 里 new、class 这些是普通的名字）
fn safe(al: mem.Allocator, name: []const u8) []const u8 {
    const taken = [_][]const u8{
        "alignas", "alignof", "and", "asm", "auto", "bool", "break", "case", "catch", "char", "class", "const",
        "constexpr",
        "continue", "default", "delete", "do", "double", "else", "enum", "explicit", "export", "extern", "false",
        "float",
        "for", "friend", "goto", "if", "inline", "int", "long", "mutable", "namespace", "new", "not", "nullptr",
        "operator",
        "or", "private", "protected", "public", "register", "restrict", "return", "short", "signed", "sizeof", "static",
        "struct", "switch", "template", "this", "throw", "true", "try", "typedef", "typename", "typeof", "union",
        "unsigned",
        "using", "virtual", "void", "volatile", "wchar_t", "while", "xor",
    };
    return if (taken[0..].contains(name)) fmt.alloc_print(al, $"{name}_") else name;
}

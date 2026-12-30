//*
编成库时给 C、C++（Python 的 cffi、C# 的 P/Invoke 照着抄）用的头文件：程序自己的 export 函数、@export 的变量，和它们用到的类型（2026-12-29，自己定的）。

- 类型照依赖的先后写：结构体照字段写全；里面有 C 说不出来的（列表、分配器、带标签的联合）只前置声明，C 那边拿着指针当句柄用。
- 枚举写成它的整数类型加一串常量（Kind、Kind_circle）：C 的 enum 多大由编译器定，对不上。
- 说不出来的签名（可空的数、闭包……）整个函数不写，留一句注释说为什么。
- 声明前面的文档注释跟过来。
*//

import std.core.collections.{List, Set};
import std.core.fmt;
import std.core.mem;
import std.core.text.{LineIndex, ascii};
import basalt.front.hir;
import basalt.front.checker.{World};
import basalt.front.types;
import basalt.syntax.doc;

/// stem 是库的名字（shapes），source 是从哪个文件来的
pub fn c_header(@arena al: mem.Allocator, w: *World, stem: []const u8, source: []const u8) []const u8 {
    var h = Header{
        .al, .w, .macro = macro_name(al, stem), .shapes = .init(al), .calls = .init(al), .seen = .{}, .full = .{}
    };
    for g in w.globals.items { if (g.is_export and own(w, g.unit)) h.variable(g); }
    for f in w.functions.items { if (f.is_export and own(w, f.unit)) h.function(f); }
    return frame.replace(al, "STEM.h", fmt.alloc_print(al, $"{stem}.h"))
        .replace(al, "SOURCE", source)
        .replace(al, "MACRO", h.macro)
        .replace(al, "BODY\n", fmt.alloc_print(al, $"{h.shapes.items}{h.calls.items}"));
}

const frame =
    \\/* STEM.h: made by basalt from SOURCE; build the library again instead of editing it */
    \\#ifndef MACRO_H
    \\#define MACRO_H
    \\
    \\#include <stdbool.h>
    \\#include <stddef.h>
    \\#include <stdint.h>
    \\
    \\#if defined(_WIN32) && !defined(MACRO_STATIC) /* define MACRO_STATIC when linking the static library */
    \\#define MACRO_API __declspec(dllimport)
    \\#else
    \\#define MACRO_API
    \\#endif
    \\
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

/// 程序自己的（不是标准库、运行时的）export：要从库里露出去的
pub fn own(w: *const World, unit: u32) bool {
    const u = &w.prog.units.items[unit];
    return !u.runtime and !w.prog.is_std(u.package);
}

fn macro_name(al: mem.Allocator, stem: []const u8) []const u8 {
    const out = stem.to_upper_ascii(al);
    for *c in out { if (!ascii.is_alnum(c.*)) c.* = '_'; }
    return if (out.len == 0 or ascii.is_digit(out[0])) fmt.alloc_print(al, $"LIB_{out}") else out;
}

/// 链上静态库的程序还要链的系统库（动态库自己带着）
pub fn system_libs(t: platform.Target) []const []const u8 {
    if (t.is_windows()) return &.{ "-lsynchronization", "-lws2_32", "-lcrypt32", "-lntdll" };
    return if (t.os == .macos) &.{} else &.{ "-lm", "-lpthread", "-ldl" };
}

const Header = struct {
    @arena al: mem.Allocator,
    w: *World,
    macro: []const u8,
    shapes: List(u8), // 类型
    calls: List(u8), // 函数、变量
    seen: Set(*types.Type), // 声明过的
    full: Set(*types.Type), // 写全了的结构体
    slices: Set([]const u8) = .{},
    why: []const u8 = "", // 哪个类型 C 说不出来

    fn say(self: *Header, to: *List(u8), s: fmt.Interp) void {
        to.append_slice(fmt.alloc_print(self.al, s));
    }

    fn function(self: *Header, f: *hir.Function) void {
        const sig = f.ty.!.data.function;
        self.why = "";
        var args = List(u8).init(self.al);
        for p, i in sig.params, [0..) {
            const name = if (i < f.decl.params.len and f.decl.params[i].name != "_") f.decl.params[i].name else "";
            const one = self.spell(p, safe(self.al, name)) ?? break;
            self.say(&args, $"{if (i == 0) "" else ", "}{one}");
        }
        const head = if (self.why.len == 0) self.spell(
            sig.ret, fmt.alloc_print(self.al, $"{f.symbol}({if (args.items.len == 0) "void" else args.items})")
        ) else null;
        self.words(f.unit, f.decl.name_span.begin);
        if (head) |line| self.say(&self.calls, $"{self.macro}_API {line};\n\n")
        else self.say(&self.calls, $"/* {f.symbol}: {self.why} has no C spelling, so it isn't declared here */\n\n");
    }

    fn variable(self: *Header, g: *hir.Global) void {
        self.why = "";
        const t = g.ty ?? return;
        const line = self.spell(t, g.symbol);
        self.words(g.unit, g.span.begin);
        if (line) |x| self.say(&self.calls, $"extern {self.macro}_API {if (g.is_mut) "" else "const "}{x};\n\n")
        else self.say(&self.calls, $"/* {g.symbol}: {self.why} has no C spelling, so it isn't declared here */\n\n");
    }

    // 声明前面的文档注释
    fn words(self: *Header, unit: u32, begin: u32) void {
        const text = self.said(unit, begin);
        if (text.len != 0) self.say(&self.calls, $"/* {text} */\n");
    }

    fn said(self: *Header, unit: u32, begin: u32) []const u8 {
        const lines = LineIndex.init(self.al, self.w.prog.units.items[unit].text);
        const d = doc.doc_before(self.al, &lines, begin) ?? return "";
        return d.summary.replace(self.al, "*/", "* /").replace(self.al, "\n", "\n   ");
    }

    fn same_line(self: *Header, unit: u32, a: u32, b: u32) bool {
        const text = self.w.prog.units.items[unit].text;
        return a <= b and b <= text.len and !text[a..b].contains("\n");
    }

    fn no(self: *Header, t: *types.Type) ?[]const u8 {
        if (self.why.len == 0) self.why = types.type_name(self.al, t);
        return null;
    }

    /// C 的声明：类型 t、名字（或者 名字(参数)、*名字）是 name。C 说不出来的是 null（why 记着是哪个）
    fn spell(self: *Header, t: *types.Type, name: []const u8) ?[]const u8 {
        return switch (t.data) {
            .array => |a| self.spell(a.elem, fmt.alloc_print(self.al, $"{name}[{a.len}]")),
            .pointer => |p| self.pointer(p, name),
            .optional => |o| if (o.data is .pointer p) self.pointer(p, name) else self.no(t),
            else => {
                const base = self.base(t) ?? return null;
                return if (name.len == 0) base else fmt.alloc_print(self.al, $"{base} {name}");
            }
        };
    }

    fn pointer(self: *Header, p: types.PointerInfo, name: []const u8) ?[]const u8 {
        const al = self.al;
        if (p.elem.data is .function sig) {
            var args = List(u8).init(al);
            for x, i in sig.params, [0..) {
                const one = self.spell(x, "") ?? return null;
                self.say(&args, $"{if (i == 0) "" else ", "}{one}");
            }
            return self.spell(
                sig.ret, fmt.alloc_print(al, $"(*{name})({if (args.items.len == 0) "void" else args.items})")
            );
        }
        const hold = if (p.is_const) "const " else "";
        if (p.elem.data == .array) { // 指着数组的：括起来，不然是指针的数组
            const x = self.spell(p.elem, fmt.alloc_print(al, $"(*{name})")) ?? return null;
            return fmt.alloc_print(al, $"{hold}{x}");
        }
        const base = if (p.elem.data == .int
            and p.elem.data.int.bits == 8
            and !p.elem.data.int.is_signed
            and p.zero_end) "char"
            else if (p.elem.named()) |n| (if (n.display == "anyopaque") "void" else self.handle(p.elem) ?? return null)
            else self.spell(p.elem, "") ?? return null;
        const x = fmt.alloc_print(al, $"{base}{if (base.ends_with("*")) "" else " "}*{name}");
        return if (base.ends_with("*") and p.is_const) x.replace(al, "**", "*const *")
            else fmt.alloc_print(al, $"{hold}{x}");
    }

    // 指针指着的结构体：说得出来的写全，说不出来的只前置声明
    fn handle(self: *Header, t: *types.Type) ?[]const u8 {
        if (t.data != .struct_ and t.data != .union_) return self.base(t);
        if (self.plain(t, 8)) return self.base(t);
        const name = self.type_name(t);
        if (!self.seen.contains(t)) {
            self.seen.put(self.al, t);
            self.say(&self.shapes, $"typedef struct {name} {name};\n\n");
        }
        return name;
    }

    // 按值写得出来的：全是数、指针、枚举、它们的数组和结构体，不是标准库的
    fn plain(self: *Header, t: *types.Type, depth: u32) bool {
        if (depth == 0) return false;
        return switch (t.data) {
            .int => |i| i.bits in .{ 8, 16, 32, 64 },
            .float => |f| f in .{ types.FloatKind.f32, types.FloatKind.f64 },
            .bool_, .pointer => true,
            .enum_ => |e| if (e.tag) |x| self.plain(x, depth - 1) else false,
            .optional => |o| o.data == .pointer,
            .array => |a| self.plain(a.elem, depth - 1),
            .slice => |s| self.plain(s.elem, depth - 1),
            .struct_ => |s| s.shape == .declared and !s.byte_packed and s.align == 0 and s.fields.items.len != 0
                and own(self.w, s.named.unit)
                and s.fields.items.all(|f| => f.align == 0 and f.ty.data != .function and self.plain(f.ty, depth - 1)),
            else => false
        };
    }

    // 不带名字就写得出来的类型
    fn base(self: *Header, t: *types.Type) ?[]const u8 {
        return switch (t.data) {
            .void_, .noreturn => "void",
            .bool_ => "bool",
            .int => |i| if (i.is_size) (if (i.is_signed) "ptrdiff_t" else "size_t")
                else if (i.bits in .{ 8, 16, 32, 64 }) fmt.alloc_print(
                    self.al, $"{if (i.is_signed) "" else "u"}int{i.bits}_t"
                )
                else self.no(t),
            .float => |f| switch (f) { .f32 => "float", .f64 => "double", else => self.no(t) },
            .enum_ => |e| self.enumeration(t, e),
            .struct_ => |s| if (s.backing) |b| self.base(b)
                else if (self.plain(t, 8)) self.structure(t, s)
                else self.no(t),
            .slice => |s| self.slice(t, s),
            else => self.no(t)
        };
    }

    fn enumeration(self: *Header, t: *types.Type, e: *types.EnumInfo) ?[]const u8 {
        const tag = self.base(e.tag ?? return self.no(t)) ?? return self.no(t);
        const name = self.type_name(t);
        if (self.seen.contains(t)) return name;
        self.seen.put(self.al, t);
        self.note(&e.named, "");
        self.say(&self.shapes, $"typedef {tag} {name};\nenum {{\n");
        for m, i in e.members.items, [0..) {
            self.say(&self.shapes, $"    {name}_{m.name} = {m.value}{if (i + 1 == e.members.items.len) "" else ","}\n");
        }
        self.shapes.append_slice("};\n\n");
        return name;
    }

    fn structure(self: *Header, t: *types.Type, s: *types.StructInfo) ?[]const u8 {
        const name = self.type_name(t);
        if (self.full.contains(t)) return name;
        self.full.put(self.al, t); // 字段里指回自己的：下面先有前置声明
        var fields = List(u8).init(self.al);
        for *f in s.fields.items {
            const said = if (self.same_line(s.named.unit, s.named.name_span.begin, f.span.begin)) "" // 一行写完的：那句说的是整个结构体
                else self.said(s.named.unit, f.span.begin);
            if (said.len != 0) self.say(&fields, $"    /* {said} */\n");
            const line = self.spell(f.ty, safe(self.al, f.name)) ?? return null;
            self.say(&fields, $"    {line};\n");
        }
        self.note(&s.named, "");
        if (!self.seen.contains(t)) self.say(&self.shapes, $"typedef struct {name} {name};\n");
        self.seen.put(self.al, t);
        self.say(&self.shapes, $"struct {name} {{\n{fields.items}}};\n\n");
        return name;
    }

    // []T：指针和长度两个
    fn slice(self: *Header, t: *types.Type, s: types.SliceInfo) ?[]const u8 {
        const elem = self.spell(s.elem, "") ?? return self.no(t);
        const name = fmt.alloc_print(self.al, $"bs_{if (s.is_const) "" else "mut_"}slice_{plain_word(self.al, elem)}");
        if (!self.slices.contains(name)) {
            self.slices.put(self.al, name);
            self.say(
                &self.shapes,
                $"typedef struct {name} {{\n    {if (s.is_const) "const " else ""}{elem} *ptr;\n    size_t len;\n}} {name};\n\n"
            );
        }
        return name;
    }

    fn note(self: *Header, n: *const types.Named, lead: []const u8) void {
        const said = self.said(n.unit, n.name_span.begin);
        if (said.len != 0) self.say(&self.shapes, $"{lead}/* {said} */\n");
    }

    // C 里叫什么：Config.server 写成 Config_server，泛型的实例用它的别名
    fn type_name(self: *Header, t: *types.Type) []const u8 {
        const n = t.named().!;
        return plain_word(self.al, if (n.alias.len != 0) n.alias else n.display);
    }
};

fn plain_word(al: mem.Allocator, s: []const u8) []const u8 {
    const out = mem.dupe(al, u8, s);
    for *c in out { if (!ascii.is_alnum(c.*)) c.* = '_'; }
    return out;
}

// C、C++ 的关键字后面加一个 _
fn safe(al: mem.Allocator, name: []const u8) []const u8 {
    const taken = [_][]const u8{
        "auto", "char", "class", "default", "delete", "do", "double", "enum", "explicit", "extern", "float", "friend",
        "goto", "inline", "int", "long", "namespace", "new", "operator", "private", "protected", "public", "register",
        "restrict", "short", "signed", "sizeof", "static", "struct", "template", "this", "typedef", "typename", "union",
        "unsigned", "using", "virtual", "void", "volatile", "while"
    };
    return if (taken.contains(name)) fmt.alloc_print(al, $"{name}_") else name;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.io;
import std.io.process;
import std.sys;
import basalt.platform.target as platform;
import basalt.platform.toolchain;
import .index.{build, free_result};

test const lib_source =
    \\import std.core.collections.{List};
    \\import std.core.mem;
    \\
    \\/// 图形的种类
    \\pub const Kind = enum(i32) { circle, rect };
    \\pub const Shape = struct {
    \\    kind: Kind,
    \\    /// 宽
    \\    w: f64,
    \\    ends: [2]f32
    \\};
    \\pub const Bag = struct { shapes: List(Shape) };
    \\
    \\/// 新的一袋
    \\export fn bag_new() ?*Bag {
    \\    const b = mem.create(mem.c_allocator(), Bag);
    \\    b.* = .{ .shapes = .init(mem.c_allocator()) };
    \\    return b;
    \\}
    \\export fn bag_free(b: *Bag) void { b.shapes.deinit(); mem.destroy(mem.c_allocator(), b); }
    \\export fn bag_add(b: *Bag, s: *const Shape) i32 { b.shapes.push(s.*); return b.shapes.items.len as i32; }
    \\export fn bag_each(b: *const Bag, each: *fn (?*anyopaque, *const Shape) bool, ctx: ?*anyopaque) void {
    \\    for *s in b.shapes.items { if (!each(ctx, s)) return; }
    \\}
    \\export fn text_len(text: []const u8, default: [*:0]const u8) usize { return if (text.len != 0) text.len else default[0]; }
    \\export fn odd(n: ?i32) i32 { return n ?? 0; }
    \\@export("bag_version")
    \\pub const version: i32 = 3;
    \\
;

test const use_source =
    \\#include "HEADER"
    \\#include <stdio.h>
    \\static bool each(void *ctx, const Shape *s) { *(double *)ctx += s->w + s->ends[1]; return s->w < 5; }
    \\int main(void) {
    \\    Bag *b = bag_new();
    \\    for (int i = 0; i < 100; i++) {
    \\        Shape s = { i % 2 ? Kind_rect : Kind_circle, i, { 0, 0.5f } };
    \\        bag_add(b, &s);
    \\    }
    \\    double sum = 0;
    \\    bag_each(b, each, &sum);
    \\    bs_slice_uint8_t t = { (const uint8_t *)"four", 4 }, none = { 0, 0 };
    \\    printf("%.1f %d %d %d\n", sum, bag_version, (int)text_len(t, "x"), (int)text_len(none, "A"));
    \\    bag_free(b);
    \\    return 0;
    \\}
    \\
;

test "库：头文件里的类型照依赖写、说不出来的只留句柄；动态的载得进来，静态的 C 程序链得上、叫得动" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const dir = toolchain.compiler_dir(al) ?? return; // 不经 basalt 跑时没有工具链
    const tc = toolchain.find(al, dir) ?? return error.not_found;
    const fs = io.blocking();
    var tmp = try io.TempDir.create(a, "basalt-library-test");
    defer tmp.deinit();
    const source = tmp.file(al, "bag.bsl");
    try io.write_file(fs, source, lib_source);
    const shared = tmp.file(al, platform.host.library_name(al, "bag", true));
    const r = build(a, source, .{
        .out_dir = tmp.file(al, "out"),
        .output = shared,
        .library = .shared,
        .quiet = true
    });
    defer free_result(a, r);
    try #expect(r.ok);
    const h = try io.read_file(fs, al, tmp.file(al, "bag.h"));
    for part in [_][]const u8{
        "typedef struct Bag Bag;\n", "/* 图形的种类 */\ntypedef int32_t Kind;\nenum {\n    Kind_circle = 0,",
        "struct Shape {\n    Kind kind;\n    /* 宽 */\n    double w;\n    float ends[2];\n};",
        "/* 新的一袋 */\nBAG_API Bag *bag_new(void);", "BAG_API int32_t bag_add(Bag *b, const Shape *s);",
        "BAG_API void bag_each(const Bag *b, bool (*each)(void *, const Shape *), void *ctx);",
        "BAG_API size_t text_len(bs_slice_uint8_t text, const char *default_);",
        "/* odd: ?i32 has no C spelling, so it isn't declared here */", "extern BAG_API const int32_t bag_version;"
    } { if (!h.contains(part)) { io.eprintln($"missing: {part}\n{h}"); return error.missing; } }
    var lib = try sys.Library.open(shared);
    defer lib.deinit();
    const version = try lib.require(*const i32, "bag_version");
    const fresh = try lib.require(*fn () ?*anyopaque, "bag_new");
    const free = try lib.require(*fn (*anyopaque) void, "bag_free");
    try #expect(version.* == 3 and lib.symbol(*fn () void, "bs_rt_library") == null); // 运行时的不露出来
    free(fresh() ?? return error.no_bag);
    // 静态的：同一份头文件，编一个 C 程序链上它
    const fixed = tmp.file(al, "libbagged.a");
    const q = build(a, source, .{
        .out_dir = tmp.file(al, "out"),
        .output = fixed,
        .library = .archive,
        .quiet = true
    });
    defer free_result(a, q);
    try #expect(q.ok);
    try io.write_file(fs, tmp.file(al, "use.c"), use_source.replace(al, "HEADER", "bagged.h"));
    const program = tmp.file(al, $"use{io.path.exe_suffix}");
    var argv = List([]const u8).init(al);
    argv.append_slice(&.{
        tc.clang, "-DBAGGED_STATIC", "-Wall", "-Werror", tmp.file(al, "use.c"), fixed, "-o", program
    });
    argv.append_slice(tc.sysroot_flags);
    if (toolchain.darwin_sdk(platform.host)) |sdk| argv.append_slice(&.{ "-isysroot", sdk }); // macOS：系统头文件在 Xcode 的 SDK 里
    argv.append_slice(system_libs(platform.host));
    var made = try process.run(fs, al, .{ .argv = argv.items, .stdout = .pipe, .stderr = .pipe });
    if (made.code != 0) io.eprintln(made.stderr);
    try #expect(made.code == 0);
    const ran = try process.run(fs, al, .{ .argv = &.{program}, .stdout = .pipe, .stderr = .pipe });
    try #expect(ran.code == 0 and ran.stdout.trim() == "18.0 3 4 65");
}

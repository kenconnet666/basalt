//*
编成库给 C、C++（Python 的 cffi、C# 的 P/Invoke 照着抄）用（--shared / --static，build.md 第 4.7 节；2026-12-29，自己定的）：
静态库的程序还要链什么。露出哪些符号在 llvm/emit.bsl 的 library_start、expose；旁边的头文件在 cinterop/cheader.bsl。
*//

import basalt.platform.target as platform;

/// 链上静态库的程序还要链的系统库（动态库自己带着）
pub fn system_libs(t: platform.Target) []const []const u8 {
    if (t.is_windows()) return &.{ "-lsynchronization", "-lws2_32", "-lcrypt32", "-lntdll" };
    return if (t.os == .macos) &.{} else &.{ "-lm", "-lpthread", "-ldl" };
}

// ---------------------------------------------------------------- 测试

import std.core.collections.{List};
import std.core.mem;
import std.core.testing;
import std.io;
import std.io.process;
import std.sys;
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
    \\/// 一节一节连着的
    \\pub const Link = struct { next: ?*Link, back: ?*const Link, n: i32 };
    \\/// 不给外面看里面
    \\const Walk = struct { at: ?*const Link, steps: u32 };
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
    \\export fn odd(n: ?i32) i32 { return n ?? 7; }
    \\export fn walk_new(from: *const Link) *Walk {
    \\    const w = mem.create(mem.c_allocator(), Walk);
    \\    w.* = .{ .at = from, .steps = 0 };
    \\    return w;
    \\}
    \\/// 走一步
    \\/// @return 走到头了是 0
    \\export fn walk_next(w: *Walk) i32 {
    \\    const now = w.at ?? { mem.destroy(mem.c_allocator(), w); return 0; };
    \\    w.at = now.next;
    \\    return now.n;
    \\}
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
    \\    bs_slice_const_u8 t = { (const uint8_t *)"four", 4 }, none = { 0, 0 };
    \\    printf("%.1f %d %d %d", sum, bag_version, (int)text_len(t, "x"), (int)text_len(none, "A"));
    \\    Link last = { NULL, NULL, 2 }, first = { &last, NULL, 1 };
    \\    Walk *w = walk_new(&first);
    \\    int a = walk_next(w), c = walk_next(w), end = walk_next(w);
    \\    printf(" %d%d%d %d %d\n", a, c, end, odd((bs_opt_i32){ .value = 3, .has = true }), odd((bs_opt_i32){ 0 }));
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
        "typedef struct Bag Bag;\n", "/* 不给外面看里面 */\ntypedef struct Walk Walk;\n",
        "/* 图形的种类 */\ntypedef int32_t Kind;\nenum {\n    Kind_circle = 0,",
        "struct Shape {\n    Kind kind;\n    /* 宽 */\n    double w;\n    float ends[2];\n};",
        "/* 新的一袋 */\nBAG_API Bag *bag_new(void);", "BAG_API int32_t bag_add(Bag *b, const Shape *s);",
        "BAG_API void bag_each(const Bag *b, bool (*each)(void *, const Shape *), void *ctx);",
        "BAG_API size_t text_len(bs_slice_const_u8 text, const char *default_);",
        "BAG_API int32_t odd(bs_opt_i32 n);", "extern BAG_API const int32_t bag_version;",
        "/* 一节一节连着的 */\nstruct Link {\n    Link *next;\n    const Link *back;\n    int32_t n;\n};",
        "/* 走一步\n\n   @return 走到头了是 0 */\nBAG_API int32_t walk_next(Walk *w);"
    } { if (!h.contains(part)) { io.eprintln($"missing: {part}\n{h}"); return error.missing; } }
    try #expect(!h.contains("struct Bag {") and !h.contains("struct Walk {")); // 里面有列表的、不是 pub 的：只有名字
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
    try #expect(ran.code == 0 and ran.stdout.trim() == "18.0 3 4 65 120 3 7");
}

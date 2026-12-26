//*
basalt size：产物里谁占多大——各节、哪个模块、哪个函数、哪个泛型实例化得太多（同 bloaty、cargo-bloat、cargo-llvm-lines）。

    basalt size app.exe                       // 各节，再按模块；.elf、macOS 的也行，不用跑它
    basalt size app.bsl                       // 按发布版编了再看
    basalt size app.exe --functions           // 按函数
    basalt size app.exe --generics            // 泛型的各个实例合在一起：几个实例、一共多大
    basalt size app.exe --json=out.json       // 每个函数的大小：IDE 画矩形树图

大小是机器码的（调试信息里记的）；模块是函数名字里小写开头的那几段（std.core.collections.hash_map）。泛型实例算在写它的模块里。
*//
import std.io;
import std.core.fmt;
import std.core.json;
import std.core.mem;
import std.core.collections.{HashMap, RawList};
import std.diag.log;
import std.diag.sym.sizes;
import basalt.driver.build;

const usage =
    \\usage: basalt size <program | file.bsl> [--functions | --generics] [--top=N (30)] [--json=file]
;

const View = enum { modules, functions, generics };
const Options = struct { file: []const u8 = "", view: View = .modules, top: usize = 30, json: []const u8 = "" };

pub fn size_cmd(a: mem.Allocator, args: []const []const u8) u8 {
    const o = parse(args) ?? {
        io.eprintln(usage);
        return 1;
    };
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var path = o.file;
    if (path.ends_with(".bsl")) {
        build.add_toolchain_to_path(al);
        const r = build.build(a, path, .{ .release = true, .package_target = true });
        defer build.free_result(a, r);
        if (!r.ok) return 1;
        path = mem.dupe(al, u8, r.exe);
    }
    var s = sizes.read(a, path) catch |e| {
        const why = if (e == error.no_debug_info) "it has no debug info beside it (a .pdb, DWARF, a .dSYM)"
            else if (e == error.other_debug_info) "the debug info beside it is from another build"
            else #error_name(e);
        log.err($"can't read {path}: {why}");
        return 1;
    };
    defer s.deinit();
    report(al, &s, path, &o);
    if (o.json.len == 0) return 0;
    write_json(al, &s, path, o.json) catch |e| {
        log.err($"can't write {o.json}: {#error_name(e)}");
        return 1;
    };
    return 0;
}

/// 只写 JSON：basalt profile --size= 顺带要的
pub fn save_sizes(a: mem.Allocator, path: []const u8, to: []const u8) !void {
    var s = try sizes.read(a, path);
    defer s.deinit();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    try write_json(arena.allocator(), &s, path, to);
}

fn parse(args: []const []const u8) ?Options {
    var o = Options{};
    for x in args {
        if (x == "--functions") o.view = .functions
        else if (x == "--generics") o.view = .generics
        else if (x.starts_with("--top=")) o.top = fmt.parse_int(usize, x["--top=".len..], 10) catch return null
        else if (x.starts_with("--json=")) o.json = x["--json=".len..]
        else if (x.starts_with("--") or o.file.len != 0) return null
        else o.file = x;
    }
    return if (o.file.len == 0) null else o;
}

const Row = struct { name: []const u8, size: u64 = 0, count: u32 = 0 };

fn report(a: mem.Allocator, s: *const sizes.Sizes, path: []const u8, o: *const Options) void {
    io.println($"{path}: {kb(a, s.file)}");
    for p in s.parts { if (p.size != 0) io.println($"  {kb(a, p.size):>10}  {p.name}"); }
    var known: u64 = 0;
    for f in s.functions { known += f.size; }
    io.println($"{s.functions.len} functions, {kb(a, known)} of the {kb(a, s.code)} of code");
    @allow(.deinit) // 在区里
    var rows: RawList(Row) = .{};
    @allow(.deinit)
    var at: HashMap([]const u8, usize) = .{};
    for f in s.functions {
        const key = switch (o.view) {
            .modules => module_of(f.name),
            .functions => f.name,
            .generics => bare(a, f.name),
        };
        if (o.view == .generics and key == f.name) continue; // 不是泛型的
        const i = at.get(key) ?? rows.items.len;
        if (i == rows.items.len) {
            at.put(a, key, i);
            rows.push(a, .{ .name = key });
        }
        rows.items[i].size += f.size;
        rows.items[i].count += 1;
    }
    rows.items.sort_by(|x, y| => x.size > y.size);
    io.println("");
    for x in rows.items[0..#min(o.top, rows.items.len)] {
        const share = x.size as f64 / #max(known, 1) as f64 * 100;
        const many: []const u8 = switch (o.view) {
            .modules => fmt.alloc_print(a, $"  ({x.count} functions)"),
            .generics => fmt.alloc_print(a, $"  ({x.count} instances)"),
            .functions => "",
        };
        io.println($"{share:>5.1}%  {kb(a, x.size):>10}  {x.name}{many}");
    }
    if (rows.items.len > o.top) io.println($"… {rows.items.len - o.top} more (--top={rows.items.len})");
}

fn kb(a: mem.Allocator, n: u64) []const u8 {
    if (n < 1024) return fmt.alloc_print(a, $"{n} B");
    if (n < 1 << 20) return fmt.alloc_print(a, $"{n as f64 / 1024:.1} KB");
    return fmt.alloc_print(a, $"{n as f64 / 1048576:.2} MB");
}

// std.core.collections.hash_map.HashMap([]const u8, u32).find → std.core.collections.hash_map；没有点的（C 的、运行时导出的）算一起
fn module_of(name: []const u8) []const u8 {
    var end: usize = 0;
    var from: usize = 0;
    for ch, i in name, [0..) {
        if (ch == '(' or ch == '[' or ch == '<') break;
        if (ch != '.') continue;
        if (name[from] >= 'A' and name[from] <= 'Z') break; // 到类型了
        end = i;
        from = i + 1;
    }
    return if (end == 0) "(C and the runtime)" else name[0..end];
}

// 去掉括号里的类型实参：HashMap([]const u8, u32).find → HashMap(…).find
fn bare(a: mem.Allocator, name: []const u8) []const u8 {
    if (name.index_of_byte('(') == null) return name;
    @allow(.deinit) // 在区里
    var out: RawList(u8) = .{};
    var deep: u32 = 0;
    for ch in name {
        if (ch == '(') {
            deep += 1;
            if (deep == 1) out.append_slice(a, "(…");
        }
        if (ch == ')') deep -|= 1;
        if (deep == 0) out.push(a, ch);
    }
    return out.items;
}

const SavedPart = struct { name: []const u8, size: u64 };
const Saved = struct { file: []const u8, size: u64, code: u64, parts: []const SavedPart, functions: []const SavedPart };

fn write_json(a: mem.Allocator, s: *const sizes.Sizes, path: []const u8, to: []const u8) !void {
    const parts = mem.alloc(a, SavedPart, s.parts.len);
    for *y, x in parts, s.parts { y.* = .{ .name = x.name, .size = x.size }; }
    const functions = mem.alloc(a, SavedPart, s.functions.len);
    for *y, x in functions, s.functions { y.* = .{ .name = x.name, .size = x.size }; }
    @allow(.deinit) // 在区里
    var out: RawList(u8) = .{};
    var w = io.ListWriter{ .list = &out, .a };
    try json.write(w.writer(), Saved{ .file = path, .size = s.file, .code = s.code, .parts, .functions });
    try io.write_file(io.blocking(), to, out.items);
}

import std.core.testing;

test "产物的大小：函数归哪个模块、泛型的实例怎么合" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    try #expect(module_of("std.core.collections.hash_map.HashMap([]const u8, u32).find") == "std.core.collections.hash_map");
    try #expect(module_of("app.scene.load") == "app.scene" and module_of("memcpy") == "(C and the runtime)");
    try #expect(module_of("app.Scene.load") == "app");
    try #expect(bare(a, "std.x.Map([]const u8, List(u8)).find") == "std.x.Map(…).find" and bare(a, "a.b") == "a.b");
}

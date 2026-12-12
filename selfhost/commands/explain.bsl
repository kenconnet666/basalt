//*
basalt explain <编号>（build.md 第 4.5 节）：每个报错编号的详细说明和例子。文本在旁边的 explain.txt（#embed_file 编进来），
一条从 "@@ 编号" 那行起、到下一条为止；警告的说明后面接上就地消掉、按包改级别的写法。编号不复用：加了新编号就在 explain.txt 加一条
（这里的测试查：selfhost 的源码里出现的编号都有）。C++ 版的 explain.cpp 是同一份文本（它冻结了，新编号只加在这里）。

    const text = explain.explain(a, "S021") orelse …;   // 不分大小写
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import ..sema.checker;

const all = #embed_file("explain.txt");

// 编号（不分大小写）的说明；没有这个编号是 null。从 a 分配
pub fn explain(a: mem.Allocator, code: []const u8) ?[]u8 {
    if (code.len != 4) return null;
    var up: [4]u8 = undefined;
    for (code, 0..) |ch, i| up[i] = if (ch >= 'a' and ch <= 'z') ch - 32 else ch;
    const body = find(up[0..]) orelse return null;
    const kind = checker.warning_kind(up[0..]) orelse return fmt.alloc_print(a, $"{body}\n").!;
    const k = checker.warning_kinds[kind];
    // 警告：都能就地消掉、按包改级别（build.md 第 4.5 节）
    return fmt.alloc_print(a, $"{body}\n\nWhen the code has to stay this way, write @allow(.{k}) in front of the declaration, field, local or loop;\nfor a whole package, \"warnings\": {{ \"{k}\": \"off\" }} in package.jsonc (\"error\" makes it an error).\n").!;
}

// explain.txt 里这个编号的那一段（不带末尾的空行）
fn find(code: []const u8) ?[]const u8 {
    var at: usize = 0;
    while (all[at..].index_of("@@ ")) |rel| {
        const start = at + rel;
        at = start + 3;
        if (start != 0 and all[start - 1] != '\n') continue; // 只认行首的
        const line_end = all[start..].index_of("\n") orelse return null;
        if (all[start + 3 .. start + line_end].trim() != code) continue;
        const body = start + line_end + 1;
        var stop = all.len;
        if (all[body..].index_of("\n@@ ")) |next| stop = body + next + 1;
        return all[body..stop].trim();
    }
    return null;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.io;
import ..load;

test "basalt explain：selfhost 的源码里出现的每个报错编号都有说明" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var files: List([]const u8) = .{};
    defer files.deinit(al);
    const here = load.dir_of(#src().file); // selfhost/commands/
    collect(al, load.dir_of(here[0 .. here.len - 1]), &files);
    try #expect(files.items.len > 40); // 找到了 selfhost 的源码（四十多个文件）
    var missing: u32 = 0;
    for (files.items) |p| {
        const text = io.read_file(io.blocking(), al, p) catch continue;
        // "S012" 这样的字符串字面量
        var k: usize = 0;
        while (k + 6 <= text.len) : (k += 1) {
            if (text[k] != '"' or text[k + 5] != '"' or "LPSBC".index_of(text[k + 1 .. k + 2]) == null) continue;
            const code = text[k + 1 .. k + 5];
            var digits = true;
            for (code[1..]) |ch| {
                if (ch < '0' or ch > '9') digits = false;
            }
            if (!digits or find(code) != null) continue;
            io.eprintln($"  {p} uses {code}, which basalt explain doesn't know");
            missing += 1;
        }
    }
    try #expect(missing == 0);
    try #expect(explain(al, "S021").?.index_of("exhaustive") != null);
    try #expect(explain(al, "s022").?.index_of("errdefer") != null); // 不分大小写
    try #expect(explain(al, "S107").?.index_of("@allow(.naming)") != null); // 警告都带就地消掉的写法
    try #expect(explain(al, "S999") == null);
}

// 目录下所有的 .bsl（不含 explain.bsl 自己：它的测试里写着不存在的编号）
fn collect(al: mem.Allocator, dir: []const u8, out: *List([]const u8)) void {
    for (io.blocking().read_dir(al, dir) catch return) |e| {
        const p = fmt.alloc_print(al, $"{dir}{if (dir.ends_with("/") or dir.ends_with("\\")) "" else "/"}{e.name}").!;
        if (e.is_dir) {
            collect(al, p, out);
        } else if (e.name.ends_with(".bsl") and e.name != "explain.bsl") {
            out.push(al, p).!;
        }
    }
}

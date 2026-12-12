//*
改写源码的命令（build.md 第 4.1 节；同 C++ 版的 fmt.cpp）：

  - fmt [--check] [路径…]：按 syntax/format.bsl 的唯一格式改写 .bsl 文件（只动空白）；语法错的文件报出来、不动。
    路径是文件或文件夹（在文件夹里递归找 .bsl，跳过 basalt-out、node_modules、. 开头的）；不给路径就是当前文件夹。
    --check：不改文件，列出要改的，有就退出码 1（CI 用）。

fix（把诊断里带的改法改进文件）等检查器的诊断带上改法以后接在这里（docs/plan.md）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.io;
import std.core.collections.{List};
import .syntax.format;

pub fn fmt_cmd(a: mem.Allocator, args: []const []const u8) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var check = false;
    var paths: List([]const u8) = .{};
    defer paths.deinit(al);
    for (args) |x| {
        if (x == "--check") check = true else paths.push(al, x).!;
    }
    if (paths.items.len == 0) paths.push(al, ".").!;
    var files: List([]const u8) = .{};
    defer files.deinit(al);
    for (paths.items) |p| collect(al, p, &files);
    files.items.sort_by(|x, y| mem.less(x.*, y.*));
    var changed: usize = 0;
    var failed: usize = 0;
    var blk = io.blocking();
    for (files.items) |f| {
        const text = io.read_file(blk, al, f) catch {
            io.eprintln($"error: can't read {f}");
            failed += 1;
            continue;
        };
        const r = (format.format(al, text) catch null) orelse {
            io.eprintln($"error: {f} has syntax errors (basalt build shows them); left as it is");
            failed += 1;
            continue;
        };
        if (r == text) continue;
        changed += 1;
        if (check) {
            io.println(f);
        } else {
            io.write_atomic(blk, al, f, r) catch {
                io.eprintln($"error: can't write {f}");
                failed += 1;
            };
        }
    }
    if (check and changed != 0) io.println($"{changed} file{if (changed == 1) "" else "s"} not formatted (run basalt fmt)");
    return if (failed != 0 or (check and changed != 0)) 1 else 0;
}

// 路径是文件就是它；是文件夹就递归找 .bsl（跳过产物、依赖、. 开头的文件夹）
fn collect(al: mem.Allocator, p: []const u8, out: *List([]const u8)) void {
    var blk = io.blocking();
    const entries = blk.read_dir(al, p) catch {
        out.push(al, p).!; // 不是文件夹：当文件
        return;
    };
    for (entries) |e| {
        const sub = fmt.alloc_print(al, $"{p}{if (p.ends_with("/") or p.ends_with("\\")) "" else "/"}{e.name}").!;
        if (e.is_dir) {
            if (e.name.starts_with(".") or e.name == "basalt-out" or e.name == "node_modules") continue;
            collect(al, sub, out);
        } else if (e.name.ends_with(".bsl")) {
            out.push(al, if (sub.starts_with("./")) sub[2..] else sub).!;
        }
    }
}

//*
basalt fuzz（同 C++ 版的 run_fuzz / minimize_corpus）：一个模糊测试块按 libFuzzer 的入口编出来（build.Options.fuzz：所有模块加 SanitizerCoverage
和 ASan，同 clang 的 -fsanitize=fuzzer,address），交给 libFuzzer 跑；语料在模糊测试块所在的包的 fuzz/<名字>/。

  - run：libFuzzer 跑这份语料（新找到的输入放进去）；出事的输入（artifact）拷进语料，basalt test 拿它跑到修好为止；
  - minimize：只留增加覆盖的输入（libFuzzer 的 -merge）。

说明（“the input that broke …”、“minimized the corpus …”）和程序的输出一起：capture 给了时收进去（用例的流水线拿它对期望），不然打到标准错误。
*//

import builtin;
import std.core.mem;
import std.core.fmt;
import std.core.io;
import std.core.io.process;
import std.core.collections.{List};
import .sema.hir;
import .sema.checker.{World};
import .codegen.emit;
import .codegen.toolchain;
import .load;

// 选模糊测试块：名字里有 part 的那一个（part 空的时只能有一个）；没有或者有几个时报错、列出来
pub fn pick(al: mem.Allocator, w: *World, part: []const u8, input: []const u8) ?*hir.Function {
    var found: List(*hir.Function) = .{};
    defer found.deinit(al);
    for (w.functions.items) |f| {
        const t = f.test_decl orelse continue;
        if (t.fuzz != null and t.name.index_of(part) != null) found.push(al, f).!;
    }
    if (found.items.len == 1) return found.items[0];
    const has = if (part.len == 0) "" else fmt.alloc_print(al, $" has '{part}' in its name").!;
    var msg: List(u8) = .{};
    defer msg.deinit(al);
    msg.append_slice(al, fmt.alloc_print(al, $"error: {if (found.items.len == 0) "no fuzz block" else "more than one fuzz block"} in {input}{has}").!).!;
    if (found.items.len != 0) msg.append_slice(al, "; pick one with -- <part of its name>:").!;
    for (found.items) |f| msg.append_slice(al, fmt.alloc_print(al, $"\n  fuzz \"{f.test_decl.?.name}\"").!).!;
    io.eprintln(msg.items);
    return null;
}

// 链上 libFuzzer（它带 main，是 C++ 写的）：Linux 是 -fsanitize=fuzzer；mingw 的 clang 驱动不认，直接链工具链里的库、按 C++ 链
pub fn link_args(al: mem.Allocator, tc: toolchain.Toolchain, out: *List([]const u8)) void {
    if (builtin.os != .windows) {
        out.push(al, "-fsanitize=fuzzer").!;
        return;
    }
    const bin = load.dir_of(tc.clang); // <工具链>/bin/
    const clang_dir = fmt.alloc_print(al, $"{load.dir_of(bin[0 .. bin.len - 1])}lib/clang").!;
    const versions = io.blocking().read_dir(al, clang_dir) catch &.{};
    for (versions) |v| {
        const lib = fmt.alloc_print(al, $"{clang_dir}/{v.name}/lib/windows/libclang_rt.fuzzer-x86_64.a").!;
        if (toolchain.exists(lib)) {
            out.append_slice(al, &.{ lib, "--driver-mode=g++" }).!;
            return;
        }
    }
    out.append_slice(al, &.{ "-lclang_rt.fuzzer-x86_64", "--driver-mode=g++" }).!; // 找不到时让链接器报
}

// 跑：返回 libFuzzer 的退出码（找到崩溃是 77），起不来是 -1
pub fn run(al: mem.Allocator, exe: []const u8, name: []const u8, corpus: []const u8, out_dir: []const u8, extra: []const []const u8, capture: ?*List(u8)) i32 {
    var blk = io.blocking();
    const artifacts = fmt.alloc_print(al, $"{out_dir}/fuzz/{emit.fuzz_dir_name(al, name)}").!;
    make_dirs(corpus);
    remove_tree(al, artifacts); // 上一次的：跑完这里有的就是这次出事的输入
    make_dirs(artifacts);
    var argv: List([]const u8) = .{};
    defer argv.deinit(al);
    argv.append_slice(al, &.{ exe, corpus, fmt.alloc_print(al, $"-artifact_prefix={artifacts}/").! }).!;
    argv.append_slice(al, extra).!;
    const rc = run_child(al, null, argv.items, null, capture);
    if (rc == -1) return rc;
    for (blk.read_dir(al, artifacts) catch &.{}) |e| {
        if (e.is_dir) continue;
        const to = fmt.alloc_print(al, $"{corpus}/{e.name}").!;
        if (!copy(al, fmt.alloc_print(al, $"{artifacts}/{e.name}").!, to)) continue;
        note(al, capture, fmt.alloc_print(al, $"fuzz: the input that broke 'fuzz \"{name}\"' is saved as {to}; 'basalt test' runs it until it's fixed\n").!);
    }
    return rc;
}

// 精简语料：libFuzzer 的 -merge 在子进程里重跑自己，拼命令行时参数不加引号（FuzzerCommand.h 的 toString），路径里有空格就断——
// 所以在 <out_dir>/fuzz 里跑：语料先拷进没有空格的 merge_in，挑到 merge_out，程序按相对路径给；出事时语料不动
pub fn minimize(al: mem.Allocator, exe: []const u8, name: []const u8, corpus: []const u8, out_dir: []const u8, capture: ?*List(u8)) i32 {
    const before = files_in(al, corpus);
    if (before.len == 0) {
        note(al, capture, fmt.alloc_print(al, $"fuzz: the corpus of 'fuzz \"{name}\"' ({corpus}) is empty: nothing to minimize\n").!);
        return 0;
    }
    const out_abs = absolute(al, out_dir);
    const abs_exe = absolute(al, exe);
    const work = fmt.alloc_print(al, $"{out_abs}/fuzz").!;
    var rel = if (abs_exe.starts_with(fmt.alloc_print(al, $"{out_abs}/").!)) fmt.alloc_print(al, $"../{abs_exe[out_abs.len + 1 ..]}").! else abs_exe;
    if (builtin.os == .windows) { // Windows 上子进程经 cmd.exe 起：正斜杠会被当成开关
        const back = mem.dupe(al, u8, rel).!;
        for (back) |*ch| {
            if (ch.* == '/') ch.* = '\\';
        }
        rel = back;
    }
    if (rel.index_of(" ") != null) {
        note(al, capture, fmt.alloc_print(al, $"error: can't minimize: libFuzzer's merge breaks on a space in the program's path ({rel})\n").!);
        return 1;
    }
    const in_dir = fmt.alloc_print(al, $"{work}/merge_in").!;
    const out = fmt.alloc_print(al, $"{work}/merge_out").!;
    remove_tree(al, in_dir);
    remove_tree(al, out);
    make_dirs(in_dir);
    make_dirs(out);
    defer {
        remove_tree(al, in_dir);
        remove_tree(al, out);
    }
    for (before) |f| _ = copy(al, fmt.alloc_print(al, $"{corpus}/{f}").!, fmt.alloc_print(al, $"{in_dir}/{f}").!);
    const rc = run_child(al, abs_exe, &.{ rel, "-merge=1", "merge_out", "merge_in" }, work, capture);
    const after = files_in(al, out);
    if (rc != 0 or after.len == 0) {
        const why = if (rc == -1) ": can't run it" else if (rc != 0) fmt.alloc_print(al, $" (libFuzzer exited with {rc})").! else " (nothing came out)";
        note(al, capture, fmt.alloc_print(al, $"error: minimizing the corpus failed{why}; the corpus is unchanged\n").!);
        return if (rc > 0) rc else 1;
    }
    // 换掉：先删旧的输入，再把挑出来的拷回去（名字是内容的哈希）
    var blk = io.blocking();
    for (before) |f| blk.delete(fmt.alloc_print(al, $"{corpus}/{f}").!) catch {};
    for (after) |f| _ = copy(al, fmt.alloc_print(al, $"{out}/{f}").!, fmt.alloc_print(al, $"{corpus}/{f}").!);
    note(al, capture, fmt.alloc_print(al, $"fuzz: minimized the corpus of 'fuzz \"{name}\"': {before.len} -> {files_in(al, corpus).len} inputs ({corpus})\n").!);
    return 0;
}

// 起子进程等它结束（program 给了时起它、argv[0] 只是名字）：capture 给了时收下标准输出和标准错误，不然接着用这个进程的
fn run_child(al: mem.Allocator, program: ?[]const u8, argv: []const []const u8, cwd: ?[]const u8, capture: ?*List(u8)) i32 {
    const blk = io.blocking();
    if (capture) |into| {
        var res = process.run(blk, al, .{ .argv, .program, .cwd, .stdout = .pipe, .stderr = .pipe }) catch return -1;
        defer res.deinit(al);
        into.append_slice(al, res.stdout).!;
        into.append_slice(al, res.stderr).!;
        return res.code as i32;
    }
    var child = process.spawn(blk, .{ .argv, .program, .cwd }) catch return -1;
    return child.wait(blk) as i32;
}

fn note(al: mem.Allocator, capture: ?*List(u8), text: []const u8) void {
    if (capture) |into| {
        into.append_slice(al, text).!;
    } else {
        io.eprint(text);
    }
}

// 目录里的文件名（不含子目录；从 al 分配，跟着 arena 走）
fn files_in(al: mem.Allocator, dir: []const u8) [][]const u8 {
    var names: List([]const u8) = .{};
    for (io.blocking().read_dir(al, dir) catch &.{}) |e| {
        if (!e.is_dir) names.push(al, e.name).!;
    }
    return names.to_owned_slice(al).!;
}

fn copy(al: mem.Allocator, from: []const u8, to: []const u8) bool {
    const bytes = io.read_file(io.blocking(), al, from) catch return false;
    io.write_file(io.blocking(), to, bytes) catch return false;
    return true;
}

// 删掉整个目录（不在就算了）
pub fn remove_tree(al: mem.Allocator, dir: []const u8) void {
    var blk = io.blocking();
    for (blk.read_dir(al, dir) catch return) |e| {
        const p = fmt.alloc_print(al, $"{dir}/{e.name}").!;
        if (e.is_dir) remove_tree(al, p) else blk.delete(p) catch {};
    }
    blk.delete(dir) catch {};
}

fn make_dirs(dir: []const u8) void {
    var blk = io.blocking();
    for (0 .. dir.len + 1) |i| {
        if ((i == dir.len or dir[i] == '/' or dir[i] == '\\') and i > 0) blk.make_dir(dir[0..i]) catch {};
    }
}

fn absolute(al: mem.Allocator, p: []const u8) []const u8 {
    if (p.len != 0 and (p[0] == '/' or (p.len > 1 and p[1] == ':'))) return toolchain.normalize(al, p);
    return toolchain.normalize(al, fmt.alloc_print(al, $"{process.cwd(al) catch "."}/{p}").!);
}

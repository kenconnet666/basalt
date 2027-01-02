//*
basalt fuzz：一个模糊测试块按 libFuzzer 的入口编出来（build.Options.fuzz：所有模块加 SanitizerCoverage
和 ASan，同 clang 的 -fsanitize=fuzzer,address），交给 libFuzzer 跑；语料在模糊测试块所在的包的 fuzz/<名字>/。

  - run：libFuzzer 跑这份语料，新找到的输入放在构建目录里、下次接着用；出事的输入（artifact）拷进语料，basalt test 拿它跑到修好为止；
  - minimize：语料和平时找到的合起来只留增加覆盖的，写进语料（libFuzzer 的 -merge）。

说明（“the input that broke …”、“minimized the corpus …”）和程序的输出一起：capture 给了时收进去（用例的流水线拿它对期望），不然打到标准错误。
*//

import builtin;
import std.core.mem;
import std.core.fmt;
import std.io;
import std.io.process;
import std.core.collections.{List, RawList};
import basalt.front.hir;
import basalt.front.checker.{World};
import basalt.platform.toolchain;

// 选模糊测试块：名字里有 part 的那一个（part 空的时只能有一个）；没有或者有几个时报错、列出来
pub fn pick(al: mem.Allocator, w: *World, part: []const u8, input: []const u8) ?*hir.Function {
    var found = List(*hir.Function).init(al);
    defer found.deinit();
    // 给的是一个文件：只挑它自己的（同 basalt test 文件），包里别的文件的不算
    const own: ?[]const u8 = if (input.ends_with(".bsl")) (io.path.absolute(al, input) catch null) else null;
    for f in w.functions.items {
        const t = f.test_decl ?? continue;
        if (!t.is_fuzz or !t.name.contains(part)) continue;
        if (own) |file| if (w.prog.units.items[f.unit].key != file) continue;
        found.push(f);
    }
    if (found.items.len == 1) return found.items[0];
    const has = if (part.len == 0) "" else fmt.alloc_print(al, $" has '{part}' in its name");
    var msg = List(u8).init(al);
    msg.append_slice(fmt.alloc_print(
        al, $"error: {if (found.items.len == 0) "no fuzz block" else "more than one fuzz block"} in {input}{has}"
    ));
    if (found.items.len != 0) msg.append_slice("; pick one with -- <part of its name>:");
    for f in found.items { msg.append_slice(fmt.alloc_print(al, $"\n  fuzz \"{f.test_decl.!.name}\"")); }
    io.eprintln(msg.items);
    msg.deinit();
    return null;
}

// 链上 libFuzzer（它带 main，是 C++ 写的）：Linux 是 -fsanitize=fuzzer；mingw 的 clang 驱动不认，直接链工具链里的库、按 C++ 链
pub fn link_args(al: mem.Allocator, tc: toolchain.Toolchain, out: *RawList([]const u8)) void {
    if (builtin.os != .windows) {
        out.push(al, "-fsanitize=fuzzer");
        return;
    }
    const clang_dir = io.path.sibling(al, io.path.parent(tc.clang), "lib/clang"); // <工具链>/bin/ 旁边的 lib/clang
    const versions = io.blocking().read_dir(al, clang_dir) catch &.{};
    for v in versions {
        const lib = fmt.alloc_print(al, $"{clang_dir}/{v.name}/lib/windows/libclang_rt.fuzzer-x86_64.a");
        if (io.exists(io.blocking(), lib)) {
            out.append_slice(al, &.{ lib, "--driver-mode=g++" });
            return;
        }
    }
    out.append_slice(al, &.{ "-lclang_rt.fuzzer-x86_64", "--driver-mode=g++" }); // 找不到时让链接器报
}

// 平时找到的输入放在构建目录里，下次接着用；不进仓库（同 Go 的 GOCACHE/fuzz）——跑几分钟就是几百个文件。
// 后面带语料路径的哈希：两个包里同名的块不混
pub fn found_dir(al: mem.Allocator, name: []const u8, corpus: []const u8, out_dir: []const u8) []const u8 {
    return fmt.alloc_print(al, $"{out_dir}/fuzz-found/{folder(al, name)}-{#hash(corpus) & 0xffff_ffff:x}");
}

// 给 libFuzzer 的文件夹叫什么。它是 C++ 写的，在 Windows 上按系统的代码页开文件：块用中文起名、代码页又不认中文的
// （英文版的系统，2027-01-01 CI 上撞到），路径变成 ?? 就找不到了——那时换成名字的哈希
fn folder(al: mem.Allocator, name: []const u8) []const u8 {
    const safe = io.path.safe_name(al, name);
    return if (builtin.os != .windows or plain(safe)) safe
        else fmt.alloc_print(al, $"block-{#hash(name) & 0xffff_ffff:x}");
}

fn plain(s: []const u8) bool { return s.all(|c| => c < 0x80); }

// 仓库里的语料（<包>/fuzz/<名字>/）：同上，路径不全是英文的先拷到构建目录里
fn readable(al: mem.Allocator, corpus: []const u8, out_dir: []const u8) []const u8 {
    if (builtin.os != .windows or plain(corpus)) return corpus;
    const to = fmt.alloc_print(al, $"{out_dir}/fuzz-saved/{#hash(corpus):x}");
    io.blocking().delete_tree(al, to) catch {};
    io.blocking().make_path(to) catch {};
    for e in io.blocking().read_dir(al, corpus) catch &.{} {
        if (!e.is_dir) _ = copy(al, fmt.alloc_print(al, $"{corpus}/{e.name}"), fmt.alloc_print(al, $"{to}/{e.name}"));
    }
    return to;
}

// 跑：返回 libFuzzer 的退出码（找到崩溃是 77），起不来是 -1
pub fn run(
    al: mem.Allocator, exe: []const u8, name: []const u8, corpus: []const u8, out_dir: []const u8,
    extra: []const []const u8, capture: ?*RawList(u8)
) i32 {
    var blk = io.blocking();
    const artifacts = fmt.alloc_print(al, $"{out_dir}/fuzz/{folder(al, name)}");
    const found = found_dir(al, name, corpus, out_dir);
    io.blocking().make_path(found) catch {};
    io.blocking().delete_tree(al, artifacts) catch {}; // 上一次的：跑完这里有的就是这次出事的输入
    io.blocking().make_path(artifacts) catch {};
    var argv = List([]const u8).init(al);
    defer argv.deinit();
    argv.append_slice(&.{ exe, found }); // 新找到的写进头一个，后面的只读
    if (io.exists(io.blocking(), corpus)) argv.push(readable(al, corpus, out_dir));
    argv.push(fmt.alloc_print(al, $"-artifact_prefix={artifacts}/"));
    argv.append_slice(extra);
    const rc = run_child(al, null, argv.items, null, capture);
    if (rc == -1) return rc;
    for e in (blk.read_dir(al, artifacts) catch &.{}) {
        if (e.is_dir) continue;
        io.blocking().make_path(corpus) catch {}; // 弄坏了的才写进仓库
        const to = fmt.alloc_print(al, $"{corpus}/{e.name}");
        if (!copy(al, fmt.alloc_print(al, $"{artifacts}/{e.name}"), to)) continue;
        note(
            al, capture,
            fmt.alloc_print(
                al,
                $"fuzz: the input that broke 'fuzz \"{name}\"' is saved as {to}; 'basalt test' runs it until it's fixed\n"
            )
        );
    }
    return rc;
}

// 精简语料：仓库里的和平时找到的合起来，只留增加覆盖的，写进仓库。libFuzzer 的 -merge 在子进程里重跑自己，拼命令行时参数不加引号（FuzzerCommand.h 的 toString），路径里有空格就断——
// 所以在 <out_dir>/fuzz 里跑：语料先拷进没有空格的 merge_in，挑到 merge_out，程序按相对路径给；出事时语料不动
pub fn minimize(
    al: mem.Allocator, exe: []const u8, name: []const u8, corpus: []const u8, out_dir: []const u8,
    capture: ?*RawList(u8)
) i32 {
    const before = files_in(al, corpus);
    const found = found_dir(al, name, corpus, out_dir);
    const more = files_in(al, found);
    if (before.len + more.len == 0) {
        note(
            al, capture,
            fmt.alloc_print(al, $"fuzz: the corpus of 'fuzz \"{name}\"' ({corpus}) is empty: nothing to minimize\n")
        );
        return 0;
    }
    const out_abs = io.path.absolute(al, out_dir).!;
    const abs_exe = io.path.absolute(al, exe).!;
    const work = fmt.alloc_print(al, $"{out_abs}/fuzz");
    var rel = if (abs_exe.starts_with(fmt.alloc_print(
        al, $"{out_abs}/"
    ))) fmt.alloc_print(al, $"../{abs_exe[out_abs.len + 1 ..]}")
        else abs_exe;
    if (builtin.os == .windows) { // Windows 上子进程经 cmd.exe 起：正斜杠会被当成开关
        const back = mem.dupe(al, u8, rel);
        for *ch in back {
            if (ch.* == '/') ch.* = '\\';
        }
        rel = back;
    }
    if (rel.index_of(" ") != null) {
        note(
            al, capture,
            fmt.alloc_print(
                al, $"error: can't minimize: libFuzzer's merge breaks on a space in the program's path ({rel})\n"
            )
        );
        return 1;
    }
    const in_dir = fmt.alloc_print(al, $"{work}/merge_in");
    const out = fmt.alloc_print(al, $"{work}/merge_out");
    io.blocking().delete_tree(al, in_dir) catch {};
    io.blocking().delete_tree(al, out) catch {};
    io.blocking().make_path(in_dir) catch {};
    io.blocking().make_path(out) catch {};
    defer {
        io.blocking().delete_tree(al, in_dir) catch {};
        io.blocking().delete_tree(al, out) catch {};
    }
    for f in more { _ = copy(al, fmt.alloc_print(al, $"{found}/{f}"), fmt.alloc_print(al, $"{in_dir}/{f}")); }
    for f in before { _ = copy(al, fmt.alloc_print(al, $"{corpus}/{f}"), fmt.alloc_print(al, $"{in_dir}/{f}")); }
    const all = files_in(al, in_dir).len;
    const rc = run_child(al, abs_exe, &.{ rel, "-merge=1", "merge_out", "merge_in" }, work, capture);
    const after = files_in(al, out);
    if (rc != 0 or after.len == 0) {
        const why = if (rc == -1) ": can't run it"
            else if (rc != 0) fmt.alloc_print(al, $" (libFuzzer exited with {rc})")
            else " (nothing came out)";
        note(al, capture, fmt.alloc_print(al, $"error: minimizing the corpus failed{why}; the corpus is unchanged\n"));
        return if (rc > 0) rc else 1;
    }
    // 换掉：先删旧的输入，再把挑出来的拷回去（名字是内容的哈希）
    var blk = io.blocking();
    blk.make_path(corpus) catch {};
    for f in before { blk.delete(fmt.alloc_print(al, $"{corpus}/{f}")) catch {}; }
    for f in after { _ = copy(al, fmt.alloc_print(al, $"{out}/{f}"), fmt.alloc_print(al, $"{corpus}/{f}")); }
    note(
        al, capture,
        fmt.alloc_print(
            al,
            $"fuzz: minimized the corpus of 'fuzz \"{name}\"': {all} -> {files_in(al, corpus).len} inputs ({corpus})\n"
        )
    );
    return 0;
}

// 起子进程等它结束（program 给了时起它、argv[0] 只是名字）：capture 给了时收下标准输出和标准错误，不然接着用这个进程的
fn run_child(
    al: mem.Allocator, program: ?[]const u8, argv: []const []const u8, cwd: ?[]const u8, capture: ?*RawList(u8)
) i32 {
    const blk = io.blocking();
    if (capture != null) {
        var res = process.run(blk, al, .{ .argv, .program, .cwd, .stdout = .pipe, .stderr = .pipe }) catch return -1;
        defer res.deinit(al);
        capture.append_slice(al, res.stdout);
        capture.append_slice(al, res.stderr);
        return res.code as i32;
    }
    var child = process.spawn(blk, .{ .argv, .program, .cwd }) catch return -1;
    return child.wait(blk) as i32;
}

fn note(al: mem.Allocator, capture: ?*RawList(u8), text: []const u8) void {
    if (capture != null) {
        capture.append_slice(al, text);
    } else {
        io.eprint(text);
    }
}

// 目录里的文件名（不含子目录；从 al 分配，跟着 arena 走）
fn files_in(al: mem.Allocator, dir: []const u8) [][]const u8 {
    var names = List([]const u8).init(al);
    for e in (io.blocking().read_dir(al, dir) catch &.{}) {
        if (!e.is_dir) names.push(e.name);
    }
    return names.to_owned_slice();
}

fn copy(al: mem.Allocator, from: []const u8, to: []const u8) bool {
    const bytes = io.read_file(io.blocking(), al, from) catch return false;
    io.write_file(io.blocking(), to, bytes) catch return false;
    return true;
}

import std.core.testing;

test "给 libFuzzer 的文件夹在 Windows 上只有英文数字" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    try #expect(folder(a, "parse numbers") == "parse numbers");
    if (builtin.os == .windows)
        (try #expect(plain(found_dir(a, "随便", "x/fuzz/随便", "basalt-out"))
            and folder(a, "随便") != folder(a, "别的")));
}

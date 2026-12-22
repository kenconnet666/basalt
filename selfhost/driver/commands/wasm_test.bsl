//*
basalt test --target=wasm32-wasi / wasm64-none：wasm 的测试程序在宿主里跑（wasm32-wasi 用 wasmtime，裸的 wasm64 用 Node 加 tools/ci/wasm_run.mjs，
--runner="命令 参数" 换别的），而且一个测试起一个进程：先 --list 问出要跑的测试名，再一个个 --exact 名字 跑。
wasm 上没有切栈，测试运行器接不住 panic（native 的测试跑在自己的栈上、panic 切回来）；一个测试起一个进程，panic 或者 trap 只算这一个失败，别的照跑。
*//

import std.core.mem;
import std.core.fmt;
import std.core.time;
import std.io;
import std.io.process;
import std.core.collections.List;
import basalt.platform.target as platform;

const run_timeout_s: u64 = 120;

// 宿主里跑 .wasm 的命令（后面接 .wasm 和给测试程序的参数）：--runner 给了用它，不然 wasm32-wasi 是 wasmtime、裸的 wasm 是 Node
fn host_command(al: mem.Allocator, t: platform.Target, runner: []const []const u8) []const []const u8 {
    if (runner.len != 0) return runner;
    if (t.os == .wasi) return mem.dupe(al, []const u8, &.{ "wasmtime", "run", "--dir=." });
    const home = process.env_var(al, "BASALT_HOME") catch null;
    const script = if (home) |h| fmt.alloc_print(al, $"{h}/tools/ci/wasm_run.mjs") else "tools/ci/wasm_run.mjs";
    return mem.dupe(al, []const u8, &.{ "node", script });
}

// 行首的数（“3 passed, 0 failed” 里的 3）
fn leading_number(line: []const u8) u32 {
    var n: u32 = 0;
    for ch in line {
        if (ch < '0' or ch > '9') break;
        n = n * 10 + (ch - '0') as u32;
    }
    return n;
}

fn run_captured(
    al: mem.Allocator, host: []const []const u8, exe: []const u8, args: []const []const u8
) ?process.Output {
    var argv = List([]const u8).init(al);
    argv.append_slice(host);
    argv.push(exe);
    argv.append_slice(args);
    defer argv.deinit();
    return process.run_with(io.blocking(), al, .{ .argv = argv.items, .stdout = .pipe, .stderr = .pipe }, .{
        .timeout = time.Duration.from_secs(run_timeout_s)
    }) catch null;
}

// pass：给测试程序的选项和名字片段（--tags=…、--slow、-- 后的名字）；退出码 0 是都过了
pub fn run(
    a: mem.Allocator, exe: []const u8, t: platform.Target, runner: []const []const u8, pass: []const []const u8
) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const host = host_command(al, t, runner);
    // 每个测试单独跑时只带这些选项（名字片段已经在 --list 里用过了；json 的输出没法拼，不转）
    var opts = List([]const u8).init(al);
    defer opts.deinit();
    for x in pass {
        if (x.starts_with("--") and x != "--format=json") opts.push(x);
    }
    var list_args = List([]const u8).init(al);
    defer list_args.deinit();
    list_args.append_slice(pass);
    list_args.push("--list");
    var listed = run_captured(al, host, exe, list_args.items) ?? {
        io.eprintln($"error: can't run {host[0]} (put it on PATH, or give --runner=\"command args\")");
        return 1;
    };
    defer listed.deinit(al);
    if (listed.code != 0) {
        io.eprint(listed.stderr);
        io.eprintln($"error: listing the tests failed (exit code {listed.code})");
        return 1;
    }
    var passed: u32 = 0;
    var failed: u32 = 0;
    var names = listed.stdout.split("\n");
    while (names.next()) |raw| {
        const name = raw.trim_end();
        if (name.len == 0) continue;
        var args = List([]const u8).init(al);
        defer args.deinit();
        args.append_slice(opts.items);
        args.push("--exact");
        args.push(name);
        var res = run_captured(al, host, exe, args.items) ?? {
            io.println($"FAIL {name}  (can't run it)");
            failed += 1;
            continue;
        };
        defer res.deinit(al);
        var summary_passed: u32 = 0;
        var summary_failed: u32 = 0;
        var lines = res.stdout.split("\n");
        while (lines.next()) |line| {
            if (line.index_of(" passed, ") != null and line.index_of(" failed") != null) { // 末尾的汇总行：自己算
                summary_passed = leading_number(line);
                const at = line.index_of(" passed, ").! + " passed, ".len;
                summary_failed = leading_number(line[at..]);
            } else if (line.len != 0) {
                io.println(line);
            }
        }
        passed += summary_passed;
        failed += summary_failed;
        if (res.code != 0 and summary_failed == 0) { // 没有汇总：panic 或者 trap 把这个进程带走了
            io.println($"FAIL {name}  (the process ended with exit code {res.code})");
            if (res.stderr.len != 0) io.eprint(res.stderr);
            failed += 1;
        }
    }
    io.println($"{passed} passed, {failed} failed");
    return if (failed > 0) 1 else 0;
}

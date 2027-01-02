//*
要编出程序的命令：build / run / test / bench / fuzz / debug / check <文件或文件夹> [选项] [-- 给程序的参数 / 测试名字里的一段…]。
Request 是解析好的一条命令行；run 编、再按命令接着做（打路径、跑、调试……），退出码照跑的程序的。用法的文字在 main.bsl。
*//

import std.io;
import std.io.process;
import std.core.mem;
import std.core.fmt;
import std.core.collections.{RawList};
import std.core.testing;
import basalt.llvm.emit;
import std.diag.log;
import ..build;
import ..daemon.protocol;
import ..workspace;
import ..fuzz;
import ..hot;
import basalt.platform.target as platform;
import .debug as debugger;
import .help;
import .wasm_test;

pub const Verb = enum { build, run, test, bench, fuzz, debug, check };

const Request = struct {
    a: mem.Allocator,
    verb: Verb,
    opts: build.Options,
    input: ?[]const u8 = null,
    more: RawList([]const u8) = .{}, // test / check 能给几个文件、文件夹：第二个起在这里，一个个来
    pass: RawList([]const u8) = .{}, // 交给跑起来的程序的：-- 后面的，和测试、基准的运行器自己认的选项
    debug: debugger.Options = .{},
    runner: RawList([]const u8) = .{}, // --runner=：测试程序在哪个命令里跑（wasm 的宿主；别的系统的：模拟器、ssh 的包装）
    fuzz_time: ?[]const u8 = null, // --time=秒
    minimize: bool = false, // 只精简语料（libFuzzer 的 -merge），不跑新的

    fn deinit(self: *Request) void {
        self.pass.deinit(self.a);
        self.runner.deinit(self.a);
        self.more.deinit(self.a);
    }

    // 文件和选项的先后随便；写错了的报了、给 false
    fn parse(self: *Request, rest: []const []const u8) bool {
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const x = rest[i];
            if (x == "--") {
                self.pass.append_slice(self.a, rest[i + 1 ..]);
                break;
            }
            if (x == "-o" and self.verb == .build and i + 1 == rest.len) {
                log.err($"-o is followed by the file to write: basalt build -o name");
                return false;
            }
            if (x == "-o" and self.verb == .build) {
                i += 1;
                self.opts.output = rest[i];
            } else if (!x.starts_with("-")) {
                if (self.input) |first| {
                    if (self.verb == .run or self.verb == .debug) { // basalt run x.bsl 甲 乙：文件后面头一个不是选项的起，都是程序的参数（同 go run）
                        self.pass.append_slice(self.a, rest[i..]);
                        break;
                    }
                    if (self.verb != .test and self.verb != .check) {
                        log.err($"more than one file: {first} and {x} ('test' and 'check' take several)");
                        return false;
                    }
                    self.more.push(self.a, x);
                } else {
                    self.input = x;
                }
            } else if (!self.option(x)) {
                return false;
            }
        }
        if (self.verb == .fuzz and self.pass.items.len != 0) self.opts.fuzz = self.pass.items[0]; // -- 后面是模糊测试块名字的一段
        // -o shapes.dll、-o libshapes.so：名字就说了要什么
        const out = self.opts.output;
        if (self.opts.library == .none and out.len != 0) {
            const t = self.opts.target;
            if (t.has_dlls() and out.ends_with(t.dll_suffix())) self.opts.library = .shared // 裸机的 -o fw.elf 是程序
            else if (out.ends_with(".a") or out.ends_with(".lib")) self.opts.library = .archive;
        }
        // wasm 的一个模块本来就把 export fn 都露出去，装它的是页面、宿主程序：没有“动态库”这一说，照平常的编
        if (self.opts.library == .shared and self.opts.target.is_wasm()) self.opts.library = .none;
        if (self.opts.library == .archive and self.opts.target.is_wasm()) {
            log.err("a wasm module is linked whole here, there's no static library for it: list the C files in package.jsonc ('\"c\": { \"sources\": [\"part.c\"] }'), or build a module and load that");
            return false;
        }
        return true;
    }

    fn option(self: *Request, x: []const u8) bool {
        const eq = x.index_of("=");
        const key = if (eq) |k| x[0..k] else x;
        const value: ?[]const u8 = if (eq) |k| x[k + 1 ..] else null;
        const known = if (value) |v| self.valued(key, v, x) else self.flag(x);
        return known ?? {
            const hint = self.other_tools(key);
            const near = if (hint.len == 0) help.near_option(key, help.commands) else "";
            if (hint.len == 0 and near.len == 0 and self.verb == .run and self.input != null) { // 多半是给程序的
                log.err($"unknown option {x}; to give it to the program, put '--' first: basalt run {self.input} -- {x}");
                return false;
            }
            log.err($"unknown option {x}{if (hint.len != 0) "; " else if (near.len != 0) "; did you mean " else ""}{hint}{near}");
            return false;
        };
    }

    // 别的工具链里这么写的，这里怎么写
    fn other_tools(self: *const Request, key: []const u8) []const u8 {
        return switch (key) {
            "--filter", "--test-filter", "--name", "--only", "--grep", "--run", "-k", "-t" =>
                if (self.verb == .test or self.verb == .bench)
                "to run some of them, put part of their names after '--': basalt test file.bsl -- name"
                else "",
            "-O", "-O1", "-O2", "-O3", "-Os", "--optimize", "-Doptimize", "--opt-level" =>
                "write --release for an optimized build (add --checks to keep the bounds and overflow checks)",
            "--leaks", "--memcheck", "--leak-check", "--check-leaks", "--detect-leaks" => if (self.verb == .test)
                "tests already look: what testing.allocator() gave out and nobody freed fails the test"
                else "'basalt run --leaks file.bsl' says what heap.gpa() memory is never freed",
            "-g", "--debug" => "debug info is always there, in release builds too",
            "-j" => "write --jobs=n",
            "--fix" => "'basalt fix' applies the fixes the diagnostics carry (--check only lists them)",
            "-target" => "write --target=x86_64-linux",
            "--no-run", "--test-no-run", "--compile-only" => if (self.verb == .test)
                "to build the tests without running them: basalt build --tests file.bsl" else "",
            "-v", "--verbose" => "write --time-trace to see where the time goes, --comptime-profile for the compile-time code",
            else => "",
        };
    }

    // --名字；不认识（或者这个命令没有）是 null，false 是报过错了
    fn flag(self: *Request, x: []const u8) ?bool {
        const o = &self.opts;
        const v = self.verb;
        switch (x) {
            "--release" => o.release = true,
            "--checks" => o.checks = true, // release 档也查下标、溢出这些
            "--deny-warnings" => o.deny_warnings = true,
            "--hints" => o.hints = true,
            "--comptime-profile" => o.comptime_profile = true, // 编译期求值花在哪：查完打一张表
            "--emit-llvm" => o.emit_llvm = true,
            "--time-trace" => o.time_trace = true, // 各阶段和每个 pass 的时间写成 <out_dir>/time-trace.json
            "--profile" => o.profile = true,
            "--pgo-gen" => o.pgo_gen = true,
            "--coverage" => where (v != .fuzz) o.coverage = true,
            "--hot" => where (v == .run) o.hot = true,
            "--leaks" => where (v == .run) o.leaks = true,
            "--shared" => where (v == .build) o.library = .shared, // 编成动态库，旁边放头文件
            "--static" => where (v == .build) o.library = .archive,
            "--remarks" => where (v == .build) o.remarks = true,
            "--test", "--tests" => where (v == .build) o.tests = true,
            "--minimize" => where (v == .fuzz) self.minimize = true,
            "--lldb" => where (v == .debug) self.debug.lldb = true,
            "--batch" => where (v == .debug) self.debug.batch = true,
            "--exe" => where (v == .debug) self.debug.existing = true,
            "--slow" => where (v == .test or v == .bench) self.pass.push(self.a, x), // 交给测试程序（运行器认）
            "--bless" => where (v == .test) self.pass.push(self.a, x),
            else => return null,
        }
        return true;
    }

    // --名字=值
    fn valued(self: *Request, key: []const u8, value: []const u8, x: []const u8) ?bool {
        const o = &self.opts;
        const v = self.verb;
        switch (key) {
            "--out-dir" => o.out_dir = value,
            "--cache-dir" => o.cache_dir = value,
            "--cpu" => o.cpu = value, // CPU 档（x86-64-v4、apple-m1、znver4、native……）
            "--preload" => o.preload = value, // 这个库放在链接输入的最前面、进程一起来先载它（编译器自己接 mimalloc）
            "--pgo-use" => o.pgo_use = value,
            "--jobs", "--threads" => o.jobs = fmt.parse_int(u32, value, 10) catch {
                log.err($"{key} takes a number, not '{value}'");
                return false;
            },
            "--target" => {
                o.target = platform.parse(value) ?? {
                    log.err($"unknown target '{value}' (known: {platform.known}; or a triple like aarch64-linux-gnu)");
                    return false;
                };
                o.package_target = false; // 写明的优先于 package.jsonc 的 "target"
            },
            "--sanitize" => o.sanitize = if (value == "address") 1 else if (value == "thread") 2 else return null,
            "--linker" => where (value == "lld") o.lld_only = true, // 不用自己的链接器
            "--format" => where (value == "json") { // 诊断一条一行 JSON；test / bench 的结果也是（交给测试程序）
                o.json_diags = true;
                if (v == .test or v == .bench) self.pass.push(self.a, x);
            },
            "--objects" => where (v == .build) o.objects_to = value, // 出完目标文件就停、拷到这个目录、不链接（macOS 的种子：Linux 上交叉编出、macOS 上链）
            "--tags" => where (v == .test or v == .bench) self.pass.push(self.a, x),
            "--save", "--baseline" => where (v == .bench) self.pass.push(self.a, x), // 交给基准的运行器
            "--time" => where (v == .bench) self.pass.push(self.a, x),
            "--time" => where (v == .fuzz) self.fuzz_time = value,
            "--runner" => where (v == .test) { // "命令 参数"，空格隔开；默认 wasm32-wasi 用 wasmtime、裸的 wasm 用 Node
                var it = value.split(" ");
                while (it.next()) |p| {
                    if (p.len != 0) self.runner.push(self.a, p);
                }
            },
            else => return null,
        }
        return true;
    }

    // 合不到一起的选项：报了给退出码
    fn conflict(self: *const Request) ?u8 {
        const o = &self.opts;
        const v = self.verb;
        // 热重载、模糊测试、调试在编译器的进程里接着程序做：只对宿主（交叉编译的程序交给模拟器或者那台机器跑）
        if (!o.target.eql(platform.host) and (o.hot or v == .fuzz or v == .debug or v == .bench)) {
            log.err($"{if (o.hot) "run --hot" else #tag_name(v)} works only for this machine's target ({platform.host.name()}), not --target={o.target.name()}");
            return 2;
        }
        if (v == .fuzz and platform.host.os == .windows and platform.host.arch != .x86_64) { // 工具链里没有这种的 libFuzzer
            log.err("fuzzing needs libFuzzer, and there is none for Windows on this processor: run it under Linux (WSL has it); 'basalt test' still runs every saved input");
            return 2;
        }
        if (self.debug.lldb and self.debug.batch) {
            log.err("--batch requires the native debugger");
            return 2;
        }
        if (o.pgo_gen and (o.coverage or o.pgo_use.len != 0)) { // 都是 profile 运行时的计数，一次只插一种
            log.err("--pgo-gen counts for PGO; it doesn't go with --coverage or --pgo-use");
            return 1;
        }
        if (o.cpu.contains(",") and v != .build) { // 各编一份的产物给不同的机器用；这台机器跑不了的档（v4）不能拿来跑、测
            log.err($"--cpu with several CPUs builds one program per CPU; it works with 'build', not '{#tag_name(v)}'");
            return 2;
        }
        if (o.remarks and !o.release) { // 优化备注来自 -O2 的 pass：要写明 release（显式，不悄悄换档）
            log.err("--remarks shows what the optimizer did and didn't do; it needs --release");
            return 1;
        }
        return null;
    }
};

pub fn verb(s: []const u8) ?Verb {
    for f in #fields(Verb) {
        if (f.name == s) return #field(Verb, f.name);
    }
    return null;
}

pub fn run(a: mem.Allocator, v: Verb, rest: []const []const u8) u8 {
    var q = Request{
        .a, .verb = v,
        // bench：按 O2 编，跑 bench 块
        .opts = .{
            .tests = v == .test,
            .benches = v == .bench,
            .release = v == .bench,
            .check_only = v == .check,
            .fuzz = if (v == .fuzz) "" else null,
            .package_target = true
        },
    };
    defer q.deinit();
    if (!q.parse(rest)) return 2;
    if (q.conflict()) |code| return code;
    // 不给路径：test、check 是当前文件夹，别的是当前文件夹的 main.bsl
    const first = q.input ?? if (v == .test or v == .check) "."
        else if (io.is_file(io.blocking(), "main.bsl")) "main.bsl"
        else {
            const what = if (io.is_file(
                io.blocking(), "index.bsl"
            )) "this package is a library (index.bsl): 'basalt test' runs its tests"
                else if (io.is_file(io.blocking(), "package.jsonc")) "there's no main.bsl here"
                else "there's no main.bsl here; 'basalt init' starts a package";
            log.err($"{#tag_name(v)}: which file? ({what})");
            return 2;
        };
    // 给了几个：一个个来（各编各的、各打各的结果），有一个不行就是不行。几个都用到的文件里的错只打头一次
    var heard = build.Heard{};
    defer heard.deinit(a);
    q.opts.heard = &heard;
    const code = one(a, &q, v, first, rest);
    var worst = if (code == workspace.no_match) 0 else code;
    var matched = code != workspace.no_match;
    for x in q.more.items {
        const c = one(a, &q, v, x, rest);
        if (c == workspace.no_match) continue;
        matched = true;
        worst = #max(worst, c);
    }
    return if (matched) worst else workspace.no_match;
}

fn one(a: mem.Allocator, q: *Request, v: Verb, file: []const u8, rest: []const []const u8) u8 {
    if (!file.contains(".") and !file.contains("/") and !io.exists(io.blocking(), file)) { // 一个光词，又没有这个文件、文件夹
        if (v == .test or v == .bench) { // basalt test parse：想按名字跑
            log.err($"there's no file or folder '{file}'; tests are picked by a part of their name after '--': basalt {#tag_name(v)} -- {file}");
            return 2;
        }
        if (v == .run and io.is_file(io.blocking(), "main.bsl")) { // basalt run 甲 乙：想给程序参数
            log.err($"there's no file or folder '{file}'; what the program gets goes after '--': basalt run -- {file}");
            return 2;
        }
    }
    // 工作区的根（有 basalt.workspace.jsonc 的文件夹）：test / check / build 跑全部成员
    if (v == .test or v == .check or v == .build) {
        if (workspace.members(a, file)) |ms| {
            defer workspace.free(a, ms);
            return workspace.run(a, #tag_name(v), file, ms, rest, q.opts);
        }
    }
    // basalt run .、basalt build .（同 go run .）：文件夹里的 main.bsl。build --test 文件夹是编整个包的测试，不走这里
    if ((v in .{ .run, .debug } or v == .build and !q.opts.tests) and io.is_dir(io.blocking(), file)) {
        const inside = io.path.join(a, file, "main.bsl");
        defer mem.free(a, inside);
        if (io.is_file(io.blocking(), inside)) return one(a, q, v, inside, rest);
        log.err($"{#tag_name(v)}: which file? {file} is a folder with no main.bsl in it");
        return 2;
    }
    if (v == .debug and file.all(|ch| => ch >= '0' and ch <= '9')) // basalt debug 1234：附加上去，同 stacks、profile
        return debugger.attach(a, fmt.parse_int(u32, file, 10) catch return 2, q.debug);
    if (q.debug.existing or (v == .debug and debugger.is_program(file)))
        return debugger.run(a, file, q.pass.items, q.debug);
    if (v != .check and v != .build) {
        var arena = mem.Arena.init(a);
        build.add_toolchain_to_path(arena.allocator()); // 跑起来的程序找得到 llvm-symbolizer、编译器的库
        arena.deinit();
    }
    if (q.opts.hot) return hot.run(a, file, q.opts, q.pass.items); // 按函数打补丁的热重载会话
    if (v == .build and q.opts.cpu.contains(",")) return tiers(a, q, file);
    if (q.opts.leaks and q.opts.release) {
        log.err("--leaks needs the debug build (a release build's heap doesn't look): leave --release out");
        return 1;
    }
    const r = build.build(a, file, q.opts);
    defer build.free_result(a, r);
    if (!r.ok) return 1;
    switch (v) {
        .check => return 0,
        .build => return built(a, q.opts, r),
        .debug => return debugger.run(a, r.exe, q.pass.items, q.debug),
        .fuzz => return fuzzing(q, r),
        .test => if (q.opts.target.is_wasm()) return wasm_test.run(
            a, r.exe, q.opts.target, q.runner.items, q.pass.items
        ), // 一个测试起一个进程
        .run, .bench => {},
    }
    return program(q, r);
}

// build 编好以后：优化备注、PGO 的提示，产物的路径打在标准输出上
fn built(a: mem.Allocator, opts: build.Options, r: build.Result) u8 {
    for x in r.remarks {
        io.eprintln($"{io.path.display(a, x.file)}:{x.line}:{x.col}: remark[{x.pass}]: {x.message}");
    }
    if (opts.pgo_gen)
        io.eprintln($"note: run it on typical work; it writes its counts into {opts.out_dir}/pgo, then build with --pgo-use={opts.out_dir}/pgo");
    if (opts.library == .archive) {
        const more = build.system_libs(opts.target);
        if (more.len != 0) io.eprintln($"note: a program that links it also needs {more.join(a, " ")}");
    }
    io.println(io.path.display(a, r.exe));
    return 0;
}

// --cpu=x86-64-v2,v3,v4,native：写了几档就各编一份，产物名带档（app-x86-64-v3.exe），一行打一个路径
// （用户 2026-12-18 定；不做一个文件里装几档、启动时分派的胖包）。只写 v2 / v3 / v4 的是 x86-64-v2 这几个的简写
fn tiers(a: mem.Allocator, q: *const Request, file: []const u8) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var seen: RawList([]const u8) = .{};
    var worst: u8 = 0;
    var it = q.opts.cpu.split(",");
    while (it.next()) |raw| {
        const cpu = cpu_name(al, raw.trim());
        if (cpu.len == 0 or seen.items.contains(cpu)) continue;
        seen.push(al, cpu);
        var opts = q.opts;
        opts.cpu = cpu;
        opts.name_tag = fmt.alloc_print(al, $"-{cpu}");
        if (opts.output.len != 0) opts.output = tagged(al, opts.output, opts.name_tag);
        const r = build.build(a, file, opts);
        defer build.free_result(a, r);
        worst = #max(worst, if (r.ok) built(a, opts, r) else 1);
    }
    if (seen.items.len == 0) {
        log.err("--cpu= needs a CPU name");
        return 2;
    }
    return worst;
}

fn cpu_name(al: mem.Allocator, x: []const u8) []const u8 {
    if (x.len == 2 and x[0] == 'v' and x[1] >= '2' and x[1] <= '4') return fmt.alloc_print(al, $"x86-64-{x}");
    return x;
}

// -o 给的路径在扩展名前面插上档：out/app.exe → out/app-x86-64-v3.exe；没有扩展名的接在后面
fn tagged(al: mem.Allocator, path: []const u8, tag: []const u8) []const u8 {
    const ext = io.path.extension(path);
    return fmt.alloc_print(al, $"{path[0 .. path.len - ext.len]}{tag}{ext}");
}

test "build --cpu=几档：简写、-o 的路径里插上档" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const al = arena.allocator();
    try #expect(cpu_name(al, "v3") == "x86-64-v3"
        and cpu_name(al, "native") == "native"
        and cpu_name(al, "v8") == "v8");
    try #expect(tagged(al, "out/app.exe", "-x86-64-v3") == "out/app-x86-64-v3.exe");
    try #expect(tagged(al, "out.d/app", "-native") == "out.d/app-native");
}

fn fuzzing(q: *const Request, r: build.Result) u8 {
    var arena = mem.Arena.init(q.a);
    defer arena.deinit();
    const al = arena.allocator();
    var args: RawList([]const u8) = .{};
    defer args.deinit(al);
    if (q.fuzz_time) |t| args.push(al, fmt.alloc_print(al, $"-max_total_time={t}"));
    const out = q.opts.out_dir;
    const rc = if (q.minimize) fuzz.minimize(al, r.exe, r.fuzz_name, r.fuzz_corpus, out, null)
        else fuzz.run(al, r.exe, r.fuzz_name, r.fuzz_corpus, out, args.items, null);
    return if (rc < 0) 1 else #trunc(u8, rc as u32);
}

// 跑编好的程序（测试、基准的运行器也是它）；常驻时请命令行那头跑（终端、标准输入、Ctrl+C 在那边）
fn program(q: *const Request, r: build.Result) u8 {
    var arena = mem.Arena.init(q.a);
    defer arena.deinit();
    const al = arena.allocator();
    var argv: RawList([]const u8) = .{};
    defer argv.deinit(al);
    argv.append_slice(al, q.runner.items);
    argv.push(al, r.exe);
    argv.append_slice(al, q.pass.items);
    if (q.verb == .bench) argv.push(al, fmt.alloc_print(al, $"--bench-dir={q.opts.out_dir}/bench")); // 基线放在输出目录里（std.core.diag.bench）
    if (q.verb == .test) argv.push(al, fmt.alloc_print(al, $"--times-file={r.exe}.times")); // 上次各测试的用时：慢的先派（std.diag.testing.runner）；跟着测试程序，各包一份
    if (q.opts.coverage) io.blocking().delete(r.profraw) catch {}; // 上一次的计数
    const with: []const process.EnvVar = if (q.opts.leaks) &.{.{ .name = "BASALT_LEAKS", .value = "1" }} else &.{};
    const code = protocol.run_program(q.a, argv.items, with, q.verb == .run and !q.opts.coverage) ?? {
        const t = q.opts.target;
        if (q.runner.items.len != 0) {
            log.err($"can't run {q.runner.items[0]} (from --runner)");
        } else if (t.eql(platform.host)) {
            log.err($"can't run {r.exe}");
        } else {
            const how = if (q.verb == .test) "; 'basalt build --tests' only builds it, --runner=\"command args\" runs it in an emulator"
                else "";
            log.err($"built {r.exe}, but this machine ({platform.host.name()}) can't run a program for {t.name()}{how}");
        }
        return 1;
    };
    if (q.opts.coverage) io.eprint(build.coverage_report(al, r));
    return code;
}

test "run 后面的参数：文件之后头一个不是选项的起，都给程序；-- 后面的也是" {
    const a = testing.allocator();
    var r = Request{ .a, .verb = .run, .opts = .{} };
    defer r.deinit();
    try #expect(r.parse(&.{ "x.bsl", "out/cut", "film", "--fast" }));
    try #expect(r.input.! == "x.bsl" and r.pass.items.len == 3 and r.pass.items[2] == "--fast");
    var q = Request{ .a, .verb = .run, .opts = .{} };
    defer q.deinit();
    try #expect(q.parse(&.{ "x.bsl", "--", "-n" }) and q.pass.items.len == 1);
    var t = Request{ .a, .verb = .check, .opts = .{} };
    defer t.deinit();
    try #expect(t.parse(&.{ "a.bsl", "b.bsl" }) and t.more.items.len == 1);
    var k = Request{ .a, .verb = .run, .opts = .{} };
    defer k.deinit();
    try #expect(k.parse(&.{ "--leaks", "x.bsl", "--leaks" }) and k.opts.leaks and k.pass.items.len == 0);
}

test "-o 的名字就说了要什么：.dll、.so 是动态库；裸机的 .elf、网页的 .wasm 是程序" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    for x in [_].{ []const u8, []const u8, emit.Library }{
        .{ "x86_64-windows", "a.dll", .shared },
        .{ "x86_64-linux", "liba.so", .shared },
        .{ "x86_64-linux", "a.dll", .none },
        .{ "thumbv6m-none", "fw.elf", .none },
        .{ "wasm32-none", "page.wasm", .none },
        .{ "x86_64-linux", "liba.a", .archive }
    } {
        var r = Request{ .a = arena.allocator(), .verb = .build, .opts = .{} };
        const target = fmt.alloc_print(arena.allocator(), $"--target={x.0}");
        try #expect(r.parse(&.{ "main.bsl", target, "-o", x.1 }) and r.opts.library == x.2);
    }
}

test "不认识的开关：照别的工具链写的，说这里怎么写；只对有这回事的命令说" {
    var q = Request{ .a = testing.allocator(), .verb = .test, .opts = .{} };
    defer q.deinit();
    try #expect(q.other_tools("--filter").ends_with("basalt test file.bsl -- name"));
    try #expect(q.other_tools("-O2").contains("--release") and q.other_tools("--nope").len == 0);
    q.verb = .build;
    try #expect(q.other_tools("--filter").len == 0);
}

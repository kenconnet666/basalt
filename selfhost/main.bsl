// basalt-core：编译器本体（编译器、测试、构建、格式化、语言服务器都在这个程序里；C++ 只留 native/ 的薄层）：
// build / run / test / bench / fuzz / debug / check / fmt / fix / doc / add / explain / env / clean / test-cases，
// def / refs / types / symbols / rename / actions / complete（给代理的，同 MCP 的工具：ide/servers/mcp.bsl），
// lsp / mcp（标准输入输出上的语言服务器、MCP），daemon（常驻的编译器），dump tokens|ast|check|c-import|index|llvm（查编译器自己用）；
// 不带命令时打用法。用户调的 basalt 是小客户端（driver/daemon/client.bsl）：一次性的命令交给常驻的这个程序、别的直接起它
import std.io;
import std.io.process;
import std.core.mem;
import std.core.fmt;
import std.diag.log;
import std.core.collections.{List, RawList};
import std.lsp;
import std.mcp;
import basalt.ide.lsp as lsp_server;
import basalt.ide.dump as ide_dump;
import basalt.ide.dap;
import basalt.ide.mcp as mcp_server;
import basalt.syntax.lexer;
import basalt.syntax.ast;
import basalt.syntax.parser;
import basalt.front.cases;
import basalt.driver.build;
import basalt.driver.build.live;
import basalt.driver.fuzz;
import basalt.driver.hot;
import basalt.driver.explain;
import basalt.driver.debug as debugger;
import basalt.driver.rewrite;
import basalt.driver.docgen;
import basalt.driver.cases as test_cases;
import basalt.driver.wasm_test;
import basalt.pkg.packages;
import basalt.driver.workspace;
import basalt.driver.protocol;
import basalt.platform.toolchain;
import basalt.driver.server as daemon_server;
import basalt.platform.target as platform;
import builtin;
import std.core.c;

pub fn main() void {
    const a = mem.c_allocator();
    var args = process.args(a) catch process.exit(1);
    const code = run_command(a, args.list);
    if (code != 0) process.exit(code); // LSP 没收到 shutdown 就 exit：退出码 1（LSP 的规矩）；用法不对是 2
    args.deinit(a);
}

// 跑一条命令（argv[0] 是程序名），给退出码（资源都在这里收尾）：命令行里直接跑、常驻进程收到的请求（driver/daemon/server.bsl）都走这里
fn run_command(a: mem.Allocator, argv: []const []const u8) u8 {
    if (argv.len < 2) return usage(argv[0]);
    const what: []const u8 = argv[1];
    // 转储：记号、语法树、诊断、C 头文件翻成的源码、LSP 的索引、LLVM IR
    if (what == "dump" and argv.len == 5 and argv[2] == "llvm" and argv[4] == "--release") return dump_llvm(a, argv[3], true);
    if (what == "dump" and argv.len == 5 and argv[2] == "edits") return ide_dump.check_edits(a, argv[3], fmt.parse_int(usize, argv[4], 10) catch return usage(argv[0]));
    if (what == "dump" and argv.len == 5 and argv[2] == "live") return live.check(a, argv[3], argv[4], 12); // 留着的构建：改一处编一次，核对
    if (what == "dump" and argv.len == 4) {
        const kind = argv[2];
        const file = argv[3];
        if (kind == "tokens") return tokens(a, file);
        if (kind == "ast") return syntax_tree(a, file);
        if (kind == "check") {
            cases.dump_check(a, file);
            return 0;
        }
        if (kind == "c-import") return build.dump_c_import(a, file);
        if (kind == "index") return ide_dump.dump_index(a, file); // LSP 的索引
        if (kind == "edits") return ide_dump.check_edits(a, file, 40); // 增量检查和从头查对拍
        if (kind == "llvm") return dump_llvm(a, file, false);
        return usage(argv[0]);
    }
    if ((what == "build" or what == "run" or what == "bench" or what == "fuzz" or what == "debug") and argv.len >= 3) return build_cmd(a, what, argv[2..]);
    if (what == "test" or what == "check") return build_cmd(a, what, argv[2..]); // 不给路径是当前文件夹
    if (what == "explain" and argv.len == 3) return explain_cmd(a, argv[2]);
    if (what == "dap" and argv.len == 2 and debugger.supported) return dap.run(a);
    if (what == "env" and argv.len == 2) return env_cmd(a);
    if (what == "clean") return clean_cmd(a, argv[2..]);
    if (what == "fmt") return rewrite.fmt_cmd(a, argv[2..]);
    if (what == "fix") return rewrite.fix_cmd(a, argv[2..]);
    if (what == "doc") return docgen.doc_cmd(a, argv[2..]);
    if (what == "add") return packages.add_cmd(a, argv[2..]);
    if (what == "pack") return packages.pack_cmd(a, argv[2..]);
    if (what == "update") return packages.update_cmd(a, argv[2..]);
    if (what == "deps") return packages.deps_cmd(a, argv[2..]);
    if (what == "pkgs") return packages.pkgs_cmd(a, argv[2..]);
    if (what == "version" or what == "--version") {
        io.println($"basalt {toolchain.version}");
        return 0;
    }
    if (what == "test-cases") return test_cases.test_cases_cmd(a, argv[2..]);
    if (what == "daemon") return daemon_cmd(a, argv[2..]);
    if (mcp_server.is_command(what)) return mcp_server.cli(a, what, argv[2..]); // 给代理的：同 MCP 的工具
    if (what != "lsp" and what != "mcp") return usage(argv[0]);
    if (what == "lsp") {
        var server = lsp_server.Server.init(io.blocking(), a);
        defer server.deinit();
        var srv = lsp.Server.init(io.blocking(), a, io.stdin(), io.stdout());
        defer srv.deinit();
        srv.info = .{ .name = "basalt (selfhost)", .version = toolchain.version };
        return server.serve(&srv) catch 1;
    }
    var tools = mcp_server.Tools.init(io.blocking(), a) catch return 1;
    defer tools.deinit();
    var srv = mcp.Server.init(io.blocking(), a, io.stdin(), io.stdout(), .{ .name = "basalt (selfhost)", .version = toolchain.version });
    defer srv.deinit();
    srv.instructions = mcp_server.instructions; // 读代码、改代码各按什么顺序用哪些工具（同 gopls 的 MCP）
    srv.run(&tools as mcp.Handler) catch return 1;
    return 0;
}

// basalt-core daemon --socket=路径 [--idle=秒]：常驻的编译器（driver/daemon/server.bsl；客户端 basalt 连不上时自己起它）
fn daemon_cmd(a: mem.Allocator, rest: []const []const u8) u8 {
    var path: ?[]const u8 = null;
    var idle: u32 = 600; // 闲 10 分钟自己退（用户 2026-12-13 定）
    for x in rest {
        if (x.starts_with("--socket=")) {
            path = x["--socket=".len..];
        } else if (x.starts_with("--idle=")) {
            idle = fmt.parse_int(u32, x["--idle=".len..], 10) catch {
                log.err($"daemon: bad --idle: {x}");
                return 2;
            };
        } else {
            log.err($"daemon: unknown option {x}");
            return 2;
        }
    }
    const p = path;
    if (p == null) {
        log.err("daemon: which socket? (--socket=path)");
        return 2;
    }
    return daemon_server.serve(a, p, idle, run_command);
}

// basalt dump llvm：每个模块按 debug / release 档优化完的 IR（不做 ThinLTO），按模块的先后打
fn dump_llvm(a: mem.Allocator, file: []const u8, release: bool) u8 {
    const r = build.build(a, file, .{ .release, .dump_ir = true, .quiet = false });
    defer build.free_result(a, r);
    return if (r.ok) 0 else 1;
}

fn usage(self_name: []const u8) u8 {
    io.eprintln($"usage: {self_name} <command> …");
    io.eprint(
        \\  lsp | mcp | dap                             language server / MCP / debug adapter on stdin and stdout
        \\  daemon --socket=path [--idle=seconds]       the resident compiler the basalt command talks to (it starts one itself;
        \\                                              BASALT_DAEMON=0 or CI: run each command in a fresh basalt-core)
        \\  build <file.bsl> [options]                  build; prints the program's path
        \\  run <file.bsl> [options] [-- args…]         build and run (--hot: patch functions while it runs)
        \\  test <file.bsl> [options] [--tags=a,b,!c] [--slow] [-- name-part…]   run the test blocks (wasm targets: one process per test; --runner="cmd args")
        \\  bench <file.bsl> [--time=s] [--save=name] [--baseline=name] [-- name-part…]   run the bench blocks (built with -O2), compare with a baseline
        \\  debug <file.bsl> [--batch] [-- args…]       build and debug (type help for commands, --batch reads a script from stdin)
        \\  debug --exe <program> [-- args…]            debug an existing executable with symbols (--lldb to use LLDB)
        \\  fuzz <file.bsl> [--time=seconds] [--minimize] [-- name-part]   run a fuzz block under libFuzzer
        \\  explain <code>                              what an error code means (S021, L004, …)
        \\  env                                         the toolchain's paths (JSON)
        \\  clean [--out-dir=dir]                       remove the output folder
        \\  fmt [--check] [path…]                       format .bsl files (only whitespace; --check lists them)
        \\  fix [--check] [--only=S102,…] [path…]       apply the fixes the diagnostics carry (--check lists them; --only: just these codes)
        \\  doc [path] [--out=dir]                      Markdown for the package's pub declarations (basalt-out/doc)
        \\  add <url> [name] [--dir=folder]             download a package, pin its hash in package.jsonc's "deps"
        \\  pack [folder] [--out=folder] [--url=prefix]  pack a package as a release .tar.gz, print its hash and a "deps" line
        \\  update [name]                               move GitHub release deps to their latest release (url and hash)
        \\  deps [folder]                               the dependency tree: where each package comes from
        \\  pkgs [list | gc [--days=30]]                the machine-wide package store: list it, remove packages unused for a while
        \\  version                                     the toolchain's version
        \\  test-cases [--slow] [--target=t] [path-part…] run tests/cases (lex, syntax, sema, run) and check their expectations
        \\  check [path] [--deny-warnings]              check without generating code (a folder: the whole package)
        \\  dump tokens|ast|check|c-import <file.bsl>   dump tokens / syntax tree / what the checker made of it / C headers as basalt
        \\  def | refs | types | symbols | rename | actions | complete FILE:LINE[:COL] …   for agents: the MCP tools on the command line
        \\                                              (where a name is declared, its uses, types per line, declarations, rename,
        \\                                              quick fixes and refactorings, completion; run one without arguments for its usage)
        \\options: --release [--checks: keep the debug build's bounds and overflow checks] --test --emit-llvm --jobs=N --sanitize=address|thread --profile --coverage --hot --out-dir=dir
        \\         --pgo-gen (count branches and calls; the program writes <out-dir>/pgo/*.profraw when it exits)
        \\         --pgo-use=file.profdata|file.profraw|dir (lay out hot and cold code from those counts; a dir's .profraw are merged)
        \\         --target=t (x86_64-linux, aarch64-linux, riscv64-linux, x86_64-linux-musl, x86_64-windows, aarch64-macos …, or a triple; default: this machine)
        \\         --objects=dir (build: copy unlinked object files to dir; main is optional)
        \\         --preload=lib:symbol (link lib first so the loader loads it before the rest, e.g. an allocator like mimalloc)
        \\         --cpu=x86-64|x86-64-v2|x86-64-v3|x86-64-v4|apple-m1|neoverse-n1|<an LLVM CPU>|native (default: x86-64-v3 / armv8-a)
        \\         --deny-warnings --hints --format=json (diagnostics as one JSON object per line; test results too)
        \\         --time-trace (each phase and pass's time in <out-dir>/time-trace.json, for Perfetto / chrome://tracing)
        \\         -o output --remarks (build; with --release: what the optimizer did and didn't do)
        \\
    );
    return 2;
}

fn explain_cmd(a: mem.Allocator, code: []const u8) u8 {
    const text = explain.explain(a, code);
    if (text == null) {
        log.err($"no error code '{code}' (codes look like S021, L004, P001, B002, C001)");
        return 1;
    }
    io.print(text);
    mem.free(a, text);
    return 0;
}

// 工具链的各个路径（JSON；编辑器插件读它找 lldb 和格式化器）；路径用本机的分隔符
fn env_cmd(a: mem.Allocator) u8 {
    var arena = mem.Arena.init(a);
    const al = arena.allocator();
    const exe = (process.exe_path(al) catch null) ?? "";
    var out: RawList(u8) = .{};
    out.append_slice(al, "{\n");
    json_field(al, &out, "exe", exe, false);
    if (debugger.supported) json_field(al, &out, "dap", exe, false);
    const dir = toolchain.install_dir(al);
    if (toolchain.runtime_dir(al, dir, "basalt_rt.h")) |rt| json_field(al, &out, "runtime", rt, false);
    if (toolchain.runtime_dir(al, dir, "basalt_lldb.py")) |rt| json_field(al, &out, "lldb_formatters", io.path.join(al, rt, "basalt_lldb.py"), false);
    if (toolchain.binary(al, dir, "clang")) |cc| json_field(al, &out, "clang", cc.path, false);
    if (toolchain.lldb(al, dir, false)) |path| json_field(al, &out, "lldb", path, false);
    if (toolchain.lldb(al, dir, true)) |path| json_field(al, &out, "lldb_dap", path, false);
    json_field(al, &out, "target", c.span(platform.host.triple()), true);
    out.append_slice(al, "}\n");
    io.print(out.items);
    out.deinit(al);
    arena.deinit();
    return 0;
}

// "名字": "路径"（本机的分隔符、按 JSON 转义）
fn json_field(al: mem.Allocator, out: *RawList(u8), name: []const u8, value: []const u8, last: bool) void {
    out.append_slice(al, fmt.alloc_print(al, $"  \"{name}\": \""));
    for ch0 in value {
        const ch = if (builtin.os == .windows and ch0 == '/') '\\' else ch0;
        if (ch == '\\' or ch == '"') out.push(al, '\\');
        out.push(al, ch);
    }
    out.append_slice(al, if (last) "\"\n" else "\",\n");
}

// 删产物目录（默认同 build 的 out_dir）
fn clean_cmd(a: mem.Allocator, rest: []const []const u8) u8 {
    var dir = (build.Options{}).out_dir;
    for x in rest {
        if (!x.starts_with("--out-dir=")) return usage("basalt");
        dir = x[10..];
    }
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    io.blocking().delete_tree(arena.allocator(), dir) catch {};
    if (io.exists(io.blocking(), dir)) {
        log.err($"can't remove {dir}");
        return 1;
    }
    return 0;
}

// 一行一个记号「行:列 种类 原文」，诊断写到标准错误；列按码点数（同 basalt dump tokens）。有错是 1
fn tokens(a: mem.Allocator, path: []const u8) u8 {
    const text = io.read_file(io.blocking(), a, path) catch |e| {
        log.err($"can't read {path}: {#error_name(e)}");
        return 1;
    };
    defer mem.free(a, text);
    var diags = lexer.Diags{ .a };
    defer diags.deinit();
    const toks = lexer.lex(a, text, &diags);
    defer mem.free(a, toks);
    var at = Cursor{ .text };
    for t in toks {
        at.seek(t.begin);
        if (t.end > t.begin) io.println($"{at.line}:{at.col} {t.kind} {text[t.begin..t.end]}") else io.println($"{at.line}:{at.col} {t.kind}");
    }
    var where = Cursor{ .text };
    for d in diags.list.items {
        where.seek(d.begin);
        io.stderr().print($"{path}:{where.line}:{where.col}: error[{d.code}]: {d.message}\n") catch {};
    }
    return if (diags.list.items.len > 0) 1 else 0;
}

// 语法树（同 basalt dump ast），诊断写到标准错误。有错是 1
fn syntax_tree(a: mem.Allocator, path: []const u8) u8 {
    const text = io.read_file(io.blocking(), a, path) catch |e| {
        log.err($"can't read {path}: {#error_name(e)}");
        return 1;
    };
    defer mem.free(a, text);
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var diags = lexer.Diags{ .a };
    defer diags.deinit();
    const m = parser.parse(arena.allocator(), text, &diags);
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    ast.dump(a, &out, &m);
    io.stdout().write(out.items) catch return 1;
    var where = Cursor{ .text };
    for d in diags.list.items {
        where = Cursor{ .text };
        where.seek(d.begin);
        io.stderr().print($"{path}:{where.line}:{where.col}: error[{d.code}]: {d.message}\n") catch {};
    }
    return if (diags.list.items.len > 0) 1 else 0;
}

// 字节位置 → 行、列（都从 1 数，列只数每个码点的第一个字节）；只往后走
const Cursor = struct {
    text: []const u8,
    pos: u32 = 0,
    line: u32 = 1,
    col: u32 = 1,

    fn seek(self: *Cursor, to: u32) void {
        while (self.pos < to and self.pos < self.text.len) : (self.pos += 1) {
            const ch = self.text[self.pos];
            if (ch == '\n') {
                self.line += 1;
                self.col = 1;
            } else if ((ch & 0xC0) != 0x80) {
                self.col += 1;
            }
        }
    }
};

// build / run：编出来打出产物的路径；run 接着跑它、退出码照它的
// build / run / test <file.bsl> [选项] [-- 给程序的参数 / 测试名字里的一段…]：test 是测试构建、跑测试运行器（--slow 交给它）
fn build_cmd(a: mem.Allocator, what: []const u8, rest: []const []const u8) u8 {
    // bench：按 O2 编，跑 bench 块
    var opts = build.Options{ .tests = what == "test", .benches = what == "bench", .release = what == "bench", .check_only = what == "check", .fuzz = if (what == "fuzz") "" else null, .package_target = true };
    var pass: RawList([]const u8) = .{};
    defer pass.deinit(a);
    var fuzz_args = List([]const u8).init(a); // basalt fuzz 给 libFuzzer 的
    defer fuzz_args.deinit();
    var debug_opts: debugger.Options = .{};
    var minimize = false;
    var runner: RawList([]const u8) = .{}; // --runner=
    defer runner.deinit(a);
    var input: ?[]const u8 = null; // 文件和选项的先后随便
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const x = rest[i];
        if (x == "--") {
            pass.append_slice(a, rest[i + 1 ..]);
            break;
        }
        if (!x.starts_with("-")) {
            if (input != null) {
                log.err($"more than one file: {input} and {x}");
                return 2;
            }
            input = x;
        } else if (what == "debug" and x == "--lldb") {
            debug_opts.lldb = true;
        } else if (what == "debug" and x == "--batch") {
            debug_opts.batch = true;
        } else if (what == "debug" and x == "--exe") {
            debug_opts.existing = true;
        } else if (x == "--deny-warnings") {
            opts.deny_warnings = true;
        } else if (x == "-o" and what == "build" and i + 1 < rest.len) {
            i += 1;
            opts.output = rest[i];
        } else if (x == "--release") {
            opts.release = true;
        } else if (x == "--checks") { // release 档也查下标、溢出这些
            opts.checks = true;
        } else if (x.starts_with("--objects=") and what == "build") { // 出完目标文件就停、拷到这个目录、不链接（macOS 的种子：Linux 上交叉编出、macOS 上链）
            opts.objects_to = x["--objects=".len..];
        } else if (x.starts_with("--preload=")) { // 这个库放在链接输入的最前面、进程一起来先载它（编译器自己接 mimalloc）
            opts.preload = x["--preload=".len..];
        } else if ((x == "--test" or x == "--tests") and what == "build") { // --test 的另一种写法
            opts.tests = true;
        } else if (x == "--format=json") { // 诊断一条一行 JSON；test / bench 的结果也是（交给测试程序）
            opts.json_diags = true;
            if (what == "test" or what == "bench") pass.push(a, x);
        } else if (x == "--hints") {
            opts.hints = true;
        } else if (x == "--time-trace") { // 各阶段和每个 pass 的时间写成 <out_dir>/time-trace.json
            opts.time_trace = true;
        } else if (x == "--remarks" and what == "build") {
            opts.remarks = true;
        } else if ((x == "--slow" or x.starts_with("--tags=")) and (what == "test" or what == "bench")) { // 交给测试程序（运行器认）
            pass.push(a, x);
        } else if (x == "--bless" and what == "test") {
            pass.push(a, x);
        } else if (x.starts_with("--runner=") and what == "test") { // wasm 的测试在哪个命令里跑（"命令 参数"，空格隔开）；默认 wasm32-wasi 用 wasmtime、裸的 wasm 用 Node
            var it = x["--runner=".len..].split(" ");
            while (it.next()) |p| {
                if (p.len != 0) runner.push(a, p);
            }
        } else if ((x.starts_with("--time=") or x.starts_with("--save=") or x.starts_with("--baseline=")) and what == "bench") { // 交给基准的运行器
            pass.push(a, x);
        } else if (x == "--linker=lld") { // 不用自己的链接器
            opts.lld_only = true;
        } else if (x == "--emit-llvm") {
            opts.emit_llvm = true;
        } else if (x.starts_with("--jobs=") or x.starts_with("--threads=")) { // --jobs= 的另一种写法
            opts.jobs = fmt.parse_int(u32, x[(x.index_of("=").! + 1) ..], 10) catch 0;
        } else if (x == "--profile") {
            opts.profile = true;
        } else if (x == "--coverage" and what != "fuzz") {
            opts.coverage = true;
        } else if (x == "--pgo-gen") {
            opts.pgo_gen = true;
        } else if (x.starts_with("--pgo-use=")) {
            opts.pgo_use = x["--pgo-use=".len..];
        } else if (x == "--hot" and what == "run") {
            opts.hot = true;
        } else if (x.starts_with("--cpu=")) { // CPU 档（x86-64-v4、apple-m1、znver4、native……）
            opts.cpu = x["--cpu=".len..];
        } else if (x.starts_with("--target=")) {
            const found_target = platform.parse(x["--target=".len..]);
            if (found_target == null) {
                log.err($"unknown target '{x["--target=".len..]}' (known: {platform.known}; or a triple like aarch64-linux-gnu)");
                return 2;
            }
            opts.target = found_target;
            opts.package_target = false; // 写明的优先于 package.jsonc 的 "target"
        } else if (x.starts_with("--out-dir=")) {
            opts.out_dir = x[10..];
        } else if (x.starts_with("--cache-dir=")) {
            opts.cache_dir = x[12..];
        } else if (x.starts_with("--time=") and what == "fuzz") {
            fuzz_args.push(fmt.alloc_print(a, $"-max_total_time={x[7..]}"));
        } else if (x == "--minimize" and what == "fuzz") {
            minimize = true; // 只精简语料（libFuzzer 的 -merge），不跑新的
        } else if (x == "--sanitize=address" or x == "--sanitize=thread") {
            opts.sanitize = if (x == "--sanitize=address") 1 else 2;
        } else {
            log.err($"unknown option {x}");
            return 2;
        }
    }
    if (what == "fuzz" and pass.items.len != 0) opts.fuzz = pass.items[0]; // -- 后面是模糊测试块名字的一段
    // 热重载、模糊测试、调试在编译器的进程里接着程序做：只对宿主（交叉编译的程序交给模拟器或者那台机器跑）
    if (!opts.target.eql(platform.host) and (opts.hot or what == "fuzz" or what == "debug" or what == "bench")) {
        log.err($"{if (opts.hot) "run --hot" else what} works only for this machine's target ({platform.host.name()}), not --target={opts.target.name()}");
        return 2;
    }
    const file = input ?? if (what == "test" or what == "check") "." else {
        log.err($"{what}: which file?");
        return 2;
    };
    // 工作区的根（有 basalt.workspace.jsonc 的文件夹）：test / check / build 跑全部成员
    if (what == "test" or what == "check" or what == "build") {
        if (workspace.members(a, file)) |ms| {
            defer workspace.free(a, ms);
            return workspace.run(a, what, file, ms, rest, opts);
        }
    }
    if (what == "debug") {
        if (debug_opts.lldb and debug_opts.batch) {
            log.err("--batch requires the native debugger");
            return 2;
        }
        if (debug_opts.existing) return debugger.run(a, file, pass.items, debug_opts);
    }
    if (what != "check" and what != "build") {
        var arena = mem.Arena.init(a);
        build.add_toolchain_to_path(arena.allocator()); // 跑起来的程序找得到 llvm-symbolizer、编译器的库
        arena.deinit();
    }
    if (opts.hot) return hot.run(a, file, opts, pass.items); // 按函数打补丁的热重载会话
    if (opts.pgo_gen and (opts.coverage or opts.pgo_use.len != 0)) { // 都是 profile 运行时的计数，一次只插一种
        log.err("--pgo-gen counts for PGO; it doesn't go with --coverage or --pgo-use");
        return 1;
    }
    if (opts.remarks and !opts.release) { // 优化备注来自 -O2 的 pass：要写明 release（显式，不悄悄换档）
        log.err("--remarks shows what the optimizer did and didn't do; it needs --release");
        return 1;
    }
    const r = build.build(a, file, opts);
    defer build.free_result(a, r);
    if (!r.ok) return 1;
    if (what == "check") return 0;
    if (what == "build") {
        for x in r.remarks { io.eprintln($"{io.path.display(a, x.file)}:{x.line}:{x.col}: remark[{x.pass}]: {x.message}"); }
        if (opts.pgo_gen) io.eprintln($"note: run it on typical work; it writes its counts into {opts.out_dir}/pgo, then build with --pgo-use={opts.out_dir}/pgo");
        io.println(r.exe);
        return 0;
    }
    if (what == "debug") return debugger.run(a, r.exe, pass.items, debug_opts);
    if (what == "fuzz") {
        var arena = mem.Arena.init(a);
        defer arena.deinit();
        const rc = if (minimize) fuzz.minimize(arena.allocator(), r.exe, r.fuzz_name, r.fuzz_corpus, opts.out_dir, null) else fuzz.run(arena.allocator(), r.exe, r.fuzz_name, r.fuzz_corpus, opts.out_dir, fuzz_args.items, null);
        return if (rc < 0) 1 else #trunc(u8, rc as u32);
    }
    if (what == "test" and opts.target.is_wasm()) return wasm_test.run(a, r.exe, opts.target, runner.items, pass.items); // 一个测试起一个进程
    var argv = List([]const u8).init(a);
    defer argv.deinit();
    argv.push(r.exe);
    argv.append_slice(pass.items);
    const bench_dir = fmt.alloc_print(a, $"--bench-dir={opts.out_dir}/bench"); // 基线放在输出目录里（std.core.diag.bench）
    defer mem.free(a, bench_dir);
    if (what == "bench") argv.push(bench_dir);
    const times_file = fmt.alloc_print(a, $"--times-file={r.exe}.times"); // 上次各测试的用时：慢的先派（std.diag.testing.runner）；跟着测试程序，各包一份
    defer mem.free(a, times_file);
    if (what == "test") argv.push(times_file);
    if (opts.coverage) io.blocking().delete(r.profraw) catch {}; // 上一次的计数
    // 常驻时请命令行那头跑（终端、标准输入、Ctrl+C 在那边）
    const code = protocol.run_program(a, argv.items);
    if (code == null) {
        log.err($"can't run {r.exe}");
        return 1;
    }
    if (opts.coverage) {
        const report = build.coverage_report(a, r);
        io.eprint(report);
        mem.free(a, report);
    }
    return code;
}

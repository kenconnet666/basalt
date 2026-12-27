// basalt-core：编译器本体（编译器、测试、构建、格式化、语言服务器都在这个程序里；C++ 只留 native/ 的薄层）：
// build / run / test / bench / fuzz / debug / check / fmt / fix / doc / add / explain / env / clean / test-cases，
// def / refs / types / symbols / rename / actions / complete（给代理的，同 MCP 的工具：ide/servers/mcp.bsl），
// lsp / mcp（标准输入输出上的语言服务器、MCP），daemon（常驻的编译器），dump tokens|ast|check|c-import|index|llvm（查编译器自己用）；
// 不带命令时打用法。用户调的 basalt 是小客户端（driver/daemon/client.bsl）：一次性的命令交给常驻的这个程序、别的直接起它
import std.io;
import std.io.fs;
import std.io.process;
import std.core.mem;
import std.core.fmt;
import std.diag.log;
import std.core.collections.{RawList};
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
import basalt.front.load;
import basalt.driver.build;
import basalt.driver.colors;
import basalt.driver.build.live;
import basalt.driver.explain;
import basalt.driver.debug as debugger;
import basalt.driver.inspect;
import basalt.driver.profile;
import basalt.driver.size;
import basalt.driver.program;
import basalt.driver.init as init_package;
import basalt.driver.rewrite;
import basalt.driver.docgen;
import basalt.driver.cases as test_cases;
import basalt.pkg.packages;
import basalt.platform.toolchain;
import basalt.driver.server as daemon_server;
import basalt.platform.target as platform;
import builtin;
import std.core.c;

pub fn main() void {
    const a = mem.c_allocator();
    var args = process.args(a) catch process.exit(1);
    const argv = colors.settle(a, args.list);
    const code = run_command(a, argv);
    if (code != 0) process.exit(code); // LSP 没收到 shutdown 就 exit：退出码 1（LSP 的规矩）；用法不对是 2
    mem.free(a, argv);
    args.deinit(a);
}

// 要处理的文件在一份 basalt 的检出（工作树）里：std、运行时用那一份的，不用编译器旁边的——主目录编出来的命令、MCP 处理工作树里的文件时，
// 两份 std 会按“同一个前缀的两个包”报错。写明了 BASALT_HOME、BASALT_STD 的照写的
fn use_own_checkout(a: mem.Allocator, rest: []const []const u8) void {
    for name in ([_][]const u8{ "BASALT_HOME", "BASALT_STD" }) {
        const v = (process.env_var(a, name) catch null) ?? continue;
        defer mem.free(a, v);
        if (v.len != 0) return;
    }
    var at: []const u8 = ".";
    for x in rest {
        if (x == "--") break;
        if (x.starts_with("-") or !fs.exists(io.blocking(), x)) continue;
        at = x;
        break;
    }
    const root = load.checkout_of(a, at) ?? return;
    defer mem.free(a, root);
    process.set_env("BASALT_HOME", root) catch {};
}

// 跑一条命令（argv[0] 是程序名），给退出码（资源都在这里收尾）：命令行里直接跑、常驻进程收到的请求（driver/daemon/server.bsl）都走这里
fn run_command(a: mem.Allocator, argv: []const []const u8) u8 {
    if (argv.len < 2) return usage(argv[0]);
    const what: []const u8 = argv[1];
    // 常驻的服务（语言服务、MCP、调试适配器）不按起它的目录定：它们查的文件可以在别的检出里，各按文件自己往上找（std_dir_for）。
    // 在主目录起的 MCP 查工作树里的文件时，这里要是把 BASALT_HOME 定成主目录，两份 std 就混在一起报 B004 / B005
    if (what != "lsp" and what != "mcp" and what != "dap" and what != "daemon") use_own_checkout(a, argv[2..]);
    if (program.verb(what) != null or what == "lsp" or what == "mcp" or what == "daemon" or what == "dump")
        load.start_readers(); // 只装一个程序的：文件几个线程一起读、一起解析
    // 转储：记号、语法树、诊断、C 头文件翻成的源码、LSP 的索引、LLVM IR
    if (what == "dump" and argv.len == 5 and argv[2] == "llvm" and argv[4] == "--release")
        return dump_llvm(a, argv[3], true);
    if (what == "dump" and argv.len == 5 and argv[2] == "edits")
        return ide_dump.check_edits(a, argv[3], fmt.parse_int(usize, argv[4], 10) catch return usage(argv[0]));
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
        if (kind == "index") return ide_dump.dump_index(a, file, false); // LSP 的索引
        if (kind == "opening") return ide_dump.dump_index(a, file, true); // 同上，只查这一个文件的那份（刚打开时先用的）
        if (kind == "hover") return ide_dump.dump_hover(a, file); // 文件:行:列 的悬停
        if (kind == "links") return ide_dump.dump_links(a, file); // 悬停里点不开的名字
        if (kind == "edits") return ide_dump.check_edits(a, file, 40); // 增量检查和从头查对拍
        if (kind == "llvm") return dump_llvm(a, file, false);
        return usage(argv[0]);
    }
    if (what == "help" and argv.len == 2 or what == "--help" or what == "-h") {
        help(io.stdout(), argv[0]);
        return 0;
    }
    if (argv.len == 3 and (argv[2] == "--help" or argv[2] == "-h") and help_of(io.stdout(), what)) return 0; // basalt build --help
    if (what == "help" and argv.len == 3 and help_of(io.stdout(), argv[2])) return 0; // basalt help build
    if (program.verb(what)) |v| return program.run(a, v, argv[2..]); // build / run / test / bench / fuzz / debug / check
    if (what == "explain" and argv.len == 3) return explain_cmd(a, argv[2]);
    if (what == "profile") return profile.profile_cmd(a, argv[2..]);
    if (what == "size") return size.size_cmd(a, argv[2..]);
    if (what == "stacks" or what == "print" or what == "heap" or what == "snapshot")
        return inspect.inspect_cmd(a, what, argv[2..]);
    if (what == "dap" and argv.len == 2 and debugger.supported) return dap.run(a);
    if (what == "env" and argv.len == 2) return env_cmd(a);
    if (what == "clean") return clean_cmd(a, argv[2..]);
    if (what == "fmt") return rewrite.fmt_cmd(a, argv[2..]);
    if (what == "fix") return rewrite.fix_cmd(a, argv[2..]);
    if (what == "doc") return docgen.doc_cmd(a, argv[2..]);
    if (what == "init") return init_package.init_cmd(a, argv[2..]);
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
        server.glance_max = 4;
        var srv = lsp.Server.init(io.blocking(), a, io.stdin(), io.stdout());
        defer srv.deinit();
        srv.info = .{ .name = "basalt (selfhost)", .version = toolchain.version };
        return server.serve(&srv) catch 1;
    }
    var tools = mcp_server.Tools.init(io.blocking(), a) catch return 1;
    defer tools.deinit();
    var srv = mcp.Server.init(io.blocking(), a, io.stdin(), io.stdout(), .{
        .name = "basalt (selfhost)",
        .version = toolchain.version
    });
    defer srv.deinit();
    srv.tools_change = true; // 编译器重编了，夹在中间的 basalt 换上新的、通知客户端（driver/daemon/relay.bsl）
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
    const code = daemon_server.serve(a, p, idle, run_command);
    mcp_server.drop_live(a); // 命令行的查询留着的分析
    return code;
}

// basalt dump llvm：每个模块按 debug / release 档优化完的 IR（不做 ThinLTO），按模块的先后打
fn dump_llvm(a: mem.Allocator, file: []const u8, release: bool) u8 {
    const r = build.build(a, file, .{ .release, .dump_ir = true, .quiet = false });
    defer build.free_result(a, r);
    return if (r.ok) 0 else 1;
}

// 用法不对：打到标准错误，退出码 2
fn usage(self_name: []const u8) u8 {
    help(io.stderr(), self_name);
    return 2;
}

fn help(out: io.Writer, self_name: []const u8) void {
    out.write("usage: ") catch {};
    out.write(self_name) catch {};
    out.write(" <command> …\n") catch {};
    out.write(commands) catch {};
}

// 只说一个命令的：它那几行；带 [options] 的把选项也写出来。没有这个命令是 false
fn help_of(out: io.Writer, what: []const u8) bool {
    var found = false;
    var ours = false;
    var options = false;
    for line in commands.lines() {
        if (line.starts_with("options:")) break;
        if (line.starts_with("  ") and !line.starts_with("     ")) { // 一条命令的第一行；它后面几行缩进得更多
            ours = false;
            const head = line[2..];
            const end = head.index_of("  ") ?? head.len; // 命令和说明之间隔着两个以上的空格
            for word in head[0..end].split(" ") {
                if (word.len != 0 and (word[0] == '<' or word[0] == '[' or word[0] == '-')) break;
                ours = ours or word == what;
            }
            options = options or ours and line.contains("[options]");
        }
        if (!ours) continue;
        if (!found) out.write("usage: basalt\n") catch {};
        found = true;
        out.write(line) catch {};
        out.write("\n") catch {};
    }
    if (options) out.write(commands[(commands.index_of("options:") ?? return found) ..]) catch {};
    return found;
}

// 一条命令一行（说明写不下的往下缩进着写），最后是选项
const commands =
    \\  lsp | mcp | dap                             language server / MCP / debug adapter on stdin and stdout
    \\  daemon --socket=path [--idle=seconds]       the resident compiler the basalt command talks to (it starts one itself;
    \\                                              BASALT_DAEMON=0 or CI: run each command in a fresh basalt-core)
    \\  build <file.bsl> [options]                  build; prints the program's path
    \\  run <file.bsl> [options] [-- args…]         build and run (--hot: patch functions while it runs)
    \\  test [file.bsl | folder]… [options] [--tags=a,b,!c] [--slow] [-- name-part…]   run the test blocks of a file, or of the whole package (wasm targets: one process per test; --runner="cmd args")
    \\  bench <file.bsl> [--time=s] [--save=name] [--baseline=name] [-- name-part…]   run the bench blocks (built with -O2), compare with a baseline
    \\  debug <file.bsl> [--batch] [-- args…]       build and debug (type help for commands, --batch reads a script from stdin)
    \\  debug --exe <program> [-- args…]            debug an existing executable with symbols (--lldb to use LLDB)
    \\  stacks <pid> [--locals]                     the call stacks (and variables) of a running process
    \\  profile <pid> | --run <program> [args…]     where its time goes: by function, --self, --lines, --tree, --folded=file
    \\  print <pid> <expression>... [--frame=N]     the global (or a frame's local) variables of a running process
    \\  heap <pid> [--top=N]                        which code holds the memory of a running basalt program (--over=30: what grew in 30 s)
    \\  snapshot <pid> [file.dmp] [--full]          save a dump of a running process (Windows); 'stacks file.dmp' and 'heap file.dmp' read it
    \\  size <program | file.bsl> [--functions]     what the program's size is made of: sections, modules, functions, --generics
    \\  fuzz <file.bsl> [--time=seconds] [--minimize] [-- name-part]   run a fuzz block under libFuzzer
    \\  explain <code>                              what an error code means (S021, L004, …)
    \\  env                                         the toolchain's paths (JSON)
    \\  clean [--out-dir=dir]                       remove the output folder
    \\  fmt [--check] [path…]                       format .bsl files (only whitespace; --check lists them)
    \\  fix [--check] [--only=S102,…] [--guesses] [path…]
    \\                                              apply the fixes the diagnostics carry (--check lists them; --only: just these
    \\                                              codes; --guesses: also the guessed ones, a misspelt name → the nearest one)
    \\  doc [path] [--out=dir]                      Markdown for the package's pub declarations (basalt-out/doc)
    \\  init [folder] [--lib] [--name=name]         start a package: package.jsonc, main.bsl (index.bsl) with a test, .gitignore
    \\  add <url> [name] [--dir=folder]             download a package, pin its hash in package.jsonc's "deps"
    \\  pack [folder] [--out=folder] [--url=prefix]  pack a package as a release .tar.gz, print its hash and a "deps" line
    \\  update [name]                               move GitHub release deps to their latest release (url and hash)
    \\  deps [folder]                               the dependency tree: where each package comes from
    \\  pkgs [list | gc [--days=30]]                the machine-wide package store: list it, remove packages unused for a while
    \\  version                                     the toolchain's version
    \\  test-cases [--slow] [--target=t] [path-part…] run tests/cases (lex, syntax, sema, run) and check their expectations
    \\  check [path…] [--deny-warnings]             check without generating code (a folder: the whole package)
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
    \\           build takes several: --cpu=x86-64-v2,v3,v4,native builds one program per CPU (app-x86-64-v3.exe, ...)
    \\         --deny-warnings --hints --format=json (diagnostics as one JSON object per line; test results too)
    \\         --color=auto|always|never (default: when stderr is a terminal and NO_COLOR isn't set)
    \\         --time-trace (each phase and pass's time in <out-dir>/time-trace.json, for Perfetto / chrome://tracing)
    \\         --comptime-profile (where compile-time evaluation goes: steps per function and per evaluated place)
    \\         -o output --remarks (build; with --release: what the optimizer did and didn't do)
    \\
;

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
    if (toolchain.runtime_dir(al, dir, "basalt_lldb.py")) |rt|
        json_field(al, &out, "lldb_formatters", io.path.join(al, rt, "basalt_lldb.py"), false);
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
        if (t.end > t.begin) io.println($"{at.line}:{at.col} {t.kind} {text[t.begin..t.end]}")
        else io.println($"{at.line}:{at.col} {t.kind}");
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

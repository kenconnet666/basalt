// 命令行的用法：常用的几条（basalt help）、全部的（basalt help all）、单个命令的（basalt build --help）；写错的命令、选项最像哪一个
import std.core.mem;
import std.core.testing;
import std.core.text.{Nearest};
import std.core.text.ascii;
import std.io;

/// 常用的命令：不带参数、basalt help 打这个
pub const short =
    \\usage: basalt <command> [options]
    \\
    \\  init [folder]          start a package: package.jsonc, main.bsl with a test, .gitignore
    \\  run [file | folder]    build and run (--release: optimized; --hot: patch functions while it runs)
    \\  build [file.bsl]       build; prints the program's path (-o output)
    \\  test [file | folder]   run the test blocks
    \\  check [path…]          check without building
    \\  fmt, fix               format; apply the fixes the diagnostics carry
    \\  add, update, deps      packages: add one by its url or folder, move them to the latest release, show the tree
    \\  debug, stacks          the debugger; the call stacks of a running process
    \\  profile, heap, size    where the time, the memory and the program's size go
    \\  explain <code>         what an error code means (S021, L004, …)
    \\
    \\'basalt help <command>' says more about one, 'basalt help all' lists everything
    \\
;

// 别的工具里的叫法 → 这里的
const elsewhere = [_][2][]const u8{
    .{ "new", "init" }, .{ "create", "init" }, .{ "install", "add" }, .{ "get", "add" }, .{ "require", "add" },
    .{ "uninstall", "remove" }, .{ "rm", "remove" }, .{ "drop", "remove" }, .{ "unadd", "remove" },
    .{ "fetch", "add" }, .{ "upgrade", "update" }, .{ "start", "run" }, .{ "exec", "run" }, .{ "compile", "build" },
    .{ "make", "build" }, .{ "format", "fmt" }, .{ "lint", "check" }, .{ "vet", "check" }, .{ "clippy", "check" },
    .{ "docs", "doc" }, .{ "tree", "deps" }, .{ "perf", "profile" }, .{ "gdb", "debug" }, .{ "why", "explain" },
    .{ "translate", "translate-c" }, .{ "c2bsl", "translate-c" }, .{ "import-c", "translate-c" },
    .{ "move", "mv" },
    .{ "definition", "def" },
    .{ "references", "refs" },
    .{ "usages", "refs" },
    .{ "outline", "symbols" } // 前三个是 MCP 里的叫法
};

/// 没有 what 这个命令：说一声，有像的（别的工具里的叫法、拼错的）指过去
pub fn unknown(out: io.Writer, what: []const u8) void {
    if (what.ends_with(".bsl")) { // basalt main.bsl
        out.print($"error: say what to do with it: 'basalt run {what}' ('basalt help' lists the commands)\n") catch {};
        return;
    }
    var like: []const u8 = "";
    for x in elsewhere { if (x[0] == what) like = x[1]; }
    if (like.len == 0) {
        var near = Nearest.to(what);
        for line in commands.lines() {
            if (line.starts_with("options:")) break;
            if (!line.starts_with("  ") or line.starts_with("     ")) continue;
            const head = line[2..];
            for word in head[0 .. (head.index_of("  ") ?? head.len)].split(" ") {
                if (word.len == 0 or word == "|") continue;
                if (!ascii.is_alpha(word[0])) break;
                near.offer(word);
            }
        }
        like = near.pick();
    }
    out.print($"error: there's no command '{what}'") catch {};
    if (like.len != 0) out.print($"; did you mean 'basalt {like}'?") catch {};
    out.write(" ('basalt help' lists them)\n") catch {};
}

/// 总的用法
pub fn all(out: io.Writer, self_name: []const u8) void {
    out.write("usage: ") catch {};
    out.write(self_name) catch {};
    out.write(" <command> …\n") catch {};
    out.write(commands) catch {};
}

/// 只说一个命令的：它那几行；带 [options] 的把选项也写出来。没有这个命令是 false
pub fn of(out: io.Writer, what: []const u8) bool {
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
pub const commands =
    \\  lsp | mcp | dap                             language server / MCP / debug adapter on stdin and stdout
    \\  daemon --socket=path [--idle=seconds]       the resident compiler the basalt command talks to (it starts one itself;
    \\                                              BASALT_DAEMON=0 or CI: run each command in a fresh basalt-core)
    \\  build <file.bsl> [options]                  build; prints the program's path
    \\  run <file.bsl> [options] [-- args…]         build and run (--hot: patch functions while it runs; --leaks: say what heap.gpa() memory is never freed)
    \\  test [file.bsl | folder]… [options] [--tags=a,b,!c] [--slow] [-- name-part…]   run the test blocks of a file, or of the whole package (wasm targets: one process per test; --runner="cmd args" runs them there, e.g. in an emulator for another target)
    \\  bench <file.bsl> [--time=s] [--save=name] [--baseline=name] [-- name-part…]   run the bench blocks (built with -O2), compare with a baseline
    \\  debug <file.bsl> [--batch] [args…]          build and debug (type help for commands, --batch reads a script from stdin)
    \\  debug --exe <program> [-- args…]            debug an existing executable with symbols (--lldb to use LLDB)
    \\  debug <pid>                                attach to a running process; quit leaves it running
    \\  stacks <pid> [--locals]                     the call stacks (and variables) of a running process
    \\  profile <pid> | --run <program> [args…]     where its time goes: by function, --self, --lines, --tree, --folded=file
    \\  print <pid> <expression>... [--frame=N]     the global (or a frame's local) variables of a running process
    \\  heap <pid> [--top=N]                        which code holds the memory of a running basalt program (--over=30: what grew in 30 s)
    \\  snapshot <pid> [file.dmp] [--full]          save a dump of a running process (Windows); 'stacks file.dmp' and 'heap file.dmp' read it
    \\  translate-c <file.c> [-o out.bsl] [-I… -D…]  turn a C file into basalt that does exactly the same: the start of a port
    \\  size <program | file.bsl> [--functions]     what the program's size is made of: sections, modules, functions, --generics
    \\  fuzz <file.bsl> [--time=seconds] [--minimize] [-- name-part]   run a fuzz block under libFuzzer
    \\  explain <code>                              what an error code means (S021, L004, …)
    \\  env                                         the toolchain's paths (JSON)
    \\  clean [--out-dir=dir]                       remove the output folder
    \\  fmt [--check] [path…]                       format .bsl files (only whitespace; --check lists them)
    \\  fix [--check] [--only=S102,…] [--guesses] [--names] [path…]
    \\                                              apply the fixes the diagnostics carry (--check lists them; --only: just these
    \\                                              codes; --guesses: also the guessed ones, a misspelt name → the nearest one;
    \\                                              --names: camelCase names to snake_case, with every use in the package)
    \\  doc [path] [--out=dir]                      Markdown for the package's pub declarations (basalt-out/doc)
    \\  init [folder] [--lib] [--name=name]         start a package: package.jsonc, main.bsl (index.bsl) with a test, .gitignore
    \\  add <url or folder> [name] [--dir=folder]   download a package, pin its hash in package.jsonc's "deps" (a folder: its path)
    \\  remove <name>…                              take dependencies out of package.jsonc's "deps"
    \\  pack [folder] [--out=folder] [--url=prefix]  pack a package as a release .tar.gz, print its hash and a "deps" line
    \\  update [name]                               move GitHub release deps to their latest release (url and hash)
    \\  deps [folder]                               the dependency tree: where each package comes from
    \\  pkgs [list | gc [--days=30]]                the machine-wide package store: list it, remove packages unused for a while
    \\  version                                     the toolchain's version
    \\  test-cases [--slow] [--target=t] [path-part…] run tests/cases (lex, syntax, sema, run) and check their expectations
    \\  check [path…] [--deny-warnings]             check without generating code (a folder: the whole package)
    \\  dump tokens|ast|check|c-import <file.bsl>   dump tokens / syntax tree / what the checker made of it / C headers as basalt
    \\  def | refs | types | symbols | rename | mv | actions | complete | search | context | api | read | grep | edit …   for agents: the
    \\                                              MCP tools on the command line (where a name is declared, its uses, types per line,
    \\                                              declarations, a module's API, rename, quick fixes, completion; --help for the usage)
    \\options: --release [--checks: keep the debug build's bounds and overflow checks] --test --emit-llvm --jobs=N --sanitize=address|thread --profile --coverage --hot --out-dir=dir
    \\         --pgo-gen (count branches and calls; the program writes <out-dir>/pgo/*.profraw when it exits)
    \\         --pgo-use=file.profdata|file.profraw|dir (lay out hot and cold code from those counts; a dir's .profraw are merged)
    \\         --target=t (x86_64-linux, aarch64-linux, riscv64-linux, x86_64-linux-musl, x86_64-windows, aarch64-macos, wasm32-none for a web page …, or a triple; default: this machine)
    \\         --objects=dir (build: copy unlinked object files to dir; main is optional)
    \\         --preload=lib:symbol (link lib first so the loader loads it before the rest, e.g. an allocator like mimalloc)
    \\         --cpu=x86-64|x86-64-v2|x86-64-v3|x86-64-v4|apple-m1|neoverse-n1|<an LLVM CPU>|native (default: x86-64-v3 / armv8-a; WebAssembly: generic, or mvp without SIMD)
    \\           build takes several: --cpu=x86-64-v2,v3,v4,native builds one program per CPU (app-x86-64-v3.exe, ...)
    \\         --deny-warnings --hints --format=json (diagnostics as one JSON object per line; test results too)
    \\         --color=auto|always|never (default: when stderr is a terminal and NO_COLOR isn't set)
    \\         --time-trace (each phase and pass's time in <out-dir>/time-trace.json, for Perfetto / chrome://tracing)
    \\         --comptime-profile (where compile-time evaluation goes: steps per function and per evaluated place)
    \\         -o output --remarks (build; with --release: what the optimizer did and didn't do)
    \\         --shared, --static (build: a library for C out of the 'export fn's, with its header beside it; -o x.dll / libx.so means --shared)
    \\
;

/// 写错的选项 key（--relase）最像 known 里的哪一个：known 是用法里的文字，里头的 --名字 都算；没有像的是 ""
pub fn near_option(key: []const u8, known: []const u8) []const u8 {
    if (!key.starts_with("--") or key.len < 5) return "";
    var near = Nearest.to(key[2..]);
    var rest = known;
    while (rest.index_of("--")) |at| {
        rest = rest[at + 2 ..];
        var n: usize = 0;
        while (n < rest.len and (ascii.is_alnum(rest[n]) or rest[n] == '-')) n += 1;
        if (n > 2) near.offer(rest[0..n]);
        rest = rest[n..];
    }
    const best = near.pick(); // 是 known 里的一段：往前两个字就是它的减号
    if (best.len == 0) return "";
    const at = #int_from_ptr(best.ptr) - #int_from_ptr(known.ptr);
    return known[at - 2 .. at + best.len];
}

test "单个命令的用法：几个名字写在一行的都认；没有的命令是 false" {
    const a = testing.allocator();
    var bytes = mem.alloc(a, u8, 64 << 10);
    defer mem.free(a, bytes);
    var out = io.FixedWriter.init(bytes);
    try #expect(of(out.writer(), "refs") and out.written().contains("rename") and !out.written().contains("options:"));
    try #expect(of(out.writer(), "build") and out.written().contains("options:"));
    try #expect(!of(out.writer(), "nope") and !of(out.writer(), "<pid>"));
}

test "没有的命令：别的工具里的叫法、拼错的指过去，不像的只说没有" {
    var bytes: [512]u8 = undefined;
    for x in [_][2][]const u8{
        .{ "new", "did you mean 'basalt init'?" }, .{ "buidl", "did you mean 'basalt build'?" },
        .{ "tset", "did you mean 'basalt test'?" },
        .{ "move", "did you mean 'basalt mv'?" },
        .{ "zzzzzz", "there's no command 'zzzzzz' ('basalt help' lists them)" }
    } {
        var out = io.FixedWriter.init(&bytes);
        unknown(out.writer(), x[0]);
        try #expect(out.written().contains(x[1]));
    }
}

test "写错的选项：差一两个字的给最像的，差得远的不给" {
    try #expect(near_option("--relase", commands) == "--release");
    try #expect(near_option("--sanitise", commands) == "--sanitize" and near_option("--zzzz", commands) == "");
}

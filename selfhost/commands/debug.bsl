// basalt debug：自研调试器在进程里读命令；不支持的目标和显式 --lldb 交给工具链。
import builtin;
import std.io;
import std.io.process;
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import std.diag.log;
import std.diag.debugger;
import std.diag.debugger_cli.{Cli};
import ..codegen.toolchain;

pub const supported = (builtin.arch == "x86_64" and (builtin.os == .windows or builtin.os == .linux)) or (builtin.os == .macos and builtin.arch == "aarch64");
pub const Options = struct { lldb: bool = !supported, batch: bool = false, existing: bool = false };

pub fn run(a: mem.Allocator, exe: []const u8, args: []const []const u8, opts: Options) u8 {
    if (opts.lldb) return lldb_run(a, exe, args);
    var arena = mem.Arena.init(a);
    var d = debugger.launch_argv(arena.allocator(), exe, args) catch |e| {
        log.err($"can't debug {exe}: {#error_name(e)} (check debug symbols or use --lldb)");
        arena.deinit();
        return 1;
    };
    var cli = Cli.init(a, &d);
    const exit_code = run_commands(&cli, exe, opts);
    cli.deinit();
    d.deinit();
    arena.deinit();
    return exit_code;
}

fn run_commands(cli: *Cli, exe: []const u8, opts: Options) u8 {
    var buf: [4096]u8 = undefined;
    var line: [16384]u8 = undefined;
    var input = io.BufferedReader.init(io.stdin(), &buf);
    const out = io.stdout();
    if (!opts.batch) io.println($"Loaded {exe}. Type help for commands, c to run.");
    while (true) {
        if (!opts.batch) io.print("(basalt) ");
        out.flush() catch return 1;
        const command = (input.read_line(&line) catch |e| {
            log.err($"reading debugger input: {#error_name(e)}");
            return 1;
        });
        if (command == null) return 0;
        const result = cli.execute(command) catch |e| {
            log.err($"debugger: {#error_name(e)}");
            return 1;
        };
        out.write(result.text) catch return 1;
        out.flush() catch return 1;
        if (opts.batch and result.text.starts_with("error:")) return 1;
        if (cli.exit_code) |code| return if (code > 255) 1 else #trunc(u8, code);
        if (result.quit) return 0;
    }
}

fn lldb_run(a: mem.Allocator, exe: []const u8, args: []const []const u8) u8 {
    var arena = mem.Arena.init(a);
    const al = arena.allocator();
    const dir = toolchain.install_dir(al);
    const lldb = toolchain.lldb(al, dir, false);
    if (lldb == null) {
        log.err("can't find lldb in the toolchain");
        arena.deinit();
        return 1;
    }
    var argv: List([]const u8) = .{};
    argv.push(al, lldb).!;
    if (toolchain.runtime_dir(al, dir, "basalt_lldb.py")) |rt| {
        argv.append_slice(al, &.{ "-o", fmt.alloc_print(al, $"command script import \"{rt}/basalt_lldb.py\"").! }).!;
    }
    argv.append_slice(al, &.{ "--", exe }).!;
    argv.append_slice(al, args).!;
    const outcome = wait_lldb(lldb, argv.items);
    argv.deinit(al);
    arena.deinit();
    return outcome;
}

fn wait_lldb(lldb: []const u8, argv: []const []const u8) u8 {
    var child = process.spawn(io.blocking(), .{ .argv }) catch {
        log.err($"running {lldb} failed");
        return 1;
    };
    return #trunc(u8, child.wait(io.blocking()));
}

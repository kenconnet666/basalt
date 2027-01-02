// basalt debug：自研调试器在进程里读命令；不支持的目标和显式 --lldb 交给工具链。
import builtin;
import std.io;
import std.io.process;
import std.io.terminal;
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import std.diag.log;
import std.thread;
import std.diag.debugger;
import std.diag.debugger_cli.{Cli, Result};
import basalt.platform.toolchain;
import basalt.llvm.disasm;

pub const supported = (builtin.arch == "x86_64" and (builtin.os == .windows or builtin.os == .linux))
    or (builtin.os == .macos and builtin.arch == "aarch64");
pub const Options = struct { lldb: bool = !supported, batch: bool = false, existing: bool = false };

/// 给的路径是编好的程序（PE、ELF、Mach-O 的开头）不是源码：debug 直接打开它，不用写 --exe
pub fn is_program(path: []const u8) bool {
    const fs = io.blocking();
    const f = fs.open(path, .{ .read = true }) catch return false;
    var head: [4]u8 = undefined;
    const n = f.read(fs, &head) catch 0;
    f.close(fs);
    if (n < 4) return false;
    const magic = (head[0] as u32) << 24 | (head[1] as u32) << 16 | (head[2] as u32) << 8 | head[3] as u32;
    return magic >> 16 == 0x4D5A // MZ
        or magic == 0x7F454C46 // \x7f ELF
        or magic == 0xCFFAEDFE // Mach-O 64 位
        or magic == 0xCAFEBABE; // 几种架构合在一起的
}

pub fn run(a: mem.Allocator, exe: []const u8, args: []const []const u8, opts: Options) u8 {
    if (opts.lldb) return lldb_run(a, exe, args);
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var d = debugger.launch_argv(arena.allocator(), exe, args) catch |e| {
        log.err($"can't debug {exe}: {#error_name(e)} (check debug symbols or use --lldb)");
        return 1;
    };
    defer d.deinit();
    var cli = Cli.init(a, &d);
    defer cli.deinit();
    return run_commands(&cli, exe, opts);
}

/// 附加到一个正在跑的进程（basalt debug 1234）：先停在这一刻；quit 时放手，它接着跑。跑着的时候按 Ctrl+C 停下来
pub fn attach(a: mem.Allocator, pid: u32, opts: Options) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var d = debugger.attach(arena.allocator(), pid) catch |e| {
        log.err($"can't attach to {pid}: {debugger.attach_problem(e)}");
        return 1;
    };
    defer d.deinit();
    var cli = Cli.init(a, &d);
    defer cli.deinit();
    var watch = thread.spawn(a, .{ .name = "ctrl+c" }, pause_on_stop, .{&d}) catch null; // 起不来就没有这个功能
    if (watch) |*w| w.detach();
    if (!opts.batch)
        io.println($"Attached to {pid}, paused. c lets it run, Ctrl+C pauses it again, quit leaves it running.");
    return commands(&cli, opts);
}

fn pause_on_stop(d: *debugger.Debugger) void {
    const stop = process.catch_stop();
    while (true) {
        stop.wait();
        d.interrupt() catch {};
        stop.reset();
    }
}

/// 执行一条命令；头一次要反汇编时才载 LLVM
pub fn execute(cli: *Cli, command: []const u8) Result {
    if (cli.disassembler == null and command.trim_start().starts_with("disas"))
        cli.disassembler = disassembler(cli.d);
    return cli.execute(command);
}

/// 给 d 用的反汇编器（LLVM 的）；没有是 null
pub fn disassembler(d: *debugger.Debugger) ?debugger.machine.Disassembler {
    return disasm.open(mem.c_allocator(), d);
}

fn run_commands(cli: *Cli, exe: []const u8, opts: Options) u8 {
    if (!opts.batch) io.println($"Loaded {exe}. Type help for commands, c to run.");
    return commands(cli, opts);
}

fn commands(cli: *Cli, opts: Options) u8 {
    // 终端里能改、能翻以前打过的、Tab 补全；脚本里喂进来的一行行照读
    var input = terminal.LineReader.init(cli.a);
    defer input.deinit();
    var words = mem.Arena.init(cli.a);
    defer words.deinit();
    input.complete = |head, to| => cli.complete(words.allocator(), head, to);
    const out = io.stdout();
    var failed = false; // --batch：有一条不行的接着跑后面的（看错一个变量不该让后面的全没了），最后退出码是 1
    while (true) {
        out.flush() catch return 1;
        words.reset();
        const command = (if (opts.batch) input.ask_plainly() else input.ask("(basalt) ")) catch |e| {
            log.err($"reading debugger input: {#error_name(e)}");
            return 1;
        };
        if (command == null) return if (failed) 1 else 0;
        const result = execute(cli, command);
        out.write(result.text) catch return 1;
        out.flush() catch return 1;
        if (opts.batch and result.text.starts_with("error:")) failed = true;
        if (cli.exit_code) |code| return if (code > 255 or failed and code == 0) 1 else #trunc(u8, code);
        if (result.quit) return if (failed) 1 else 0;
    }
}

fn lldb_run(a: mem.Allocator, exe: []const u8, args: []const []const u8) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const dir = toolchain.install_dir(al);
    const lldb = toolchain.lldb(al, dir, false);
    if (lldb == null) {
        log.err("can't find lldb in the toolchain");
        return 1;
    }
    var argv = List([]const u8).init(al);
    defer argv.deinit();
    argv.push(lldb);
    if (toolchain.runtime_dir(al, dir, "basalt_lldb.py")) |rt| {
        argv.append_slice(&.{ "-o", fmt.alloc_print(al, $"command script import \"{rt}/basalt_lldb.py\"") });
    }
    argv.append_slice(&.{ "--", exe });
    argv.append_slice(args);
    return wait_lldb(lldb, argv.items);
}

fn wait_lldb(lldb: []const u8, argv: []const []const u8) u8 {
    return #trunc(u8, process.run_foreground(io.blocking(), .{ .argv }) catch {
        log.err($"running {lldb} failed");
        return 1;
    });
}

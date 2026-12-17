//*
basalt 命令（小客户端；docs/daemon.md 第 1.3 节）：build / run / test / check / bench / fmt / fix / doc / explain / env / clean
交给常驻的编译器（旁边的 basalt-core，没在跑就起一个），把参数、当前目录、环境变量发过去，输出原样打出来；编好的程序在这边跑。
别的命令（lsp、mcp、debug、fuzz、run --hot、test-cases……）、BASALT_DAEMON=0、CI 环境（CI 这个环境变量有值、没写 BASALT_DAEMON=1）：
直接起 basalt-core 跑。连不上、常驻进程半路没了：在这边起 basalt-core 把这条命令跑一遍。
只用 std 的几样、不碰编译器的模块：exe 越小起得越快（Windows 上约 22 ms/MB，2026-12-13 量的）。
*//

import std.core.mem;
import std.core.fmt;
import std.io;
import std.io.process;
import std.thread;
import std.core.time;
import std.core.collections.{List};
import .protocol;

pub fn main() void {
    process.exit(run());
}

fn run() u8 {
    const a = mem.c_allocator();
    var args = process.args(a) catch return 1;
    const core = core_path(a);
    if (core == null) {
        io.eprintln("basalt: can't find basalt-core next to this program");
        args.deinit(a);
        return 1;
    }
    if (!use_daemon(a, args.list)) { const exit_value: u8 = local(a, core, args.list); mem.free(a, core); args.deinit(a); return exit_value; };
    const path = protocol.socket_path(a, core);
    if (path == null) { const exit_value: u8 = local(a, core, args.list); mem.free(a, core); args.deinit(a); return exit_value; }
    const s = connect(a, path, core);
    if (s == null) { const exit_value: u8 = local(a, core, args.list); mem.free(a, path); mem.free(a, core); args.deinit(a); return exit_value; }
    const run_run: Fn() u8 = || => {
        var ran: ?u8 = null;
        if (remote(a, s, args.list, &ran)) |code| return code;
        if (ran) |code| return code; // 程序已经跑过了：不再跑一遍
        io.eprintln("basalt: the resident compiler went away; running the command here");
        return local(a, core, args.list);
    };
    const outcome = run_run();
    s.close(io.blocking());
    mem.free(a, path);
    mem.free(a, core);
    args.deinit(a);
    return outcome;
}

// 旁边的 basalt-core（同一个文件夹，编译器本体）
fn core_path(a: mem.Allocator) ?[]u8 {
    const self = (process.exe_path(a) catch null);
    if (self == null) return null;
    const dir = io.path.parent(self);
    if (dir.len == 0) { mem.free(a, self); return null; };
    const outcome: ?[]u8 = fmt.alloc_print(a, $"{dir}/basalt-core{io.path.exe_suffix}") catch null;
    mem.free(a, self);
    return outcome;
}

// 交给常驻进程的命令：一次性的、输出是文字的（交互的、要终端的、跑很久的直接起 basalt-core）
fn use_daemon(a: mem.Allocator, argv: []const []const u8) bool {
    if (argv.len < 2) return false;
    const what = argv[1];
    const mine = what == "build" or what == "run" or what == "test" or what == "check" or what == "bench" or what == "fmt" or
        what == "fix" or what == "doc" or what == "explain" or what == "env" or what == "clean" or
        what == "def" or what == "refs" or what == "types" or what == "symbols" or what == "rename" or what == "actions" or what == "complete";
    if (!mine) return false;
    for x in argv[2..] {
        if (x == "--") break;
        if (x == "--hot") return false; // 按函数打补丁的会话：看着文件、一直跑
    }
    if (process.env_var(a, "BASALT_DAEMON") catch null) |v| {
        const exit_value: bool = v != "0";
        mem.free(a, v);
        return exit_value;
    }
    if (process.env_var(a, "CI") catch null) |v| {
        if (v.len != 0) { mem.free(a, v); return false; }; // CI：每次都是干净的机器，起常驻进程不划算，也不想留后台进程
        mem.free(a, v);
    }
    return true;
}

// 连常驻进程；没在跑就起一个（后台进程、标准流不要），等它开始听（它先听、再载 LLVM：一般零点几秒）
fn connect(a: mem.Allocator, path: []const u8, core: []const u8) ?io.LocalStream {
    var blk = io.blocking();
    if (io.LocalStream.connect(blk, path)) |s| return s else |_| {}
    const flag = fmt.alloc_print(a, $"--socket={path}") catch return null;
    process.spawn_detached(.{ .argv = &.{ core, "daemon", flag }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch { mem.free(a, flag); return null; };
    var waited: u32 = 0;
    while (waited < 10_000) : (waited += 10) {
        thread.sleep(time.Duration.from_ms(10));
        if (io.LocalStream.connect(blk, path)) |s| { const outcome: ?io.LocalStream = s; mem.free(a, flag); return outcome; } else |_| {}
    }
    mem.free(a, flag);
    return null;
}

// 发请求、接回输出和退出码；连接半路断了是 null（程序跑过的话退出码在 ran 里）
fn remote(a: mem.Allocator, s: io.LocalStream, argv: []const []const u8, ran: *?u8) ?u8 {
    const dir = process.cwd(a) catch return null;
    var vars = process.environ(a) catch { mem.free(a, dir); return null; };
    const run_remote: Fn() ?u8 = || => {
        var ok = protocol.send(s, protocol.cwd, dir);
        for x in vars.list { ok = ok and protocol.send(s, protocol.env, x); }
        for x in argv[1..] { ok = ok and protocol.send(s, protocol.arg, x); }
        ok = ok and protocol.send(s, protocol.go, "");
        if (!ok) return null;
        var reader = protocol.Reader{ .s };
        while (true) {
            const f = reader.next(a);
            if (f == null) return null;
            switch (f.kind) {
                protocol.stdout => io.stdout().write(f.data) catch {},
                protocol.stderr => io.stderr().write(f.data) catch {},
                protocol.exit => {
                    io.stdout().flush() catch {};
                    const exit_value: ?u8 = fmt.parse_int(u8, f.data, 10) catch 1;
                    mem.free(a, f.data);
                    return exit_value;
                },
                protocol.run => {
                    const code = run_here(a, &reader);
                    ran.* = code;
                    var text: [4]u8 = undefined;
                    if (!protocol.send(s, protocol.exit, fmt.buf_print(&text, $"{code}") catch "1")) { mem.free(a, f.data); return null; };
                },
                else => { mem.free(a, f.data); return null; },
            }
            mem.free(a, f.data);
        }
    };
    const outcome = run_remote();
    vars.deinit(a);
    mem.free(a, dir);
    return outcome;
}

// 常驻进程编好的程序在这边跑：先设上它带来的环境变量（编译器补的 PATH），标准流跟着终端
fn run_here(a: mem.Allocator, reader: *protocol.Reader) u8 {
    var arena = mem.Arena.init(a);
    const al = arena.allocator();
    var argv: List([]const u8) = .{};
    const run_run_here: Fn() u8 = || => {
        while (reader.next(al)) |f| {
            if (f.kind == protocol.go) break;
            if (f.kind == protocol.arg) argv.push(al, f.data).!;
            if (f.kind == protocol.env) {
                const eq = f.data.index_of("=");
                if (eq == null) continue;
                process.set_env(f.data[0..eq], f.data[eq + 1 ..]) catch {};
            }
        }
        if (argv.items.len == 0) return 1;
        io.stdout().flush() catch {};
        var child = process.spawn(io.blocking(), .{ .argv = argv.items }) catch {
            io.eprintln($"basalt: can't run {argv.items[0]}");
            return 1;
        };
        return #trunc(u8, child.wait(io.blocking()));
    };
    const outcome = run_run_here();
    argv.deinit(al);
    arena.deinit();
    return outcome;
}

// 不经常驻进程：起 basalt-core 跑这条命令（标准流跟着终端）
fn local(a: mem.Allocator, core: []const u8, argv: []const []const u8) u8 {
    var cmd: List([]const u8) = .{};
    cmd.push(a, core).!;
    cmd.append_slice(a, argv[1..]).!;
    var child = process.spawn(io.blocking(), .{ .argv = cmd.items }) catch {
        io.eprintln($"basalt: can't run {core}");
        cmd.deinit(a);
        return 1;
    };
    const outcome: u8 = #trunc(u8, child.wait(io.blocking()));
    cmd.deinit(a);
    return outcome;
}

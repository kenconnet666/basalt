//*
basalt 命令（小客户端；docs/daemon.md 第 1.3 节）：build / run / test / check / bench / fmt / fix / doc / explain / env / clean
交给常驻的编译器（旁边的 basalt-core，没在跑就起一个），把参数、当前目录、环境变量发过去，输出原样打出来；编好的程序在这边跑。
别的命令（debug、fuzz、run --hot、test-cases……）、BASALT_DAEMON=0、CI 环境（CI 这个环境变量有值、没写 BASALT_DAEMON=1）：
直接起 basalt-core 跑。连不上、常驻进程半路没了、它正忙着别的（等一秒，server.bsl）：在这边起 basalt-core 把这条命令跑一遍。mcp、lsp 是一直连着的：夹在中间转（relay.bsl）。
只用 std 的几样、不碰编译器的模块：exe 越小起得越快（Windows 上约 22 ms/MB，2026-12-13 量的）。
*//

import std.core.mem;
import std.core.fmt;
import std.io;
import std.io.fs;
import std.io.process;
import std.thread;
import std.core.time;
import std.core.collections.{List};
import ..colors;
import .protocol;
import .relay;

pub fn main() void {
    process.exit(run());
}

fn run() u8 {
    const a = mem.c_allocator();
    var args = process.args(a) catch return 1;
    defer args.deinit(a);
    const core = core_path(a) ?? {
        io.eprintln("basalt: can't find basalt-core next to this program");
        return 1;
    };
    defer mem.free(a, core);
    if (args.list.len == 2) { // 一直连着的：夹在中间转，编译器重编了自己换新的
        if (args.list[1] == "mcp") return relay.run(a, core, .mcp);
        if (args.list[1] == "lsp") return relay.run(a, core, .lsp);
    }
    if (!use_daemon(a, args.list)) return local(a, core, args.list);
    const path = protocol.socket_path(a, core) ?? return local(a, core, args.list);
    defer mem.free(a, path);
    const s = connect(a, path, core) ?? return local(a, core, args.list);
    defer s.close(io.blocking());
    var ran: ?u8 = null;
    const plain = colors.settle(a, args.list); // 常驻进程看不到这边的终端：要不要颜色在这里定，跟着环境变量过去
    defer mem.free(a, plain);
    var busy = false;
    if (remote(a, s, plain, &ran, &busy)) |code| return code;
    if (ran) |code| return code; // 程序已经跑过了：不再跑一遍
    if (!busy) io.eprintln("basalt: the resident compiler went away; running the command here");
    return local(a, core, args.list);
}

// 旁边的 basalt-core（同一个文件夹，编译器本体）
fn core_path(a: mem.Allocator) ?[]u8 {
    const self = (process.exe_path(a) catch null) ?? return null;
    defer mem.free(a, self);
    const dir = io.path.parent(self);
    if (dir.len == 0) return null;
    return fmt.alloc_print(a, $"{dir}/basalt-core{io.path.exe_suffix}");
}

// 交给常驻进程的命令：一次性的、输出是文字的（交互的、要终端的、跑很久的直接起 basalt-core）
fn use_daemon(a: mem.Allocator, argv: []const []const u8) bool {
    if (argv.len < 2) return false;
    const what = argv[1];
    const mine = what == "build"
        or what == "run"
        or what == "test"
        or what == "check"
        or what == "bench"
        or what == "fmt" or
        what == "fix" or what == "doc" or what == "explain" or what == "env" or what == "clean" or
        what == "def"
        or what == "refs"
        or what == "types"
        or what == "symbols"
        or what == "rename" or what == "mv"
        or what == "actions"
        or what == "complete"
        or what == "search" or what == "context" or what == "api" or what == "read" or what == "grep" or what == "edit";
    if (!mine) return false;
    for x in argv[2..] {
        if (x == "--") break;
        if (x == "--hot") return false; // 按函数打补丁的会话：看着文件、一直跑
        if (x == "--json=-") return false; // edit 从标准输入读改动：常驻进程读不到这边的输入
    }
    if (process.env_var(a, "BASALT_DAEMON") catch null) |v| {
        defer mem.free(a, v);
        return v != "0";
    }
    if (process.env_var(a, "CI") catch null) |v| {
        defer mem.free(a, v);
        if (v.len != 0) return false; // CI：每次都是干净的机器，起常驻进程不划算，也不想留后台进程
    }
    return true;
}

// 连常驻进程；没在跑就起一个（后台进程、标准流不要），等它开始听（它先听、再载 LLVM：一般零点几秒）
fn connect(a: mem.Allocator, path: []const u8, core: []const u8) ?io.LocalStream {
    var blk = io.blocking();
    if (io.LocalStream.connect(blk, path)) |s| return s else |_| {}
    // 刚试过、起了也连不上（沙箱里套接字文件不能用）：十分钟里不再等，直接在这边跑
    const off = fmt.alloc_print(a, $"{path}.off");
    defer mem.free(a, off);
    if (blk.stat(off)) |st| {
        if (time.DateTime.now_utc().to_unix() - st.modified_ns / 1_000_000_000 < 600) return null;
    } else |_| {}
    const flag = fmt.alloc_print(a, $"--socket={path}");
    defer mem.free(a, flag);
    process.spawn_detached(.{
        .argv = &.{ core, "daemon", flag },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore
    }) catch return null;
    const start = time.Instant.now();
    while (start.elapsed().ms() < 3_000) { // 平常零点几秒。按钟算：Windows 上睡 10 毫秒实际是 15 毫秒多
        thread.sleep(time.Duration.from_ms(10));
        if (io.LocalStream.connect(blk, path)) |s| { return s; } else |_| {}
    }
    fs.write_file(blk, off, "") catch {};
    return null;
}

// 发请求、接回输出和退出码；连接半路断了、它正忙（busy，请求没有动过）是 null（程序跑过的话退出码在 ran 里）
fn remote(a: mem.Allocator, s: io.LocalStream, argv: []const []const u8, ran: *?u8, busy: *bool) ?u8 {
    const dir = process.cwd(a) catch return null;
    defer mem.free(a, dir);
    var vars = process.environ(a) catch return null;
    defer vars.deinit(a);
    var ok = protocol.send(s, protocol.cwd, dir);
    for x in vars.list { ok = ok and protocol.send(s, protocol.env, x); }
    for x in argv[1..] { ok = ok and protocol.send(s, protocol.arg, x); }
    ok = ok and protocol.send(s, protocol.go, "");
    if (!ok) return null;
    var reader = protocol.Reader{ .s };
    while (true) {
        const f = reader.next(a) ?? return null;
        switch (f.kind) {
            protocol.stdout => io.stdout().write(f.data) catch {},
            protocol.stderr => io.stderr().write(f.data) catch {},
            protocol.exit => {
                io.stdout().flush() catch {};
                defer mem.free(a, f.data);
                return fmt.parse_int(u8, f.data, 10) catch 1;
            },
            protocol.busy => { mem.free(a, f.data); busy.* = true; return null; },
            protocol.exec => { mem.free(a, f.data); return run_here(a, &reader); },
            protocol.run => {
                const code = run_here(a, &reader);
                ran.* = code;
                var text: [4]u8 = undefined;
                if (!protocol.send(s, protocol.exit, fmt.buf_print(&text, $"{code}") catch "1")) {
                    mem.free(a, f.data);
                    return null;
                };
            },
            else => { mem.free(a, f.data); return null; },
        }
        mem.free(a, f.data);
    }
}

// 常驻进程编好的程序在这边跑：先设上它带来的环境变量（编译器补的 PATH），标准流跟着终端
fn run_here(a: mem.Allocator, reader: *protocol.Reader) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var argv = List([]const u8).init(al);
    defer argv.deinit();
    while (reader.next(al)) |f| {
        if (f.kind == protocol.go) break;
        if (f.kind == protocol.arg) argv.push(f.data);
        if (f.kind == protocol.env) {
            const eq = f.data.index_of("=") ?? continue;
            process.set_env(f.data[0..eq], f.data[eq + 1 ..]) catch {};
        }
    }
    if (argv.items.len == 0) return 1;
    io.stdout().flush() catch {};
    return #trunc(u8, process.run_foreground(io.blocking(), .{ .argv = argv.items }) catch {
        io.eprintln($"basalt: can't run {argv.items[0]}");
        return 1;
    });
}

// 不经常驻进程：起 basalt-core 跑这条命令（标准流跟着终端）
fn local(a: mem.Allocator, core: []const u8, argv: []const []const u8) u8 {
    var cmd = List([]const u8).init(a);
    defer cmd.deinit();
    cmd.push(core);
    cmd.append_slice(argv[1..]);
    return #trunc(u8, process.run_foreground(io.blocking(), .{ .argv = cmd.items }) catch {
        io.eprintln($"basalt: can't run {core}");
        return 1;
    });
}

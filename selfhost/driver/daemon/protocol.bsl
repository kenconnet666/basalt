//*
命令行和常驻的编译器之间（docs/daemon.md 第 1.3 节；用户 2026-12-13 定：basalt 是小客户端、编译器本体 basalt-core 常驻，
第一次用时自动起、闲 10 分钟自己退，BASALT_DAEMON=0 或 CI 环境不用它）。这个文件两头共用：帧、套接字放哪、请客户端跑程序。
只用 std 的几样：客户端要小（Windows 上起进程的开销和 exe 的大小成正比，约 22 ms/MB，2026-12-13 量的）。

帧是 1 字节的种类 + 4 字节小端的长度 + 内容：
  客户端 → 常驻进程：cwd 当前目录、env 一个环境变量（名字=值，一个一帧）、arg 一个参数（命令和它后面的，一个一帧）、go 开始
  常驻进程 → 客户端：stdout / stderr 输出、run 请客户端跑程序（后面跟 arg、env、go；客户端跑完回一帧 exit）、
    exec 同 run，可是交出去就完了：客户端拿程序的退出码当自己的，常驻进程接着做别的（basalt run 一个开着不关的程序，不占着它）、
    busy 正忙着别的、等了一会儿还轮不到，这个请求没有动过：客户端自己在本地跑、exit 退出码（完了）
*//

import std.core.mem;
import std.core.fmt;
import std.io;
import std.io.process;
import std.core.hash;
import std.thread.sync;
import builtin;

pub const version = "2"; // 协议改了就加一：套接字的名字里带着它，两头不会对错版本

pub const cwd: u8 = 'C';
pub const env: u8 = 'V';
pub const arg: u8 = 'A';
pub const go: u8 = 'G';
pub const stdout: u8 = '1';
pub const stderr: u8 = '2';
pub const run: u8 = 'R';
pub const exec: u8 = 'E';
pub const busy: u8 = 'B';
pub const exit: u8 = 'X';

// 常驻进程的套接字：按编译器本体（basalt-core）的路径、大小、修改时间和协议的版本起名——编译器重编了就连另一个常驻进程（旧的闲了自己退）。
// 放只有自己进得去的目录：$XDG_RUNTIME_DIR/basalt/daemon，没有时 ~/.cache/basalt/daemon；Windows 是主目录的 .basalt\daemon——有的机器上 AppData 下面
// 能监听、一连就报 WSAEINVAL（2026-12-22 实测 Local、Roaming、Temp 都是，主目录和别处正常），每条命令白等几秒。
// core 不在、找不到目录、路径太长（AF_UNIX 的路径限 104 / 108 字节）时是 null。从 a 分配
pub fn socket_path(a: mem.Allocator, core: []const u8) ?[]u8 {
    var blk = io.blocking();
    const st = blk.stat(core) catch return null;
    const key = hash.rapidhash(fmt.alloc_print(a, $"{core}|{st.size}|{st.modified_ns}|{version}"), 0);
    const dir = daemon_dir(a) ?? return null;
    blk.make_path(dir) catch return null;
    const p = fmt.alloc_print(a, $"{dir}/{key:016x}.sock");
    if (p.len >= 100) return null;
    return p;
}

fn daemon_dir(a: mem.Allocator) ?[]u8 {
    if (builtin.os == .windows) {
        const home = (process.env_var(a, "USERPROFILE") catch null) ?? return null;
        defer mem.free(a, home);
        return fmt.alloc_print(a, $"{home}/.basalt/daemon");
    }
    const base = (io.path.app_dir(a, .runtime, "basalt")) ?? return null;
    return fmt.alloc_print(a, $"{base}/daemon");
}

// 写一帧（几个线程同时写时由调用方加锁）；对方关了是 false
pub fn send(s: io.LocalStream, kind: u8, data: []const u8) bool {
    const n = data.len as u32;
    const head = [5]u8{ kind, #trunc(u8, n), #trunc(u8, n >> 8), #trunc(u8, n >> 16), #trunc(u8, n >> 24) };
    s.write_all(io.blocking(), &head) catch return false;
    if (data.len != 0) s.write_all(io.blocking(), data) catch return false;
    return true;
}

pub const Frame = struct { kind: u8, data: []u8 };

// 带缓冲地一帧帧读
pub const Reader = struct {
    s: io.LocalStream,
    buf: [16384]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    // 下一帧，内容从 a 分配；对方关了（或者帧断在半截）是 null
    pub fn next(self: *Reader, a: mem.Allocator) ?Frame {
        var head: [5]u8 = undefined;
        if (!self.fill(&head)) return null;
        const n = (head[1] as usize) | (head[2] as usize) << 8 | (head[3] as usize) << 16 | (head[4] as usize) << 24;
        const data = mem.alloc(a, u8, n);
        if (!self.fill(data)) return null;
        return .{ .kind = head[0], .data };
    }

    fn fill(self: *Reader, out: []u8) bool {
        var got: usize = 0;
        while (got < out.len) {
            if (self.start == self.end) {
                const n = self.s.read(io.blocking(), &self.buf) catch return false;
                if (n == 0) return false;
                self.start = 0;
                self.end = n;
            }
            const k = #min(out.len - got, self.end - self.start);
            mem.copy(out[got .. got + k], self.buf[self.start .. self.start + k]);
            got += k;
            self.start += k;
        }
        return true;
    }
};

// 跑一个程序（run / test / bench 编好的），标准流跟着终端，等它结束、给退出码：常驻时请命令行那头跑（终端、标准输入、Ctrl+C 都在那边），
// 带上这时的环境变量（编译器给它补的 PATH）；在命令行里直接跑时自己起。
// last：跑完没有别的事了——常驻时整个交给那头，不等它（给的 0 没人看）
// with：只给这个程序的环境变量
pub fn run_program(a: mem.Allocator, argv: []const []const u8, with: []const process.EnvVar, last: bool) ?u8 {
    if (remote) |r| return if (last) r.hand_over(a, argv, with) else r.run(a, argv, with);
    return #trunc(u8, process.run_foreground(io.blocking(), .{ .argv, .env = with }) catch return null);
}

// 常驻进程正在处理的那个请求的连接（server.bsl 处理请求时设上）
pub var remote: ?*Remote = null;

pub const Remote = struct {
    s: io.LocalStream,
    reader: *Reader,
    lock: sync.Mutex = .{}, // 几个线程同时打输出
    gone: bool = false, // 客户端走了：后面的输出都丢掉

    pub fn write(self: *Remote, kind: u8, data: []const u8) void {
        var g = self.lock.lock();
        defer g.deinit();
        if (self.gone) return;
        if (!send(self.s, kind, data)) self.gone = true;
    }

    fn run(self: *Remote, a: mem.Allocator, argv: []const []const u8, with: []const process.EnvVar) ?u8 {
        var vars = process.environ(a) catch return null;
        defer vars.deinit(a);
        if (!self.ask_run(a, run, argv, vars.list, with)) return null;
        const f = self.reader.next(a) ?? return null; // 读回复不拿锁：客户端跑程序时别的线程还要打输出
        defer mem.free(a, f.data);
        if (f.kind != exit) return null;
        return fmt.parse_int(u8, f.data, 10) catch null;
    }

    fn hand_over(self: *Remote, a: mem.Allocator, argv: []const []const u8, with: []const process.EnvVar) ?u8 {
        var vars = process.environ(a) catch return null;
        defer vars.deinit(a);
        if (!self.ask_run(a, exec, argv, vars.list, with)) return null;
        self.gone = true; // 往后这条连接是那头的了
        return 0;
    }

    // 请客户端跑程序（命令行、环境变量、开始）：拿着锁一口气发完，发不出去就当客户端走了
    fn ask_run(
        self: *Remote, a: mem.Allocator, kind: u8, argv: []const []const u8, vars: []const []const u8,
        with: []const process.EnvVar
    ) bool {
        var g = self.lock.lock();
        defer g.deinit();
        if (self.gone) return false;
        var ok = send(self.s, kind, "");
        for x in argv { ok = ok and send(self.s, arg, x); }
        for x in vars {
            // server.bsl 给请求里再起的 basalt 设的 0；交出去的不在请求里了，照那头自己的
            if (kind == exec and x.starts_with("BASALT_DAEMON=")) continue;
            ok = ok and send(self.s, env, x);
        }
        for x in with {
            const line = [_][]const u8{ x.name, "=", x.value ?? continue }.concat(a);
            defer mem.free(a, line);
            ok = ok and send(self.s, env, line);
        }
        ok = ok and send(self.s, go, "");
        if (!ok) self.gone = true;
        return ok;
    }
};

// 常驻进程的输出口（io.redirect_output 的 sink）：ctx 是 *Remote
pub fn forward_output(ctx: ?*anyopaque, fd: i32, p: [*]const u8, n: usize) void {
    const r = ctx.! as *Remote;
    r.write(if (fd == 2) stderr else stdout, p[0..n]);
}

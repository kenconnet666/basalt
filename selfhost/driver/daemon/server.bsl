//*
常驻的编译器（basalt-core daemon --socket=路径 [--idle=秒]；client.bsl 连不上时自己起它）：一次处理一个请求——
换到客户端的当前目录、换成客户端的环境变量、输出改道给客户端（io.redirect_output）、跑和命令行里一样的命令（main.bsl 的 run_command），
编好的程序请客户端跑（protocol.run_program）。当前目录、环境变量、输出改道都是整个进程的：同时来的请求排队，
排了 patience 还没轮到就回一句忙，客户端自己在本地跑（自己定的 2026-12-28：一个引擎的测试在编着，别的终端里 check 一个小文件不该陪着等）。
LLVM 载一次留着（之后每个构建的 emit.Llvm.open 只加引用计数）。闲了 idle 秒（默认 600）没有请求就删掉套接字文件、退出；
崩了的话客户端自己接着在本地跑这条命令（client.bsl）。
*//

import std.core.mem;
import std.core.fmt;
import std.io;
import std.io.process;
import std.thread;
import std.thread.sync;
import std.core.time;
import std.core.testing;
import std.core.collections.{List, RawList};
import .protocol;
import basalt.llvm.emit;
import basalt.front.load;
import ..build.live;

// 跑一条命令（argv[0] 是程序名），给退出码：main.bsl 的 run_command
pub const Command = *fn (mem.Allocator, []const []const u8) u8;

const State = struct {
    path: []const u8,
    idle_ns: u64,
    last_ns: u64, // 上一个请求结束的时刻（单调时钟）
    lock: sync.Mutex = .{}, // 下面这些
    busy: bool = false,
    waiting: RawList(Visitor) = .{}, // 接进来、还没轮到的，先来的在前
    count: u64 = 0, // 接过几个
    came: sync.Semaphore = .{}, // 来一个加一（被打发走的也算过：醒来发现没有就接着等）

    // 轮到的那个，从这时起算忙；都被打发走了是 null
    fn next(self: *State) ?io.LocalStream {
        var g = self.lock.lock();
        defer g.deinit();
        if (self.waiting.items.len == 0) return null;
        self.busy = true;
        return self.waiting.remove(0).s;
    }

    // 排到队尾；前面有人、正忙着的话给它的号
    fn join(self: *State, a: mem.Allocator, s: io.LocalStream) ?u64 {
        var g = self.lock.lock();
        defer g.deinit();
        const behind = self.busy or self.waiting.items.len != 0;
        self.count += 1;
        self.waiting.push(a, .{ .s, .id = self.count });
        return if (behind) self.count else null;
    }

    // 不等了：还在队里就拿出来
    fn leave(self: *State, id: u64) ?io.LocalStream {
        var g = self.lock.lock();
        defer g.deinit();
        for *x, i in self.waiting.items, [0..) { if (x.id == id) return self.waiting.remove(i).s; }
        return null;
    }

    // served：真做了事。来看一眼就走的（别的常驻进程起来时挨个问有没有人听，见 sweep）不算用过——以前算，隔几分钟编一版新的
    // 编译器，旧的几个就一直闲不满十分钟，一个占两三 GB（2026-12-30）
    fn done(self: *State, served: bool) void {
        var g = self.lock.lock();
        defer g.deinit();
        self.busy = false;
        if (served) self.last_ns = time.Instant.now().ns;
    }

    // 闲够了没有
    fn stale(self: *State) bool {
        var g = self.lock.lock();
        defer g.deinit();
        return !self.busy and self.waiting.items.len == 0 and time.Instant.now().ns - self.last_ns >= self.idle_ns;
    }
};

const Visitor = struct { s: io.LocalStream, id: u64 }; // id：关了的句柄会再发给别人，认号不认句柄

const patience = comptime time.Duration.from_ms(1000);

pub fn serve(a: mem.Allocator, path: []const u8, idle_s: u32, command: Command) u8 {
    var blk = io.blocking();
    // 已经有一个在听了（两个客户端差不多同时起了常驻进程）：让给它
    if (io.LocalStream.connect(blk, path)) |s| {
        s.close(blk);
        return 0;
    } else |_| {}
    blk.delete(path) catch {}; // 上次没收尾（崩了、被杀）留下的套接字文件
    const listener = io.LocalListener.listen(blk, path) catch |err| {
        io.eprintln($"basalt daemon: can't listen on {path} ({err})");
        return 1;
    };
    sweep(a, path);
    // LLVM 载上留着：之后每个构建打开它只加引用计数（载 libLLVM、libclang-cpp 的那一下只付一次）
    const _llvm_lib = emit.Llvm.open(a) catch null; // 不放：和进程一样长
    // 源文件的内容按大小和修改时间缓存：没变的不再开文件（和进程一样长）
    const files = mem.create(a, io.FileCache);
    files.* = io.FileCache.init(a);
    load.file_cache = files;
    // 解析的结果按文件缓存：文字没变就用上次的语法树
    const parsed = mem.create(a, load.SharedParses);
    parsed.* = load.SharedParses.init(a);
    load.parse_cache = parsed;
    live.enabled = true; // 查好的程序、每个模块的目标文件留着给下一次构建
    var st = State{ .path, .idle_ns = idle_s as u64 * 1_000_000_000, .last_ns = time.Instant.now().ns };
    var dog = thread.spawn(a, .{ .name = "daemon idle" }, watch, .{&st}) catch null;
    if (dog) |*d| d.detach();
    var door = thread.spawn(a, .{ .name = "daemon door" }, greet, .{ a, listener, &st }) catch |err| {
        io.eprintln($"basalt daemon: can't start a thread ({err})");
        return 1;
    };
    door.detach();
    while (true) {
        st.came.acquire();
        const s = st.next() ?? continue;
        const served = handle(a, s, command);
        files.sweep(); // 这次请求里换下来的旧内容没人引用了
        s.close(blk);
        st.done(served);
    }
}

// 接进来的放进队里；正忙着的，给它一个等不及就打发走的线程（平常没有）
fn greet(a: mem.Allocator, listener: io.LocalListener, st: *State) void {
    while (true) {
        const s = listener.accept(io.blocking()) catch continue;
        const behind = st.join(a, s);
        st.came.release(1);
        var t = thread.spawn(a, .{ .name = "daemon queue" }, send_away, .{ st, behind ?? continue }) catch continue;
        t.detach();
    }
}

// 过一会儿还在队里：说一声忙。请求的内容没有读过，那头可以放心在本地跑
fn send_away(st: *State, id: u64) void {
    thread.sleep(patience);
    const s = st.leave(id) ?? return; // 轮到了
    _ = protocol.send(s, protocol.busy, "");
    s.close(io.blocking());
}

// 闲够了：先删套接字文件（新来的客户端连不上、自己再起一个），再退出
fn watch(st: *State) void {
    while (true) {
        thread.sleep(time.Duration.from_ms(1000));
        if (!st.stale()) continue;
        io.blocking().delete(st.path) catch {};
        process.exit(0);
    }
}

// 同一个文件夹里没人听的套接字文件（崩了、被杀的常驻进程留下的；编译器每重编一次换一个名字）删掉
fn sweep(a: mem.Allocator, mine: []const u8) void {
    var blk = io.blocking();
    const dir = io.path.parent(mine);
    const all = blk.read_dir(a, dir) catch return;
    defer io.fs.free_dir(a, all);
    for *e in all {
        if (!e.name.ends_with(".sock")) continue;
        const path = fmt.alloc_print(a, $"{dir}/{e.name}");
        defer mem.free(a, path);
        if (io.path.file_name(path) == io.path.file_name(mine)) continue;
        if (io.LocalStream.connect(blk, path)) |s| s.close(blk) else |_| blk.delete(path) catch {};
    }
}

// 一次请求；没说要做什么就走了的是 false
fn handle(a: mem.Allocator, s: io.LocalStream, command: Command) bool {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var reader = protocol.Reader{ .s };
    var dir: []const u8 = ".";
    var vars = List([]const u8).init(al);
    defer vars.deinit();
    var argv = List([]const u8).init(al);
    defer argv.deinit();
    argv.push("basalt");
    while (true) {
        const f = reader.next(al);
        if (f == null) return false; // 客户端走了
        switch (f.kind) {
            protocol.cwd => dir = f.data,
            protocol.env => vars.push(f.data),
            protocol.arg => argv.push(f.data),
            protocol.go => break,
            else => return false,
        }
    }
    use_env(al, vars.items);
    // 这次请求里再起的 basalt（测试程序、工作区的成员、请客户端跑的程序里又调 basalt）不再连常驻进程：它一次只处理一个请求、
    // 正等着外层这个做完，连上去就卡住了。子进程继承这个变量，请客户端跑程序时也带过去（protocol.Remote.run 发的是这时的环境变量）
    process.set_env("BASALT_DAEMON", "0") catch {};
    var remote = protocol.Remote{ .s, .reader = &reader };
    process.set_cwd(dir) catch {
        remote.write(protocol.stderr, fmt.alloc_print(al, $"basalt daemon: can't change to {dir}\n"));
        remote.write(protocol.exit, "1");
        return true;
    };
    io.redirect_output(protocol.forward_output, &remote);
    protocol.remote = &remote;
    const code = command(a, argv.items);
    protocol.remote = null;
    io.redirect_output(null, null);
    remote.write(protocol.exit, fmt.alloc_print(al, $"{code}"));
    return true;
}

// 换成客户端的环境变量：先删光再设（Windows 上 "=C:" 这类记各个盘当前目录的隐藏项 environ 不列，不动它们）
fn use_env(al: mem.Allocator, vars: []const []const u8) void {
    var mine = process.environ(al) catch return;
    for x in mine.list {
        const eq = x.index_of("=") ?? continue;
        process.set_env(x[0..eq], null) catch {};
    }
    for x in vars {
        const eq = x.index_of("=") ?? continue;
        process.set_env(x[0..eq], x[eq + 1 ..]) catch {};
    }
    mine.deinit(al);
}

test "排队：前面没人的不设等候，有人的给一个号；轮到了就叫不走，没轮到的叫得走，忙完才算闲" {
    const a = testing.allocator();
    var st = State{ .path = "", .idle_ns = 0, .last_ns = 0 };
    defer st.waiting.deinit(a);
    const who: Fn(i32) io.LocalStream = |h| => .{ .sock = .{ .handle = h } };
    try #expect(st.stale() and st.join(a, who(7)) == null and !st.stale());
    const second = st.join(a, who(8)).!;
    try #expect(st.next().!.sock.handle == 7);
    const third = st.join(a, who(7)).!; // 句柄会重用：认号
    try #expect(st.leave(second).!.sock.handle == 8 and st.leave(second) == null);
    try #expect(st.next().!.sock.handle == 7 and st.leave(third) == null);
    try #expect(st.next() == null and !st.stale());
    st.done(true);
    try #expect(st.stale() and st.last_ns != 0);
    st.last_ns = 5;
    st.done(false); // 来看一眼就走的：闲了多久照旧算
    try #expect(st.last_ns == 5);
}

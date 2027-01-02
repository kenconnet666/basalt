//*
一行开一个 TCP 服务、一行起一个事件循环（std.md 第 3.3 节，2026-12-29 自己定的）：

    try io.serve(.{ .port = 7000 }, |conn| => {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = try conn.read(&buf);
            if (n == 0) return;                 // 对面说完了
            try conn.write(buf[0..n]);
        }
    });

每个连进来的在自己的协程里跑一份 handle，都在叫 serve 的这个线程上：几个连接共用的东西不用锁（中间等 IO 的那段除外，那里别人会插进来，
用 io.Mutex）。conn 有 reader() / writer()，按行读包一层 BufferedReader；要读写文件、睡、起别的协程的用 conn.io。
handle 返回以后先说这头写完了、把对面还在路上的读掉再关：不然最后一句对面可能收不到（系统见有没读的就发 RST）。

    const text = try io.run(|fs| => fetch(fs, url));    // 不是服务、只是要一个事件循环

自己定的：默认只听本机，给别的机器用写 .host = "0.0.0.0"；一直跑到出错。上线的服务写 .stop = .asked：按了 Ctrl+C、被 kill 时
不再接新的，正在说的给一段时间说完（.grace），然后正常返回。随时要停的、旁边还要干别的：在一个 Group 里跑它，取消那个 Group
（已经在事件循环里时 serve 就用那个循环）。监听是现成的用 serve_on。http.serve 搭在它上面。
*//

import std.core.fmt.{why};
import builtin;
import std.core.mem;
import std.core.time;
import std.thread.sync.{Mutex};
import ..fs.{Io, blocking};
import ..index.{eprintln};
import ..process.{catch_stop};
import ..net.{Address, Stream, TcpListener, TcpStream, connect, lookup, stream};
import .evented.{Evented, looping};
import .group.{Group};
import .locks.{Event};

/// 一个连进来的：读写用 read / write / reader() / writer()，conn.io 是它跑在哪个事件循环上，conn.s.remote() 是对面的地址
pub const Connection = Stream(TcpStream);

/// 起一个事件循环，在里头的协程里跑 f(fs)，跑完收掉，返回它的返回值（f 里起的协程要在它返回以前收完：defer g.deinit()）。
/// 已经在一个循环里了就用那个，不套一层
// WebAssembly 换不了栈，没有协程：就在这里照阻塞的做，f 拿到的是 io.blocking()（读写文件、睡、问时间都行；Group.spawn 是 unsupported）
@also_called("block_on", "run_until_complete", "run_async", "start", "main_loop")
pub fn run(f: Fn(Io) !$T) !T {
    if (comptime builtin.arch.starts_with("wasm")) return f(blocking());
    if (looping()) |fs| return f(fs);
    var ev = try Evented.init(mem.c_allocator(), .{});
    defer ev.deinit();
    return ev.run(f, .{ev.io()});
}

/// 什么时候停（ServeOptions.stop）
pub const Stop = union(enum) {
    never, // 一直跑到出错、被取消
    asked, // 被要求停下：Ctrl+C、kill、关终端窗口、注销关机（process.catch_stop）
    event: *Event, // 程序自己 set 的时候
};

pub const ServeOptions = struct {
    host: []const u8 = "localhost", // 只有这台机器连得上（127.0.0.1 和 ::1 都听）；别的机器也要连的写 "0.0.0.0"
    port: u16 = 0, // 0 是系统挑一个空着的：on_listen 说是几号
    on_listen: ?Fn(u16) void = null,
    on_error: ?Fn(anyerror) void = null, // handle 返回的错误（连接断了、取消了的不算）；不写就往标准错误记一行
    /// 什么时候体面地停：不再接新的，空等着的连接马上关，正在说的最多再给 grace 这么久，然后 serve 正常返回
    stop: Stop = .never,
    grace: time.Duration = comptime .from_secs(10),
    /// 开始停时叫一次：自己不会说完的（WebSocket、一直推消息的）在这里叫它们收尾
    on_stop: ?Fn() void = null
};

/// 听着，每个连进来的跑一份 handle，一直跑到出错（地址被占着：error.address_in_use）
@also_called("listen_and_serve", "create_server", "start_server", "tcp_server", "serve_tcp")
pub fn serve(opts: ServeOptions, handle: Fn(*Connection) !void) !void {
    return run(|fs| => listen(fs, opts, handle));
}

fn listen(fs: Io, opts: ServeOptions, handle: Fn(*Connection) !void) !void {
    const a = mem.c_allocator();
    const l = try TcpListener.listen(fs, try address_of(fs, a, opts.host, opts.port));
    defer l.close(fs);
    const port = try l.port();
    // localhost 在 Windows 上先试 ::1，那边没人听时要等两秒才换 127.0.0.1：两边都听。没有 IPv6 的、那边被占着的就算了
    var both = Group.init(fs, a);
    defer both.deinit();
    if (opts.host == "localhost") {
        var six = Address.parse("::1").!;
        six.port = port;
        if (TcpListener.listen(fs, six)) |x| {
            both.spawn(serve_beside, .{ fs, a, x, opts, handle }) catch x.close(fs);
        } else |_| {}
    }
    if (opts.on_listen) |f| f(port);
    try serve_on(fs, a, l, opts, handle);
    both.wait(); // 停下来的：那边的连接也说完
}

fn serve_beside(fs: Io, a: mem.Allocator, l: TcpListener, opts: ServeOptions, handle: Fn(*Connection) !void) void {
    defer l.close(fs);
    var mine = opts;
    mine.on_stop = null; // 只叫一次
    serve_on(fs, a, l, mine, handle) catch {};
}

// 听哪个地址：IP 直接用；名字（localhost）查，有 IPv4 的先用它——localhost 常常先给 ::1，连 127.0.0.1 的就连不上
fn address_of(fs: Io, a: mem.Allocator, host: []const u8, port: u16) !Address {
    if (Address.parse(host)) |ip| {
        var addr = ip;
        addr.port = port;
        return addr;
    }
    const all = try lookup(fs, a, host, port);
    defer mem.free(a, all);
    for x in all { if (!x.v6) return x; }
    return if (all.len != 0) all[0] else error.address_not_available;
}

/// 在现成的 Io 上、现成的监听上服务（opts 的 host、port、on_listen 不看），到取消、出错或者 opts.stop 说停；返回以前等开着的
/// 连接都退出。阻塞的 Io 上停不下来（accept 打不断）
pub fn serve_on(
    fs: Io, a: mem.Allocator, listener: TcpListener, opts: ServeOptions, handle: Fn(*Connection) !void
) !void {
    var talks = Talks{ .group = .init(fs, a) };
    defer talks.deinit(a);
    if (opts.stop == .never) return take_all(fs, a, listener, &opts, handle, &talks);
    var door = Group.init(fs, a);
    defer door.deinit();
    try door.spawn(take_all, .{ fs, a, listener, &opts, handle, &talks });
    while (!wanted(opts.stop)) {
        const n = #atomic_load(&door.pending, .acquire);
        if (n == 0) return door.join(); // 接不了连接了：交出那个错误
        try fs.futex_wait_within(&door.pending, n, .from_ms(100), true); // 信号处理函数里叫不醒事件循环：隔一会儿看一眼
    }
    door.deinit();
    if (opts.on_stop) |f| f();
    talks.finish(fs, opts.grace);
}

fn wanted(stop: Stop) bool {
    return switch (stop) {
        .never => false,
        .asked => catch_stop().is_set(),
        .event => |e| e.is_set(),
    };
}

// 事件循环转一圈，一个等着的 accept 只接得到一个连接；已经连着的多了，一圈就长，几百个一起来时排在后头的要等好几秒（2027-01-01
// 压测 800 个连接量出来的）。所以同时挂这么多个
const doors: u32 = 16;

fn take_all(
    fs: Io, a: mem.Allocator, listener: TcpListener, opts: *const ServeOptions, handle: Fn(*Connection) !void,
    talks: *Talks
) !void {
    var tired = Tired{};
    var more = Group.init(fs, a);
    defer more.deinit();
    if (looping() != null) { // 阻塞版的一个 accept 占一个线程，不多起
        for _ in [1 as u32 .. doors) {
            more.spawn(take, .{ fs, a, listener, opts, handle, talks, &tired }) catch break;
        }
    }
    return take(fs, a, listener, opts, handle, talks, &tired);
}

fn take(
    fs: Io, a: mem.Allocator, listener: TcpListener, opts: *const ServeOptions, handle: Fn(*Connection) !void,
    talks: *Talks, tired: *Tired
) !void {
    while (true) {
        const s = listener.accept(fs) catch |e| {
            try tired.rest(fs, e, opts.on_error);
            continue;
        };
        tired.wait = .{};
        const seat = mem.create(a, Seat);
        seat.* = .{ .conn = stream(s, fs) };
        talks.enter(seat);
        if (talks.group.spawn_unit(one, .{ a, opts.on_error, handle, talks, seat })) |ticket| {
            seat.ticket = ticket;
        } else |_| { // 起不了（内存不够）：这一个不接，别的照常
            talks.leave(a, seat);
            s.close(fs);
        }
    }
}

// 接不成一个连接时怎么办：只是这一个的事（还没接进来人就走了），接着接；打开的文件到头了，歇一会儿再接（5 毫秒起翻倍，最多一秒，同 Go 的
// net/http）——服务的照样服务，连接关掉几个就又接得了。原来一概退出：连接数一到系统的上限，整个服务就没了（2027-01-01）
const Tired = struct {
    wait: time.Duration = .{}, // 上回歇了多久；接成一个就清掉

    fn rest(self: *Tired, fs: Io, e: anyerror, on_error: ?Fn(anyerror) void) !void {
        switch (e) {
            error.connection_reset, error.network_unreachable, error.timed_out => {},
            error.system_resources => {
                if (self.wait.ns == 0) { // 到头的那一下说一次
                    if (on_error) |f| f(e)
                    else eprintln("serve: out of sockets or memory, no new connections for a moment");
                }
                const twice = self.wait.ns * 2;
                self.wait = .{ .ns = #min(#max(twice, 5_000_000), 1_000_000_000) };
                try fs.sleep(self.wait);
            },
            else => return e,
        }
    }
};

// 开着的连接，停的时候一个个去说
const Talks = struct {
    group: Group,
    first: ?*Seat = null,
    lock: Mutex = .{}, // 阻塞的 Io 上每个连接在自己的线程里

    fn enter(self: *Talks, x: *Seat) void {
        var g = self.lock.lock();
        defer g.deinit();
        x.next = self.first;
        if (self.first) |y| y.before = x;
        self.first = x;
    }

    fn leave(self: *Talks, a: mem.Allocator, x: *Seat) void {
        var g = self.lock.lock();
        defer g.deinit();
        if (x.before) |b| b.next = x.next else self.first = x.next;
        if (x.next) |n| n.before = x.before;
        mem.destroy(a, x);
    }

    // 不再接新的了：空等着的断开，正在说的等它们说完，最多 grace
    fn finish(self: *Talks, fs: Io, grace: time.Duration) void {
        self.tell_all();
        const end = time.Instant.now() + grace;
        while (true) {
            const n = #atomic_load(&self.group.pending, .acquire);
            if (n == 0 or end.left().ns == 0) return; // 还没说完的，deinit 断开
            fs.futex_wait_within(&self.group.pending, n, end.left(), true) catch return;
        }
    }

    fn tell_all(self: *Talks) void {
        var g = self.lock.lock();
        defer g.deinit();
        var at = self.first;
        while (at) |x| {
            at = x.next;
            x.conn.stopping = true;
            if (x.conn.idle) if (x.ticket) |t| self.group.cancel_unit(t);
        }
    }

    fn deinit(self: *Talks, a: mem.Allocator) void {
        self.group.deinit();
        while (self.first) |x| self.leave(a, x);
    }
};

const Seat = struct { conn: Connection, ticket: ?usize = null, before: ?*Seat = null, next: ?*Seat = null };

fn one(a: mem.Allocator, on_error: ?Fn(anyerror) void, handle: Fn(*Connection) !void, talks: *Talks, seat: *Seat) void {
    const conn = &seat.conn;
    defer talks.leave(a, seat);
    defer conn.close(); // handle 自己先关了也行
    defer linger(conn);
    handle(conn) catch |e| {
        if (conn.failure != null or e in .{ error.canceled, error.connection_reset }) return; // 断了、取消了：不算出错
        if (on_error) |f| f(e) else eprintln($"connection: error.{why(e)}");
    };
}

// 慢慢关：不读完对面发来的就关，系统会给对面发 RST，它连已经到了的都读不出来（HTTP 传大文件时回的 413、502 变成“连接被重置”）。
// 先说这头写完了，再把来的读掉：最多一秒、一兆——平常对面早就没话了，读到的是结束，马上就完
fn linger(conn: *Connection) void {
    if (conn.failure != null or !conn.is_open) return; // 断了、到时间了、取消了；handle 自己关了
    conn.s.finish_writing();
    conn.deadline = time.Instant.now() + time.Duration.from_secs(1);
    var buf: [4096]u8 = undefined;
    for _ in [0 as u32 .. 256) { if ((conn.read(&buf) catch 0) == 0) return; }
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.io.{BufferedReader};
import .sim.{SimIo};

test fn shout(conn: *Connection) !void {
    var buf: [256]u8 = undefined;
    var r = BufferedReader.init(conn.reader(), &buf);
    while (try r.take_line()) |x| {
        if (x == "bye") return conn.write("bye!\n");
        if (x == "oops") return error.oops;
        for *c in x { if (c.* >= 'a' and c.* <= 'z') c.* -= 32; }
        try conn.write(x);
        try conn.write("\n");
    }
}

test fn serving(fs: Io, a: mem.Allocator, l: TcpListener, bad: *u32) void {
    serve_on(fs, a, l, .{ .on_error = |e| => { if (e == error.oops) bad.* += 1; } }, shout) catch {}; // 取消了：error.canceled
}

test fn ask(fs: Io, port: u16, text: []const u8, out: []u8) !usize {
    var c = try connect(fs, "localhost", port);
    defer c.close();
    try c.write(text);
    c.s.finish_writing();
    var n: usize = 0;
    while (true) {
        const got = try c.read(out[n..]);
        if (got == 0) return n;
        n += got;
    }
}

test "serve：几个连接各说各的；返回以后对面收得到最后一句；出错的记一次，别的连接照常" {
    const bad = try run(|fs| => {
        const a = testing.allocator();
        const l = try TcpListener.listen(fs, .localhost(0));
        defer l.close(fs);
        var bad: u32 = 0;
        var g = Group.init(fs, a);
        defer g.deinit();
        try g.spawn(serving, .{ fs, a, l, &bad });
        const port = try l.port();
        const idle = try TcpStream.connect(fs, .localhost(port)); // 连着不说话的不挡别人
        defer idle.close(fs);
        var buf: [256]u8 = undefined;
        try #expect(buf[0..try ask(fs, port, "hi\nthere\n", &buf)] == "HI\nTHERE\n");
        try #expect(buf[0..try ask(fs, port, "a\nbye\nnever read\n", &buf)] == "A\nbye!\n");
        try #expect(try ask(fs, port, "oops\n", &buf) == 0);
        try #expect(buf[0..try ask(fs, port, "again\n", &buf)] == "AGAIN\n");
        return bad;
    });
    try #expect(bad == 1);
}

test fn crowded(fs: Io, a: mem.Allocator, told: *u32) !void {
    const l = try TcpListener.listen(fs, .localhost(0));
    defer l.close(fs);
    var g = Group.init(fs, a);
    defer g.deinit();
    try g.spawn(serving_crowd, .{ fs, a, l, told });
    var buf: [64]u8 = undefined;
    try #expect(buf[0..try ask(fs, try l.port(), "still here\n", &buf)] == "STILL HERE\n");
}

test fn serving_crowd(fs: Io, a: mem.Allocator, l: TcpListener, told: *u32) void {
    const count: Fn(anyerror) void = |e| => { if (e == error.system_resources) told.* += 1; };
    serve_on(fs, a, l, .{ .on_error = count }, shout) catch {};
}

test "serve：打开的文件到头了、人没接进来就走了，服务不退，歇一会儿接着接；到头只说一次" {
    const a = testing.allocator();
    var sim = SimIo.init(a, .{});
    defer sim.deinit();
    sim.inject(.{ .op = .accept, .times = 3, .err = error.connection_reset });
    sim.inject(.{ .op = .accept, .times = 100, .err = error.system_resources });
    var told: u32 = 0;
    try sim.run(crowded, .{ sim.io(), a, &told });
    try #expect(told == 1 and sim.now().ns >= 1_000_000_000);
}

test "connect：按名字、按 IP 都连得上；没人听的、名字查不到的是错误，限时的到时间就回来" {
    try run(|fs| => {
        const l = try TcpListener.listen(fs, .localhost(0));
        const port = try l.port();
        for host in [_][]const u8{ "localhost", "127.0.0.1" } {
            var c = try connect(fs, host, port, .from_secs(5));
            c.close();
            c.close(); // 关两次没事
        }
        l.close(fs);
        // 没人听的用 1 号：刚关掉的那个端口可能马上又分给并排跑的别的测试
        if (connect(fs, "127.0.0.1", 1, .from_ms(300))) |_| return error.connected else |_| {}
        try #expect_error(error.timed_out, connect(fs, "localhost", port, .from_ns(0)));
        // 查名字也算在时限里：没查完就回来，那个线程自己收尾（机器忙的时候它可能抢先查完，那就给结果）
        const a = testing.allocator();
        if (lookup(fs, a, "localhost", port, .from_ns(1))) |xs| mem.free(a, xs)
        else |e| try #expect(e == error.timed_out);
        const got = try lookup(fs, a, "localhost", port, .from_secs(20));
        defer mem.free(a, got);
        try #expect(got.len != 0 and got[0].port == port);
    });
}

test "run：返回值、错误都原样出来" {
    try #expect(try run(|fs| => { try fs.sleep(.from_ms(1)); return 7 as u32; }) == 7);
    try #expect_error(error.oops, run(|_| => fail()));
}

test fn fail() !u32 {
    return error.oops;
}

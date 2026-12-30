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

自己定的：默认只听本机，给别的机器用写 .host = "0.0.0.0"；一直跑到出错。要停的、旁边还要干别的：在一个 Group 里跑它，取消那个 Group
（已经在事件循环里时 serve 就用那个循环）。监听是现成的用 serve_on。http.serve 搭在它上面。
*//

import std.core.mem;
import std.core.time;
import ..fs.{Io};
import ..index.{eprintln};
import ..net.{Address, Stream, TcpListener, TcpStream, connect, lookup, stream};
import .evented.{Evented, looping};
import .group.{Group};

/// 一个连进来的：读写用 read / write / reader() / writer()，conn.io 是它跑在哪个事件循环上，conn.s.remote() 是对面的地址
pub const Connection = Stream(TcpStream);

/// 起一个事件循环，在里头的协程里跑 f(fs)，跑完收掉，返回它的返回值（f 里起的协程要在它返回以前收完：defer g.deinit()）。
/// 已经在一个循环里了就用那个，不套一层
@also_called("block_on", "run_until_complete", "run_async", "start", "main_loop")
pub fn run(f: Fn(Io) !$T) !T {
    if (looping()) |fs| return f(fs);
    var ev = try Evented.init(mem.c_allocator(), .{});
    defer ev.deinit();
    return ev.run(f, .{ev.io()});
}

pub const ServeOptions = struct {
    host: []const u8 = "localhost", // 只有这台机器连得上（127.0.0.1 和 ::1 都听）；别的机器也要连的写 "0.0.0.0"
    port: u16 = 0, // 0 是系统挑一个空着的：on_listen 说是几号
    on_listen: ?Fn(u16) void = null,
    on_error: ?Fn(anyerror) void = null // handle 返回的错误（连接断了、取消了的不算）；不写就往标准错误记一行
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
    return serve_on(fs, a, l, opts, handle);
}

fn serve_beside(fs: Io, a: mem.Allocator, l: TcpListener, opts: ServeOptions, handle: Fn(*Connection) !void) void {
    defer l.close(fs);
    serve_on(fs, a, l, opts, handle) catch {};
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

/// 在现成的 Io 上、现成的监听上服务（opts 的 host、port、on_listen 不看），到取消或者出错；返回以前等开着的连接都退出
pub fn serve_on(
    fs: Io, a: mem.Allocator, listener: TcpListener, opts: ServeOptions, handle: Fn(*Connection) !void
) !void {
    var conns = Group.init(fs, a);
    defer conns.deinit();
    while (true) {
        const s = try listener.accept(fs);
        conns.spawn(one, .{ fs, s, opts.on_error, handle }) catch s.close(fs); // 起不了（内存不够）：这一个不接，别的照常
    }
}

fn one(fs: Io, sock: TcpStream, on_error: ?Fn(anyerror) void, handle: Fn(*Connection) !void) void {
    var conn = stream(sock, fs);
    defer conn.close(); // handle 自己先关了也行
    defer linger(&conn);
    handle(&conn) catch |e| {
        if (conn.failure != null or e in .{ error.canceled, error.connection_reset }) return; // 断了、取消了：不算出错
        if (on_error) |f| f(e) else eprintln($"connection: error.{e}");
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
        if (connect(fs, "127.0.0.1", port, .from_ms(300))) |_| return error.connected else |_| {}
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

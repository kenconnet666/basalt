// 网络（std.md 第 3.3 节）：同一段 TCP 回显的代码跑在阻塞版（一个连接一个线程）和事件版（一个连接一个协程，IOCP / io_uring）上；
// 端口给 0 让系统挑；对方关了读到 0；连没人听的端口是 error.connection_refused；地址的解析；DNS（io.lookup）；
// io.run_blocking 在另一个线程上跑阻塞的调用，事件版的循环照跑别的协程
// #tags: slow：睡 100 ms 时别的协程得跑起来（看时间），不进 CI
// #output: parse 127.0.0.1:8080 true | [::1]:443 true | bad false false false
// #output: blocking: 3 clients echoed 18 bytes | refused
// #output: blocking: localhost true | .invalid true | run_blocking 5, others ran true
// #output: blocking: udp ping from a | pong from b | truncated 4
// #output: blocking: local echoed 6 bytes | socket file gone true
// #output: evented: 3 clients echoed 18 bytes | refused
// #output: evented: localhost true | .invalid true | run_blocking 5, others ran true
// #output: evented: udp ping from a | pong from b | truncated 4
// #output: evented: local echoed 6 bytes | socket file gone true
import std.io;
import std.core.fmt;
import std.core.mem;
import std.thread;

fn serve_one(fs: io.Io, l: io.TcpListener) void {
    const c = l.accept(fs) catch return;
    finish: {
        var buf: [64]u8 = undefined;
        while (true) {
            const n = c.read(fs, &buf) catch break :finish;
            if (n == 0) break :finish; // 对方关了
            c.write_all(fs, buf[0..n]) catch break :finish;
        }
    }
    c.close(fs);
}

fn client(fs: io.Io, port: u16, msg: []const u8, total: *u32) void {
    const c = io.TcpStream.connect(fs, io.Address.localhost(port)) catch return;
    finish: {
        c.write_all(fs, msg) catch break :finish;
        var got: usize = 0;
        var buf: [64]u8 = undefined;
        while (got < msg.len) {
            const n = c.read(fs, buf[got..]) catch break :finish;
            if (n == 0) break;
            got += n;
        }
        if (buf[0..got] == msg) total.* += got as u32;
    }
    c.close(fs);
}

fn exercise(fs: io.Io, a: mem.Allocator, name: []const u8) anyerror!void {
    const l = io.TcpListener.listen(fs, io.Address.localhost(0)) catch |err| return err;
    const port = l.port() catch |err| { l.close(fs); return err; };
    var total: u32 = 0;
    {
        var g = io.Group.init(fs, a);
        for (0..3) |_| (g.spawn(serve_one, .{ fs, l }) catch |err| { l.close(fs); return err; });
        g.spawn(client, .{ fs, port, "hello!", &total }) catch |err| { l.close(fs); return err; };
        g.spawn(client, .{ fs, port, "basalt", &total }) catch |err| { l.close(fs); return err; };
        g.spawn(client, .{ fs, port, "echo..", &total }) catch |err| { l.close(fs); return err; };
        g.wait();
    }
    // 没人听的端口（刚才的监听关了以后再连）
    const l2 = io.TcpListener.listen(fs, io.Address.localhost(0)) catch |err| { l.close(fs); return err; };
    const dead = l2.port() catch |err| { l.close(fs); return err; };
    l2.close(fs);
    var refused = false;
    if (io.TcpStream.connect(fs, io.Address.localhost(dead))) |c| {
        c.close(fs);
    } else |e| {
        refused = e == error.connection_refused;
    }
    io.print($"{name}: 3 clients echoed {total} bytes | {if (refused) "refused" else "connected?"}\n");

    // DNS：localhost 解析到回环地址（端口填上）；.invalid 保证查不到
    const addrs = io.lookup(fs, a, "localhost", 7) catch |err| { l.close(fs); return err; };
    var loopback = addrs.len > 0;
    for (addrs) |x| loopback = loopback and x.port == 7 and ((!x.v6 and x.ip[0] == 127) or (x.v6 and x.ip[15] == 1));
    var missing = false;
    if (io.lookup(fs, a, "no-such-host.invalid", 80)) |xs| {
        mem.free(a, xs);
    } else |e| {
        missing = e == error.address_not_available;
    }
    // run_blocking：另一个线程上睡 100 ms 的时候，别的协程（线程）照跑
    var ticks: u32 = 0;
    var stop = false;
    var tg = io.Group.init(fs, a);
    tg.spawn(ticker, .{ fs, &ticks, &stop }) catch |err| { mem.free(a, addrs); l.close(fs); return err; };
    const sum = io.run_blocking(fs, slow_add, .{ 2 as u32, 3 as u32 });
    stop = true;
    tg.wait();
    io.print($"{name}: localhost {loopback} | .invalid {missing} | run_blocking {sum}, others ran {ticks > 0}\n");

    // UDP：a 发 ping 给 b，b 照发来的地址回 pong；缓冲小了只收前面那截
    const ua = io.UdpSocket.bind(fs, io.Address.localhost(0)) catch |err| { mem.free(a, addrs); l.close(fs); return err; };
    const ub = io.UdpSocket.bind(fs, io.Address.localhost(0)) catch |err| { ua.close(fs); mem.free(a, addrs); l.close(fs); return err; };
    const failed_with: ?anyerror = finish: {
        const pa = ua.port() catch |err| break :finish err;
        const pb = ub.port() catch |err| break :finish err;
        _ = ua.send_to(fs, "ping", io.Address.localhost(pb)) catch |err| break :finish err;
        var ubuf: [64]u8 = undefined;
        const d1 = ub.recv_from(fs, &ubuf) catch |err| break :finish err;
        const ping_ok = ubuf[0..d1.len] == "ping" and d1.from.port == pa;
        _ = ub.send_to(fs, "pong", d1.from) catch |err| break :finish err;
        const d2 = ua.recv_from(fs, &ubuf) catch |err| break :finish err;
        const pong_ok = ubuf[0..d2.len] == "pong" and d2.from.port == pb;
        _ = ua.send_to(fs, "0123456789", io.Address.localhost(pb)) catch |err| break :finish err;
        var small: [4]u8 = undefined;
        const d3 = ub.recv_from(fs, &small) catch |err| break :finish err;
        io.print($"{name}: udp ping from {if (ping_ok) "a" else "?"} | pong from {if (pong_ok) "b" else "?"} | truncated {d3.len}\n");

        // 本地套接字（AF_UNIX）：按路径监听、连上、回显；关掉时套接字文件删掉
        var pbuf: [64]u8 = undefined;
        const sock_path = fmt.buf_print(&pbuf, $"basalt-out/net_{name}.sock") catch |err| break :finish err;
        fs.make_dir("basalt-out") catch {};
        fs.delete(sock_path) catch {};
        const ll = io.LocalListener.listen(fs, sock_path) catch |err| break :finish err;
        var echoed: u32 = 0;
        {
            var g = io.Group.init(fs, a);
            g.spawn(serve_local, .{ fs, ll }) catch |err| break :finish err;
            g.spawn(local_client, .{ fs, sock_path, &echoed }) catch |err| break :finish err;
            g.wait();
        }
        ll.close(fs);
        var gone = false;
        if (fs.stat(sock_path)) |_| {} else |_| {
            gone = true;
        }
        io.print($"{name}: local echoed {echoed} bytes | socket file gone {gone}\n");
        break :finish null;
    };
    ub.close(fs);
    ua.close(fs);
    mem.free(a, addrs);
    l.close(fs);
    if (failed_with) |failure| return failure;
}

fn serve_local(fs: io.Io, l: io.LocalListener) void {
    const c = l.accept(fs) catch return;
    finish: {
        var buf: [64]u8 = undefined;
        while (true) {
            const n = c.read(fs, &buf) catch break :finish;
            if (n == 0) break :finish;
            c.write_all(fs, buf[0..n]) catch break :finish;
        }
    }
    c.close(fs);
}

fn local_client(fs: io.Io, path: []const u8, total: *u32) void {
    const c = io.LocalStream.connect(fs, path) catch return;
    finish: {
        c.write_all(fs, "local!") catch break :finish;
        var buf: [64]u8 = undefined;
        var got: usize = 0;
        while (got < 6) {
            const n = c.read(fs, buf[got..]) catch break :finish;
            if (n == 0) break;
            got += n;
        }
        if (buf[0..got] == "local!") total.* = got as u32;
    }
    c.close(fs);
}

fn slow_add(x: u32, y: u32) u32 {
    thread.sleep(.from_ms(100));
    return x + y;
}

fn ticker(fs: io.Io, ticks: *u32, stop: *bool) void {
    while (!#atomic_load(stop, .acquire)) {
        fs.sleep(.from_ms(1)) catch return;
        _ = #atomic_rmw(ticks, .add, 1, .relaxed);
    }
}

pub fn main() anyerror!void {
    const p1 = io.Address.parse("127.0.0.1:8080");
    const p2 = io.Address.parse("[::1]:443");
    io.print($"parse 127.0.0.1:8080 {p1 != null and p1.?.port == 8080 and p1.?.ip[3] == 1} | [::1]:443 {p2 != null and p2.?.v6 and p2.?.ip[15] == 1}");
    io.print($" | bad {io.Address.parse("1.2.3:80") != null} {io.Address.parse("1.2.3.4:99999") != null} {io.Address.parse("[::1]") != null}\n");

    const a = mem.c_allocator();
    exercise(io.blocking(), a, "blocking") catch |err| return err;
    var ev = io.Evented.init(a, .{}) catch |err| return err;
    ev.run(exercise, .{ ev.io(), a, "evented" }) catch |err| { ev.deinit(); return err; };
    ev.deinit();
}

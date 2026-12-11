// 网络（std.md 第 3.3 节）：同一段 TCP 回显的代码跑在阻塞版（一个连接一个线程）和事件版（一个连接一个协程，IOCP / io_uring）上；
// 端口给 0 让系统挑；对方关了读到 0；连没人听的端口是 error.connection_refused；地址的解析；DNS（io.lookup）；
// io.run_blocking 在另一个线程上跑阻塞的调用，事件版的循环照跑别的协程
// #output: parse 127.0.0.1:8080 true | [::1]:443 true | bad false false false
// #output: blocking: 3 clients echoed 18 bytes | refused
// #output: blocking: localhost true | .invalid true | run_blocking 5, others ran true
// #output: evented: 3 clients echoed 18 bytes | refused
// #output: evented: localhost true | .invalid true | run_blocking 5, others ran true
import std.io;
import std.mem;
import std.thread;

fn serve_one(fs: io.Io, l: io.TcpListener) void {
    const c = l.accept(fs) catch return;
    defer c.close(fs);
    var buf: [64]u8 = undefined;
    while (true) {
        const n = c.read(fs, &buf) catch return;
        if (n == 0) return; // 对方关了
        c.write_all(fs, buf[0..n]) catch return;
    }
}

fn client(fs: io.Io, port: u16, msg: []const u8, total: *u32) void {
    const c = io.TcpStream.connect(fs, io.Address.localhost(port)) catch return;
    defer c.close(fs);
    c.write_all(fs, msg) catch return;
    var got: usize = 0;
    var buf: [64]u8 = undefined;
    while (got < msg.len) {
        const n = c.read(fs, buf[got..]) catch return;
        if (n == 0) break;
        got += n;
    }
    if (mem.eql(buf[0..got], msg)) total.* += got as u32;
}

fn exercise(fs: io.Io, a: mem.Allocator, name: []const u8) !void {
    const l = try io.TcpListener.listen(fs, io.Address.localhost(0));
    defer l.close(fs);
    const port = try l.port();
    var total: u32 = 0;
    {
        var g = io.Group.init(fs, a);
        for (0..3) |_| try g.spawn(serve_one, .{ fs, l });
        try g.spawn(client, .{ fs, port, "hello!", &total });
        try g.spawn(client, .{ fs, port, "basalt", &total });
        try g.spawn(client, .{ fs, port, "echo..", &total });
        g.wait();
    }
    // 没人听的端口（刚才的监听关了以后再连）
    const l2 = try io.TcpListener.listen(fs, io.Address.localhost(0));
    const dead = try l2.port();
    l2.close(fs);
    var refused = false;
    if (io.TcpStream.connect(fs, io.Address.localhost(dead))) |c| {
        c.close(fs);
    } else |e| {
        refused = e == error.connection_refused;
    }
    io.print($"{name}: 3 clients echoed {total} bytes | {if (refused) "refused" else "connected?"}\n");

    // DNS：localhost 解析到回环地址（端口填上）；.invalid 保证查不到
    const addrs = try io.lookup(fs, a, "localhost", 7);
    defer mem.free(a, addrs);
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
    try tg.spawn(ticker, .{ fs, &ticks, &stop });
    const sum = io.run_blocking(fs, slow_add, .{ 2 as u32, 3 as u32 });
    stop = true;
    tg.wait();
    io.print($"{name}: localhost {loopback} | .invalid {missing} | run_blocking {sum}, others ran {ticks > 0}\n");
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

pub fn main() !void {
    const p1 = io.Address.parse("127.0.0.1:8080");
    const p2 = io.Address.parse("[::1]:443");
    io.print($"parse 127.0.0.1:8080 {p1 != null and p1.?.port == 8080 and p1.?.ip[3] == 1} | [::1]:443 {p2 != null and p2.?.v6 and p2.?.ip[15] == 1}");
    io.print($" | bad {io.Address.parse("1.2.3:80") != null} {io.Address.parse("1.2.3.4:99999") != null} {io.Address.parse("[::1]") != null}\n");

    const a = mem.c_allocator();
    try exercise(io.blocking(), a, "blocking");
    var ev = try io.Evented.init(a, .{});
    defer ev.deinit();
    try ev.run(exercise, .{ ev.io(), a, "evented" });
}

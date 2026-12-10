// 网络（std.md 第 3.3 节）：同一段 TCP 回显的代码跑在阻塞版（一个连接一个线程）和事件版（一个连接一个协程，IOCP / io_uring）上；
// 端口给 0 让系统挑；对方关了读到 0；连没人听的端口是 error.connection_refused；地址的解析
// #output: parse 127.0.0.1:8080 true | [::1]:443 true | bad false false false
// #output: blocking: 3 clients echoed 18 bytes | refused
// #output: evented: 3 clients echoed 18 bytes | refused
import std.io;
import std.mem;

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

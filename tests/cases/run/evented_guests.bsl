// #output: 3 hellos, kept ticking
// #output: udp: ping
// #not: wasm32（没有套接字）
// 事件循环里用别处（io.blocking()）建好的套接字：监听、连接、UDP 都不堵住循环（Windows 上以前 accept 就地等，整个循环停住）
import std.core.mem;
import std.io;
import std.thread;

fn talk(fs: io.Io, s: io.TcpStream, said: *u32) void {
    defer s.close(fs);
    var buf: [16]u8 = undefined;
    const n = s.read(fs, &buf) catch return;
    if (buf[0..n] == "hello") said.* += 1;
    s.write_all(fs, "bye") catch {};
}

fn clock(fs: io.Io, ticks: *u32) void {
    while (true) {
        fs.sleep(.from_ms(5)) catch return;
        ticks.* += 1;
    }
}

fn serve(fs: io.Io, a: mem.Allocator, l: io.TcpListener, u: io.UdpSocket) !void {
    var ticks: u32 = 0;
    var said: u32 = 0;
    var g = io.Group.init(fs, a);
    defer g.deinit();
    try g.spawn(clock, .{ fs, &ticks });
    // 第一个是循环接的，后面的是别的线程接好交进来的
    const first = try l.accept(fs);
    talk(fs, first, &said);
    const before = ticks;
    for _ in [0..2) { talk(fs, try l.accept(io.blocking()), &said); }
    var buf: [16]u8 = undefined;
    const d = try u.recv_from(fs, &buf);
    const ticking = before > 0;
    g.cancel();
    io.println($"{said} hellos, {if (ticking) "kept ticking" else "stood still"}");
    io.println($"udp: {buf[0..d.len]}");
}

fn callers(to: io.Address, udp: io.Address) !void {
    const fs = io.blocking();
    for _ in [0..3) {
        thread.sleep(.from_ms(60)); // 让那边等着
        const s = try io.TcpStream.connect(fs, to);
        defer s.close(fs);
        try s.write_all(fs, "hello");
        var buf: [16]u8 = undefined;
        _ = try s.read(fs, &buf);
    }
    thread.sleep(.from_ms(30));
    const u = try io.UdpSocket.bind(fs, .localhost(0));
    defer u.close(fs);
    _ = try u.send_to(fs, "ping", udp);
}

pub fn main() !void {
    const a = mem.c_allocator();
    const fs = io.blocking();
    const l = try io.TcpListener.listen(fs, .localhost(0));
    defer l.close(fs);
    const u = try io.UdpSocket.bind(fs, .localhost(0));
    defer u.close(fs);
    var t = try thread.spawn(a, .{}, callers, .{ .localhost(try l.port()), .localhost(try u.port()) }); errdefer t.deinit();
    var ev = try io.Evented.init(a, .{});
    defer ev.deinit();
    try ev.run(serve, .{ ev.io(), a, l, u });
    try t.join();
}

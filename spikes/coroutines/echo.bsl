// 32 对同时连接的客户端和服务端，每个连接收发 128 次。逐次核对回显。
import std.core.mem;
import std.core.time;
import std.io;

const payload = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

const Job = struct { fs: io.Io, l: io.TcpListener, port: u16, done: u32 = 0 };

fn client_fiber(j: *Job) void {
    const fs = j.fs;
    const c = io.TcpStream.connect(fs, io.Address.localhost(j.port)) catch unreachable;
    var b: [64]u8 = undefined;
    for _ in [0..128) {
        c.write_all(fs, payload) catch unreachable;
        var pos: usize = 0;
        while (pos < b.len) {
            const n = c.read(fs, b[pos..]) catch unreachable;
            if (n == 0) unreachable;
            pos += n;
        }
        if (b[0..] != payload) unreachable;
        j.done += 1;
    }
    c.close(fs);
}

fn server_fiber(j: *Job) void {
    const fs = j.fs;
    const c = j.l.accept(fs) catch unreachable;
    var b: [64]u8 = undefined;
    for _ in [0..128) {
        var pos: usize = 0;
        while (pos < b.len) {
            const n = c.read(fs, b[pos..]) catch unreachable;
            if (n == 0) unreachable;
            pos += n;
        }
        c.write_all(fs, b[0..]) catch unreachable;
    }
    c.close(fs);
}

fn test_batch(fs: io.Io) u64 {
    const l = io.TcpListener.listen(fs, io.Address.localhost(0)) catch unreachable;
    var j = Job{ .fs, .l, .port = l.port() catch unreachable };
    var g = io.Group.init(fs, mem.c_allocator());
    const start = time.Instant.now();
    for _ in [0..32) {
        g.spawn(server_fiber, .{&j}) catch unreachable;
        g.spawn(client_fiber, .{&j}) catch unreachable;
    }
    g.wait();
    const elapsed = start.elapsed().ns;
    if (j.done != 4096) unreachable;
    l.close(fs);
    return elapsed;
}

fn run(fs: io.Io) void {
    for i in [0..12) { io.println($"tcp {i} {test_batch(fs)}"); }
}

pub fn main() void {
    var ev = io.Evented.init(mem.c_allocator(), .{}) catch unreachable;
    ev.run(run, .{ev.io()});
    ev.deinit();
}

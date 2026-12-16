// 32 对同时连接的客户端和服务端，每个连接收发 128 次。逐次核对回显。
import std.core.co;
import std.core.mem;
import std.core.time;
import std.io;

const payload = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

const Job = struct { fs: io.Io, l: io.TcpListener, port: u16, done: u32 = 0 };

async fn client_task(j: *Job) co.Task(void) {
    const fs = j.fs;
    const c = await io.TcpStream.connect_op(fs, io.Address.localhost(j.port)) catch unreachable;
    var b: [64]u8 = undefined;
    for _ in [0..128) {
        await c.write_all_op(fs, payload) catch unreachable;
        var pos: usize = 0;
        while (pos < b.len) {
            const n = await c.read_op(fs, b[pos..]) catch unreachable;
            if (n == 0) unreachable;
            pos += n;
        }
        if (b[0..] != payload) unreachable;
        j.done += 1;
    }
    c.close(fs);
}

async fn server_task(j: *Job) co.Task(void) {
    const fs = j.fs;
    const c = await j.l.accept_op(fs) catch unreachable;
    var b: [64]u8 = undefined;
    for _ in [0..128) {
        var pos: usize = 0;
        while (pos < b.len) {
            const n = await c.read_op(fs, b[pos..]) catch unreachable;
            if (n == 0) unreachable;
            pos += n;
        }
        await c.write_all_op(fs, b[0..]) catch unreachable;
    }
    c.close(fs);
}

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

fn test_batch(fs: io.Io, stack: bool) u64 {
    const l = io.TcpListener.listen(fs, io.Address.localhost(0)) catch unreachable;
    var j = Job{ .fs, .l, .port = l.port() catch unreachable };
    var g = io.Group.init(fs, mem.c_allocator());
    const start = time.Instant.now();
    for _ in [0..32) {
        if (stack) {
            g.spawn(server_fiber, .{&j}) catch unreachable;
            g.spawn(client_fiber, .{&j}) catch unreachable;
        } else {
            g.spawn(server_task, .{&j}) catch unreachable;
            g.spawn(client_task, .{&j}) catch unreachable;
        }
    }
    g.wait();
    const elapsed = start.elapsed().ns;
    if (j.done != 4096) unreachable;
    l.close(fs);
    return elapsed;
}

fn run(fs: io.Io) void {
    for i in [0..12) {
        const first = i % 2 == 0;
        const x = test_batch(fs, first);
        const y = test_batch(fs, !first);
        io.println($"tcp {i} {if (first) y else x} {if (first) x else y}");
    }
}

pub fn main() void {
    var ev = io.Evented.init(mem.c_allocator(), .{}) catch unreachable;
    ev.run(run, .{ev.io()});
    ev.deinit();
}

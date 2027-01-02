// 限时的收（TcpStream.read_within）：对面不发时到点报 timed_out，连接照常能用、后来发的收得到；先来了的马上返回、不等到点；
// 对面关了读到 0。阻塞版（poll）、事件版（到点撤掉那次收）一样
// #not: wasm32（沙盒里没有能监听的套接字）
// #output: blocking: timed_out | hello | closed
// #output: evented: timed_out | hello | closed | 200 reads
import std.io;
import std.core.mem;

@allow(.deinit) fn exercise(fs: io.Io, many: bool) !void {
    const l = try io.TcpListener.listen(fs, io.Address.localhost(0));
    defer l.close(fs);
    const c = try io.TcpStream.connect(fs, io.Address.localhost(try l.port()));
    defer c.close(fs);
    const s = try l.accept(fs);
    var buf: [16]u8 = undefined;
    if (c.read_within(fs, &buf, .from_ms(20))) |_| io.print("data?") else |e| io.print(if (e == error.timed_out) "timed_out" else "other error");
    try s.write_all(fs, "hello");
    const n = try c.read_within(fs, &buf, .from_secs(60)); // 已经来了：不等 60 秒
    io.print($" | {buf[0..n]}");
    if (many) { // 一次次限时地收：先收到了的计时器作废，不影响后面的
        for _ in [0..200) {
            try s.write_all(fs, "x");
            _ = try c.read_within(fs, &buf, .from_secs(60));
        }
    }
    s.close(fs);
    const end = try c.read_within(fs, &buf, .from_secs(60));
    io.print(if (end == 0) " | closed" else " | more?");
    if (many) io.print(" | 200 reads");
    io.println("");
}

pub fn main() !void {
    io.print("blocking: ");
    try exercise(io.blocking(), false);
    var ev = try io.Evented.init(mem.c_allocator(), .{});
    defer ev.deinit();
    io.print("evented: ");
    try ev.run(exercise, .{ ev.io(), true });
}

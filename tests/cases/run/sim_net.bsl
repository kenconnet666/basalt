// 确定性模拟的网络（std.md 第 3.3 节，io.SimIo）：TCP、UDP、本地套接字都在内存里，时间是虚拟的；机器有名字、地址、磁盘，
// 能断线、停电、重启；HTTP 的客户端和服务端照原样跑在上面。同一个种子每次一样
// #test
// #not: wasm32（模拟的 Io 要切栈，wasm 没有）
// #output: 9 passed, 0 failed
import std.http;
import std.io;
import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.core.testing;
import std.core.time;

fn ms(since: time.Instant) u64 {
    return since.elapsed().ns / 1_000_000;
}

fn echo(fs: io.Io, l: io.TcpListener) void {
    echo_all(fs, l) catch {}; // 取消了
}

fn echo_all(fs: io.Io, l: io.TcpListener) !void {
    while (true) {
        const s = try l.accept(fs);
        defer s.close(fs);
        var buf: [16]u8 = undefined;
        while (true) {
            const n = try s.read(fs, &buf);
            if (n == 0) break;
            try s.write_all(fs, buf[0..n]);
        }
    }
}

fn talk(fs: io.Io, a: mem.Allocator) !void {
    const l = try io.TcpListener.listen(fs, io.Address.localhost(0));
    defer l.close(fs);
    var g = io.Group.init(fs, a);
    try g.spawn(echo, .{ fs, l });
    defer {
        g.cancel();
        g.wait();
    }
    const start = time.Instant.now();
    const s = try io.TcpStream.connect(fs, io.Address.localhost(try l.port()));
    defer s.close(fs);
    try #expect(ms(start) == 2); // 一去一回
    try #expect((try s.remote()).port == try l.port() and (try s.local()).ip[0] == 127);
    const said = "a longer line than the buffer on the other side";
    try s.write_all(fs, said);
    s.finish_writing();
    var back = List(u8).init(a);
    defer back.deinit();
    var buf: [100]u8 = undefined;
    while (true) {
        const n = try s.read(fs, &buf);
        if (n == 0) break;
        back.append_slice(buf[0..n]);
    }
    try #expect(back.items == said and ms(start) == 4);
}

test "TCP：连、收、发、只关一头；种子不是 0 时收发会切开" {
    const a = testing.allocator();
    for seed in [0 as u64 .. 20) {
        var sim = io.SimIo.init(a, .{ .seed });
        defer sim.deinit();
        try sim.run(talk, .{ sim.io(), a });
    }
}

@allow(.deinit) fn limits(fs: io.Io) !void {
    const l = try io.TcpListener.listen(fs, io.Address.localhost(80));
    try #expect_error(error.address_in_use, io.TcpListener.listen(fs, io.Address.localhost(80)));
    const start = time.Instant.now();
    const s = try io.TcpStream.connect_within(fs, io.Address.localhost(80), .from_secs(5));
    defer s.close(fs);
    const t = try l.accept(fs);
    var buf: [8]u8 = undefined;
    try #expect_error(error.timed_out, s.read_within(fs, &buf, .from_secs(30)));
    try #expect(ms(start) == 30002);
    // 对面不收：发到 64 KiB 就等
    var sent: usize = 0;
    const chunk = #splat([4096]u8, 1);
    var why: ?anyerror = null;
    while (why == null) { if (s.write_within(fs, &chunk, .from_ms(500))) |n| { sent += n; } else |e| { why = e; } }
    try #expect(why == error.timed_out and sent == 65536 and ms(start) == 30502);
    // 没读完就关：对面读到的是断了
    t.close(fs);
    try #expect_error(error.connection_reset, s.read(fs, &buf));
    try #expect_error(error.connection_reset, s.write(fs, "x"));
    l.close(fs);
    try #expect_error(error.connection_refused, io.TcpStream.connect(fs, io.Address.localhost(80)));
}

test "限时、发满了、断了、没人听：错误和真的一样，时间是虚拟的" {
    var sim = io.SimIo.init(testing.allocator(), .{});
    defer sim.deinit();
    try sim.run(limits, .{sim.io()});
}

fn letters(fs: io.Io, out: *List(u8)) !void {
    const x = try io.UdpSocket.bind(fs, io.Address.localhost(0));
    defer x.close(fs);
    const y = try io.UdpSocket.bind(fs, io.Address.localhost(0));
    defer y.close(fs);
    for i in [0 as u8 .. 26) { _ = try x.send_to(fs, &.{'a' + i}, io.Address.localhost(try y.port())); }
    try fs.sleep(.from_ms(100));
    _ = try x.send_to(fs, ".", io.Address.localhost(try y.port()));
    var buf: [8]u8 = undefined;
    while (true) {
        const d = try y.recv_from(fs, &buf);
        try #expect(d.len == 1 and d.from.port == try x.port());
        out.push(buf[0]);
        if (buf[0] == '.') return;
    }
}

test "UDP：会丢、会晚发先到，同一个种子每次一样" {
    const a = testing.allocator();
    var lines: [2]List(u8) = .{ List(u8).init(a), List(u8).init(a) };
    defer { for *l in &lines { l.deinit(); } }
    for *l in &lines {
        var sim = io.SimIo.init(a, .{ .seed = 3, .jitter = .from_ms(20), .loss = 0.3 });
        defer sim.deinit();
        sim.net.loss = 0.3;
        sim.run(letters, .{ sim.io(), l }) catch |e| return e;
    }
    try #expect(lines[0].items == lines[1].items);
    try #expect(lines[0].items.len > 10 and lines[0].items.len < 25);
    try #expect(!lines[0].items[0..lines[0].items.len - 1].is_sorted());
}

@allow(.deinit) fn local(fs: io.Io) !void {
    const l = try io.LocalListener.listen(fs, "run.sock");
    try #expect_error(error.address_in_use, io.LocalListener.listen(fs, "run.sock"));
    const s = try io.LocalStream.connect(fs, "./run.sock");
    const t = try l.accept(fs);
    try s.write_all(fs, "hi");
    s.close(fs);
    var buf: [8]u8 = undefined;
    try #expect(try t.read(fs, &buf) == 2 and try t.read(fs, &buf) == 0);
    t.close(fs);
    l.close(fs);
    try #expect_error(error.not_found, fs.stat("run.sock"));
    try #expect_error(error.connection_refused, io.LocalStream.connect(fs, "run.sock"));
}

test "本地套接字：占一个文件，关了就没了" {
    var sim = io.SimIo.init(testing.allocator(), .{});
    defer sim.deinit();
    try sim.run(local, .{sim.io()});
}

// ---------------------------------------------------------------- 几台机器

// 记数的服务：每加一次落盘再回答
fn counter(fs: io.Io, a: mem.Allocator) void {
    count(fs, a) catch {};
}

fn count(fs: io.Io, a: mem.Allocator) !void {
    var n: u32 = 0;
    if (io.read_file(fs, a, "count")) |s| {
        defer mem.free(a, s);
        n = try fmt.parse_int(u32, s, 10);
    } else |_| {}
    const l = try io.TcpListener.listen(fs, io.Address.parse("0.0.0.0:7000").!);
    defer l.close(fs);
    while (true) {
        const s = try l.accept(fs);
        defer s.close(fs);
        var buf: [1]u8 = undefined;
        while ((s.read(fs, &buf) catch 0) == 1) {
            n += 1;
            const text = fmt.alloc_print(a, $"{n}");
            defer mem.free(a, text);
            const f = try fs.create("count");
            defer f.close(fs);
            try f.write_all(fs, text);
            if (buf[0] == '+') try f.sync(fs); // '-' 的不落盘
            s.write_all(fs, &.{n as u8}) catch break;
        }
    }
}

@allow(.deinit) fn cluster(sim: *io.SimIo, a: mem.Allocator) !void {
    const db = sim.host("db");
    const web = sim.host("web");
    try #expect(db.address(80) == io.Address.ip4(10, 0, 0, 1, 80) and web.address(0) == io.Address.ip4(10, 0, 0, 2, 0));
    var g = io.Group.init(sim.io(), a);
    defer {
        g.cancel();
        g.wait();
    }
    try g.spawn(counter, .{ db.io(), a });
    const fs = web.io();
    try fs.sleep(.from_ms(1));
    const to = (try io.lookup(fs, a, "db", 7000));
    defer mem.free(a, to);
    var buf: [4]u8 = undefined;
    const s = try io.TcpStream.connect(fs, to[0]);
    try #expect(try s.remote() == db.address(7000) and (try s.local()).ip[3] == 2);
    try s.write_all(fs, "+");
    try #expect(try s.read(fs, &buf) == 1 and buf[0] == 1);
    // 线断了：话到不了，限时的到时间；接上以后接着来
    sim.cut(db, web);
    try s.write_all(fs, "+");
    try #expect_error(error.timed_out, s.read_within(fs, &buf, .from_secs(10)));
    try #expect_error(error.timed_out, io.TcpStream.connect_within(fs, to[0], .from_secs(3)));
    sim.heal(db, web);
    try #expect(try s.read(fs, &buf) == 1 and buf[0] == 2);
    // 停电：没落盘的没了；连着的不知道，等它开机以后再发才知道
    try s.write_all(fs, "-");
    try #expect(try s.read(fs, &buf) == 1 and buf[0] == 3);
    db.crash();
    try #expect_error(error.timed_out, s.read_within(fs, &buf, .from_secs(60)));
    const again = db.restart();
    const left = again.file_data("count").![0] - '0'; // 没落盘的那次：种子是 0 时没了，别的种子可能写上了
    try #expect(left == 2 or (sim.seed != 0 and left == 3));
    try g.spawn(counter, .{ again.io(), a });
    try s.write_all(fs, "+");
    try #expect_error(error.connection_reset, s.read(fs, &buf));
    s.close(fs);
    const t = try io.TcpStream.connect(fs, to[0]);
    defer t.close(fs);
    try t.write_all(fs, "-");
    try #expect(try t.read(fs, &buf) == 1 and buf[0] == left + 1);
    // 进程死了：系统关了它的连接，马上知道；写了的都在
    again.kill();
    try #expect(try t.read(fs, &buf) == 0);
    try #expect(again.file_data("count").![0] == '0' + left + 1);
    try #expect_error(error.connection_refused, io.TcpStream.connect(fs, to[0]));
    try #expect_error(error.canceled, again.io().stat("count"));
}

test "几台机器：名字、断线、停电、重启、进程死了" {
    const a = testing.allocator();
    for seed in [0 as u64 .. 10) {
        var sim = io.SimIo.init(a, .{ .seed });
        defer sim.deinit();
        try sim.run(cluster, .{ &sim, a });
    }
}

fn disks(sim: *io.SimIo) !void {
    const x = sim.host("x");
    const y = sim.host("y");
    x.put_file("etc/name", "x");
    try io.write_file(y.io(), "/etc-of-y", "y");
    try #expect_error(error.not_found, y.io().stat("etc/name"));
    try #expect(sim.file_data("/hosts/y/etc-of-y").! == "y" and y.file_data("../../x/etc/name") == null);
    try #expect_error(error.address_not_available, io.TcpListener.listen(x.io(), y.address(80)));
    // 只听 localhost 的，别的机器连不上
    const l = try io.TcpListener.listen(y.io(), io.Address.localhost(80));
    defer l.close(y.io());
    try #expect_error(error.connection_refused, io.TcpStream.connect(x.io(), y.address(80)));
    x.unplug();
    const start = time.Instant.now();
    try #expect_error(error.timed_out, io.TcpStream.connect(x.io(), y.address(80)));
    try #expect(start.elapsed().secs() >= 20.0);
    x.plug();
    const s = try io.TcpStream.connect(y.io(), io.Address.localhost(80));
    s.close(y.io());
}

test "机器各有各的磁盘和 localhost" {
    var sim = io.SimIo.init(testing.allocator(), .{});
    defer sim.deinit();
    try sim.run(disks, .{&sim});
}

// ---------------------------------------------------------------- HTTP 照原样跑

fn answer(req: *http.Request) !void {
    if (req.path() == "/slow") try req.fs.sleep(.from_secs(90));
    return req.respond_text(200, fmt.alloc_print(req.arena, $"hello {req.path()} from {req.remote().!.ip[3]}"));
}

fn site(fs: io.Io, a: mem.Allocator, l: io.TcpListener) void {
    http.serve_on(fs, a, l, .{}, answer) catch {};
}

fn browse(sim: *io.SimIo, a: mem.Allocator) !void {
    const web = sim.host("web.test");
    const me = sim.host("me");
    var g = io.Group.init(sim.io(), a);
    defer {
        g.cancel();
        g.wait();
    }
    try g.spawn(site, .{ web.io(), a, try io.TcpListener.listen(web.io(), io.Address.parse("0.0.0.0:80").!) });
    var c = http.Client{ .io = me.io(), .a = a };
    const r = try c.fetch("http://web.test/a", .{});
    defer r.deinit();
    const text = try r.read_all(a, 100);
    defer mem.free(a, text);
    try #expect(r.head.status == 200 and text == "hello /a from 2");
    const start = time.Instant.now();
    try #expect_error(error.timed_out, c.fetch("http://web.test/slow", .{ .timeout = .from_secs(30) }));
    try #expect(start.elapsed().secs() == 30.0);
}

test "HTTP 的客户端和服务端在模拟里：主机名、超时" {
    const a = testing.allocator();
    for seed in [0 as u64 .. 10) {
        var sim = io.SimIo.init(a, .{ .seed, .jitter = .from_ms(30) });
        defer sim.deinit();
        try sim.run(browse, .{ &sim, a });
    }
}

fn unlucky(fs: io.Io) !void {
    const l = try io.TcpListener.listen(fs, io.Address.localhost(80));
    defer l.close(fs);
    try #expect_error(error.network_unreachable, io.TcpStream.connect(fs, io.Address.localhost(80)));
    const s = try io.TcpStream.connect(fs, io.Address.localhost(80));
    s.close(fs);
}

test "注入的故障也管套接字" {
    var sim = io.SimIo.init(testing.allocator(), .{});
    defer sim.deinit();
    sim.inject(.{ .op = .connect, .path = "127.0.0.1:80", .err = error.network_unreachable });
    try sim.run(unlucky, .{sim.io()});
}

fn canceled(fs: io.Io, a: mem.Allocator) !void {
    const l = try io.TcpListener.listen(fs, io.Address.localhost(80));
    defer l.close(fs);
    try half(fs, l);
    const start = time.Instant.now();
    try #expect_error(error.timed_out, io.with_timeout(fs, a, .from_ms(250), echo_all, .{ fs, l }));
    try #expect(ms(start) == 250);
    try #expect(try io.with_timeout(fs, a, .from_secs(9), twice, .{ fs, 21 as u32 }) == 42 and ms(start) == 1250);
    try #expect_error(error.bad, io.with_timeout(fs, a, .from_secs(9), twice, .{ fs, 0 as u32 }));
}

fn half(fs: io.Io, l: io.TcpListener) !void {
    // 对面接了、这边等不及取消了：接到的那条读到的是结束，不是一直等
    try #expect_error(error.timed_out, io.TcpStream.connect_within(fs, io.Address.localhost(80), .from_us(1500)));
    const s = try l.accept(fs);
    defer s.close(fs);
    var buf: [1]u8 = undefined;
    try #expect(try s.read(fs, &buf) == 0);
}

fn twice(fs: io.Io, n: u32) !u32 {
    try fs.sleep(.from_secs(1));
    return if (n == 0) error.bad else n * 2;
}

test "限时跑：等着连进来的到时间取消，做完了的给结果、给它的错" {
    const a = testing.allocator();
    var sim = io.SimIo.init(a, .{});
    defer sim.deinit();
    try sim.run(canceled, .{ sim.io(), a });
}

// 一个协程（线程）正等在一样东西上，另一个把它关了：等的那个马上带着 error.closed 回来。“别处把监听关掉来停服务”是很常见的写法，
// 以前 Windows 上行，Linux 上（io_uring、阻塞的线程）永远不醒：环里的操作自己攥着那个文件，关句柄不会完成它（2027-01-02）
// #not: wasm32
// #test
// #output: ok   事件循环：等连进来、等对面的话、限着时等、等它收、等数据报、等管道
// #output: ok   事件循环：关掉以后那个号给了新开的，也不会收错
// #output: ok   阻塞的线程：等的那个回得来
// #output: ok   阻塞的线程：刚要等、那头正关到一半，说的也是 closed
// #output: 4 passed, 0 failed
import builtin;
import std.core.mem;
import std.core.testing;
import std.core.random;
import std.core.time;
import std.io;
import std.io.process;
import std.thread;

// 起 wait，歇一会儿叫 shut；给 wait 带回来的错误（好好回来的是 null）
fn ended(fs: io.Io, wait: Fn() !void, shut: Fn() void) !?anyerror {
    var g = io.Group.init(fs, testing.allocator());
    defer g.deinit();
    var done: io.Event = .{};
    var why: ?anyerror = null;
    try g.spawn(|| => {
        wait() catch |e| { why = e; };
        done.set(fs);
    });
    try fs.sleep(.from_ms(30));
    if (done.is_set()) return error.came_back_early;
    shut();
    if (!try done.wait_timeout(fs, .from_secs(20))) #panic("still waiting on something closed");
    return why;
}

const Pair = struct {
    fs: io.Io,
    l: io.TcpListener,
    near: io.TcpStream,
    far: io.TcpStream,

    fn open(fs: io.Io) !Pair {
        const l = try io.TcpListener.listen(fs, .localhost(0));
        errdefer l.close(fs);
        const near = try io.TcpStream.connect(fs, .localhost(try l.port()));
        errdefer near.close(fs);
        return .{ .fs, .l, .near, .far = try l.accept(fs) };
    }

    fn deinit(self: *Pair) void { // near 是试的时候关的
        self.far.close(self.fs);
        self.l.close(self.fs);
    }
};

test "事件循环：等连进来、等对面的话、限着时等、等它收、等数据报、等管道" {
    try io.run(|fs| => {
        const l = try io.TcpListener.listen(fs, .localhost(0));
        try #expect(try ended(fs, || => { (try l.accept(fs)).close(fs); }, || => l.close(fs)) == error.closed);
        var buf: [16]u8 = undefined;
        var p = try Pair.open(fs);
        defer p.deinit();
        try #expect(try ended(fs, || => { _ = try p.near.read(fs, &buf); }, || => p.near.close(fs)) == error.closed);
        var q = try Pair.open(fs);
        defer q.deinit();
        try #expect(try ended(
            fs, || => { _ = try q.near.read_within(fs, &buf, .from_secs(60)); }, || => q.near.close(fs)
        ) == error.closed);
        var r = try Pair.open(fs);
        defer r.deinit();
        const big = mem.alloc(testing.allocator(), u8, 1 << 20);
        defer mem.free(testing.allocator(), big);
        big.fill(1);
        const sent = try ended(fs, || => { while (true) try r.near.write_all(fs, big); }, || => r.near.close(fs));
        try #expect(sent == error.closed);
        const u = try io.UdpSocket.bind(fs, .localhost(0));
        try #expect(try ended(fs, || => { _ = try u.recv_from(fs, &buf); }, || => u.close(fs)) == error.closed);
        if (comptime builtin.os == .windows) { // 管道：起一个什么也不说的
            var child = try process.spawn(fs, .{ ..process.shell("ping -n 30 127.0.0.1 > nul"), .stdout = .pipe });
            const out = child.stdout.!;
            try #expect(try ended(fs, || => { _ = try out.read(fs, &buf); }, || => out.close(fs)) == error.closed);
            child.kill(fs);
            _ = child.wait(fs);
        }
    });
}

test "事件循环：关掉以后那个号给了新开的，也不会收错" {
    try io.run(|fs| => {
        for _ in [0..40) {
            var old = try Pair.open(fs);
            defer old.deinit();
            var got: [8]u8 = #zero([8]u8);
            var why: ?anyerror = null;
            var g = io.Group.init(fs, testing.allocator());
            defer g.deinit();
            try g.spawn(|| => { _ = old.near.read(fs, &got) catch |e| { why = e; }; });
            try fs.sleep(.from_ms(0));
            old.near.close(fs);
            var new = try Pair.open(fs); // 多半拿到同一个号
            defer new.deinit();
            defer new.near.close(fs);
            try new.far.write_all(fs, "new");
            var buf: [8]u8 = undefined;
            const n = try new.near.read(fs, &buf);
            g.wait();
            try #expect(buf[0..n] == "new" and why == error.closed and got[0] == 0);
        }
    });
}

test "阻塞的线程：等的那个回得来" {
    const fs = io.blocking();
    const l = try io.TcpListener.listen(fs, .localhost(0));
    try #expect(try ended(fs, || => { (try l.accept(fs)).close(fs); }, || => l.close(fs)) == error.closed);
    var buf: [16]u8 = undefined;
    var p = try Pair.open(fs);
    defer p.deinit();
    _ = try ended(fs, || => { _ = try p.near.read(fs, &buf); }, || => p.near.close(fs)); // 说法各系统不一样：读完了、断了
}

// 另一个线程刚叫 wait、这边隔零到几十微秒就 shut：打在“正要睡下去、套接字关到一半”那一瞬。给 wait 的说法（好好回来的是 null）
fn raced(wait: Fn() !void, shut: Fn() void, spin_ns: u64) !?anyerror {
    var going: u32 = 0;
    var why: ?anyerror = null;
    var t = try thread.spawn(testing.allocator(), .{}, || => {
        #atomic_store(&going, 1, .release);
        wait() catch |e| { why = e; };
    });
    defer t.deinit();
    while (#atomic_load(&going, .acquire) == 0) { thread.yield_now(); } // 机器忙时干转只是白烧一个时间片
    const from = time.Instant.now();
    while (from.elapsed().ns < spin_ns) {}
    shut();
    t.join();
    return why;
}

// Windows 上几千到几万次里有一次说的是 net_failed（没在监听、没连上）；2027-01-02 CI 上撞见
test "阻塞的线程：刚要等、那头正关到一半，说的也是 closed" {
    const fs = io.blocking();
    var r = random.Random.init(11);
    for _ in [0..150) {
        const l = try io.TcpListener.listen(fs, .localhost(0));
        const a = try raced(|| => { (try l.accept(fs)).close(fs); }, || => l.close(fs), r.range(u64, 0, 40_000));
        try #expect(a == error.closed);
        const u = try io.UdpSocket.bind(fs, .localhost(0));
        var buf: [16]u8 = undefined;
        const b = try raced(|| => { _ = try u.recv_from(fs, &buf); }, || => u.close(fs), r.range(u64, 0, 40_000));
        try #expect(b == error.closed);
    }
}

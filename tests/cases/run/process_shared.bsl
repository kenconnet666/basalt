// 几个协程、几个线程同时用一个子进程（std.io.process.Child）：一个在等它结束，别的请它停、结束它、看它退了没有。以前谁先等到谁就关
// 了句柄，另一个拿着废句柄去等，整个程序崩掉（2027-01-02）；等几次都是同一个退出码，收掉以后再停、再结束都不碰别的进程
// #not: wasm32, runner
// #test
// #output: ok   一个在等，另一个请它停
// #output: ok   好几个一起等，都拿到同一个退出码
// #output: ok   一边等一边结束它：来回很多次
// #output: ok   退了以后再等、再停、再结束
// #output: ok   停住了的，一边等一边结束它
// #output: 5 passed, 0 failed
import builtin;
import std.core.testing;
import std.core.time;
import std.io;
import std.io.process;
import std.thread;

// 几秒才完的
fn nap() process.Command {
    return .{ ..process.shell(if (builtin.os == .windows) "ping -n 30 127.0.0.1 > nul" else "sleep 30"), .own_group = true, .stdout = .ignore, .stderr = .ignore };
}

test "一个在等，另一个请它停" {
    try io.run(|fs| => {
        var child = try process.spawn(fs, nap());
        var g = io.Group.init(fs, testing.allocator());
        defer g.deinit();
        var got: u32 = 0;
        try g.spawn(|| => { got = child.wait(fs); });
        try fs.sleep(.from_ms(50));
        const began = time.Instant.now();
        const code = child.stop(fs, .from_secs(5));
        g.wait();
        try #expect(got == code and code != 0 and began.elapsed().secs() < 20);
    });
}

test "好几个一起等，都拿到同一个退出码" {
    try io.run(|fs| => {
        var child = try process.spawn(fs, process.shell("exit 7"));
        var g = io.Group.init(fs, testing.allocator());
        defer g.deinit();
        var codes: [8]u32 = undefined;
        for *c in &codes { try g.spawn(|to: *u32| => { to.* = child.wait(fs); }, .{c}); }
        g.wait();
        try #expect(codes.all(|x| => x == 7));
    });
    const fs = io.blocking();
    var child = try process.spawn(fs, process.shell("exit 9"));
    var codes: [4]u32 = undefined;
    var threads: [4]thread.Thread(void) = undefined;
    for *t, *c in &threads, &codes { t.* = try thread.spawn(testing.allocator(), .{}, |x: *process.Child, to: *u32| => {
        to.* = x.wait(io.blocking());
    }, .{ &child, c }); }
    for *t in &threads { t.join(); }
    try #expect(codes.all(|x| => x == 9));
}

test "一边等一边结束它：来回很多次" {
    try io.run(|fs| => {
        for _ in [0..12) {
            var child = try process.spawn(fs, nap());
            var g = io.Group.init(fs, testing.allocator());
            defer g.deinit();
            try g.spawn(|| => { _ = child.wait(fs); });
            try g.spawn(|| => { _ = child.wait(fs); });
            try g.spawn(|| => { while (child.try_wait() == null) child.kill(fs); });
            g.wait();
            child.kill(fs);
            try #expect(child.try_wait() != null);
        }
    });
}

// 停住（SIGSTOP）不是结束：等的接着等，别处照样结束得了它
test "停住了的，一边等一边结束它" {
    if (builtin.os == .windows) return;
    const fs = io.blocking();
    var child = try process.spawn(fs, process.shell("kill -STOP $$; exit 4"));
    var t = try thread.spawn(testing.allocator(), .{}, |x: *process.Child| => x.wait(io.blocking()), .{&child});
    try fs.sleep(.from_ms(200));
    try #expect(child.try_wait() == null);
    child.kill(fs);
    try #expect(t.join() != 4);
}

test "退了以后再等、再停、再结束" {
    const fs = io.blocking();
    var child = try process.spawn(fs, process.shell("exit 3"));
    const pid = child.id();
    try #expect(child.wait(fs) == 3 and child.wait(fs) == 3);
    child.kill(fs);
    try #expect(!child.ask_to_stop() and child.stop(fs, .from_secs(1)) == 3 and child.try_wait() == 3);
    try #expect(pid != 0 and child.id() == pid);
}

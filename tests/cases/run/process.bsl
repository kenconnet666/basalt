// 子进程（std.md 第 3.3 节，std/core/io/process.bsl）：run 收齐标准输出和标准错误、退出码；stdin 接管道；cwd；kill 连孙进程一起结束；
// 程序找不到；run 限时；同样的代码在阻塞版和事件版（IOCP / io_uring）上跑；环境变量
// #tags: slow：等子进程超时、比用了多久（看时间），不进 CI
// #test
// #output: ok   阻塞版
// #output: ok   等子进程的协程被取消：子进程（连它起的）结束掉，组马上能收尾
// #output: ok   事件版
// #output: ok   找不到的程序
// #output: ok   环境变量、程序自己的路径
// #output: 5 passed, 0 failed
import builtin;
import std.io;
import std.core.mem;
import std.core.testing;
import std.core.time;

// 一段 shell 命令：Windows 是 cmd /c，Linux 是 sh -c
fn shell(script_win: []const u8, script_sh: []const u8) [3][]const u8 {
    if (builtin.os == .windows) {
        return .{ "cmd.exe", "/c", script_win };
    } else {
        return .{ "sh", "-c", script_sh };
    }
}

// 去掉行尾的 \r\n / \n
fn trim(s: []const u8) []const u8 {
    var n = s.len;
    while (n > 0 and (s[n - 1] == '\n' or s[n - 1] == '\r' or s[n - 1] == ' ')) n -= 1;
    return s[0..n];
}

fn exercise(fs: io.Io, a: mem.Allocator) !void {
    // run：输出、错误、退出码
    var argv = shell("echo hello& echo oops 1>&2& exit /b 3", "echo hello; echo oops 1>&2; exit 3");
    var out = try io.process.run(fs, a, .{ .argv = &argv });
    defer out.deinit(a);
    try #expect(trim(out.stdout) == "hello");
    try #expect(trim(out.stderr) == "oops");
    try #expect(out.code == 3);

    // 输出很多：两个管道一起读，不会卡住
    var big = shell("for /l %i in (1,1,3000) do @echo line %i& echo err %i 1>&2", "i=0; while [ $i -lt 3000 ]; do echo line $i; echo err $i 1>&2; i=$((i+1)); done");
    var lots = try io.process.run(fs, a, .{ .argv = &big });
    defer lots.deinit(a);
    try #expect(lots.code == 0 and lots.stdout.len > 20000 and lots.stderr.len > 15000);

    // 限时：睡很久的到时间连子进程一起结束、马上回来；快的不等到限时
    const t0 = time.Instant.now();
    var sleeper = shell("ping -n 30 127.0.0.1 >nul", "sleep 30");
    var cut = try io.process.run(fs, a, .{ .argv = &sleeper }, .{ .timeout = time.Duration.from_ms(300) });
    defer cut.deinit(a);
    try #expect(cut.timed_out and cut.code != 0);
    var quick = shell("echo hi", "echo hi");
    var fast = try io.process.run(fs, a, .{ .argv = &quick }, .{ .timeout = time.Duration.from_ms(20000) });
    defer fast.deinit(a);
    try #expect(!fast.timed_out and fast.code == 0);
    try #expect(t0.elapsed().ms() < 10000);

    // stdin 接管道：写进去、关掉，子进程原样写回来
    const cat: []const []const u8 = if (builtin.os == .windows) &.{ "findstr", "^" } else &.{"cat"};
    var child = try io.process.spawn(fs, .{ .argv = cat, .stdin = .pipe, .stdout = .pipe });
    try child.stdin.!.write_all(fs, "piped text\n");
    fs.close(child.stdin.!);
    child.stdin = null;
    var buf: [256]u8 = undefined;
    var got: usize = 0;
    while (true) {
        const n = try child.stdout.!.read(fs, buf[got..]);
        if (n == 0) break;
        got += n;
    }
    fs.close(child.stdout.!);
    try #expect(child.wait(fs) == 0);
    try #expect(trim(buf[0..got]) == "piped text");

    // cwd：在指定的目录里跑
    const dir = if (builtin.os == .windows) "C:\\Windows" else "/tmp";
    var pwd = shell("cd", "pwd");
    var here = try io.process.run(fs, a, .{ .argv = &pwd, .cwd = dir });
    defer here.deinit(a);
    try #expect(trim(here.stdout) == dir);

    // program：起的是它，argv[0] 只是名字（Linux 的 sh -c 里 $0 就是它）
    const named: []const []const u8 = if (builtin.os == .windows) &.{ "not-a-program", "/c", "echo named" } else &.{ "named", "-c", "echo $0" };
    var other = try io.process.run(fs, a, .{ .argv = named, .program = if (builtin.os == .windows) "C:\\Windows\\System32\\cmd.exe" else "/bin/sh" });
    defer other.deinit(a);
    try #expect(trim(other.stdout) == "named");

    // 两个管道同时灌满（读 stderr 的在另一个线程上），收的分配器是 Arena（不能几个线程同时用）：两边各是各的，不串。
    // 撞上要两个线程恰好同时要内存，这里不一定每次都撞得上（run 修之前用例的流水线偶尔撞上过）
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var flood = shell("for /L %i in (1,1,3000) do @(echo out%i& echo err%i 1>&2)", "i=0; while [ $i -lt 3000 ]; do echo out$i; echo err$i >&2; i=$((i+1)); done");
    var both = try io.process.run(fs, arena.allocator(), .{ .argv = &flood });
    defer both.deinit(arena.allocator());
    var outs: usize = 0;
    var lines = both.stdout.lines();
    while (lines.next()) |ln| {
        try #expect(trim(ln).starts_with("out"));
        outs += 1;
    }
    var errs: usize = 0;
    lines = both.stderr.lines();
    while (lines.next()) |ln| {
        try #expect(trim(ln).starts_with("err"));
        errs += 1;
    }
    try #expect(outs == 3000 and errs == 3000);

    // set_env：子进程继承；try_wait 不等（跑完以前是 null）
    try io.process.set_env("BASALT_PROCESS_CASE", "from parent");
    var echo = shell("echo %BASALT_PROCESS_CASE%", "echo $BASALT_PROCESS_CASE");
    defer io.process.set_env("BASALT_PROCESS_CASE", null) catch {};
    var got_env = try io.process.run(fs, a, .{ .argv = &echo });
    defer got_env.deinit(a);
    try #expect(trim(got_env.stdout) == "from parent");
    // Command.env：只给这一个子进程的——改一个（写两次的后面那个算）、去掉一个；这个进程自己的不动；名字不对的不起
    var own_env = try io.process.run(fs, a, .{ .argv = &echo, .env = &.{
        .{ .name = "BASALT_PROCESS_CASE", .value = "first" },
        .{ .name = "BASALT_PROCESS_CASE", .value = "only the child 孩子" },
    } });
    defer own_env.deinit(a);
    try #expect(own_env.code == 0 and trim(own_env.stdout).starts_with("only the child"));
    const kept = (try io.process.env_var(a, "BASALT_PROCESS_CASE")).!;
    defer mem.free(a, kept);
    try #expect(kept == "from parent");
    var less_env = try io.process.run(fs, a, .{
        .argv = &echo, .env = &.{.{ .name = "BASALT_PROCESS_CASE", .value = null }}
    });
    defer less_env.deinit(a);
    try #expect(!trim(less_env.stdout).contains("from parent")); // cmd 原样写出 %名字%，sh 写空的
    if (io.process.run(fs, a, .{ .argv = &echo, .env = &.{.{ .name = "A=B", .value = "x" }} })) |r| {
        var bad = r;
        bad.deinit(a);
        return error.invalid_argument;
    } else |e| try #expect(e == error.invalid_argument);
    var nap = shell("ping -n 2 127.0.0.1 >nul", "sleep 1");
    var napping = try io.process.spawn(fs, .{ .argv = &nap, .stdout = .ignore });
    try #expect(napping.try_wait() == null);
    var waited: ?u32 = null;
    while (waited == null) {
        try fs.sleep(.from_ms(20));
        waited = napping.try_wait();
    }
    try #expect(waited == 0);

    // kill：子进程起的孙进程（Windows 的 ping、Linux 的 sleep）一起结束，wait 马上回来
    var slow = shell("ping -n 60 127.0.0.1 >nul", "sleep 60");
    var long = try io.process.spawn(fs, .{ .argv = &slow, .stdout = .ignore });
    long.kill(fs);
    const code = long.wait(fs);
    try #expect(code != 0);
}

test "阻塞版" {
    try exercise(io.blocking(), testing.allocator());
}

test "等子进程的协程被取消：子进程（连它起的）结束掉，组马上能收尾" {
    const began = time.Instant.now();
    try io.run(|fs| => {
        var code: ?u32 = null;
        var g = io.Group.init(fs, testing.allocator());
        defer g.deinit();
        try g.spawn(|| => {
            var slow = shell("ping -n 60 127.0.0.1 >nul", "sleep 60");
            var c = try io.process.spawn(fs, .{ .argv = &slow, .stdout = .ignore });
            code = c.wait(fs);
        });
        try fs.sleep(.from_ms(50));
        g.cancel();
        g.wait();
        try #expect(code.! != 0);
    });
    try #expect(began.elapsed() < .from_secs(30));
}

fn evented_main(ev: *io.Evented, a: mem.Allocator, failed: *bool) void {
    exercise(ev.io(), a) catch {
        failed.* = true;
    };
}

test "事件版" {
    const a = testing.allocator();
    var ev = try io.Evented.init(a, .{});
    defer ev.deinit();
    var failed = false;
    ev.run(evented_main, .{ &ev, a, &failed });
    try #expect(!failed);
}

test "找不到的程序" {
    const fs = io.blocking();
    try #expect_error(error.not_found, io.process.spawn(fs, .{ .argv = &.{"no-such-program-basalt-test"} }));
    try #expect_error(error.invalid_argument, io.process.spawn(fs, .{ .argv = &.{} }));
}

test "环境变量、程序自己的路径" {
    const a = testing.allocator();
    const path = (try io.process.env_var(a, "PATH"));
    if (path == null) return error.no_path;
    defer mem.free(a, path);
    try #expect(path.len > 0);
    try #expect((try io.process.env_var(a, "BASALT_NO_SUCH_VARIABLE_42")) == null);
    try #expect((try io.process.env_var(a, "")) == null);
    // 这个程序自己的全路径（找放在旁边的库、配置用）
    const self = (try io.process.exe_path(a));
    if (self == null) return error.no_exe_path;
    defer mem.free(a, self);
    const sep = self.index_of_byte('/') != null or self.index_of_byte('\\') != null;
    try #expect(self.len > 0 and sep);
    var blk = io.blocking();
    const st = try blk.stat(self);
    try #expect(st.size > 0);
    // 用户放配置的文件夹：有的话是个带分隔符的路径（服务、容器里可能没有）
    if (try io.process.config_dir(a)) |dir| {
        defer mem.free(a, dir);
        try #expect(dir.len > 1 and (dir.index_of_byte('/') != null or dir.index_of_byte('\\') != null));
    }
}

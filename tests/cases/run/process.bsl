// 子进程（std.md 第 3.3 节，std/core/io/process.bsl）：run 收齐标准输出和标准错误、退出码；stdin 接管道；cwd；kill 连孙进程一起结束；
// 程序找不到；run_with 限时；同样的代码在阻塞版和事件版（IOCP / io_uring）上跑；环境变量
// #tags: slow：等子进程超时、比用了多久（看时间），不进 CI
// #test
// #output: ok   阻塞版
// #output: ok   事件版
// #output: ok   找不到的程序
// #output: ok   环境变量、程序自己的路径
// #output: 4 passed, 0 failed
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

fn exercise(fs: io.Io, a: mem.Allocator) anyerror!void {
    // run：输出、错误、退出码
    var argv = shell("echo hello& echo oops 1>&2& exit /b 3", "echo hello; echo oops 1>&2; exit 3");
    var out = io.process.run(fs, a, .{ .argv = &argv }) catch |cause| return cause;
    #expect(trim(out.stdout) == "hello") catch |cause| { out.deinit(a); return cause; };
    #expect(trim(out.stderr) == "oops") catch |cause| { out.deinit(a); return cause; };
    #expect(out.code == 3) catch |cause| { out.deinit(a); return cause; };

    // 输出很多：两个管道一起读，不会卡住
    var big = shell("for /l %i in (1,1,3000) do @echo line %i& echo err %i 1>&2", "i=0; while [ $i -lt 3000 ]; do echo line $i; echo err $i 1>&2; i=$((i+1)); done");
    var lots = io.process.run(fs, a, .{ .argv = &big }) catch |cause| { out.deinit(a); return cause; };
    #expect(lots.code == 0 and lots.stdout.len > 20000 and lots.stderr.len > 15000) catch |cause| { lots.deinit(a); out.deinit(a); return cause; };

    // 限时：睡很久的到时间连子进程一起结束、马上回来；快的不等到限时
    const t0 = time.Instant.now();
    var sleeper = shell("ping -n 30 127.0.0.1 >nul", "sleep 30");
    var cut = io.process.run_with(fs, a, .{ .argv = &sleeper }, .{ .timeout = time.Duration.from_ms(300) }) catch |cause| { lots.deinit(a); out.deinit(a); return cause; };
    #expect(cut.timed_out and cut.code != 0) catch |cause| { cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };
    var quick = shell("echo hi", "echo hi");
    var fast = io.process.run_with(fs, a, .{ .argv = &quick }, .{ .timeout = time.Duration.from_ms(20000) }) catch |cause| { cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };
    #expect(!fast.timed_out and fast.code == 0) catch |cause| { fast.deinit(a); cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };
    #expect(t0.elapsed().ms() < 10000) catch |cause| { fast.deinit(a); cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };

    // stdin 接管道：写进去、关掉，子进程原样写回来
    const cat: []const []const u8 = if (builtin.os == .windows) &.{ "findstr", "^" } else &.{"cat"};
    var child = io.process.spawn(fs, .{ .argv = cat, .stdin = .pipe, .stdout = .pipe }) catch |cause| { fast.deinit(a); cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };
    child.stdin.?.write_all(fs, "piped text\n") catch |cause| { fast.deinit(a); cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };
    fs.close(child.stdin.?);
    child.stdin = null;
    var buf: [256]u8 = undefined;
    var got: usize = 0;
    while (true) {
        const n = child.stdout.?.read(fs, buf[got..]) catch |cause| { fast.deinit(a); cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };
        if (n == 0) break;
        got += n;
    }
    fs.close(child.stdout.?);
    #expect(child.wait(fs) == 0) catch |cause| { fast.deinit(a); cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };
    #expect(trim(buf[0..got]) == "piped text") catch |cause| { fast.deinit(a); cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };

    // cwd：在指定的目录里跑
    const dir = if (builtin.os == .windows) "C:\\Windows" else "/tmp";
    var pwd = shell("cd", "pwd");
    var here = io.process.run(fs, a, .{ .argv = &pwd, .cwd = dir }) catch |cause| { fast.deinit(a); cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };
    #expect(trim(here.stdout) == dir) catch |cause| { here.deinit(a); fast.deinit(a); cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };

    // program：起的是它，argv[0] 只是名字（Linux 的 sh -c 里 $0 就是它）
    const named: []const []const u8 = if (builtin.os == .windows) &.{ "not-a-program", "/c", "echo named" } else &.{ "named", "-c", "echo $0" };
    var other = io.process.run(fs, a, .{ .argv = named, .program = if (builtin.os == .windows) "C:\\Windows\\System32\\cmd.exe" else "/bin/sh" }) catch |cause| { here.deinit(a); fast.deinit(a); cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };
    #expect(trim(other.stdout) == "named") catch |cause| { other.deinit(a); here.deinit(a); fast.deinit(a); cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };

    // 两个管道同时灌满（读 stderr 的在另一个线程上），收的分配器是 Arena（不能几个线程同时用）：两边各是各的，不串。
    // 撞上要两个线程恰好同时要内存，这里不一定每次都撞得上（run_with 修之前用例的流水线偶尔撞上过）
    var arena = mem.Arena.init(a);
    var flood = shell("for /L %i in (1,1,3000) do @(echo out%i& echo err%i 1>&2)", "i=0; while [ $i -lt 3000 ]; do echo out$i; echo err$i >&2; i=$((i+1)); done");
    var both = io.process.run(fs, arena.allocator(), .{ .argv = &flood }) catch |cause| { arena.deinit(); other.deinit(a); here.deinit(a); fast.deinit(a); cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };
    var outs: usize = 0;
    var lines = both.stdout.lines();
    while (lines.next()) |ln| {
        #expect(trim(ln).starts_with("out")) catch |cause| { both.deinit(arena.allocator()); arena.deinit(); other.deinit(a); here.deinit(a); fast.deinit(a); cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };
        outs += 1;
    }
    var errs: usize = 0;
    lines = both.stderr.lines();
    while (lines.next()) |ln| {
        #expect(trim(ln).starts_with("err")) catch |cause| { both.deinit(arena.allocator()); arena.deinit(); other.deinit(a); here.deinit(a); fast.deinit(a); cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };
        errs += 1;
    }
    #expect(outs == 3000 and errs == 3000) catch |cause| { both.deinit(arena.allocator()); arena.deinit(); other.deinit(a); here.deinit(a); fast.deinit(a); cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };

    // set_env：子进程继承；try_wait 不等（跑完以前是 null）
    io.process.set_env("BASALT_PROCESS_CASE", "from parent") catch |cause| { both.deinit(arena.allocator()); arena.deinit(); other.deinit(a); here.deinit(a); fast.deinit(a); cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };
    var echo = shell("echo %BASALT_PROCESS_CASE%", "echo $BASALT_PROCESS_CASE");
    var got_env = io.process.run(fs, a, .{ .argv = &echo }) catch |cause| { io.process.set_env("BASALT_PROCESS_CASE", null) catch {}; both.deinit(arena.allocator()); arena.deinit(); other.deinit(a); here.deinit(a); fast.deinit(a); cut.deinit(a); lots.deinit(a); out.deinit(a); return cause; };
    const failed_with: ?anyerror = finish: {
        #expect(trim(got_env.stdout) == "from parent") catch |cause| break :finish cause;
        var nap = shell("ping -n 2 127.0.0.1 >nul", "sleep 1");
        var napping = io.process.spawn(fs, .{ .argv = &nap, .stdout = .ignore }) catch |cause| break :finish cause;
        #expect(napping.try_wait() == null) catch |cause| break :finish cause;
        var waited: ?u32 = null;
        while (waited == null) {
            fs.sleep(.from_ms(20)) catch |cause| break :finish cause;
            waited = napping.try_wait();
        }
        #expect(waited.? == 0) catch |cause| break :finish cause;

        // kill：子进程起的孙进程（Windows 的 ping、Linux 的 sleep）一起结束，wait 马上回来
        var slow = shell("ping -n 60 127.0.0.1 >nul", "sleep 60");
        var long = io.process.spawn(fs, .{ .argv = &slow, .stdout = .ignore }) catch |cause| break :finish cause;
        long.kill(fs);
        const code = long.wait(fs);
        #expect(code != 0) catch |cause| break :finish cause;
        break :finish null;
    };
    got_env.deinit(a);
    io.process.set_env("BASALT_PROCESS_CASE", null) catch {};
    both.deinit(arena.allocator());
    arena.deinit();
    other.deinit(a);
    here.deinit(a);
    fast.deinit(a);
    cut.deinit(a);
    lots.deinit(a);
    out.deinit(a);
    if (failed_with) |failure| return failure;
}

test "阻塞版" {
    exercise(io.blocking(), testing.allocator()) catch |cause| return cause;
}

fn evented_main(ev: *io.Evented, a: mem.Allocator, failed: *bool) void {
    exercise(ev.io(), a) catch {
        failed.* = true;
    };
}

test "事件版" {
    const a = testing.allocator();
    var ev = io.Evented.init(a, .{}) catch |cause| return cause;
    var failed = false;
    ev.run(evented_main, .{ &ev, a, &failed });
    #expect(!failed) catch |cause| { ev.deinit(); return cause; };
    ev.deinit();
}

test "找不到的程序" {
    const fs = io.blocking();
    #expect_error(error.not_found, io.process.spawn(fs, .{ .argv = &.{"no-such-program-basalt-test"} })) catch |cause| return cause;
    #expect_error(error.invalid_argument, io.process.spawn(fs, .{ .argv = &.{} })) catch |cause| return cause;
}

test "环境变量、程序自己的路径" {
    const a = testing.allocator();
    const path = (io.process.env_var(a, "PATH") catch |cause| return cause) orelse return error.no_path;
    #expect(path.len > 0) catch |cause| { mem.free(a, path); return cause; };
    #expect((io.process.env_var(a, "BASALT_NO_SUCH_VARIABLE_42") catch |cause| { mem.free(a, path); return cause; }) == null) catch |cause| { mem.free(a, path); return cause; };
    #expect((io.process.env_var(a, "") catch |cause| { mem.free(a, path); return cause; }) == null) catch |cause| { mem.free(a, path); return cause; };
    // 这个程序自己的全路径（找放在旁边的库、配置用）
    const self = (io.process.exe_path(a) catch |cause| { mem.free(a, path); return cause; }) orelse { mem.free(a, path); return error.no_exe_path; };
    const failed_with: ?anyerror = finish: {
        const sep = self.index_of_byte('/') != null or self.index_of_byte('\\') != null;
        #expect(self.len > 0 and sep) catch |cause| break :finish cause;
        var blk = io.blocking();
        const st = blk.stat(self) catch |cause| break :finish cause;
        #expect(st.size > 0) catch |cause| break :finish cause;
        break :finish null;
    };
    mem.free(a, self);
    mem.free(a, path);
    if (failed_with) |failure| return failure;
}

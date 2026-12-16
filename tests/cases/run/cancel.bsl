// 取消和超时（事件版 Io，std.md 第 3.3 节）：Group.cancel 叫醒在睡的、撤掉在等的 accept（IOCP 的 CancelIoEx / io_uring 的 ASYNC_CANCEL），
// 它们拿到 error.canceled、显式清理，wait 等它们退出；取消以后再等的操作直接返回 error.canceled；
// with_timeout：超时取消、返回 timed_out；先做完的马上返回（不等计时器）
// #tags: slow：超时和先做完比快慢（看时间），不进 CI
// #output: sleep canceled cleanup | accept canceled | again canceled
// #output: timeout: slow timed_out | fast ok 1
import std.io;
import std.core.mem;
import std.core.time;

const Log = struct {
    text: [128]u8 = undefined,
    n: usize = 0,

    fn add(self: *Log, s: []const u8) void {
        for (s) |c| {
            self.text[self.n] = c;
            self.n += 1;
        }
    }
};

fn long_sleep(fs: io.Io, log: *Log) void {
    fs.sleep(.from_secs(30)) catch |e| {
        if (e == error.canceled) log.add("sleep canceled");
        log.add(" cleanup");
        return;
    };
    log.add("sleep finished?");
    log.add(" cleanup");
}

fn waits_accept(fs: io.Io, l: io.TcpListener, log: *Log) void {
    if (l.accept(fs)) |c| {
        c.close(fs);
        log.add(" | accepted?");
    } else |e| {
        if (e == error.canceled) log.add(" | accept canceled");
        // 取消以后再等：直接返回 error.canceled，不停下来
        fs.sleep(.from_secs(30)) catch |e2| {
            if (e2 == error.canceled) log.add(" | again canceled");
        };
    }
}

fn canceller(fs: io.Io, g: *io.Group) void {
    fs.sleep(.from_ms(30)) catch return;
    g.cancel();
}

fn slow(fs: io.Io) void {
    fs.sleep(.from_secs(30)) catch return;
}

fn fast(fs: io.Io, hits: *u32) void {
    fs.sleep(.from_ms(5)) catch return;
    hits.* += 1;
}

fn exercise(fs: io.Io, a: mem.Allocator) anyerror!void {
    var log = Log{};
    const l = io.TcpListener.listen(fs, io.Address.localhost(0)) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        {
            var g = io.Group.init(fs, a);
            g.spawn(long_sleep, .{ fs, &log }) catch |err| break :finish err;
            g.spawn(waits_accept, .{ fs, l, &log }) catch |err| break :finish err;
            // 取消的那个不在组里（不然它把自己也取消了）：自己再起一个组
            var killer = io.Group.init(fs, a);
            killer.spawn(canceller, .{ fs, &g }) catch |err| break :finish err;
            g.wait();
            killer.wait();
        }
        io.print($"{log.text[0..log.n]}\n");

        const t0 = time.Instant.now();
        var slow_result: []const u8 = "ok";
        io.with_timeout(fs, a, .from_ms(30), slow, .{fs}) catch |e| {
            slow_result = if (e == error.timed_out) "timed_out" else "error?";
        };
        var hits: u32 = 0;
        io.with_timeout(fs, a, .from_secs(30), fast, .{ fs, &hits }) catch |err| break :finish err;
        const took = t0.elapsed().ms();
        io.print($"timeout: slow {slow_result} | fast ok {hits}{if (took > 10000) " (waited for the timer?)" else ""}\n");
        break :finish null;
    };
    l.close(fs);
    if (failed_with) |failure| return failure;
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var ev = io.Evented.init(a, .{}) catch |err| return err;
    ev.run(exercise, .{ ev.io(), a }) catch |err| { ev.deinit(); return err; };
    ev.deinit();
}

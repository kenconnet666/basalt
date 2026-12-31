//*
一时出错、过一会儿多半就好的事（网络、忙着的数据库、还没起来的服务）隔一会儿再试。

    const page = try io.retry(fs, .{ .attempts = 5 }, || => fetch(fs, a, url));

隔的时间一次比一次长：头一次 first，以后每次翻倍，最多 most；每次在一半到全部之间随机取（几百台机器一起断开的，不会又
同一刻一起回来）。一共 attempts 次都没成、或者再等就超过 within，交出最后那次的错误。error.canceled（所在的协程被取消、
程序要退了）、error.out_of_memory 从来不重试；只有几种错误值得重试的写 only，说了算的几种写 except。

要在两次之间做点什么（记日志、换一台服务器、照那边说的 Retry-After 等）就自己写循环，wait 管等多久、还等不等：

    var tries = io.Retry{ .attempts = 5 };
    while (true) {
        return fetch(fs, a, hosts[tries.made % hosts.len]) catch |e| {
            try tries.wait(fs, e); // 不再试了：把 e 交出去
            continue;
        };
    }

重试的事要能做两遍：扣款这样的，要么那边认得出是同一笔，要么别重试。
*//

import std.core.time;
import std.core.random.{Random};
import ..fs.{Io};

/// 怎么重试（写成 .{ .attempts = 3 } 传给 io.retry），和试到第几次了
@also_called("Backoff", "ExponentialBackoff", "RetryPolicy", "RetryOptions")
pub const Retry = struct {
    attempts: u32 = 5, // 一共做几次，连头一次
    first: time.Duration = comptime .from_ms(100), // 头一次失败以后等多久；以后每次翻倍
    most: time.Duration = comptime .from_secs(10), // 一次最多等多久
    within: ?time.Duration = null, // 从开始算（自己写循环的是从头一次失败算），再等就超过它时不等了
    jitter: bool = true, // 每次等一半到全部之间的随机一段；false：不随机
    only: []const anyerror = &.{}, // 写了：只有这几种错误重试
    except: []const anyerror = &.{}, // 这几种不重试
    made: u32 = 0, // 失败过几次了
    since: ?time.Instant = null, // within 从这里算

    /// 刚才那次出了 e：还能再试时睡到该试的时候；不能了返回 e（睡的时候被取消返回 error.canceled）。
    /// at_least：至少等这么久（那边说了多久以后再来，HTTP 的 Retry-After），不受 most 管
    pub fn wait(self: *Self, io: Io, e: anyerror, at_least: time.Duration = .{}) !void {
        const now = time.Instant.now();
        if (self.since == null) self.since = now;
        self.made += 1;
        if (self.made >= self.attempts or !self.worth(e)) return e;
        const own = self.next_wait();
        const d = if (at_least > own) at_least else own;
        if (self.within) |all| { if (now.since(self.since) + d > all) return e; }
        try io.sleep(d);
    }

    // 值不值得再试
    fn worth(self: *const Self, e: anyerror) bool {
        if (e == error.canceled or e == error.out_of_memory or e in self.except) return false;
        return self.only.len == 0 or e in self.only;
    }

    // 第 made 次失败以后等多久
    fn next_wait(self: *const Self) time.Duration {
        var ns = self.first.ns;
        for _ in [1..self.made) {
            if (ns >= self.most.ns) break;
            ns *|= 2;
        }
        ns = #min(ns, self.most.ns);
        if (!self.jitter or ns < 2) return .{ .ns };
        var r = Random.init(time.Instant.now().ns ^ (#int_from_ptr(self) as u64) *% 0x9e37_79b9_7f4a_7c15);
        return .{ .ns = ns - r.below(ns / 2 + 1) };
    }
};

/// 跑 f()，出错了照 how 隔一会儿再跑，给成功那次的结果；怎么算“不试了”见 Retry
@also_called("with_retry", "retry_with_backoff", "attempt")
pub fn retry(io: Io, how: Retry, f: Fn() !$R) !R {
    var tries = how;
    tries.since = time.Instant.now();
    while (true) {
        return f() catch |e| {
            try tries.wait(io, e);
            continue;
        };
    }
}

import std.core.testing;
import .sim.{SimIo};
import .group.{Group};

test "重试：到成了为止，次数、错误的种类、总时间、被取消" {
    const a = testing.allocator();
    var sim = SimIo.init(a, .{});
    defer sim.deinit();
    try sim.run(retrying, .{sim.io()});
    try sim.run(canceled, .{sim.io()});
}

fn retrying(fs: Io) !void {
    var n: u32 = 0;
    const begun = time.Instant.now();
    const got = try retry(fs, .{ .jitter = false }, || => {
        n += 1;
        if (n < 4) return error.connection_refused;
        return n * 10;
    });
    try #expect(got == 40 and begun.elapsed() == .from_ms(100 + 200 + 400)); // 一次比一次长一倍

    n = 0;
    const always = || => { n += 1; if (n == 0) return; return error.connection_reset; };
    try #expect_error(error.connection_reset, retry(fs, .{ .attempts = 3 }, always));
    try #expect(n == 3);
    n = 0;
    try #expect_error(error.connection_reset, retry(fs, .{ .only = &.{error.timed_out} }, always));
    try #expect_error(error.connection_reset, retry(fs, .{ .except = &.{error.connection_reset} }, always));
    try #expect(n == 2);

    // 总时间：等 1、2、4 秒以后再等 8 秒就过了 10 秒
    n = 0;
    const from = time.Instant.now();
    try #expect_error(error.connection_reset, retry(fs, .{
        .attempts = 100, .first = .from_secs(1), .jitter = false, .within = .from_secs(10)
    }, always));
    try #expect(n == 4 and from.elapsed() == .from_secs(7));

    // 自己写循环：那边说了 30 秒以后再来
    var tries = Retry{};
    const asked = time.Instant.now();
    try tries.wait(fs, error.too_many_requests, .from_secs(30));
    try #expect(asked.elapsed() == .from_secs(30) and tries.made == 1);
    for _ in [0..40) { // 随机的那段：一半到全部
        var one = Retry{ .first = .from_ms(100) };
        const at = time.Instant.now();
        try one.wait(fs, error.timed_out);
        try #expect(at.elapsed() >= .from_ms(50) and at.elapsed() <= .from_ms(100));
    }
}

// 睡着的时候被取消：马上醒，交出 canceled，不再试
fn canceled(fs: Io) !void {
    var n: u32 = 0;
    var why: ?anyerror = null;
    const begun = time.Instant.now();
    var g = Group.init(fs, testing.allocator());
    defer g.deinit();
    try g.spawn(keep_trying, .{ fs, &n, &why });
    try fs.sleep(.from_secs(1));
    g.cancel();
    g.wait();
    try #expect(n == 1 and why == error.canceled and begun.elapsed() == .from_secs(1));
}

fn keep_trying(fs: Io, n: *u32, why: *?anyerror) void {
    retry(fs, .{ .first = .from_secs(60), .most = .from_secs(60) }, || => {
        n.* += 1;
        if (n.* == 0) return;
        return error.timed_out;
    }) catch |e| { why.* = e; };
}

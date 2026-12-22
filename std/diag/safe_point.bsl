//*
热重载的安全点（basalt run --hot，syntax.md 第 20 节）：补丁平时由另一个线程随时装。程序要是正拿着一份数据算到一半，新代码会按新的布局去读旧的数据，
所以有主循环的程序（界面）自己定什么时候装：开头 adopt()，每圈开头 reached()——有补丁等着就在这里装、在这个线程上调 on_reload，给 true。

    safe_point.adopt(wake);            // wake：主循环在等事件时叫醒它（可以是 null）
    while (running) {
        if (safe_point.reached()) rebuild_everything();
        …
    }

没调过 adopt 的程序不变。不是 --hot 的构建里 reached 永远是 false。
*//
import std.thread.sync;

var mu: sync.Mutex = .{};
var installed: sync.Condition = .{};
var adopted: bool = false;
var waker: ?*fn () void = null;
var pending: ?Fn() void = null;

/// 以后的补丁等 reached 再装
pub fn adopt(wake: ?*fn () void) void {
    var g = mu.lock();
    defer g.deinit();
    adopted = true;
    waker = wake;
}

/// 主循环走到两圈之间了：有等着的补丁就装上。给 true 是刚装了
pub fn reached() bool {
    var g = mu.lock();
    defer g.deinit();
    const work = pending ?? return false;
    work();
    pending = null;
    installed.signal();
    return true;
}

/// 热重载的线程用：装补丁的活。没人接管就现在做，接管了就等主循环来做
pub fn hand_over(work: Fn() void) void {
    var g = mu.lock();
    if (!adopted) {
        g.deinit();
        work();
        return;
    }
    defer g.deinit();
    pending = work; // 借着这一帧的 lambda：做完（pending 清掉）才返回
    if (waker) |w| w();
    while (pending != null) { installed.wait(&g); }
}

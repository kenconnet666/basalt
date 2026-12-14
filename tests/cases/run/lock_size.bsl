// 锁的持有者字段 release 档是 void、不占地方：Mutex 还是 4 字节（debug 档多一个 usize 的持有者）；全 0 就能用
// #output: sizes ok
// #release
import std.core.io;
import std.core.sync;
import builtin;

pub fn main() void {
    const want: usize = if (builtin.mode == .debug) 2 * #size_of(usize) else 4;
    var m: sync.Mutex = .{};
    var g = m.lock();
    g.deinit();
    const ok = #size_of(sync.Mutex) == want and #size_of(sync.SpinLock) == want;
    io.println($"sizes {if (ok) "ok" else "wrong"}");
}

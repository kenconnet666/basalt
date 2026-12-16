// 任务的 await 链（switch 降级，现在的编译器）：叶子每次 await 一个让出给调度器的值，调度器直接恢复叶子（对称转移回上一层）
import std.core.co;
import std.core.io;
import std.core.time;

var pending: ?*anyopaque = null;

const Yield = struct {
    pub fn await_suspend(self: *Self, h: *anyopaque) bool {
        _ = self;
        pending = h;
        return true;
    }
    pub fn await_resume(self: *Self) void {
        _ = self;
    }
};

async fn chain(d: u64, steps: u64) co.Task(u64) {
    if (d == 0) {
        var k: u64 = 0;
        while (k < steps) : (k += 1) await Yield{};
        return 1;
    }
    return (await chain(d - 1, steps)) + 1;
}

fn run(d: u64, steps: u64) u64 {
    var t = chain(d, steps);
    #coro_resume(t.handle);
    while (!#coro_done(t.handle)) #coro_resume(pending.?);
    const r = #coro_promise(t.handle, co.TaskPromise(u64)).result;
    t.deinit();
    return r;
}

pub fn main() void {
    const steps: u64 = 2000000;
    for d in ([_]u64{ 0, 1, 4, 16, 64 }) {
        var best: f64 = 1e30;
        var r: u64 = 0;
        for _ in [0..5) {
            const t0 = time.Instant.now();
            r = run(d, steps);
            const ns = time.Instant.now().since(t0).ns as f64 / steps as f64;
            if (ns < best) best = ns;
        }
        io.println($"switch  depth {d}: {best:.2} ns/resume (result {r})");
    }
}

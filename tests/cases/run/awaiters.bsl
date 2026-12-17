//*
await 一个 awaiter（syntax.md 第 19.1 节）：值的类型有 await_suspend / await_resume 就能 await。这里手写一个调度器：
await_suspend 把句柄记下来、返回 true 挂起，main 再 #coro_resume 它；返回 false 的不挂起、直接接着跑；
await &x 用 x 本身（不拷）；子任务里挂起时恢复的是它，做完对称转回父任务；结果是结构体；挂起着的任务销毁时照跑 关闭回调
*//
// #output: result 118 | resumed 2
// #output: point (1,2)
// #output: cleaned 1
import std.io;
import std.core.co;

var parked: ?*anyopaque = null; // 停着等叫醒的协程

// 等一个信号：记下句柄、挂起，被叫醒以后给出 value
const Signal = struct {
    value: u32,

    pub fn await_suspend(self: *Signal, h: *anyopaque) bool {
        _ = self;
        parked = h;
        return true;
    }

    pub fn await_resume(self: *Signal) u32 {
        return self.value;
    }
};

// 马上有结果的：不挂起
const Ready = struct {
    v: u32,

    pub fn await_suspend(self: *Ready, h: *anyopaque) bool {
        _ = self;
        _ = h;
        return false;
    }

    pub fn await_resume(self: *Ready) u32 {
        return self.v;
    }
};

// await &c 每次加一：看的是同一个对象
const Counter = struct {
    n: u32,

    pub fn await_suspend(self: *Counter, h: *anyopaque) bool {
        _ = h;
        self.n += 1;
        return false;
    }

    pub fn await_resume(self: *Counter) u32 {
        return self.n;
    }
};

async fn worker() co.Task(u32) {
    const a = await Signal{ .value = 10 };
    const b = await Ready{ .v = 5 };
    var c = Counter{ .n = 0 };
    _ = await &c;
    const k = await &c;
    const d = await Signal{ .value = 100 };
    return a + b + k + d; // 10 + 5 + 2 + 100
}

// 挂起在子任务里：叫醒的是它，它做完转回这里
async fn nested() co.Task(u32) {
    const x = await worker();
    return x + 1;
}

const Point = struct { x: i32, y: i32 };

const PointReady = struct {
    pub fn await_suspend(self: *PointReady, h: *anyopaque) bool {
        _ = self;
        parked = h;
        return true;
    }

    pub fn await_resume(self: *PointReady) Point {
        _ = self;
        return .{ .x = 1, .y = 2 };
    }
};

async fn point() co.Task(Point) {
    return await PointReady{};
}

var cleaned: u32 = 0;

async fn abandoned() co.Task(void) {
    #coro_on_close(|| => { cleaned += 1; });
    _ = await Signal{ .value = 0 };
}

// 跑到做完：停下来就叫醒那个停着的，返回叫了几次
fn drive(h: *anyopaque) u32 {
    #coro_resume(h);
    var steps: u32 = 0;
    while (!#coro_done(h)) {
        const p = parked;
        if (p == null) #panic("suspended without parking");
        parked = null;
        steps += 1;
        #coro_resume(p);
    }
    return steps;
}

pub fn main() void {
    var t = nested();
    const steps = drive(t.handle);
    const r = #coro_promise(t.handle, co.TaskPromise(u32)).result;
    t.deinit();
    io.println($"result {r} | resumed {steps}");

    var p = point();
    _ = drive(p.handle);
    const pt = #coro_promise(p.handle, co.TaskPromise(Point)).result;
    p.deinit();
    io.println($"point ({pt.x},{pt.y})");

    var ab = abandoned();
    #coro_resume(ab.handle);
    parked = null;
    ab.deinit();
    io.println($"cleaned {cleaned}");
}

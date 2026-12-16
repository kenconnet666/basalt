//*
协程的编译期检查（syntax.md 第 19.1 节）：async fn 要返回 co.Gen(T)、co.Task(T) 或 co.Stream(T)；for await 只在任务 / 流里、接的是流；
流用 return; 结束；yield 只在生成器 / 流里、值落到 T 上、
生成器用 return; 结束；关闭回调直接写在协程函数体最外层；await 在任务和流里等任务或者 awaiter
（await_suspend / await_resume 的签名要对）；任务要 return 结果
*//
import std.core.co;

async fn not_gen() u32 { // #error(S002): an async fn returns a generator 'co.Gen(T)', a task 'co.Task(T)' or a stream 'co.Stream(T)'
    return 1;
}

fn plain() void {
    yield 1; // #error(S013): 'yield' is only inside an async fn that returns a generator
}

async fn returns_value() co.Gen(u32) {
    yield 1;
    return 2; // #error(S002): 'return;' (no value) ends it
}

async fn wrong_type() co.Gen(u32) {
    yield "text"; // #error(S002): expected u32
}

async fn invalid_close(flag: bool) co.Gen(u32) {
    #coro_on_close(); // #error(S010): takes one callback
    if (flag) {
        #coro_on_close(|| => {}); // #error(S013): must be a direct statement in an async function body
    }
    #coro_on_close(|| => { yield 1; }); // #error(S013): 'yield' is only inside
    yield 2;
}

async fn with_close() co.Gen(u32) {
    #coro_on_close(|| => {});
    yield 1;
}

async fn ok() co.Gen(u32) {
    yield 1;
    return;
}

async fn task() co.Task(u32) {
    return 1;
}

fn not_async() u32 {
    var t = task();
    return await t; // #error(S013): 'await' is only inside an async fn that returns a task
}

async fn gen_awaits() co.Gen(u32) {
    yield await task(); // #error(S013): 'await' is only inside an async fn that returns a task
}

async fn awaits_number() co.Task(u32) {
    const n: u32 = 3;
    return await n; // #error(S002): 'await' waits for a task 'co.Task(T)' or a value with 'await_suspend' / 'await_resume' methods, found u32
}

const BadSuspend = struct {
    pub fn await_suspend(self: *BadSuspend, h: *anyopaque) void {
        _ = self;
        _ = h;
    }
    pub fn await_resume(self: *BadSuspend) u32 {
        _ = self;
        return 1;
    }
};

const BadResume = struct {
    pub fn await_suspend(self: *BadResume, h: *anyopaque) bool {
        _ = self;
        _ = h;
        return false;
    }
    pub fn await_resume(self: *BadResume, extra: u32) u32 {
        _ = self;
        return extra;
    }
};

async fn bad_awaiters() co.Task(u32) {
    const a = await BadSuspend{}; // #error(S002): its 'await_suspend' must be 'fn (self: *Self, h: *anyopaque) bool'
    const b = await BadResume{}; // #error(S002): its 'await_resume' must be 'fn (self: *Self) T'
    return a + b;
}

async fn task_yields() co.Task(u32) {
    yield 1; // #error(S013): 'yield' is only inside an async fn that returns a generator
    return 2;
}

async fn no_result(x: u32) co.Task(u32) {
    if (x > 1) return x;
} // #error(S014): returns u32 but this path reaches the end without 'return'

async fn good() co.Task(u32) {
    return 1 + await task();
}

async fn stream() co.Stream(u32) {
    yield await task();
}

fn sync_for_await() void {
    for await x in stream() { _ = x; } // #error(S013): 'for await' is only inside an async fn that returns a task or a stream
}

async fn await_not_stream() co.Task(u32) {
    const xs = [_]u32{1};
    for await x in xs { _ = x; } // #error(S002): 'for await' takes a stream 'co.Stream(T)', found [1]u32
    return 0;
}

async fn stream_returns() co.Stream(u32) {
    return 1; // #error(S002): a generator gives its values with 'yield'; 'return;' (no value) ends it
}

fn use() void {
    var a = not_gen();
    _ = a;
    for x in ok() { _ = x; }
    plain();
    var b = returns_value();
    b.deinit();
    var c = wrong_type();
    c.deinit();
    var d = invalid_close(true);
    d.deinit();
    var e = with_close();
    e.deinit();
    _ = not_async();
    var f = gen_awaits();
    f.deinit();
    var g = awaits_number();
    g.deinit();
    var h = task_yields();
    h.deinit();
    var i = no_result(1);
    i.deinit();
    var j = good();
    _ = j.run();
    sync_for_await();
    var k = await_not_stream();
    k.deinit();
    var l = stream_returns();
    l.deinit();
    var m = bad_awaiters();
    m.deinit();
}

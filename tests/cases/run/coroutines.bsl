// 有栈协程（std.core.co.Coroutine，std.md 第 3.2 节）：普通函数跑在自己的栈上，套几层都能 yield_now() 让出、resume() 接着跑；
// 取消时让出返回 error.canceled、defer 照跑；返回值；协程里 resume 别的协程；深的递归（栈够大）；
// deinit 还挂着的先取消；没开始就 deinit 的不跑；每个协程的浮点寄存器各是各的
// #output: script: a1 a2 a3 done=false | b1 done=true
// #output: nested: outer>inner 1 outer>inner 2 outer< | 3
// #output: cancel: tick tick canceled cleanup
// #output: result: 42 | deep: 5050
// #output: unstarted: false | floats: 1.5 2.5
// #output: many: 100000
import std.io;
import std.core.co;

var log_buf: [256]u8 = undefined;

fn script(name: []const u8, n: u32) co.Error!u32 {
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        step(name, i + 1);
        try co.yield_now();
    }
    return n;
}

// 让出在套了一层的普通函数里
fn step(name: []const u8, i: u32) void {
    io.print($" {name}{i}");
}

fn inner(k: u32) co.Error!void {
    io.print($">inner {k}");
    try co.yield_now();
}

// 协程里 resume 别的协程：别的让出时回到这里，不是回到最外面
fn outer() co.Error!u32 {
    var c = co.spawn(.{}, inner, .{1 as u32}) catch unreachable;
    defer c.deinit();
    io.print(" outer");
    c.resume();
    try co.yield_now();
    io.print(" outer");
    var d = co.spawn(.{}, inner, .{2 as u32}) catch unreachable;
    defer d.deinit();
    d.resume();
    d.resume();
    io.print(" outer<");
    return 3;
}

fn ticker() co.Error!void {
    defer io.print(" cleanup");
    while (true) {
        io.print(" tick");
        co.yield_now() catch |e| {
            io.print(" canceled");
            return e;
        };
    }
}

fn sum_to(n: u64) u64 {
    var pad: [32]u64 = undefined; // 每层占点栈
    pad[0] = n;
    if (n == 0) return 0;
    return pad[0] + sum_to(n - 1);
}

fn deep() u64 {
    return sum_to(100);
}

fn float_worker(x: f64) co.Error!f64 {
    var acc = x;
    try co.yield_now();
    acc += 1.0;
    return acc;
}

fn counter(n: *u32) co.Error!void {
    n.* += 1;
}

pub fn main() anyerror!void {
    // 按帧推进的脚本：每 resume 一次跑到下一个让出
    var a = try co.spawn(.{}, script, .{ "a", 3 as u32 });
    defer a.deinit();
    io.print("script:");
    a.resume();
    a.resume();
    a.resume();
    io.print($" done={a.is_done()} |");
    var b = try co.spawn(.{}, script, .{ "b", 1 as u32 });
    defer b.deinit();
    b.resume();
    b.resume();
    io.print($" done={b.is_done()}\n");

    io.print("nested:");
    var o = try co.spawn(.{}, outer, .{});
    defer o.deinit();
    o.resume();
    o.resume();
    io.print($" | {try o.result()}\n");

    // 取消：正在等的让出返回 error.canceled，defer 照跑
    io.print("cancel:");
    var t = try co.spawn(.{}, ticker, .{});
    t.resume();
    t.resume();
    t.deinit();
    io.print("\n");

    var r = try co.spawn(.{}, script, .{ "", 0 as u32 });
    defer r.deinit();
    r.resume();
    var big = try co.spawn(.{ .stack_size = 256 * 1024 }, deep, .{});
    defer big.deinit();
    big.resume();
    io.print($"result: {(try r.result()) + 42} | deep: {big.result()}\n");

    // 没开始就放掉：函数不跑
    var hits: u32 = 0;
    var u = try co.spawn(.{}, counter, .{&hits});
    u.deinit();
    // 两个协程交替跑浮点：各自的值不串
    var f1 = try co.spawn(.{}, float_worker, .{0.5 as f64});
    defer f1.deinit();
    var f2 = try co.spawn(.{}, float_worker, .{1.5 as f64});
    defer f2.deinit();
    f1.resume();
    f2.resume();
    f1.resume();
    f2.resume();
    io.print($"unstarted: {hits != 0} | floats: {try f1.result()} {try f2.result()}\n");

    // 很多个（栈按页要、用完就还）
    var total: u32 = 0;
    for (0..100000) |_| {
        var c = try co.spawn(.{ .stack_size = 8 * 1024 }, counter, .{&total});
        c.resume();
        c.deinit();
    }
    io.print($"many: {total}\n");
}

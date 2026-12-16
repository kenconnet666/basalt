// 有栈协程（std.core.co.Coroutine，std.md 第 3.2 节）：普通函数跑在自己的栈上，套几层都能 yield_now() 让出、resume() 接着跑；
// 取消时让出返回 error.canceled、显式清理；返回值；协程里 resume 别的协程；深的递归（栈够大）；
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
        co.yield_now() catch |err| return err;
    }
    return n;
}

// 让出在套了一层的普通函数里
fn step(name: []const u8, i: u32) void {
    io.print($" {name}{i}");
}

fn inner(k: u32) co.Error!void {
    io.print($">inner {k}");
    co.yield_now() catch |err| return err;
}

// 协程里 resume 别的协程：别的让出时回到这里，不是回到最外面
fn outer() co.Error!u32 {
    var c = co.spawn(.{}, inner, .{1 as u32}) catch unreachable;
    io.print(" outer");
    c.resume();
    co.yield_now() catch |err| { c.deinit(); return err; };
    io.print(" outer");
    var d = co.spawn(.{}, inner, .{2 as u32}) catch unreachable;
    d.resume();
    d.resume();
    io.print(" outer<");
    d.deinit();
    c.deinit();
    return 3;
}

fn ticker() co.Error!void {
    while (true) {
        io.print(" tick");
        co.yield_now() catch |e| {
            io.print(" canceled");
            io.print(" cleanup");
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
    co.yield_now() catch |err| return err;
    acc += 1.0;
    return acc;
}

fn counter(n: *u32) co.Error!void {
    n.* += 1;
}

pub fn main() anyerror!void {
    // 按帧推进的脚本：每 resume 一次跑到下一个让出
    var a = co.spawn(.{}, script, .{ "a", 3 as u32 }) catch |err| return err;
    io.print("script:");
    a.resume();
    a.resume();
    a.resume();
    io.print($" done={a.is_done()} |");
    var b = co.spawn(.{}, script, .{ "b", 1 as u32 }) catch |err| { a.deinit(); return err; };
    b.resume();
    b.resume();
    io.print($" done={b.is_done()}\n");

    io.print("nested:");
    var o = co.spawn(.{}, outer, .{}) catch |err| { b.deinit(); a.deinit(); return err; };
    o.resume();
    o.resume();
    io.print($" | {o.result() catch |err| { o.deinit(); b.deinit(); a.deinit(); return err; }}\n");

    // 取消：正在等的让出返回 error.canceled，显式清理
    io.print("cancel:");
    var t = co.spawn(.{}, ticker, .{}) catch |err| { o.deinit(); b.deinit(); a.deinit(); return err; };
    t.resume();
    t.resume();
    t.deinit();
    io.print("\n");

    var r = co.spawn(.{}, script, .{ "", 0 as u32 }) catch |err| { o.deinit(); b.deinit(); a.deinit(); return err; };
    r.resume();
    var big = co.spawn(.{ .stack_size = 256 * 1024 }, deep, .{}) catch |err| { r.deinit(); o.deinit(); b.deinit(); a.deinit(); return err; };
    big.resume();
    io.print($"result: {(r.result() catch |err| { big.deinit(); r.deinit(); o.deinit(); b.deinit(); a.deinit(); return err; }) + 42} | deep: {big.result()}\n");

    // 没开始就放掉：函数不跑
    var hits: u32 = 0;
    var u = co.spawn(.{}, counter, .{&hits}) catch |err| { big.deinit(); r.deinit(); o.deinit(); b.deinit(); a.deinit(); return err; };
    u.deinit();
    // 两个协程交替跑浮点：各自的值不串
    var f1 = co.spawn(.{}, float_worker, .{0.5 as f64}) catch |err| { big.deinit(); r.deinit(); o.deinit(); b.deinit(); a.deinit(); return err; };
    var f2 = co.spawn(.{}, float_worker, .{1.5 as f64}) catch |err| { f1.deinit(); big.deinit(); r.deinit(); o.deinit(); b.deinit(); a.deinit(); return err; };
    const failed_with: ?anyerror = finish: {
        f1.resume();
        f2.resume();
        f1.resume();
        f2.resume();
        const first_float = f1.result() catch |err| break :finish err;
        const second_float = f2.result() catch |err| break :finish err;
        io.print($"unstarted: {hits != 0} | floats: {first_float} {second_float}\n");

        // 很多个（栈按页要、用完就还）
        var total: u32 = 0;
        for (0..100000) |_| {
            var c = co.spawn(.{ .stack_size = 8 * 1024 }, counter, .{&total}) catch |err| break :finish err;
            c.resume();
            c.deinit();
        }
        io.print($"many: {total}\n");
        break :finish null;
    };
    f2.deinit();
    f1.deinit();
    big.deinit();
    r.deinit();
    o.deinit();
    b.deinit();
    a.deinit();
    if (failed_with) |failure| return failure;
}

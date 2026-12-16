// 测试里有栈协程 panic（std.md 第 3.2 节）：panic 发生在协程自己的栈上，测试框架照样接住——这个测试算失败、后面的测试照跑
// （运行时跳回测试框架时不做 SEH 展开，Windows 上把 TEB 里的栈范围换回主栈的，std.core.co 的“当前协程”清掉）
// #test
// #exit: 1
// #output: panic: boom in a coroutine
// #output: FAIL 协程里 panic
// #output: ok   之后的测试照跑，协程也照常用
// #output: 1 passed, 1 failed
import std.core.co;

fn boom() void {
    #panic("boom in a coroutine");
}

fn count(n: u32) co.Error!u32 {
    var i: u32 = 0;
    while (i < n) : (i += 1) (co.yield_now() catch |err| return err);
    return n;
}

test "协程里 panic" {
    var c = co.spawn(.{}, boom, .{}) catch |err| return err;
    c.resume();
    c.deinit();
}

test "之后的测试照跑，协程也照常用" {
    #expect(!co.in_coroutine()) catch |err| return err;
    var c = co.spawn(.{}, count, .{3 as u32}) catch |err| return err;
    const failed_with: ?anyerror = finish: {
    while (!c.is_done()) c.resume();
    #expect((c.result() catch |err| break :finish err) == 3) catch |err| break :finish err;
        break :finish null;
    };
    c.deinit();
    if (failed_with) |failure| return failure;
}

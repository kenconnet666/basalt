// Future 和 select（std.md 第 3.3 节，std/core/io/group.bsl）：并发跑的函数的返回值和错误、select 选出先做完的那个、
// 已经做完的 select 马上返回、事件版里取消一个正在睡的；同样的代码在阻塞版（线程）和事件版（协程）上跑
// #tags: slow：select 比两个计时器谁先到（看时间），不进 CI
// #test
// #output: ok   阻塞版
// #output: ok   事件版
// #output: 2 passed, 0 failed
import std.io;
import std.core.mem;
import std.core.testing;

fn square(x: u32) u32 {
    return x * x;
}

const Boom = error{boom};

fn fail(fs: io.Io) Boom!u32 {
    fs.sleep(.from_ms(1)) catch {};
    return error.boom;
}

fn nap(fs: io.Io, ms: u64, tag: u32) io.Canceled!u32 {
    fs.sleep(.from_ms(ms)) catch |err| return err;
    return tag;
}

fn exercise(fs: io.Io, a: mem.Allocator, evented: bool) anyerror!void {
    const sq = io.future(fs, a, square, .{7 as u32}) catch |err| return err;
    #expect(sq.wait() == 49) catch |err| return err;

    const bad = io.future(fs, a, fail, .{fs}) catch |err| return err;
    #expect_error(error.boom, bad.wait()) catch |err| return err;

    // 慢的 200 ms、快的 1 ms：select 给快的那个
    const slow = io.future(fs, a, nap, .{ fs, 200 as u64, 1 as u32 }) catch |err| return err;
    const fast = io.future(fs, a, nap, .{ fs, 1 as u64, 2 as u32 }) catch |err| return err;
    const pick = [_]io.Selectable{ slow.selectable(), fast.selectable() };
    const first = io.select(fs, a, &pick) catch |err| return err;
    #expect(first == 1) catch |err| return err;
    #expect(fast.is_done()) catch |err| return err;
    // 已经做完的：马上返回它
    #expect((io.select(fs, a, &pick) catch |err| return err) == 1) catch |err| return err;
    #expect((fast.wait() catch |err| return err) == 2) catch |err| return err;
    if (evented) {
        slow.cancel(); // 事件版：正在睡的马上醒，拿到 error.canceled
        #expect_error(error.canceled, slow.wait()) catch |err| return err;
    } else {
        #expect((slow.wait() catch |err| return err) == 1) catch |err| return err; // 阻塞版的线程打不断：等它睡完
    }
}

test "阻塞版" {
    exercise(io.blocking(), testing.allocator(), false) catch |err| return err;
}

fn evented_main(ev: *io.Evented, a: mem.Allocator, failed: *bool) void {
    exercise(ev.io(), a, true) catch {
        failed.* = true;
    };
}

test "事件版" {
    const a = testing.allocator();
    var ev = io.Evented.init(a, .{}) catch |err| return err;
    var failed = false;
    ev.run(evented_main, .{ &ev, a, &failed });
    #expect(!failed) catch |err| { ev.deinit(); return err; };
    ev.deinit();
}

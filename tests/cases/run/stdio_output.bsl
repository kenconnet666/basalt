// #release
// #output: output routing ok
// 捕获只影响当前线程。进程回调可以在调用中换掉自己，换输出口时不能撕开函数和上下文。
import std.core.mem;
import std.io;
import std.thread;

extern fn bs_capture_begin() void;
extern fn bs_capture_end(n: *usize) ?[*]u8;
extern fn bs_capture_free(data: ?[*]u8) void;
extern fn bs_output_redirected() bool;

var left: u8 = 0;
var right: u8 = 0;
var calls: u32 = 0;
var bad: u32 = 0;

fn record(ctx: ?*anyopaque, expected: *u8, fd: i32, data: [*]const u8, size: usize) void {
    if (ctx != (expected as *anyopaque) or size != 1 or (fd == 1 and data[0] != 'o') or (fd == 2 and data[0] != 'e') or (fd != 1 and fd != 2)) {
        #atomic_store(&bad, 1, .relaxed);
    }
    _ = #atomic_rmw(&calls, .add, 1, .relaxed);
}

fn sink_left(ctx: ?*anyopaque, fd: i32, data: [*]const u8, size: usize) void {
    record(ctx, &left, fd, data, size);
}

fn sink_right(ctx: ?*anyopaque, fd: i32, data: [*]const u8, size: usize) void {
    record(ctx, &right, fd, data, size);
}

fn switch_once(ctx: ?*anyopaque, fd: i32, data: [*]const u8, size: usize) void {
    record(ctx, &left, fd, data, size);
    io.redirect_output(sink_right, &right);
    io.eprint("e");
}

fn alternate() void {
    for (0..2000) |_| {
        io.redirect_output(sink_left, &left);
        io.redirect_output(sink_right, &right);
    }
}

fn send() void {
    io.print("o");
    io.eprint("e");
}

pub fn main() anyerror!void {
    if (bs_output_redirected()) return error.unexpected_sink;
    io.redirect_output(switch_once, &left);
    io.print("o");
    #expect(calls == 2 and bad == 0) catch |err| { io.redirect_output(null, null); return err; };

    bs_capture_begin();
    io.print("a\x00b");
    io.eprint("c");
    var large: [8193]u8 = undefined;
    mem.set(&large, 'x');
    io.print(&large);
    var child = thread.spawn(mem.c_allocator(), .{}, send, .{}) catch |err| { io.redirect_output(null, null); return err; };
    child.join();
    var n: usize = 0;
    const data = bs_capture_end(&n) orelse { io.redirect_output(null, null); return error.no_capture; };
    #expect(calls == 4 and n == 8197) catch |err| { bs_capture_free(data); io.redirect_output(null, null); return err; };
    bs_capture_begin();
    io.print("other");
    const other = bs_capture_end(&n) orelse { bs_capture_free(data); io.redirect_output(null, null); return error.no_capture; };
    const failed_with: ?anyerror = finish: {
        #expect(other[0..n] == "other" and data[0..4] == "a\x00bc" and data[4..8197] == large[0..]) catch |err| break :finish err;
        bs_capture_begin();
        #expect(bs_capture_end(&n) == null and n == 0) catch |err| break :finish err;

        var t = thread.spawn(mem.c_allocator(), .{}, alternate, .{}) catch |err| break :finish err;
        for (0..2000) |_| send();
        t.join();
        io.redirect_output(null, null);
        #expect(calls == 4004 and bad == 0 and !bs_output_redirected()) catch |err| break :finish err;
        io.println("output routing ok");
        break :finish null;
    };
    bs_capture_free(other);
    bs_capture_free(data);
    io.redirect_output(null, null);
    if (failed_with) |failure| return failure;
}

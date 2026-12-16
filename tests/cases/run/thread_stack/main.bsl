// #output: thread stacks ok
import builtin;
import std.thread;
import std.core.mem;
import std.io;

extern fn check_stack() i32;
extern fn check_native_thread() i32;

fn worker() i32 {
    return check_stack();
}

pub fn main() anyerror!void {
    #expect(check_stack() == 0) catch |err| return err;
    var t = thread.spawn(mem.c_allocator(), .{}, worker, .{}) catch |err| return err;
    #expect(t.join() == 0) catch |err| return err;
    if (builtin.os != .windows) (#expect(check_native_thread() == 0) catch |err| return err);
    io.println("thread stacks ok");
}

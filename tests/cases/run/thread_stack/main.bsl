// #output: thread stacks ok
// #not: wasm32（wasm 上没有 C 编译器、动态库、保证的尾调用）
import builtin;
import std.thread;
import std.core.mem;
import std.io;

extern fn check_stack() i32;
extern fn check_native_thread() i32;

fn worker() i32 {
    return check_stack();
}

pub fn main() !void {
    try #expect(check_stack() == 0);
    var t = try thread.spawn(mem.c_allocator(), .{}, worker, .{});
    try #expect(t.join() == 0);
    if (builtin.os != .windows) (try #expect(check_native_thread() == 0));
    io.println("thread stacks ok");
}
